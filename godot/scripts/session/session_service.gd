class_name SessionService
extends RefCounted
## ПР №7: клиентский жизненный цикл сессии — одна точка управления между интерфейсом и бэкендом (аналог подсистемы
## UGameInstanceSubsystem из задания: UI не содержит сетевой логики, только вызывает методы и слушает сигналы).
##
##   Idle -> Searching -> ResultsReady -> Joining -> InGame        любое состояние -> Error -> (повторный поиск) Searching
##
## Правила, которые проверяют тесты:
##  * у каждой операции свой номер (rid); ответ с чужим номером или в неподходящем состоянии — запоздавший, игнорируется;
##  * тайм-аут интерфейса — не то же самое, что отмена: по тайм-ауту сервис переходит в Error И отменяет запрос у бэкенда,
##    а его возможный поздний ответ уже не может изменить состояние;
##  * повторное нажатие во время незавершённого запроса игнорируется (не плодит запросов);
##  * делегаты бэкенда подключаются ОДИН раз в _init и снимаются в dispose() — они не накапливаются за много поисков.

signal state_changed(state: int, text: String)
signal results_changed(results: Array)
## Строка подключения получена (JoinSession завершился успешно): приложению пора переходить на сервер (ClientTravel).
signal travel_requested(ip: String, port: int, result: Dictionary)

const IDLE := 0
const SEARCHING := 1
const RESULTS_READY := 2
const JOINING := 3
const IN_GAME := 4
const ERROR := 5
const NAMES := ["Idle", "Searching", "ResultsReady", "Joining", "InGame", "Error"]

const FIND_UI_TIMEOUT_MS := 3000
const JOIN_UI_TIMEOUT_MS := 4000
const TRAVEL_TIMEOUT_MS := 7000         # от получения строки подключения до Welcome сервера (App ждёт 5 с и сообщит сам)

const _ALLOWED := {
	IDLE: [SEARCHING, ERROR],
	SEARCHING: [RESULTS_READY, ERROR, IDLE],
	RESULTS_READY: [SEARCHING, JOINING, IDLE, ERROR],
	JOINING: [IN_GAME, ERROR, IDLE],
	IN_GAME: [IDLE, ERROR],
	ERROR: [SEARCHING, IDLE],
}

var backend: SessionBackend
var filter := {}
var state := IDLE
var status_text := ""
var results: Array = []                  # [{id, name, ip, port, meta, joinable, source}]
var last_error := {"code": "", "text": ""}
var stats := {"finds": 0, "joins": 0, "stale_ignored": 0, "busy_ignored": 0, "client_filtered": 0, "bad_transitions": 0}

var _active_rid := -1
var _deadline_ms := -1
var _joining := {}
var _disposed := false


func _init(session_backend: SessionBackend, search_filter: Dictionary = {}) -> void:
	backend = session_backend
	filter = {SessionKeys.PROJECT_TAG: SessionKeys.DEFAULT_PROJECT_TAG, SessionKeys.BUILD_ID: SessionKeys.build_id()}
	filter.merge(search_filter, true)
	backend.find_completed.connect(_on_find_completed)
	backend.join_completed.connect(_on_join_completed)


## Снять делегаты: после этого сервис больше не реагирует на бэкенд (владелец уничтожается).
func dispose() -> void:
	if _disposed:
		return
	_disposed = true
	if backend.find_completed.is_connected(_on_find_completed):
		backend.find_completed.disconnect(_on_find_completed)
	if backend.join_completed.is_connected(_on_join_completed):
		backend.join_completed.disconnect(_on_join_completed)


func state_name() -> String:
	return NAMES[state]


# ------------------------------------------------------------------ команды интерфейса

func start_search(now_ms: int = -1) -> bool:
	if state == SEARCHING or state == JOINING or state == IN_GAME:
		stats["busy_ignored"] += 1
		return false
	if not backend.is_available():
		_fail("unavailable", "%s недоступен: %s" % [backend.backend_name, backend.unavailable_reason()])
		return false
	var rid := backend.find_sessions(filter)
	if rid < 0:
		_fail("begin_failed", "Не удалось начать поиск (запрос не поставлен в очередь).")
		return false
	stats["finds"] += 1
	_active_rid = rid
	_deadline_ms = _now(now_ms) + FIND_UI_TIMEOUT_MS
	results.clear()
	results_changed.emit(results)
	_set_state(SEARCHING, "Поиск серверов…")
	return true


func join_index(index: int, now_ms: int = -1) -> bool:
	if state == JOINING:
		stats["busy_ignored"] += 1
		return false
	if state != RESULTS_READY or index < 0 or index >= results.size():
		return false
	var r: Dictionary = results[index]
	var rid := backend.join_session(r)
	if rid < 0:
		_fail("begin_failed", "Не удалось начать присоединение.")
		return false
	stats["joins"] += 1
	_joining = r
	_active_rid = rid
	_deadline_ms = _now(now_ms) + JOIN_UI_TIMEOUT_MS
	_set_state(JOINING, "Присоединение к «%s»…" % r.get("name", "?"))
	return true


## Приложение: клиент получил Welcome от сервера — игра началась.
func notify_connected() -> void:
	if state == JOINING:
		_active_rid = -1
		_deadline_ms = -1
		_set_state(IN_GAME, "В игре")


## Приложение: сбой на пути к серверу или обрыв в игре (отказ Welcome, нет ответа, тайм-аут связи).
func notify_failure(code: String, text: String) -> void:
	if state == JOINING or state == IN_GAME:
		_fail(code, text)


## Выход из игры/поиска: локальное состояние сессии очищено, можно искать заново без перезапуска приложения.
func leave() -> void:
	if state == IDLE:
		return
	if state == SEARCHING:
		backend.cancel_find()
	backend.leave_session()
	_active_rid = -1
	_deadline_ms = -1
	_joining = {}
	results.clear()
	results_changed.emit(results)
	_set_state(IDLE, "")


## Вызывать каждый кадр.
func process(now_ms: int = -1) -> void:
	var now := _now(now_ms)
	if _deadline_ms > 0 and now >= _deadline_ms and (state == SEARCHING or state == JOINING):
		if state == SEARCHING:
			backend.cancel_find()
			_fail("timeout", "Поиск не завершился за %d с." % (FIND_UI_TIMEOUT_MS / 1000))
		else:
			backend.leave_session()
			_fail("timeout", "Сервер не ответил на присоединение.")


# ------------------------------------------------------------------ делегаты бэкенда

func _on_find_completed(rid: int, ok: bool, found: Array) -> void:
	if rid != _active_rid or state != SEARCHING:
		stats["stale_ignored"] += 1
		return
	_active_rid = -1
	_deadline_ms = -1
	if not ok:
		_fail("callback_failed", "Поиск завершился с ошибкой (реестр не ответил).")
		return
	var kept: Array = []
	for r in found:
		if SessionKeys.reject_reason(r, filter) != "":
			stats["client_filtered"] += 1
			continue
		var item: Dictionary = r.duplicate(true)
		item["joinable"] = SessionKeys.is_joinable(item.get("meta", {})) == ""
		kept.append(item)
	kept.sort_custom(func(a: Dictionary, b: Dictionary) -> bool:
		if a["joinable"] != b["joinable"]:
			return a["joinable"]
		return String(a["name"]) < String(b["name"]))
	results = kept
	results_changed.emit(results)
	_set_state(RESULTS_READY, ("Найдено серверов: %d" % kept.size()) if not kept.is_empty() else "Серверов не найдено.")


func _on_join_completed(rid: int, ok: bool, status: String, connect_string: String) -> void:
	if rid != _active_rid or state != JOINING:
		stats["stale_ignored"] += 1
		return
	if not ok:
		match status:
			"gone":
				_fail("session_gone", "Сессия исчезла: сервер остановлен или запись устарела.")
			"full":
				_fail("session_full", "Сессия заполнена.")
			"in_progress":
				_fail("in_progress", "На сервере уже идёт матч.")
			_:
				_fail("callback_failed", "Присоединение не удалось (ответ с ошибкой).")
		return
	var addr := SessionKeys.parse_connect_string(connect_string)
	if addr.is_empty():
		_fail("no_connect_string", "Не удалось получить адрес подключения («%s»)." % connect_string)
		return
	_active_rid = -1
	_deadline_ms = _now(-1) + TRAVEL_TIMEOUT_MS
	travel_requested.emit(String(addr[0]), int(addr[1]), _joining)


# ------------------------------------------------------------------ внутреннее

func _now(now_ms: int) -> int:
	return now_ms if now_ms >= 0 else Time.get_ticks_msec()


func _fail(code: String, text: String) -> void:
	last_error = {"code": code, "text": text}
	_active_rid = -1
	_deadline_ms = -1
	_set_state(ERROR, text)


func _set_state(s: int, text: String) -> void:
	if s != state and not (s in _ALLOWED[state]):
		stats["bad_transitions"] += 1
		push_warning("SessionService: недопустимый переход %s -> %s" % [NAMES[state], NAMES[s]])
		return
	state = s
	status_text = text
	state_changed.emit(state, text)

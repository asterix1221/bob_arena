extends SceneTree
## ПР №7: тесты сессионного слоя — ключи метаданных, реестр (в памяти и по реальному UDP), конечный автомат SessionService,
## запоздавшие ответы/тайм-ауты/повторные нажатия, делегаты, SteamBackend на двойнике FakeSteam.
##   godot --headless --path godot -s res://tests/run_session_tests.gd

const FakeSteam := preload("res://tests/fake_steam.gd")

var passed := 0
var failed := 0
var current := ""


func check(cond: bool, msg: String = "") -> void:
	if not cond:
		failed += 1
		print("  FAIL [%s] %s" % [current, msg])


func run(name: String, fn: Callable) -> void:
	current = name
	var before := failed
	fn.call()
	if failed == before:
		passed += 1
		print("  ok   %s" % name)


func _init() -> void:
	run("ключи: строка подключения, сборка, joinable, клиентская отбраковка", t_keys)
	run("реестр: reg/find/join/unreg и фильтры", t_registry_basic)
	run("реестр: TTL, мусор, лимиты, размер ответа, чистка полей", t_registry_limits)
	run("сервис: полный цикл Idle→Searching→ResultsReady→Joining→InGame→Idle и повторный поиск", t_service_happy)
	run("сервис: нет результатов / недоступен / не удалось начать / неуспешный callback", t_service_errors)
	run("сервис: повторное нажатие во время запроса игнорируется", t_service_busy)
	run("сервис: тайм-аут интерфейса отменяет запрос, поздний ответ игнорируется", t_service_stale)
	run("сервис: ошибки присоединения (исчезла, заполнена, идёт матч, нет строки подключения)", t_service_join_errors)
	run("сервис: сбой перехода и обрыв в игре -> Error -> новый поиск", t_service_travel)
	run("сервис: делегаты не накапливаются, dispose их снимает", t_service_delegates)
	run("сервис: клиентская фильтрация чужих проектов и сборок", t_service_filter)
	run("реестр по UDP: сервер публикует, клиент ищет, входит, сервер уничтожает сессию", t_registry_udp)
	run("реестр по UDP: недоступный реестр -> тайм-аут интерфейса -> Error, а не зависание", t_registry_down)
	run("реестр по UDP: сервер перерегистрируется после рестарта реестра (heartbeat)", t_registry_restart)
	run("Steam: без GodotSteam адаптер сообщает «недоступно», проект не падает", t_steam_unavailable)
	run("Steam: сервер — инициализация, метаданные в тегах, публикация, уничтожение", t_steam_server)
	run("Steam: сервер — отказ serverInit и отсутствие методов в другой версии GodotSteam", t_steam_server_fail)
	run("Steam: клиент — поиск, список, строка подключения; теги туда и обратно", t_steam_client)
	print("\n%d тестов, %d провалено" % [passed + failed, failed])
	quit(1 if failed > 0 else 0)


# ------------------------------------------------------------------ помощники

## Бэкенд с ручным управлением ответами — проверяем автомат без сети и времени.
class Scripted extends SessionBackend:
	var available := true
	var refuse_begin := false
	var finds: Array[int] = []
	var joins: Array[int] = []
	var cancelled := 0
	var left := 0

	func _init() -> void:
		backend_name = "scripted"

	func is_available() -> bool:
		return available

	func unavailable_reason() -> String:
		return "нет связи"

	func find_sessions(_f: Dictionary) -> int:
		if refuse_begin:
			return -1
		var r := _new_request_id()
		finds.append(r)
		return r

	func cancel_find() -> void:
		cancelled += 1

	func join_session(_r: Dictionary) -> int:
		if refuse_begin:
			return -1
		var r := _new_request_id()
		joins.append(r)
		return r

	func leave_session() -> void:
		left += 1


func _srv(id: String, name: String, players := 1, phase := "lobby", tag := "", build := "") -> Dictionary:
	return {"id": id, "name": name, "ip": "10.0.0.5", "port": 24680, "source": "test",
		"meta": {SessionKeys.PROJECT_TAG: tag if tag != "" else SessionKeys.DEFAULT_PROJECT_TAG, SessionKeys.BUILD_ID: build if build != "" else SessionKeys.build_id(),
			SessionKeys.MAP_NAME: "Arena", SessionKeys.GAME_MODE: "Deathmatch", SessionKeys.MAX_PLAYERS: "4", SessionKeys.PLAYERS: str(players), SessionKeys.PHASE: phase}}


func _spin(nodes: Array, ms: int, until: Callable = Callable()) -> void:
	var end := Time.get_ticks_msec() + ms
	while Time.get_ticks_msec() < end:
		for n in nodes:
			n.poll(Time.get_ticks_msec())
		if until.is_valid() and until.call():
			return
		OS.delay_msec(2)


func _msg(d: Dictionary) -> PackedByteArray:
	return JSON.stringify(d).to_utf8_buffer()


func _reply(reg: RegistryServer, d: Dictionary, now := 1000, ip := "1.1.1.1") -> Dictionary:
	var r := reg.handle(_msg(d), ip, 5000, now)
	return JSON.parse_string((r[0] as PackedByteArray).get_string_from_utf8()) if not r.is_empty() else {}


# ------------------------------------------------------------------ ключи

func t_keys() -> void:
	check(SessionKeys.parse_connect_string("1.2.3.4:77") == ["1.2.3.4", 77], "ok")
	for bad in ["", "abc", ":5", "a:", "a:0", "a:99999", "a:x"]:
		check(SessionKeys.parse_connect_string(bad).is_empty(), "плохая строка «%s»" % bad)
	check(SessionKeys.build_id() == "proto%d-pr7" % Proto.GAME_PROTO, "build_id")
	check(SessionKeys.is_joinable(_srv("a", "a")["meta"]) == "", "joinable")
	check(SessionKeys.is_joinable(_srv("a", "a", 4)["meta"]) == "full", "full")
	check(SessionKeys.is_joinable(_srv("a", "a", 1, "playing")["meta"]) == "in_progress", "in_progress")
	check(SessionKeys.reject_reason(_srv("a", "a", 1, "lobby", "Other"), {}) == "project_tag", "чужой проект")
	check(SessionKeys.reject_reason(_srv("a", "a", 1, "lobby", "", "old"), {}) == "build_id", "чужая сборка")
	var noaddr := _srv("a", "a")
	noaddr["ip"] = ""
	check(SessionKeys.reject_reason(noaddr, {}) == "bad_address", "нет адреса")


# ------------------------------------------------------------------ реестр в памяти

func t_registry_basic() -> void:
	var reg := RegistryServer.new()
	var info := SessionKeys.make_info("Сервер А", 24680, 1, 4, GC.PHASE_LOBBY, false)
	var ack := _reply(reg, {"t": "reg", "key": "aaaa1111", "name": info["name"], "port": 24680, "meta": info["meta"]})
	check(ack.get("t") == "reg_ack" and ack.get("key") == "aaaa1111", "reg_ack")
	var lst := _reply(reg, {"t": "find", "rid": 7, "filter": {SessionKeys.PROJECT_TAG: SessionKeys.DEFAULT_PROJECT_TAG}})
	check(lst.get("t") == "list" and int(lst["rid"]) == 7 and lst["servers"].size() == 1, "find вернул запись")
	check(lst["servers"][0]["ip"] == "1.1.1.1" and int(lst["servers"][0]["port"]) == 24680, "ip берётся из источника датаграммы")
	check(lst["servers"][0]["name"] == "Сервер А", "кириллица в имени")
	var none := _reply(reg, {"t": "find", "rid": 8, "filter": {SessionKeys.GAME_MODE: "CTF"}})
	check(none["servers"].is_empty(), "фильтр по режиму отсекает")
	var j := _reply(reg, {"t": "join", "rid": 9, "id": "aaaa1111"})
	check(j["ok"] == true and j["connect"] == "1.1.1.1:24680", "join: строка подключения")
	# фаза playing / заполнена
	var m := (info["meta"] as Dictionary).duplicate()
	m[SessionKeys.PHASE] = "playing"
	_reply(reg, {"t": "reg", "key": "aaaa1111", "name": "Сервер А", "port": 24680, "meta": m})
	check(_reply(reg, {"t": "join", "rid": 10, "id": "aaaa1111"})["status"] == "in_progress", "join: матч уже идёт")
	check(_reply(reg, {"t": "find", "rid": 11, "filter": {"joinable": "1"}})["servers"].is_empty(), "joinable=1 скрывает идущий матч")
	m[SessionKeys.PHASE] = "lobby"
	m[SessionKeys.PLAYERS] = "4"
	_reply(reg, {"t": "reg", "key": "aaaa1111", "name": "Сервер А", "port": 24680, "meta": m})
	check(_reply(reg, {"t": "join", "rid": 12, "id": "aaaa1111"})["status"] == "full", "join: заполнена")
	check(_reply(reg, {"t": "join", "rid": 13, "id": "нет_такой"})["status"] == "gone", "join: исчезла")
	# unreg только от того, кто регистрировал
	_reply(reg, {"t": "unreg", "key": "aaaa1111"}, 1000, "9.9.9.9")
	check(reg.entries.has("aaaa1111"), "чужой unreg не удаляет")
	_reply(reg, {"t": "unreg", "key": "aaaa1111"})
	check(not reg.entries.has("aaaa1111"), "свой unreg удаляет")
	# trust_reported_ip
	var r2 := RegistryServer.new()
	r2.trust_reported_ip = true
	_reply(r2, {"t": "reg", "key": "bbbb2222", "name": "B", "port": 1, "ip": "203.0.113.7", "meta": {}})
	check(r2.entries["bbbb2222"]["ip"] == "203.0.113.7", "доверенный ip")
	var r3 := RegistryServer.new()
	_reply(r3, {"t": "reg", "key": "cccc3333", "name": "C", "port": 1, "ip": "203.0.113.7", "meta": {}})
	check(r3.entries["cccc3333"]["ip"] == "1.1.1.1", "по умолчанию поле ip игнорируется (подмена адреса)")


func t_registry_limits() -> void:
	var reg := RegistryServer.new()
	_reply(reg, {"t": "reg", "key": "aaaa1111", "name": "A", "port": 1, "meta": {}}, 1000)
	check(reg.entries.size() == 1, "запись есть")
	reg.expire(1000 + RegistryServer.TTL_MS + 1)
	check(reg.entries.is_empty() and reg.stats["expired"] == 1, "запись исчезла по TTL")
	# мусор
	var bad_before: int = reg.stats["bad"]
	reg.handle(PackedByteArray([1, 2, 3]), "1.1.1.1", 1, 0)
	reg.handle("[1,2]".to_utf8_buffer(), "1.1.1.1", 1, 0)
	reg.handle(_msg({"t": 5}), "1.1.1.1", 1, 0)
	reg.handle(_msg({"t": "reg", "key": "!!", "port": 1}), "1.1.1.1", 1, 0)
	reg.handle(_msg({"t": "reg", "key": "okkey1", "port": 70000}), "1.1.1.1", 1, 0)
	reg.handle(_msg({"t": "reg", "key": "okkey1", "port": "x"}), "1.1.1.1", 1, 0)
	reg.handle(PackedByteArray(), "1.1.1.1", 1, 0)
	var big := PackedByteArray()
	big.resize(RegistryServer.MAX_DATAGRAM + 1)
	reg.handle(big, "1.1.1.1", 1, 0)
	check(reg.stats["bad"] - bad_before == 8 and reg.entries.is_empty(), "8 плохих датаграмм отброшены, записей нет (bad=%d)" % (reg.stats["bad"] - bad_before))
	# не более MAX_PER_IP записей с одного адреса
	for i in 12:
		_reply(reg, {"t": "reg", "key": "key%04d" % i, "name": "n", "port": 1, "meta": {}}, 5000, "2.2.2.2")
	check(reg.entries.size() == RegistryServer.MAX_PER_IP, "лимит записей с одного IP: %d" % reg.entries.size())
	# лимит запросов find
	var answered := 0
	for i in 30:
		if not reg.handle(_msg({"t": "find", "rid": i, "filter": {}}), "3.3.3.3", 1, 7000).is_empty():
			answered += 1
	check(answered == RegistryServer.RATE_LIMIT and reg.stats["rate_limited"] == 10, "rate limit: ответов %d" % answered)
	# размер ответа
	var r2 := RegistryServer.new()
	for i in 40:
		for k in 1:
			r2.entries["k%07d" % i] = {"ip": "10.0.0.%d" % (i % 250), "src_ip": "10.%d.0.1" % i, "port": 24680, "name": "Очень длинное имя сервера номер %d" % i, "meta": _srv("x", "x")["meta"], "seen_ms": 0}
	var raw := r2.handle(_msg({"t": "find", "rid": 1, "filter": {}}), "4.4.4.4", 1, 100)[0] as PackedByteArray
	var parsed: Dictionary = JSON.parse_string(raw.get_string_from_utf8())
	check(raw.size() <= RegistryServer.MAX_DATAGRAM and int(parsed["total"]) == 40 and parsed["servers"].size() < 40, "ответ ≤ %d байт (%d), отдано %d из %d" % [RegistryServer.MAX_DATAGRAM, raw.size(), parsed["servers"].size(), int(parsed["total"])])
	# чистка полей
	var r3 := RegistryServer.new()
	var meta := {}
	for i in 18:
		meta["k%d" % i] = "x".repeat(30)
	_reply(r3, {"t": "reg", "key": "dddd4444", "name": "y".repeat(200), "port": 5, "meta": meta})
	check(r3.entries.has("dddd4444"), "запись принята")
	var e: Dictionary = r3.entries.get("dddd4444", {"name": "", "meta": {}})
	check(e["name"].length() == 64 and e["meta"].size() == 16, "имя обрезано до 64, ключей не больше 16 (%d)" % e["meta"].size())
	_reply(r3, {"t": "reg", "key": "eeee5555", "name": "z", "port": 5, "meta": {"k": "v".repeat(100)}})
	check(String(r3.entries.get("eeee5555", {"meta": {"k": ""}})["meta"]["k"]).length() == 64, "значение обрезано до 64")


# ------------------------------------------------------------------ сервис

func _ready_service(b: Scripted) -> SessionService:
	return SessionService.new(b)


func t_service_happy() -> void:
	var b := Scripted.new()
	var s := SessionService.new(b)
	var states: Array[int] = []
	var travels: Array = []
	s.state_changed.connect(func(st: int, _t: String) -> void: states.append(st))
	s.travel_requested.connect(func(ip: String, port: int, _r: Dictionary) -> void: travels.append([ip, port]))
	check(s.state == SessionService.IDLE, "старт Idle")
	check(s.start_search(0), "поиск начат")
	check(s.state == SessionService.SEARCHING, "Searching")
	b.find_completed.emit(b.finds[0], true, [_srv("b", "Бета", 1), _srv("a", "Альфа", 2), _srv("c", "Игра идёт", 2, "playing")])
	check(s.state == SessionService.RESULTS_READY and s.results.size() == 3, "ResultsReady: 3 результата")
	check(s.results[0]["name"] == "Альфа" and s.results[1]["name"] == "Бета" and not s.results[2]["joinable"], "сортировка: доступные первыми, затем по имени")
	check(s.join_index(0, 0), "присоединение начато")
	check(s.state == SessionService.JOINING, "Joining")
	b.join_completed.emit(b.joins[0], true, "", "10.0.0.5:24680")
	check(travels == [["10.0.0.5", 24680]] and s.state == SessionService.JOINING, "строка подключения получена, ждём Welcome")
	s.notify_connected()
	check(s.state == SessionService.IN_GAME, "InGame")
	s.leave()
	check(s.state == SessionService.IDLE and s.results.is_empty() and b.left == 1, "выход: Idle, результаты очищены, бэкенд уведомлён")
	check(s.start_search(0), "повторный поиск без перезапуска")
	b.find_completed.emit(b.finds[1], true, [_srv("a", "Альфа")])
	check(s.state == SessionService.RESULTS_READY and s.join_index(0, 0), "повторный цикл работает")
	b.join_completed.emit(b.joins[1], true, "", "10.0.0.5:24680")
	s.notify_connected()
	check(s.state == SessionService.IN_GAME and states.count(SessionService.IN_GAME) == 2, "второй заход в игру")
	check(s.stats["bad_transitions"] == 0, "недопустимых переходов не было")


func t_service_errors() -> void:
	var b := Scripted.new()
	var s := SessionService.new(b)
	s.start_search(0)
	b.find_completed.emit(b.finds[0], true, [])
	check(s.state == SessionService.RESULTS_READY and s.results.is_empty() and s.status_text.contains("не найдено"), "пустой результат — не ошибка")
	b.available = false
	check(not s.start_search(0) and s.state == SessionService.ERROR and s.last_error["code"] == "unavailable", "недоступен")
	b.available = true
	b.refuse_begin = true
	check(not s.start_search(0) and s.last_error["code"] == "begin_failed" and s.state == SessionService.ERROR, "не удалось начать")
	b.refuse_begin = false
	check(s.start_search(0) and s.state == SessionService.SEARCHING, "из Error можно искать снова")
	b.find_completed.emit(b.finds[b.finds.size() - 1], false, [])
	check(s.state == SessionService.ERROR and s.last_error["code"] == "callback_failed", "неуспешный callback")
	check(s.start_search(0), "и снова")


func t_service_busy() -> void:
	var b := Scripted.new()
	var s := SessionService.new(b)
	check(s.start_search(0), "первый")
	check(not s.start_search(0) and not s.start_search(0), "повторы игнорируются")
	check(b.finds.size() == 1 and s.stats["busy_ignored"] == 2, "в бэкенд ушёл один запрос, игнорировано 2")
	b.find_completed.emit(b.finds[0], true, [_srv("a", "A")])
	check(s.join_index(0, 0) and not s.join_index(0, 0), "двойное присоединение игнорируется")
	check(b.joins.size() == 1, "один запрос на присоединение")
	check(not s.join_index(5, 0), "индекс вне диапазона")


func t_service_stale() -> void:
	var b := Scripted.new()
	var s := SessionService.new(b)
	s.start_search(1000)
	s.process(1000 + SessionService.FIND_UI_TIMEOUT_MS - 1)
	check(s.state == SessionService.SEARCHING, "до тайм-аута ждём")
	s.process(1000 + SessionService.FIND_UI_TIMEOUT_MS)
	check(s.state == SessionService.ERROR and s.last_error["code"] == "timeout" and b.cancelled >= 1, "тайм-аут -> Error и отмена у бэкенда")
	b.find_completed.emit(b.finds[0], true, [_srv("a", "Поздний")])
	check(s.state == SessionService.ERROR and s.results.is_empty() and s.stats["stale_ignored"] == 1, "поздний ответ ничего не меняет")
	# ответ старого запроса приходит во время нового
	s.start_search(5000)
	b.find_completed.emit(b.finds[0], true, [_srv("old", "Старый")])
	check(s.state == SessionService.SEARCHING and s.stats["stale_ignored"] == 2, "ответ чужого запроса игнорируется")
	b.find_completed.emit(b.finds[1], true, [_srv("new", "Новый")])
	check(s.state == SessionService.RESULTS_READY and s.results[0]["name"] == "Новый", "свежий ответ принят")
	# тайм-аут присоединения
	s.join_index(0, 9000)
	s.process(9000 + SessionService.JOIN_UI_TIMEOUT_MS)
	check(s.state == SessionService.ERROR and s.last_error["code"] == "timeout", "тайм-аут присоединения")
	b.join_completed.emit(b.joins[0], true, "", "10.0.0.5:24680")
	check(s.state == SessionService.ERROR, "поздний JoinSession не переводит в игру")


func t_service_join_errors() -> void:
	var cases := [["gone", "", "session_gone"], ["full", "", "session_full"], ["in_progress", "", "in_progress"], ["error", "", "callback_failed"]]
	for c in cases:
		var b := Scripted.new()
		var s := SessionService.new(b)
		s.start_search(0)
		b.find_completed.emit(b.finds[0], true, [_srv("a", "A")])
		s.join_index(0, 0)
		b.join_completed.emit(b.joins[0], false, c[0], "")
		check(s.state == SessionService.ERROR and s.last_error["code"] == c[2], "статус %s -> %s (%s)" % [c[0], c[2], s.last_error["code"]])
	for bad in ["", "мусор", "1.2.3.4:0", "1.2.3.4:abc"]:
		var b2 := Scripted.new()
		var s2 := SessionService.new(b2)
		s2.start_search(0)
		b2.find_completed.emit(b2.finds[0], true, [_srv("a", "A")])
		s2.join_index(0, 0)
		b2.join_completed.emit(b2.joins[0], true, "", bad)
		check(s2.state == SessionService.ERROR and s2.last_error["code"] == "no_connect_string", "строка «%s» -> no_connect_string" % bad)


func t_service_travel() -> void:
	var b := Scripted.new()
	var s := SessionService.new(b)
	s.start_search(0)
	b.find_completed.emit(b.finds[0], true, [_srv("a", "A")])
	s.join_index(0, 0)
	b.join_completed.emit(b.joins[0], true, "", "10.0.0.5:24680")
	s.notify_failure("travel_failed", "нет ответа сервера")
	check(s.state == SessionService.ERROR and s.last_error["code"] == "travel_failed", "сбой перехода")
	check(s.start_search(0), "можно вернуться к поиску")
	b.find_completed.emit(b.finds[1], true, [_srv("a", "A")])
	s.join_index(0, 0)
	b.join_completed.emit(b.joins[1], true, "", "10.0.0.5:24680")
	s.notify_connected()
	s.notify_failure("disconnected", "связь потеряна")
	check(s.state == SessionService.ERROR and s.last_error["code"] == "disconnected", "обрыв в игре")
	s.notify_connected()
	check(s.state == SessionService.ERROR, "notify_connected вне Joining игнорируется")
	check(s.stats["bad_transitions"] == 0, "переходы корректны")


func t_service_delegates() -> void:
	var b := Scripted.new()
	var s := SessionService.new(b)
	for i in 50:
		s.start_search(0)
		b.find_completed.emit(b.finds[b.finds.size() - 1], true, [_srv("a", "A")])
		s.leave()
	check(b.find_completed.get_connections().size() == 1 and b.join_completed.get_connections().size() == 1, "после 50 поисков по одному обработчику (%d)" % b.find_completed.get_connections().size())
	s.dispose()
	s.dispose()
	check(b.find_completed.get_connections().is_empty() and b.join_completed.get_connections().is_empty(), "dispose снял делегаты")
	var s2 := SessionService.new(b)
	check(b.find_completed.get_connections().size() == 1, "новый владелец подключается заново")
	s2.dispose()


func t_service_filter() -> void:
	var b := Scripted.new()
	var s := SessionService.new(b)
	s.start_search(0)
	b.find_completed.emit(b.finds[0], true, [_srv("a", "Наш"), _srv("b", "Чужой проект", 1, "lobby", "SomeoneElse"), _srv("c", "Старая сборка", 1, "lobby", "", "proto0-old")])
	check(s.results.size() == 1 and s.results[0]["name"] == "Наш" and s.stats["client_filtered"] == 2, "оставлен только свой проект и своя сборка")


# ------------------------------------------------------------------ реестр по реальному UDP

func t_registry_udp() -> void:
	var reg := RegistryServer.new()
	check(reg.listen(27110) == OK, "порт реестра")
	var srv := RegistryBackend.new("127.0.0.1", 27110)
	var cli := RegistryBackend.new("127.0.0.1", 27110)
	check(srv.is_available() and cli.is_available(), "сокеты открыты")
	var created: Array = []
	srv.create_completed.connect(func(rid: int, ok: bool, sid: String) -> void: created.append([rid, ok, sid]))
	var rid := srv.create_session(SessionKeys.make_info("UDP-сервер", 24680, 1, 4, GC.PHASE_LOBBY, false))
	check(rid > 0, "create начат")
	_spin([srv, cli, reg], 1500, func() -> bool: reg.poll(Time.get_ticks_msec()); return not created.is_empty())
	check(created.size() == 1 and created[0][1] == true and created[0][0] == rid, "create_completed(ok)")
	var svc := SessionService.new(cli)
	check(svc.start_search(), "поиск")
	_spin([srv, cli, reg], 1500, func() -> bool: reg.poll(Time.get_ticks_msec()); svc.process(); return svc.state != SessionService.SEARCHING)
	check(svc.state == SessionService.RESULTS_READY and svc.results.size() == 1 and svc.results[0]["name"] == "UDP-сервер", "найден опубликованный сервер")
	var travel: Array = []
	svc.travel_requested.connect(func(ip: String, port: int, _r: Dictionary) -> void: travel.assign([ip, port]))
	check(svc.join_index(0), "присоединение")
	_spin([srv, cli, reg], 1500, func() -> bool: reg.poll(Time.get_ticks_msec()); return not travel.is_empty())
	check(travel == ["127.0.0.1", 24680], "строка подключения 127.0.0.1:24680 (%s)" % [travel])
	# обновление метаданных доходит до клиента
	srv.update_session(SessionKeys.make_info("UDP-сервер", 24680, 3, 4, GC.PHASE_PLAYING, false))
	_spin([srv, cli, reg], 300, func() -> bool: reg.poll(Time.get_ticks_msec()); return false)
	svc.leave()
	svc.start_search()
	_spin([srv, cli, reg], 1500, func() -> bool: reg.poll(Time.get_ticks_msec()); svc.process(); return svc.state != SessionService.SEARCHING)
	check(svc.results.size() == 1 and svc.results[0]["meta"][SessionKeys.PHASE] == "playing" and not svc.results[0]["joinable"], "после update клиент видит PLAYING и joinable=false")
	# штатное уничтожение
	var destroyed: Array = []
	srv.destroy_completed.connect(func(_r: int, ok: bool) -> void: destroyed.append(ok))
	srv.destroy_session()
	_spin([srv, cli, reg], 1500, func() -> bool: reg.poll(Time.get_ticks_msec()); return not destroyed.is_empty())
	check(destroyed == [true] and reg.entries.is_empty(), "destroy подтверждён, запись удалена")
	svc.leave()
	svc.start_search()
	_spin([srv, cli, reg], 1500, func() -> bool: reg.poll(Time.get_ticks_msec()); svc.process(); return svc.state != SessionService.SEARCHING)
	check(svc.state == SessionService.RESULTS_READY and svc.results.is_empty(), "после уничтожения сервер из поиска исчез")
	# destroy без регистрации — тоже асинхронный ответ
	var lone := RegistryBackend.new("127.0.0.1", 27110)
	var got: Array = []
	lone.destroy_completed.connect(func(_r: int, ok: bool) -> void: got.append(ok))
	var r0 := lone.destroy_session()
	check(r0 > 0 and got.is_empty(), "ответ не приходит синхронно")
	lone.poll(Time.get_ticks_msec() + 5)
	check(got == [true], "destroy без сессии -> ok на следующем poll")
	svc.dispose()
	for x in [srv, cli, lone]:
		x.shutdown()
	reg.close()


func t_registry_down() -> void:
	var cli := RegistryBackend.new("127.0.0.1", 27119)       # там никто не слушает
	var svc := SessionService.new(cli)
	check(svc.start_search(0), "запрос поставлен (UDP не знает, что реестра нет)")
	svc.process(SessionService.FIND_UI_TIMEOUT_MS + 1)
	check(svc.state == SessionService.ERROR and svc.last_error["code"] == "timeout", "тайм-аут интерфейса -> Error")
	_spin([cli], 150)
	check(svc.state == SessionService.ERROR and cli._pending.is_empty(), "запрос отменён, зависших операций нет")
	var bad := RegistryBackend.new("host.invalid.", 27119)
	var svc2 := SessionService.new(bad)
	check(not bad.is_available() and not svc2.start_search(0) and svc2.last_error["code"] == "unavailable", "неразрешимое имя -> unavailable")
	svc.dispose()
	svc2.dispose()
	cli.shutdown()


func t_registry_restart() -> void:
	var reg := RegistryServer.new()
	check(reg.listen(27111) == OK, "порт")
	var srv := RegistryBackend.new("127.0.0.1", 27111)
	var done: Array = []
	srv.create_completed.connect(func(_r: int, ok: bool, _s: String) -> void: done.append(ok))
	srv.create_session(SessionKeys.make_info("Рестарт", 24680, 1, 4, GC.PHASE_LOBBY, false))
	_spin([srv], 1500, func() -> bool: reg.poll(Time.get_ticks_msec()); return not done.is_empty())
	check(done == [true] and reg.entries.size() == 1, "зарегистрирован")
	reg.entries.clear()                                        # реестр «перезапустился» и забыл всё
	srv._last_hb_ms = Time.get_ticks_msec() - RegistryBackend.HEARTBEAT_MS - 1
	_spin([srv], 500, func() -> bool: reg.poll(Time.get_ticks_msec()); return reg.entries.size() == 1)
	check(reg.entries.size() == 1, "после heartbeat запись восстановилась без участия сервера-игры")
	srv.shutdown()
	reg.close()


# ------------------------------------------------------------------ Steam (двойник)

func _with_fake(role_singleton: String, fn: Callable) -> void:
	var fake = FakeSteam.new()
	Engine.register_singleton(role_singleton, fake)
	fn.call(fake)
	Engine.unregister_singleton(role_singleton)
	fake.free()


func t_steam_unavailable() -> void:
	var b := SteamBackend.new("server")
	check(not b.is_available() and b.unavailable_reason().contains("SteamServer"), "причина указана: %s" % b.unavailable_reason())
	check(b.create_session({"port": 1}) == -1 and b.find_sessions({}) == -1, "операции не начинаются (-1)")
	b.poll(0)
	var svc := SessionService.new(SteamBackend.new("client"))
	check(not svc.start_search(0) and svc.state == SessionService.ERROR and svc.last_error["code"] == "unavailable", "сервис показывает ошибку, не падает")
	svc.dispose()


func t_steam_server() -> void:
	_with_fake("SteamServer", func(fake) -> void:
		var b := SteamBackend.new("server")
		check(b.is_available(), "синглтон найден")
		var res: Array = []
		b.create_completed.connect(func(rid: int, ok: bool, sid: String) -> void: res.append([rid, ok, sid]))
		var info := SessionKeys.make_info("Steam DS", 24680, 1, 4, GC.PHASE_LOBBY, true)
		var rid := b.create_session(info)
		check(rid > 0 and res.is_empty(), "create асинхронен")
		var names: Array = fake.names()
		check(names.find("serverInitEx") < names.find("logOnAnonymous") and names.has("setDedicatedServer") and names.has("setGameTags"), "порядок: init -> параметры -> logOnAnonymous")
		check(not names.has("setAdvertiseServerActive"), "до входа в Steam сервер не рекламируется")
		var tags: String = ""
		for c in fake.calls:
			if c[0] == "setGameTags":
				tags = c[1]
		check(tags.length() <= 127 and SteamBackend.decode_tags(tags)[SessionKeys.PROJECT_TAG] == SessionKeys.DEFAULT_PROJECT_TAG and SteamBackend.decode_tags(tags)[SessionKeys.ENCRYPT] == "1", "теги ≤127 символов и читаются обратно: %s" % tags)
		check(fake.calls.any(func(c: Array) -> bool: return c[0] == "setKeyValue" and c[1] == SessionKeys.BUILD_ID), "ключи метаданных переданы setKeyValue")
		fake.server_connected.emit()
		b.poll(Time.get_ticks_msec())
		check(res.size() == 1 and res[0][1] == true and res[0][0] == rid and fake.names().has("setAdvertiseServerActive"), "после server_connected: реклама включена, create_completed(ok)")
		b.update_session(SessionKeys.make_info("Steam DS", 24680, 3, 4, GC.PHASE_PLAYING, true))
		check(fake.calls.any(func(c: Array) -> bool: return c[0] == "setGameTags" and String(c[1]).contains("PH=playing")), "update_session обновил теги")
		var gone: Array = []
		b.destroy_completed.connect(func(_r: int, ok: bool) -> void: gone.append(ok))
		b.destroy_session()
		b.poll(Time.get_ticks_msec())
		check(gone == [true] and fake.calls.any(func(c: Array) -> bool: return c[0] == "setAdvertiseServerActive" and c[1] == false) and fake.names().has("logOff"), "destroy: реклама выключена, logOff, подтверждение асинхронно")
		b.shutdown())


func t_steam_server_fail() -> void:
	_with_fake("SteamServer", func(fake) -> void:
		fake.init_status = 1
		var b := SteamBackend.new("server")
		var res: Array = []
		b.create_completed.connect(func(_r: int, ok: bool, _s: String) -> void: res.append(ok))
		check(b.create_session({"port": 24680, "meta": {}}) > 0, "запрос принят")
		b.poll(Time.get_ticks_msec())
		check(res == [false] and b.unavailable_reason().contains("serverInit"), "отказ serverInit -> create_completed(false): %s" % b.unavailable_reason())
		var b2 := SteamBackend.new("server")
		var out: Array = []
		b2.create_completed.connect(func(_r: int, ok: bool, _s: String) -> void: out.append(ok))
		fake.init_status = 0
		b2.create_session({"port": 24680, "meta": {}})
		fake.server_connect_failure.emit(5, false)
		b2.poll(Time.get_ticks_msec())
		check(out == [false], "server_connect_failure -> create_completed(false)")
		b.shutdown()
		b2.shutdown())
	# «другая версия GodotSteam»: почти нет методов
	var src := GDScript.new()
	src.source_code = "extends Object\nsignal server_connected\nfunc run_callbacks():\n\tpass\n"
	src.reload()
	var poor = src.new()
	Engine.register_singleton("SteamServer", poor)
	var b3 := SteamBackend.new("server")
	b3.create_session({"port": 24680, "meta": {}})
	b3.poll(0)
	b3.poll(0)
	check(b3.missing_methods.has("setServerName") and b3.missing_methods.has("logOnAnonymous"), "нехватка методов зафиксирована для диагностики: %s" % [b3.missing_methods])
	check(b3.missing_methods.size() == (b3.missing_methods as Array).duplicate().size() and b3.missing_methods.count("run_callbacks") == 0, "run_callbacks есть, повторы не копятся")
	b3.shutdown()
	Engine.unregister_singleton("SteamServer")


func t_steam_client() -> void:
	_with_fake("Steam", func(fake) -> void:
		var meta: Dictionary = SessionKeys.make_info("Из Steam", 24680, 2, 4, GC.PHASE_LOBBY, false)["meta"]
		fake.servers = [
			{"name": "Из Steam", "ip": "203.0.113.9", "game_port": 24680, "map": "Arena", "game_tags": SteamBackend.encode_tags(meta)},
			{"name": "Чужая игра", "ip": "198.51.100.2", "game_port": 27015, "map": "de_dust", "game_tags": "x=y"},
			{"name": "Без адреса", "ip": "", "game_port": 0, "map": "", "game_tags": ""},
		]
		var b := SteamBackend.new("client")
		var svc := SessionService.new(b)
		check(svc.start_search(0), "поиск начат")
		check(fake.names().has("steamInitEx") and fake.names().has("requestInternetServerList"), "steamInit и запрос списка")
		for i in 3:
			fake.server_responded.emit(42, i)
		check(svc.state == SessionService.SEARCHING, "пока refresh не завершён — Searching")
		fake.refresh_complete.emit(42, 0)
		b.poll(Time.get_ticks_msec())
		check(svc.state == SessionService.RESULTS_READY and svc.results.size() == 1 and svc.results[0]["name"] == "Из Steam", "список: свой сервер есть, чужая игра и запись без адреса отброшены клиентом")
		var travel: Array = []
		svc.travel_requested.connect(func(ip: String, port: int, _r: Dictionary) -> void: travel.assign([ip, port]))
		check(svc.join_index(0, Time.get_ticks_msec()) and travel.is_empty(), "JoinSession асинхронен")
		b.poll(Time.get_ticks_msec())
		check(travel == ["203.0.113.9", 24680], "строка подключения из списка Steam")
		svc.leave()
		svc.start_search(0)
		fake.refresh_complete.emit(42, 0)
		b.poll(Time.get_ticks_msec())
		check(svc.state == SessionService.RESULTS_READY and svc.results.is_empty(), "повторный поиск: список пуст, потому что found очищен (ответов не было)")
		check(fake.get_signal_connection_list("server_responded").size() == 1 and fake.get_signal_connection_list("refresh_complete").size() == 1, "сигналы Steam подключены один раз за все поиски")
		svc.dispose()
		b.shutdown())
	check(SteamBackend.decode_tags("PT=a,B=b,junk,Z=1")["PROJECT_TAG"] == "a" and not SteamBackend.decode_tags("PT=a,B=b,junk,Z=1").has("Z"), "decode_tags терпим к мусору")
	check(SteamBackend.encode_tags({"PROJECT_TAG": "a,b"}).count(",") == 0, "запятая в значении не ломает формат")
	check(SteamBackend.encode_tags({"PROJECT_TAG": "x".repeat(300)}).length() == 127, "тег обрезается до 127 символов")

class_name DedicatedServer
extends Node
## ПР №7: ВЫДЕЛЕННЫЙ сервер (Dedicated Server) — отдельный процесс без локального игрока и без окна: все игроки — удалённые
## клиенты. Тот же авторитетный GameHost, что у хоста-игрока (Listen Server) из ПР №4–6, но без add_local_player и без интерфейса.
## Запуск: `godot --headless --path godot -- --dedicated` или упакованный серверный билд (export_presets.cfg, deploy/).
##
## Что делает сверх GameHost (в тик по таймерам, а не по нажатию кнопки «Старт»):
##  * лобби -> матч автоматически, когда подключено >= min-players и прошло lobby-wait секунд; после матча — возврат в лобби;
##  * публикует сессию (реестр/Steam) после готовности сети, шлёт обновления (число игроков, фаза), повторяет попытку при сбое;
##  * штатная остановка (request_stop): клиентам уходит LEAVE, сессия уничтожается, процесс завершается кодом 0.
##    Сигнал SIGTERM Godot 4.7 не превращает в закрытие окна (процесс просто умирает), поэтому штатный путь — stop-файл
##    (deploy/entrypoint.sh создаёт его по SIGTERM, т.е. `docker stop` останавливает сервер корректно);
##  * файл «жив» (--alive-file) обновляется раз в 5 с — по нему HEALTHCHECK контейнера видит, что главный цикл не завис.

signal stopped

const TICK_STEP := 1.0 / GC.TICK_HZ
const SESSION_UPDATE_S := 3.0
const SESSION_RETRY_S := 5.0
const STOP_GRACE_MS := 1500             # сколько ждём подтверждения уничтожения сессии при остановке
const STOP_FLUSH_MS := 250              # минимум: дать уйти LEAVE клиентам

var cfg: ServerConfig
var link: Link
var udp: UdpLink
var net: NetNode
var host: GameHost
var backend: SessionBackend = null
var quit_on_stop := true                # тесты ставят false
var log_lines: Array[String] = []
var stop_reason := ""
var session_state := "none"             # none | registering | registered | failed | destroyed

var _acc := 0.0
var _lobby_timer := -1.0
var _result_timer := -1.0
var _create_rid := -1
var _destroy_rid := -1
var _retry_in := -1.0
var _update_in := 0.0
var _stop_poll := 0.0
var _alive_in := 0.0
var _status_in := 0.0
var _uptime := 0.0
var _stopping := false
var _stop_started_ms := 0
var _destroy_done := true
var _started := false


## Возвращает false, если сервер не может стартовать (неверные настройки, занят порт) — вызывающий завершает процесс кодом 2.
func start(config: ServerConfig) -> bool:
	cfg = config
	var errs := cfg.validate()
	if not errs.is_empty():
		for e in errs:
			_log("ERROR", "настройки: %s" % e)
		return false
	udp = UdpLink.new(1)
	var err := udp.listen(cfg.port)
	if err != OK:
		_log("ERROR", "не удалось открыть UDP-порт %d (ошибка %d): порт занят?" % [cfg.port, err])
		udp = null
		return false
	link = udp
	_make_backend()
	if cfg.relay and backend is RegistryBackend and backend.is_available():
		# Реле: хост привязывается к реестру по ключу и секрету сессии; игроки за NAT приходят через реестр, остальные — напрямую.
		var rb: RegistryBackend = backend
		link = MultiLink.new(udp, RelayLink.for_host(rb.registry_ip, rb.registry_port, rb.session_key, rb.session_secret))
	net = NetNode.new(link)
	net.encryption = cfg.encrypt
	host = GameHost.new(net, cfg.rng_seed if cfg.rng_seed > 0 else randi())
	host.roster_changed.connect(_on_roster_changed)
	host.phase_changed.connect(_on_phase_changed)
	host.event.connect(_on_event)
	if is_inside_tree():
		get_tree().set_auto_accept_quit(false)      # закрытие окна/запрос выхода обрабатываем сами (штатная остановка)
	_log("INFO", "СТАРТ: выделенный сервер «%s», UDP-порт %d, карта %s, режим %s, сборка %s, шифрование %s, сессия: %s%s, игроков %d..%d" % [
		cfg.server_name, cfg.port, SessionKeys.DEFAULT_MAP, SessionKeys.DEFAULT_MODE, SessionKeys.build_id(),
		"вкл" if cfg.encrypt else "выкл", cfg.session, " + реле" if cfg.relay else "", cfg.min_players, cfg.max_players])
	_log("INFO", "локального игрока нет: все игроки подключаются как удалённые клиенты (Dedicated Server)")
	if backend != null and backend.is_available():
		_register()
	_started = true
	_touch_alive()
	return true


func _make_backend() -> void:
	match cfg.session:
		"registry":
			var hp := SessionKeys.parse_connect_string(cfg.registry)
			backend = RegistryBackend.new(String(hp[0]), int(hp[1]), cfg.public_ip)
		"steam":
			backend = SteamBackend.new("server")
		_:
			return
	backend.create_completed.connect(_on_create_completed)
	backend.destroy_completed.connect(_on_destroy_completed)
	if not backend.is_available():
		_log("ERROR", "сессии (%s) недоступны: %s — сервер работает без публикации, игроки подключаются по адресу" % [cfg.session, backend.unavailable_reason()])
		session_state = "failed"


func _register() -> void:
	session_state = "registering"
	_create_rid = backend.create_session(_info())
	if _create_rid < 0:
		session_state = "failed"
		_retry_in = SESSION_RETRY_S
		_log("ERROR", "не удалось начать публикацию сессии — повтор через %d с" % int(SESSION_RETRY_S))


func _info() -> Dictionary:
	return SessionKeys.make_info(cfg.server_name, cfg.port, host.slots.size(), cfg.max_players, host.phase, cfg.encrypt, cfg.relay)


func _on_create_completed(rid: int, ok: bool, session_id: String) -> void:
	if rid != _create_rid:
		return
	_create_rid = -1
	if ok:
		session_state = "registered"
		_update_in = SESSION_UPDATE_S
		_log("INFO", "СЕССИЯ опубликована (%s), id=%s" % [cfg.session, session_id])
	else:
		session_state = "failed"
		_retry_in = SESSION_RETRY_S
		_log("WARN", "публикация сессии не удалась — повтор через %d с" % int(SESSION_RETRY_S))


func _on_destroy_completed(rid: int, ok: bool) -> void:
	if rid != _destroy_rid:
		return
	_destroy_done = true
	session_state = "destroyed"
	_log("INFO", "СЕССИЯ уничтожена (%s)" % ("подтверждено" if ok else "без подтверждения, запись исчезнет по тайм-ауту"))


# ------------------------------------------------------------------ главный цикл

func _process(dt: float) -> void:
	if not _started:
		return
	var now_ms := Time.get_ticks_msec()
	if backend != null:
		backend.poll(now_ms)
	if _stopping:
		_stop_step(now_ms)
		return
	net.process()
	_acc = minf(_acc + dt, 0.1)
	var n := 0
	while _acc >= TICK_STEP and n < 8:
		_acc -= TICK_STEP
		n += 1
		host.tick_once()
	_lobby_logic(dt)
	_session_logic(dt)
	_housekeeping(dt)


func _lobby_logic(dt: float) -> void:
	match host.phase:
		GC.PHASE_LOBBY:
			_result_timer = -1.0
			if host.slots.size() >= cfg.min_players:
				if _lobby_timer < 0.0:
					_lobby_timer = cfg.lobby_wait_s
					_log("INFO", "ЛОББИ: %d игрок(ов) — матч начнётся через %.0f с" % [host.slots.size(), cfg.lobby_wait_s])
				_lobby_timer -= dt
				if _lobby_timer <= 0.0:
					_lobby_timer = -1.0
					host.start_match()
			elif _lobby_timer >= 0.0:
				_lobby_timer = -1.0
				_log("INFO", "ЛОББИ: игроков меньше %d — отсчёт сброшен" % cfg.min_players)
		GC.PHASE_ENDED:
			if _result_timer < 0.0:
				_result_timer = cfg.result_wait_s
			_result_timer -= dt
			if _result_timer <= 0.0:
				_result_timer = -1.0
				host.rematch()
		_:
			_lobby_timer = -1.0


func _session_logic(dt: float) -> void:
	if backend == null:
		return
	if session_state == "registered":
		_update_in -= dt
		if _update_in <= 0.0:
			_update_in = SESSION_UPDATE_S
			backend.update_session(_info())
	elif session_state == "failed" and _retry_in >= 0.0 and backend.is_available():
		_retry_in -= dt
		if _retry_in <= 0.0:
			_retry_in = -1.0
			_register()


func _housekeeping(dt: float) -> void:
	_uptime += dt
	_stop_poll += dt
	if _stop_poll >= 0.25:
		_stop_poll = 0.0
		if cfg.stop_file != "" and FileAccess.file_exists(cfg.stop_file):
			request_stop("stop-файл %s" % cfg.stop_file)
			return
	_alive_in -= dt
	if _alive_in <= 0.0:
		_alive_in = 5.0
		_touch_alive()
	if cfg.status_every_s > 0.0:
		_status_in -= dt
		if _status_in <= 0.0:
			_status_in = cfg.status_every_s
			_log("INFO", "СТАТУС: аптайм %d с, фаза %s, игроков %d, тик %d, плохих пакетов %d" % [int(_uptime), SessionKeys.phase_name(host.phase), host.slots.size(), host.tick, net.bad_packets])
	if cfg.quit_after_s > 0.0 and _uptime >= cfg.quit_after_s:
		request_stop("--quit-after=%s" % cfg.quit_after_s)


func _touch_alive() -> void:
	if cfg.alive_file == "":
		return
	var f := FileAccess.open(cfg.alive_file, FileAccess.WRITE)
	if f != null:
		f.store_string(str(Time.get_unix_time_from_system()))
		f.close()


# ------------------------------------------------------------------ остановка

func request_stop(reason: String) -> void:
	if _stopping or not _started:
		return
	_stopping = true
	stop_reason = reason
	_stop_started_ms = Time.get_ticks_msec()
	_log("INFO", "ОСТАНОВКА: %s — сообщаем игрокам, уничтожаем сессию" % reason)
	net.broadcast(func(q: int) -> PackedByteArray: return Proto.leave(q, 1), true)
	_destroy_done = true
	if backend != null and backend.is_available() and session_state == "registered":
		_destroy_rid = backend.destroy_session()
		_destroy_done = _destroy_rid < 0


func _stop_step(now_ms: int) -> void:
	net.process()
	var waited := now_ms - _stop_started_ms
	if (waited >= STOP_FLUSH_MS and _destroy_done) or waited >= STOP_GRACE_MS:
		_finish_stop()


func _finish_stop() -> void:
	_started = false
	if backend != null:
		backend.shutdown()
	link.close()
	if cfg.alive_file != "" and FileAccess.file_exists(cfg.alive_file):
		DirAccess.remove_absolute(cfg.alive_file)
	_log("INFO", "ОСТАНОВЛЕН: порт %d закрыт" % cfg.port)
	stopped.emit()
	if quit_on_stop:
		get_tree().quit(0)


func _notification(what: int) -> void:
	if what == NOTIFICATION_WM_CLOSE_REQUEST:
		request_stop("запрос закрытия окна")


# ------------------------------------------------------------------ журнал

func _on_roster_changed() -> void:
	var names: Array[String] = []
	for e in host.roster_entries():
		names.append("#%d %s" % [e[0], (e[3] as PackedByteArray).get_string_from_utf8()])
	_log("INFO", "ИГРОКИ (%d): %s" % [names.size(), ", ".join(names) if not names.is_empty() else "—"])
	if session_state == "registered":
		backend.update_session(_info())


func _on_phase_changed(phase: int) -> void:
	_log("INFO", "ФАЗА: %s" % SessionKeys.phase_name(phase))
	if session_state == "registered":
		backend.update_session(_info())


func _on_event(kind: int, a: int, b: int, _x: int, _y: int, v: int) -> void:
	match kind:
		GC.EV_HIT:
			_log("DEBUG", "удар: #%d -> #%d, урон %d" % [a, b, v])
		GC.EV_DEATH:
			_log("INFO", "СМЕРТЬ: #%d (убийца %s, причина %s)" % [a, "—" if b == GC.NO_PLAYER else "#%d" % b, "падение" if v == 1 else "урон"])
		GC.EV_ROUND_END:
			_log("INFO", "КОНЕЦ РАУНДА: победитель %s" % ("— (ничья)" if a == GC.NO_PLAYER else "#%d" % a))


func _log(level: String, msg: String) -> void:
	var line := "%s [%s] %s" % [Time.get_datetime_string_from_system(true).replace("T", " "), level, msg]
	if log_lines.size() > 400:
		log_lines.remove_at(0)
	log_lines.append(line)
	print(line)

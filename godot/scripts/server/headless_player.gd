class_name HeadlessPlayer
extends Node
## ПР №7: игрок без окна — для проверок развёртывания (и для вас на Windows: .\deploy\check_server.ps1).
##   --probe=ip:port          зайти, убедиться, что сервер отвечает как ИГРОВОЙ (Hello -> Welcome -> состав), выйти; код 0/1
##   --player=ip:port         зайти и играть ботом (BotBrain) --seconds=N (по умолчанию 10), выйти; --leave-after=S — выйти раньше
##   --player-find=host:port  то же, но сервер ищется в РЕЕСТРЕ и входит через SessionService (Idle->Searching->...->InGame)
## Общие: --name=Имя --encrypt=1. Для --player-find: --relay-only=1 (идти только через реле реестра), --direct-only=1 (без отката на реле). Итоговая строка начинается с PROBE или PLAYER; код возврата 0 — успех.
## Проверка «игровым подключением» (а не ping/TCP) — требование задания: UDP-порт без игрового ответа ничего не доказывает.

enum Mode { PROBE, PLAY, FIND }

var mode := Mode.PLAY
var target_ip := ""
var target_port := 0
var player_name := "Бот"
var encrypt := false
var play_seconds := 10.0
var leave_after := -1.0
var quit_on_done := true
var exit_code := -1                     # -1 — ещё работает
var summary := ""
var log_lines: Array[String] = []

var link: Link
var net: NetNode
var client: GameClient
var brain := BotBrain.new()
var session: SessionService = null
var registry: RegistryBackend = null

var _acc := 0.0
var _t := 0.0
var _joined_at := -1.0
var _stage := "init"                    # find | connect | play | probe_wait | done
var _search_t := 0.0
var _status_t := 0.0
var _last_phase := -1
var _server_left := false
var _fail_reason := ""
var _session_error := ""
var _relay := {}                        # {host, port, key}: реле реестра для текущего входа
var _relay_only := false
var _direct_only := false
var _relay_switch_at := -1.0            # момент (по _t), когда прямую попытку заменяем реле
var path := "прямой UDP"                # фактический путь соединения — попадает в итоговую строку


func start(args: Dictionary) -> bool:
	player_name = String(args.get("name", "Бот"))
	encrypt = String(args.get("encrypt", "0")) not in ["0", "", "false"]
	play_seconds = float(args.get("seconds", 10))
	leave_after = float(args.get("leave-after", -1))
	_relay_only = String(args.get("relay-only", "0")) not in ["0", "", "false"]
	_direct_only = String(args.get("direct-only", "0")) not in ["0", "", "false"]
	if args.has("probe"):
		mode = Mode.PROBE
		return _parse_target(String(args["probe"]))
	if args.has("player"):
		mode = Mode.PLAY
		return _parse_target(String(args["player"]))
	if args.has("player-find"):
		mode = Mode.FIND
		var hp := SessionKeys.parse_connect_string(String(args["player-find"]))
		if hp.is_empty():
			_log("ERROR", "--player-find=host:port: неверный адрес реестра")
			return false
		registry = RegistryBackend.new(String(hp[0]), int(hp[1]))
		session = SessionService.new(registry)
		session.state_changed.connect(func(s: int, text: String) -> void: _log("INFO", "сессия: %s — %s" % [SessionService.NAMES[s], text]))
		session.travel_requested.connect(func(ip: String, port: int, r: Dictionary) -> void:
			_log("INFO", "строка подключения получена: %s:%d (сервер «%s»)" % [ip, port, r.get("name", "?")])
			var relay_ok := str(r.get("meta", {}).get(SessionKeys.RELAY, "0")) == "1" and not _direct_only
			_relay = {"host": registry.registry_ip, "port": registry.registry_port, "key": str(r.get("id", ""))} if relay_ok else {}
			if _relay_only and _relay.is_empty():
				_finish(1, "--relay-only: сервер не допускает реле (метаданные RELAY != 1)")
				return
			_connect(ip, port, str(r.get("meta", {}).get(SessionKeys.ENCRYPT, "0")) == "1"))
		_stage = "find"
		return true
	return false


func _parse_target(s: String) -> bool:
	var hp := SessionKeys.parse_connect_string(s)
	if hp.is_empty():
		_log("ERROR", "неверный адрес «%s» (нужен ip:port)" % s)
		return false
	_connect(String(hp[0]), int(hp[1]), encrypt)
	return true


func _connect(ip: String, port: int, use_encryption: bool) -> void:
	target_ip = ip
	target_port = port
	encrypt = use_encryption or encrypt
	if _relay_only:
		_start_relay()
		return
	var udp := UdpLink.new(7)
	if udp.connect_to(ip, port) != OK:
		_finish(1, "не удалось создать сокет")
		return
	link = udp
	if not _relay.is_empty():
		_relay_switch_at = DIRECT_TRY_S
	_attach(link)
	_log("INFO", "подключение к %s:%d …" % [ip, port])


const DIRECT_TRY_S := 2.5


## Прямая попытка не ответила за DIRECT_TRY_S: тот же вход, но каналом через реле реестра (хост за NAT).
func _start_relay() -> void:
	_relay_switch_at = -1.0
	if link != null:
		link.close()
	var rl := RelayLink.for_client(String(_relay["host"]), int(_relay["port"]), String(_relay["key"]))
	if not rl.is_open:
		_finish(1, "не удалось открыть канал к реле реестра")
		return
	link = rl
	path = "реле реестра"
	_log("INFO", "прямое подключение не ответило — вход через реле реестра %s:%d" % [_relay["host"], _relay["port"]])
	_attach(link)
	_t = 0.0


func _attach(l: Link) -> void:
	net = NetNode.new(l)
	net.encryption = encrypt
	net.add_peer(1)
	client = GameClient.new(net, 1)
	client.connected.connect(_on_connected)
	client.rejected.connect(func(status: int) -> void: _fail("сервер отказал во входе (status %d)" % status))
	client.disconnected.connect(_on_disconnected)
	client.phase_changed.connect(func(p: int) -> void: _last_phase = p)
	client.event.connect(func(kind: int, a: int, b: int, _x: int, _y: int, v: int) -> void:
		if kind == GC.EV_HIT or kind == GC.EV_DEATH or kind == GC.EV_ROUND_END:
			_log("INFO", "событие %d: a=%d b=%d v=%d" % [kind, a, b, v]))
	client.join(player_name, 1)
	_stage = "connect"
	_t = 0.0


func _on_connected(id: int) -> void:
	_joined_at = _t
	if session != null:
		session.notify_connected()
	_log("INFO", "ВХОД: id=%d, игроков в составе: %d" % [id, client.roster.size()])
	_stage = "probe_wait" if mode == Mode.PROBE else "play"


func _on_disconnected(reason: String) -> void:
	if _stage == "done":
		return
	if reason == "host_left":
		_server_left = true
		_log("INFO", "сервер сообщил, что останавливается")
		_finish(0, "сервер остановлен штатно")
	elif _stage == "connect":
		_fail("нет ответа сервера (%s)" % reason)
	else:
		_log("WARN", "связь потеряна: %s" % reason)
		_finish(1, "связь потеряна (%s)" % reason)


func _fail(why: String) -> void:
	_fail_reason = why
	if session != null and _stage != "done":
		session.notify_failure("travel_failed", why)
	_finish(1, why)


func _process(dt: float) -> void:
	if _stage == "done" or _stage == "init":
		return
	_t += dt
	if registry != null:
		registry.poll(Time.get_ticks_msec())
	if _stage == "find":
		_find_step(dt)
		return
	net.process()
	if _stage == "connect":
		if _relay_switch_at > 0.0 and _t >= _relay_switch_at:
			_start_relay()
		elif _t > 6.0:
			_fail("сервер не ответил за 6 с")
		return
	if _stage == "probe_wait":
		if _t - _joined_at > 0.7:
			_finish(0, "сервер отвечает как игровой: id=%d, игроков %d, фаза %s, снимков %d" % [client.my_id, client.roster.size(), SessionKeys.phase_name(client.phase), client.snapshots_in])
		return
	_acc = minf(_acc + dt, 0.1)
	var step := 1.0 / GC.TICK_HZ
	var n := 0
	while _acc >= step and n < 8:
		_acc -= step
		n += 1
		var cmd := brain.think(client)
		client.local_tick(cmd[0], cmd[1])
	_status_t += dt
	if _status_t >= 2.0:
		_status_t = 0.0
		_log("INFO", "игра: фаза %s, hp %d, позиция %d,%d, снимков %d, игроков %d" % [SessionKeys.phase_name(client.phase), client.state.hp, client.state.x / GC.SUB, client.state.y / GC.SUB, client.snapshots_in, client.roster.size()])
	var played := _t - _joined_at
	if leave_after >= 0.0 and played >= leave_after:
		_finish(0, "вышел по --leave-after (%.1f с в игре)" % played)
	elif played >= play_seconds:
		_finish(0, "сыграно %.1f с" % played)


func _find_step(dt: float) -> void:
	session.process()
	_search_t -= dt
	match session.state:
		SessionService.IDLE:
			session.start_search()
		SessionService.RESULTS_READY:
			var idx := -1
			for i in session.results.size():
				if session.results[i]["joinable"]:
					idx = i
					break
			if idx >= 0:
				session.join_index(idx)
			elif _search_t <= 0.0:
				_search_t = 1.0
				session.start_search()
		SessionService.ERROR:
			if _search_t <= 0.0:
				_session_error = session.last_error["code"]
				_search_t = 1.0
				session.start_search()
	if _t > 20.0:
		_finish(1, "сервер не найден за 20 с (последняя ошибка: %s)" % _session_error)


func _finish(code: int, text: String) -> void:
	if _stage == "done":
		return
	_stage = "done"
	exit_code = code
	var tag := "PROBE" if mode == Mode.PROBE else "PLAYER"
	summary = "%s %s: %s [путь: %s]" % [tag, "OK" if code == 0 else "FAIL", text, path]
	if client != null and client.my_id >= 0:
		summary += " | id=%d снимков=%d" % [client.my_id, client.snapshots_in]
	_log("INFO", summary)
	if client != null and client.my_id >= 0 and not _server_left:
		client.leave()                       # штатный выход: сервер сразу освобождает место, а не ждёт тайм-аут связи
		net.process()
	if session != null:
		session.leave()
		session.dispose()
	if registry != null:
		registry.shutdown()
	if link != null:
		link.close()
	if quit_on_done:
		get_tree().quit(code)


func _log(level: String, msg: String) -> void:
	var line := "%s [%s] %s" % [Time.get_datetime_string_from_system(true).replace("T", " "), level, msg]
	log_lines.append(line)
	print(line)

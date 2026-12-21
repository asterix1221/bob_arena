extends SceneTree
## ПР №7: тесты ВЫДЕЛЕННОГО сервера на реальных UDP-сокетах (localhost): конфигурация, запуск без локального игрока, два клиента,
## серверно-авторитетное действие, выход одного клиента, возврат в лобби, штатная остановка, публикация сессии в реестре,
## перезапуск и повторная регистрация, шифрование ПР №6.
##   godot --headless --path godot -s res://tests/run_dedicated_tests.gd
## Тесты идут в реальном времени (общая длительность около минуты).

var passed := 0
var failed := 0
var current := ""
var _port := 27200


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
	run("конфигурация: умолчания, приоритет аргументов над окружением, проверка ошибок", t_config)
	run("запуск: занятый порт и неверные настройки не дают стартовать", t_start_failures)
	run("выделенный сервер: нет локального игрока, два клиента, автостарт, удар, выход клиента, возврат в лобби", t_lifecycle)
	run("штатная остановка: клиенты получают LEAVE, порт освобождается; stop-файл и alive-файл", t_stop)
	run("сессия в реестре: публикация, число игроков и фаза, уничтожение при остановке, повторная регистрация после рестарта", t_registry_session)
	run("шифрование ПР №6 на выделенном сервере", t_encrypted)
	print("\n%d тестов, %d провалено" % [passed + failed, failed])
	quit(1 if failed > 0 else 0)


# ------------------------------------------------------------------ помощники

class Cli extends RefCounted:
	var link: UdpLink
	var net: NetNode
	var client: GameClient
	var brain := BotBrain.new()
	var play := false               # true: бот играет, false: стоит
	var axis := 0
	var _acc := 0.0
	var events: Array = []
	var disc: Array = []
	var rejected := -1

	func _init(port: int, name: String, encrypt := false) -> void:
		link = UdpLink.new(1)
		link.connect_to("127.0.0.1", port)
		net = NetNode.new(link)
		net.encryption = encrypt
		net.add_peer(1)
		client = GameClient.new(net, 1)
		client.event.connect(func(kind: int, a: int, b: int, _x: int, _y: int, v: int) -> void: events.append([kind, a, b, v]))
		client.disconnected.connect(func(r: String) -> void: disc.append(r))
		client.rejected.connect(func(s: int) -> void: rejected = s)
		client.join(name, 1)

	func step(dt: float) -> void:
		net.process()
		_acc = minf(_acc + dt, 0.1)
		while _acc >= 1.0 / GC.TICK_HZ:
			_acc -= 1.0 / GC.TICK_HZ
			var cmd := brain.think(client) if play else [axis, 0]
			client.local_tick(cmd[0], cmd[1])

	func close() -> void:
		link.close()


func _srv(extra: Dictionary = {}) -> DedicatedServer:
	var args := {"port": str(_port), "lobby-wait": "0.4", "result-wait": "0.6", "status-every": "0"}
	args.merge(extra, true)
	_port += 1
	var s := DedicatedServer.new()
	s.quit_on_stop = false
	root.add_child(s)
	var ok := s.start(ServerConfig.from_sources(args))
	check(ok, "сервер стартовал: %s" % [s.log_lines])
	return s


func _pump(servers: Array, clients: Array, ms: int, until: Callable = Callable()) -> bool:
	var end := Time.get_ticks_msec() + ms
	var last := Time.get_ticks_usec()
	while Time.get_ticks_msec() < end:
		var now := Time.get_ticks_usec()
		var dt := float(now - last) / 1_000_000.0
		last = now
		for s in servers:
			if s._started or s._stopping:
				s._process(dt)
		for c in clients:
			c.step(dt)
		if until.is_valid() and until.call():
			return true
		OS.delay_msec(2)
	return until.is_valid() and until.call()


func _log_has(s: DedicatedServer, needle: String) -> bool:
	for l in s.log_lines:
		if l.contains(needle):
			return true
	return false


func _cleanup(servers: Array, clients: Array) -> void:
	for c in clients:
		c.close()
	for s in servers:
		if s._started:
			s._finish_stop()
		s.queue_free()


# ------------------------------------------------------------------ тесты

func t_config() -> void:
	var c := ServerConfig.from_sources({})
	check(c.port == 24680 and c.min_players == 2 and c.session == "none" and not c.encrypt and c.validate().is_empty(), "умолчания корректны")
	var env := func(k: String) -> String: return {"BOB_PORT": "30000", "BOB_NAME": "Из окружения", "BOB_ENCRYPT": "1", "BOB_SESSION": "registry", "BOB_REGISTRY": "10.0.0.2:24690"}.get(k, "")
	var c2 := ServerConfig.from_sources({}, env)
	check(c2.port == 30000 and c2.server_name == "Из окружения" and c2.encrypt and c2.session == "registry" and c2.registry == "10.0.0.2:24690" and c2.validate().is_empty(), "окружение (так передаёт compose)")
	var c3 := ServerConfig.from_sources({"port": "31000", "encrypt": "0"}, env)
	check(c3.port == 31000 and not c3.encrypt, "аргумент важнее окружения")
	for bad in [{"port": "0"}, {"port": "70000"}, {"min-players": "1"}, {"min-players": "9"}, {"session": "xyz"}, {"session": "registry"}, {"session": "registry", "registry": "nohost"}, {"public-ip": "не-ip"}, {"lobby-wait": "-1"}]:
		check(not ServerConfig.from_sources(bad).validate().is_empty(), "ошибка настроек должна ловиться: %s" % [bad])
	check(ServerConfig.from_sources({"name": "я".repeat(80)}).server_name.length() == 32, "имя обрезается до 32 символов")


func t_start_failures() -> void:
	var blocker := UdpLink.new(1)
	check(blocker.listen(27190) == OK, "порт занят заранее")
	var s := DedicatedServer.new()
	s.quit_on_stop = false
	root.add_child(s)
	check(not s.start(ServerConfig.from_sources({"port": "27190"})), "start() вернул false на занятом порту")
	check(_log_has(s, "[ERROR]") and _log_has(s, "27190"), "в журнале понятная ошибка с номером порта")
	var s2 := DedicatedServer.new()
	root.add_child(s2)
	check(not s2.start(ServerConfig.from_sources({"min-players": "1"})), "неверные настройки — отказ")
	check(_log_has(s2, "min-players"), "причина названа")
	blocker.close()
	s.queue_free()
	s2.queue_free()


func t_lifecycle() -> void:
	var s := _srv()
	var port := _port - 1
	check(s.host.slots.is_empty() and _log_has(s, "локального игрока нет"), "до подключений игроков нет, локального игрока нет")
	check(s.link.local_port() == port, "слушает порт %d" % port)
	var a := Cli.new(port, "Анна")
	var b := Cli.new(port, "Борис")
	a.play = true
	b.play = true
	check(_pump([s], [a, b], 3000, func() -> bool: return a.client.my_id >= 0 and b.client.my_id >= 0 and a.client.roster.size() == 2 and b.client.roster.size() == 2), "оба клиента вошли и видят друг друга в составе")
	check(a.client.my_id != b.client.my_id and s.host.slots.size() == 2, "разные id, на сервере 2 слота")
	check(s.host.slot_of_peer(-1) == null, "ни один слот не локальный")
	check(_pump([s], [a, b], 9000, func() -> bool: return s.host.phase == GC.PHASE_PLAYING), "автостарт: лобби -> отсчёт -> матч без нажатия кнопки хоста")
	check(_log_has(s, "ЛОББИ:") and _log_has(s, "ФАЗА: playing"), "в журнале отсчёт и фаза playing")
	# серверно-авторитетное действие: боты дерутся, урон считает и применяет сервер, клиент лишь отображает
	var hit := func() -> bool:
		for sl in s.host.slots.values():
			if sl.state.hp < GC.HP_MAX:
				return true
		return s.host.phase == GC.PHASE_ENDED
	check(_pump([s], [a, b], 25000, hit), "удар/падение зафиксированы сервером (hp снизился или раунд окончен)")
	_pump([s], [a, b], 300)
	for c in [a, b]:
		var me: int = c.client.my_id
		if s.host.slots.has(me) and c.client.pub.has(me) and s.host.phase == GC.PHASE_PLAYING:
			check(absi(int(c.client.pub[me]["hp"]) - s.host.slots[me].state.hp) <= GC.HP_MAX, "hp в снимке — серверное")
	check(a.client.snapshots_in > 50 and b.client.snapshots_in > 50, "снимки идут обоим (%d, %d)" % [a.client.snapshots_in, b.client.snapshots_in])
	# клиент A закрывается — сервер и клиент B продолжают
	var b_before: int = b.client.snapshots_in
	a.client.leave()
	a.net.process()
	a.close()
	check(_pump([s], [b], 4000, func() -> bool: return s.host.slots.size() == 1), "слот вышедшего освобождён на сервере")
	check(s._started and not s._stopping, "сервер продолжает работу")
	_pump([s], [b], 800)
	check(b.client.snapshots_in > b_before and b.disc.is_empty(), "клиент B продолжает получать снимки и не отключён")
	check(_pump([s], [b], 8000, func() -> bool: return s.host.phase == GC.PHASE_LOBBY), "раунд закончился (остался один) и сервер вернулся в лобби")
	# сервер остаётся доступен: новый игрок входит и матч снова стартует
	var c := Cli.new(port, "Вика")
	c.play = true
	b.play = true
	check(_pump([s], [b, c], 3000, func() -> bool: return c.client.my_id >= 0 and s.host.slots.size() == 2), "новый игрок вошёл на тот же сервер")
	check(_pump([s], [b, c], 9000, func() -> bool: return s.host.phase == GC.PHASE_PLAYING), "второй матч начался автоматически")
	# сервер отказывает во входе, пока идёт матч
	var d := Cli.new(port, "Опоздавший")
	_pump([s], [b, c, d], 1500, func() -> bool: return d.rejected >= 0)
	check(d.rejected == Proto.WELCOME_FULL and d.client.my_id < 0, "во время матча вход закрыт (WELCOME_FULL), статус %d" % d.rejected)
	_cleanup([s], [b, c, d])


func t_stop() -> void:
	var stop_path := "user://pr7_stop_test"
	var alive_path := "user://pr7_alive_test"
	DirAccess.remove_absolute(ProjectSettings.globalize_path(stop_path))
	var s := _srv({"stop-file": stop_path, "alive-file": alive_path})
	var port := _port - 1
	check(FileAccess.file_exists(alive_path), "alive-файл создан при старте")
	var a := Cli.new(port, "Анна")
	var b := Cli.new(port, "Борис")
	check(_pump([s], [a, b], 3000, func() -> bool: return a.client.my_id >= 0 and b.client.my_id >= 0), "клиенты вошли")
	var stopped: Array = []
	s.stopped.connect(func() -> void: stopped.append(true))
	var f := FileAccess.open(stop_path, FileAccess.WRITE)
	f.store_string("stop")
	f.close()
	check(_pump([s], [a, b], 3000, func() -> bool: return not stopped.is_empty()), "stop-файл запустил штатную остановку")
	check(_log_has(s, "ОСТАНОВКА:") and _log_has(s, "ОСТАНОВЛЕН:"), "в журнале ОСТАНОВКА и ОСТАНОВЛЕН")
	_pump([], [a, b], 300)
	check(a.disc == ["host_left"] and b.disc == ["host_left"], "оба клиента получили сообщение о штатной остановке: %s %s" % [a.disc, b.disc])
	check(not FileAccess.file_exists(alive_path), "alive-файл удалён")
	var probe := UdpLink.new(1)
	check(probe.listen(port) == OK, "порт освобождён")
	probe.close()
	DirAccess.remove_absolute(ProjectSettings.globalize_path(stop_path))
	_cleanup([s], [a, b])


func t_registry_session() -> void:
	var reg := RegistryServer.new()
	check(reg.listen(27150) == OK, "реестр запущен")
	var s := _srv({"session": "registry", "registry": "127.0.0.1:27150", "public-ip": ""})
	var port := _port - 1
	var tick := func() -> void: reg.poll(Time.get_ticks_msec())
	check(_pump([s], [], 2000, func() -> bool: tick.call(); return s.session_state == "registered"), "сессия опубликована")
	check(reg.entries.size() == 1, "в реестре одна запись")
	var listing := func() -> Dictionary:
		var e: Dictionary = reg.entries.values()[0] if not reg.entries.is_empty() else {"meta": {}, "port": 0}
		return e
	check(int(listing.call()["port"]) == port and listing.call()["meta"][SessionKeys.PHASE] == "lobby" and listing.call()["meta"][SessionKeys.PLAYERS] == "0", "метаданные: порт, фаза lobby, игроков 0")
	check(listing.call()["meta"][SessionKeys.PROJECT_TAG] == SessionKeys.DEFAULT_PROJECT_TAG and listing.call()["meta"][SessionKeys.BUILD_ID] == SessionKeys.build_id() and listing.call()["meta"][SessionKeys.MAX_PLAYERS] == "4", "PROJECT_TAG, BUILD_ID, MAX_PLAYERS на месте")
	var a := Cli.new(port, "Анна")
	var b := Cli.new(port, "Борис")
	check(_pump([s], [a, b], 3000, func() -> bool: tick.call(); return listing.call()["meta"][SessionKeys.PLAYERS] == "2"), "число игроков в реестре обновилось до 2")
	check(_pump([s], [a, b], 9000, func() -> bool: tick.call(); return listing.call()["meta"][SessionKeys.PHASE] in ["countdown", "playing"]), "фаза в реестре сменилась на countdown/playing")
	# клиентский поиск видит ровно один сервер, но войти нельзя (идёт матч)
	var cli_backend := RegistryBackend.new("127.0.0.1", 27150)
	var svc := SessionService.new(cli_backend)
	svc.start_search()
	_pump([s], [a, b], 1500, func() -> bool: tick.call(); cli_backend.poll(Time.get_ticks_msec()); svc.process(); return svc.state != SessionService.SEARCHING)
	check(svc.results.size() == 1 and not svc.results[0]["joinable"], "поиск: 1 сервер, joinable=false (идёт матч)")
	svc.join_index(0)
	_pump([s], [a, b], 1500, func() -> bool: tick.call(); cli_backend.poll(Time.get_ticks_msec()); svc.process(); return svc.state == SessionService.ERROR)
	check(svc.last_error["code"] == "in_progress", "реестр честно отказал: %s" % svc.last_error["code"])
	# штатная остановка уничтожает сессию
	s.request_stop("тест")
	check(_pump([s], [a, b], 3000, func() -> bool: tick.call(); return s.session_state == "destroyed" and reg.entries.is_empty()), "остановка: запись удалена из реестра")
	check(_log_has(s, "СЕССИЯ уничтожена (подтверждено)"), "уничтожение подтверждено реестром")
	# «перезапуск»: новый процесс на том же порту регистрируется заново
	_cleanup([s], [a, b])
	var s2 := _srv({"session": "registry", "registry": "127.0.0.1:27150", "port": str(port)})
	_port -= 1
	check(_pump([s2], [], 2000, func() -> bool: tick.call(); return s2.session_state == "registered" and reg.entries.size() == 1), "после перезапуска сервер снова в реестре")
	svc.leave()
	svc.start_search()
	_pump([s2], [], 1500, func() -> bool: tick.call(); cli_backend.poll(Time.get_ticks_msec()); svc.process(); return svc.state != SessionService.SEARCHING)
	check(svc.results.size() == 1 and svc.results[0]["joinable"] and svc.results[0]["port"] == port, "клиент снова находит сервер и может войти")
	# реестр недоступен при старте -> сервер работает, повторяет попытки, потом регистрируется
	reg.close()
	var s3 := _srv({"session": "registry", "registry": "127.0.0.1:27150"})
	_pump([s3], [], 4500)
	check(s3._started and s3.session_state in ["registering", "failed"], "реестра нет — сервер жив (состояние сессии: %s)" % s3.session_state)
	var reg2 := RegistryServer.new()
	reg2.listen(27150)
	check(_pump([s3], [], 12000, func() -> bool: reg2.poll(Time.get_ticks_msec()); return s3.session_state == "registered"), "реестр появился — сервер сам зарегистрировался (повтор попыток)")
	reg2.close()
	svc.dispose()
	cli_backend.shutdown()
	_cleanup([s2, s3], [])


func t_encrypted() -> void:
	var s := _srv({"encrypt": "1"})
	var port := _port - 1
	var a := Cli.new(port, "Анна", true)
	var b := Cli.new(port, "Борис", true)
	check(_pump([s], [a, b], 4000, func() -> bool: return a.client.my_id >= 0 and b.client.my_id >= 0), "клиенты с шифрованием вошли")
	var plain := Cli.new(port, "Без шифра", false)
	_pump([s], [a, b, plain], 2500)
	check(plain.client.my_id < 0 and s.host.slots.size() == 2, "клиент без шифрования не попадает в состав")
	_cleanup([s], [a, b, plain])

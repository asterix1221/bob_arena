extends SceneTree
## ПР №7 (связь из разных сетей): тесты реле реестра. Логика реле проверяется в памяти (handle_relay), а полный путь — на реальных
## UDP-сокетах localhost: хост-сервер и игроки, которые ходят ТОЛЬКО через реестр, как игроки за NAT.
##   godot --headless --path godot -s res://tests/run_relay_tests.gd

var passed := 0
var failed := 0
var current := ""
var _port := 27600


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
	print("== Реле реестра ==")
	run("протокол: привязка хоста по секрету, чужой секрет и неизвестная сессия отклонены", t_host_bind)
	run("протокол: клиент, пересылка туда и обратно, номера клиентов, посторонние пакеты отбрасываются", t_forwarding)
	run("протокол: лимиты (клиентов на сессию, пакетов в секунду, размер) и устаревание привязок", t_limits)
	run("реестр: секрет не попадает в список, перерегистрация записи чужим секретом отклонена", t_secret)
	run("игра через реле: игрок «за NAT» (только реле) + игрок напрямую на одном сервере", t_game_via_relay)
	run("игра через реле с шифрованием ПР №6", t_encrypted_relay)
	run("откат на реле: прямой адрес недоступен (чёрная дыра), вход проходит через реле", t_fallback)
	run("хост-игрок публикует игру (Listen Server + реле), друг из «другой сети» входит через реестр", t_listen_host)
	print("\n%d тестов, %d провалено" % [passed + failed, failed])
	quit(1 if failed > 0 else 0)


# ------------------------------------------------------------------ протокол (в памяти)

func _bind_host(r: RegistryServer, key: String, secret: String, ip := "10.0.0.1", port := 5000, now := 1000) -> Array:
	var pkt := PackedByteArray([RelayLink.MAGIC, RelayLink.T_HOST_BIND, key.length()])
	pkt.append_array(key.to_utf8_buffer())
	pkt.append(secret.length())
	pkt.append_array(secret.to_utf8_buffer())
	return r.handle_relay(pkt, ip, port, now)


func _bind_client(r: RegistryServer, key: String, ip: String, port: int, now := 1000) -> Array:
	var pkt := PackedByteArray([RelayLink.MAGIC, RelayLink.T_CLIENT_BIND, key.length()])
	pkt.append_array(key.to_utf8_buffer())
	return r.handle_relay(pkt, ip, port, now)


func _reg(r: RegistryServer, key: String, secret: String, now := 1000, src := "10.0.0.1") -> Array:
	var msg := {"t": "reg", "key": key, "secret": secret, "name": "S", "port": 24680, "meta": {"PHASE": "lobby", "PLAYERS": "0", "MAX_PLAYERS": "4"}}
	return r.handle(JSON.stringify(msg).to_utf8_buffer(), src, 1, now)


func _type(out: Array, i := 0) -> int:
	return int(out[i]["data"][1]) if out.size() > i else -1


func t_host_bind() -> void:
	var r := RegistryServer.new()
	check(_type(_bind_host(r, "abcd1234", "sec")) == RelayLink.T_ERROR, "неизвестная сессия должна дать ERROR")
	_reg(r, "abcd1234", "topsecret")
	var out := _bind_host(r, "abcd1234", "wrong")
	check(_type(out) == RelayLink.T_ERROR and int(out[0]["data"][2]) == 2, "неверный секрет должен дать ERROR 2")
	out = _bind_host(r, "abcd1234", "topsecret")
	check(_type(out) == RelayLink.T_BOUND, "верный секрет — BOUND")
	_reg(r, "nosecret1", "")
	check(_type(_bind_host(r, "nosecret1", "")) == RelayLink.T_ERROR, "запись без секрета не может открыть реле")


func t_forwarding() -> void:
	var r := RegistryServer.new()
	_reg(r, "abcd1234", "s3")
	check(_type(_bind_client(r, "abcd1234", "20.0.0.2", 7000)) == RelayLink.T_ERROR, "клиент до привязки хоста должен получить ERROR")
	_bind_host(r, "abcd1234", "s3", "10.0.0.1", 5000)
	var out := _bind_client(r, "abcd1234", "20.0.0.2", 7000)
	check(_type(out) == RelayLink.T_BOUND and out[0]["data"].size() == 4, "клиент получает BOUND с номером")
	var cid_a := (int(out[0]["data"][2]) << 8) | int(out[0]["data"][3])
	var out2 := _bind_client(r, "abcd1234", "30.0.0.3", 7001)
	var cid_b := (int(out2[0]["data"][2]) << 8) | int(out2[0]["data"][3])
	check(cid_a != cid_b and cid_a > 0 and cid_b > 0, "у клиентов разные номера")
	check(_type(_bind_client(r, "abcd1234", "20.0.0.2", 7000)) == RelayLink.T_BOUND and r.relay["abcd1234"]["clients"].size() == 2, "повторная привязка того же адреса — тот же клиент")
	# клиент -> хост
	var payload := PackedByteArray([1, 2, 3, 4, 5])
	var pkt := PackedByteArray([RelayLink.MAGIC, RelayLink.T_DATA_C2H])
	pkt.append_array(payload)
	var fwd := r.handle_relay(pkt, "20.0.0.2", 7000, 1100)
	check(fwd.size() == 1 and fwd[0]["ip"] == "10.0.0.1" and fwd[0]["port"] == 5000, "данные клиента уходят хосту")
	var d: PackedByteArray = fwd[0]["data"]
	check(((int(d[2]) << 8) | int(d[3])) == cid_a and d.slice(4) == payload, "хост видит номер клиента и неизменный payload")
	# хост -> клиент Б (не А)
	var back := PackedByteArray([RelayLink.MAGIC, RelayLink.T_DATA_H2C, (cid_b >> 8) & 255, cid_b & 255, 9, 8, 7])
	var rep := r.handle_relay(back, "10.0.0.1", 5000, 1100)
	check(rep.size() == 1 and rep[0]["ip"] == "30.0.0.3" and rep[0]["port"] == 7001 and rep[0]["data"].slice(2) == PackedByteArray([9, 8, 7]), "данные хоста уходят именно клиенту Б")
	# посторонние
	check(r.handle_relay(pkt, "99.9.9.9", 1, 1100).is_empty(), "данные от непривязанного адреса отбрасываются")
	check(r.handle_relay(back, "99.9.9.9", 1, 1100).is_empty(), "данные «от хоста» с чужого адреса отбрасываются")


func t_limits() -> void:
	var r := RegistryServer.new()
	_reg(r, "abcd1234", "s3")
	_bind_host(r, "abcd1234", "s3")
	for i in RegistryServer.RELAY_MAX_CLIENTS:
		check(_type(_bind_client(r, "abcd1234", "20.0.%d.2" % i, 7000)) == RelayLink.T_BOUND, "клиент %d принят" % i)
	var out := _bind_client(r, "abcd1234", "21.0.0.2", 7000)
	check(_type(out) == RelayLink.T_ERROR and int(out[0]["data"][2]) == 3, "сверх лимита клиентов — ERROR 3")
	var pkt := PackedByteArray([RelayLink.MAGIC, RelayLink.T_DATA_C2H, 1])
	var passed_n := 0
	for i in RegistryServer.RELAY_PPS + 50:
		passed_n += r.handle_relay(pkt, "20.0.0.2", 7000, 2000).size()
	check(passed_n == RegistryServer.RELAY_PPS, "лимит пакетов в секунду: пропущено %d" % passed_n)
	check(r.handle_relay(pkt, "20.0.0.2", 7000, 3100).size() == 1, "в новом окне лимит сброшен")
	var big := PackedByteArray([RelayLink.MAGIC, RelayLink.T_DATA_C2H])
	big.resize(RegistryServer.RELAY_MAX_PAYLOAD + 100)
	check(r.handle_relay(big, "20.0.0.2", 7000, 3200).is_empty(), "слишком большая датаграмма отбрасывается")
	# устаревание: хост замолчал — новый клиент не привязывается, старые привязки чистятся
	r.expire(3000 + RegistryServer.RELAY_HOST_TTL_MS + 100)
	check(String(r.relay["abcd1234"]["host_ip"]) == "", "привязка хоста устарела")
	check(_type(_bind_client(r, "abcd1234", "22.0.0.2", 7000, 3000 + RegistryServer.RELAY_HOST_TTL_MS + 200)) == RelayLink.T_ERROR, "клиент без живого хоста получает ERROR")
	r.expire(3000 + RegistryServer.RELAY_CLIENT_TTL_MS + 500)
	check(not r.relay.has("abcd1234") or r.relay["abcd1234"]["clients"].is_empty(), "неактивные клиенты удалены")


func t_secret() -> void:
	var r := RegistryServer.new()
	_reg(r, "abcd1234", "mine")
	var find := r.handle(JSON.stringify({"t": "find", "rid": 1, "filter": {}}).to_utf8_buffer(), "1.1.1.1", 1, 1000)
	check(find.size() == 1 and not (find[0] as PackedByteArray).get_string_from_utf8().contains("mine"), "секрет не утекает в список серверов")
	check(_reg(r, "abcd1234", "stolen", 1100, "6.6.6.6").is_empty(), "чужая перерегистрация записи с секретом отклонена")
	check(r.entries["abcd1234"]["secret"] == "mine" and r.entries["abcd1234"]["src_ip"] == "10.0.0.1", "запись осталась за владельцем")
	check(not _reg(r, "abcd1234", "mine", 1200).is_empty(), "владелец перерегистрируется (сердцебиение)")


# ------------------------------------------------------------------ реальные сокеты

class Cli extends RefCounted:
	var link: Link
	var net: NetNode
	var client: GameClient
	var brain := BotBrain.new()
	var play := true
	var _acc := 0.0
	var disc: Array = []

	func _init(l: Link, name: String, encrypt := false) -> void:
		link = l
		net = NetNode.new(link)
		net.encryption = encrypt
		net.add_peer(1)
		client = GameClient.new(net, 1)
		client.disconnected.connect(func(r: String) -> void: disc.append(r))
		client.join(name, 1)

	func step(dt: float) -> void:
		net.process()
		_acc = minf(_acc + dt, 0.1)
		while _acc >= 1.0 / GC.TICK_HZ:
			_acc -= 1.0 / GC.TICK_HZ
			var cmd := brain.think(client) if play else [0, 0]
			client.local_tick(cmd[0], cmd[1])


func _pump(things: Array, ms: int, until: Callable = Callable()) -> bool:
	var end := Time.get_ticks_msec() + ms
	var last := Time.get_ticks_usec()
	while Time.get_ticks_msec() < end:
		var now := Time.get_ticks_usec()
		var dt := float(now - last) / 1_000_000.0
		last = now
		for t in things:
			if t is RegistryServer:
				t.poll(Time.get_ticks_msec())
			elif t is DedicatedServer:
				if t._started or t._stopping:
					t._process(dt)
			elif t is HeadlessPlayer:
				if t.exit_code < 0:
					t._process(dt)
			else:
				t.step(dt)
		if until.is_valid() and until.call():
			return true
		OS.delay_msec(2)
	return until.is_valid() and until.call()


func _registry() -> RegistryServer:
	var r := RegistryServer.new()
	r.trust_reported_ip = true
	var port := _port
	_port += 1
	check(r.listen(port) == OK, "реестр слушает")
	return r


func _server(reg_port: int, extra := {}) -> DedicatedServer:
	var args := {"port": str(_port), "lobby-wait": "0.5", "result-wait": "0.8", "status-every": "0", "session": "registry",
		"registry": "127.0.0.1:%d" % reg_port, "relay": "1", "public-ip": "127.0.0.1"}
	args.merge(extra, true)
	_port += 1
	var s := DedicatedServer.new()
	s.quit_on_stop = false
	root.add_child(s)
	check(s.start(ServerConfig.from_sources(args)), "сервер стартовал: %s" % [s.log_lines])
	return s


func _relay_cli(reg: RegistryServer, s: DedicatedServer, name: String, encrypt := false) -> Cli:
	var l := RelayLink.for_client("127.0.0.1", reg.local_port(), (s.backend as RegistryBackend).session_key)
	return Cli.new(l, name, encrypt)


func _direct_cli(s: DedicatedServer, name: String, encrypt := false) -> Cli:
	var l := UdpLink.new(1)
	l.connect_to("127.0.0.1", s.cfg.port)
	return Cli.new(l, name, encrypt)


func t_game_via_relay() -> void:
	var reg := _registry()
	var s := _server(reg.local_port())
	check(_pump([reg, s], 3000, func() -> bool: return s.session_state == "registered"), "сессия опубликована")
	var a := _relay_cli(reg, s, "ЗаNAT")
	var b := _direct_cli(s, "Напрямую")
	check(_pump([reg, s, a, b], 4000, func() -> bool: return a.client.my_id >= 0 and b.client.my_id >= 0), "оба вошли")
	check(a.client.roster.size() == 2 and b.client.roster.size() == 2, "оба видят двоих (a=%d b=%d)" % [a.client.roster.size(), b.client.roster.size()])
	check(_pump([reg, s, a, b], 6000, func() -> bool: return a.client.phase == GC.PHASE_PLAYING and b.client.phase == GC.PHASE_PLAYING), "сервер сам начал матч")
	var sa := a.client.snapshots_in
	var sb := b.client.snapshots_in
	_pump([reg, s, a, b], 1500)
	check(a.client.snapshots_in > sa + 20, "игрок через реле получает снимки (+%d)" % (a.client.snapshots_in - sa))
	check(b.client.snapshots_in > sb + 20, "игрок напрямую получает снимки")
	check(s.link is MultiLink and (s.link as MultiLink).sent_via_relay > 0, "сервер реально слал пакеты через реле")
	check(reg.relay_stats["c2h"] > 0 and reg.relay_stats["h2c"] > 0, "реестр пересылал в обе стороны: %s" % [reg.relay_stats])
	# выход игрока «за NAT» не ломает сервер и второго игрока
	a.net.broadcast(func(q: int) -> PackedByteArray: return Proto.leave(q, 0), true)
	a.link.close()
	_pump([reg, s, b], 2500)
	check(s._started and b.disc.is_empty(), "после выхода игрока через реле сервер и второй игрок живы")
	b.link.close()
	s.request_stop("тест")
	_pump([reg, s], 800, func() -> bool: return not s._started)
	reg.close()


func t_encrypted_relay() -> void:
	var reg := _registry()
	var s := _server(reg.local_port(), {"encrypt": "1"})
	_pump([reg, s], 2000, func() -> bool: return s.session_state == "registered")
	var a := _relay_cli(reg, s, "Шифр", true)
	var b := _relay_cli(reg, s, "Шифр2", true)
	check(_pump([reg, s, a, b], 5000, func() -> bool: return a.client.my_id >= 0 and b.client.my_id >= 0), "вход с шифрованием через реле")
	var bad := s.net.bad_packets
	_pump([reg, s, a, b], 1500)
	check(s.net.bad_packets == bad, "шифрованный поток через реле проходит без плохих пакетов")
	a.link.close()
	b.link.close()
	s.request_stop("тест")
	_pump([reg, s], 800, func() -> bool: return not s._started)
	reg.close()


func _player(reg: RegistryServer, extra := {}) -> HeadlessPlayer:
	var p := HeadlessPlayer.new()
	p.quit_on_done = false
	root.add_child(p)
	var args := {"player-find": "127.0.0.1:%d" % reg.local_port(), "seconds": "1.5", "name": "Откат"}
	args.merge(extra, true)
	check(p.start(args), "игрок стартовал")
	return p


func t_fallback() -> void:
	var reg := _registry()
	# адрес из реестра ведёт «в никуда» (TEST-NET-1, пакеты пропадают): так выглядит хост за NAT без проброса порта
	var s := _server(reg.local_port(), {"public-ip": "192.0.2.1"})
	_pump([reg, s], 2000, func() -> bool: return s.session_state == "registered")
	var p := _player(reg)
	check(_pump([reg, s, p], 15000, func() -> bool: return p.exit_code >= 0), "игрок завершил работу")
	check(p.exit_code == 0 and p.path == "реле реестра", "вход выполнен через реле (код %d, путь «%s»): %s" % [p.exit_code, p.path, p.summary])
	var q := _player(reg, {"direct-only": "1"})
	_pump([reg, s, q], 15000, func() -> bool: return q.exit_code >= 0)
	check(q.exit_code != 0, "без отката на реле тот же вход не удаётся (прямой путь действительно недоступен)")
	s.request_stop("тест")
	_pump([reg, s], 800, func() -> bool: return not s._started)
	reg.close()


func t_listen_host() -> void:
	var reg := _registry()
	# хост-игрок: тот же код, что в меню (App.start_host с адресом реестра) — собираем его части напрямую
	var udp := UdpLink.new(1)
	var hport := _port
	_port += 1
	check(udp.listen(hport) == OK)
	var backend := RegistryBackend.new("127.0.0.1", reg.local_port(), "127.0.0.1")
	var link := MultiLink.new(udp, RelayLink.for_host(backend.registry_ip, backend.registry_port, backend.session_key, backend.session_secret))
	var net := NetNode.new(link)
	var host := GameHost.new(net, 7)
	var my := host.add_local_player("Хост", 0)
	var pub := SessionPublisher.new(backend, func() -> Dictionary:
		return SessionKeys.make_info("Хост-игра", hport, host.slots.size(), GC.MAX_PLAYERS, host.phase, false, true))
	host.roster_changed.connect(pub.notify_changed)
	pub.start()
	var host_pump := func(ms: int, until: Callable) -> bool:
		var end := Time.get_ticks_msec() + ms
		var last := Time.get_ticks_usec()
		var acc := 0.0
		while Time.get_ticks_msec() < end:
			var now := Time.get_ticks_usec()
			var dt := float(now - last) / 1_000_000.0
			last = now
			reg.poll(Time.get_ticks_msec())
			pub.process(dt, Time.get_ticks_msec())
			net.process()
			acc = minf(acc + dt, 0.1)
			while acc >= 1.0 / GC.TICK_HZ:
				acc -= 1.0 / GC.TICK_HZ
				host.host_input(my, 0, 0)
				host.tick_once()
			if until.is_valid() and until.call():
				return true
			OS.delay_msec(2)
		return false
	check(host_pump.call(3000, func() -> bool: return pub.state == "registered"), "хост-игра опубликована в реестре")
	check(reg.entries.size() == 1 and reg.entries.values()[0]["meta"].get("RELAY") == "1", "в реестре запись с RELAY=1")
	# друг из «другой сети»: ищет в реестре и входит ТОЛЬКО через реле
	var p := _player(reg, {"relay-only": "1", "seconds": "2", "name": "Друг"})
	var last_p := [Time.get_ticks_usec()]
	var done := func() -> bool:
		var now := Time.get_ticks_usec()
		var pdt := float(now - int(last_p[0])) / 1_000_000.0
		last_p[0] = now
		p._process(pdt)
		return p.exit_code >= 0
	var end := Time.get_ticks_msec() + 12000
	while Time.get_ticks_msec() < end and p.exit_code < 0:
		host_pump.call(20, done)
	check(p.exit_code == 0 and p.path == "реле реестра", "друг вошёл через реле (код %d): %s" % [p.exit_code, p.summary])
	var roster_names: Array = []
	for e in host.roster_entries():
		roster_names.append((e[3] as PackedByteArray).get_string_from_utf8())
	check("Хост" in roster_names, "хост в составе")
	pub.stop()
	host_pump.call(300, Callable())
	check(reg.entries.is_empty(), "после выхода хоста запись удалена из реестра")
	pub.dispose()
	link.close()
	reg.close()

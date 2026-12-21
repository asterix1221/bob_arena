class_name RegistryServer
extends RefCounted
## ПР №7: мини-реестр игровых серверов (аналог мастер-сервера Steam). Выделенный сервер регистрируется и шлёт «сердцебиение»
## (reg), клиент запрашивает список (find) и уточняет вход (join). JSON в UDP-датаграммах до 1200 байт.
##   -> {"t":"reg","key":K,"name":N,"port":P,"meta":{...}}  <- {"t":"reg_ack","key":K,"ttl":мс}
##   -> {"t":"unreg","key":K}                                <- {"t":"unreg_ack","key":K}
##   -> {"t":"find","rid":R,"filter":{...}}                  <- {"t":"list","rid":R,"total":N,"servers":[{id,name,ip,port,meta}]}
##   -> {"t":"join","rid":R,"id":K}                          <- {"t":"join_res","rid":R,"ok":bool,"status":S,"connect":"ip:port"}
## Запись живёт TTL_MS после последнего reg: упавший сервер исчезает из списка сам.
## Это УЧЕБНЫЙ реестр: серверы не аутентифицируются (любой может зарегистрировать запись), ответ list больше запроса
## (усиление при подмене адреса отправителя) — смягчено лимитами ниже, но не устранено. Подробности — docs/Steam_Integration.md.
## handle() не трогает сокет — вся логика проверяется тестами в памяти.

const TTL_MS := 15000
const MAX_ENTRIES := 64
const MAX_PER_IP := 8
const MAX_DATAGRAM := 1200
const RATE_LIMIT := 20                  # find/join с одного IP за окно
const RATE_WINDOW_MS := 10000
const MAX_META_KEYS := 16
const MAX_STR := 64

var trust_reported_ip := false          # true: брать ip из поля "ip" сообщения reg (сервер за NAT/Docker сам знает свой публичный адрес)
var entries := {}                       # key -> {ip, src_ip, port, name, meta, seen_ms}
var stats := {"reg": 0, "unreg": 0, "find": 0, "join": 0, "bad": 0, "rate_limited": 0, "expired": 0}

## --- реле (RelayLink): пересылка датаграмм между хостом за NAT и клиентами ---
const RELAY_HOST_TTL_MS := 10000
const RELAY_CLIENT_TTL_MS := 15000
const RELAY_MAX_CLIENTS := 8             # клиентов на одну сессию
const RELAY_PPS := 600                   # датаграмм в секунду от одного клиента (и к нему от хоста)
const RELAY_MAX_PAYLOAD := 1400
var relay := {}                          # key -> {host_ip, host_port, host_seen, clients: {cid: {ip, port, seen, win, count}}, next_cid}
var relay_stats := {"bound_hosts": 0, "bound_clients": 0, "c2h": 0, "h2c": 0, "dropped": 0, "denied": 0}

var _relay_host_addr := {}               # "ip:port" -> key
var _relay_client_addr := {}             # "ip:port" -> [key, cid]
var _sock := PacketPeerUDP.new()
var _rate := {}                         # src_ip -> [начало окна, число запросов]
var is_open := false


func listen(port: int) -> Error:
	var err := _sock.bind(port, "*")
	is_open = err == OK
	return err


func local_port() -> int:
	return _sock.get_local_port()


func close() -> void:
	_sock.close()
	is_open = false


## Принять и обработать все ожидающие датагармы, ответить, убрать просроченные записи.
func poll(now_ms: int) -> void:
	while is_open and _sock.get_available_packet_count() > 0:
		var data := _sock.get_packet()
		if _sock.get_packet_error() != OK:
			continue
		var ip := _sock.get_packet_ip()
		var port := _sock.get_packet_port()
		if data.size() > 0 and data[0] == RelayLink.MAGIC:
			for out in handle_relay(data, ip, port, now_ms):
				_sock.set_dest_address(out["ip"], out["port"])
				_sock.put_packet(out["data"])
			continue
		for reply in handle(data, ip, port, now_ms):
			_sock.set_dest_address(ip, port)
			_sock.put_packet(reply)
	expire(now_ms)


func expire(now_ms: int) -> void:
	for key in entries.keys():
		if now_ms - int(entries[key]["seen_ms"]) > TTL_MS:
			entries.erase(key)
			stats["expired"] += 1
	_relay_expire(now_ms)


## Обрабатывает одну датаграмму; возвращает ответы (массив PackedByteArray) для отправителя.
func handle(raw: PackedByteArray, src_ip: String, _src_port: int, now_ms: int) -> Array:
	if raw.is_empty() or raw.size() > MAX_DATAGRAM:
		stats["bad"] += 1
		return []
	var parser := JSON.new()                    # parse_string печатал бы ошибку в журнал на каждый мусорный пакет (спам = DoS по логу)
	if parser.parse(raw.get_string_from_utf8()) != OK:
		stats["bad"] += 1
		return []
	var msg: Variant = parser.data
	if typeof(msg) != TYPE_DICTIONARY or typeof(msg.get("t")) != TYPE_STRING:
		stats["bad"] += 1
		return []
	match String(msg["t"]):
		"reg":
			return _on_reg(msg, src_ip, now_ms)
		"unreg":
			return _on_unreg(msg, src_ip)
		"find":
			if _limited(src_ip, now_ms):
				return []
			return _on_find(msg, now_ms)
		"join":
			if _limited(src_ip, now_ms):
				return []
			return _on_join(msg, now_ms)
	stats["bad"] += 1
	return []


func _limited(src_ip: String, now_ms: int) -> bool:
	var w: Array = _rate.get(src_ip, [now_ms, 0])
	if now_ms - int(w[0]) > RATE_WINDOW_MS:
		w = [now_ms, 0]
	w[1] = int(w[1]) + 1
	_rate[src_ip] = w
	if int(w[1]) > RATE_LIMIT:
		stats["rate_limited"] += 1
		return true
	return false


static func _clean_str(v: Variant, max_len: int = MAX_STR) -> String:
	return str(v).substr(0, max_len)


static func _clean_meta(m: Variant) -> Dictionary:
	var out := {}
	if typeof(m) != TYPE_DICTIONARY:
		return out
	for k in m.keys():
		if out.size() >= MAX_META_KEYS:
			break
		out[_clean_str(k, 32)] = _clean_str(m[k])
	return out


static func _valid_key(k: Variant) -> bool:
	if typeof(k) != TYPE_STRING or k.length() < 4 or k.length() > 32:
		return false
	for c in String(k):
		if not (c in "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-"):
			return false
	return true


func _on_reg(msg: Dictionary, src_ip: String, now_ms: int) -> Array:
	var key = msg.get("key")
	var port = msg.get("port")
	if not _valid_key(key) or not (typeof(port) in [TYPE_INT, TYPE_FLOAT]) or int(port) < 1 or int(port) > 65535:
		stats["bad"] += 1
		return []
	if not entries.has(key):
		if entries.size() >= MAX_ENTRIES:
			stats["bad"] += 1
			return []
		var from_ip := 0
		for e in entries.values():
			if e["src_ip"] == src_ip:
				from_ip += 1
		if from_ip >= MAX_PER_IP:
			stats["bad"] += 1
			return []
	var secret := _clean_str(msg.get("secret", ""), 32)
	if entries.has(key) and String(entries[key].get("secret", "")) != "" and String(entries[key]["secret"]) != secret:
		stats["denied"] = int(stats.get("denied", 0)) + 1       # чужая перерегистрация записи с секретом — отказ (нельзя угнать запись)
		return []
	var ip := src_ip
	if trust_reported_ip and typeof(msg.get("ip")) == TYPE_STRING and String(msg["ip"]).is_valid_ip_address():
		ip = String(msg["ip"])
	entries[key] = {"ip": ip, "src_ip": src_ip, "port": int(port), "name": _clean_str(msg.get("name", "")), "meta": _clean_meta(msg.get("meta")), "seen_ms": now_ms, "secret": secret}
	stats["reg"] += 1
	return [_pack({"t": "reg_ack", "key": key, "ttl": TTL_MS})]


func _on_unreg(msg: Dictionary, src_ip: String) -> Array:
	var key = msg.get("key")
	if typeof(key) == TYPE_STRING and entries.has(key) and entries[key]["src_ip"] == src_ip:
		entries.erase(key)
		stats["unreg"] += 1
		return [_pack({"t": "unreg_ack", "key": key})]
	return [_pack({"t": "unreg_ack", "key": key if typeof(key) == TYPE_STRING else ""})]   # повторный unreg безвреден


func _on_find(msg: Dictionary, now_ms: int) -> Array:
	stats["find"] += 1
	var rid := int(msg.get("rid", 0))
	var filter: Dictionary = msg.get("filter", {}) if typeof(msg.get("filter")) == TYPE_DICTIONARY else {}
	var rows: Array = []
	for key in entries.keys():
		var e: Dictionary = entries[key]
		if now_ms - int(e["seen_ms"]) > TTL_MS:
			continue
		if not _matches(e["meta"], filter):
			continue
		rows.append({"id": key, "name": e["name"], "ip": e["ip"], "port": e["port"], "meta": e["meta"]})
	rows.sort_custom(func(a: Dictionary, b: Dictionary) -> bool: return String(a["name"]) < String(b["name"]))
	var out: Array = []
	var reply := {"t": "list", "rid": rid, "total": rows.size(), "servers": out}
	for r in rows:
		out.append(r)
		if JSON.stringify(reply).to_utf8_buffer().size() > MAX_DATAGRAM:
			out.pop_back()
			break
	return [_pack(reply)]


static func _matches(meta: Dictionary, filter: Dictionary) -> bool:
	for k in filter.keys():
		if String(k) == "joinable":
			if String(filter[k]) == "1" and SessionKeys.is_joinable(meta) != "":
				return false
		elif String(meta.get(k, "")) != String(filter[k]):
			return false
	return true


func _on_join(msg: Dictionary, now_ms: int) -> Array:
	stats["join"] += 1
	var rid := int(msg.get("rid", 0))
	var key = msg.get("id")
	if typeof(key) != TYPE_STRING or not entries.has(key) or now_ms - int(entries[key]["seen_ms"]) > TTL_MS:
		return [_pack({"t": "join_res", "rid": rid, "ok": false, "status": "gone", "connect": ""})]
	var e: Dictionary = entries[key]
	var why := SessionKeys.is_joinable(e["meta"])
	if why != "":
		return [_pack({"t": "join_res", "rid": rid, "ok": false, "status": why, "connect": ""})]
	return [_pack({"t": "join_res", "rid": rid, "ok": true, "status": "", "connect": "%s:%d" % [e["ip"], e["port"]]})]


static func _pack(d: Dictionary) -> PackedByteArray:
	return JSON.stringify(d).to_utf8_buffer()


# ------------------------------------------------------------------ реле

static func _addr(ip: String, port: int) -> String:
	return "%s:%d" % [ip, port]


static func _relay_pkt(type: int, extra: PackedByteArray = PackedByteArray()) -> PackedByteArray:
	var p := PackedByteArray([RelayLink.MAGIC, type])
	p.append_array(extra)
	return p


## Обрабатывает датаграмму реле; возвращает [{ip, port, data}, ...] — кому и что отправить.
func handle_relay(raw: PackedByteArray, src_ip: String, src_port: int, now_ms: int) -> Array:
	if raw.size() < 2 or raw.size() > RELAY_MAX_PAYLOAD + 8:
		relay_stats["dropped"] += 1
		return []
	var addr := _addr(src_ip, src_port)
	match raw[1]:
		RelayLink.T_HOST_BIND:
			return _relay_host_bind(raw, src_ip, src_port, addr, now_ms)
		RelayLink.T_CLIENT_BIND:
			return _relay_client_bind(raw, src_ip, src_port, addr, now_ms)
		RelayLink.T_DATA_C2H:
			return _relay_c2h(raw, addr, now_ms)
		RelayLink.T_DATA_H2C:
			return _relay_h2c(raw, addr, now_ms)
	relay_stats["dropped"] += 1
	return []


func _relay_err(ip: String, port: int, code: int) -> Array:
	relay_stats["denied"] += 1
	return [{"ip": ip, "port": port, "data": _relay_pkt(RelayLink.T_ERROR, PackedByteArray([code]))}]


static func _read_str(raw: PackedByteArray, at: int) -> Array:
	# [строка, следующая позиция] или [] при ошибке разбора
	if at >= raw.size():
		return []
	var n := int(raw[at])
	if at + 1 + n > raw.size():
		return []
	return [raw.slice(at + 1, at + 1 + n).get_string_from_utf8(), at + 1 + n]


func _relay_host_bind(raw: PackedByteArray, ip: String, port: int, addr: String, now_ms: int) -> Array:
	var k := _read_str(raw, 2)
	if k.is_empty():
		return []
	var s := _read_str(raw, int(k[1]))
	if s.is_empty():
		return []
	var key: String = k[0]
	if not entries.has(key):
		return _relay_err(ip, port, 1)
	var want: String = String(entries[key].get("secret", ""))
	if want == "" or want != String(s[0]):
		return _relay_err(ip, port, 2)
	var rs: Dictionary = relay.get(key, {"clients": {}, "next_cid": 1, "host_ip": "", "host_port": 0, "host_seen": 0})
	if rs["host_ip"] != "":
		_relay_host_addr.erase(_addr(rs["host_ip"], rs["host_port"]))       # NAT хоста сменил порт — старое соответствие убираем
	else:
		relay_stats["bound_hosts"] += 1
	rs["host_ip"] = ip
	rs["host_port"] = port
	rs["host_seen"] = now_ms
	relay[key] = rs
	_relay_host_addr[addr] = key
	return [{"ip": ip, "port": port, "data": _relay_pkt(RelayLink.T_BOUND)}]


func _relay_client_bind(raw: PackedByteArray, ip: String, port: int, addr: String, now_ms: int) -> Array:
	var k := _read_str(raw, 2)
	if k.is_empty():
		return []
	var key: String = k[0]
	if not relay.has(key) or not entries.has(key) or now_ms - int(relay[key]["host_seen"]) > RELAY_HOST_TTL_MS:
		return _relay_err(ip, port, 1)
	var rs: Dictionary = relay[key]
	var cid := 0
	if _relay_client_addr.has(addr) and _relay_client_addr[addr][0] == key:
		cid = int(_relay_client_addr[addr][1])
	else:
		if rs["clients"].size() >= RELAY_MAX_CLIENTS:
			return _relay_err(ip, port, 3)
		while rs["clients"].has(rs["next_cid"]) or int(rs["next_cid"]) == 0:
			rs["next_cid"] = (int(rs["next_cid"]) % 65535) + 1
		cid = int(rs["next_cid"])
		rs["next_cid"] = (cid % 65535) + 1
		_relay_client_addr[addr] = [key, cid]
		relay_stats["bound_clients"] += 1
	rs["clients"][cid] = {"ip": ip, "port": port, "seen": now_ms, "win": now_ms, "count": 0}
	return [{"ip": ip, "port": port, "data": _relay_pkt(RelayLink.T_BOUND, PackedByteArray([(cid >> 8) & 255, cid & 255]))}]


func _relay_rate_ok(c: Dictionary, now_ms: int) -> bool:
	if now_ms - int(c["win"]) >= 1000:
		c["win"] = now_ms
		c["count"] = 0
	c["count"] = int(c["count"]) + 1
	if int(c["count"]) > RELAY_PPS:
		relay_stats["dropped"] += 1
		return false
	return true


func _relay_c2h(raw: PackedByteArray, addr: String, now_ms: int) -> Array:
	if not _relay_client_addr.has(addr):
		relay_stats["dropped"] += 1
		return []
	var key: String = _relay_client_addr[addr][0]
	var cid: int = _relay_client_addr[addr][1]
	if not relay.has(key) or not relay[key]["clients"].has(cid) or String(relay[key]["host_ip"]) == "":
		relay_stats["dropped"] += 1
		return []
	var rs: Dictionary = relay[key]
	var c: Dictionary = rs["clients"][cid]
	c["seen"] = now_ms
	if not _relay_rate_ok(c, now_ms):
		return []
	var pkt := PackedByteArray([RelayLink.MAGIC, RelayLink.T_DATA_C2H, (cid >> 8) & 255, cid & 255])
	pkt.append_array(raw.slice(2))
	relay_stats["c2h"] += 1
	return [{"ip": rs["host_ip"], "port": rs["host_port"], "data": pkt}]


func _relay_h2c(raw: PackedByteArray, addr: String, now_ms: int) -> Array:
	if raw.size() < 4 or not _relay_host_addr.has(addr):
		relay_stats["dropped"] += 1
		return []
	var key: String = _relay_host_addr[addr]
	var cid := (int(raw[2]) << 8) | int(raw[3])
	if not relay.has(key) or not relay[key]["clients"].has(cid):
		relay_stats["dropped"] += 1
		return []
	var c: Dictionary = relay[key]["clients"][cid]
	if not _relay_rate_ok(c, now_ms):
		return []
	var pkt := PackedByteArray([RelayLink.MAGIC, RelayLink.T_DATA_H2C])
	pkt.append_array(raw.slice(4))
	relay_stats["h2c"] += 1
	return [{"ip": c["ip"], "port": c["port"], "data": pkt}]


func _relay_expire(now_ms: int) -> void:
	for key in relay.keys():
		var rs: Dictionary = relay[key]
		if not entries.has(key):
			_relay_drop(key)
			continue
		if String(rs["host_ip"]) != "" and now_ms - int(rs["host_seen"]) > RELAY_HOST_TTL_MS:
			_relay_host_addr.erase(_addr(rs["host_ip"], rs["host_port"]))
			rs["host_ip"] = ""
			rs["host_port"] = 0
		for cid in rs["clients"].keys():
			var c: Dictionary = rs["clients"][cid]
			if now_ms - int(c["seen"]) > RELAY_CLIENT_TTL_MS:
				_relay_client_addr.erase(_addr(c["ip"], c["port"]))
				rs["clients"].erase(cid)


func _relay_drop(key: String) -> void:
	var rs: Dictionary = relay[key]
	if String(rs["host_ip"]) != "":
		_relay_host_addr.erase(_addr(rs["host_ip"], rs["host_port"]))
	for cid in rs["clients"]:
		var c: Dictionary = rs["clients"][cid]
		_relay_client_addr.erase(_addr(c["ip"], c["port"]))
	relay.erase(key)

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
		for reply in handle(data, ip, port, now_ms):
			_sock.set_dest_address(ip, port)
			_sock.put_packet(reply)
	expire(now_ms)


func expire(now_ms: int) -> void:
	for key in entries.keys():
		if now_ms - int(entries[key]["seen_ms"]) > TTL_MS:
			entries.erase(key)
			stats["expired"] += 1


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
	var ip := src_ip
	if trust_reported_ip and typeof(msg.get("ip")) == TYPE_STRING and String(msg["ip"]).is_valid_ip_address():
		ip = String(msg["ip"])
	entries[key] = {"ip": ip, "src_ip": src_ip, "port": int(port), "name": _clean_str(msg.get("name", "")), "meta": _clean_meta(msg.get("meta")), "seen_ms": now_ms}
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

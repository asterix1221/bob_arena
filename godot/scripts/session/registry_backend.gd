class_name RegistryBackend
extends SessionBackend
## ПР №7: бэкенд сессий поверх UDP-реестра (RegistryServer). Один класс для обеих ролей: сервер публикует сессию и шлёт
## «сердцебиение», клиент ищет и уточняет вход. Работает по интернету и в Docker, не требует Steam — поэтому весь жизненный
## цикл «создать → найти → присоединиться → выйти → уничтожить» проверяется автоматически на реальных UDP-сокетах.
## Потерянные датаграммы: reg/unreg/find/join повторяются каждые RETRY_MS до тайм-аута запроса.

const HEARTBEAT_MS := 5000
const RETRY_MS := 500
const REQUEST_TIMEOUT_MS := 4000        # собственный предел бэкенда; тайм-аут интерфейса (SessionService) короче и отменяет запрос раньше

var public_ip := ""                     # сервер: ip для клиентов (за NAT/Docker); реестр берёт его, если запущен с --trust-ip
var stale_replies := 0                  # ответы на отменённые/неизвестные запросы (игнорируются)

## Для реле (RelayLink): ключ сессии известен заранее, секрет подтверждает, что реле-привязку делает владелец записи, а не посторонний.
var session_key := ""
var session_secret := ""
var registry_ip := ""
var registry_port := 0

var _sock := PacketPeerUDP.new()
var _ok := false
var _reason := ""
var _key := ""
var _info := {}
var _registered := false
var _last_hb_ms := 0
var _pending := {}                      # rid -> {kind, deadline, next_retry, data(PackedByteArray)}


func _init(registry_host: String, registry_port_arg: int, reported_ip: String = "") -> void:
	backend_name = "registry"
	public_ip = reported_ip
	var crypto := Crypto.new()
	session_key = crypto.generate_random_bytes(8).hex_encode()
	session_secret = crypto.generate_random_bytes(12).hex_encode()
	_key = session_key
	registry_port = registry_port_arg
	var ip := registry_host if registry_host.is_valid_ip_address() else IP.resolve_hostname(registry_host, IP.TYPE_IPV4)
	if ip == "":
		_reason = "не удалось разрешить имя реестра «%s»" % registry_host
		return
	registry_ip = ip
	var err := _sock.connect_to_host(ip, registry_port_arg)
	if err != OK:
		_reason = "не удалось открыть сокет к реестру %s:%d (ошибка %d)" % [ip, registry_port_arg, err]
		return
	_ok = true


func is_available() -> bool:
	return _ok


func unavailable_reason() -> String:
	return _reason


func poll(now_ms: int) -> void:
	if not _ok:
		return
	while _sock.get_available_packet_count() > 0:
		var data := _sock.get_packet()
		if _sock.get_packet_error() != OK:
			continue
		var parser := JSON.new()
		if parser.parse(data.get_string_from_utf8()) == OK and typeof(parser.data) == TYPE_DICTIONARY:
			_on_reply(parser.data)
	for rid in _pending.keys():
		var p: Dictionary = _pending[rid]
		if now_ms >= int(p["deadline"]):
			_pending.erase(rid)
			_finish_timeout(rid, String(p["kind"]))
		elif now_ms >= int(p["next_retry"]) and (p["data"] as PackedByteArray).size() > 0:
			p["next_retry"] = now_ms + RETRY_MS
			_sock.put_packet(p["data"])
	if _registered and now_ms - _last_hb_ms >= HEARTBEAT_MS:
		_last_hb_ms = now_ms
		_send_reg()


func _finish_timeout(rid: int, kind: String) -> void:
	match kind:
		"create":
			create_completed.emit(rid, false, "")
		"destroy":
			_registered = false
			destroy_completed.emit(rid, false)
		"destroy_noop":
			destroy_completed.emit(rid, true)
		"find":
			find_completed.emit(rid, false, [])
		"join":
			join_completed.emit(rid, false, "error", "")


func _on_reply(msg: Dictionary) -> void:
	match String(msg.get("t", "")):
		"reg_ack":
			for rid in _pending.keys():
				if _pending[rid]["kind"] == "create" and String(msg.get("key", "")) == _key:
					_pending.erase(rid)
					_registered = true
					_last_hb_ms = Time.get_ticks_msec()
					create_completed.emit(rid, true, _key)
		"unreg_ack":
			for rid in _pending.keys():
				if _pending[rid]["kind"] == "destroy":
					_pending.erase(rid)
					_registered = false
					destroy_completed.emit(rid, true)
		"list":
			var rid := int(msg.get("rid", -1))
			if not _pending.has(rid) or _pending[rid]["kind"] != "find":
				stale_replies += 1
				return
			_pending.erase(rid)
			var out: Array = []
			if typeof(msg.get("servers")) == TYPE_ARRAY:
				for s in msg["servers"]:
					if typeof(s) == TYPE_DICTIONARY:
						out.append({"id": str(s.get("id", "")), "name": str(s.get("name", "")), "ip": str(s.get("ip", "")), "port": int(s.get("port", 0)),
							"meta": s.get("meta", {}) if typeof(s.get("meta")) == TYPE_DICTIONARY else {}, "source": "registry"})
			find_completed.emit(rid, true, out)
		"join_res":
			var rid2 := int(msg.get("rid", -1))
			if not _pending.has(rid2) or _pending[rid2]["kind"] != "join":
				stale_replies += 1
				return
			_pending.erase(rid2)
			if bool(msg.get("ok", false)):
				join_completed.emit(rid2, true, "", str(msg.get("connect", "")))
			else:
				join_completed.emit(rid2, false, str(msg.get("status", "error")), "")


func _queue(kind: String, payload: Dictionary, timeout_ms: int = REQUEST_TIMEOUT_MS) -> int:
	var rid := _new_request_id()
	var now := Time.get_ticks_msec()
	if kind == "find" or kind == "join":
		payload["rid"] = rid                       # ответ несёт этот номер: по нему отличаем свежий ответ от запоздавшего
	var data := JSON.stringify(payload).to_utf8_buffer() if not payload.is_empty() else PackedByteArray()
	_pending[rid] = {"kind": kind, "deadline": now + timeout_ms, "next_retry": now + RETRY_MS, "data": data}
	if data.size() > 0:
		_sock.put_packet(data)
	return rid


func _reg_payload() -> Dictionary:
	var p := {"t": "reg", "key": _key, "secret": session_secret, "name": str(_info.get("name", "")), "port": int(_info.get("port", 0)), "meta": _info.get("meta", {})}
	if public_ip != "":
		p["ip"] = public_ip
	return p


func _send_reg() -> void:
	_sock.put_packet(JSON.stringify(_reg_payload()).to_utf8_buffer())


# ------------------------------------------------------------------ сервер

func create_session(info: Dictionary) -> int:
	if not _ok or int(info.get("port", 0)) <= 0:
		return -1
	_info = info.duplicate(true)
	return _queue("create", _reg_payload())


func update_session(info: Dictionary) -> void:
	_info = info.duplicate(true)
	if _ok and _registered:
		_last_hb_ms = Time.get_ticks_msec()
		_send_reg()


func destroy_session() -> int:
	if not _ok:
		return -1
	if _key == "" or not _registered:
		return _queue("destroy_noop", {}, 0)       # нечего уничтожать: ответ всё равно приходит асинхронно (на следующем poll)
	return _queue("destroy", {"t": "unreg", "key": _key})


# ------------------------------------------------------------------ клиент

func find_sessions(filter: Dictionary) -> int:
	if not _ok:
		return -1
	return _queue("find", {"t": "find", "filter": filter})


func cancel_find() -> void:
	for rid in _pending.keys():
		if _pending[rid]["kind"] == "find":
			_pending.erase(rid)


func join_session(result: Dictionary) -> int:
	if not _ok or str(result.get("id", "")) == "":
		return -1
	return _queue("join", {"t": "join", "id": str(result["id"])})


func leave_session() -> void:
	cancel_find()
	for rid in _pending.keys():
		if _pending[rid]["kind"] == "join":
			_pending.erase(rid)


func shutdown() -> void:
	_pending.clear()
	_sock.close()
	_ok = false

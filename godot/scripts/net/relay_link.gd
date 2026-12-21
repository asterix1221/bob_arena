class_name RelayLink
extends Link
## ПР №7: канал ЧЕРЕЗ РЕЛЕ реестра. Нужен, когда прямое UDP-соединение невозможно: хост за домашним NAT (роутер Wi-Fi) без проброса порта,
## а игрок — в другой сети. Оба участника шлют датаграммы только на публичный адрес реестра (исходящие соединения NAT пропускает),
## реестр пересылает их между собой. Аналог Steam Datagram Relay / TURN. Шифрование ПР №6 остаётся сквозным: реле видит только шифртекст.
##
## Формат датаграммы реле (первый байт — MAGIC, JSON реестра начинается с '{' = 0x7B, поэтому различимы):
##   хост   -> реле: HOST_BIND  [MAGIC,1,len(key),key,len(secret),secret]   (повтор каждые 2 с — это и «сердцебиение», и поддержка NAT-соответствия)
##   клиент -> реле: CLIENT_BIND[MAGIC,2,len(key),key]                      (повтор до BOUND)
##   реле -> клиент: BOUND      [MAGIC,5,cid_hi,cid_lo]                     (cid — номер клиента в сессии)
##   клиент -> реле: DATA_C2H   [MAGIC,3,payload...]  -> хосту:  [MAGIC,3,cid_hi,cid_lo,payload...]
##   хост   -> реле: DATA_H2C   [MAGIC,4,cid_hi,cid_lo,payload...] -> клиенту: [MAGIC,4,payload...]
##   реле -> любому: ERROR      [MAGIC,6,code]  1 — сессия не найдена/хост не подключён, 2 — неверный секрет, 3 — нет мест
## Роли: host — собеседники это клиенты (peer id = cid); client — единственный собеседник хост (peer id = 1).

const MAGIC := 0xB7
const T_HOST_BIND := 1
const T_CLIENT_BIND := 2
const T_DATA_C2H := 3
const T_DATA_H2C := 4
const T_BOUND := 5
const T_ERROR := 6
const BIND_INTERVAL_MS := 2000
const CLIENT_BIND_RETRY_MS := 300
const MAX_PAYLOAD := 1400

var role := "client"
var bound := false                      # host: реле подтвердило привязку (ERROR не получен); client: получен BOUND
var error_code := 0                     # последний ERROR от реле (0 — нет)
var my_cid := 0                         # client: свой номер в сессии
var relayed_in := 0
var relayed_out := 0

var _sock := PacketPeerUDP.new()
var _ok := false
var _key := ""
var _secret := ""
var _last_bind_ms := -100000
var _pending: Array = []                # client: пакеты, отправленные до BOUND


## Хост: реле-ключ и секрет получены при регистрации сессии в реестре (RegistryBackend).
static func for_host(relay_host: String, relay_port: int, session_key: String, session_secret: String) -> RelayLink:
	var l := RelayLink.new()
	l.role = "host"
	l._key = session_key
	l._secret = session_secret
	l._open(relay_host, relay_port)
	return l


static func for_client(relay_host: String, relay_port: int, session_key: String) -> RelayLink:
	var l := RelayLink.new()
	l.role = "client"
	l._key = session_key
	l._open(relay_host, relay_port)
	return l


func _open(relay_host: String, relay_port: int) -> void:
	var ip := relay_host if relay_host.is_valid_ip_address() else IP.resolve_hostname(relay_host, IP.TYPE_IPV4)
	if ip == "":
		return
	if _sock.connect_to_host(ip, relay_port) == OK:
		_ok = true
		is_open = true
		_send_bind()


var is_open := false


func _send_bind() -> void:
	_last_bind_ms = Time.get_ticks_msec()
	var pkt := PackedByteArray([MAGIC, T_HOST_BIND if role == "host" else T_CLIENT_BIND])
	pkt.append(_key.length())
	pkt.append_array(_key.to_utf8_buffer())
	if role == "host":
		pkt.append(_secret.length())
		pkt.append_array(_secret.to_utf8_buffer())
	_sock.put_packet(pkt)


func _raw_send(peer: int, data: PackedByteArray) -> void:
	if not _ok or data.size() > MAX_PAYLOAD:
		return
	if role == "host":
		var pkt := PackedByteArray([MAGIC, T_DATA_H2C, (peer >> 8) & 255, peer & 255])
		pkt.append_array(data)
		_sock.put_packet(pkt)
		relayed_out += 1
	else:
		if not bound:
			if _pending.size() < 16:
				_pending.append(data)
			return
		var pkt2 := PackedByteArray([MAGIC, T_DATA_C2H])
		pkt2.append_array(data)
		_sock.put_packet(pkt2)
		relayed_out += 1


func _raw_poll() -> Array:
	var out: Array = []
	if not _ok:
		return out
	var now := Time.get_ticks_msec()
	var every := BIND_INTERVAL_MS if (role == "host" or bound) else CLIENT_BIND_RETRY_MS
	if now - _last_bind_ms >= every:
		_send_bind()
	while _sock.get_available_packet_count() > 0:
		var d := _sock.get_packet()
		if _sock.get_packet_error() != OK or d.size() < 2 or d[0] != MAGIC:
			continue
		match d[1]:
			T_BOUND:
				if role == "client" and d.size() >= 4:
					my_cid = (d[2] << 8) | d[3]
					bound = true
					error_code = 0
					for p in _pending:
						_raw_send(1, p)
					_pending.clear()
				elif role == "host":
					bound = true
			T_ERROR:
				error_code = d[2] if d.size() > 2 else 255
				if role == "client":
					bound = false
			T_DATA_C2H:
				if role == "host" and d.size() > 4:
					relayed_in += 1
					bound = true
					out.append({"peer": (d[2] << 8) | d[3], "data": d.slice(4)})
			T_DATA_H2C:
				if role == "client" and d.size() > 2:
					relayed_in += 1
					out.append({"peer": 1, "data": d.slice(2)})
	return out


func local_port() -> int:
	return _sock.get_local_port()


func close() -> void:
	super()
	_sock.close()
	_ok = false
	is_open = false

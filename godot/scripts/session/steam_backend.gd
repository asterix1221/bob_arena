class_name SteamBackend
extends SessionBackend
## ПР №7: бэкенд сессий поверх Steam (GodotSteam). Роль "server" — выделенный сервер (GameServer API: ISteamGameServer),
## роль "client" — поиск и вход (ISteamMatchmakingServers). Это аналог OnlineSubsystemSteam + IOnlineSession из задания.
##
## ВАЖНО: адаптер НЕ запускался с настоящим Steam (в среде разработки нет клиента Steam, App ID и GDExtension GodotSteam).
## Что проверено: вся логика (конечный автомат, метаданные в тегах, ошибки, запоздавшие ответы) — тестами на двойнике FakeSteam
## (tests/fake_steam.gd), который повторяет ТЕ ЖЕ имена методов и сигналов. Совпадают ли эти имена с вашей версией GodotSteam,
## нужно проверить (чек-лист — docs/Steam_Integration.md, раздел 7). Все обращения к Steam идут через call() по имени и собраны
## здесь, поэтому проект компилируется и без GodotSteam, а правка имён — в одном файле.
##
## Метаданные: имя сервера и карта — штатные поля Steam; остальное ключи PROJECT_TAG/BUILD_ID/... кладутся в game tags
## (до 127 символов, формат «PT=..,B=..») и в setKeyValue. Фильтрация серверов на стороне Steam не используется:
## отбор по PROJECT_TAG/BUILD_ID делает клиент (SessionService), потому что с App ID 480 в списке будут чужие серверы.

const APP_ID_DEFAULT := 480              # учебный Spacewar; индивидуального App ID у проекта нет
const TAG_KEYS := {"PT": "PROJECT_TAG", "B": "BUILD_ID", "GM": "GAME_MODE", "E": "ENCRYPT", "PH": "PHASE", "PL": "PLAYERS", "MP": "MAX_PLAYERS"}
const SERVER_INIT_TIMEOUT_MS := 10000
const FIND_TIMEOUT_MS := 8000

var role := "client"
var app_id := APP_ID_DEFAULT
var game_port := 24680
var query_port := 24681
var missing_methods: Array[String] = []   # методы Steam, которых не нашлось (видно в логе — подсказка, что править)

var _steam: Object = null
var _reason := ""
var _pending := {}                       # rid -> {kind, deadline, ...}
var _server_up := false
var _request_handle: Variant = null
var _found: Array = []
var _connected_signals := false


func _init(backend_role: String = "client", steam_app_id: int = APP_ID_DEFAULT) -> void:
	backend_name = "steam"
	role = backend_role
	app_id = steam_app_id
	var singleton := "SteamServer" if role == "server" else "Steam"
	if Engine.has_singleton(singleton):
		_steam = Engine.get_singleton(singleton)
	else:
		_reason = "в процессе нет синглтона %s (GDExtension GodotSteam%s не загружен)" % [singleton, " Server" if role == "server" else ""]


func is_available() -> bool:
	return _steam != null


func unavailable_reason() -> String:
	return _reason


# ------------------------------------------------------------------ теги

static func encode_tags(meta: Dictionary) -> String:
	var parts: Array[String] = []
	for short in TAG_KEYS.keys():
		var full: String = TAG_KEYS[short]
		if meta.has(full):
			parts.append("%s=%s" % [short, str(meta[full]).replace(",", "_")])
	return ",".join(parts).substr(0, 127)


static func decode_tags(tags: String) -> Dictionary:
	var meta := {}
	for p in tags.split(",", false):
		var kv := p.split("=", true, 1)
		if kv.size() == 2 and TAG_KEYS.has(kv[0]):
			meta[TAG_KEYS[kv[0]]] = kv[1]
	return meta


# ------------------------------------------------------------------ вызовы Steam по имени

func _call_any(names: Array, args: Array = []) -> Variant:
	for n in names:
		if _steam.has_method(n):
			return _steam.callv(n, args)
	if not (String(names[0]) in missing_methods):
		missing_methods.append(String(names[0]))
	return null


func _connect_any(signal_names: Array, callable: Callable) -> bool:
	for n in signal_names:
		if _steam.has_signal(n):
			if not _steam.is_connected(n, callable):
				_steam.connect(n, callable)
			return true
	if not (("signal:" + String(signal_names[0])) in missing_methods):
		missing_methods.append("signal:" + String(signal_names[0]))
	return false


func poll(now_ms: int) -> void:
	if _steam == null:
		return
	_call_any(["run_callbacks"])
	for rid in _pending.keys():
		var p: Dictionary = _pending[rid]
		if bool(p.get("done", false)):
			_pending.erase(rid)
			_deliver(rid, p)
		elif now_ms >= int(p["deadline"]):
			_pending.erase(rid)
			_deliver(rid, {"kind": p["kind"], "ok": false, "status": "error", "payload": []})


func _deliver(rid: int, p: Dictionary) -> void:
	match String(p["kind"]):
		"create":
			create_completed.emit(rid, bool(p.get("ok", false)), str(p.get("session_id", "")))
		"destroy":
			destroy_completed.emit(rid, bool(p.get("ok", true)))
		"find":
			find_completed.emit(rid, bool(p.get("ok", false)), p.get("payload", []))
		"join":
			join_completed.emit(rid, bool(p.get("ok", false)), str(p.get("status", "")), str(p.get("connect", "")))


func _queue(kind: String, timeout_ms: int, extra: Dictionary = {}) -> int:
	var rid := _new_request_id()
	var p := {"kind": kind, "deadline": Time.get_ticks_msec() + timeout_ms}
	p.merge(extra, true)
	_pending[rid] = p
	return rid


func _finish(kind: String, ok: bool, extra: Dictionary = {}) -> void:
	for rid in _pending.keys():
		if _pending[rid]["kind"] == kind:
			_pending[rid]["done"] = true
			_pending[rid]["ok"] = ok
			_pending[rid].merge(extra, true)
			return


# ------------------------------------------------------------------ сервер (ISteamGameServer)

func create_session(info: Dictionary) -> int:
	if _steam == null or role != "server":
		return -1
	var init: Variant = _call_any(["serverInitEx", "serverInit"], ["0.0.0.0", int(info.get("port", game_port)), query_port, 3, SessionKeys.build_id()])
	if typeof(init) == TYPE_DICTIONARY and int(init.get("status", 0)) != 0:
		_reason = "serverInit: %s" % init.get("verbal", init)
		var rid_fail := _queue("create", 0)
		_pending[rid_fail]["done"] = true
		_pending[rid_fail]["ok"] = false
		return rid_fail
	_call_any(["setProduct"], [str(app_id)])
	_call_any(["setGameDescription"], ["Bob Arena"])
	_call_any(["setDedicatedServer"], [true])
	_apply_info(info)
	_connect_any(["server_connected"], _on_server_connected)
	_connect_any(["server_connect_failure"], _on_server_failed)
	_call_any(["logOnAnonymous"])
	return _queue("create", SERVER_INIT_TIMEOUT_MS)


func _apply_info(info: Dictionary) -> void:
	var meta: Dictionary = info.get("meta", {})
	_call_any(["setServerName"], [str(info.get("name", "Bob Arena"))])
	_call_any(["setMapName"], [str(meta.get(SessionKeys.MAP_NAME, SessionKeys.DEFAULT_MAP))])
	_call_any(["setMaxPlayerCount"], [int(str(meta.get(SessionKeys.MAX_PLAYERS, "4")))])
	_call_any(["setPasswordProtected"], [false])
	_call_any(["setGameTags"], [encode_tags(meta)])
	for k in meta.keys():
		_call_any(["setKeyValue"], [str(k), str(meta[k])])


func _on_server_connected(_a = null, _b = null) -> void:
	_server_up = true
	_call_any(["setAdvertiseServerActive"], [true])
	var sid: Variant = _call_any(["getSteamID"])
	_finish("create", true, {"session_id": str(sid)})


func _on_server_failed(_a = null, _b = null, _c = null) -> void:
	_reason = "сервер не вошёл в Steam (server_connect_failure)"
	_finish("create", false)


func update_session(info: Dictionary) -> void:
	if _steam != null and role == "server" and _server_up:
		_apply_info(info)


func destroy_session() -> int:
	if _steam == null or role != "server":
		return -1
	if _server_up:
		_call_any(["setAdvertiseServerActive"], [false])
		_call_any(["logOff"])
		_call_any(["serverShutdown", "shutdown"])
		_server_up = false
	var rid := _queue("destroy", 2000)
	_pending[rid]["done"] = true
	return rid


# ------------------------------------------------------------------ клиент (ISteamMatchmakingServers)

func find_sessions(_filter: Dictionary) -> int:
	if _steam == null or role != "client":
		return -1
	if not _connected_signals:
		_connected_signals = true
		_call_any(["steamInitEx", "steamInit"], [app_id, true])
		_connect_any(["server_responded", "matchmaking_server_responded"], _on_server_responded)
		_connect_any(["refresh_complete", "matchmaking_refresh_complete", "server_refresh_complete"], _on_refresh_complete)
	_found.clear()
	_request_handle = _call_any(["requestInternetServerList"], [app_id, []])
	if _request_handle == null:
		return -1
	return _queue("find", FIND_TIMEOUT_MS)


func _on_server_responded(handle: Variant = null, index: Variant = 0, _c = null, _d = null) -> void:
	var d: Variant = _call_any(["getServerDetails"], [handle if handle != null else _request_handle, int(index)])
	if typeof(d) != TYPE_DICTIONARY:
		return
	var addr := str(d.get("ip", d.get("address", "")))
	var port := int(d.get("game_port", d.get("port", 0)))
	var meta := decode_tags(str(d.get("game_tags", d.get("tags", ""))))
	meta[SessionKeys.MAP_NAME] = str(d.get("map", SessionKeys.DEFAULT_MAP))
	meta[SessionKeys.SERVER_NAME] = str(d.get("name", ""))
	if addr == "" or port <= 0:
		return
	_found.append({"id": "%s:%d" % [addr, port], "name": str(d.get("name", addr)), "ip": addr, "port": port, "meta": meta, "source": "steam"})


func _on_refresh_complete(_a = null, _b = null, _c = null) -> void:
	_finish("find", true, {"payload": _found.duplicate(true)})


func cancel_find() -> void:
	if _steam != null and _request_handle != null:
		_call_any(["cancelQuery"], [_request_handle])
	for rid in _pending.keys():
		if _pending[rid]["kind"] == "find":
			_pending.erase(rid)


## У сервера из списка Steam адрес уже известен, дополнительный запрос не нужен: строка подключения готова сразу
## (у Epic это GetResolvedConnectString после JoinSession). Ответ всё равно приходит асинхронно, на следующем poll.
func join_session(result: Dictionary) -> int:
	if _steam == null or str(result.get("ip", "")) == "":
		return -1
	var rid := _queue("join", 2000)
	_pending[rid]["done"] = true
	_pending[rid]["ok"] = true
	_pending[rid]["status"] = ""
	_pending[rid]["connect"] = "%s:%d" % [result["ip"], int(result["port"])]
	return rid


func leave_session() -> void:
	cancel_find()
	for rid in _pending.keys():
		if _pending[rid]["kind"] == "join":
			_pending.erase(rid)


func shutdown() -> void:
	if _steam != null:
		for pair in [["server_connected", _on_server_connected], ["server_connect_failure", _on_server_failed],
				["server_responded", _on_server_responded], ["refresh_complete", _on_refresh_complete]]:
			if _steam.has_signal(pair[0]) and _steam.is_connected(pair[0], pair[1]):
				_steam.disconnect(pair[0], pair[1])
	_pending.clear()

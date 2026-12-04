extends Object
## Двойник GodotSteam для тестов SteamBackend (ПР №7): те же имена методов и сигналов, которые использует адаптер,
## но вместо Steam — запись вызовов. Проверяет ЛОГИКУ адаптера, а не соответствие настоящему GodotSteam.

signal server_connected
signal server_connect_failure(result: int, still_retrying: bool)
signal server_responded(handle: int, index: int)
signal refresh_complete(handle: int, response: int)

var calls: Array = []
var init_status := 0
var servers: Array = []            # что вернёт getServerDetails(handle, index)


func run_callbacks() -> void:
	pass


func serverInitEx(ip: String, game_port: int, query_port: int, mode: int, version: String) -> Dictionary:
	calls.append(["serverInitEx", ip, game_port, query_port, mode, version])
	return {"status": init_status, "verbal": "fake status %d" % init_status}


func setProduct(v: String) -> void:
	calls.append(["setProduct", v])


func setGameDescription(v: String) -> void:
	calls.append(["setGameDescription", v])


func setDedicatedServer(v: bool) -> void:
	calls.append(["setDedicatedServer", v])


func setServerName(v: String) -> void:
	calls.append(["setServerName", v])


func setMapName(v: String) -> void:
	calls.append(["setMapName", v])


func setMaxPlayerCount(v: int) -> void:
	calls.append(["setMaxPlayerCount", v])


func setPasswordProtected(v: bool) -> void:
	calls.append(["setPasswordProtected", v])


func setGameTags(v: String) -> void:
	calls.append(["setGameTags", v])


func setKeyValue(k: String, v: String) -> void:
	calls.append(["setKeyValue", k, v])


func logOnAnonymous() -> void:
	calls.append(["logOnAnonymous"])


func setAdvertiseServerActive(v: bool) -> void:
	calls.append(["setAdvertiseServerActive", v])


func getSteamID() -> int:
	return 76561198000000001


func logOff() -> void:
	calls.append(["logOff"])


func serverShutdown() -> void:
	calls.append(["serverShutdown"])


func steamInitEx(app_id: int, embed: bool) -> Dictionary:
	calls.append(["steamInitEx", app_id, embed])
	return {"status": 0}


func requestInternetServerList(app_id: int, filters: Array) -> int:
	calls.append(["requestInternetServerList", app_id, filters])
	return 42


func getServerDetails(handle: int, index: int) -> Dictionary:
	calls.append(["getServerDetails", handle, index])
	return servers[index] if index >= 0 and index < servers.size() else {}


func cancelQuery(handle: int) -> void:
	calls.append(["cancelQuery", handle])


func names() -> Array:
	return calls.map(func(c: Array) -> String: return c[0])

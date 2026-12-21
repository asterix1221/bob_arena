class_name SessionKeys
extends RefCounted
## ПР №7: ключи метаданных игровой сессии (раздел D задания) и общие помощники.
## Это УЧЕБНЫЕ поля, а не зарезервированные ключи Steam. Реестр (RegistryBackend) хранит их как пары строка -> строка;
## в Steam (SteamBackend) они уходят в setKeyValue и в game tags (см. docs/Steam_Integration.md, раздел 4).

const PROJECT_TAG := "PROJECT_TAG"     # метка проекта/команды: чужие серверы того же App ID (например, 480) отсекаются
const BUILD_ID := "BUILD_ID"           # идентификатор совместимой сборки: клиент другой версии не покажет чужой сервер
const MAP_NAME := "MAP_NAME"
const GAME_MODE := "GAME_MODE"
const MAX_PLAYERS := "MAX_PLAYERS"
const PLAYERS := "PLAYERS"             # текущее число игроков (обновляется сервером каждые несколько секунд)
const PHASE := "PHASE"                 # lobby | countdown | playing | ended: войти можно только в lobby (так устроен GameHost)
const ENCRYPT := "ENCRYPT"             # "1" — сервер требует шифрование ПР №6, клиент включит его сам
const RELAY := "RELAY"                 # "1" — к серверу можно подключиться и ЧЕРЕЗ РЕЛЕ реестра (хост за NAT; клиент пробует прямое, потом реле)
const SERVER_NAME := "SERVER_NAME"

const DEFAULT_PROJECT_TAG := "BobArena_IKBO-22-23"
const DEFAULT_MAP := "Arena"
const DEFAULT_MODE := "Deathmatch"
const PHASE_NAMES := ["lobby", "countdown", "playing", "ended"]


## Идентификатор сборки: версия игрового протокола + метка практики. Меняется при несовместимом изменении протокола.
static func build_id() -> String:
	return "proto%d-pr7" % Proto.GAME_PROTO


static func phase_name(phase: int) -> String:
	return PHASE_NAMES[phase] if phase >= 0 and phase < PHASE_NAMES.size() else "?"


## Описание сессии для публикации сервером.
static func make_info(server_name: String, port: int, players: int, max_players: int, phase: int, encrypt: bool, relay: bool = false) -> Dictionary:
	return {
		"name": server_name,
		"port": port,
		"meta": {
			PROJECT_TAG: DEFAULT_PROJECT_TAG,
			BUILD_ID: build_id(),
			MAP_NAME: DEFAULT_MAP,
			GAME_MODE: DEFAULT_MODE,
			MAX_PLAYERS: str(max_players),
			PLAYERS: str(players),
			PHASE: phase_name(phase),
			ENCRYPT: "1" if encrypt else "0",
			RELAY: "1" if relay else "0",
			SERVER_NAME: server_name,
		},
	}


## Можно ли сейчас войти: фаза lobby и есть свободное место. Проверка нужна и клиенту (отфильтровать результаты),
## и реестру (честный отказ на join вместо «зависшего» подключения).
static func is_joinable(meta: Dictionary) -> String:
	if str(meta.get(PHASE, "lobby")) != "lobby":
		return "in_progress"
	if int(str(meta.get(PLAYERS, "0"))) >= int(str(meta.get(MAX_PLAYERS, "4"))):
		return "full"
	return ""


## Клиентская проверка результата поиска (PDF: «если backend не поддерживает фильтр — проверьте результаты на клиенте»).
## Возвращает причину отбраковки или "" если результат подходит.
static func reject_reason(result: Dictionary, filter: Dictionary) -> String:
	var meta: Dictionary = result.get("meta", {})
	if str(meta.get(PROJECT_TAG, "")) != str(filter.get(PROJECT_TAG, DEFAULT_PROJECT_TAG)):
		return "project_tag"
	if str(meta.get(BUILD_ID, "")) != str(filter.get(BUILD_ID, build_id())):
		return "build_id"
	if str(result.get("ip", "")) == "" or int(result.get("port", 0)) <= 0 or int(result.get("port", 0)) > 65535:
		return "bad_address"
	return ""


## "ip:port" -> [ip, port] или [] при ошибке (строка подключения может прийти пустой или испорченной).
static func parse_connect_string(s: String) -> Array:
	var i := s.rfind(":")
	if i <= 0 or i == s.length() - 1:
		return []
	var ip := s.substr(0, i)
	var port_s := s.substr(i + 1)
	if not port_s.is_valid_int():
		return []
	var port := int(port_s)
	if port <= 0 or port > 65535:
		return []
	return [ip, port]

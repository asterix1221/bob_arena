class_name ServerConfig
extends RefCounted
## ПР №7: настройки выделенного сервера. Источники по приоритету: аргументы командной строки (после --) > переменные
## окружения BOB_* (так их передаёт compose.yaml) > значения по умолчанию.
##   --port=24680 --name="Bob Arena DS" --min-players=2 --lobby-wait=8 --result-wait=8 --encrypt=1
##   --session=none|registry|steam --registry=host:port --relay=1 --public-ip=1.2.3.4 --alive-file=/tmp/bob_alive --stop-file=/tmp/bob_stop
##   --quit-after=60 (штатно остановиться через N секунд — для проверок) --seed=N

const SESSIONS := ["none", "registry", "steam"]

var port := 24680
var server_name := "Bob Arena DS"
var min_players := 2
var max_players := GC.MAX_PLAYERS
var lobby_wait_s := 8.0
var result_wait_s := 8.0
var encrypt := false
var session := "none"
var registry := ""
var public_ip := ""
var relay := false                      # true: принимать игроков и через реле реестра (сервер за NAT / без проброса порта)
var alive_file := ""
var stop_file := ""
var status_every_s := 30.0
var quit_after_s := 0.0
var rng_seed := 0


static func from_sources(args: Dictionary, env: Callable = Callable()) -> ServerConfig:
	var c := ServerConfig.new()
	c.port = int(_pick(args, env, "port", "BOB_PORT", str(c.port)))
	c.server_name = str(_pick(args, env, "name", "BOB_NAME", c.server_name)).substr(0, 32)
	c.min_players = int(_pick(args, env, "min-players", "BOB_MIN_PLAYERS", str(c.min_players)))
	c.lobby_wait_s = float(_pick(args, env, "lobby-wait", "BOB_LOBBY_WAIT", str(c.lobby_wait_s)))
	c.result_wait_s = float(_pick(args, env, "result-wait", "BOB_RESULT_WAIT", str(c.result_wait_s)))
	c.encrypt = str(_pick(args, env, "encrypt", "BOB_ENCRYPT", "0")) not in ["0", "", "false"]
	c.session = str(_pick(args, env, "session", "BOB_SESSION", c.session))
	c.registry = str(_pick(args, env, "registry", "BOB_REGISTRY", ""))
	c.public_ip = str(_pick(args, env, "public-ip", "BOB_PUBLIC_IP", ""))
	c.relay = str(_pick(args, env, "relay", "BOB_RELAY", "0")) not in ["0", "", "false"]
	c.alive_file = str(_pick(args, env, "alive-file", "BOB_ALIVE_FILE", ""))
	c.stop_file = str(_pick(args, env, "stop-file", "BOB_STOP_FILE", ""))
	c.status_every_s = float(_pick(args, env, "status-every", "BOB_STATUS_EVERY", str(c.status_every_s)))
	c.quit_after_s = float(_pick(args, env, "quit-after", "BOB_QUIT_AFTER", "0"))
	c.rng_seed = int(_pick(args, env, "seed", "BOB_SEED", "0"))
	return c


static func _pick(args: Dictionary, env: Callable, arg_key: String, env_key: String, fallback: String) -> String:
	if args.has(arg_key):
		return String(args[arg_key])
	if env.is_valid():
		var v: String = env.call(env_key)
		if v != "":
			return v
	return fallback


## Список ошибок настроек (пустой — всё в порядке). Сервер с неверными настройками не запускается.
func validate() -> Array[String]:
	var errs: Array[String] = []
	if port < 1 or port > 65535:
		errs.append("порт %d вне диапазона 1..65535" % port)
	if min_players < 2 or min_players > max_players:
		errs.append("min-players = %d: нужно от 2 до %d" % [min_players, max_players])
	if lobby_wait_s < 0.0 or result_wait_s < 0.0:
		errs.append("lobby-wait и result-wait не могут быть отрицательными")
	if not (session in SESSIONS):
		errs.append("session = «%s»: допустимо none, registry, steam" % session)
	if session == "registry" and SessionKeys.parse_connect_string(registry).is_empty():
		errs.append("session=registry требует --registry=host:port (получено «%s»)" % registry)
	if relay and session != "registry":
		errs.append("--relay работает через реестр: нужен --session=registry --registry=host:port")
	if public_ip != "" and not public_ip.is_valid_ip_address():
		errs.append("public-ip «%s» — не IP-адрес" % public_ip)
	return errs

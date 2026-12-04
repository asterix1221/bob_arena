class_name RegistryRunner
extends Node
## ПР №7: процесс реестра серверов (`godot --headless --path godot -- --registry-server --port=24690 [--trust-ip=1]`).
## Остановка — stop-файлом (--stop-file=...) или закрытием окна; статистика пишется в журнал раз в 30 с.

var server := RegistryServer.new()
var stop_file := ""
var quit_on_stop := true
var _poll_t := 0.0
var _stat_t := 30.0


func start(args: Dictionary) -> bool:
	var port := int(args.get("port", 24690))
	server.trust_reported_ip = String(args.get("trust-ip", "0")) not in ["0", "", "false"]
	stop_file = String(args.get("stop-file", ""))
	var err := server.listen(port)
	if err != OK:
		print("%s [ERROR] реестр: порт %d занят (ошибка %d)" % [_ts(), port, err])
		return false
	print("%s [INFO] РЕЕСТР запущен: UDP-порт %d, доверять ip из reg: %s, TTL записи %d с" % [_ts(), port, server.trust_reported_ip, RegistryServer.TTL_MS / 1000])
	return true


func _process(dt: float) -> void:
	if not server.is_open:
		return
	server.poll(Time.get_ticks_msec())
	_poll_t += dt
	if _poll_t >= 0.25:
		_poll_t = 0.0
		if stop_file != "" and FileAccess.file_exists(stop_file):
			_stop("stop-файл")
	_stat_t -= dt
	if _stat_t <= 0.0:
		_stat_t = 30.0
		print("%s [INFO] РЕЕСТР: серверов %d, %s" % [_ts(), server.entries.size(), server.stats])


func _notification(what: int) -> void:
	if what == NOTIFICATION_WM_CLOSE_REQUEST:
		_stop("запрос закрытия окна")


func _stop(why: String) -> void:
	if not server.is_open:
		return
	server.close()
	print("%s [INFO] РЕЕСТР остановлен (%s)" % [_ts(), why])
	if quit_on_stop:
		get_tree().quit(0)


static func _ts() -> String:
	return Time.get_datetime_string_from_system(true).replace("T", " ")

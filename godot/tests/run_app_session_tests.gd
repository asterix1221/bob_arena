extends SceneTree
## ПР №7: сквозной тест интерфейса — «Найти сервер» -> список -> «Подключиться» -> лобби на ВЫДЕЛЕННОМ сервере -> выход -> повторный
## поиск и вход без перезапуска; пустой список; сервер исчез; сервер из списка не отвечает. Реальные кадры и UDP localhost.
##   godot --headless --path godot -s res://tests/run_app_session_tests.gd

var passed := 0
var failed := 0
var current := ""


func check(cond: bool, msg: String = "") -> void:
	if not cond:
		failed += 1
		print("  FAIL [%s] %s" % [current, msg])


func _wait_until(cond: Callable, timeout_s: float) -> bool:
	var end := Time.get_ticks_msec() + int(timeout_s * 1000.0)
	while Time.get_ticks_msec() < end:
		if cond.call():
			return true
		await process_frame
	return false


func _initialize() -> void:
	current = "интерфейс поиска серверов"
	await t_flow()
	if failed == 0:
		passed += 1
		print("  ok   %s" % current)
	print("\n%d тестов, %d провалено" % [passed + failed, failed])
	quit(1 if failed > 0 else 0)


class Reg extends Node:
	var server := RegistryServer.new()

	func _process(_dt: float) -> void:
		server.poll(Time.get_ticks_msec())


func t_flow() -> void:
	var reg := Reg.new()
	root.add_child(reg)
	check(reg.server.listen(27300) == OK, "реестр запущен")
	var ds := DedicatedServer.new()
	ds.quit_on_stop = false
	root.add_child(ds)
	check(ds.start(ServerConfig.from_sources({"port": "27301", "name": "Тест-арена", "session": "registry", "registry": "127.0.0.1:27300", "lobby-wait": "60", "status-every": "0"})), "выделенный сервер стартовал")
	check(await _wait_until(func() -> bool: return ds.session_state == "registered", 3.0), "сервер опубликовал сессию")

	var app: App = load("res://scenes/main.tscn").instantiate()
	root.add_child(app)
	await process_frame
	await process_frame
	check(app.screen == "menu", "старт в меню")
	app.ui.servers_open_requested.emit()
	check(app.screen == "servers" and app.ui.servers.visible and not app.ui.menu.visible, "экран поиска открыт")
	app.ui.servers_search_requested.emit("registry", "127.0.0.1:27300")
	check(app.session != null and app.session.state == SessionService.SEARCHING and app.ui.servers_find_btn.disabled, "Searching: кнопка «Найти» заблокирована")
	app.ui.servers_search_requested.emit("registry", "127.0.0.1:27300")
	check(app.session.stats["busy_ignored"] == 1 and app.session.stats["finds"] == 1, "повторное нажатие не плодит запросов")
	check(await _wait_until(func() -> bool: return app.session.state == SessionService.RESULTS_READY, 3.0), "ResultsReady")
	check(app.ui.servers_list.item_count == 1 and app.ui.servers_list.get_item_text(0).contains("Тест-арена") and app.ui.servers_list.get_item_text(0).contains("lobby"), "в списке один сервер: %s" % [app.ui.servers_list.get_item_text(0) if app.ui.servers_list.item_count > 0 else "—"])
	check(app.ui.servers_join_btn.disabled, "пока ничего не выбрано, «Подключиться» неактивна")
	app.ui.servers_list.select(0)
	app.ui.servers_list.item_selected.emit(0)
	check(not app.ui.servers_join_btn.disabled, "после выбора «Подключиться» активна")
	app.ui.servers_join_requested.emit(0)
	check(app.session.state == SessionService.JOINING, "Joining")
	check(await _wait_until(func() -> bool: return app.screen == "lobby" and app.session.state == SessionService.IN_GAME, 5.0), "вошли в лобби выделенного сервера, InGame")
	check(ds.host.slots.size() == 1 and app.my_id >= 0, "на сервере один слот (игрок #%d), локального игрока нет" % app.my_id)
	check(await _wait_until(func() -> bool: return ds.session_state == "registered" and _players_in_registry(reg) == "1", 3.0), "реестр показывает 1 игрока")
	# выход -> снова поиск без перезапуска
	app.leave_to_menu()
	check(app.screen == "servers" and app.session.state == SessionService.IDLE and app.ui.servers_list.item_count == 0, "выход ведёт к поиску, состояние сессии очищено")
	check(await _wait_until(func() -> bool: return ds.host.slots.is_empty(), 3.0), "слот освобождён на сервере")
	app.ui.servers_search_requested.emit("registry", "127.0.0.1:27300")
	check(await _wait_until(func() -> bool: return app.session.state == SessionService.RESULTS_READY, 3.0) and app.ui.servers_list.item_count == 1, "повторный поиск находит сервер")
	app.ui.servers_list.select(0)
	app.ui.servers_join_requested.emit(0)
	check(await _wait_until(func() -> bool: return app.screen == "lobby" and ds.host.slots.size() == 1, 5.0), "повторное подключение без перезапуска приложения")
	app.leave_to_menu()
	await _wait_until(func() -> bool: return ds.host.slots.is_empty(), 3.0)
	# запись есть, но сервера нет: Welcome не приходит -> Error и возврат к поиску
	reg.server.entries["ghost0001"] = {"ip": "127.0.0.1", "src_ip": "127.0.0.1", "port": 27399, "name": "Призрак", "meta": SessionKeys.make_info("Призрак", 27399, 0, 4, GC.PHASE_LOBBY, false)["meta"], "seen_ms": Time.get_ticks_msec()}
	app.ui.servers_search_requested.emit("registry", "127.0.0.1:27300")
	await _wait_until(func() -> bool: return app.session.state == SessionService.RESULTS_READY, 3.0)
	check(app.ui.servers_list.item_count == 2, "в списке два сервера (настоящий и призрак)")
	var ghost := -1
	for i in app.session.results.size():
		if app.session.results[i]["name"] == "Призрак":
			ghost = i
	app.ui.servers_list.select(ghost)
	app.ui.servers_join_requested.emit(ghost)
	check(await _wait_until(func() -> bool: return app.session.state == SessionService.ERROR, 9.0), "сервер не ответил -> Error (%s)" % app.session.last_error)
	check(app.screen == "servers" and app.session.last_error["code"] == "travel_failed" and app.ui.servers_status.text.contains("Error"), "сообщение об ошибке на экране поиска")
	check(not app.ui.servers_find_btn.disabled, "после ошибки можно искать снова")
	reg.server.entries.erase("ghost0001")
	# сервер остановлен штатно -> из поиска исчез
	ds.request_stop("тест")
	await _wait_until(func() -> bool: return reg.server.entries.is_empty(), 3.0)
	app.ui.servers_search_requested.emit("registry", "127.0.0.1:27300")
	check(await _wait_until(func() -> bool: return app.session.state == SessionService.RESULTS_READY, 3.0) and app.ui.servers_list.item_count == 0 and app.session.status_text.contains("не найдено"), "после остановки сервера список пуст: %s" % app.session.status_text)
	# неверный адрес реестра и недоступный Steam
	app.ui.servers_search_requested.emit("registry", "без-порта")
	check(app.ui.servers_status.text.contains("Неверный адрес"), "неверный адрес реестра показан в статусе")
	app.ui.servers_search_requested.emit("steam", "")
	check(app.session.state == SessionService.ERROR and app.session.last_error["code"] == "unavailable" and app.ui.servers_status.text.contains("GodotSteam"), "Steam без GodotSteam: понятная ошибка, приложение работает: %s" % app.ui.servers_status.text)
	app.ui.servers_back_requested.emit()
	check(app.screen == "menu" and app.ui.menu.visible, "«Назад» ведёт в меню")
	app.queue_free()
	reg.queue_free()
	ds.queue_free()


func _players_in_registry(reg: Reg) -> String:
	for e in reg.server.entries.values():
		return str(e["meta"].get(SessionKeys.PLAYERS, "?"))
	return "—"

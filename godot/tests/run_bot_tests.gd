extends SceneTree
## Регрессионные тесты бота (BotBrain), баги из ПР №7: бот не поворачивался к игроку за спиной (стоял и бил воздух)
## и сам слетал с платформы рывком. Без сети: PlatSim + Combat на двух состояниях. Запуск:
##   godot --headless --path godot -s res://tests/run_bot_tests.gd

var passed := 0
var failed := 0
var current := ""


func check(cond: bool, msg: String = "") -> void:
	if not cond:
		failed += 1
		print("  FAIL [%s] %s" % [current, msg])


func run(name: String, fn: Callable) -> void:
	current = name
	var before := failed
	fn.call()
	if failed == before:
		passed += 1
		print("  ok   %s" % name)


func _init() -> void:
	print("== Бот ==")
	run("игрок за спиной: бот разворачивается и попадает", t_behind)
	run("игрок перебегает за спину снова и снова: бот не бьёт воздух", t_behind_repeated)
	run("бот никогда не слетает с платформы сам (рывок, прыжок, все платформы и позиции цели)", t_no_self_fall)
	run("цель на другом уровне: бот не стоит на месте", t_other_level)
	print("\n%d тестов, %d провалено" % [passed + failed, failed])
	quit(1 if failed > 0 else 0)


class World:
	var bot := PState.new()
	var dummy := PState.new()
	var client: GameClient
	var brain := BotBrain.new()
	var tick := 0
	var hits := 0                       # попаданий бота по манекену
	var last_hit := {}
	var stats := {}
	var min_dist_after_hit := 0

	func _init(bx: float, by: float, dx: float, dy: float) -> void:
		client = GameClient.new(NetNode.new(UdpLink.new(1)), 1)
		client.my_id = 0
		client.phase = GC.PHASE_PLAYING
		client.state = bot
		_place(bot, bx, by)
		_place(dummy, dx, dy)
		brain.aggression = 14

	static func _place(s: PState, x: float, y: float) -> void:
		s.x = int(x * GC.SUB)
		s.y = int(y * GC.SUB)
		s.on_ground = true
		s.vx = 0
		s.vy = 0
		s.hp = 100
		s.alive = true

	func step() -> void:
		tick += 1
		client.pub = {1: {"x": dummy.x / float(GC.SUB), "y": dummy.y / float(GC.SUB), "vx": 0, "vy": 0, "hp": dummy.hp, "flags": 1, "buffs": 0}}
		var cmd := brain.think(client)
		PlatSim.step(bot, cmd[0], cmd[1])
		PlatSim.step(dummy, 0, 0)
		for ev in Combat.resolve_hits({0: bot, 1: dummy}, tick, last_hit, stats):
			if int(ev["kind"]) == GC.EV_HIT and int(ev["a"]) == 0:
				hits += 1
		dummy.hp = 100
		dummy.alive = true


func t_behind() -> void:
	var w := World.new(600, 460, 590, 460)   # манекен ЗА спиной (бот смотрит вправо)
	w.bot.facing = 1
	for i in 150:
		w.step()
	check(w.hits >= 1, "бот так и не ударил игрока за спиной (hits=%d, facing=%d)" % [w.hits, w.bot.facing])


func t_behind_repeated() -> void:
	var w := World.new(640, 460, 620, 460)
	w.bot.facing = 1
	var swings_at_air := 0
	var prev_kind := 0
	for i in 1500:
		if i % 70 == 0:
			# манекен «перебегает» на другую сторону вплотную к боту
			var side := -1 if (i / 70) % 2 == 0 else 1
			World._place(w.dummy, w.bot.x / float(GC.SUB) + side * 22.0, 460)
		w.step()
		# бот не должен ЗАМАХИВАТЬСЯ в сторону, противоположную цели, пока цель вплотную
		var d := (w.dummy.x - w.bot.x) / float(GC.SUB)
		if w.bot.atk_kind != 0 and prev_kind == 0 and absf(d) < 40.0 and (1 if d > 0 else -1) != w.bot.facing:
			swings_at_air += 1
		prev_kind = w.bot.atk_kind
	check(w.hits >= 8, "мало попаданий: %d (бот не успевает разворачиваться)" % w.hits)
	check(swings_at_air <= 1, "слишком много ударов в пустоту при цели за спиной: %d" % swings_at_air)


func t_no_self_fall() -> void:
	var starts := [[460, 460], [800, 460], [180, 330], [1100, 330]]
	var targets: Array = []
	for p in GC.PLATFORMS_PX:
		for x in range(int(p[0]) + 10, int(p[1]) - 5, 70):
			targets.append([x, p[2]])
	var runs := 0
	var falls := 0
	var worst := ""
	for s in starts:
		for t in targets:
			var w := World.new(s[0], s[1], t[0], t[1])
			runs += 1
			for i in 1500:
				w.step()
				# манекен не падает: если унесло ударом — возвращаем на место
				if w.dummy.y / float(GC.SUB) > 520.0 or w.dummy.x < 0 or w.dummy.x > 1280 * GC.SUB:
					World._place(w.dummy, t[0], t[1])
				if w.bot.y / float(GC.SUB) > 475.0 or not w.bot.alive:
					falls += 1
					worst = "старт %s, цель %s, тик %d" % [str(s), str(t), i]
					break
	check(falls == 0, "бот слетел с платформы в %d из %d сценариев (первый: %s)" % [falls, runs, worst])


func t_other_level() -> void:
	var w := World.new(420, 460, 150, 330)   # цель на верхней платформе слева
	var x0: float = w.bot.x / float(GC.SUB)
	var moved := 0.0
	for i in 900:
		w.step()
		moved = maxf(moved, absf(w.bot.x / float(GC.SUB) - x0))
	check(moved > 60.0, "бот стоит на месте, когда цель на другом уровне (сдвиг %.0f px)" % moved)

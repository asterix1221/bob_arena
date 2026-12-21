class_name BotBrain
extends RefCounted
## Простой бот-тренер: бежит к ближайшему живому противнику на том же уровне, бьёт в упор, не сходит с края платформы.
## Пользуется только тем, что видит обычный клиент (свои состояние и публичные состояния соперников из снимка).

var n := 0
var enabled := true         # false — бот стоит (для скриншотов/отладки)
var aggression := 14        # раз в сколько тиков пробует ударить (меньше — агрессивнее)

## Дистанция рывка, px (скорость × тики) — для проверки, что рывок не унесёт бота с платформы.
const JUMP_HOLD_TICKS := 40      # сколько тиков держать кнопку прыжка (подъём ~42 тика)
const DASH_TRAVEL_PX := GC.DASH_SPEED * GC.DASH_TICKS / float(GC.SUB)


## Возвращает [axis, buttons] на текущий тик.
func think(c: GameClient) -> Array:
	n += 1
	var held := 0
	if _jump_hold > 0:
		_jump_hold -= 1
		held = Proto.BTN_JUMP_HELD     # удерживаем прыжок: без этого срабатывает «короткий прыжок» (JUMP_CUT)
	if not enabled:
		return [0, 0]
	var me := c.state
	if not me.alive or c.phase != GC.PHASE_PLAYING:
		return [0, 0]
	var my_x := me.x / float(GC.SUB)
	var my_y := me.y / float(GC.SUB)
	var best := {}
	var best_d := 1e9
	for id in c.pub.keys():
		if id == c.my_id:
			continue
		var e: Dictionary = c.pub[id]
		if int(e["flags"]) & 1 == 0:
			continue
		var d := absf(e["x"] - my_x) + absf(e["y"] - my_y) * 2.0
		if d < best_d:
			best_d = d
			best = e
	if best.is_empty():
		return [0, 0]
	var dx: float = best["x"] - my_x
	var dy: float = best["y"] - my_y
	var want := 1 if dx > 0.0 else -1               # в какую сторону цель
	var plat := _platform_of(my_x, my_y)             # платформа под ботом ([x1, x2, y]) или [] (в воздухе)
	var axis := 0
	var buttons := 0
	var same_level := absf(dy) < 70.0
	var leaping := false                             # осознанный переход на другую платформу: край не охраняем
	if plat.is_empty():
		# В воздухе или на самом краю (центр уже за краем платформы): рулим к платформе — цели, а если её нет, к ближайшей.
		var goal := _goal if not _goal.is_empty() else _nearest_platform(my_x, my_y)
		axis = _steer(my_x, clampf(best["x"] if not _goal.is_empty() else (goal[0] + goal[1]) * 0.5, goal[0] + 30.0, goal[1] - 30.0))
		return [axis, held]
	_goal = []
	if same_level:
		if dx > 28.0: axis = 127
		elif dx < -28.0: axis = -127
		elif me.facing != want:
			# Игрок вплотную и ЗА СПИНОЙ: персонаж поворачивается только при движении, поэтому подталкиваем к цели
			# малой скоростью — иначе бот стоял бы и бил по воздуху.
			axis = 24 * want
	elif not plat.is_empty():
		# Цель на другом уровне: платформа цели, и можно ли до неё допрыгнуть/дойти (щель между краями <= 120 px).
		var tp := _platform_of(best["x"], best["y"])
		var gap := 9999.0
		if not tp.is_empty():
			gap = maxf(maxf(plat[0] - tp[1], tp[0] - plat[1]), 0.0)
		var tx := clampf(best["x"], plat[0] + 30.0, plat[1] - 30.0)
		if not tp.is_empty() and gap <= 120.0:
			tx = clampf(best["x"], tp[0] + 30.0, tp[1] - 30.0)
			if gap > 0.0:
				# платформы разделены щелью: идём к краю, у края — прыжок вверх или шаг вниз
				var edge: float = plat[1] if tp[0] > plat[1] else plat[0]
				var dir := 1 if tp[0] > plat[1] else -1
				var to_edge: float = (edge - my_x) * dir
				if to_edge > 24.0:
					axis = 127 * dir
				else:
					axis = 127 * dir
					leaping = true
					_goal = tp
					if dy < 0.0 and me.on_ground:
						buttons |= Proto.BTN_JUMP
			else:
				# платформы друг над другом: наверх — прыжок, вниз — спрыгивание
				axis = _steer(my_x, tx)
				if me.on_ground and absf(tx - my_x) < 60.0:
					if dy < 0.0 and n % 45 == 0:
						buttons |= Proto.BTN_JUMP
						_goal = tp
					elif dy > 0.0 and n % 30 == 0:
						buttons |= Proto.BTN_JUMP | Proto.BTN_DOWN
						_goal = tp
		else:
			axis = _steer(my_x, tx)          # до цели не добраться: подходим на своей платформе
	# не сходить с края платформы
	if axis != 0 and me.on_ground and not leaping and not (buttons & Proto.BTN_DOWN):
		var ahead := my_x + (1.0 if axis > 0 else -1.0) * 22.0
		if plat.is_empty() or ahead < plat[0] or ahead > plat[1]:
			axis = 0
	# удар — только если цель реально перед лицом (иначе бьём воздух)
	if me.facing == want and absf(dx) < 72.0 and absf(dy) < 50.0 and n % aggression == 0:
		buttons |= Proto.BTN_HEAVY if n % (aggression * 4) == 0 else Proto.BTN_LIGHT
	if same_level and dy < -60.0 and me.on_ground and n % 90 == 0:
		buttons |= Proto.BTN_JUMP
	# Рывок: только если вся его дистанция остаётся над текущей платформой (иначе бот слетал бы с края сам).
	if same_level and absf(dx) > 200.0 and me.on_ground and n % 200 == 0 and not plat.is_empty() and me.facing == want:
		var land := my_x + want * (DASH_TRAVEL_PX + 30.0)
		if land > plat[0] and land < plat[1]:
			buttons |= Proto.BTN_DASH
			axis = 127 * want
	if buttons & Proto.BTN_JUMP:
		_jump_hold = JUMP_HOLD_TICKS
		buttons |= Proto.BTN_JUMP_HELD
	return [axis, buttons | held]


var _jump_hold := 0
var _goal: Array = []        # платформа, на которую бот сейчас прыгает/спускается


static func _steer(x: float, tx: float) -> int:
	if tx - x > 20.0:
		return 127
	if tx - x < -20.0:
		return -127
	return 0


## Платформа, на которой стоит точка (x, y в px): [x1, x2, y_верха] или [].
static func _platform_of(x: float, y: float) -> Array:
	for p in GC.PLATFORMS_PX:
		if absf(y - p[2]) < 3.0 and x >= p[0] and x <= p[1]:
			return p
	return []


## Ближайшая платформа ниже (или на уровне) точки — куда приземляться после прыжка/отбрасывания.
static func _nearest_platform(x: float, y: float) -> Array:
	var best: Array = GC.PLATFORMS_PX[0]
	var best_d := 1e9
	for p in GC.PLATFORMS_PX:
		if p[2] < y - 150.0:
			continue
		var cx := clampf(x, p[0], p[1])
		var d := absf(cx - x) + absf(p[2] - y) * 0.5
		if d < best_d:
			best_d = d
			best = p
	return best

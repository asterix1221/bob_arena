class_name SessionPublisher
extends RefCounted
## ПР №7: публикация сессии ХОСТОМ-ИГРОКОМ (Listen Server) в реестре — чтобы друзья из других сетей нашли игру в списке и вошли через
## реле, если у хоста нет проброса порта. Те же шаги, что у выделенного сервера: создать → «сердцебиение» с числом игроков и фазой →
## повтор при сбое → уничтожить при выходе. Ничего не знает про интерфейс: состояние читается из `state`.

signal state_changed(state: String)

const UPDATE_S := 3.0
const RETRY_S := 5.0

var backend: RegistryBackend
var info_fn: Callable                    # () -> Dictionary (SessionKeys.make_info)
var state := "idle"                      # idle | registering | registered | failed | destroyed

var _rid := -1
var _destroy_rid := -1
var _update_in := 0.0
var _retry_in := -1.0


func _init(registry_backend: RegistryBackend, info_provider: Callable) -> void:
	backend = registry_backend
	info_fn = info_provider
	backend.create_completed.connect(_on_create)
	backend.destroy_completed.connect(_on_destroy)


func start() -> void:
	if not backend.is_available():
		_change_state("failed")
		return
	_change_state("registering")
	_rid = backend.create_session(info_fn.call())
	if _rid < 0:
		_change_state("failed")
		_retry_in = RETRY_S


func notify_changed() -> void:
	if state == "registered":
		backend.update_session(info_fn.call())


func process(dt: float, now_ms: int) -> void:
	backend.poll(now_ms)
	if state == "registered":
		_update_in -= dt
		if _update_in <= 0.0:
			_update_in = UPDATE_S
			backend.update_session(info_fn.call())
	elif state == "failed" and _retry_in >= 0.0 and backend.is_available():
		_retry_in -= dt
		if _retry_in <= 0.0:
			_retry_in = -1.0
			start()


## Выход хоста: запись убираем из реестра сразу (ответ придёт асинхронно; не придёт — запись исчезнет по тайм-ауту реестра).
func stop() -> void:
	if state == "registered" or state == "registering":
		_destroy_rid = backend.destroy_session()
		backend.poll(Time.get_ticks_msec())
	_change_state("destroyed")


func dispose() -> void:
	if backend.create_completed.is_connected(_on_create):
		backend.create_completed.disconnect(_on_create)
	if backend.destroy_completed.is_connected(_on_destroy):
		backend.destroy_completed.disconnect(_on_destroy)
	backend.shutdown()


func _on_create(rid: int, ok: bool, _session_id: String) -> void:
	if rid != _rid:
		return
	_rid = -1
	if ok:
		_update_in = UPDATE_S
		_change_state("registered")
	else:
		_change_state("failed")
		_retry_in = RETRY_S


func _on_destroy(_rid_done: int, _ok: bool) -> void:
	pass


func _change_state(s: String) -> void:
	if s != state:
		state = s
		state_changed.emit(s)

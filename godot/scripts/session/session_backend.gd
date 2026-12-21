class_name SessionBackend
extends RefCounted
## ПР №7: интерфейс сессионного бэкенда. Аналог IOnlineSession из Online Subsystem Unreal: все операции АСИНХРОННЫЕ,
## результат приходит в сигнал-«делегат» завершения; сам вызов только ставит операцию в очередь (или возвращает -1,
## если начать нельзя — «невозможность начать асинхронную операцию» из задания).
## Реализации: RegistryBackend (UDP-реестр, проверяется целиком), SteamBackend (GodotSteam, см. docs/Steam_Integration.md).
## Каждый запрос получает номер; ответ несёт тот же номер — по нему сервис отличает свежий ответ от запоздавшего.

signal create_completed(request_id: int, ok: bool, session_id: String)
signal destroy_completed(request_id: int, ok: bool)
signal find_completed(request_id: int, ok: bool, results: Array)
## status: "" при успехе, иначе "gone" | "full" | "in_progress" | "error"; connect_string вида "ip:port".
signal join_completed(request_id: int, ok: bool, status: String, connect_string: String)

var backend_name := "base"
var _next_request := 1


func is_available() -> bool:
	return false


func unavailable_reason() -> String:
	return "бэкенд не реализован"


## Вызывать каждый кадр (аналог RunCallbacks в Steamworks): приём ответов, повтор отправки, тайм-ауты.
func poll(_now_ms: int) -> void:
	pass


# --- владелец сессии (выделенный сервер) ---

## info: {name, port, meta}. Возвращает номер запроса или -1.
func create_session(_info: Dictionary) -> int:
	return -1


## Обновить метаданные (число игроков, фаза). Без подтверждения: потерянное обновление исправит следующее.
func update_session(_info: Dictionary) -> void:
	pass


func destroy_session() -> int:
	return -1


# --- клиент ---

func find_sessions(_filter: Dictionary) -> int:
	return -1


func cancel_find() -> void:
	pass


func join_session(_result: Dictionary) -> int:
	return -1


## Клиент вышел из игры: очистить локальное состояние сессии (у реестра/Steam клиентского состояния нет, но интерфейс общий).
func leave_session() -> void:
	pass


func shutdown() -> void:
	pass


func _new_request_id() -> int:
	var r := _next_request
	_next_request += 1
	return r

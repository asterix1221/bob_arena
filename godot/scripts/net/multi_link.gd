class_name MultiLink
extends Link
## ПР №7: объединяет два канала под одним NetNode: прямой UdpLink и RelayLink (реле реестра). Игроки в одной сети/с пробросом порта
## приходят напрямую, остальные (за NAT) — через реле; игровой сервер их не различает. Номера собеседников реле сдвинуты на RELAY_BASE,
## чтобы не пересекаться с номерами UdpLink.

const RELAY_BASE := 10000

var direct: Link
var relay: Link


func _init(direct_link: Link, relay_link: Link) -> void:
	super._init(1)
	direct = direct_link
	relay = relay_link


func _raw_send(peer: int, data: PackedByteArray) -> void:
	if peer >= RELAY_BASE:
		relay._raw_send(peer - RELAY_BASE, data)
		sent_via_relay += 1
	else:
		direct._raw_send(peer, data)


var sent_via_relay := 0


func _raw_poll() -> Array:
	var out: Array = direct._raw_poll()
	for d in relay._raw_poll():
		out.append({"peer": int(d["peer"]) + RELAY_BASE, "data": d["data"]})
	return out


func forget_peer(peer: int) -> void:
	if peer >= RELAY_BASE:
		if relay.has_method("forget_peer"):
			relay.call("forget_peer", peer - RELAY_BASE)
	elif direct.has_method("forget_peer"):
		direct.call("forget_peer", peer)


func local_port() -> int:
	return direct.call("local_port") if direct.has_method("local_port") else 0


func close() -> void:
	super()
	direct.close()
	relay.close()

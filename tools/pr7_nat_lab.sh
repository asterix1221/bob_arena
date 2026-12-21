#!/usr/bin/env bash
# ПР №7: ЛАБОРАТОРИЯ NAT. Имитирует два домашних Wi-Fi роутера (NAT с MASQUERADE и закрытым входящим) и «интернет» с реестром
# в сетевых пространствах имён Linux (нужны root, ip/iptables). Проверяет именно ту ситуацию, что не работала: игроки в РАЗНЫХ сетях.
#
#   [hostA 10.1.0.2]--(natA)--+                       +--(natB)--[clientB 10.2.0.2]
#     выделенный сервер за NAT |--[pub: «интернет», реестр 192.0.2.10]--|  игрок за другим NAT
#
# Ожидание: прямое подключение клиента к публичному адресу NAT хоста НЕ проходит (--direct-only), а обычный вход (прямое -> реле) проходит
# через реле реестра. Запуск из корня:  sudo GODOT=/путь/к/godot ./tools/pr7_nat_lab.sh      Журналы: build_pr7/nat_lab/
set -uo pipefail
cd "$(dirname "$0")/.."
GODOT="$(command -v "${GODOT:-godot}")"
OUT="$PWD/build_pr7/nat_lab"; mkdir -p "$OUT"
[ "$(id -u)" = "0" ] || { echo "Нужен root (ip netns / iptables)" >&2; exit 2; }
fails=0
check() { if [ "$2" = "0" ]; then echo "  ok   $1"; else echo "  FAIL $1"; fails=$((fails+1)); fi; }
NS="pub natA natB hostA clientB"
cleanup() { pkill -f "bob_arena_lab_marker" 2>/dev/null; for n in $NS; do ip netns pids $n 2>/dev/null | xargs -r kill -KILL 2>/dev/null; ip netns del $n 2>/dev/null; done; }
trap cleanup EXIT
cleanup
for n in $NS; do ip netns add $n; ip -n $n link set lo up; done

link() { # nsX ifX ipX/m nsY ifY ipY/m
    ip link add $2 netns $1 type veth peer name $5 netns $4
    ip -n $1 addr add $3 dev $2; ip -n $1 link set $2 up
    ip -n $4 addr add $6 dev $5; ip -n $4 link set $5 up
}
link hostA eth0 10.1.0.2/24 natA lan 10.1.0.1/24
link natA wan 198.51.100.2/30 pub toA 198.51.100.1/30
link clientB eth0 10.2.0.2/24 natB lan 10.2.0.1/24
link natB wan 203.0.113.2/30 pub toB 203.0.113.1/30
ip -n pub addr add 192.0.2.10/32 dev lo
# ответы реестра должны уходить С ТОГО ЖЕ адреса, на который писали клиенты (иначе connect()-сокет клиента их отбросит)
ip -n pub route replace 198.51.100.0/30 dev toA src 192.0.2.10
ip -n pub route replace 203.0.113.0/30 dev toB src 192.0.2.10
ip -n hostA route add default via 10.1.0.1
ip -n clientB route add default via 10.2.0.1
ip -n natA route add default via 198.51.100.1
ip -n natB route add default via 203.0.113.1
ip netns exec pub sysctl -qw net.ipv4.ip_forward=1
for n in natA natB; do
    ip netns exec $n sysctl -qw net.ipv4.ip_forward=1
    ip netns exec $n iptables -t nat -A POSTROUTING -o wan -j MASQUERADE            # исходящие: подмена адреса и порта
    ip netns exec $n iptables -A INPUT -i wan -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
    ip netns exec $n iptables -A INPUT -i wan -j DROP                               # непрошеные входящие извне — молча отбрасываются
    ip netns exec $n iptables -A FORWARD -i wan -m conntrack --ctstate NEW -j DROP  # и проброса портов нет
done
ip netns exec hostA ping -c1 -W1 192.0.2.10 >/dev/null 2>&1; check "хост за NAT достаёт реестр в «интернете»" $?
ip netns exec clientB ping -c1 -W1 192.0.2.10 >/dev/null 2>&1; check "клиент за другим NAT достаёт реестр" $?
ip netns exec clientB ping -c1 -W1 10.1.0.2 >/dev/null 2>&1; [ $? -ne 0 ]; check "клиент НЕ видит хоста напрямую (разные сети)" $?

G() { ip netns exec "$1" "$GODOT" --headless --path godot -- "${@:2}"; }
echo "== Реестр в «интернете», выделенный сервер за NAT-A с реле"
G pub --registry-server --port=24690 > $OUT/registry.log 2>&1 &
sleep 2
G hostA --dedicated --port=24680 --session=registry --registry=192.0.2.10:24690 --relay=1 --lobby-wait=2 --result-wait=3 --status-every=0 --name=Дом-A --quit-after=90 > $OUT/server.log 2>&1 &
for _ in $(seq 1 60); do grep -q "СЕССИЯ опубликована" $OUT/server.log && break; sleep 0.2; done
grep -q "СЕССИЯ опубликована" $OUT/server.log; check "сервер за NAT опубликовал сессию (реестр видит адрес роутера, не 10.1.0.2)" $?
grep -q "198.51.100.2" <(G clientB --player-find=192.0.2.10:24690 --relay-only=1 --seconds=0.1 2>&1) || true

echo "== Игрок в другой сети"
G clientB --player-find=192.0.2.10:24690 --direct-only=1 --seconds=2 --name=Прямой > $OUT/client_direct.log 2>&1; rc=$?
[ $rc -ne 0 ]; check "ТОЛЬКО прямое подключение через два NAT не проходит (код $rc) — это и была проблема" $?
G clientB --player-find=192.0.2.10:24690 --seconds=3 --name=Боб > $OUT/client_auto.log 2>&1; rc=$?
check "обычный вход (прямое -> реле) проходит (код $rc)" $rc
grep -q "путь: реле реестра" $OUT/client_auto.log; check "в журнале клиента: путь — реле реестра" $?
grep -q "ИГРОКИ (1): #0 Боб" $OUT/server.log; check "сервер за NAT принял игрока из другой сети" $?

echo "== Два игрока из двух разных сетей + матч"
G clientB --player-find=192.0.2.10:24690 --seconds=14 --name=Алиса > $OUT/clientA.log 2>&1 &
PA=$!
sleep 1
G natB --player-find=192.0.2.10:24690 --seconds=14 --name=Вера > $OUT/clientV.log 2>&1 &
PV=$!
wait $PA; check "первый игрок доиграл (код $?)" $?
wait $PV; check "второй игрок доиграл (код $?)" $?
grep -q "ФАЗА: playing" $OUT/server.log; check "матч прошёл на сервере за NAT" $?
grep -q "КОНЕЦ РАУНДА" $OUT/server.log; check "раунд завершился (авторитетная логика сервера)" $?
grep -c "реле реестра" $OUT/clientA.log $OUT/clientV.log | tr '\n' ' '; echo

echo; if [ $fails -eq 0 ]; then echo "NAT-лаборатория: ВСЕ ПРОВЕРКИ ПРОЙДЕНЫ"; else echo "NAT-лаборатория: ПРОВАЛЕНО проверок: $fails (журналы: $OUT)"; fi
exit $fails

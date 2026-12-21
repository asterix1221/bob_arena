#!/usr/bin/env bash
# ПР №7: проверка Docker-образа на ЛОКАЛЬНОМ Docker (Linux/WSL/Docker Desktop с bash): запуск от не-root, публикация UDP-порта,
# журнал через docker logs, healthcheck, игровое подключение (probe), политика перезапуска после аварии, штатная остановка.
# Запуск из корня:  GODOT=/путь/к/godot ./tools/pr7_docker_check.sh
#   предварительно: ./deploy/build_server.sh  и  docker build -f deploy/Dockerfile -t bob-arena-server:pr7 .
# NET=host — для окружений без сети-моста (например, песочница CI): публикация -p тогда не проверяется (в отчёте это видно).
set -uo pipefail
cd "$(dirname "$0")/.."
GODOT="${GODOT:-godot}"
IMAGE="${IMAGE:-bob-arena-server:pr7}"
NAME=bob-arena-check
PORT="${PORT:-24680}"
OUT=build_pr7/docker; mkdir -p $OUT
fails=0
check() { if [ "$2" = "0" ]; then echo "  ok   $1"; else echo "  FAIL $1"; fails=$((fails+1)); fi; }
docker rm -f $NAME >/dev/null 2>&1 || true
trap 'docker rm -f $NAME >/dev/null 2>&1 || true' EXIT

if [ "${NET:-bridge}" = "host" ]; then NETARGS="--network=host"; echo "(режим NET=host: публикация порта -p не проверяется)"; else NETARGS="-p $PORT:$PORT/udp"; fi

echo "== 1. Запуск контейнера (как в задании: --restart unless-stopped, порт UDP, ограничения)"
docker run -d --name $NAME --restart unless-stopped $NETARGS --read-only --tmpfs /tmp --cap-drop ALL --security-opt no-new-privileges:true \
    -e BOB_PORT=$PORT -e BOB_NAME="Docker-проверка" -e BOB_LOBBY_WAIT=2 -e BOB_STATUS_EVERY=0 $IMAGE >/dev/null
check "контейнер запущен" $?
sleep 4
[ "$(docker inspect -f '{{.State.Running}}' $NAME)" = "true" ]; check "контейнер в состоянии running" $?
user=$(docker exec $NAME id -u); [ "$user" != "0" ]; check "процесс запущен от непривилегированного пользователя (uid $user)" $?
docker logs $NAME > $OUT/logs1.txt 2>&1
grep -q "локального игрока нет" $OUT/logs1.txt; check "docker logs показывает журнал сервера (Dedicated Server, без локального игрока)" $?
grep -q "ERROR" $OUT/logs1.txt; [ $? -ne 0 ]; check "в журнале запуска нет ошибок" $?
grep -q "ИГРОКИ\|СТАРТ" $OUT/logs1.txt; check "строка СТАРТ с портом и сборкой присутствует" $?

echo "== 2. Игровое подключение к контейнеру (probe), а не ping/состояние running"
"$GODOT" --headless --path godot -- --probe=127.0.0.1:$PORT > $OUT/probe.txt 2>&1; rc=$?
check "probe: сервер в контейнере отвечает как игровой (код $rc)" $rc

echo "== 3. Healthcheck"
for _ in $(seq 1 40); do h=$(docker inspect -f '{{.State.Health.Status}}' $NAME); [ "$h" = "healthy" ] && break; sleep 1; done
[ "$h" = "healthy" ]; check "healthcheck: $h" $?

echo "== 4. Авария процесса: контейнер перезапускается политикой unless-stopped"
before=$(docker inspect -f '{{.RestartCount}}' $NAME)
docker exec $NAME sh -c 'for p in /proc/[0-9]*; do grep -q '[B]obArenaServer' $p/cmdline 2>/dev/null && kill -9 ${p#/proc/}; done' >/dev/null 2>&1
for _ in $(seq 1 30); do after=$(docker inspect -f '{{.RestartCount}}' $NAME); [ "$after" -gt "$before" ] && break; sleep 1; done
[ "$after" -gt "$before" ]; check "RestartCount вырос: $before -> $after" $?
sleep 4
"$GODOT" --headless --path godot -- --probe=127.0.0.1:$PORT > $OUT/probe2.txt 2>&1; rc=$?
check "после аварии сервер снова принимает игровые подключения (код $rc)" $rc

echo "== 5. Штатная остановка командой docker stop"
t0=$(date +%s)
docker stop $NAME >/dev/null; t1=$(date +%s)
code=$(docker inspect -f '{{.State.ExitCode}}' $NAME)
[ "$code" = "0" ]; check "код выхода после docker stop = $code" $?
[ $((t1-t0)) -lt 9 ]; check "остановка заняла $((t1-t0)) с (< таймаута docker stop 10 с — без SIGKILL)" $?
docker logs $NAME > $OUT/logs2.txt 2>&1
grep -q "ОСТАНОВЛЕН" $OUT/logs2.txt; check "в журнале есть штатное «ОСТАНОВЛЕН»" $?
[ "$(docker inspect -f '{{.State.Running}}' $NAME)" = "false" ]; check "после stop контейнер НЕ перезапускается (unless-stopped)" $?

echo
if [ $fails -eq 0 ]; then echo "ПР №7 docker: ВСЕ ПРОВЕРКИ ПРОЙДЕНЫ"; else echo "ПР №7 docker: ПРОВАЛЕНО проверок: $fails (журналы в $OUT)"; fi
exit $fails

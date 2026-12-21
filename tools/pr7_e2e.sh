#!/usr/bin/env bash
# ПР №7: сквозная проверка на РЕАЛЬНЫХ процессах и UDP-сокетах (Linux/WSL/CI), без Docker:
#   реестр + УПАКОВАННЫЙ серверный билд (через deploy/entrypoint.sh, как в контейнере) + игроки без окна.
# Сценарий: probe -> два игрока находят сервер в реестре и играют -> один выходит, сервер и второй продолжают ->
# штатная остановка по SIGTERM (сессия уничтожена, игрокам уходит LEAVE) -> перезапуск -> сервер снова виден в поиске.
# Запуск из корня:  GODOT=/путь/к/godot ./tools/pr7_e2e.sh    (перед этим: ./deploy/build_server.sh)
# Журналы: build_pr7/e2e/*.log. Код возврата 0 — все проверки пройдены.
set -uo pipefail
cd "$(dirname "$0")/.."
GODOT="${GODOT:-godot}"
BUILD="build_pr7/server"
OUT="build_pr7/e2e"
GAME_PORT="${GAME_PORT:-24680}"
REG_PORT="${REG_PORT:-24690}"
[ -x "$BUILD/BobArenaServer.x86_64" ] || { echo "Нет $BUILD — сначала ./deploy/build_server.sh" >&2; exit 2; }
chmod +x "$BUILD/entrypoint.sh" "$BUILD/BobArenaServer.x86_64"   # билд с Windows/PowerShell приходит без бита исполнения
rm -rf "$OUT"; mkdir -p "$OUT"
fails=0
check() { if [ "$2" = "0" ]; then echo "  ok   $1"; else echo "  FAIL $1"; fails=$((fails+1)); fi; }
godot_run() { "$GODOT" --headless --path godot -- "$@"; }
has() { grep -q -- "$2" "$1"; }
pids=()
cleanup() { for p in "${pids[@]:-}"; do kill -KILL "$p" 2>/dev/null || true; done; }
trap cleanup EXIT

start_server() {   # $1 = имя журнала
    ( cd "$BUILD" && BOB_PORT=$GAME_PORT BOB_NAME="E2E-сервер" BOB_SESSION=registry BOB_REGISTRY=127.0.0.1:$REG_PORT \
        BOB_LOBBY_WAIT=2 BOB_RESULT_WAIT=3 BOB_STATUS_EVERY=0 BOB_STOP_FILE="$PWD/../e2e/stop" BOB_ALIVE_FILE="$PWD/../e2e/alive" \
        exec ./entrypoint.sh > "../e2e/$1.log" 2>&1 ) &
    SERVER_PID=$!
    pids+=("$SERVER_PID")
}
wait_for() {   # файл, шаблон, секунд
    for _ in $(seq 1 $(( $3 * 10 ))); do has "$1" "$2" && return 0; sleep 0.1; done; return 1
}

echo "== 1. Реестр и выделенный сервер (упакованный билд)"
godot_run --registry-server --port=$REG_PORT --trust-ip=1 > $OUT/registry.log 2>&1 & pids+=("$!")
wait_for $OUT/registry.log "РЕЕСТР запущен" 20; check "реестр запустился" $?
start_server server1
wait_for $OUT/server1.log "СЕССИЯ опубликована" 20; check "сервер запустился и опубликовал сессию" $?
has $OUT/server1.log "локального игрока нет"; check "в журнале подтверждён Dedicated Server (локального игрока нет)" $?
[ -f $OUT/alive ]; check "файл «жив» создан (для HEALTHCHECK)" $?

echo "== 2. Игровое подключение (probe), не ping"
godot_run --probe=127.0.0.1:$GAME_PORT > $OUT/probe1.log 2>&1; rc=$?
check "probe: сервер отвечает как игровой (код $rc)" $rc
has $OUT/probe1.log "PROBE OK"; check "probe: итоговая строка PROBE OK" $?

echo "== 3. Два игрока ищут сервер в реестре, играют; один выходит"
godot_run --player-find=127.0.0.1:$REG_PORT --name=Алиса --seconds=16 > $OUT/playerA.log 2>&1 & PA=$!
sleep 0.5
godot_run --player-find=127.0.0.1:$REG_PORT --name=Боб --leave-after=6 --seconds=16 > $OUT/playerB.log 2>&1 & PB=$!
wait $PB; rcB=$?
check "игрок Б вошёл через поиск и вышел штатно (код $rcB)" $rcB
has $OUT/playerB.log "Searching"; check "игрок Б: прошёл состояние Searching" $?
has $OUT/playerB.log "ResultsReady"; check "игрок Б: прошёл ResultsReady" $?
has $OUT/playerB.log "Joining"; check "игрок Б: прошёл Joining" $?
has $OUT/playerB.log "InGame"; check "игрок Б: достиг InGame" $?
kill -0 $SERVER_PID 2>/dev/null; check "сервер жив после выхода одного клиента" $?
wait $PA; rcA=$?
check "игрок А доиграл до конца (код $rcA)" $rcA
has $OUT/server1.log "ФАЗА: playing"; check "сервер сам запустил матч (лобби -> playing)" $?
has $OUT/server1.log "ИГРОКИ (2)"; check "сервер видел двух игроков" $?
has $OUT/server1.log "КОНЕЦ РАУНДА"; check "раунд завершился на сервере (серверно-авторитетные удары/падения)" $?
grep -q "снимков=[1-9]" $OUT/playerA.log; check "игрок А получал снимки состояния" $?

echo "== 4. Штатная остановка (как docker stop -> SIGTERM)"
kill -TERM $SERVER_PID; wait $SERVER_PID; rcS=$?
check "сервер завершился с кодом 0 (код $rcS)" $rcS
has $OUT/server1.log "СЕССИЯ уничтожена (подтверждено)"; check "сессия уничтожена владельцем с подтверждением реестра" $?
has $OUT/server1.log "ОСТАНОВЛЕН"; check "в журнале есть ОСТАНОВЛЕН" $?
[ ! -f $OUT/alive ]; check "файл «жив» удалён" $?
godot_run --player-find=127.0.0.1:$REG_PORT --seconds=1 > $OUT/find_none.log 2>&1; rc=$?
[ $rc -ne 0 ]; check "после остановки сервер из поиска исчез (поиск не находит, код $rc)" $?
rm -f $OUT/stop

echo "== 5. Перезапуск сервера: повторная регистрация и повторный вход без перезапуска клиента"
start_server server2
wait_for $OUT/server2.log "СЕССИЯ опубликована" 20; check "перезапущенный сервер снова опубликовал сессию" $?
godot_run --player-find=127.0.0.1:$REG_PORT --name=Вера --seconds=2 > $OUT/playerC.log 2>&1; rc=$?
check "новый клиент нашёл перезапущенный сервер и вошёл (код $rc)" $rc

echo "== 6. Аварийное завершение (kill -9) и устаревание записи по TTL"
pkill -KILL -f BobArenaServer.x86_64; wait $SERVER_PID 2>/dev/null
sleep 17
godot_run --player-find=127.0.0.1:$REG_PORT --seconds=1 > $OUT/find_ttl.log 2>&1; rc=$?
[ $rc -ne 0 ]; check "запись упавшего сервера исчезла по TTL (поиск не находит, код $rc)" $?

echo
if [ $fails -eq 0 ]; then echo "ПР №7 e2e: ВСЕ ПРОВЕРКИ ПРОЙДЕНЫ"; else echo "ПР №7 e2e: ПРОВАЛЕНО проверок: $fails (журналы в $OUT)"; fi
exit $fails

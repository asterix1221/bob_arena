#!/bin/sh
# PID 1 контейнера: запускает серверный билд и превращает SIGTERM/SIGINT (docker stop) в ШТАТНУЮ остановку.
# Godot 4.7 по SIGTERM просто умирает, не закрывая сессию и не предупреждая игроков, поэтому сигнал переводится в stop-файл,
# который сервер проверяет 4 раза в секунду: игрокам уходит LEAVE, сессия уничтожается в реестре/Steam, процесс выходит с кодом 0.
# Если сервер не остановился за BOB_STOP_TIMEOUT секунд (по умолчанию 8 — меньше таймаута docker stop в 10 с), его убивают.
# Все настройки сервера читает он сам: аргументы после имени образа или переменные BOB_* (см. deploy/compose.yaml).
set -u

STOP_FILE="${BOB_STOP_FILE:-/tmp/bob_stop}"
export BOB_STOP_FILE="$STOP_FILE"
export BOB_ALIVE_FILE="${BOB_ALIVE_FILE:-/tmp/bob_alive}"
rm -f "$STOP_FILE" "$BOB_ALIVE_FILE"

# stdbuf -oL: Godot при выводе не в терминал буферизует stdout блоками, и `docker logs` оставался бы пустым до выхода процесса.
stdbuf -oL ./BobArenaServer.x86_64 --headless -- "$@" &
pid=$!
echo "$pid" > /tmp/bob.pid       # pid сервера: по нему проверка аварии (docker exec ... kill -9) обходится без сложных кавычек

term() {
    echo "entrypoint: получен сигнал остановки, прошу сервер завершиться штатно"
    touch "$STOP_FILE"
    ( sleep "${BOB_STOP_TIMEOUT:-8}"; echo "entrypoint: сервер не остановился вовремя, убиваю"; kill -KILL "$pid" 2>/dev/null ) &
    watchdog=$!
    wait "$pid"
    code=$?
    kill "$watchdog" 2>/dev/null
    exit "$code"
}
trap term TERM INT

wait "$pid"
exit $?

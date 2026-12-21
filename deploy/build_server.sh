#!/usr/bin/env bash
# ПР №7: сборка серверного Linux-билда Bob Arena (аналог «Development Server» из Unreal: Server Target + cooking + packaging).
# Godot-вариант: пресет экспорта «Linux Dedicated Server» (godot/export_presets.cfg, режим dedicated server — из пакета
# выбрасываются текстуры, звук и прочие ресурсы, нужные только клиенту) + release-шаблон Linux того же номера версии.
# Результат: build_pr7/server/BobArenaServer.x86_64 (+ .pck, entrypoint.sh) — это и копируется в Docker-образ.
#
# Запуск из корня репозитория (Linux/WSL/CI):   GODOT=/путь/к/godot ./deploy/build_server.sh
# Переменные: GODOT (команда Godot 4.7.2), TEMPLATES_TPZ (уже скачанный архив шаблонов, чтобы не качать 1.3 ГБ).
set -euo pipefail

VERSION="4.7.2"
CHANNEL="stable"
TPZ_NAME="Godot_v${VERSION}-${CHANNEL}_export_templates.tpz"
TPZ_URL="https://github.com/godotengine/godot-builds/releases/download/${VERSION}-${CHANNEL}/${TPZ_NAME}"
TPZ_SHA512="ca4d71c4d7b81dfc15d1a98baa07534aa95b03fdda78a0075b06672e1648d2e5f40980c9adc28d23e1b92e732ee7bf3461997aa804af74ec2fcd7a93ccb84079"
TPZ_SIZE=1281349702      # байт: по размеру отличаем неполную загрузку от повреждённой
PRESET="Linux Dedicated Server"

cd "$(dirname "$0")/.."
GODOT="${GODOT:-godot}"

ver=$("$GODOT" --version 2>/dev/null | head -n1 || true)
case "$ver" in
    "${VERSION}.${CHANNEL}"*) ;;
    *) echo "Нужен Godot ${VERSION}.${CHANNEL}, найден: '${ver:-ничего}'. Укажите GODOT=/путь/к/godot" >&2; exit 1 ;;
esac

TPL_DIR="${XDG_DATA_HOME:-$HOME/.local/share}/godot/export_templates/${VERSION}.${CHANNEL}"
if [ ! -f "$TPL_DIR/linux_release.x86_64" ]; then
    tpz="${TEMPLATES_TPZ:-${XDG_CACHE_HOME:-$HOME/.cache}/bob_arena/$TPZ_NAME}"
    # неполный файл с итоговым именем — остаток прерванной загрузки: хеш не совпадёт никогда, удаляем и качаем заново
    if [ -z "${TEMPLATES_TPZ:-}" ] && [ -f "$tpz" ] && [ "$(stat -c %s "$tpz")" != "$TPZ_SIZE" ]; then
        echo "Файл шаблонов в кэше неполный или повреждён — удаляю и скачиваю заново."; rm -f "$tpz"
    fi
    if [ ! -f "$tpz" ]; then
        echo "Скачиваю шаблоны экспорта (≈1.3 ГБ, один раз; докачка при обрыве): $TPZ_URL"
        mkdir -p "$(dirname "$tpz")"
        curl -fL --retry 5 --retry-delay 3 -C - -o "$tpz.part" "$TPZ_URL" || true
        if [ "$(stat -c %s "$tpz.part" 2>/dev/null || echo 0)" != "$TPZ_SIZE" ]; then
            echo "Шаблоны скачаны не полностью (частичный файл $tpz.part; повторный запуск докачает). Проверьте соединение/прокси с GitHub." >&2; exit 1
        fi
        mv "$tpz.part" "$tpz"
    fi
    echo "Проверяю SHA-512 архива шаблонов…"
    if ! echo "${TPZ_SHA512}  ${tpz}" | sha512sum -c -; then
        [ -z "${TEMPLATES_TPZ:-}" ] && rm -f "$tpz"
        echo "SHA-512 не совпал: файл повреждён (кэш удалён, запустите ещё раз)." >&2; exit 1
    fi
    mkdir -p "$TPL_DIR"
    unzip -o -j "$tpz" "templates/linux_release.x86_64" "templates/version.txt" -d "$TPL_DIR" >/dev/null
fi

OUT="build_pr7/server"
rm -rf "$OUT"
mkdir -p "$OUT"
"$GODOT" --headless --path godot --import >/dev/null 2>&1 || true
"$GODOT" --headless --path godot --export-release "$PRESET" "../$OUT/BobArenaServer.x86_64"
cp deploy/entrypoint.sh "$OUT/entrypoint.sh"
chmod +x "$OUT/BobArenaServer.x86_64" "$OUT/entrypoint.sh"

echo
echo "Серверный билд готов: $OUT"
ls -l "$OUT"
sha256sum "$OUT/BobArenaServer.x86_64" "$OUT/BobArenaServer.pck"

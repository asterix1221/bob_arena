# ПР №7: runtime-образ выделенного сервера Bob Arena. В образ попадает ТОЛЬКО упакованный серверный билд
# (release-шаблон Godot + .pck из пресета «Linux Dedicated Server»), а не редактор и не исходники.
# Сборка (из КОРНЯ репозитория, после ./deploy/build_server.sh):
#   docker build -f deploy/Dockerfile -t bob-arena-server:pr7 .
FROM debian:12.8-slim

LABEL org.opencontainers.image.title="bob-arena-server" \
      org.opencontainers.image.description="Bob Arena: выделенный сервер (Godot 4.7.2, headless)" \
      org.opencontainers.image.version="pr7"

# Серверу нужна только glibc (проверено ldd: librt, libpthread, libdl, libm, libc) — дополнительных пакетов нет.
# Непривилегированный пользователь: процесс не имеет прав root даже при ошибке в сервере.
RUN useradd --uid 10001 --user-group --no-create-home --shell /usr/sbin/nologin bob

WORKDIR /srv/bob
COPY --chown=bob:bob build_pr7/server/ ./
# Билд мог собираться на Windows: там теряется бит исполнения, а скрипт может получить окончания строк CRLF (с ними
# `#!/bin/sh` не находится). Исправляем оба: работает и без BuildKit.
RUN sed -i 's/\r$//' /srv/bob/entrypoint.sh && chmod 0755 /srv/bob/entrypoint.sh /srv/bob/BobArenaServer.x86_64

USER bob

# У пользователя нет домашнего каталога (и корневая ФС может быть read-only): без этого Godot пишет в журнал запуска ошибки
# «Could not create directory /home/bob». Каталог пользовательских данных и журналов Godot — во временном /tmp.
ENV HOME=/tmp \
    XDG_DATA_HOME=/tmp/.local/share

# EXPOSE — только документация. Порт публикуется при запуске: -p 24680:24680/udp (см. compose.yaml).
EXPOSE 24680/udp

# «Жив» = главный цикл сервера обновил файл не позднее 20 с назад. Это НЕ проверка доступности по сети:
# достижимость из внешней сети проверяется игровым подключением (deploy/check_server.ps1 или --probe).
HEALTHCHECK --interval=10s --timeout=3s --start-period=15s --retries=3 \
    CMD sh -c 'test -f /tmp/bob_alive && [ $(( $(date +%s) - $(stat -c %Y /tmp/bob_alive) )) -lt 20 ]'

# entrypoint.sh превращает SIGTERM (docker stop) в штатную остановку; настройки — переменные BOB_* или аргументы после образа.
ENTRYPOINT ["/srv/bob/entrypoint.sh"]

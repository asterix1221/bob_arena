#!/usr/bin/env bash
# ПР №7: первичная настройка Ubuntu 22.04/24.04 VM под выделенный сервер: Docker + брандмауэр.
# Запуск на VM от root:  ADMIN_IP=<ваш IP> ./vm_setup.sh      (необязательно: GAME_PORT=24680 REGISTRY_PORT=24690 WITH_REGISTRY=1)
# Не запускался на реальной VM в рамках ПР: проверьте по docs/Deployment.md (раздел «Проверка с внешней сети»).
set -euo pipefail
: "${ADMIN_IP:?Укажите ADMIN_IP — адрес, с которого разрешён SSH}"
GAME_PORT="${GAME_PORT:-24680}"
REGISTRY_PORT="${REGISTRY_PORT:-24690}"

apt-get update
apt-get install -y --no-install-recommends docker.io docker-compose-v2 ufw ca-certificates
systemctl enable --now docker

ufw --force reset
ufw default deny incoming
ufw default allow outgoing
ufw allow from "$ADMIN_IP" to any port 22 proto tcp        # SSH — только с административного адреса
ufw allow "$GAME_PORT"/udp                                  # игровой порт
[ "${WITH_REGISTRY:-0}" = "1" ] && ufw allow "$REGISTRY_PORT"/udp
ufw --force enable
ufw status verbose

cat <<MSG

Важно: порты, опубликованные Docker (-p), обходят правила ufw (Docker пишет свои правила в iptables раньше ufw).
Поэтому защищённость определяется ТРЕМЯ слоями, и все три нужно согласовать:
  1) облачная группа безопасности/сетевой фильтр провайдера: открыть только UDP $GAME_PORT (и $REGISTRY_PORT для реестра), SSH — с $ADMIN_IP;
  2) публикуются только нужные порты в compose.yaml (остальное в контейнере наружу не выходит);
  3) при необходимости ограничить источники правилом в цепочке DOCKER-USER (iptables -I DOCKER-USER ...).
Проверка: игровым подключением из ДРУГОЙ сети (deploy/check_server.ps1), а не ping и не состоянием контейнера.
MSG

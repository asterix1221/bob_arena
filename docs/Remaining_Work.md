# Что в ПР №7 не удалось проверить или сделать самому — и как это сделать вам

Я работал в среде без Steam, без облачной VM и без реальных домашних сетей. Ниже — всё, что осталось, с подробными шагами. Ожидаемое время: 1–3 часа.

## 1. Проверка на облачной VM и из внешней сети (требование задания 4.2, «не менее двух клиентов из внешней сети»)

1. **VM:** Ubuntu 22.04/24.04, 1 vCPU / 1–2 ГБ RAM. Подойдёт любой провайдер (Yandex Cloud, VK Cloud, Selectel, Oracle Always Free и т.п.). Запишите публичный IP.
2. **Облачные правила (группа безопасности):** входящие — UDP 24680 (игра), UDP 24690 (реестр/реле), TCP 22 только с вашего IP. Остальное закрыто.
3. **Подготовка VM:** `scp -r deploy` на VM либо клонируйте репозиторий; на VM: `sudo ADMIN_IP=<ваш IP> ./deploy/vm_setup.sh` (ставит Docker и ufw; помните: Docker обходит ufw для опубликованных портов, защищает прежде всего облачная группа).
4. **Серверный билд:** на вашем ПК `.\deploy\build_server.ps1 -Godot <путь>` → папка `build_pr7\server`. Скопируйте её на VM в `build_pr7/server` (`scp -r`). Либо соберите там же (Godot 4.7.2 для Linux + `./deploy/build_server.sh`).
5. **Запуск:**
   ```bash
   docker build -f deploy/Dockerfile -t bob-arena-server:pr7 .
   export BOB_PUBLIC_IP=<IP VM> BOB_SESSION=registry BOB_REGISTRY=registry:24690 BOB_NAME="Bob Arena VM"
   docker compose -f deploy/compose.yaml --profile registry up -d
   docker compose -f deploy/compose.yaml logs -f server
   ```
   (в compose сервер видит реестр по имени `registry`; реестр запущен с `--trust-ip=1`, поэтому берёт адрес из `BOB_PUBLIC_IP`).
6. **Проверка игровым подключением с другой сети** (телефон-хотспот, другой провайдер, не ваш Wi-Fi):
   `.\deploy\check_server.ps1 -Godot <путь> -Server <IP VM>:24680` и `-Registry <IP VM>:24690`. Ожидается «РЕЗУЛЬТАТ: сервер отвечает как игровой».
7. **Два клиента из внешней сети:** два компьютера (или ПК + друг) в разных сетях запускают игру → «Найти сервер» → адрес реестра `IP_VM:24690` → «Найти» → «Подключиться». Зафиксируйте скриншот/журнал `docker compose logs server` (строки «ИГРОКИ (2)», «ФАЗА: playing»).
8. **Тест аварии на VM:** `docker exec bob-arena-server sh -c 'for p in /proc/[0-9]*; do grep -q "[B]obArenaServer" $p/cmdline 2>/dev/null && kill -9 ${p#/proc/}; done'`, затем `docker inspect --format '{{.RestartCount}}' bob-arena-server` (должно вырасти) и повторная проверка шага 6.
9. Что приложить к отчёту: вывод `docker ps`, `docker logs`, `check_server.ps1` с внешней сети, правила облачной группы (скриншот), `docs/pr7_runs/`.

## 2. Steam (требования 4.3 и 4.4) — то, что нельзя сделать без Steam

**Что готово:** `SteamBackend` (адаптер), весь конечный автомат, метаданные, ошибки; на двойнике `FakeSteam` всё проходит.
**Что сделать на вашей машине:**
1. Скачайте с https://godotsteam.com релизы **GodotSteam GDExtension** (клиент) и **GodotSteam Server** (для серверного билда) под Godot 4.7.2 / Windows / Linux; распакуйте в `godot/addons/`. Если версия под 4.7.2 ещё не выпущена, используйте ближайшую совместимую 4.x и сверьтесь с таблицей версий на сайте.
2. Рядом с `.exe`/`godot` положите `steam_appid.txt` с `480` (Spacewar). Запустите клиент Steam и войдите в аккаунт.
3. **Проверьте имена методов:** запустите `godot --headless --path godot -- --dedicated --session=steam`. В журнале должно быть «СЕССИЯ опубликована (steam)». Если нет — в `SteamBackend.missing_methods` (выведите его в журнал одной строкой в `DedicatedServer._register`) будут имена, которых нет в вашей версии; правьте массивы имён в `steam_backend.gd` (`_call_any([...])`) по документации GodotSteam (раздел «Game Server» и «Matchmaking Servers»).
4. **Клиент:** меню → «Найти сервер» → источник «Steam» → «Найти». Если список пуст: убедитесь, что сервер действительно рекламируется (`setAdvertiseServerActive(true)`), что фильтр App ID верен; серверы Spacewar в списке будут чужие — отсечка по `PROJECT_TAG`/`BUILD_ID` из game tags делается на клиенте.
5. Согласуйте с преподавателем App ID: Spacewar (480) общий; dedicated-публикацию с ним преподаватель проверяет заранее (так сказано в условии).

**Steam Sockets / Steam Datagram Relay (п. 4.4)** — как реализовать:
1. Создайте `godot/scripts/net/steam_sockets_link.gd`: `class_name SteamSocketsLink extends Link` с `_raw_send(peer, data)`, `_raw_poll() -> Array` и `close()` — тот же контракт, что у `UdpLink`/`RelayLink`; шифрование и надёжная доставка ПР №3–6 лежат выше и не меняются.
2. **Сервер:** `SteamServer.createListenSocketIP(address, options)` (или `createListenSocketP2P` для relay по SteamID); принятые соединения (`network_connection_status_changed`) ведите в таблицу `conn → peer_id`; `_raw_poll` читает `receiveMessagesOnConnection(conn, 32)`, `_raw_send` вызывает `sendMessageToConnection(conn, data, flags)` с флагом «unreliable» (наш ARQ сам надёжный).
3. **Клиент:** `Steam.connectByIPAddress(address, options)` либо `connectP2P(steam_id, virtual_port, options)`; один собеседник — peer 1.
4. Заведите в `MultiLink` третий канал (как `RelayLink`) и включайте флагом `--steam-sockets`. Вызывайте `run_callbacks()` каждый кадр.
5. **Что зафиксировать в отчёте (п. 4.4):** активная подсистема (`Steam`), класс канала (`SteamSocketsLink`), тип адреса, признаки direct/relay (`getConnectionInfo(conn)` → поле маршрута; `getDetailedConnectionStatus`) и точная формулировка: если маршрут подтвердить не удалось — «Steam Sockets работает; использование relay экспериментально не подтверждено».
6. Не утверждайте про Steam Datagram Relay только потому, что включён плагин (требование условия).

## 3. Улучшения, которые я не делал (по желанию)

* **UPnP** и **hole punching** для связи без нагрузки на VM — шаги в `docs/Network_Troubleshooting.md`, раздел 4.
* Аутентификация серверов в реестре (подпись записей), если реестр будет публичным.
* Пинг в списке серверов (время ответа реестра ≠ пинг до сервера; настоящий пинг — пробный Hello).

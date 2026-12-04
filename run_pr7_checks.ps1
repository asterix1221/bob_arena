<#
.SYNOPSIS
  ПР №7 (выделенный сервер, Docker, сессии/Steam): все проверки одним запуском. PowerShell 7, из корня репозитория.
.DESCRIPTION
  1. модульные тесты Godot: все наборы ПР №4–7 (в том числе сессии, реестр, Steam-двойник, выделенный сервер);
  2. сквозная проверка на реальных процессах и UDP-сокетах (без Docker): реестр + выделенный сервер (--dedicated, без окна) +
     probe + два игрока, находящие сервер в реестре; выход одного игрока; штатная остановка; перезапуск и повторный поиск;
  3. с ключом -Docker: сборка серверного билда (deploy\build_server.ps1), сборка образа, запуск контейнера с -p <порт>:<порт>/udp,
     docker logs, healthcheck, игровое подключение, авария процесса и RestartCount, docker stop.
  Журналы — в каталоге -Out (по умолчанию build_pr7\checks). Код возврата 0 — все проверки пройдены.
.EXAMPLE
  .\run_pr7_checks.ps1 -Godot "C:\Godot\Godot_v4.7.2-stable_win64_console.exe"
.EXAMPLE
  .\run_pr7_checks.ps1 -Godot "C:\Godot\Godot_v4.7.2-stable_win64_console.exe" -Docker
.PARAMETER Godot
  Godot 4.7.2 (лучше *_console.exe).
.PARAMETER Docker
  Дополнительно проверить Docker (нужен Docker Desktop с Linux-контейнерами и доступ к интернету для шаблонов экспорта).
.PARAMETER HostNetwork
  Только для Docker: запускать контейнер с --network=host вместо -p (для окружений без сети-моста, например песочницы CI).
#>
param(
    [Parameter(Mandatory = $true)][string]$Godot,
    [switch]$Docker,
    [switch]$HostNetwork,
    [string]$Out = "build_pr7/checks",
    [int]$GamePort = 24680,
    [int]$RegistryPort = 24690
)

[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)
$OutputEncoding = [System.Text.UTF8Encoding]::new($false)
$ErrorActionPreference = "Stop"
Set-Location $PSScriptRoot
New-Item -ItemType Directory -Force $Out | Out-Null
$script:failures = 0
$procs = @()

function Step([string]$title) { Write-Host ""; Write-Host "=== $title" -ForegroundColor Cyan }
function Check([string]$msg, [bool]$cond) {
    if ($cond) { Write-Host "  ok: $msg" -ForegroundColor Green } else { Write-Host "  ПРОВАЛ: $msg" -ForegroundColor Red; $script:failures++ }
}
function Has([string]$file, [string]$pattern) { (Test-Path $file) -and [bool](Select-String -Path $file -Pattern $pattern -SimpleMatch -Quiet) }
function Wait-Log([string]$file, [string]$pattern, [int]$seconds) {
    for ($i = 0; $i -lt $seconds * 10; $i++) { if (Has $file $pattern) { return $true }; Start-Sleep -Milliseconds 100 }
    return $false
}
# Процесс Godot без окна: аргументы после «--» читает игра. Имена игроков — без пробелов (Start-Process не квотирует элементы массива).
function Start-Game([string]$name, [string[]]$gameArgs) {
    $a = @("--headless", "--path", "godot", "--") + $gameArgs
    $p = Start-Process -FilePath $Godot -ArgumentList $a -PassThru -NoNewWindow `
        -RedirectStandardOutput (Join-Path $Out "$name.log") -RedirectStandardError (Join-Path $Out "$name.err")
    $null = $p.Handle      # без этого ExitCode иногда остаётся пустым
    $script:procs += $p
    return $p
}
function Wait-Exit($p, [int]$seconds) { if (-not $p.WaitForExit($seconds * 1000)) { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue; return 99 }; return $p.ExitCode }

try {
    Step "1. Модульные тесты Godot"
    & $Godot --headless --path godot --import 2>&1 | Out-Null
    $suites = "run_net_tests", "run_game_tests", "run_game_net_tests", "run_pred_tests", "run_view_tests", "run_app_tests", "run_udp_tests", "run_repl_tests", "run_crypto_tests",
        "run_session_tests", "run_dedicated_tests", "run_app_session_tests"
    foreach ($s in $suites) {
        $line = (& $Godot --headless --path godot -s "res://tests/$s.gd" 2>&1 | Select-String "тестов" | Select-Object -Last 1)
        $text = if ($line) { $line.ToString().Trim() } else { "НЕТ РЕЗУЛЬТАТА" }
        Check ("{0,-24} {1}" -f $s, $text) ($text -match ", 0 провалено")
    }

    Step "2. Реальные процессы: реестр + выделенный сервер (без окна) + игроки"
    # Путь к stop-файлу — АБСОЛЮТНЫЙ: Godot при --path меняет текущий каталог на godot\, относительный путь сервер не нашёл бы.
    $stop = Join-Path (Resolve-Path $Out).Path "stop"; Remove-Item $stop -ErrorAction SilentlyContinue
    $reg = Start-Game "registry" @("--registry-server", "--port=$RegistryPort", "--trust-ip=1")
    Check "реестр запустился" (Wait-Log (Join-Path $Out "registry.log") "РЕЕСТР запущен" 20)
    $srvArgs = @("--dedicated", "--port=$GamePort", "--session=registry", "--registry=127.0.0.1:$RegistryPort", "--lobby-wait=2", "--result-wait=3", "--status-every=0", "--stop-file=$stop", "--name=Проверка")
    $srv = Start-Game "server1" $srvArgs
    $srvLog = Join-Path $Out "server1.log"
    Check "выделенный сервер запустился и опубликовал сессию" (Wait-Log $srvLog "СЕССИЯ опубликована" 20)
    Check "локального игрока нет (Dedicated Server)" (Has $srvLog "локального игрока нет")

    $probe = Start-Game "probe" @("--probe=127.0.0.1:$GamePort")
    Check "probe: сервер отвечает как игровой (Hello -> Welcome)" ((Wait-Exit $probe 20) -eq 0)

    $pa = Start-Game "playerA" @("--player-find=127.0.0.1:$RegistryPort", "--name=Алиса", "--seconds=16")
    Start-Sleep -Milliseconds 500
    $pb = Start-Game "playerB" @("--player-find=127.0.0.1:$RegistryPort", "--name=Боб", "--leave-after=6", "--seconds=16")
    Check "игрок Б нашёл сервер в реестре, вошёл и вышел штатно" ((Wait-Exit $pb 40) -eq 0)
    $bLog = Join-Path $Out "playerB.log"
    Check "игрок Б: Searching -> ResultsReady -> Joining -> InGame" ((Has $bLog "Searching") -and (Has $bLog "ResultsReady") -and (Has $bLog "Joining") -and (Has $bLog "InGame"))
    Check "сервер жив после выхода одного клиента" (-not $srv.HasExited)
    Check "игрок А доиграл до конца" ((Wait-Exit $pa 40) -eq 0)
    Check "сервер сам начал матч (лобби -> playing) и видел двух игроков" ((Has $srvLog "ФАЗА: playing") -and (Has $srvLog "ИГРОКИ (2)"))
    Check "раунд завершился на сервере (авторитетные удары/падения)" (Has $srvLog "КОНЕЦ РАУНДА")

    New-Item -ItemType File -Force $stop | Out-Null
    Check "штатная остановка по stop-файлу: код 0" ((Wait-Exit $srv 15) -eq 0)
    Check "сессия уничтожена с подтверждением реестра" (Has $srvLog "СЕССИЯ уничтожена (подтверждено)")
    $none = Start-Game "find_none" @("--player-find=127.0.0.1:$RegistryPort", "--seconds=1")
    Check "после остановки сервер из поиска исчез" ((Wait-Exit $none 40) -ne 0)

    Remove-Item $stop -ErrorAction SilentlyContinue
    $srv2 = Start-Game "server2" $srvArgs
    Check "перезапущенный сервер снова опубликовал сессию" (Wait-Log (Join-Path $Out "server2.log") "СЕССИЯ опубликована" 20)
    $pc = Start-Game "playerC" @("--player-find=127.0.0.1:$RegistryPort", "--name=Вера", "--seconds=2")
    Check "новый клиент нашёл перезапущенный сервер и вошёл (без перезапуска приложения)" ((Wait-Exit $pc 40) -eq 0)
    New-Item -ItemType File -Force $stop | Out-Null
    $null = Wait-Exit $srv2 15
    Stop-Process -Id $reg.Id -Force -ErrorAction SilentlyContinue

    if ($Docker) {
        Step "3. Docker: серверный билд, образ, контейнер"
        & (Join-Path $PSScriptRoot "deploy/build_server.ps1") -Godot $Godot
        & docker build -f deploy/Dockerfile -t bob-arena-server:pr7 .
        Check "docker build" ($LASTEXITCODE -eq 0)
        $cn = "bob-arena-check"
        & docker rm -f $cn 2>&1 | Out-Null
        [string[]]$net = if ($HostNetwork) { @("--network=host") } else { @("-p", "${GamePort}:${GamePort}/udp") }
        # Параметры как в задании (--restart unless-stopped, публикация UDP-порта) плюс ограничения: read-only ФС, без capabilities.
        $runArgs = @("run", "-d", "--name", $cn, "--restart", "unless-stopped") + $net + @("--read-only", "--tmpfs", "/tmp", "--cap-drop", "ALL",
            "--security-opt", "no-new-privileges:true", "-e", "BOB_PORT=$GamePort", "-e", "BOB_NAME=Docker-проверка", "-e", "BOB_LOBBY_WAIT=2",
            "-e", "BOB_STATUS_EVERY=0", "bob-arena-server:pr7")
        & docker @runArgs | Out-Null
        Check "контейнер запущен" ($LASTEXITCODE -eq 0)
        Start-Sleep -Seconds 4
        Check "состояние running" ((& docker inspect -f '{{.State.Running}}' $cn) -eq "true")
        Check "процесс не от root" ((& docker exec $cn id -u) -ne "0")
        $logs = (& docker logs $cn 2>&1 | Out-String)
        Set-Content -Path (Join-Path $Out "docker_logs1.txt") -Value $logs -Encoding utf8
        Check "docker logs: журнал сервера есть, ошибок запуска нет" ($logs.Contains("локального игрока нет") -and -not $logs.Contains("ERROR"))
        $dp = Start-Game "docker_probe" @("--probe=127.0.0.1:$GamePort")
        Check "игровое подключение к контейнеру (probe)" ((Wait-Exit $dp 20) -eq 0)
        $health = ""
        for ($i = 0; $i -lt 40 -and $health -ne "healthy"; $i++) { $health = (& docker inspect -f '{{.State.Health.Status}}' $cn); if ($health -ne "healthy") { Start-Sleep -Seconds 1 } }
        Check "healthcheck: $health" ($health -eq "healthy")
        $before = [int](& docker inspect -f '{{.RestartCount}}' $cn)
        & docker exec $cn sh -c 'for p in /proc/[0-9]*; do grep -q "[B]obArenaServer" $p/cmdline 2>/dev/null && kill -9 ${p#/proc/}; done' 2>&1 | Out-Null
        $after = $before
        for ($i = 0; $i -lt 30 -and $after -le $before; $i++) { Start-Sleep -Seconds 1; $after = [int](& docker inspect -f '{{.RestartCount}}' $cn) }
        Check "после аварии процесса RestartCount вырос ($before -> $after)" ($after -gt $before)
        Start-Sleep -Seconds 4
        $dp2 = Start-Game "docker_probe2" @("--probe=127.0.0.1:$GamePort")
        Check "после перезапуска контейнер снова принимает игровые подключения" ((Wait-Exit $dp2 20) -eq 0)
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        & docker stop $cn | Out-Null
        $sw.Stop()
        Check "docker stop: код выхода 0" ((& docker inspect -f '{{.State.ExitCode}}' $cn) -eq "0")
        Check ("остановка заняла {0:N1} с (< 10 с, без SIGKILL)" -f $sw.Elapsed.TotalSeconds) ($sw.Elapsed.TotalSeconds -lt 9)
        $logs2 = (& docker logs $cn 2>&1 | Out-String)
        Set-Content -Path (Join-Path $Out "docker_logs2.txt") -Value $logs2 -Encoding utf8
        Check "в журнале штатное «ОСТАНОВЛЕН»" ($logs2.Contains("ОСТАНОВЛЕН"))
        & docker rm -f $cn 2>&1 | Out-Null
    }
}
finally {
    foreach ($p in $procs) { if ($p -and -not $p.HasExited) { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue } }
}

Write-Host ""
if ($script:failures -eq 0) { Write-Host "ПР №7: ВСЕ ПРОВЕРКИ ПРОЙДЕНЫ" -ForegroundColor Green; exit 0 }
Write-Host "ПР №7: ПРОВАЛЕНО проверок: $($script:failures) (журналы в $Out)" -ForegroundColor Red
exit 1

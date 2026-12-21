<#
.SYNOPSIS
  ПР №7 (выделенный сервер, Docker, сессии, реле): все проверки одним запуском. Windows PowerShell 5.1 ИЛИ PowerShell 7, из корня репозитория.
.DESCRIPTION
  0. предпроверки: Godot 4.7.2 найден (лучше *_console.exe), с ключом -Docker — Docker запущен;
  1. модульные тесты Godot: все наборы ПР №4–7 (сессии, реестр, Steam-двойник, выделенный сервер, бот, реле);
  2. сквозная проверка на реальных процессах и UDP-сокетах (без Docker): реестр + выделенный сервер (--dedicated, без окна) +
     probe + два игрока, находящие сервер в реестре; выход одного игрока; штатная остановка; перезапуск и повторный поиск;
  3. с ключом -Docker: сборка серверного билда (deploy\build_server.ps1), сборка образа, запуск контейнера с -p <порт>:<порт>/udp,
     docker logs, healthcheck, игровое подключение, авария процесса и RestartCount, docker stop.
  Журналы — в каталоге -Out (по умолчанию build_pr7\checks). Код возврата 0 — все проверки пройдены.
  Совместимость: скрипт не полагается на $ErrorActionPreference = "Stop" и на перенаправление 2>&1 нативных программ (в Windows
  PowerShell 5.1 они превращают предупреждения Godot в stderr в ошибки), все программы запускаются через Start-Process с выводом в файлы.
.EXAMPLE
  .\run_pr7_checks.ps1 -Godot "C:\Godot\Godot_v4.7.2-stable_win64_console.exe"
.EXAMPLE
  .\run_pr7_checks.ps1 -Godot "C:\Godot\Godot_v4.7.2-stable_win64_console.exe" -Docker
.PARAMETER Godot
  Godot 4.7.2 (лучше *_console.exe — у обычного exe нет консольного вывода и код возврата теряется).
.PARAMETER Docker
  Дополнительно проверить Docker (нужен Docker Desktop с Linux-контейнерами и интернет для шаблонов экспорта при первой сборке).
.PARAMETER TemplatesTpz
  Уже скачанный Godot_v4.7.2-stable_export_templates.tpz (если скачивание с GitHub у вас блокируется или обрывается).
.PARAMETER HostNetwork
  Только для Docker: запускать контейнер с --network=host вместо -p (для окружений без сети-моста, например песочницы CI).
#>
param(
    [Parameter(Mandatory = $true)][string]$Godot,
    [switch]$Docker,
    [switch]$HostNetwork,
    [string]$TemplatesTpz = "",
    [string]$Out = "build_pr7/checks",
    [int]$GamePort = 24680,
    [int]$RegistryPort = 24690
)

[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)
$OutputEncoding = [System.Text.UTF8Encoding]::new($false)
# Continue, не Stop: см. «Совместимость» выше. Ошибки ловятся явно (коды возврата, Check).
$ErrorActionPreference = "Continue"
$ProgressPreference = "SilentlyContinue"
Set-Location $PSScriptRoot
New-Item -ItemType Directory -Force $Out | Out-Null
$script:failures = 0
$script:dockerCalls = 0
$procs = @()

function Step([string]$title) { Write-Host ""; Write-Host "=== $title" -ForegroundColor Cyan }
function Check([string]$msg, [bool]$cond) {
    if ($cond) { Write-Host "  ok: $msg" -ForegroundColor Green } else { Write-Host "  ПРОВАЛ: $msg" -ForegroundColor Red; $script:failures++ }
}
# Журналы Godot — UTF-8: без -Encoding UTF8 Windows PowerShell 5.1 прочитает их как ANSI и кириллица не совпадёт.
function Has([string]$file, [string]$pattern) {
    (Test-Path $file) -and [bool](Select-String -Path $file -Pattern $pattern -SimpleMatch -Quiet -Encoding UTF8)
}
function Wait-Log([string]$file, [string]$pattern, [int]$seconds) {
    for ($i = 0; $i -lt $seconds * 10; $i++) { if (Has $file $pattern) { return $true }; Start-Sleep -Milliseconds 100 }
    return $false
}
# Аргумент с пробелами (путь «Telegram Desktop\bob_arena (2)») нужно взять в кавычки — Start-Process сам этого не делает.
function Quote([string]$s) { if ($s -match '[\s"]') { '"' + ($s -replace '"', '\"') + '"' } else { $s } }
function Join-Args([string[]]$a) { ($a | ForEach-Object { Quote $_ }) -join " " }

# Запускает программу, ждёт, пишет stdout/stderr в $Out\<name>.log/.err. Возвращает код возврата (99 — не уложилась в таймаут).
function Run-Tool([string]$exe, [string[]]$toolArgs, [string]$name, [int]$timeout = 600) {
    $o = Join-Path $Out "$name.log"; $e = Join-Path $Out "$name.err"
    $p = Start-Process -FilePath $exe -ArgumentList (Join-Args $toolArgs) -WorkingDirectory $PSScriptRoot -PassThru -NoNewWindow `
        -RedirectStandardOutput $o -RedirectStandardError $e
    $null = $p.Handle      # без этого ExitCode иногда остаётся пустым
    if (-not $p.WaitForExit($timeout * 1000)) { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue; return 99 }
    return $p.ExitCode
}
# Godot без окна: аргументы после «--» читает игра. Фоновый процесс (сервер, реестр, игрок).
function Start-Game([string]$name, [string[]]$gameArgs) {
    $a = @("--headless", "--path", "godot", "--") + $gameArgs
    $p = Start-Process -FilePath $Godot -ArgumentList (Join-Args $a) -WorkingDirectory $PSScriptRoot -PassThru -NoNewWindow `
        -RedirectStandardOutput (Join-Path $Out "$name.log") -RedirectStandardError (Join-Path $Out "$name.err")
    $null = $p.Handle
    $script:procs += $p
    return $p
}
function Wait-Exit($p, [int]$seconds) {
    if (-not $p.WaitForExit($seconds * 1000)) { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue; return 99 }
    return $p.ExitCode
}
# docker <args>: код возврата, stdout (.Out) и stdout+stderr (.All). Без ErrorRecord'ов и без проблем с кавычками.
function Run-Docker([string[]]$dockerArgs, [int]$timeout = 600) {
    $script:dockerCalls++
    $name = "docker_{0:D3}" -f $script:dockerCalls
    $code = Run-Tool "docker" $dockerArgs $name $timeout
    $o = Join-Path $Out "$name.log"; $e = Join-Path $Out "$name.err"
    $stdout = if (Test-Path $o) { (Get-Content $o -Raw -Encoding UTF8) } else { "" }
    $stderr = if (Test-Path $e) { (Get-Content $e -Raw -Encoding UTF8) } else { "" }
    if (-not $stdout) { $stdout = "" }
    if (-not $stderr) { $stderr = "" }
    return [pscustomobject]@{ Code = $code; Out = $stdout.Trim(); All = ($stdout + $stderr) }
}

try {
    Step "0. Предпроверки"
    Check "Godot найден: $Godot" (Test-Path $Godot)
    if ($Godot -notmatch "console") { Write-Warning "Указан не *_console.exe: у обычного Godot нет консольного вывода, проверки могут не увидеть результатов." }
    $vcode = Run-Tool $Godot @("--version") "godot_version" 60
    $vtext = if (Test-Path (Join-Path $Out "godot_version.log")) { (Get-Content (Join-Path $Out "godot_version.log") -Encoding UTF8 | Select-Object -First 1) } else { "" }
    Check "версия Godot 4.7.2 (получено: $vtext)" ($vtext -like "4.7.2*")
    if ($Docker) {
        $dv = Run-Docker @("version", "--format", "{{.Server.Version}}") 60
        Check "Docker запущен (сервер: $($dv.Out))" ($dv.Code -eq 0 -and $dv.Out -ne "")
        if ($dv.Code -ne 0) { Write-Host "  Docker не отвечает: запустите Docker Desktop и дождитесь статуса «Engine running»." -ForegroundColor Yellow; throw "Docker недоступен" }
    }

    Step "1. Модульные тесты Godot"
    $null = Run-Tool $Godot @("--headless", "--path", "godot", "--import") "import" 600
    $suites = "run_net_tests", "run_game_tests", "run_game_net_tests", "run_pred_tests", "run_view_tests", "run_app_tests", "run_udp_tests", "run_repl_tests", "run_crypto_tests",
        "run_session_tests", "run_dedicated_tests", "run_app_session_tests", "run_bot_tests", "run_relay_tests"
    foreach ($s in $suites) {
        $null = Run-Tool $Godot @("--headless", "--path", "godot", "-s", "res://tests/$s.gd") "suite_$s" 600
        $f = Join-Path $Out "suite_$s.log"
        $line = if (Test-Path $f) { Select-String -Path $f -Pattern "тестов" -Encoding UTF8 | Select-Object -Last 1 } else { $null }
        $text = if ($line) { $line.Line.Trim() } else { "НЕТ РЕЗУЛЬТАТА (см. $f)" }
        Check ("{0,-24} {1}" -f $s, $text) ($text -match ", 0 провалено")
    }

    Step "2. Реальные процессы: реестр + выделенный сервер (без окна) + игроки"
    # Путь к stop-файлу — АБСОЛЮТНЫЙ (Godot при --path меняет текущий каталог на godot\) и в кавычках (в пути есть пробелы).
    $stop = Join-Path (Resolve-Path $Out).ProviderPath "stop"; Remove-Item $stop -ErrorAction SilentlyContinue
    $reg = Start-Game "registry" @("--registry-server", "--port=$RegistryPort", "--trust-ip=1")
    Check "реестр запустился" (Wait-Log (Join-Path $Out "registry.log") "РЕЕСТР запущен" 30)
    $srvArgs = @("--dedicated", "--port=$GamePort", "--session=registry", "--registry=127.0.0.1:$RegistryPort", "--lobby-wait=2", "--result-wait=3", "--status-every=0", "--stop-file=$stop", "--name=Проверка")
    $srv = Start-Game "server1" $srvArgs
    $srvLog = Join-Path $Out "server1.log"
    Check "выделенный сервер запустился и опубликовал сессию" (Wait-Log $srvLog "СЕССИЯ опубликована" 30)
    Check "локального игрока нет (Dedicated Server)" (Has $srvLog "локального игрока нет")

    $probe = Start-Game "probe" @("--probe=127.0.0.1:$GamePort")
    Check "probe: сервер отвечает как игровой (Hello -> Welcome)" ((Wait-Exit $probe 30) -eq 0)

    $pa = Start-Game "playerA" @("--player-find=127.0.0.1:$RegistryPort", "--name=Алиса", "--seconds=16")
    Start-Sleep -Milliseconds 500
    $pb = Start-Game "playerB" @("--player-find=127.0.0.1:$RegistryPort", "--name=Боб", "--leave-after=6", "--seconds=16")
    Check "игрок Б нашёл сервер в реестре, вошёл и вышел штатно" ((Wait-Exit $pb 60) -eq 0)
    $bLog = Join-Path $Out "playerB.log"
    Check "игрок Б: Searching -> ResultsReady -> Joining -> InGame" ((Has $bLog "Searching") -and (Has $bLog "ResultsReady") -and (Has $bLog "Joining") -and (Has $bLog "InGame"))
    Check "сервер жив после выхода одного клиента" (-not $srv.HasExited)
    Check "игрок А доиграл до конца" ((Wait-Exit $pa 60) -eq 0)
    Check "сервер сам начал матч (лобби -> playing) и видел двух игроков" ((Has $srvLog "ФАЗА: playing") -and (Has $srvLog "ИГРОКИ (2)"))
    Check "раунд завершился на сервере (авторитетные удары/падения)" (Has $srvLog "КОНЕЦ РАУНДА")

    New-Item -ItemType File -Force $stop | Out-Null
    Check "штатная остановка по stop-файлу: код 0" ((Wait-Exit $srv 20) -eq 0)
    Check "сессия уничтожена с подтверждением реестра" (Has $srvLog "СЕССИЯ уничтожена (подтверждено)")
    $none = Start-Game "find_none" @("--player-find=127.0.0.1:$RegistryPort", "--seconds=1")
    Check "после остановки сервер из поиска исчез" ((Wait-Exit $none 60) -ne 0)

    Remove-Item $stop -ErrorAction SilentlyContinue
    $srv2 = Start-Game "server2" $srvArgs
    Check "перезапущенный сервер снова опубликовал сессию" (Wait-Log (Join-Path $Out "server2.log") "СЕССИЯ опубликована" 30)
    $pc = Start-Game "playerC" @("--player-find=127.0.0.1:$RegistryPort", "--name=Вера", "--seconds=2")
    Check "новый клиент нашёл перезапущенный сервер и вошёл (без перезапуска приложения)" ((Wait-Exit $pc 60) -eq 0)
    New-Item -ItemType File -Force $stop | Out-Null
    $null = Wait-Exit $srv2 20
    Stop-Process -Id $reg.Id -Force -ErrorAction SilentlyContinue

    if ($Docker) {
        Step "3. Docker: серверный билд, образ, контейнер"
        $buildArgs = @{ Godot = $Godot }
        if ($TemplatesTpz) { $buildArgs["TemplatesTpz"] = $TemplatesTpz }
        & (Join-Path $PSScriptRoot "deploy/build_server.ps1") @buildArgs
        Check "серверный билд создан (build_pr7\server)" ((Test-Path "build_pr7/server/BobArenaServer.x86_64") -and (Test-Path "build_pr7/server/BobArenaServer.pck") -and (Test-Path "build_pr7/server/entrypoint.sh"))
        $b = Run-Docker @("build", "-f", "deploy/Dockerfile", "-t", "bob-arena-server:pr7", ".") 1200
        Check "docker build" ($b.Code -eq 0)
        if ($b.Code -ne 0) { ($b.All -split "`n" | Select-Object -Last 15) | ForEach-Object { Write-Host "    $_" } }
        $cn = "bob-arena-check"
        $null = Run-Docker @("rm", "-f", $cn) 60
        [string[]]$net = if ($HostNetwork) { @("--network=host") } else { @("-p", "${GamePort}:${GamePort}/udp") }
        # Параметры как в задании (--restart unless-stopped, публикация UDP-порта) плюс ограничения: read-only ФС, без capabilities.
        $runArgs = @("run", "-d", "--name", $cn, "--restart", "unless-stopped") + $net + @("--read-only", "--tmpfs", "/tmp", "--cap-drop", "ALL",
            "--security-opt", "no-new-privileges:true", "-e", "BOB_PORT=$GamePort", "-e", "BOB_NAME=Docker-check", "-e", "BOB_LOBBY_WAIT=2",
            "-e", "BOB_STATUS_EVERY=0", "bob-arena-server:pr7")
        $r = Run-Docker $runArgs 120
        Check "контейнер запущен" ($r.Code -eq 0)
        if ($r.Code -ne 0) { Write-Host "    $($r.All)" }
        Start-Sleep -Seconds 4
        Check "состояние running" ((Run-Docker @("inspect", "-f", "{{.State.Running}}", $cn) 60).Out -eq "true")
        Check "процесс не от root" ((Run-Docker @("exec", $cn, "id", "-u") 60).Out -ne "0")
        $logs = (Run-Docker @("logs", $cn) 60).All
        Set-Content -Path (Join-Path $Out "docker_logs1.txt") -Value $logs -Encoding UTF8
        Check "docker logs: журнал сервера есть, ошибок запуска нет" ($logs.Contains("локального игрока нет") -and -not $logs.Contains("ERROR"))
        $dp = Start-Game "docker_probe" @("--probe=127.0.0.1:$GamePort")
        Check "игровое подключение к контейнеру (probe)" ((Wait-Exit $dp 30) -eq 0)
        $health = ""
        for ($i = 0; $i -lt 40 -and $health -ne "healthy"; $i++) {
            $health = (Run-Docker @("inspect", "-f", "{{.State.Health.Status}}", $cn) 60).Out
            if ($health -ne "healthy") { Start-Sleep -Seconds 1 }
        }
        Check "healthcheck: $health" ($health -eq "healthy")
        $before = [int]((Run-Docker @("inspect", "-f", "{{.RestartCount}}", $cn) 60).Out)
        # Авария: убиваем процесс сервера внутри контейнера по pid из файла (его пишет entrypoint.sh) — без вложенных кавычек, которые ломает 5.1.
        $null = Run-Docker @("exec", $cn, "sh", "-c", 'kill -9 $(cat /tmp/bob.pid)') 60
        $after = $before
        for ($i = 0; $i -lt 40 -and $after -le $before; $i++) { Start-Sleep -Seconds 1; $after = [int]((Run-Docker @("inspect", "-f", "{{.RestartCount}}", $cn) 60).Out) }
        Check "после аварии процесса RestartCount вырос ($before -> $after)" ($after -gt $before)
        Start-Sleep -Seconds 5
        $dp2 = Start-Game "docker_probe2" @("--probe=127.0.0.1:$GamePort")
        Check "после перезапуска контейнер снова принимает игровые подключения" ((Wait-Exit $dp2 30) -eq 0)
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $null = Run-Docker @("stop", $cn) 60
        $sw.Stop()
        Check "docker stop: код выхода 0" ((Run-Docker @("inspect", "-f", "{{.State.ExitCode}}", $cn) 60).Out -eq "0")
        Check ("остановка заняла {0:N1} с (< 10 с, без SIGKILL)" -f $sw.Elapsed.TotalSeconds) ($sw.Elapsed.TotalSeconds -lt 9.5)
        $logs2 = (Run-Docker @("logs", $cn) 60).All
        Set-Content -Path (Join-Path $Out "docker_logs2.txt") -Value $logs2 -Encoding UTF8
        Check "в журнале штатное «ОСТАНОВЛЕН»" ($logs2.Contains("ОСТАНОВЛЕН"))
        $null = Run-Docker @("rm", "-f", $cn) 60
    }
}
catch {
    Write-Host "ОСТАНОВЛЕНО: $($_.Exception.Message)" -ForegroundColor Red
    $script:failures++
}
finally {
    foreach ($p in $procs) { if ($p -and -not $p.HasExited) { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue } }
}

Write-Host ""
if ($script:failures -eq 0) { Write-Host "ПР №7: ВСЕ ПРОВЕРКИ ПРОЙДЕНЫ" -ForegroundColor Green; exit 0 }
Write-Host "ПР №7: ПРОВАЛЕНО проверок: $($script:failures) (журналы в $Out)" -ForegroundColor Red
exit 1

<#
.SYNOPSIS
  ПР №7: проверка доступности сервера ИГРОВЫМ подключением (PowerShell 7). Запускать с ДРУГОЙ машины/сети (например, с телефона-хотспота).
.DESCRIPTION
  Ping, Test-NetConnection или «состояние running» ничего не доказывают: UDP-порт может молчать и на исправном сервере.
  Скрипт запускает игрока без окна (Godot --probe): Hello -> Welcome -> состав игроков. Либо ищет сервер в реестре (-Registry)
  и заходит через состояния Idle -> Searching -> ResultsReady -> Joining -> InGame. Код возврата 0 — сервер отвечает как игровой.
.EXAMPLE
  .\deploy\check_server.ps1 -Godot "C:\Godot\Godot_v4.7.2-stable_win64_console.exe" -Server 203.0.113.10:24680
.EXAMPLE
  .\deploy\check_server.ps1 -Godot "C:\Godot\Godot_v4.7.2-stable_win64_console.exe" -Registry 203.0.113.10:24690
#>
param(
    [Parameter(Mandatory = $true)][string]$Godot,
    [string]$Server = "",
    [string]$Registry = "",
    [string]$Name = "Проверка"
)

[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)
$OutputEncoding = [System.Text.UTF8Encoding]::new($false)
$ErrorActionPreference = "Continue"      # в Windows PowerShell 5.1 Stop превращает stderr нативной программы в ошибку
Set-Location (Join-Path $PSScriptRoot "..")

if ((-not $Server) -and (-not $Registry)) { throw "Укажите -Server ip:порт (прямое подключение) или -Registry ip:порт (поиск в реестре)" }
$args2 = if ($Server) { @("--probe=$Server", "--name=$Name") } else { @("--player-find=$Registry", "--seconds=1", "--name=$Name") }
$mode = if ($Server) { "прямое подключение (диагностика) к $Server" } else { "поиск в реестре $Registry" }
Write-Host "Проверка игровым подключением: $mode"
& $Godot --headless --path godot -- @args2
$code = $LASTEXITCODE
if ($code -eq 0) { Write-Host "РЕЗУЛЬТАТ: сервер отвечает как игровой." -ForegroundColor Green }
else { Write-Host "РЕЗУЛЬТАТ: игрового ответа нет (код $code). Проверьте публикацию UDP-порта, правила облачной сети и docker logs." -ForegroundColor Red }
exit $code

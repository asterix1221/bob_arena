<#
.SYNOPSIS
  ПР №7: сборка серверного Linux-билда Bob Arena на Windows (PowerShell 7). Аналог deploy/build_server.sh.
.DESCRIPTION
  Экспортирует пресет «Linux Dedicated Server» (godot/export_presets.cfg) release-шаблоном Linux в build_pr7\server:
  BobArenaServer.x86_64 + BobArenaServer.pck + entrypoint.sh (окончания строк приводятся к LF — иначе #!/bin/sh в Linux не найдётся).
  Шаблоны экспорта (≈1.3 ГБ) скачиваются один раз, SHA-512 архива проверяется, из архива берётся только Linux-шаблон.
.EXAMPLE
  .\deploy\build_server.ps1 -Godot "C:\Godot\Godot_v4.7.2-stable_win64_console.exe"
.PARAMETER Godot
  Godot 4.7.2 (лучше *_console.exe — тогда виден вывод экспорта).
.PARAMETER TemplatesTpz
  Уже скачанный Godot_v4.7.2-stable_export_templates.tpz (если не указан — скачивается в %LOCALAPPDATA%\bob_arena).
#>
param(
    [Parameter(Mandatory = $true)][string]$Godot,
    [string]$TemplatesTpz = ""
)

[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)
$OutputEncoding = [System.Text.UTF8Encoding]::new($false)
# Continue, а не Stop: в Windows PowerShell 5.1 любой вывод нативной программы в stderr при перенаправлении становится
# завершающей ошибкой (а Godot пишет предупреждения в stderr всегда). Ошибки проверяются явно — по кодам возврата и throw.
$ErrorActionPreference = "Continue"
$ProgressPreference = "SilentlyContinue"     # иначе Invoke-WebRequest в 5.1 качает 1.3 ГБ в разы медленнее
Set-Location (Join-Path $PSScriptRoot "..")

$version = "4.7.2"; $channel = "stable"
$tpzName = "Godot_v$version-${channel}_export_templates.tpz"
$tpzUrl = "https://github.com/godotengine/godot-builds/releases/download/$version-$channel/$tpzName"
$tpzSha512 = "ca4d71c4d7b81dfc15d1a98baa07534aa95b03fdda78a0075b06672e1648d2e5f40980c9adc28d23e1b92e732ee7bf3461997aa804af74ec2fcd7a93ccb84079"
$tpzSize = 1281349702     # байт: по размеру отличаем неполную загрузку от повреждённой
$preset = "Linux Dedicated Server"

function Quote([string]$s) { if ($s -match '[\s"]') { '"' + ($s -replace '"', '\"') + '"' } else { $s } }
# Запуск программы с ожиданием и выводом в файл (без ErrorRecord'ов): работает одинаково в Windows PowerShell 5.1 и PowerShell 7.
function Run-Tool([string]$exe, [string[]]$toolArgs, [string]$logFile) {
    $p = Start-Process -FilePath $exe -ArgumentList (($toolArgs | ForEach-Object { Quote $_ }) -join " ") -WorkingDirectory (Get-Location).Path `
        -PassThru -NoNewWindow -RedirectStandardOutput $logFile -RedirectStandardError ($logFile + ".err")
    $null = $p.Handle
    $p.WaitForExit()
    return $p.ExitCode
}
New-Item -ItemType Directory -Force "build_pr7" | Out-Null
$null = Run-Tool $Godot @("--version") "build_pr7/godot_version.txt"
$ver = (Get-Content "build_pr7/godot_version.txt" -Encoding UTF8 | Select-Object -First 1)
if (-not $ver -or -not $ver.StartsWith("$version.$channel")) { throw "Нужен Godot $version.$channel, найден: '$ver'" }

# Каталог шаблонов: Windows — %APPDATA%\Godot\export_templates, Linux/macOS (pwsh) — ~/.local/share/godot/export_templates
$onWin = [System.Environment]::OSVersion.Platform -eq "Win32NT"
function Coalesce($a, $b) { if ($a) { $a } else { $b } }
$tplRoot = if ($onWin) { Join-Path $env:APPDATA "Godot\export_templates" } else { Join-Path (Coalesce $env:XDG_DATA_HOME (Join-Path $HOME ".local/share")) "godot/export_templates" }
$tplDir = Join-Path $tplRoot "$version.$channel"
if (-not (Test-Path (Join-Path $tplDir "linux_release.x86_64"))) {
    $tpz = $TemplatesTpz
    if ($tpz) {
        if (-not (Test-Path $tpz)) { throw "Файл шаблонов не найден: $tpz" }
    }
    else {
        $cache = Join-Path (Coalesce $env:LOCALAPPDATA (Join-Path $HOME ".cache")) "bob_arena"
        New-Item -ItemType Directory -Force $cache | Out-Null
        $tpz = Join-Path $cache $tpzName
        $part = "$tpz.part"
        # Файл с итоговым именем, но неверного размера — остаток прерванной загрузки (старые версии скрипта качали сразу в итоговое имя):
        # его хеш уже не совпадёт никогда, поэтому удаляем и качаем заново.
        if ((Test-Path $tpz) -and ((Get-Item $tpz).Length -ne $tpzSize)) {
            Write-Host "Файл шаблонов в кэше неполный или повреждён (размер $((Get-Item $tpz).Length) вместо $tpzSize байт) — удаляю и скачиваю заново." -ForegroundColor Yellow
            Remove-Item $tpz -Force
        }
        if (-not (Test-Path $tpz)) {
            Write-Host "Скачиваю шаблоны экспорта (≈1.3 ГБ, один раз; докачка при обрыве): $tpzUrl"
            # Качаем во временный .part и переименовываем только после проверки размера: прерванная загрузка не выдаёт себя за готовый файл.
            $curl = Get-Command curl.exe -ErrorAction SilentlyContinue
            if ($curl) {
                # curl.exe есть в Windows 10/11: умеет докачку (-C -), повторы, учитывает HTTPS_PROXY
                for ($try = 1; $try -le 3; $try++) {
                    & $curl.Source -L --fail --retry 5 --retry-delay 3 -C - --progress-bar -o $part $tpzUrl
                    if ($LASTEXITCODE -eq 0 -and (Test-Path $part) -and ((Get-Item $part).Length -eq $tpzSize)) { break }
                    Write-Host "Загрузка не завершена (код $LASTEXITCODE, получено $(if (Test-Path $part) { (Get-Item $part).Length } else { 0 }) из $tpzSize байт), попытка $try из 3…" -ForegroundColor Yellow
                }
            }
            else {
                Invoke-WebRequest -Uri $tpzUrl -OutFile $part -UseBasicParsing
            }
            $got = if (Test-Path $part) { (Get-Item $part).Length } else { 0 }
            if ($got -ne $tpzSize) {
                throw ("Шаблоны скачаны не полностью: $got из $tpzSize байт (частичный файл: $part; повторный запуск докачает).`n" +
                    "Частая причина — блокировка или обрыв соединения с GitHub (release-assets.githubusercontent.com): включите VPN/прокси (curl учитывает `$env:HTTPS_PROXY`) или скачайте файл вручную в браузере:`n" +
                    "  $tpzUrl`nи запустите с ключом -TemplatesTpz <путь к файлу>.`n" +
                    "Другой путь: в редакторе Godot 4.7.2 → Editor → Manage Export Templates → Download and Install — шаблоны встанут в $tplDir, и этот скрипт скачивать ничего не будет.")
            }
            Move-Item $part $tpz -Force
        }
    }
    Write-Host "Проверяю SHA-512 архива шаблонов…"
    $hash = (Get-FileHash -Algorithm SHA512 $tpz).Hash.ToLowerInvariant()
    if ($hash -ne $tpzSha512) {
        $badSize = (Get-Item $tpz).Length
        if (-not $TemplatesTpz) { Remove-Item $tpz -Force -ErrorAction SilentlyContinue }     # битый кэш не оставляем: следующий запуск скачает заново
        throw ("SHA-512 архива $tpz не совпадает с официальным (получено $hash, размер $badSize байт).`n" +
            "Файл повреждён или подменён по пути (прокси/антивирус/VPN-страница вместо файла). " + $(if ($TemplatesTpz) { "Скачайте его заново." } else { "Битый кэш удалён — запустите скрипт ещё раз." }))
    }
    New-Item -ItemType Directory -Force $tplDir | Out-Null
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $zip = [System.IO.Compression.ZipFile]::OpenRead((Resolve-Path $tpz).ProviderPath)
    try {
        foreach ($name in @("templates/linux_release.x86_64", "templates/version.txt")) {
            $entry = $zip.GetEntry($name)
            if (-not $entry) { throw "В архиве шаблонов нет $name" }
            [System.IO.Compression.ZipFileExtensions]::ExtractToFile($entry, (Join-Path $tplDir (Split-Path $name -Leaf)), $true)
        }
    } finally { $zip.Dispose() }
}

$out = "build_pr7/server"
if (Test-Path $out) { Remove-Item -Recurse -Force $out }
New-Item -ItemType Directory -Force $out | Out-Null
$null = Run-Tool $Godot @("--headless", "--path", "godot", "--import") "build_pr7/import.log"
$code = Run-Tool $Godot @("--headless", "--path", "godot", "--export-release", $preset, "../$out/BobArenaServer.x86_64") "build_pr7/export.log"
if ($code -ne 0 -or -not (Test-Path (Join-Path $out "BobArenaServer.pck"))) {
    Get-Content "build_pr7/export.log", "build_pr7/export.log.err" -Encoding UTF8 -ErrorAction SilentlyContinue | Select-Object -Last 25
    throw "экспорт пресета «$preset» не удался (код $code); журнал: build_pr7/export.log. Проверьте, что шаблоны экспорта $version.$channel установлены в $tplDir"
}

# entrypoint.sh: только LF. Без BOM, без CRLF.
$sh = [System.IO.File]::ReadAllText((Join-Path $PWD "deploy/entrypoint.sh")) -replace "`r`n", "`n"
[System.IO.File]::WriteAllText((Join-Path $PWD "$out/entrypoint.sh"), $sh, [System.Text.UTF8Encoding]::new($false))

if (-not $onWin) { & chmod +x (Join-Path $out "entrypoint.sh") (Join-Path $out "BobArenaServer.x86_64") }

Write-Host ""
Write-Host "Серверный билд готов: $out" -ForegroundColor Green
Get-ChildItem $out | Format-Table Name, Length -AutoSize
Get-FileHash -Algorithm SHA256 (Join-Path $out "BobArenaServer.x86_64"), (Join-Path $out "BobArenaServer.pck") | Format-Table Hash, @{ n = "Файл"; e = { Split-Path $_.Path -Leaf } } -AutoSize

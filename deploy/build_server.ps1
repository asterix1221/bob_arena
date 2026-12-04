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
$ErrorActionPreference = "Stop"
Set-Location (Join-Path $PSScriptRoot "..")

$version = "4.7.2"; $channel = "stable"
$tpzName = "Godot_v$version-${channel}_export_templates.tpz"
$tpzUrl = "https://github.com/godotengine/godot-builds/releases/download/$version-$channel/$tpzName"
$tpzSha512 = "ca4d71c4d7b81dfc15d1a98baa07534aa95b03fdda78a0075b06672e1648d2e5f40980c9adc28d23e1b92e732ee7bf3461997aa804af74ec2fcd7a93ccb84079"
$preset = "Linux Dedicated Server"

$ver = (& $Godot --version 2>$null | Select-Object -First 1)
if (-not $ver -or -not $ver.StartsWith("$version.$channel")) { throw "Нужен Godot $version.$channel, найден: '$ver'" }

# Каталог шаблонов: Windows — %APPDATA%\Godot\export_templates, Linux/macOS (pwsh) — ~/.local/share/godot/export_templates
$onWin = [System.Environment]::OSVersion.Platform -eq "Win32NT"
$tplRoot = if ($onWin) { Join-Path $env:APPDATA "Godot\export_templates" } else { Join-Path ($env:XDG_DATA_HOME ?? (Join-Path $HOME ".local/share")) "godot/export_templates" }
$tplDir = Join-Path $tplRoot "$version.$channel"
if (-not (Test-Path (Join-Path $tplDir "linux_release.x86_64"))) {
    $tpz = $TemplatesTpz
    if (-not $tpz) {
        $cache = Join-Path ($env:LOCALAPPDATA ?? (Join-Path $HOME ".cache")) "bob_arena"
        New-Item -ItemType Directory -Force $cache | Out-Null
        $tpz = Join-Path $cache $tpzName
        if (-not (Test-Path $tpz)) {
            Write-Host "Скачиваю шаблоны экспорта (≈1.3 ГБ, один раз): $tpzUrl"
            Invoke-WebRequest -Uri $tpzUrl -OutFile $tpz
        }
    }
    Write-Host "Проверяю SHA-512 архива шаблонов…"
    $hash = (Get-FileHash -Algorithm SHA512 $tpz).Hash.ToLowerInvariant()
    if ($hash -ne $tpzSha512) { throw "SHA-512 архива $tpz не совпадает с официальным (получено $hash)" }
    New-Item -ItemType Directory -Force $tplDir | Out-Null
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $zip = [System.IO.Compression.ZipFile]::OpenRead((Resolve-Path $tpz))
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
& $Godot --headless --path godot --import 2>&1 | Out-Null
& $Godot --headless --path godot --export-release $preset "../$out/BobArenaServer.x86_64"
if ($LASTEXITCODE -ne 0) { throw "экспорт пресета «$preset» не удался (код $LASTEXITCODE)" }

# entrypoint.sh: только LF. Без BOM, без CRLF.
$sh = [System.IO.File]::ReadAllText((Join-Path $PWD "deploy/entrypoint.sh")) -replace "`r`n", "`n"
[System.IO.File]::WriteAllText((Join-Path $PWD "$out/entrypoint.sh"), $sh, [System.Text.UTF8Encoding]::new($false))

if (-not $onWin) { & chmod +x (Join-Path $out "entrypoint.sh") (Join-Path $out "BobArenaServer.x86_64") }

Write-Host ""
Write-Host "Серверный билд готов: $out" -ForegroundColor Green
Get-ChildItem $out | Format-Table Name, Length -AutoSize
Get-FileHash -Algorithm SHA256 (Join-Path $out "BobArenaServer.x86_64"), (Join-Path $out "BobArenaServer.pck") | Format-Table Hash, @{ n = "Файл"; e = { Split-Path $_.Path -Leaf } } -AutoSize

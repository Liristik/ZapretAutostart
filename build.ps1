<#
.SYNOPSIS
    Собирает ZapretAutostart.exe из zapret-autostart.ps1.

.DESCRIPTION
    Ставит модуль ps2exe (если его нет) и собирает исполняемый файл с манифестом
    «требуются права администратора». Параметр -BaseDir передаётся в скрипт, чтобы
    конфиг и лог писались рядом с exe, а не во временную папку распаковки.

.EXAMPLE
    .\build.ps1
#>

[CmdletBinding()]
param(
    [string]$Output = 'ZapretAutostart.exe'
)

$ErrorActionPreference = 'Stop'

if (-not (Get-Module -ListAvailable -Name ps2exe)) {
    Write-Host 'Устанавливаю модуль ps2exe...' -ForegroundColor Yellow
    Install-Module ps2exe -Scope CurrentUser -Force -AllowClobber
}

Import-Module ps2exe -Force

$inputFile = Join-Path $PSScriptRoot 'zapret-autostart.ps1'
$outputFile = Join-Path $PSScriptRoot $Output

if (-not (Test-Path -LiteralPath $inputFile)) {
    throw "Не найден файл: $inputFile"
}

Write-Host "Собираю $outputFile" -ForegroundColor Yellow

Invoke-PS2EXE `
    -InputFile $inputFile `
    -OutputFile $outputFile `
    -RequireAdmin `
    -Title 'ZapretAutostart' `
    -Description 'Автозапуск и автоподбор стратегии zapret' `
    -Product 'ZapretAutostart' `
    -Version '1.0.0.0' `
    -x64 `
    -SupportOS `
    -Verbose

if (Test-Path -LiteralPath $outputFile) {
    $size = [math]::Round((Get-Item -LiteralPath $outputFile).Length / 1KB)
    Write-Host "Готово: $outputFile ($size КБ)" -ForegroundColor Green
}
else {
    throw 'Сборка не дала файл на выходе.'
}

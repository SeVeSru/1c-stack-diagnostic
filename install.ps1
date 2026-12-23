# ============================================================================
# install.ps1 - one-liner installer for 1c-stack-diagnostic.
#
# Run on the target server (PowerShell 5.1+):
#   irm https://raw.githubusercontent.com/SeVeSru/1c-stack-diagnostic/main/install.ps1 | iex
#
# Downloads the repository zip, unpacks it next to the current directory
# and prints the run command.
# ============================================================================

$ErrorActionPreference = 'Stop'
$repo = 'SeVeSru/1c-stack-diagnostic'
$zipUrl = "https://github.com/$repo/archive/refs/heads/main.zip"

$destRoot = Join-Path ([Environment]::GetFolderPath('Desktop')) '1c-stack-diagnostic'
$zipFile = Join-Path $env:TEMP '1c-stack-diagnostic.zip'

Write-Host '=== Установка 1c-stack-diagnostic ===' -ForegroundColor Cyan

Write-Host "Скачивание: $zipUrl"
Invoke-WebRequest -Uri $zipUrl -OutFile $zipFile -UseBasicParsing

Write-Host "Распаковка в: $destRoot"
if (Test-Path $destRoot) {
    Write-Host '  (существующий каталог будет заменён)' -ForegroundColor Yellow
    Remove-Item $destRoot -Recurse -Force -ErrorAction SilentlyContinue
}
Add-Type -AssemblyName System.IO.Compression.FileSystem
$tmp = Join-Path $env:TEMP ('unzip-' + [guid]::NewGuid().ToString('N'))
Expand-Archive -Path $zipFile -DestinationPath $tmp -Force
$inner = Get-ChildItem $tmp -Directory | Select-Object -First 1
Move-Item $inner.FullName $destRoot
Remove-Item $tmp -Force -Recurse -ErrorAction SilentlyContinue
Remove-Item $zipFile -Force -ErrorAction SilentlyContinue

# unlock files downloaded from the internet
Get-ChildItem $destRoot -Recurse -File | Unblock-File

Write-Host ''
Write-Host 'Готово.' -ForegroundColor Green
Write-Host 'Запуск (полный интерактивный режим):' -ForegroundColor Cyan
Write-Host "  cd $destRoot"
Write-Host '  .\Get-StackSnapshot.ps1 -Interactive' -ForegroundColor Yellow
Write-Host ''
Write-Host 'Документация: README.md в каталоге установки.'

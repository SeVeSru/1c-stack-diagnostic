# ============================================================================
# Compare-StackSnapshots.ps1 - diff of two stack snapshots (JSON).
# Shows index dynamics, changed facts, new and resolved findings.
#
# Usage:
#   .\Compare-StackSnapshots.ps1 -Old run\stack-snapshot-20261223-090950.json `
#                                -New run\stack-snapshot-20261224-090000.json
# ============================================================================

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$Old,
    [Parameter(Mandatory = $true)][string]$New
)

$ErrorActionPreference = 'Stop'

foreach ($f in @($Old, $New)) {
    if (-not (Test-Path $f)) { throw "Snapshot not found: $f" }
}

$old = Get-Content $Old -Raw -Encoding UTF8 | ConvertFrom-Json
$new = Get-Content $New -Raw -Encoding UTF8 | ConvertFrom-Json

Write-Host '=== Сравнение снимков стека 1С ===' -ForegroundColor Cyan
Write-Host ("Старый: {0} ({1})" -f $old.meta.timestamp_local, $old.meta.node)
Write-Host ("Новый:  {0} ({1})" -f $new.meta.timestamp_local, $new.meta.node)

# --- index ---------------------------------------------------------------------
if ($null -ne $old.evaluation.index -and $null -ne $new.evaluation.index) {
    $delta = [math]::Round($new.evaluation.index - $old.evaluation.index, 1)
    $color = if ($delta -gt 0) { 'Green' } elseif ($delta -lt 0) { 'Red' } else { 'Gray' }
    Write-Host ''
    Write-Host ("Индекс конфигурации: {0} -> {1} ({2}{3})" -f `
        $old.evaluation.index, $new.evaluation.index, $(if ($delta -ge 0) { '+' } else { '' }), $delta) -ForegroundColor $color
}

# --- facts ----------------------------------------------------------------------
$oldMap = @{}
foreach ($f in $old.facts) { $oldMap["$($f.zone).$($f.key)"] = [string]$f.value }
$newMap = @{}
foreach ($f in $new.facts) { $newMap["$($f.zone).$($f.key)"] = [string]$f.value }

$changed = New-Object System.Collections.Generic.List[object]
foreach ($k in $newMap.Keys) {
    if ($oldMap.ContainsKey($k) -and $oldMap[$k] -ne $newMap[$k]) {
        $changed.Add([pscustomobject]@{ key = $k; old = $oldMap[$k]; new = $newMap[$k] })
    }
}

Write-Host ''
Write-Host ("Изменившиеся показатели: {0}" -f $changed.Count) -ForegroundColor Cyan
foreach ($c in ($changed | Sort-Object key | Select-Object -First 30)) {
    Write-Host ("  {0}" -f $c.key)
    Write-Host ("    было:  {0}" -f $c.old) -ForegroundColor Gray
    Write-Host ("    стало: {0}" -f $c.new) -ForegroundColor Yellow
}
if ($changed.Count -gt 30) {
    Write-Host ("  ... и ещё {0} (см. JSON)" -f ($changed.Count - 30)) -ForegroundColor Gray
}

# --- findings ---------------------------------------------------------------------
$oldFind = @{}
foreach ($f in $old.evaluation.findings) { $oldFind[$f.id] = [string]$f.severity }
$newFind = @{}
foreach ($f in $new.evaluation.findings) { $newFind[$f.id] = [string]$f.severity }

$bad = 'critical', 'warning'
$appeared = @()
$resolved = @()
foreach ($id in $newFind.Keys) {
    $oldSev = $oldFind[$id]
    if (($newFind[$id] -in $bad) -and ($oldSev -notin $bad)) { $appeared += $id }
}
foreach ($id in $oldFind.Keys) {
    $oldSev = $oldFind[$id]
    if (($oldSev -in $bad) -and ($newFind[$id] -notin $bad)) { $resolved += $id }
}

Write-Host ''
Write-Host ("Новые отклонения: {0}" -f $appeared.Count) -ForegroundColor $(if ($appeared.Count) { 'Red' } else { 'Green' })
foreach ($id in $appeared) {
    $f = $new.evaluation.findings | Where-Object id -eq $id | Select-Object -First 1
    Write-Host ("  [+] {0}: {1} (измерено {2})" -f $id, $f.title, $f.actual) -ForegroundColor Red
}

Write-Host ''
Write-Host ("Исправленные отклонения: {0}" -f $resolved.Count) -ForegroundColor $(if ($resolved.Count) { 'Green' } else { 'Gray' })
foreach ($id in $resolved) {
    $f = $new.evaluation.findings | Where-Object id -eq $id | Select-Object -First 1
    Write-Host ("  [-] {0}: {1}" -f $id, $f.title) -ForegroundColor Green
}

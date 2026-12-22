# ============================================================================
# Get-StackSnapshot.ps1 - orchestrator of the 1C stack diagnostic.
# Collects read-only facts from Windows, the 1C cluster (rac.exe) and
# MS SQL Server (sqlcmd), evaluates them against norms/norms.json and
# writes a JSON snapshot + optional HTML report + run log.
#
# No server settings are changed and no application data is read.
# ============================================================================

[CmdletBinding()]
param(
    # --- MS SQL Server -------------------------------------------------------
    [string]$MssqlHost    = 'localhost',
    [string]$MssqlInstance = '',
    [int]$MssqlPort       = 0,
    [string]$SqlUser      = '',
    [string]$SqlPassword  = '',

    # --- 1C cluster ------------------------------------------------------------
    [string]$ClusterHost     = 'localhost',
    [int]$ClusterPort        = 1540,
    [string]$ClusterUser     = '',
    [string]$ClusterPassword = '',
    [string]$AgentUser       = '',
    [string]$AgentPassword   = '',
    [string]$RacPath         = '',

    # --- switches ----------------------------------------------------------------
    [switch]$SkipWindows,
    [switch]$SkipMssql,
    [switch]$SkipCluster,
    [switch]$NoHtml,
    [string]$OutDir    = '',
    [string]$RulesPath = ''
)

$ErrorActionPreference = 'Stop'
$scriptRoot = $PSScriptRoot

if ($OutDir -eq '')    { $OutDir    = Join-Path $scriptRoot 'run' }
if ($RulesPath -eq '') { $RulesPath = Join-Path $scriptRoot 'norms\norms.json' }

. (Join-Path $scriptRoot 'modules\Write-StackLog.ps1')
. (Join-Path $scriptRoot 'modules\Get-OsFacts.ps1')
. (Join-Path $scriptRoot 'modules\Get-MssqlFacts.ps1')
. (Join-Path $scriptRoot 'modules\Get-ClusterFacts.ps1')
. (Join-Path $scriptRoot 'modules\Invoke-NormsEvaluation.ps1')
. (Join-Path $scriptRoot 'modules\New-StackReport.ps1')

if (-not (Test-Path $RulesPath)) { throw "Rules catalogue not found: $RulesPath" }
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null

$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$logFile = Join-Path $OutDir (Join-Path 'logs' ("stack-diag-{0}.log" -f $stamp))
Initialize-StackLog -Path $logFile

Write-Host '=== Диагностика стека 1С:Предприятие (режим только чтения) ===' -ForegroundColor Cyan

Write-StackLog -Level 'INFO' -Message "node = $env:COMPUTERNAME; tool root = $scriptRoot"
Write-StackLog -Level 'INFO' -Message "rules = $RulesPath"
Write-StackLog -Level 'INFO' -Message ("params: mssql host = {0}; instance = {1}; port = {2}; cluster host = {3}:{4}; rac = {5} (passwords are not logged)" -f `
    $MssqlHost, $MssqlInstance, $MssqlPort, $ClusterHost, $ClusterPort, $(if ($RacPath -ne '') { $RacPath } else { 'auto' }))

# --- discovery ------------------------------------------------------------------
if (-not $SkipMssql -and $MssqlInstance -eq '' -and $MssqlPort -eq 0) {
    $sqlServices = Get-Service -ErrorAction SilentlyContinue |
        Where-Object { $_.Status -eq 'Running' -and ($_.Name -eq 'MSSQLSERVER' -or $_.Name -like 'MSSQL$*') }

    $candidates = @()
    foreach ($s in $sqlServices) {
        if ($s.Name -eq 'MSSQLSERVER') {
            $candidates += '<default>'
        }
        else {
            $name = $s.Name.Substring(6)   # strip 'MSSQL$'
            if ($name -like 'MICROSOFT##*') {
                # system instances (WID and friends) are not 1C databases
                Write-StackLog -Level 'INFO' -Message "discovery: skipping system instance $name"
                continue
            }
            $candidates += $name
        }
    }

    if ($candidates.Count -eq 1) {
        $picked = $candidates[0]
        if ($picked -eq '<default>') {
            Write-Host "Обнаружен локальный экземпляр по умолчанию (MSSQLSERVER)."
            Write-StackLog -Level 'INFO' -Message 'discovery: picked default instance MSSQLSERVER'
        }
        else {
            $MssqlInstance = $picked
            Write-Host "Обнаружен именованный экземпляр: $MssqlInstance"
            Write-StackLog -Level 'INFO' -Message "discovery: picked named instance $MssqlInstance"
        }
    }
    elseif ($candidates.Count -gt 1) {
        $list = ($candidates -join ', ')
        Write-Host "Обнаружено несколько экземпляров SQL Server: $list. Укажите нужный через -MssqlInstance." -ForegroundColor Yellow
        Write-StackLog -Level 'WARN' -Message "discovery: multiple instances found ($list) - specify -MssqlInstance"
    }
    else {
        Write-StackLog -Level 'WARN' -Message 'discovery: no suitable running SQL Server service found on this node'
    }
}

# --- collection -------------------------------------------------------------------
$allFacts = New-Object System.Collections.Generic.List[object]
$allErrors = New-Object System.Collections.Generic.List[string]

Write-Host '[1/3] Windows Server...' -ForegroundColor Cyan
$os = Get-OsFacts -Skip:$SkipWindows
foreach ($f in $os.Facts)  { $allFacts.Add($f) }
foreach ($e in $os.Errors) { $allErrors.Add("windows: $e") }
Write-Host ("      показателей: {0}" -f $os.Facts.Count)

Write-Host '[2/3] MS SQL Server...' -ForegroundColor Cyan
$sqlScript = Join-Path $scriptRoot 'sql\server-facts.sql'
$mssql = Get-MssqlFacts -Server $MssqlHost -Instance $MssqlInstance -Port $MssqlPort `
    -SqlUser $SqlUser -SqlPassword $SqlPassword -ScriptPath $sqlScript -Skip:$SkipMssql
foreach ($f in $mssql.Facts)  { $allFacts.Add($f) }
foreach ($e in $mssql.Errors) { $allErrors.Add("mssql: $e") }
Write-Host ("      показателей: {0}" -f $mssql.Facts.Count)

Write-Host '[3/3] Кластер 1С...' -ForegroundColor Cyan
$cluster = Get-ClusterFacts -ClusterHost $ClusterHost -ClusterPort $ClusterPort `
    -RacPath $RacPath -ClusterUser $ClusterUser -ClusterPassword $ClusterPassword `
    -AgentUser $AgentUser -AgentPassword $AgentPassword -Skip:$SkipCluster
foreach ($f in $cluster.Facts)  { $allFacts.Add($f) }
foreach ($e in $cluster.Errors) { $allErrors.Add("cluster: $e") }
Write-Host ("      показателей: {0}" -f $cluster.Facts.Count)

Write-StackLog -Level 'INFO' -Message ("collected: windows = {0}, mssql = {1}, cluster = {2}, total = {3}" -f `
    $os.Facts.Count, $mssql.Facts.Count, $cluster.Facts.Count, $allFacts.Count)

# --- evaluation ---------------------------------------------------------------------
Write-Host 'Оценка по нормам...' -ForegroundColor Cyan
$evaluation = Invoke-NormsEvaluation -Facts $allFacts -RulesPath $RulesPath

if ($null -ne $evaluation.Index) {
    Write-Host ("Индекс конфигурации: {0} / 100" -f $evaluation.Index) -ForegroundColor Yellow
    Write-StackLog -Level 'INFO' -Message "evaluation: index = $($evaluation.Index)"
}
$topFindings = @($evaluation.Findings | Where-Object { $_.severity -in 'critical', 'warning' })
Write-Host ("Критичных: {0}, отклонений: {1}" -f `
    @($evaluation.Findings | Where-Object severity -eq 'critical').Count,
    @($evaluation.Findings | Where-Object severity -eq 'warning').Count)

foreach ($f in $evaluation.Findings) {
    if ($f.severity -in 'critical', 'warning') {
        Write-StackLog -Level 'WARN' -Message ("finding: [{0}] {1}: actual = {2}; norm = {3}" -f $f.severity, $f.title, $f.actual, $f.norm)
    }
}

if ($topFindings.Count -gt 0) {
    Write-Host ''
    Write-Host 'Топ замечаний:' -ForegroundColor Yellow
    foreach ($f in ($topFindings | Select-Object -First 8)) {
        $tag = $(if ($f.severity -eq 'critical') { '[!]' } else { '[~]' })
        Write-Host ("  {0} {1}: измерено {2}, норма: {3}" -f $tag, $f.title, $f.actual, $f.norm)
    }
}

# --- output ---------------------------------------------------------------------------
$jsonFile = Join-Path $OutDir ("stack-snapshot-{0}.json" -f $stamp)
$htmlFile = Join-Path $OutDir ("stack-snapshot-{0}.html" -f $stamp)

$meta = [pscustomobject]@{
    tool            = '1c-stack-diagnostic'
    version         = '0.1.0'
    timestamp_utc   = (Get-Date).ToUniversalTime().ToString('o')
    timestamp_local = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
    node            = $env:COMPUTERNAME
    read_only       = $true
    log_file        = $logFile
    params = [pscustomobject]@{
        mssql        = "$MssqlHost$(if ($MssqlPort -gt 0) { ",$MssqlPort" } elseif ($MssqlInstance) { "\$MssqlInstance" })"
        cluster_host = $ClusterHost
        cluster_port = $ClusterPort
    }
    collector_errors = $allErrors
}

$snapshot = [pscustomobject]@{
    meta       = $meta
    facts      = $allFacts
    evaluation = [pscustomobject]@{
        index    = $evaluation.Index
        zones    = $evaluation.Zones
        findings = $evaluation.Findings
    }
}

$jsonText = $snapshot | ConvertTo-Json -Depth 6
$enc = New-Object System.Text.UTF8Encoding($true)
[System.IO.File]::WriteAllText($jsonFile, $jsonText, $enc)
Write-Host ''
Write-Host "Снимок (JSON):   $jsonFile" -ForegroundColor Green
Write-StackLog -Level 'INFO' -Message "snapshot written: $jsonFile"

if (-not $NoHtml) {
    New-StackReport -Meta $meta -Facts $allFacts -Evaluation $evaluation -OutFile $htmlFile
    Write-Host "Отчёт (HTML):    $htmlFile" -ForegroundColor Green
    Write-StackLog -Level 'INFO' -Message "report written: $htmlFile"
    # Open the report in the default browser
    Start-Process $htmlFile | Out-Null
}

if ($allErrors.Count -gt 0) {
    foreach ($e in $allErrors) {
        Write-Host "Внимание: $e" -ForegroundColor DarkYellow
        Write-StackLog -Level 'ERROR' -Message "collector error: $e"
    }
}

Write-Host "Журнал:          $logFile" -ForegroundColor Green
Write-StackLog -Level 'INFO' -Message '=== finished ==='

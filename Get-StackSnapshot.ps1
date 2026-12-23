# ============================================================================
# Get-StackSnapshot.ps1 - orchestrator of the 1C stack diagnostic.
# Collects read-only facts from Windows, the 1C cluster (rac.exe) and
# MS SQL Server (sqlcmd), evaluates them against norms/norms.json and
# writes a JSON snapshot + optional HTML report + run log.
#
# Interactive menu: run with -Interactive (or answer prompts when parameters
# are missing) to pick SQL instance, authentication, cluster address and
# the 1C database for deep analysis.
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
    [switch]$StartRas,

    # --- deep analysis target ----------------------------------------------------
    [string]$Database = '',

    # --- switches ----------------------------------------------------------------
    [switch]$Interactive,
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
. (Join-Path $scriptRoot 'modules\Export-StackMarkdown.ps1')

if (-not (Test-Path $RulesPath)) { throw "Rules catalogue not found: $RulesPath" }
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null

$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$logFile = Join-Path $OutDir (Join-Path 'logs' ("stack-diag-{0}.log" -f $stamp))
Initialize-StackLog -Path $logFile

Write-Host '=== Диагностика стека 1С:Предприятие (режим только чтения) ===' -ForegroundColor Cyan

Write-StackLog -Level 'INFO' -Message "node = $env:COMPUTERNAME; tool root = $scriptRoot"
Write-StackLog -Level 'INFO' -Message "rules = $RulesPath"
Write-StackLog -Level 'INFO' -Message ("params: mssql host = {0}; instance = {1}; port = {2}; cluster host = {3}:{4}; rac = {5}; database = {6}; startRas = {7} (passwords are not logged)" -f `
    $MssqlHost, $MssqlInstance, $MssqlPort, $ClusterHost, $ClusterPort, $(if ($RacPath -ne '') { $RacPath } else { 'auto' }), $Database, $StartRas.IsPresent)

# --- prompt helpers (interactive mode) ---------------------------------------------
function Read-MenuChoice {
    param([string]$Title, [string[]]$Options, [int]$DefaultIndex = 0)

    Write-Host ''
    Write-Host $Title -ForegroundColor Cyan
    for ($i = 0; $i -lt $Options.Count; $i++) {
        $mark = $(if ($i -eq $DefaultIndex) { ' <-' } else { '' })
        Write-Host ("  [{0}] {1}{2}" -f ($i + 1), $Options[$i], $mark)
    }
    while ($true) {
        $raw = Read-Host ("  Номер ({0})" -f ($DefaultIndex + 1))
        if ($raw -eq '') { return $DefaultIndex }
        $n = 0
        if ([int]::TryParse($raw, [ref]$n) -and $n -ge 1 -and $n -le $Options.Count) { return $n - 1 }
        Write-Host '  Введите число из списка.' -ForegroundColor Yellow
    }
}

function Read-Input {
    param([string]$Prompt, [string]$Default = '')
    $v = Read-Host "  $Prompt$(if ($Default -ne '') { " [$Default]" })"
    if ($v -eq '') { return $Default }
    return $v
}

function Read-SecretPlain {
    param([string]$Prompt)
    $sec = Read-Host "  $Prompt" -AsSecureString
    $b = [System.Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec)
    try {
        return [System.Runtime.InteropServices.Marshal]::PtrToStringBSTR($b)
    }
    finally {
        [System.Runtime.InteropServices.Marshal]::ZeroFreeBSTR($b)
    }
}

# --- discovery of SQL instances ------------------------------------------------------
$detectedInstances = @()
if (-not $SkipMssql -and $MssqlInstance -eq '' -and $MssqlPort -eq 0) {
    $sqlServices = Get-Service -ErrorAction SilentlyContinue |
        Where-Object { $_.Status -eq 'Running' -and ($_.Name -eq 'MSSQLSERVER' -or $_.Name -like 'MSSQL$*') }

    foreach ($s in $sqlServices) {
        if ($s.Name -eq 'MSSQLSERVER') {
            $detectedInstances += 'MSSQLSERVER (экземпляр по умолчанию)'
        }
        else {
            $name = $s.Name.Substring(6)   # strip 'MSSQL$'
            if ($name -like 'MICROSOFT##*') {
                # system instances (WID and friends) are not 1C databases
                Write-StackLog -Level 'INFO' -Message "discovery: skipping system instance $name"
                continue
            }
            $detectedInstances += $name
        }
    }

    if ($detectedInstances.Count -eq 1 -and $detectedInstances[0] -eq 'MSSQLSERVER (экземпляр по умолчанию)') {
        Write-Host "Обнаружен локальный экземпляр по умолчанию (MSSQLSERVER)."
        Write-StackLog -Level 'INFO' -Message 'discovery: picked default instance MSSQLSERVER'
    }
    elseif ($detectedInstances.Count -eq 0) {
        Write-StackLog -Level 'INFO' -Message 'discovery: no suitable running SQL Server service found on this node'
    }
}

# --- interactive menu ------------------------------------------------------------------
if ($Interactive) {
    Write-Host ''
    Write-Host '--- Интерактивная настройка (Enter принимает значение по умолчанию) ---' -ForegroundColor Magenta

    # 1. SQL zone ------------------------------------------------------------
    if (-not $SkipMssql) {
        if ($MssqlInstance -eq '' -and $MssqlPort -eq 0) {
            $opts = @()
            foreach ($d in $detectedInstances) { $opts += $d }
            $opts += 'Другой сервер/экземпляр (ввести вручную)'
            $opts += 'Пропустить зону SQL'
            $idx = Read-MenuChoice -Title 'SQL Server: выберите экземпляр' -Options $opts -DefaultIndex 0
            $picked = $opts[$idx]
            if ($picked -like 'MSSQLSERVER*') {
                # default instance: nothing to set
                Write-StackLog -Level 'INFO' -Message 'menu: SQL = default instance'
            }
            elseif ($picked -eq 'Другой сервер/экземпляр (ввести вручную)') {
                $raw = Read-Input -Prompt 'Адрес: host\instance или host,port' -Default 'localhost'
                if ($raw -match '^(.+),(\d+)$') { $MssqlHost = $Matches[1]; $MssqlPort = [int]$Matches[2] }
                elseif ($raw -match '^(.+)\\(.+)$') { $MssqlHost = $Matches[1]; $MssqlInstance = $Matches[2] }
                else { $MssqlHost = $raw }
                Write-StackLog -Level 'INFO' -Message "menu: SQL manual = $MssqlHost; instance = $MssqlInstance; port = $MssqlPort"
            }
            elseif ($picked -eq 'Пропустить зону SQL') {
                $SkipMssql = $true
                Write-StackLog -Level 'INFO' -Message 'menu: SQL zone skipped'
            }
            else {
                $MssqlInstance = $picked
                Write-StackLog -Level 'INFO' -Message "menu: SQL instance = $MssqlInstance"
            }
        }

        if (-not $SkipMssql -and $SqlUser -eq '') {
            $authIdx = Read-MenuChoice -Title 'SQL Server: способ аутентификации' -Options @(
                'Windows (текущий пользователь)',
                'SQL-логин (sa и т.п.)'
            ) -DefaultIndex 0
            if ($authIdx -eq 1) {
                $SqlUser     = Read-Input -Prompt 'SQL-логин' -Default 'sa'
                $SqlPassword = Read-SecretPlain -Prompt 'Пароль SQL-логина'
                Write-StackLog -Level 'INFO' -Message "menu: SQL auth = sql:$SqlUser"
            }
            else {
                Write-StackLog -Level 'INFO' -Message 'menu: SQL auth = windows'
            }
        }

        if (-not $SkipMssql -and $Database -eq '') {
            # offer the databases actually present on the server (like a picker)
            Write-Host ''
            Write-Host '  Запрашиваю список баз на сервере...' -ForegroundColor DarkCyan
            $dbs = @(Get-SqlUserDatabaseList -Server $MssqlHost -Instance $MssqlInstance -Port $MssqlPort `
                        -SqlUser $SqlUser -SqlPassword $SqlPassword)
            if ($dbs.Count -gt 0) {
                Write-StackLog -Level 'INFO' -Message "menu: database list fetched ($($dbs.Count) databases)"
                $opts = @($dbs) + 'Другая база (ввести имя вручную)' + 'Пропустить углублённый анализ'
                $dIdx = Read-MenuChoice -Title 'База 1С для углублённого анализа' -Options $opts -DefaultIndex 0
                $pickedDb = $opts[$dIdx]
                if ($pickedDb -eq 'Другая база (ввести имя вручную)') {
                    $Database = Read-Input -Prompt 'Имя базы'
                }
                elseif ($pickedDb -ne 'Пропустить углублённый анализ') {
                    $Database = $pickedDb
                }
            }
            else {
                Write-StackLog -Level 'INFO' -Message 'menu: database list not available - manual input'
                $Database = Read-Input -Prompt 'Имя базы 1С для углублённого анализа (Enter — пропустить)'
            }
            if ($Database -ne '') {
                Write-StackLog -Level 'INFO' -Message "menu: deep analysis database = $Database"
            }
        }
    }

    # 2. Cluster zone ----------------------------------------------------------
    if (-not $SkipCluster -and $ClusterUser -eq '') {
        $cIdx = Read-MenuChoice -Title 'Кластер 1С: адрес сервера администрирования (RAS)' -Options @(
            "Локальный ($ClusterHost`:$ClusterPort)",
            'Другой адрес (host:port)',
            'Локальный: временно запустить RAS (остановим после диагностики)',
            'Пропустить зону кластера'
        ) -DefaultIndex 0
        if ($cIdx -eq 2) {
            $StartRas = $true
            Write-Host '  На время диагностики будет запущен локальный процесс ras.exe (только чтение); после завершения он будет остановлен.' -ForegroundColor DarkCyan
            Write-StackLog -Level 'INFO' -Message 'menu: temporary RAS requested'
        }
        elseif ($cIdx -eq 3) {
            $SkipCluster = $true
        }
        elseif ($cIdx -eq 1) {
            $raw = Read-Input -Prompt 'Адрес host:port' -Default "$ClusterHost`:$ClusterPort"
            if ($raw -match '^(.+):(\d+)$') { $ClusterHost = $Matches[1]; $ClusterPort = [int]$Matches[2] }
            else { $ClusterHost = $raw }
        }
        Write-StackLog -Level 'INFO' -Message "menu: cluster = ${ClusterHost}:${ClusterPort}; skipped = $SkipCluster; startRas = $StartRas"

        if (-not $SkipCluster) {
            $credIdx = Read-MenuChoice -Title 'Кластер 1С: учётные данные администратора' -Options @(
                'Без пароля (анонимно)',
                'Указать администратора кластера'
            ) -DefaultIndex 0
            if ($credIdx -eq 1) {
                $ClusterUser     = Read-Input -Prompt 'Логин администратора кластера'
                $ClusterPassword = Read-SecretPlain -Prompt 'Пароль администратора кластера'
                Write-StackLog -Level 'INFO' -Message 'menu: cluster credentials = provided'
            }
        }
    }

    # 3. Windows zone ------------------------------------------------------------
    if (-not $SkipWindows -and -not $SkipMssql -and -not $SkipCluster) {
        Write-Host ''
        Write-Host 'Зона Windows собирается всегда (электропитание, диски, службы).' -ForegroundColor DarkCyan
    }
}
elseif (-not $SkipMssql -and $MssqlInstance -eq '' -and $MssqlPort -eq 0 `
        -and $detectedInstances.Count -gt 1) {
    $list = ($detectedInstances -join ', ')
    Write-Host "Обнаружено несколько экземпляров SQL Server: $list. Укажите нужный через -MssqlInstance или запустите с -Interactive." -ForegroundColor Yellow
    Write-StackLog -Level 'WARN' -Message "discovery: multiple instances found ($list) - specify -MssqlInstance or use -Interactive"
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
$deepScript = Join-Path $scriptRoot 'sql\deep-facts.sql'
$mssql = Get-MssqlFacts -Server $MssqlHost -Instance $MssqlInstance -Port $MssqlPort `
    -SqlUser $SqlUser -SqlPassword $SqlPassword -ScriptPath $sqlScript `
    -DeepScriptPath $deepScript -Database $Database -Skip:$SkipMssql
foreach ($f in $mssql.Facts)  { $allFacts.Add($f) }
foreach ($e in $mssql.Errors) { $allErrors.Add("mssql: $e") }
Write-Host ("      показателей: {0}" -f $mssql.Facts.Count)

Write-Host '[3/3] Кластер 1С...' -ForegroundColor Cyan
$cluster = Get-ClusterFacts -ClusterHost $ClusterHost -ClusterPort $ClusterPort `
    -RacPath $RacPath -ClusterUser $ClusterUser -ClusterPassword $ClusterPassword `
    -AgentUser $AgentUser -AgentPassword $AgentPassword -Skip:$SkipCluster `
    -StartRas:$StartRas -RasPort 1560
foreach ($f in $cluster.Facts)  { $allFacts.Add($f) }
foreach ($e in $cluster.Errors) { $allErrors.Add("cluster: $e") }
Write-Host ("      показателей: {0}" -f $cluster.Facts.Count)

# temporary RAS must be stopped no matter what happens below
$rasPid = 0
if ($cluster.RasPid) { $rasPid = [int]$cluster.RasPid }
try {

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
    version         = '0.2.0'
    timestamp_utc   = (Get-Date).ToUniversalTime().ToString('o')
    timestamp_local = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
    node            = $env:COMPUTERNAME
    read_only       = $true
    log_file        = $logFile
    params = [pscustomobject]@{
        mssql        = "$MssqlHost$(if ($MssqlPort -gt 0) { ",$MssqlPort" } elseif ($MssqlInstance) { "\$MssqlInstance" })"
        cluster_host = $ClusterHost
        cluster_port = $ClusterPort
        database     = $Database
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
$mdFile = Join-Path $OutDir ("stack-report-{0}.md" -f $stamp)
Export-StackMarkdown -Meta $meta -Facts $allFacts -Evaluation $evaluation -OutFile $mdFile
Write-Host "Выгрузка (MD):   $mdFile" -ForegroundColor Green
Write-StackLog -Level 'INFO' -Message "markdown written: $mdFile"

if ($allErrors.Count -gt 0) {
    foreach ($e in $allErrors) {
        Write-Host "Внимание: $e" -ForegroundColor DarkYellow
        Write-StackLog -Level 'ERROR' -Message "collector error: $e"
        if ($e -match 'Login failed|не удалось войти') {
            Write-Host '         Подсказка: проверьте SQL-логин и пароль этого сервера (запустите заново с -Interactive).' -ForegroundColor Yellow
        }
    }
}
}
finally {
    if ($rasPid -gt 0) {
        Stop-ClusterRas -RasPid $rasPid
        Write-Host '      временный RAS остановлен.' -ForegroundColor DarkCyan
        Write-StackLog -Level 'INFO' -Message 'temporary RAS stopped'
    }
}

Write-Host "Журнал:          $logFile" -ForegroundColor Green
Write-StackLog -Level 'INFO' -Message '=== finished ==='

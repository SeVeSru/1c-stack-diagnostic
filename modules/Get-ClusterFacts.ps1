# ============================================================================
# Get-ClusterFacts.ps1 - collects read-only facts about the 1C:Enterprise
# server cluster through the rac.exe administration utility.
# Returns a hashtable: { Zone, Facts, Errors }
# ============================================================================

function Find-RacExe {
    param([string]$ExplicitPath = '')

    if ($ExplicitPath -ne '' -and (Test-Path $ExplicitPath)) { return $ExplicitPath }

    $roots = @('C:\Program Files\1cv8', 'C:\Program Files (x86)\1cv8')
    foreach ($root in $roots) {
        $hits = Get-ChildItem -Path $root -Filter 'rac.exe' -Recurse -ErrorAction SilentlyContinue |
            ForEach-Object {
                $ver = $null
                try { $ver = [version]$_.Directory.Name } catch {}
                [pscustomobject]@{ Path = $_.FullName; Version = $ver; Stamp = $_.LastWriteTime }
            }
        $best = $hits |
            Sort-Object @{ Expression = { $_.Version } ; Descending = $true },
                        @{ Expression = { $_.Stamp }   ; Descending = $true } |
            Select-Object -First 1
        if ($best) { return $best.Path }
    }
    return $null
}

function Read-AutoEncoding {
    param([string]$Path)
    try {
        $bytes = [System.IO.File]::ReadAllBytes($Path)
        if ($bytes.Length -ge 2 -and $bytes[0] -eq 0xFF -and $bytes[1] -eq 0xFE) {
            return [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::Unicode)
        }
        $utf8Strict = New-Object System.Text.UTF8Encoding($false, $true)
        try {
            return [System.IO.File]::ReadAllText($Path, $utf8Strict)
        }
        catch {
            return [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::Default)
        }
    }
    catch { return '' }
}

function Convert-RacRecords {
    param([string]$Text)
    $records = New-Object System.Collections.Generic.List[object]
    $current = @{}
    foreach ($line in ($Text -split "`r?`n")) {
        if ([string]::IsNullOrWhiteSpace($line)) {
            if ($current.Count -gt 0) { $records.Add($current); $current = @{} }
            continue
        }
        if ($line -match '^\s*([^=]+?)\s*=\s*(.*)$') {
            $current[$Matches[1].Trim()] = $Matches[2].Trim()
        }
    }
    if ($current.Count -gt 0) { $records.Add($current) }
    return ,$records.ToArray()
}

function Get-ClusterFacts {
    [CmdletBinding()]
    param(
        [string]$ClusterHost    = 'localhost',
        [int]$ClusterPort       = 1540,
        [string]$RacPath        = '',
        [string]$ClusterUser    = '',
        [string]$ClusterPassword = '',
        [string]$AgentUser      = '',
        [string]$AgentPassword  = '',
        [switch]$Skip
    )

    $zone   = 'cluster'
    $facts  = New-Object System.Collections.Generic.List[object]
    $errors = New-Object System.Collections.Generic.List[string]

    function Add-Fact {
        param([string]$Section, [string]$Key, $Value)
        $facts.Add([pscustomobject]@{
            zone    = 'cluster'
            section = $Section
            key     = $Key
            value   = [string]$Value
        })
    }

    Add-Fact 'meta' 'cluster_found' 0

    if ($Skip) {
        return @{ Zone = $zone; Facts = $facts; Errors = $errors }
    }

    $rac = Find-RacExe -ExplicitPath $RacPath
    if (-not $rac) {
        $errors.Add('rac.exe not found: server platform not installed or path specified via -RacPath')
        return @{ Zone = $zone; Facts = $facts; Errors = $errors }
    }

    # Platform version from the installation folder name (e.g. 8.3.27.1588);
    # step up when rac.exe sits inside a 'bin' subfolder
    $platDir = Split-Path $rac -Parent
    if ((Split-Path $platDir -Leaf) -ieq 'bin') { $platDir = Split-Path $platDir -Parent }
    Add-Fact 'meta' 'platform_version' (Split-Path $platDir -Leaf)

    # --- generic rac runner ---------------------------------------------------
    # rac versions differ in where global connection options may appear:
    # layout A: rac <connection-opts> <commands> <object-opts>
    # layout B: rac <commands> <object-opts> <connection-opts>
    # Both are tried until one succeeds.
    function Invoke-Rac {
        param([string[]]$Commands, [string[]]$ObjectOpts = @())

        $layouts = @(
            { $base + $Commands + $ObjectOpts },
            { $Commands + $ObjectOpts + $base }
        )
        $lastError = ''
        foreach ($layout in $layouts) {
            $RacArgs = & $layout
            $stdOut = Join-Path $env:TEMP ("rac-out-{0}.txt" -f [guid]::NewGuid().ToString('N'))
            $stdErr = Join-Path $env:TEMP ("rac-err-{0}.txt" -f [guid]::NewGuid().ToString('N'))
            try {
                $proc = Start-Process -FilePath $rac -ArgumentList $RacArgs `
                    -RedirectStandardOutput $stdOut -RedirectStandardError $stdErr `
                    -NoNewWindow -Wait -PassThru
                $text = Read-AutoEncoding -Path $stdOut
                if ($proc.ExitCode -eq 0) {
                    return @{ Ok = $true; Records = (Convert-RacRecords -Text $text); Error = '' }
                }
                $errText = (Read-AutoEncoding -Path $stdErr).Trim()
                if ($errText -eq '') { $errText = $text.Trim() }
                if ($errText.Length -gt 300) { $errText = $errText.Substring(0, 300) }
                $lastError = $errText
            }
            catch {
                $lastError = $_.Exception.Message
            }
            finally {
                Remove-Item $stdOut, $stdErr -Force -ErrorAction SilentlyContinue
            }
        }
        return @{ Ok = $false; Records = @(); Error = $lastError }
    }

    $base = @("--host=$ClusterHost", "--port=$ClusterPort")
    if ($AgentUser   -ne '') { $base += @("--user=$AgentUser",         "--password=$AgentPassword") }
    if ($ClusterUser -ne '') { $base += @("--cluster-user=$ClusterUser", "--cluster-pwd=$ClusterPassword") }

    # --- cluster list -----------------------------------------------------------
    $clusterList = Invoke-Rac -Commands @('cluster', 'list')
    if (-not $clusterList.Ok -or $clusterList.Records.Count -eq 0) {
        if ($clusterList.Error -ne '') {
            $errors.Add("rac cluster list: $($clusterList.Error)")
        }
        return @{ Zone = $zone; Facts = $facts; Errors = $errors }
    }

    $clusterId = $clusterList.Records[0]['cluster']
    if ([string]::IsNullOrEmpty($clusterId)) {
        $errors.Add('rac returned an empty cluster list')
        return @{ Zone = $zone; Facts = $facts; Errors = $errors }
    }
    Add-Fact 'meta' 'cluster_found' 1

    # --- cluster info -----------------------------------------------------------
    $clusterInfo = Invoke-Rac -Commands @('cluster', 'info') -ObjectOpts @("--cluster=$clusterId")
    if ($clusterInfo.Ok -and $clusterInfo.Records.Count -gt 0) {
        $name = $clusterInfo.Records[0]['name']
        if ($name) { Add-Fact 'cluster' 'cluster_name' $name }
    }

    # --- infobases --------------------------------------------------------------
    $infobases = Invoke-Rac -Commands @('infobase', 'list') -ObjectOpts @("--cluster=$clusterId")
    Add-Fact 'cluster' 'infobases_count' $infobases.Records.Count

    # --- working processes (rphost) ---------------------------------------------
    $processes = Invoke-Rac -Commands @('process', 'list') -ObjectOpts @("--cluster=$clusterId")
    Add-Fact 'processes' 'process_count' $processes.Records.Count

    if ($processes.Records.Count -gt 0) {
        $memCurrent = @(); $memTotal = @(); $conns = @(); $connSum = 0
        foreach ($rec in $processes.Records) {
            foreach ($pair in @(
                @{ field = 'memory-current'; bucket = [ref]$memCurrent },
                @{ field = 'memory-total';   bucket = [ref]$memTotal })) {
                $raw = $rec[$pair.field]
                if ($raw -match '^\d+(\.\d+)?$') {
                    $pair.bucket.Value += ,([math]::Round([double]$raw / 1MB, 1))
                }
            }
            $c = $rec['connections']
            if ($c -match '^\d+$') { $conns += ,([int]$c); $connSum += [int]$c }
        }
        if ($memCurrent.Count -gt 0) {
            Add-Fact 'processes' 'rphost_mem_current_max_mb' (($memCurrent | Measure-Object -Maximum).Maximum)
            Add-Fact 'processes' 'rphost_mem_current_min_mb' (($memCurrent | Measure-Object -Minimum).Minimum)
        }
        if ($memTotal.Count -gt 0) {
            Add-Fact 'processes' 'rphost_mem_total_max_mb' (($memTotal | Measure-Object -Maximum).Maximum)
        }
        if ($conns.Count -gt 0) {
            Add-Fact 'processes' 'process_conn_max'  (($conns | Measure-Object -Maximum).Maximum)
            Add-Fact 'processes' 'connections_total' $connSum
        }
    }

    # --- sessions ----------------------------------------------------------------
    $sessions = Invoke-Rac -Commands @('session', 'list') -ObjectOpts @("--cluster=$clusterId")
    Add-Fact 'sessions' 'sessions_total' $sessions.Records.Count

    # --- scheduled jobs errors (best effort, first 20 infobases) -----------------
    $failedJobs = 0
    $jobScanned = 0
    foreach ($ib in ($infobases.Records | Select-Object -First 20)) {
        $ibId = $ib['infobase']
        if ([string]::IsNullOrEmpty($ibId)) { continue }
        $jobs = Invoke-Rac -Commands @('scheduled-jobs', 'list') -ObjectOpts @("--cluster=$clusterId", "--infobase=$ibId")
        if (-not $jobs.Ok) { continue }
        $jobScanned++
        foreach ($rec in $jobs.Records) {
            foreach ($val in $rec.Values) {
                if ($val -match 'error|сбой|failed|failed') { $failedJobs++; break }
            }
        }
    }
    if ($jobScanned -gt 0) {
        Add-Fact 'jobs' 'scheduled_jobs_failed' $failedJobs
        Add-Fact 'jobs' 'scheduled_jobs_infobases_scanned' $jobScanned
    }

    return @{ Zone = $zone; Facts = $facts; Errors = $errors }
}

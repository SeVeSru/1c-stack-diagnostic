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
            # rac without UTF-8 console writes OEM 866; fall back through it
            return [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::GetEncoding(866))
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
        # 8.3 output uses 'key = value', 8.5 uses 'key : value'
        if ($line -match '^\s*([^=:]+?)\s*[:=]\s*(.*)$') {
            $current[$Matches[1].Trim()] = $Matches[2].Trim()
        }
    }
    if ($current.Count -gt 0) { $records.Add($current) }
    return ,$records.ToArray()
}

# --- temporary RAS management (started for the run, stopped afterwards) ------
function Test-PortFree {
    param([int]$Port)
    $listener = $null
    try {
        $listener = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, $Port)
        $listener.Start()
        return $true
    }
    catch {
        $se = $_.Exception.InnerException
        $reason = $(if ($se) { $se.Message } else { $_.Exception.Message })
        Write-StackLog -Level 'DEBUG' -Message "cluster: port $port bind test failed: $reason"
        return $false
    }
    finally {
        if ($listener) { try { $listener.Stop() } catch {} }
    }
}

function Test-TcpPortOpen {
    param([int]$Port)
    $client = New-Object System.Net.Sockets.TcpClient
    try {
        $iar = $client.BeginConnect('127.0.0.1', $Port, $null, $null)
        if ($iar.AsyncWaitHandle.WaitOne(1500)) {
            $client.EndConnect($iar)
            return $true
        }
        return $false
    }
    catch { return $false }
    finally { try { $client.Close() } catch {} }
}

function Start-ClusterRas {
    param([string]$RasPath, [int]$PreferredPort, [string]$AgentAddr)

    foreach ($port in ($PreferredPort..($PreferredPort + 15))) {
        if (-not (Test-PortFree -Port $port)) {
            Write-StackLog -Level 'INFO' -Message "cluster: ras port $port is busy, trying next"
            continue
        }
        # 8.5: "ras cluster <agent-addr>" - proxy for one cluster, --port = port for rac
        # 8.3: "ras daemon" - universal admin server, default port 1545
        foreach ($argSet in @(
                @('cluster', "--port=$port", $AgentAddr),
                @('cluster', $AgentAddr, "--port=$port"),
                @('daemon', "--port=$port"),
                @('daemon'))) {
            $actualPort = $port
            if ($argSet[0] -eq 'daemon' -and $argSet.Count -eq 1) { $actualPort = 1545 }
            Write-StackLog -Level 'DEBUG' -Message "cluster: starting ras: $($argSet -join ' ')"
            $rasOut = Join-Path $env:TEMP ("ras-start-out-{0}.txt" -f [guid]::NewGuid().ToString('N'))
            $rasErr = Join-Path $env:TEMP ("ras-start-err-{0}.txt" -f [guid]::NewGuid().ToString('N'))
            try {
                $proc = Start-Process -FilePath $RasPath -ArgumentList $argSet -WindowStyle Hidden -PassThru `
                    -RedirectStandardOutput $rasOut -RedirectStandardError $rasErr
            }
            catch {
                Write-StackLog -Level 'WARN' -Message "cluster: failed to launch ras: $($_.Exception.Message)"
                Remove-Item $rasOut, $rasErr -Force -ErrorAction SilentlyContinue
                continue
            }
            Start-Sleep -Seconds 2
            if ($proc.HasExited) {
                $rasErrText = (Read-AutoEncoding -Path $rasErr).Trim()
                if ($rasErrText -eq '') { $rasErrText = (Read-AutoEncoding -Path $rasOut).Trim() }
                Write-StackLogBlock -Level 'WARN' -Title "cluster: ras exited immediately with code $($proc.ExitCode) [$($argSet -join ' ')]" -Text $rasErrText
                Remove-Item $rasOut, $rasErr -Force -ErrorAction SilentlyContinue
                continue
            }
            for ($i = 0; $i -lt 10; $i++) {
                if ($proc.HasExited) { break }
                if (Test-TcpPortOpen -Port $actualPort) {
                    Write-StackLog -Level 'INFO' -Message "cluster: temporary RAS is listening on port $actualPort (PID $($proc.Id))"
                    return @{ Pid = $proc.Id; Port = $actualPort }
                }
                Start-Sleep -Milliseconds 800
            }
            if (-not $proc.HasExited) {
                Write-StackLog -Level 'WARN' -Message "cluster: ras started but port $actualPort did not open - stopping it"
                try { $proc.Kill() } catch {}
            }
        }
    }
    return $null
}

function Stop-ClusterRas {
    param([int]$RasPid)
    Write-StackLog -Level 'INFO' -Message "cluster: stopping temporary RAS (PID $RasPid)"
    try {
        [void](Start-Process -FilePath $env:ComSpec -ArgumentList "/c taskkill /PID $RasPid /T /F" -WindowStyle Hidden -Wait)
    }
    catch {
        try { Stop-Process -Id $RasPid -Force -ErrorAction SilentlyContinue } catch {}
    }
}

function Get-ClusterFacts {
    [CmdletBinding()]
    param(
        [string]$ClusterHost    = 'localhost',
        [int]$ClusterPort       = 1540,
        [string]$RacPath        = '',
        [switch]$StartRas,
        [int]$RasPort           = 1560,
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

    if ($Skip) {
        Write-StackLog -Level 'INFO' -Message 'cluster: skipped by user'
        Add-Fact 'meta' 'cluster_found' 0
        return @{ Zone = $zone; Facts = $facts; Errors = $errors }
    }

    $rac = Find-RacExe -ExplicitPath $RacPath
    if (-not $rac) {
        $errors.Add('rac.exe not found: server platform not installed or path specified via -RacPath')
        Write-StackLog -Level 'ERROR' -Message 'cluster: rac.exe not found'
        Add-Fact 'meta' 'cluster_found' 0
        return @{ Zone = $zone; Facts = $facts; Errors = $errors }
    }
    Write-StackLog -Level 'INFO' -Message "cluster: rac = $rac"

    Add-Fact 'meta' 'cluster_found' 0

    # Platform version from the installation folder name (e.g. 8.3.27.1588);
    # step up when rac.exe sits inside a 'bin' subfolder
    $platDir = Split-Path $rac -Parent
    if ((Split-Path $platDir -Leaf) -ieq 'bin') { $platDir = Split-Path $platDir -Parent }
    Add-Fact 'meta' 'platform_version' (Split-Path $platDir -Leaf)

    $baseOpt = @("--host=$ClusterHost", "--port=$ClusterPort")
    if ($AgentUser   -ne '') { $baseOpt += @("--user=$AgentUser",         "--password=$AgentPassword") }
    if ($ClusterUser -ne '') { $baseOpt += @("--cluster-user=$ClusterUser", "--cluster-pwd=$ClusterPassword") }
    Write-StackLog -Level 'INFO' -Message ("cluster: target = {0}:{1}; credentials = {2}" -f `
        $ClusterHost, $ClusterPort,
        $(if ($AgentUser -ne '' -or $ClusterUser -ne '') { 'provided' } else { 'anonymous' }))

    # --- generic rac runner ---------------------------------------------------
    function Invoke-RacProcess {
        param([string[]]$RacArgs, [string]$StdOut, [string]$StdErr, [int]$TimeoutSec = 45)
        # run through cmd with UTF-8 codepage so rac output is readable
        $argString = ($RacArgs | ForEach-Object {
            if ($_ -match '\s') { '"' + $_ + '"' } else { $_ }
        }) -join ' '
        $cmdLine = '/d /c chcp 65001 >nul 2>&1 & "' + $rac + '" ' + $argString + ' > "' + $StdOut + '" 2> "' + $StdErr + '"'
        $proc = Start-Process -FilePath $env:ComSpec -ArgumentList $cmdLine -WindowStyle Hidden -PassThru
        if (-not $proc.WaitForExit($TimeoutSec * 1000)) {
            # rac hung (waiting for input or a dead agent) - kill the whole tree
            Write-StackLog -Level 'WARN' -Message "cluster: process timed out after ${TimeoutSec}s and was killed"
            try {
                [void](Start-Process -FilePath $env:ComSpec -ArgumentList "/c taskkill /PID $($proc.Id) /T /F" -WindowStyle Hidden -Wait)
            }
            catch {
                try { $proc.Kill() } catch {}
            }
            return -1
        }
        return $proc.ExitCode
    }

    # The accepted connection syntax varies between platform versions:
    #   8.5+:  positional  rac <host>:<port> <commands> <object-opts>
    #   8.3:   options     rac --host=<h> --port=<p> <commands> <object-opts>
    #           or         rac <commands> <object-opts> --host=<h> --port=<p>
    # The admin server (RAS) may listen on the requested port, 1545 (8.5
    # default) or 1540 (8.3 default) - all reasonable ports are tried.
    function Invoke-Rac {
        param([string[]]$Commands, [string[]]$ObjectOpts = @(), [switch]$NoHelpDump)

        $ports = @($ClusterPort, 1545, 1540) | Select-Object -Unique

        # positional plans per candidate port
        $plans = New-Object System.Collections.Generic.List[object]
        foreach ($p in $ports) {
            $plans.Add(@("$ClusterHost`:$p") + $Commands + $ObjectOpts)
        }
        # option-based plans (8.3) and bare plan
        $plans.Add($baseOpt + $Commands + $ObjectOpts)
        $plans.Add($Commands + $ObjectOpts + $baseOpt)
        $plans.Add($Commands + $ObjectOpts)

        $lastError = ''
        $attempt = 0
        $positionalBroken = $false
        $refusedCount = 0
        $timedOutCount = 0

        foreach ($plan in $plans) {
            $attempt++
            if ($positionalBroken -and $plan[0] -notmatch '^--' -and $plan[0] -match ':') {
                # positional syntax already rejected by this rac version
                continue
            }
            $cmdLine = "rac " + ($plan | ForEach-Object {
                if ($_ -match '^--(password|cluster-pwd)=') { ($_ -split '=', 2)[0] + '=***' } else { $_ }
            }) -join ' '
            Write-StackLog -Level 'DEBUG' -Message "cluster: try $attempt [$cmdLine]"

            $stdOut = Join-Path $env:TEMP ("rac-out-{0}.txt" -f [guid]::NewGuid().ToString('N'))
            $stdErr = Join-Path $env:TEMP ("rac-err-{0}.txt" -f [guid]::NewGuid().ToString('N'))
            try {
                $exit = Invoke-RacProcess -RacArgs $plan -StdOut $stdOut -StdErr $stdErr -TimeoutSec 30
                $text = Read-AutoEncoding -Path $stdOut
                Write-StackLog -Level 'DEBUG' -Message "cluster: exit code = $exit"

                if ($exit -eq 0) {
                    $records = Convert-RacRecords -Text $text
                    Write-StackLogBlock -Level 'DEBUG' -Title "cluster: raw output of [$cmdLine]" -Text $text
                    Write-StackLog -Level 'INFO' -Message "cluster: [$cmdLine] -> $($records.Count) records"
                    return @{ Ok = $true; Records = $records; Error = '' }
                }

                $errText = (Read-AutoEncoding -Path $stdErr).Trim()
                if ($errText -eq '') { $errText = $text.Trim() }
                if ($errText -eq '' -and $exit -eq -1) { $errText = 'rac process timed out and was killed' }
                Write-StackLogBlock -Level 'WARN' -Title "cluster: error output of [$cmdLine]" -Text $errText
                if ($errText.Length -gt 300) { $errText = $errText.Substring(0, 300) }
                $lastError = $errText

                if ($errText -match 'разбора параметра') {
                    if ($plan[0] -notmatch '^--' -and $plan[0] -match ':') {
                        $positionalBroken = $true   # 8.3 rac: skip remaining positional plans
                    }
                }
                elseif ($errText -match 'отверг запрос|connection refused|не удается установить подключение') {
                    $refusedCount++
                }
                elseif ($errText -match 'timed out and was killed') {
                    $timedOutCount++
                }
            }
            catch {
                $lastError = $_.Exception.Message
                Write-StackLog -Level 'ERROR' -Message "cluster: exception on [$cmdLine]: $lastError"
            }
            finally {
                Remove-Item $stdOut, $stdErr -Force -ErrorAction SilentlyContinue
            }
        }

        if ($refusedCount -ge 1) {
            if ($timedOutCount -ge 1) {
                $lastError = ("administration server (RAS) not found: on port {0} the cluster agent (ragent) is listening but does not speak the RAS protocol (timeout), on port {1} connection refused. Start the administration server: '{2}' daemon (listens on 1545 by default)" -f $ClusterPort, ($ports | Where-Object { $_ -ne $ClusterPort } | Select-Object -First 1), (Join-Path (Split-Path $rac -Parent) 'ras.exe'))
            }
            else {
                $lastError = ("administration server (RAS) is not listening on ports {0}: '{1}'" -f ($ports -join '/'), $lastError)
            }
        }

        # all plans failed: dump rac help into the log for syntax analysis
        if (-not $NoHelpDump) {
            try {
                $helpOut = Join-Path $env:TEMP ("rac-help-{0}.txt" -f [guid]::NewGuid().ToString('N'))
                $helpErr = Join-Path $env:TEMP ("rac-herr-{0}.txt" -f [guid]::NewGuid().ToString('N'))
                [void](Invoke-RacProcess -RacArgs @('help') -StdOut $helpOut -StdErr $helpErr -TimeoutSec 20)
                $helpText = (Read-AutoEncoding -Path $helpOut).Trim()
                if ($helpText -eq '') { $helpText = (Read-AutoEncoding -Path $helpErr).Trim() }
                Write-StackLogBlock -Level 'ERROR' -Title 'cluster: rac help output (syntax reference)' -Text $helpText -MaxLines 200
                Remove-Item $helpOut, $helpErr -Force -ErrorAction SilentlyContinue
            }
            catch {
                Write-StackLog -Level 'ERROR' -Message "cluster: failed to dump rac help: $($_.Exception.Message)"
            }
        }

        return @{ Ok = $false; Records = @(); Error = $lastError }
    }

    $tempRasPid = 0
    $tempRasPort = 0

    function Test-RecordsHaveKey {
        param($Records, [string]$Key)
        foreach ($r in $Records) {
            if ($r.ContainsKey($Key) -and -not [string]::IsNullOrWhiteSpace([string]$r[$Key])) { return $true }
        }
        return $false
    }
    # --- cluster list -----------------------------------------------------------
    $clusterList = Invoke-Rac -Commands @('cluster', 'list')
    if (-not $clusterList.Ok -and $StartRas) {
        # RAS not reachable: start a temporary local one for the run
        $localRe = '^(localhost|127\.0\.0\.1|' + [regex]::Escape($env:COMPUTERNAME) + ')$'
        if ($ClusterHost -notmatch $localRe) {
            Write-StackLog -Level 'WARN' -Message "cluster: temporary RAS can only be started on the local node, but -ClusterHost is '$ClusterHost'"
        }
        else {
            Write-StackLog -Level 'INFO' -Message 'cluster: starting a temporary RAS for this run (will be stopped afterwards)'
            $ras = Start-ClusterRas -RasPath (Join-Path (Split-Path $rac -Parent) 'ras.exe') -PreferredPort $RasPort -AgentAddr "$ClusterHost`:$ClusterPort"
            if ($ras) {
                $tempRasPid = $ras.Pid
                $tempRasPort = $ras.Port
                $ClusterPort = $ras.Port
                Add-Fact 'meta' 'ras_temp_started' $ras.Port
                Write-StackLog -Level 'INFO' -Message "cluster: retrying cluster list through temporary RAS on port $($ras.Port)"
                $clusterList = Invoke-Rac -Commands @('cluster', 'list')
            }
            else {
                Write-StackLog -Level 'ERROR' -Message 'cluster: failed to start temporary RAS'
            }
        }
    }
    if (-not $clusterList.Ok -or $clusterList.Records.Count -eq 0) {
        if ($clusterList.Error -ne '') {
            $errors.Add("rac cluster list: $($clusterList.Error)")
            Write-StackLog -Level 'ERROR' -Message "cluster: cluster list failed: $($clusterList.Error)"
        }
        else {
            Write-StackLog -Level 'ERROR' -Message 'cluster: cluster list returned no clusters'
        }
        return @{ Zone = $zone; Facts = $facts; Errors = $errors }
    }

    $clusterId = $clusterList.Records[0]['cluster']
    if ([string]::IsNullOrEmpty($clusterId)) {
        $errors.Add('rac returned an empty cluster list')
        Write-StackLog -Level 'ERROR' -Message 'cluster: no cluster id in records'
        return @{ Zone = $zone; Facts = $facts; Errors = $errors }
    }
    Write-StackLog -Level 'INFO' -Message "cluster: cluster id = $clusterId"
    Add-Fact 'meta' 'cluster_found' 1

    # --- cluster info -----------------------------------------------------------
    $clusterInfo = Invoke-Rac -Commands @('cluster', 'info') -ObjectOpts @("--cluster=$clusterId")
    if ($clusterInfo.Ok -and $clusterInfo.Records.Count -gt 0) {
        $name = $clusterInfo.Records[0]['name']
        if ($name) { Add-Fact 'cluster' 'cluster_name' $name }
        # cluster control parameters (ITS check-list: restart by memory, kill-problem-processes...)
        foreach ($k in 'kill-problem-processes', 'max-memory-size', 'expiration-timeout',
                       'session-fault-tolerance-level', 'load-balancing-mode', 'security-level',
                       'ping-period', 'ping-timeout') {
            $v = $clusterInfo.Records[0][$k]
            if ($null -ne $v) { Add-Fact 'info' ('cluster_' + ($k -replace '-', '_')) $v }
        }
    }

    # --- infobases --------------------------------------------------------------
    # 8.5: "infobase summary list"; 8.3: "infobase list". Detect by record content.
    $infobases = Invoke-Rac -Commands @('infobase', 'summary', 'list') -ObjectOpts @("--cluster=$clusterId")
    if (-not (Test-RecordsHaveKey -Records $infobases.Records -Key 'infobase')) {
        Write-StackLog -Level 'INFO' -Message 'cluster: infobase summary list returned no records, trying infobase list (8.3 form)'
        $infobases = Invoke-Rac -Commands @('infobase', 'list') -ObjectOpts @("--cluster=$clusterId")
    }
    if (Test-RecordsHaveKey -Records $infobases.Records -Key 'infobase') {
        Add-Fact 'cluster' 'infobases_count' $infobases.Records.Count
    }
    else {
        Write-StackLog -Level 'WARN' -Message 'cluster: infobase listing is not supported by this rac version'
        Add-Fact 'cluster' 'infobases_count' -1
    }

    # --- working processes (rphost) ---------------------------------------------
    $processes = Invoke-Rac -Commands @('process', 'list') -ObjectOpts @("--cluster=$clusterId")
    Add-Fact 'processes' 'process_count' $processes.Records.Count

    if ($processes.Records.Count -gt 0) {
        $memCurrent = @(); $memTotal = @(); $conns = @(); $connSum = 0
        foreach ($rec in $processes.Records) {
            # 8.5 exposes 'memory-size' (current), 8.3 uses 'memory-current'/'memory-total'
            $rawCur = $rec['memory-size']
            if ([string]::IsNullOrWhiteSpace($rawCur)) { $rawCur = $rec['memory-current'] }
            $rawTot = $rec['memory-total']
            if ($rawCur -match '^\d+(\.\d+)?$') {
                $memCurrent += ,([math]::Round([double]$rawCur / 1MB, 1))
            }
            if ($rawTot -match '^\d+(\.\d+)?$') {
                $memTotal += ,([math]::Round([double]$rawTot / 1MB, 1))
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

    # --- working servers (ITSA check-list: only production servers in the cluster) ----
    $servers = Invoke-Rac -Commands @('server', 'list') -ObjectOpts @("--cluster=$clusterId")
    Add-Fact 'cluster' 'working_servers_count' $servers.Records.Count

    # --- infobase names (non-production base detection) -----------------------------
    $ibNames = @()
    foreach ($ib in $infobases.Records) {
        $n = $ib['name']
        if (-not [string]::IsNullOrWhiteSpace($n)) { $ibNames += $n }
    }
    if ($ibNames.Count -gt 0) {
        Add-Fact 'cluster' 'cluster_infobase_names' (($ibNames | Select-Object -First 30) -join ', ')
    }

    # --- techlog (logcfg.xml) configured? (ITSA check-list) ---------------------------
    $techlog = 0
    $confCandidates = @(
        'C:\Program Files\1cv8\conf\logcfg.xml',
        'C:\Program Files (x86)\1cv8\conf\logcfg.xml'
    )
    foreach ($plat in (Get-ChildItem 'C:\Program Files\1cv8' -Directory -ErrorAction SilentlyContinue)) {
        $confCandidates += (Join-Path $plat.FullName 'conf\logcfg.xml')
    }
    foreach ($cand in $confCandidates) {
        if (Test-Path $cand) { $techlog = 1; break }
    }
    Add-Fact 'cluster' 'techlog_configured' $techlog

    # --- sessions ----------------------------------------------------------------
    $sessions = Invoke-Rac -Commands @('session', 'list') -ObjectOpts @("--cluster=$clusterId")
    Add-Fact 'sessions' 'sessions_total' $sessions.Records.Count

    $blockedDbms = 0
    $blockedLs = 0
    foreach ($srec in $sessions.Records) {
        $b1 = $srec['blocked-by-dbms']
        $b2 = $srec['blocked-by-ls']
        if ($b1 -match '^\d+$' -and [int]$b1 -gt 0) { $blockedDbms++ }
        if ($b2 -match '^\d+$' -and [int]$b2 -gt 0) { $blockedLs++ }
    }
    Add-Fact 'sessions' 'sessions_blocked_dbms' $blockedDbms
    Add-Fact 'sessions' 'sessions_blocked_ls' $blockedLs

    # --- sessions distribution: by infobase and application (top-3 each) ---------
    $ibMap = @{}
    foreach ($ib in $infobases.Records) {
        $ibId = $ib['infobase']; $ibName = $ib['name']
        if ($ibId -and $ibName) { $ibMap[$ibId] = $ibName }
    }
    $byIb = @{}; $byApp = @{}
    foreach ($srec in $sessions.Records) {
        $ibName = $ibMap[[string]$srec['infobase']]
        if ($ibName) { $byIb[$ibName] = 1 + $byIb[$ibName] }
        $app = $srec['app-id']
        if ($app) { $byApp[$app] = 1 + $byApp[$app] }
    }
    $top = 1
    foreach ($kv in ($byIb.GetEnumerator() | Sort-Object Value -Descending | Select-Object -First 3)) {
        Add-Fact 'sessions' "cluster_sessions_top$top" "$($kv.Key) ($($kv.Value) сеансов)"
        $top++
    }
    $top = 1
    foreach ($kv in ($byApp.GetEnumerator() | Sort-Object Value -Descending | Select-Object -First 3)) {
        Add-Fact 'sessions' "cluster_apps_top$top" "$($kv.Key) ($($kv.Value) сеансов)"
        $top++
    }

    # --- connections cross-check (connection list) --------------------------------
    $conns = Invoke-Rac -Commands @('connection', 'list') -ObjectOpts @("--cluster=$clusterId")
    if ($conns.Ok -and (Test-RecordsHaveKey -Records $conns.Records -Key 'connection')) {
        Add-Fact 'connections' 'cluster_connections_total' $conns.Records.Count
    }

    # --- locks snapshot (rac lock list; skipped if mode absent) -------------------
    $locks = Invoke-Rac -Commands @('lock', 'list') -ObjectOpts @("--cluster=$clusterId") -NoHelpDump
    if ($locks.Ok -and (Test-RecordsHaveKey -Records $locks.Records -Key 'lock')) {
        Add-Fact 'locks' 'cluster_locks_count' $locks.Records.Count
    }

    # --- scheduled jobs errors (best effort, first 20 infobases) -----------------
    $failedJobs = 0
    $jobScanned = 0
    $jobsSupported = $null
    foreach ($ib in ($infobases.Records | Select-Object -First 20)) {
        $ibId = $ib['infobase']
        if ([string]::IsNullOrEmpty($ibId)) { continue }
        $jobs = Invoke-Rac -Commands @('scheduled-jobs', 'list') -ObjectOpts @("--cluster=$clusterId", "--infobase=$ibId") -NoHelpDump
        # 'scheduled-jobs' mode does not exist in rac 8.5: every layout fails with a
        # parameter parse error and no records come back - detect once and skip all
        if ($null -eq $jobsSupported) {
            $jobsSupported = ($jobs.Ok -and (Test-RecordsHaveKey -Records $jobs.Records -Key 'job'))
            if (-not $jobsSupported) {
                Write-StackLog -Level 'INFO' -Message 'cluster: scheduled-jobs mode is not supported by this rac version - skipping job scan'
                break
            }
        }
        if (-not $jobs.Ok) { continue }
        $jobScanned++
        foreach ($rec in $jobs.Records) {
            foreach ($val in $rec.Values) {
                if ($val -match 'error|сбой|failed|не удалось') { $failedJobs++; break }
            }
        }
    }
    if ($jobScanned -gt 0) {
        Add-Fact 'jobs' 'scheduled_jobs_failed' $failedJobs
        Add-Fact 'jobs' 'scheduled_jobs_infobases_scanned' $jobScanned
        Write-StackLog -Level 'INFO' -Message "cluster: scheduled jobs scanned on $jobScanned infobases, failed records = $failedJobs"
    }

    return @{ Zone = $zone; Facts = $facts; Errors = $errors; RasPid = $tempRasPid; RasPort = $tempRasPort }
}

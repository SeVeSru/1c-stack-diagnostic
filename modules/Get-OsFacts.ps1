# ============================================================================
# Get-OsFacts.ps1 - collects read-only Windows facts for the stack snapshot.
# Returns a hashtable: { Zone, Facts, Errors }
# ============================================================================

function Get-OsFacts {
    [CmdletBinding()]
    param(
        [switch]$Skip
    )

    $zone   = 'windows'
    $facts  = New-Object System.Collections.Generic.List[object]
    $errors = New-Object System.Collections.Generic.List[string]

    function Add-Fact {
        param([string]$Section, [string]$Key, $Value)
        $facts.Add([pscustomobject]@{
            zone    = 'windows'
            section = $Section
            key     = $Key
            value   = [string]$Value
        })
    }

    if ($Skip) {
        Write-StackLog -Level 'INFO' -Message 'windows: skipped by user'
        return @{ Zone = $zone; Facts = $facts; Errors = $errors }
    }

    # --- OS identity ---------------------------------------------------------
    try {
        $os = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop
        Add-Fact 'os' 'os_caption'   $os.Caption
        Add-Fact 'os' 'os_version'   $os.Version
        if ($os.LastBootUpTime) {
            Add-Fact 'os' 'os_uptime_h' ([math]::Round(((Get-Date) - $os.LastBootUpTime).TotalHours, 1))
        }
        Add-Fact 'memory' 'ram_total_mb' ([math]::Round($os.TotalVisibleMemorySize / 1024, 0))
        Add-Fact 'memory' 'ram_free_mb'  ([math]::Round($os.FreePhysicalMemory / 1024, 0))
    }
    catch {
        $errors.Add("OS: $($_.Exception.Message)")
        Write-StackLog -Level 'ERROR' -Message "windows: OS section: $($_.Exception.Message)"
    }

    # --- CPU -----------------------------------------------------------------
    try {
        $cpus = Get-CimInstance -ClassName Win32_Processor -ErrorAction Stop
        $logical = 0; $cores = 0
        foreach ($c in $cpus) {
            $logical += [int]$c.NumberOfLogicalProcessors
            $cores   += [int]$c.NumberOfCores
        }
        Add-Fact 'cpu' 'cpu_logical' $logical
        Add-Fact 'cpu' 'cpu_cores'   $cores
        Add-Fact 'cpu' 'cpu_model'   ($cpus | Select-Object -First 1).Name
        $clock = ($cpus | Measure-Object -Property MaxClockSpeed -Maximum).Maximum
        if ($clock) { Add-Fact 'cpu' 'cpu_max_clock_mhz' $clock }
    }
    catch {
        $errors.Add("CPU: $($_.Exception.Message)")
        Write-StackLog -Level 'ERROR' -Message "windows: CPU section: $($_.Exception.Message)"
    }

    # --- CPU instantaneous load (one-shot formatted counter) ------------------
    try {
        $load = Get-CimInstance -ClassName Win32_PerfFormattedData_PerfOS_Processor -Filter "Name = '_Total'" -ErrorAction Stop
        Add-Fact 'cpu' 'cpu_load_pct' ([math]::Round($load.PercentProcessorTime, 0))
    }
    catch {
        Write-StackLog -Level 'DEBUG' -Message "windows: cpu load sample unavailable: $($_.Exception.Message)"
    }

    # --- Page file -----------------------------------------------------------
    # Win32_PageFileUsage is empty when the page file is system-managed or off;
    # resolve via Win32_ComputerSystem to avoid a false positive
    try {
        $pf = Get-CimInstance -ClassName Win32_PageFileUsage -ErrorAction Stop
        $pfMb = 0
        foreach ($p in $pf) { $pfMb += [int]$p.AllocatedBaseSize }

        $autoManaged = $false
        try {
            $cs = Get-CimInstance -ClassName Win32_ComputerSystem -ErrorAction Stop
            $autoManaged = [bool]$cs.AutomaticManagedPagefile
        }
        catch {}

        Add-Fact 'memory' 'pagefile_size_mb' $(if ($pfMb -gt 0) { $pfMb } else { -1 })
        Add-Fact 'memory' 'pagefile_automatic' $(if ($autoManaged) { 1 } else { 0 })

        $state = 'insufficient'
        if ($autoManaged -or $pfMb -ge 2048) { $state = 'ok' }
        Add-Fact 'memory' 'pagefile_state' $state
    }
    catch {
        $errors.Add("Pagefile: $($_.Exception.Message)")
        Write-StackLog -Level 'ERROR' -Message "windows: pagefile section: $($_.Exception.Message)"
    }

    # --- Power plan (GUID is locale-independent) ------------------------------
    try {
        $raw = (& powercfg /getactivescheme) -join ' '
        if ($raw -match '([0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})') {
            Add-Fact 'power' 'power_plan_guid' $Matches[1].ToLower()
            # Locale-independent: the friendly name is the last (...) group
            $name = ''
            if ($raw -match '\(([^()]+)\)\s*$') { $name = $Matches[1] }
            Add-Fact 'power' 'power_plan_name' $name.Trim()
        }
        else {
            Add-Fact 'power' 'power_plan_name' ''
        }
    }
    catch {
        $errors.Add("Power plan: $($_.Exception.Message)")
        Write-StackLog -Level 'ERROR' -Message "windows: power plan section: $($_.Exception.Message)"
    }

    # --- Volumes: block size and free space -----------------------------------
    try {
        $vols = Get-CimInstance -ClassName Win32_Volume -Filter "DriveType = 3 AND DriveLetter IS NOT NULL" -ErrorAction Stop
        $minBlock = $null
        $minFreePct = $null
        foreach ($v in $vols) {
            if ($v.BlockSize -and $v.BlockSize -gt 0) {
                if ($null -eq $minBlock -or $v.BlockSize -lt $minBlock) { $minBlock = [int64]$v.BlockSize }
            }
            if ($v.Capacity -and $v.Capacity -gt 0 -and $null -ne $v.FreeSpace) {
                $pct = [math]::Round($v.FreeSpace * 100.0 / $v.Capacity, 1)
                if ($null -eq $minFreePct -or $pct -lt $minFreePct) { $minFreePct = $pct }
            }
        }
        Add-Fact 'disks' 'volume_block_min_bytes' $(if ($null -ne $minBlock) { $minBlock } else { -1 })
        Add-Fact 'disks' 'volume_free_pct_min'    $(if ($null -ne $minFreePct) { $minFreePct } else { -1 })

        foreach ($v in $vols) {
            $letter = ([string]$v.DriveLetter) -replace ':', ''
            if ($v.Capacity -gt 0) {
                Add-Fact 'disks' "volume_${letter}_total_gb" ([math]::Round($v.Capacity / 1GB, 0))
                Add-Fact 'disks' "volume_${letter}_free_gb"  ([math]::Round($v.FreeSpace / 1GB, 0))
            }
        }
    }
    catch {
        $errors.Add("Volumes: $($_.Exception.Message)")
        Write-StackLog -Level 'ERROR' -Message "windows: volumes section: $($_.Exception.Message)"
        Add-Fact 'disks' 'volume_block_min_bytes' -1
        Add-Fact 'disks' 'volume_free_pct_min' -1
    }

    # --- Co-location: 1C server and SQL Server services on this node ----------
    try {
        $svcs = Get-CimInstance -ClassName Win32_Service -ErrorAction Stop |
            Where-Object { $_.State -eq 'Running' }
        $has1c  = [bool]($svcs | Where-Object { $_.DisplayName -like '*1C:Enterprise*Server*' })
        $hasSql = [bool]($svcs | Where-Object { $_.Name -eq 'MSSQLSERVER' -or $_.Name -like 'MSSQL$*' })
        $tag = @()
        if ($has1c)  { $tag += '1c' }
        if ($hasSql) { $tag += 'mssql' }
        Add-Fact 'services' 'co_location' ($tag -join '+')
    }
    catch {
        $errors.Add("Services: $($_.Exception.Message)")
        Write-StackLog -Level 'ERROR' -Message "windows: services section: $($_.Exception.Message)"
    }

    # --- Physical disk media types (SSD/HDD, Server 2012+) --------------------
    try {
        $pd = Get-PhysicalDisk -ErrorAction Stop
        $ssd = @($pd | Where-Object MediaType -eq 'SSD').Count
        $hdd = @($pd | Where-Object MediaType -eq 'HDD').Count
        Add-Fact 'disks' 'disk_ssd_count' $ssd
        Add-Fact 'disks' 'disk_hdd_count' $hdd
    }
    catch {
        Write-StackLog -Level 'DEBUG' -Message "windows: physical disk info unavailable: $($_.Exception.Message)"
    }

    # --- Network adapters -------------------------------------------------------
    try {
        $nics = Get-CimInstance -ClassName Win32_NetworkAdapter -Filter "NetEnabled = true AND PhysicalAdapter = true" -ErrorAction Stop
        Add-Fact 'network' 'net_adapters_up' $nics.Count
        $maxSpeed = ($nics | Measure-Object -Property Speed -Maximum).Maximum
        if ($maxSpeed) { Add-Fact 'network' 'net_link_speed_max_mbps' ([math]::Round($maxSpeed / 1MB, 0)) }
    }
    catch {
        $errors.Add("Network: $($_.Exception.Message)")
        Write-StackLog -Level 'ERROR' -Message "windows: network section: $($_.Exception.Message)"
    }

    # --- SQL Server service account and CPU share ------------------------------
    try {
        $sqlsvc = Get-CimInstance -ClassName Win32_Service -ErrorAction Stop |
            Where-Object { $_.Name -eq 'MSSQLSERVER' -or $_.Name -like 'MSSQL$*' } |
            Select-Object -First 1
        if ($sqlsvc) {
            Add-Fact 'services' 'sql_service_account' $sqlsvc.StartName
            $pcpu = Get-CimInstance -ClassName Win32_PerfFormattedData_PerfProc_Process -ErrorAction Stop |
                Where-Object { $_.Name -like 'sqlservr*' }
            if ($pcpu) {
                Add-Fact 'services' 'sql_cpu_pct' ([math]::Round(($pcpu | Measure-Object -Property PercentProcessorTime -Sum).Sum, 0))
            }
        }
    }
    catch {
        Write-StackLog -Level 'DEBUG' -Message "windows: sql service info unavailable: $($_.Exception.Message)"
    }

    # --- Virtualization / hardware platform ------------------------------------
    try {
        $cs = Get-CimInstance -ClassName Win32_ComputerSystem -ErrorAction Stop
        Add-Fact 'virt' 'os_manufacturer' $cs.Manufacturer
        Add-Fact 'virt' 'os_model'        $cs.Model
        $hv = 0
        if ($cs.HypervisorPresent) { $hv = 1 }
        Add-Fact 'virt' 'os_hypervisor_present' $hv
    }
    catch {
        $errors.Add("Virt: $($_.Exception.Message)")
        Write-StackLog -Level 'ERROR' -Message "windows: virtualization section: $($_.Exception.Message)"
    }

    # --- Pending reboot (CBU, Windows Update, file renames) ---------------------
    try {
        $pending = 0
        if (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') { $pending = 1 }
        if (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired') { $pending = 1 }
        $pfro = Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager' -Name PendingFileRenameOperations -ErrorAction SilentlyContinue
        if ($pfro -and $pfro.PendingFileRenameOperations.Count -gt 0) { $pending = 1 }
        Add-Fact 'os' 'os_pending_reboot' $pending
    }
    catch {
        Write-StackLog -Level 'DEBUG' -Message "windows: pending reboot check failed: $($_.Exception.Message)"
    }

    # --- Physical disk latency (WMI formatted counters are locale-independent) --
    try {
        $disks = Get-CimInstance -ClassName Win32_PerfFormattedData_PerfDisk_PhysicalDisk -ErrorAction Stop |
            Where-Object { $_.Name -ne '_Total' -and $_.AvgDisksecPerTransfer -gt 0 }
        if ($disks) {
            $maxLat = ($disks | Measure-Object -Property AvgDisksecPerTransfer -Maximum).Maximum
            Add-Fact 'disks' 'disk_latency_max_ms' ([math]::Round($maxLat * 1000, 1))
            Add-Fact 'disks' 'disk_instances' (($disks | ForEach-Object { $_.Name }) -join ', ')
        }
    }
    catch {
        Write-StackLog -Level 'DEBUG' -Message "windows: disk latency unavailable: $($_.Exception.Message)"
    }

    # --- Page file location -----------------------------------------------------
    try {
        $pf2 = Get-CimInstance -ClassName Win32_PageFileUsage -ErrorAction Stop
        if ($pf2) {
            Add-Fact 'memory' 'pagefile_location' (($pf2 | ForEach-Object { $_.Name }) -join ', ')
        }
    }
    catch {}

    # --- Third-party antivirus (SecurityCenter2 or known services) ---------------
    try {
        $avName = ''
        try {
            $av = Get-CimInstance -Namespace root\SecurityCenter2 -ClassName AntiVirusProduct -ErrorAction Stop |
                Where-Object { $_.displayName -notmatch 'Windows Defender' } |
                Select-Object -First 1
            if ($av) { $avName = $av.displayName }
        }
        catch {}
        if ($avName -eq '') {
            $known = Get-Service -ErrorAction SilentlyContinue |
                Where-Object { $_.Status -eq 'Running' -and $_.Name -match 'avp|kav|eset|ekrn|symantec|norton|avast|mcshield|vscan|savservice' } |
                Select-Object -First 1
            if ($known) { $avName = $known.DisplayName }
        }
        Add-Fact 'antivirus' 'av_thirdparty' $(if ($avName -ne '') { $avName } else { '' })
    }
    catch {}

    # --- Defender service state -------------------------------------------------
    try {
        $svc = Get-Service -Name WinDefend -ErrorAction SilentlyContinue
        Add-Fact 'antivirus' 'defender_running' $(if ($svc -and $svc.Status -eq 'Running') { 1 } else { 0 })
    }
    catch {}

    # --- Defender exclusions (best effort; module may be absent on servers) ---
    if (-not (Get-Command Get-MpPreference -ErrorAction SilentlyContinue)) {
        # No Defender module: third-party antivirus or feature not installed
        Add-Fact 'antivirus' 'defender_known' 0
    }
    else {
        try {
            $pref = Get-MpPreference -ErrorAction Stop
            $cnt = 0
            if ($pref.ExclusionPath)    { $cnt += @($pref.ExclusionPath).Count }
            if ($pref.ExclusionProcess) { $cnt += @($pref.ExclusionProcess).Count }
            Add-Fact 'antivirus' 'defender_known'      1
            Add-Fact 'antivirus' 'defender_exclusions' $cnt
        }
        catch {
            Add-Fact 'antivirus' 'defender_known' 0
            $errors.Add("Defender: $($_.Exception.Message)")
            Write-StackLog -Level 'ERROR' -Message "windows: defender section: $($_.Exception.Message)"
        }
    }

    Write-StackLog -Level 'INFO' -Message "windows: collected $($facts.Count) facts, $($errors.Count) errors"
    return @{ Zone = $zone; Facts = $facts; Errors = $errors }
}

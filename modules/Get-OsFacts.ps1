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
    }
    catch {
        $errors.Add("CPU: $($_.Exception.Message)")
        Write-StackLog -Level 'ERROR' -Message "windows: CPU section: $($_.Exception.Message)"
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

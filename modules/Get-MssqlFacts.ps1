# ============================================================================
# Get-MssqlFacts.ps1 - runs sql/server-facts.sql through sqlcmd and parses the
# result into facts. Read-only: requires VIEW SERVER STATE (and msdb read for
# the backup sections).
# Optionally runs sql/deep-facts.sql against one selected database (-d).
# Returns a hashtable: { Zone, Facts, Errors }
# ============================================================================

$script:MssqlFactsDelimiter = '~'

function Find-SqlCmd {
    $cmd = Get-Command sqlcmd -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }

    $candidates = @(
        "C:\Program Files\Microsoft SQL Server\*\Tools\Binn\sqlcmd.exe",
        "C:\Program Files (x86)\Microsoft SQL Server\*\Tools\Binn\sqlcmd.exe",
        "C:\Program Files\Microsoft SQL Server\*\Tools\Binn\ManagementStudio\sqlcmd.exe"
    )
    foreach ($pattern in $candidates) {
        $hit = Get-ChildItem -Path $pattern -ErrorAction SilentlyContinue |
            Sort-Object FullName -Descending | Select-Object -First 1
        if ($hit) { return $hit.FullName }
    }
    return $null
}

function Get-SqlUserDatabaseList {
    [CmdletBinding()]
    param(
        [string]$Server    = 'localhost',
        [string]$Instance  = '',
        [int]$Port         = 0,
        [string]$SqlUser   = '',
        [string]$SqlPassword = '',
        [int]$TimeoutSec   = 20
    )

    $sqlcmd = Find-SqlCmd
    if (-not $sqlcmd) { return @() }

    $target = $Server
    if ($Port -gt 0)          { $target = "$Server,$Port" }
    elseif ($Instance -ne '') { $target = "$Server\$Instance" }

    $outFile = Join-Path $env:TEMP ("mssql-dblist-{0}.txt" -f $PID)
    $listArgs = @(
        '-S', $target,
        '-Q', "SET NOCOUNT ON; SELECT name FROM sys.databases WHERE database_id > 4 AND source_database_id IS NULL AND state = 0 ORDER BY name;",
        '-W', '-h', '-1',
        '-t', "$TimeoutSec",
        '-o', $outFile,
        '-u'
    )
    if ($SqlUser -ne '') { $listArgs += @('-U', $SqlUser, '-P', $SqlPassword) }
    else                 { $listArgs += @('-E') }

    try {
        [void](& $sqlcmd @listArgs 2>&1)
        if ($LASTEXITCODE -ne 0) { return @() }
        $names = Get-Content -Path $outFile -Encoding Unicode -ErrorAction Stop |
            Where-Object { -not [string]::IsNullOrWhiteSpace($_) } |
            ForEach-Object { $_.Trim() }
        return @($names)
    }
    catch {
        return @()
    }
    finally {
        if (Test-Path $outFile) { Remove-Item $outFile -Force -ErrorAction SilentlyContinue }
    }
}

function Get-MssqlFacts {
    [CmdletBinding()]
    param(
        [string]$Server    = 'localhost',
        [string]$Instance  = '',
        [int]$Port         = 0,
        [string]$SqlUser   = '',
        [string]$SqlPassword = '',
        [string]$ScriptPath,
        [string]$DeepScriptPath = '',
        [string]$Database       = '',
        [int]$TimeoutSec   = 120,
        [int]$DeepTimeoutSec = 300,
        [switch]$Skip
    )

    $zone   = 'mssql'
    $facts  = New-Object System.Collections.Generic.List[object]
    $errors = New-Object System.Collections.Generic.List[string]

    if ($Skip) {
        Write-StackLog -Level 'INFO' -Message 'mssql: skipped by user'
        return @{ Zone = $zone; Facts = $facts; Errors = $errors }
    }

    $sqlcmd = Find-SqlCmd
    if (-not $sqlcmd) {
        $errors.Add("sqlcmd not found: install SQL Server command line utilities or specify PATH")
        Write-StackLog -Level 'ERROR' -Message 'mssql: sqlcmd utility not found'
        return @{ Zone = $zone; Facts = $facts; Errors = $errors }
    }
    Write-StackLog -Level 'INFO' -Message "mssql: sqlcmd = $sqlcmd"

    # Connection target: "host,port" wins, then "host\instance", then "host"
    $target = $Server
    if ($Port -gt 0)          { $target = "$Server,$Port" }
    elseif ($Instance -ne '') { $target = "$Server\$Instance" }

    $authTag = $(if ($SqlUser -ne '') { "sql:$SqlUser" } else { 'windows' })
    Write-StackLog -Level 'INFO' -Message "mssql: target = $target; auth = $authTag; database = $(if ($Database -ne '') { $Database } else { '(none)' })"
    Write-StackLog -Level 'INFO' -Message "mssql: script = $ScriptPath"

    $outFile = Join-Path $env:TEMP ("mssql-facts-{0}.txt" -f $PID)

    $sqlArgs = @(
        '-S', $target,
        '-i', $ScriptPath,
        '-W',                       # trim trailing spaces
        '-h', '-1',                 # no header line
        '-s', $script:MssqlFactsDelimiter,
        '-t', "$TimeoutSec",
        '-o', $outFile,
        '-u'                        # UTF-16 output file (locale-safe)
    )
    if ($SqlUser -ne '') { $sqlArgs += @('-U', $SqlUser, '-P', $SqlPassword) }
    else                 { $sqlArgs += @('-E') }

    Write-StackLog -Level 'DEBUG' -Message ("mssql: sqlcmd arguments: " + (($sqlArgs | ForEach-Object {
        if ($_ -eq $SqlPassword -and $SqlPassword -ne '') { '***' } else { $_ }
    }) -join ' '))

    try {
        $output = & $sqlcmd @sqlArgs 2>&1
        $exit = $LASTEXITCODE
        Write-StackLog -Level 'INFO' -Message "mssql: sqlcmd exit code = $exit"

        $rawOut = ''
        try {
            if (Test-Path $outFile) {
                $rawOut = Get-Content -Path $outFile -Encoding Unicode -Raw -ErrorAction Stop
            }
        }
        catch {}

        if ($exit -ne 0) {
            # sqlcmd writes diagnostics to the output file as well - show it
            $detail = $rawOut
            if ([string]::IsNullOrWhiteSpace($detail)) {
                $detail = ($output | Out-String)
            }
            Write-StackLogBlock -Level 'ERROR' -Title 'mssql: sqlcmd raw diagnostics' -Text $detail
            $detail = (($detail -split "`r?`n") | Where-Object { $_ -match '\S' } | Select-Object -First 5) -join ' | '
            if ($detail.Length -gt 400) { $detail = $detail.Substring(0, 400) }
            $errors.Add("sqlcmd exit code $exit (target: $target): $detail")
            return @{ Zone = $zone; Facts = $facts; Errors = $errors }
        }

        Write-StackLogBlock -Level 'DEBUG' -Title 'mssql: raw output' -Text $rawOut

        $lines = Get-Content -Path $outFile -Encoding Unicode -ErrorAction Stop
        $splitter = [regex]::Escape($script:MssqlFactsDelimiter)

        foreach ($line in $lines) {
            if ([string]::IsNullOrWhiteSpace($line)) { continue }
            $p = $line -split $splitter
            if ($p.Count -lt 3) {
                Write-StackLog -Level 'WARN' -Message "mssql: unparsable line: $line"
                continue
            }
            $section = $p[0].Trim()
            $key     = $p[1].Trim()
            $value   = $p[2].Trim()
            if ($key -eq '' ) { continue }
            $facts.Add([pscustomobject]@{
                zone    = $zone
                section = $section
                key     = $key
                value   = $value
            })
        }
        Write-StackLog -Level 'INFO' -Message "mssql: parsed $($facts.Count) facts"

        # --- optional deep analysis of one selected database -------------------
        if ($Database -ne '' -and $DeepScriptPath -ne '' -and (Test-Path $DeepScriptPath)) {
            Write-StackLog -Level 'INFO' -Message "mssql: deep analysis of database '$Database'"
            $deepOut = Join-Path $env:TEMP ("mssql-deep-{0}.txt" -f $PID)
            $deepArgs = @(
                '-S', $target,
                '-d', $Database,
                '-i', $DeepScriptPath,
                '-W', '-h', '-1',
                '-s', $script:MssqlFactsDelimiter,
                '-t', "$DeepTimeoutSec",
                '-o', $deepOut,
                '-u'
            )
            if ($SqlUser -ne '') { $deepArgs += @('-U', $SqlUser, '-P', $SqlPassword) }
            else                 { $deepArgs += @('-E') }

            try {
                $deepRaw = & $sqlcmd @deepArgs 2>&1
                $deepExit = $LASTEXITCODE
                Write-StackLog -Level 'INFO' -Message "mssql: deep sqlcmd exit code = $deepExit"
                if ($deepExit -ne 0) {
                    $deepErr = ($deepRaw | Out-String).Trim()
                    if ($deepErr.Length -gt 300) { $deepErr = $deepErr.Substring(0, 300) }
                    Write-StackLog -Level 'WARN' -Message "mssql: deep analysis failed: $deepErr"
                    $errors.Add("deep analysis of '$Database' failed: $deepErr")
                }
                else {
                    $deepText = ''
                    try {
                        if (Test-Path $deepOut) {
                            $deepText = Get-Content -Path $deepOut -Encoding Unicode -Raw -ErrorAction Stop
                        }
                    }
                    catch {}
                    Write-StackLogBlock -Level 'DEBUG' -Title 'mssql: raw deep output' -Text $deepText
                    foreach ($line in ($deepText -split "`r?`n")) {
                        if ([string]::IsNullOrWhiteSpace($line)) { continue }
                        $p = $line -split $splitter
                        if ($p.Count -lt 3) { continue }
                        if ($p[1].Trim() -eq '') { continue }
                        $facts.Add([pscustomobject]@{
                            zone    = $zone
                            section = 'deep'
                            key     = $p[1].Trim()
                            value   = $p[2].Trim()
                        })
                    }
                    Write-StackLog -Level 'INFO' -Message "mssql: deep facts added, total now $($facts.Count)"
                }
            }
            catch {
                $errors.Add("MSSQL deep collection: $($_.Exception.Message)")
                Write-StackLog -Level 'ERROR' -Message "mssql: deep exception: $($_.Exception.Message)"
            }
            finally {
                if (Test-Path $deepOut) { Remove-Item $deepOut -Force -ErrorAction SilentlyContinue }
            }
        }
    }
    catch {
        $errors.Add("MSSQL collection: $($_.Exception.Message)")
        Write-StackLog -Level 'ERROR' -Message "mssql: exception: $($_.Exception.Message)"
    }
    finally {
        if (Test-Path $outFile) { Remove-Item $outFile -Force -ErrorAction SilentlyContinue }
    }

    return @{ Zone = $zone; Facts = $facts; Errors = $errors }
}

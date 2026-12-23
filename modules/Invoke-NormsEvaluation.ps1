# ============================================================================
# Invoke-NormsEvaluation.ps1 - joins collected facts against the norms
# catalogue (norms/norms.json) and produces findings plus a configuration
# index (0-100).
# ============================================================================

function Test-NormRule {
    param($Check, $Value)

    $raw = [string]$Value
    if ($raw -eq '' -and $Check.type -ne 'exists') { return 'unknown' }

    # -1 is the "not applicable / no data" sentinel in the collectors
    if ($Check.type -in @('gte', 'lte', 'not_equals', 'equals') -and $raw -match '^-?\d+(\.\d+)?$') {
        $num = [double]$raw
        if ($num -eq -1) { return 'unknown' }
    }

    switch ($Check.type) {
        'equals' {
            $expected = [string]$Check.value
            if ($raw -match '^-?\d+(\.\d+)?$' -and $expected -match '^-?\d+(\.\d+)?$') {
                return ($(if ([double]$raw -eq [double]$expected) { 'ok' } else { 'violation' }))
            }
            return ($(if ($raw -ieq $expected) { 'ok' } else { 'violation' }))
        }
        'not_equals' {
            $expected = [string]$Check.value
            if ($raw -match '^-?\d+(\.\d+)?$' -and $expected -match '^-?\d+(\.\d+)?$') {
                return ($(if ([double]$raw -ne [double]$expected) { 'ok' } else { 'violation' }))
            }
            return ($(if ($raw -ine $expected) { 'ok' } else { 'violation' }))
        }
        'gte' {
            if ($raw -match '^-?\d+(\.\d+)?$') {
                return ($(if ([double]$raw -ge [double]$Check.value) { 'ok' } else { 'violation' }))
            }
            return 'unknown'
        }
        'lte' {
            if ($raw -match '^-?\d+(\.\d+)?$') {
                return ($(if ([double]$raw -le [double]$Check.value) { 'ok' } else { 'violation' }))
            }
            return 'unknown'
        }
        'exists' {
            return ($(if ($raw -ne '') { 'ok' } else { 'violation' }))
        }
        'contains' {
            $expected = [string]$Check.value
            return ($(if ($raw.ToLower().Contains($expected.ToLower())) { 'ok' } else { 'violation' }))
        }
        'in' {
            # value is a JSON array of acceptable strings
            $ok = $false
            foreach ($allowed in @($Check.value)) {
                if ($raw -ieq [string]$allowed) { $ok = $true; break }
            }
            return ($(if ($ok) { 'ok' } else { 'violation' }))
        }
        default { return 'unknown' }
    }
}

function Invoke-NormsEvaluation {
    [CmdletBinding()]
    param(
        [object[]]$Facts,
        [string]$RulesPath
    )

    $rulesDoc = Get-Content -Path $RulesPath -Raw -Encoding UTF8 | ConvertFrom-Json

    $factIndex = @{}
    foreach ($f in $Facts) {
        $factIndex["$($f.zone).$($f.key)"] = $f
    }

    $findings = New-Object System.Collections.Generic.List[object]

    foreach ($rule in $rulesDoc.rules) {
        $metricKey = "$($rule.zone).$($rule.metric)"
        $fact = $factIndex[$metricKey]

        $result = 'unknown'
        $actual = $null
        if ($null -ne $fact) {
            $actual = [string]$fact.value
            $result = Test-NormRule -Check $rule.check -Value $actual
        }

        # status vocabulary: ok | violation (severity from the rule) | unknown
        $severity = $rule.severity
        if ($result -eq 'violation' -and $severity -eq 'info') { $severity = 'info' }
        elseif ($result -eq 'violation') { $severity = $rule.severity }
        elseif ($result -eq 'ok') { $severity = 'ok' }
        else { $severity = 'unknown' }

        $findings.Add([pscustomobject]@{
            id       = $rule.id
            zone     = $rule.zone
            title    = $rule.title
            severity = $severity
            weight   = $rule.weight
            actual   = $actual
            norm     = $rule.norm_text
            impact   = $rule.impact
            advice   = $rule.advice
            source   = $rule.source
        })
    }

    # Configuration index: 100 minus weighted penalties over evaluated rules
    $evaluated = @($findings | Where-Object { $_.severity -ne 'unknown' })
    $penalty = 0.0
    foreach ($f in $evaluated) {
        $factor = 0.0
        switch ($f.severity) {
            'critical' { $factor = 1.0 }
            'warning'  { $factor = 0.5 }
            'info'     { $factor = 0.1 }
            default    { $factor = 0.0 }
        }
        $penalty += $factor * $f.weight
    }
    $weightSum = ($evaluated | Measure-Object -Property weight -Sum).Sum
    $index = $null
    if ($weightSum -and $weightSum -gt 0) {
        $index = [math]::Round(100 * (1 - $penalty / $weightSum), 1)
    }

    $zones = @{}
    foreach ($f in $evaluated) {
        if (-not $zones.ContainsKey($f.zone)) {
            $zones[$f.zone] = [pscustomobject]@{
                zone = $f.zone; critical = 0; warning = 0; info = 0; ok = 0
            }
        }
        switch ($f.severity) {
            'critical' { $zones[$f.zone].critical++ }
            'warning'  { $zones[$f.zone].warning++ }
            'info'     { $zones[$f.zone].info++ }
            'ok'       { $zones[$f.zone].ok++ }
        }
    }

    return @{
        Index    = $index
        Findings = $findings
        Zones    = $zones.Values | Sort-Object zone
        Meta     = $rulesDoc.meta
    }
}

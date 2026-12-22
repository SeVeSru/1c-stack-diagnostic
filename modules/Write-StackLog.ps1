# ============================================================================
# Write-StackLog.ps1 - lightweight log shared by all collectors.
# Writes to run\logs\stack-diag-<stamp>.log when initialized by the
# orchestrator; silently does nothing otherwise.
# ============================================================================

$script:StackLogPath = $null

function Initialize-StackLog {
    param([string]$Path)

    $dir = Split-Path $Path -Parent
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    $script:StackLogPath = $Path
    Write-StackLog -Level 'INFO' -Message "=== 1c-stack-diagnostic started ==="
}

function Write-StackLog {
    param(
        [string]$Level = 'INFO',
        [string]$Message
    )

    if (-not $script:StackLogPath) { return }
    $line = "{0} [{1,-5}] {2}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss.fff'), $Level, $Message
    try {
        # deterministic UTF-8 append (Add-Content -Encoding UTF8 is unreliable in PS 5.1)
        [System.IO.File]::AppendAllText($script:StackLogPath, $line + "`r`n", (New-Object System.Text.UTF8Encoding($false)))
    }
    catch {
        # never break the run because of logging
    }
}

function Write-StackLogBlock {
    param(
        [string]$Level = 'DEBUG',
        [string]$Title,
        [string]$Text,
        [int]$MaxLines = 150
    )

    if (-not $script:StackLogPath) { return }
    Write-StackLog -Level $Level -Message "--- $Title (begin) ---"
    if ([string]::IsNullOrEmpty($Text)) {
        Write-StackLog -Level $Level -Message '(empty)'
    }
    else {
        $i = 0
        foreach ($line in ($Text -split "`r?`n")) {
            $i++
            if ($i -gt $MaxLines) {
                Write-StackLog -Level $Level -Message "... truncated after $MaxLines lines ..."
                break
            }
            Write-StackLog -Level $Level -Message $line
        }
    }
    Write-StackLog -Level $Level -Message "--- $Title (end) ---"
}

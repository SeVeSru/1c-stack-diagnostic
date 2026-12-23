# ============================================================================
# Export-StackMarkdown.ps1 - exports the snapshot as a Markdown file prepared
# for pasting into an LLM (ChatGPT, Claude, ...) for further analysis and
# recommendations. Compact, structured, includes an instruction block for the AI.
# ============================================================================

function Export-StackMarkdown {
    [CmdletBinding()]
    param(
        $Meta,
        $Facts,
        $Evaluation,
        [string]$OutFile
    )

    $sb = New-Object System.Text.StringBuilder
    $zoneTitles = @{ windows = 'Windows Server'; cluster = 'Кластер 1С'; mssql = 'MS SQL Server' }

    # --- header ------------------------------------------------------------------
    [void]$sb.AppendLine('# Диагностика стека 1С:Предприятие — данные для анализа')
    [void]$sb.AppendLine()
    [void]$sb.AppendLine("| Параметр | Значение |")
    [void]$sb.AppendLine("|---|---|")
    [void]$sb.AppendLine("| Узел | $($Meta.Node) |")
    [void]$sb.AppendLine("| Дата снимка | $($Meta.TimestampLocal) |")
    [void]$sb.AppendLine("| Режим сбора | только чтение (конфигурация не менялась) |")
    [void]$sb.AppendLine("| Индекс конфигурации | $(if ($null -ne $Evaluation.Index) { "$($Evaluation.Index) / 100" } else { 'н/д' }) |")
    [void]$sb.AppendLine("| Всего показателей | $($Facts.Count) |")
    [void]$sb.AppendLine()

    # --- AI instruction -----------------------------------------------------------
    [void]$sb.AppendLine('## Задание для ИИ')
    [void]$sb.AppendLine()
    [void]$sb.AppendLine('Ты — инженер по производительности 1С:Предприятие и MS SQL Server / Windows Server.')
    [void]$sb.AppendLine('Ниже — снимок показателей продукционного сервера и результат автоматической проверки по нормативам.')
    [void]$sb.AppendLine('Выполни: 1) проанализируй взаимосвязи между показателями; 2) отсортируй отклонения по влиянию на работу пользователей 1С;')
    [void]$sb.AppendLine('3) дай пошаговый план исправления с приоритетами и рисками; 4) укажи, каких данных не хватает для полных выводов.')
    [void]$sb.AppendLine('Отвечай по-русски, структурировано, с конкретными командами/значениями там, где это возможно.')
    [void]$sb.AppendLine()

    # --- deviations ----------------------------------------------------------------
    [void]$sb.AppendLine('## Автоматические проверки (отклонения)')
    [void]$sb.AppendLine()
    $bad = @($Evaluation.Findings | Where-Object { $_.severity -in 'critical', 'warning' })
    if ($bad.Count -eq 0) {
        [void]$sb.AppendLine('_Все проверенные показатели соответствуют нормативам._')
        [void]$sb.AppendLine()
    }
    foreach ($f in $bad) {
    $sevTitle = if ($f.severity -eq 'critical') { 'Требует действий' } else { 'Отклонение' }
    [void]$sb.AppendLine("### [$sevTitle] $($f.title) (зона: $($zoneTitles[$f.zone]))")
        [void]$sb.AppendLine()
        [void]$sb.AppendLine("- Измерено: **$($f.actual)**")
        [void]$sb.AppendLine("- Норма: $($f.norm)")
        [void]$sb.AppendLine("- Влияние на 1С: $($f.impact)")
        [void]$sb.AppendLine("- Рекомендация инструмента: $($f.advice)")
        [void]$sb.AppendLine("- Источник норматива: $($f.source)")
        [void]$sb.AppendLine()
    }

    # --- facts by zone ---------------------------------------------------------------
    foreach ($zone in 'windows', 'mssql', 'cluster') {
        $zf = @($Facts | Where-Object { $_.zone -eq $zone -and [string]$_.value -ne '' } | Sort-Object section, key)
        if ($zf.Count -eq 0) { continue }
        [void]$sb.AppendLine("## Показатели: $($zoneTitles[$zone]) ($($zf.Count))")
        [void]$sb.AppendLine()
        $curSection = ''
        foreach ($f in $zf) {
            if ($f.section -ne $curSection) {
                $curSection = $f.section
                [void]$sb.AppendLine()
                [void]$sb.AppendLine("### $($curSection)")
                [void]$sb.AppendLine()
                [void]$sb.AppendLine('```')
            }
            [void]$sb.AppendLine("$($f.key) = $($f.value)")
        }
        [void]$sb.AppendLine('```')
        [void]$sb.AppendLine()
    }

    $enc = New-Object System.Text.UTF8Encoding($true)
    [System.IO.File]::WriteAllText($OutFile, $sb.ToString(), $enc)
}

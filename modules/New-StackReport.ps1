# ============================================================================
# New-StackReport.ps1 - renders the snapshot into a self-contained HTML report.
# ============================================================================

function ConvertTo-HtmlSafe {
    param([string]$Text)
    if ($null -eq $Text) { return '' }
    return [System.Net.WebUtility]::HtmlEncode($Text)
}

function Format-SevChip {
    param([string]$Severity)
    $map = @{
        critical = @('critical', 'Требует действий')
        warning  = @('warning',  'Отклонение')
        info     = @('info',     'Справочно')
        ok       = @('ok',       'Соответствует')
        unknown  = @('unknown',  'Нет данных')
    }
    $item = $map[$Severity]
    if (-not $item) { $item = $map['unknown'] }
    return "<span class=`"chip chip-$($item[0])`">$($item[1])</span>"
}

function New-StackReport {
    [CmdletBinding()]
    param(
        $Meta,
        $Facts,
        $Evaluation,
        [string]$OutFile
    )

    $sb = New-Object System.Text.StringBuilder

    $index = $Evaluation.Index
    $indexClass = 'bad'
    if ($null -ne $index) {
        if ($index -ge 80) { $indexClass = 'good' }
        elseif ($index -ge 60) { $indexClass = 'mid' }
    }
    $indexText = $(if ($null -ne $index) { "$index / 100" } else { 'н/д' })

    [void]$sb.AppendLine('<!DOCTYPE html><html lang="ru"><head><meta charset="utf-8">')
    [void]$sb.AppendLine('<title>Диагностика стека 1С:Предприятие</title>')
    [void]$sb.AppendLine(@"
<style>
 :root { --ink:#1f2430; --muted:#6b7280; --line:#e5e7eb; --card:#ffffff; --bg:#f4f5f7; }
 body { font-family:'Segoe UI',Arial,sans-serif; color:var(--ink); background:var(--bg); margin:0; }
 .wrap { max-width:1100px; margin:0 auto; padding:24px 16px 60px; }
 h1 { font-size:22px; margin:0 0 4px; }
 h2 { font-size:17px; margin:32px 0 12px; border-bottom:1px solid var(--line); padding-bottom:6px; }
 .meta { color:var(--muted); font-size:13px; margin-bottom:20px; }
 .grid { display:flex; flex-wrap:wrap; gap:16px; }
 .card { background:var(--card); border:1px solid var(--line); border-radius:10px; padding:16px 18px; }
 .passport { flex:1 1 300px; }
 .passport table { border-collapse:collapse; width:100%; font-size:13px; }
 .passport td { padding:4px 8px 4px 0; vertical-align:top; }
 .passport td:first-child { color:var(--muted); width:48%; }
 .index { flex:0 0 220px; text-align:center; }
 .index .num { font-size:44px; font-weight:600; line-height:1.1; }
 .index.good .num { color:#157347; } .index.mid .num { color:#b07d08; } .index.bad .num { color:#b02a37; }
 .index .cap { color:var(--muted); font-size:12px; }
 table.zones { border-collapse:collapse; width:100%; background:var(--card); border:1px solid var(--line); border-radius:10px; overflow:hidden; font-size:13px; }
 table.zones th, table.zones td { padding:8px 12px; text-align:left; border-bottom:1px solid var(--line); }
 table.zones th { background:#fafafa; color:var(--muted); font-weight:600; }
 .findings .card { margin-bottom:14px; border-left:5px solid var(--line); }
 .card.critical { border-left-color:#b02a37; } .card.warning { border-left-color:#b07d08; }
 .card.info { border-left-color:#6b7280; } .card.ok { border-left-color:#157347; }
 .chip { display:inline-block; padding:2px 10px; border-radius:20px; font-size:12px; font-weight:600; color:#fff; }
 .chip-critical{background:#b02a37;} .chip-warning{background:#b07d08;} .chip-info{background:#6b7280;}
 .chip-ok{background:#157347;} .chip-unknown{background:#9ca3af;}
 .find { font-weight:600; margin-bottom:6px; }
 .row { font-size:13px; margin:3px 0; }
 .row b.k { color:var(--muted); font-weight:600; display:inline-block; width:110px; }
 .src { font-size:11px; color:var(--muted); margin-top:6px; }
 details { background:var(--card); border:1px solid var(--line); border-radius:10px; padding:10px 16px; margin-bottom:12px; }
 details summary { cursor:pointer; font-weight:600; font-size:14px; }
 table.facts { border-collapse:collapse; width:100%; font-size:12.5px; margin-top:10px; }
 table.facts th, table.facts td { text-align:left; padding:4px 10px; border-bottom:1px solid var(--line); }
 table.facts th { color:var(--muted); background:#fafafa; }
 .foot { color:var(--muted); font-size:11.5px; margin-top:28px; line-height:1.5; }
 .zonetag { display:inline-block; background:#eef1f5; color:#4b5563; border-radius:4px; padding:1px 8px; font-size:11px; margin-right:8px; }
</style>
"@)
    [void]$sb.AppendLine('</head><body><div class="wrap">')

    # --- header ----------------------------------------------------------------
    [void]$sb.AppendLine('<h1>Диагностика стека 1С:Предприятие</h1>')
    [void]$sb.AppendLine('<div class="meta">')
    [void]$sb.Append((ConvertTo-HtmlSafe "Узел: $($Meta.Node) · Снимок: $($Meta.TimestampLocal) · Режим: только чтение · "))
    [void]$sb.Append((ConvertTo-HtmlSafe "правила: norms v$($Evaluation.Meta.version)"))
    [void]$sb.AppendLine('</div>')

    # --- index + passport -------------------------------------------------------
    [void]$sb.AppendLine('<div class="grid">')
    [void]$sb.AppendLine("<div class=`"card index $indexClass`"><div class=`"num`">$indexText</div><div class=`"cap`">индекс конфигурации</div></div>")

    $passportRows = @(
        @('windows', 'os_caption',      'ОС'),
        @('windows', 'cpu_cores',       'Ядер CPU'),
        @('windows', 'ram_total_mb',    'ОЗУ, МБ'),
        @('windows', 'power_plan_name', 'План электропитания'),
        @('cluster', 'platform_version','Платформа 1С'),
        @('cluster', 'cluster_name',    'Кластер'),
        @('mssql',   'sql_version',     'SQL Server'),
        @('mssql',   'sql_edition',     'Редакция SQL'),
        @('mssql',   'cpu_count',       'Ядер SQL (вирт.)'),
        @('cluster', 'infobases_count', 'Баз в кластере'),
        @('cluster', 'process_count',   'Рабочих процессов'),
        @('cluster', 'sessions_total',  'Сеансов'),
        @('cluster', 'cluster_kill_problem_processes', 'kill-problem-processes')
    )
    $factIndex = @{}
    foreach ($f in $Facts) { $factIndex["$($f.zone).$($f.key)"] = $f }

    [void]$sb.AppendLine('<div class="card passport"><table>')
    foreach ($row in $passportRows) {
        $f = $factIndex["$($row[0]).$($row[1])"]
        $val = $(if ($f -and [string]$f.value -ne '') { [string]$f.value } else { '—' })
        [void]$sb.Append('<tr><td>').Append((ConvertTo-HtmlSafe $row[2])).Append('</td><td>').Append((ConvertTo-HtmlSafe $val)).AppendLine('</td></tr>')
    }
    [void]$sb.AppendLine('</table></div></div>')

    # --- zone matrix --------------------------------------------------------------
    [void]$sb.AppendLine('<h2>Сводка по зонам</h2>')
    [void]$sb.AppendLine('<table class="zones"><tr><th>Зона</th><th>Требует действий</th><th>Отклонение</th><th>Справочно</th><th>Соответствует</th></tr>')
    $zoneTitles = @{ windows = 'Windows Server'; cluster = 'Кластер 1С'; mssql = 'MS SQL Server' }
    foreach ($z in $Evaluation.Zones) {
        [void]$sb.Append('<tr><td>').Append((ConvertTo-HtmlSafe $zoneTitles[$z.zone])).Append('</td>')
        foreach ($col in 'critical', 'warning', 'info', 'ok') {
            [void]$sb.Append('<td>').Append($z.$col).Append('</td>')
        }
        [void]$sb.AppendLine('</tr>')
    }
    [void]$sb.AppendLine('</table>')

    # --- findings ------------------------------------------------------------------
    [void]$sb.AppendLine('<h2>Замечания и соответствия</h2>')
    $order = @{ critical = 0; warning = 1; info = 2; unknown = 3; ok = 4 }
    $sorted = @($Evaluation.Findings | Sort-Object { $order[[string]$_.severity] })

    foreach ($f in $sorted) {
        $cls = [string]$f.severity
        [void]$sb.Append('<div class="card ').Append($cls).Append('"><div class="find">')
        [void]$sb.Append((Format-SevChip $f.severity))
        [void]$sb.Append('<span class="zonetag">').Append((ConvertTo-HtmlSafe $zoneTitles[[string]$f.zone])).Append('</span>')
        [void]$sb.Append((ConvertTo-HtmlSafe $f.title)).AppendLine('</div>')

        $actual = $(if ([string]$f.actual -ne '' -and $null -ne $f.actual) { [string]$f.actual } else { 'нет данных' })
        if ($f.id -eq 'win_power_plan' -and $actual -match '^[0-9a-f-]{36}$') {
            $pn = $factIndex['windows.power_plan_name']
            if ($pn -and [string]$pn.value -ne '') { $actual = "$actual ($([string]$pn.value))" }
        }
        [void]$sb.Append('<div class="row"><b class="k">Измерено:</b>').Append((ConvertTo-HtmlSafe $actual)).AppendLine('</div>')
        [void]$sb.Append('<div class="row"><b class="k">Норма:</b>').Append((ConvertTo-HtmlSafe $f.norm)).AppendLine('</div>')
        if ([string]$f.impact -ne '-') {
            [void]$sb.Append('<div class="row"><b class="k">Влияние:</b>').Append((ConvertTo-HtmlSafe $f.impact)).AppendLine('</div>')
        }
        if ([string]$f.advice -ne '-' -and $f.severity -ne 'ok') {
            [void]$sb.Append('<div class="row"><b class="k">Рекомендация:</b>').Append((ConvertTo-HtmlSafe $f.advice)).AppendLine('</div>')
        }
        [void]$sb.Append('<div class="src">Источник порога: ').Append((ConvertTo-HtmlSafe $f.source)).Append('</div>')
        [void]$sb.AppendLine('</div>')
    }

    # --- deep analysis tables --------------------------------------------------------
    $deepTables = @(
        @{ title = 'Топ-5 фрагментированных индексов';      prefix = 'deep_worst_index_';   header = 'Объект' },
        @{ title = 'Топ-5 устаревших статистик';            prefix = 'deep_worst_stat_';    header = 'Статистика' },
        @{ title = 'Крупнейшие таблицы базы';               prefix = 'deep_largest_table_'; header = 'Таблица' }
    )
    $hasDeep = @($Facts | Where-Object { $_.key -like 'deep_*' }).Count
    if ($hasDeep -gt 0) {
        [void]$sb.AppendLine('<h2>Углублённый анализ базы</h2>')
        $dbName = $factIndex['mssql.deep_db_name']
        if ($dbName -and [string]$dbName.value -ne '') {
            [void]$sb.Append('<div class="meta">База: ').Append((ConvertTo-HtmlSafe $dbName.value)).Append('</div>')
        }

        foreach ($dt in $deepTables) {
            $rows = @($Facts | Where-Object { $_.key -like ($dt.prefix + '*') } | Sort-Object key)
            if ($rows.Count -eq 0) { continue }
            [void]$sb.Append('<details open><summary>').Append((ConvertTo-HtmlSafe $dt.title)).Append('</summary>')
            [void]$sb.AppendLine('<table class="facts"><tr><th>')
            [void]$sb.Append((ConvertTo-HtmlSafe $dt.header)).Append('</th><th>Значение</th></tr>')
            foreach ($r in $rows) {
                [void]$sb.Append('<tr><td>').Append((ConvertTo-HtmlSafe $r.key)).Append('</td><td>')
                [void]$sb.Append((ConvertTo-HtmlSafe $r.value)).AppendLine('</td></tr>')
            }
            [void]$sb.AppendLine('</table></details>')
        }

        # 1C workload profile grid
        $profile = @($Facts | Where-Object { $_.key -like 'deep_1c_*' } | Sort-Object key)
        if ($profile.Count -gt 0) {
            [void]$sb.AppendLine('<details open><summary>Профиль 1С по типам объектов</summary>')
            [void]$sb.AppendLine('<table class="facts"><tr><th>Тип</th><th>Состав</th></tr>')
            foreach ($r in $profile) {
                $type = ([string]$r.key) -replace '^deep_1c_', ''
                [void]$sb.Append('<tr><td>').Append((ConvertTo-HtmlSafe $type)).Append('</td><td>')
                [void]$sb.Append((ConvertTo-HtmlSafe $r.value)).AppendLine('</td></tr>')
            }
            [void]$sb.AppendLine('</table></details>')
        }
    }

    # --- raw facts appendix ----------------------------------------------------------
    [void]$sb.AppendLine('<h2>Исходные показатели</h2>')
    $sectionTitles = @{
        windows = 'Windows Server'; cluster = 'Кластер 1С'; mssql = 'MS SQL Server'
    }
    foreach ($zone in 'windows', 'cluster', 'mssql') {
        $zf = @($Facts | Where-Object { $_.zone -eq $zone })
        if ($zf.Count -eq 0) { continue }
        [void]$sb.Append('<details><summary>').Append((ConvertTo-HtmlSafe $sectionTitles[$zone])).Append(' — ').Append($zf.Count).AppendLine(' показателей</summary>')
        [void]$sb.AppendLine('<table class="facts"><tr><th>Секция</th><th>Показатель</th><th>Значение</th></tr>')
        foreach ($f in ($zf | Sort-Object section, key)) {
            [void]$sb.Append('<tr><td>').Append((ConvertTo-HtmlSafe $f.section)).Append('</td><td>')
            [void]$sb.Append((ConvertTo-HtmlSafe $f.key)).Append('</td><td>').Append((ConvertTo-HtmlSafe $f.value)).AppendLine('</td></tr>')
        }
        [void]$sb.AppendLine('</table></details>')
    }

    # --- footer ------------------------------------------------------------------------
    [void]$sb.AppendLine('<div class="foot">')
    [void]$sb.AppendLine('Отчёт построен только по системным представлениям и утилитам администрирования; прикладные данные 1С не читались.<br>')
    [void]$sb.AppendLine('Пороговые значения версии 0.1 — практические ориентиры; источник указан в каждой карточке. Снимок (JSON) сохранён рядом с отчётом.')
    [void]$sb.AppendLine('</div>')

    [void]$sb.AppendLine('</div></body></html>')

    $enc = New-Object System.Text.UTF8Encoding($true)
    [System.IO.File]::WriteAllText($OutFile, $sb.ToString(), $enc)
}

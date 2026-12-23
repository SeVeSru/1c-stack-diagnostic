# ============================================================================
# New-StackReport.ps1 - renders the snapshot into a self-contained HTML report
# with tab pages (pure CSS, no JavaScript), single file.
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

    # --- per-page buffers -----------------------------------------------------
    $sbOverview = New-Object System.Text.StringBuilder
    $sbDeep     = New-Object System.Text.StringBuilder
    $sbFacts    = New-Object System.Text.StringBuilder

    # fact lookup
    $factIndex = @{}
    foreach ($f in $Facts) { $factIndex["$($f.zone).$($f.key)"] = $f }

    $index = $Evaluation.Index
    $indexClass = 'bad'
    if ($null -ne $index) {
        if ($index -ge 80) { $indexClass = 'good' }
        elseif ($index -ge 60) { $indexClass = 'mid' }
    }
    $indexText = $(if ($null -ne $index) { "$index / 100" } else { 'н/д' })

    # ======================= PAGE 1: OVERVIEW =======================
    [void]$sbOverview.AppendLine('<h2>Сводка</h2>')
    [void]$sbOverview.AppendLine('<div class="grid">')
    [void]$sbOverview.AppendLine("<div class=`"card index $indexClass`"><div class=`"num`">$indexText</div><div class=`"cap`">индекс конфигурации</div></div>")

    $passportRows = @(
        @('windows', 'os_caption',      'ОС'),
        @('windows', 'cpu_cores',       'Ядер CPU'),
        @('windows', 'ram_total_mb',    'ОЗУ, МБ'),
        @('windows', 'power_plan_name', 'План электропитания'),
        @('cluster', 'platform_version','Платформа 1С'),
        @('cluster', 'cluster_name',    'Кластер'),
        @('cluster', 'infobases_count', 'Баз в кластере'),
        @('cluster', 'process_count',   'Рабочих процессов'),
        @('cluster', 'sessions_total',  'Сеансов'),
        @('cluster', 'cluster_kill_problem_processes', 'kill-problem-processes'),
        @('mssql',   'sql_version',     'SQL Server'),
        @('mssql',   'sql_edition',     'Редакция SQL'),
        @('mssql',   'cpu_count',       'Ядер SQL (вирт.)')
    )
    [void]$sbOverview.AppendLine('<div class="card passport"><table>')
    foreach ($row in $passportRows) {
        $f = $factIndex["$($row[0]).$($row[1])"]
        $val = $(if ($f -and [string]$f.value -ne '') { [string]$f.value } else { '—' })
        [void]$sbOverview.Append('<tr><td>').Append((ConvertTo-HtmlSafe $row[2])).Append('</td><td>').Append((ConvertTo-HtmlSafe $val)).AppendLine('</td></tr>')
    }
    [void]$sbOverview.AppendLine('</table></div></div>')

    # --- zone matrix ---
    [void]$sbOverview.AppendLine('<table class="zones"><tr><th>Зона</th><th>Требует действий</th><th>Отклонение</th><th>Справочно</th><th>Соответствует</th></tr>')
    $zoneTitles = @{ windows = 'Windows Server'; cluster = 'Кластер 1С'; mssql = 'MS SQL Server' }
    foreach ($z in $Evaluation.Zones) {
        [void]$sbOverview.Append('<tr><td>').Append((ConvertTo-HtmlSafe $zoneTitles[$z.zone])).Append('</td>')
        foreach ($col in 'critical', 'warning', 'info', 'ok') {
            [void]$sbOverview.Append('<td>').Append($z.$col).Append('</td>')
        }
        [void]$sbOverview.AppendLine('</tr>')
    }
    [void]$sbOverview.AppendLine('</table>')

    # --- findings cards ---
    [void]$sbOverview.AppendLine('<h2>Замечания и соответствия</h2>')
    $order = @{ critical = 0; warning = 1; info = 2; unknown = 3; ok = 4 }
    $sorted = @($Evaluation.Findings | Sort-Object { $order[[string]$_.severity] })
    foreach ($f in $sorted) {
        $cls = [string]$f.severity
        [void]$sbOverview.Append('<div class="card ').Append($cls).Append('"><div class="find">')
        [void]$sbOverview.Append((Format-SevChip $f.severity))
        [void]$sbOverview.Append('<span class="zonetag">').Append((ConvertTo-HtmlSafe $zoneTitles[[string]$f.zone])).Append('</span>')
        [void]$sbOverview.Append((ConvertTo-HtmlSafe $f.title)).AppendLine('</div>')

        $actual = $(if ([string]$f.actual -ne '' -and $null -ne $f.actual) { [string]$f.actual } else { 'нет данных' })
        if ($f.id -eq 'win_power_plan' -and $actual -match '^[0-9a-f-]{36}$') {
            $pn = $factIndex['windows.power_plan_name']
            if ($pn -and [string]$pn.value -ne '') { $actual = "$actual ($([string]$pn.value))" }
        }
        [void]$sbOverview.Append('<div class="row"><b class="k">Измерено:</b>').Append((ConvertTo-HtmlSafe $actual)).AppendLine('</div>')
        [void]$sbOverview.Append('<div class="row"><b class="k">Норма:</b>').Append((ConvertTo-HtmlSafe $f.norm)).AppendLine('</div>')
        if ([string]$f.impact -ne '-') {
            [void]$sbOverview.Append('<div class="row"><b class="k">Влияние:</b>').Append((ConvertTo-HtmlSafe $f.impact)).AppendLine('</div>')
        }
        if ([string]$f.advice -ne '-' -and $f.severity -ne 'ok') {
            [void]$sbOverview.Append('<div class="row"><b class="k">Рекомендация:</b>').Append((ConvertTo-HtmlSafe $f.advice)).AppendLine('</div>')
        }
        [void]$sbOverview.Append('<div class="src">Источник порога: ').Append((ConvertTo-HtmlSafe $f.source)).Append('</div>')
        [void]$sbOverview.AppendLine('</div>')
    }

    # ======================= PAGE 2: DEEP ANALYSIS =======================
    $deepTables = @(
        @{ title = 'Топ-5 фрагментированных индексов'; prefix = 'deep_worst_index_';   header = 'Объект' },
        @{ title = 'Топ-5 устаревших статистик';       prefix = 'deep_worst_stat_';    header = 'Статистика' },
        @{ title = 'Крупнейшие таблицы базы';          prefix = 'deep_largest_table_'; header = 'Таблица' }
    )
    $hasDeep = @($Facts | Where-Object { $_.key -like 'deep_*' }).Count
    if ($hasDeep -gt 0) {
        [void]$sbDeep.AppendLine('<h2>Углублённый анализ базы</h2>')
        $dbName = $factIndex['mssql.deep_db_name']
        if ($dbName -and [string]$dbName.value -ne '') {
            [void]$sbDeep.Append('<div class="meta">База: ').Append((ConvertTo-HtmlSafe $dbName.value)).Append('</div>')
        }
        foreach ($dt in $deepTables) {
            $rows = @($Facts | Where-Object { $_.key -like ($dt.prefix + '*') } | Sort-Object key)
            if ($rows.Count -eq 0) { continue }
            [void]$sbDeep.Append('<details open><summary>').Append((ConvertTo-HtmlSafe $dt.title)).Append('</summary>')
            [void]$sbDeep.AppendLine('<table class="facts"><tr><th>')
            [void]$sbDeep.Append((ConvertTo-HtmlSafe $dt.header)).Append('</th><th>Значение</th></tr>')
            foreach ($r in $rows) {
                [void]$sbDeep.Append('<tr><td>').Append((ConvertTo-HtmlSafe $r.key)).Append('</td><td>')
                [void]$sbDeep.Append((ConvertTo-HtmlSafe $r.value)).AppendLine('</td></tr>')
            }
            [void]$sbDeep.AppendLine('</table></details>')
        }
        $profile = @($Facts | Where-Object { $_.key -like 'deep_1c_*' } | Sort-Object key)
        if ($profile.Count -gt 0) {
            [void]$sbDeep.AppendLine('<details open><summary>Профиль 1С по типам объектов</summary>')
            [void]$sbDeep.AppendLine('<table class="facts"><tr><th>Тип</th><th>Состав</th></tr>')
            foreach ($r in $profile) {
                $type = ([string]$r.key) -replace '^deep_1c_', ''
                [void]$sbDeep.Append('<tr><td>').Append((ConvertTo-HtmlSafe $type)).Append('</td><td>')
                [void]$sbDeep.Append((ConvertTo-HtmlSafe $r.value)).AppendLine('</td></tr>')
            }
            [void]$sbDeep.AppendLine('</table></details>')
        }
    }
    else {
        [void]$sbDeep.AppendLine('<h2>Углублённый анализ базы</h2>')
        [void]$sbDeep.AppendLine('<p class="meta">База для углублённого анализа не выбрана. Запустите диагностику с -Interactive и выберите базу 1С.</p>')
    }

    # ======================= PAGE 3: RAW FACTS =======================
    $sectionTitles = @{ windows = 'Windows Server'; cluster = 'Кластер 1С'; mssql = 'MS SQL Server' }
    [void]$sbFacts.AppendLine('<h2>Исходные показатели</h2>')
    foreach ($zone in 'windows', 'cluster', 'mssql') {
        $zf = @($Facts | Where-Object { $_.zone -eq $zone })
        if ($zf.Count -eq 0) { continue }
        [void]$sbFacts.Append('<details><summary>').Append((ConvertTo-HtmlSafe $sectionTitles[$zone])).Append(' — ').Append($zf.Count).AppendLine(' показателей</summary>')
        [void]$sbFacts.AppendLine('<table class="facts"><tr><th>Секция</th><th>Показатель</th><th>Значение</th></tr>')
        foreach ($f in ($zf | Sort-Object section, key)) {
            [void]$sbFacts.Append('<tr><td>').Append((ConvertTo-HtmlSafe $f.section)).Append('</td><td>')
            [void]$sbFacts.Append((ConvertTo-HtmlSafe $f.key)).Append('</td><td>').Append((ConvertTo-HtmlSafe $f.value)).AppendLine('</td></tr>')
        }
        [void]$sbFacts.AppendLine('</table></details>')
    }

    # ======================= ASSEMBLY =======================
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine('<!DOCTYPE html><html lang="ru"><head><meta charset="utf-8">')
    [void]$sb.AppendLine('<title>Диагностика стека 1С:Предприятие</title>')
    [void]$sb.AppendLine(@"
<style>
 :root { --ink:#1f2430; --muted:#6b7280; --line:#e5e7eb; --card:#ffffff; --bg:#f4f5f7; --accent:#1f4fd8; }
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
 /* ---- tab pages (pure CSS, no JS) ---- */
 input.pg { display:none; }
 .tabs { display:flex; gap:8px; margin:18px 0 0; }
 .tabs label { padding:9px 20px; background:var(--card); border:1px solid var(--line); border-bottom:none; border-radius:10px 10px 0 0; cursor:pointer; font-weight:600; font-size:14px; color:var(--muted); }
 .page { display:none; background:transparent; border-top:2px solid var(--line); padding-top:8px; }
 #pg1:checked ~ .wrap .page1 { display:block; }
 #pg2:checked ~ .wrap .page2 { display:block; }
 #pg3:checked ~ .wrap .page3 { display:block; }
 #pg1:checked ~ .wrap label[for=pg1],
 #pg2:checked ~ .wrap label[for=pg2],
 #pg3:checked ~ .wrap label[for=pg3] { color:var(--accent); border-color:var(--line); border-bottom:2px solid var(--accent); }
 .pglabel { background:#eef1f5; color:#4b5563; border-radius:4px; padding:1px 8px; font-size:11px; font-weight:600; }
</style>
"@)
    [void]$sb.AppendLine('</head><body>')

    # radio tabs must precede .wrap
    [void]$sb.AppendLine('<input class="pg" type="radio" name="pg" id="pg1" checked>')
    [void]$sb.AppendLine('<input class="pg" type="radio" name="pg" id="pg2">')
    [void]$sb.AppendLine('<input class="pg" type="radio" name="pg" id="pg3">')

    [void]$sb.AppendLine('<div class="wrap">')
    [void]$sb.AppendLine('<h1>Диагностика стека 1С:Предприятие</h1>')
    [void]$sb.AppendLine('<div class="meta">')
    [void]$sb.Append((ConvertTo-HtmlSafe "Узел: $($Meta.Node) · Снимок: $($Meta.TimestampLocal) · Режим: только чтение · "))
    [void]$sb.Append((ConvertTo-HtmlSafe "правила: norms v$($Evaluation.Meta.version)"))
    [void]$sb.AppendLine('</div>')

    [void]$sb.AppendLine('<div class="tabs">')
    [void]$sb.AppendLine('<label for="pg1">Обзор</label>')
    [void]$sb.AppendLine('<label for="pg2">Углублённый анализ</label>')
    [void]$sb.AppendLine('<label for="pg3">Исходные показатели</label>')
    [void]$sb.AppendLine('</div>')

    [void]$sb.Append('<div class="page page1">').Append($sbOverview.ToString()).AppendLine('</div>')
    [void]$sb.Append('<div class="page page2">').Append($sbDeep.ToString()).AppendLine('</div>')
    [void]$sb.Append('<div class="page page3">').Append($sbFacts.ToString()).AppendLine('</div>')

    # footer (always visible)
    [void]$sb.AppendLine('<div class="foot">')
    [void]$sb.AppendLine('Отчёт построен только по системным представлениям и утилитам администрирования; прикладные данные 1С не читались.<br>')
    [void]$sb.AppendLine('Пороговые значения — практические ориентиры и нормативы ИТС; источник указан в каждой карточке. Снимок (JSON) сохранён рядом с отчётом.')
    [void]$sb.AppendLine('</div>')

    [void]$sb.AppendLine('</div></body></html>')

    $enc = New-Object System.Text.UTF8Encoding($true)
    [System.IO.File]::WriteAllText($OutFile, $sb.ToString(), $enc)
}

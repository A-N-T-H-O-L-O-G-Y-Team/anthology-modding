param([Parameter(Mandatory=$true)][string]$SessionDir)
$ErrorActionPreference = 'Stop'
$culture = [Globalization.CultureInfo]::InvariantCulture
function Number($value) {
    $n = 0.0
    if ([double]::TryParse([string]$value, [Globalization.NumberStyles]::Float, $culture, [ref]$n) -and -not [double]::IsNaN($n) -and -not [double]::IsInfinity($n)) { return $n }
    return $null
}
function Metric($row, [string]$preferred, [string]$compatible) {
    # Select by header, not truthiness: valid zero and unavailable/NA values
    # must retain their meaning rather than silently using another metric.
    $property=$row.PSObject.Properties[$preferred]
    if($null -eq $property){$property=$row.PSObject.Properties[$compatible]}
    if($null -eq $property){return $null}
    return Number $property.Value
}
function Quantile($values, [double]$percent) {
    if ($values.Count -eq 0) { return $null }
    $ordered = @($values | Sort-Object)
    return [Math]::Round($ordered[[Math]::Max(0,[Math]::Ceiling($ordered.Count*$percent)-1)],3)
}
function Stats($frames) {
    if ($null -eq $frames -or @($frames).Count -eq 0) { return @{ frames=0 } }
    $times = @($frames | ForEach-Object { $_.frame_ms })
    if ($times.Count -eq 0) { return @{ frames=0 } }
    $avg = ($times | Measure-Object -Average).Average
    $median = Quantile $times 0.5
    $threshold = [Math]::Max(33.333, 2*$median)
    $hitches = @($frames | Where-Object { $_.frame_ms -gt $threshold })
    return [ordered]@{
        frames=$times.Count; mean_fps=[Math]::Round(1000/$avg,2)
        frame_ms_p50=$median; frame_ms_p95=(Quantile $times 0.95); frame_ms_p99=(Quantile $times 0.99)
        worst_frame_ms=(Quantile $times 1.0); hitch_threshold_ms=[Math]::Round($threshold,3)
        hitch_count=$hitches.Count; over_50ms=@($times | Where-Object { $_ -gt 50 }).Count
        over_100ms=@($times | Where-Object { $_ -gt 100 }).Count
    }
}
$SessionDir = (Resolve-Path -LiteralPath $SessionDir).Path
$session = Get-Content -LiteralPath (Join-Path $SessionDir 'session.json') -Raw -Encoding UTF8 | ConvertFrom-Json
$pidValue = if ($session.game_pid) { [int]$session.game_pid } elseif ($session.pid) { [int]$session.pid } elseif ($session.game) { [int]$session.game.pid } else { 0 }
$frequency = Number $session.qpc_frequency
$startQpc = Number $session.qpc_start
$samplesPath = Join-Path $SessionDir 'samples.csv'
$samples = if (Test-Path -LiteralPath $samplesPath) { @(Import-Csv -LiteralPath $samplesPath | Where-Object { $null -ne (Number $_.qpc) } | Sort-Object { [double]$_.qpc }) } else { @() }
$markers = @($session.markers | Where-Object { $null -ne (Number $_.qpc) } | Sort-Object { [double]$_.qpc })
$phaseLabels = @('StandStill','SlowTurn','FastTurn','RepeatTurn')
$warnings = New-Object 'Collections.Generic.List[string]'
$eligible = New-Object 'Collections.Generic.List[object]'
$rejected = @{ background_or_unknown=0; invalid=0; other_process=0 }
$csv = Join-Path $SessionDir 'frames.csv'
$metricColumns=@{}
if (Test-Path -LiteralPath $csv) {
    $sampleIndex = 0
    foreach ($row in (Import-Csv -LiteralPath $csv | Sort-Object { Number $_.CPUStartQPC })) {
        if($metricColumns.Count -eq 0){
            foreach($pair in @(@('frame_ms','CPUFrameTime','MsBetweenAppStart'),@('cpu_busy_ms','CPUBusy','MsCPUBusy'),
                              @('cpu_wait_ms','CPUWait','MsCPUWait'),@('gpu_busy_ms','GPUBusy','MsGPUBusy'),@('gpu_wait_ms','GPUWait','MsGPUWait'))){
                $metricColumns[$pair[0]]=if($null -ne $row.PSObject.Properties[$pair[1]]){$pair[1]}elseif($null -ne $row.PSObject.Properties[$pair[2]]){$pair[2]}else{$null}
            }
        }
        if ($pidValue -gt 0 -and $row.ProcessID -and [int]$row.ProcessID -ne $pidValue) { $rejected.other_process++; continue }
        $qpc = Number $row.CPUStartQPC
        $ms = Metric $row 'CPUFrameTime' 'MsBetweenAppStart'
        if ($null -eq $qpc -or $null -eq $ms -or $ms -le 0 -or -not $frequency -or $null -eq $startQpc -or $samples.Count -lt 2) { $rejected.invalid++; continue }
        # Require both bounding samples to be foreground; exclude Alt+Tab boundaries.
        while ($sampleIndex+1 -lt $samples.Count -and [double]$samples[$sampleIndex+1].qpc -le $qpc) { $sampleIndex++ }
        $endQpc = $qpc + $ms*$frequency/1000
        $endIndex = $sampleIndex
        while ($endIndex -lt $samples.Count -and [double]$samples[$endIndex].qpc -lt $endQpc) { $endIndex++ }
        $focused = $sampleIndex -lt $samples.Count -and $endIndex -lt $samples.Count -and [double]$samples[$sampleIndex].qpc -le $qpc
        if ($focused) {
            for ($s=$sampleIndex; $s -le $endIndex; $s++) {
                if ([int]$samples[$s].foreground_pid -ne $pidValue) { $focused=$false; break }
            }
            if (($qpc-[double]$samples[$sampleIndex].qpc)/$frequency -gt 2.5 -or ([double]$samples[$endIndex].qpc-$endQpc)/$frequency -gt 2.5) { $focused=$false }
        }
        if (-not $focused) { $rejected.background_or_unknown++; continue }
        $phase = 'Unmarked'
        foreach ($marker in $markers) { if ([double]$marker.qpc -le $qpc -and $phaseLabels -contains $marker.label) { $phase=[string]$marker.label } }
        $near = $samples[$sampleIndex]
        $eligible.Add([pscustomobject]@{
            elapsed_seconds=[Math]::Round(($qpc-$startQpc)/$frequency,4); qpc=$qpc; phase=$phase
            swapchain=[string]$row.SwapChainAddress; present_runtime=[string]$row.PresentRuntime; frame_ms=$ms
            cpu_busy_ms=(Metric $row 'CPUBusy' 'MsCPUBusy'); cpu_wait_ms=(Metric $row 'CPUWait' 'MsCPUWait')
            gpu_busy_ms=(Metric $row 'GPUBusy' 'MsGPUBusy'); gpu_wait_ms=(Metric $row 'GPUWait' 'MsGPUWait')
            process_cpu_percent=(Number $near.process_cpu_percent); working_set_mb=(Number $near.working_set_mb)
            private_mb=(Number $near.private_mb); available_ram_mb=(Number $near.available_ram_mb)
            read_bytes_per_sec=(Number $near.read_bytes_per_sec); write_bytes_per_sec=(Number $near.write_bytes_per_sec)
        })
    }
} else { $warnings.Add('frames.csv отсутствует: время кадров не измерено. Причину фризов по среднему CPU определить нельзя.') }
if($metricColumns.Count -gt 0 -and -not $metricColumns.frame_ms){$warnings.Add('CSV не содержит CPUFrameTime или MsBetweenAppStart: неизвестная схема PresentMon, время кадров не определено.')}
$applicationFrames=@($eligible | Where-Object {
    $_.present_runtime -in @('DXGI','D3D9') -and $_.swapchain.Trim() -ne '' -and $_.swapchain.Trim() -notmatch '^(?:0x)?0+$'
})
$selectionRule='no_eligible_frames'
$selectionPool=$eligible.ToArray()
if($applicationFrames.Count -gt 0){
    $selectionPool=$applicationFrames; $selectionRule='prefer_nonzero_dxgi_d3d9'
    $warnings.Add('Для статистики выбран ненулевой swapchain DXGI/D3D9 с наибольшим числом кадров. Потоки Other/0x0 не заменяют кадры приложения; все строки сохранены в исходном CSV.')
}elseif($eligible.Count -gt 0){
    $selectionRule='fallback_largest_unverified_runtime'
    $warnings.Add('Нет пригодных кадров DXGI/D3D9 с ненулевым swapchain. Использован запасной поток с наибольшим числом кадров (Other/неизвестный runtime); его принадлежность основному окну игры не подтверждена. Исходный CSV сохранён.')
}
$chains = @($selectionPool | Group-Object swapchain | Sort-Object Count -Descending)
$selected = if ($chains.Count) { @($chains[0].Group) } else { @() }
if ($chains.Count -gt 1) { $warnings.Add('В выбранной категории несколько swapchain: использован поток с наибольшим числом кадров, а не сумма потоков.') }
if ($selected.Count -eq 0) { $warnings.Add('Нет кадров с подтверждённым фокусом игры. Этот отчёт не подтверждает проверку поворотов камеры.') }
$stats = Stats $selected
$phases = [ordered]@{}
foreach ($name in $phaseLabels) { $phases[$name] = Stats @($selected | Where-Object { $_.phase -eq $name }) }
$top = @($selected | Sort-Object frame_ms -Descending | Select-Object -First 30)
if ($top.Count) { $top | Export-Csv -LiteralPath (Join-Path $SessionDir 'worst_frames.csv') -NoTypeInformation -Encoding UTF8 }
$logFile = Join-Path $SessionDir 'xray_capture.log'
$logEvidence = @()
if (Test-Path -LiteralPath $logFile) {
    $logEvidence = @(Get-Content -LiteralPath $logFile -Encoding UTF8 | Where-Object { $_ -match '\[(render-stall|render-gpu|texture-residency|texture-stream|lua-profiler|script-profiler)' } | Select-Object -Last 100)
    if ($logEvidence.Count) { $logEvidence | Set-Content -LiteralPath (Join-Path $SessionDir 'engine_stalls.txt') -Encoding UTF8 }
}
$warnings.Add('Метки фаз задают сценарий; реальное движение камеры автоматически не измеряется. CPU/GPU и IO рядом с паузой — признаки для анализа ETL, а не доказанная причина.')
$summary = [ordered]@{
    schema_version=1; game_pid=$pidValue; selected_swapchain=$(if($chains.Count){$chains[0].Name}else{$null})
    csv_metric_columns=$metricColumns
    swapchain_selection=$selectionRule; selection_excluded_frames=($eligible.Count-$selectionPool.Count)
    statistics=$stats; phases=$phases; excluded=$rejected; all_foreground_frames=$eligible.Count
    worst_frames=$top; engine_evidence_lines=$logEvidence.Count; warnings=@($warnings)
}
$summary | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath (Join-Path $SessionDir 'analysis.json') -Encoding UTF8
$lines = New-Object 'Collections.Generic.List[string]'
$lines.Add('Anthology — результаты записи фризов')
$lines.Add('')
$lines.Add('Кадры считаются только при подтверждённом фокусе игры. Метрика: CPUFrameTime / MsBetweenAppStart PresentMon, не время сканирования монитора.')
$lines.Add(('Кадров: {0}; исключено фоновых/неопределённых: {1}' -f $selected.Count,$rejected.background_or_unknown))
if ($selected.Count) {
    $lines.Add(('FPS по среднему времени кадра: {0}; p50/p95/p99: {1}/{2}/{3} мс; максимум: {4} мс' -f $stats.mean_fps,$stats.frame_ms_p50,$stats.frame_ms_p95,$stats.frame_ms_p99,$stats.worst_frame_ms))
    $lines.Add(('Паузы больше 50 мс: {0}; больше 100 мс: {1}' -f $stats.over_50ms,$stats.over_100ms))
    $lines.Add('')
    foreach ($name in $phaseLabels) {
        $s=$phases[$name]
        $lines.Add(('{0}: кадров {1}; p99 {2} мс; максимум {3} мс' -f $name,$s.frames,$s.frame_ms_p99,$s.worst_frame_ms))
    }
}
$lines.Add('')
foreach ($warning in $warnings) { $lines.Add($warning) }
$lines.Add('')
$lines.Add('Передайте созданный ZIP автору сборки. camera.etl нужен для стеков CPU, дискового IO и page faults; frames.csv и samples.csv — для сопоставления. Файлы никуда автоматически не отправляются.')
$lines | Set-Content -LiteralPath (Join-Path $SessionDir 'SUMMARY_RU.txt') -Encoding UTF8
Write-Output ('Analysis: {0} foreground frames, {1} excluded; {2}' -f $selected.Count,$rejected.background_or_unknown,$SessionDir)

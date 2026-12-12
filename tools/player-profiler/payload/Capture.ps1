#requires -Version 5.1
[CmdletBinding()]
param(
    [int]$GamePid = 0,
    [ValidateRange(5,180)][int]$Seconds = 120,
    [ValidateRange(0,30)][int]$LeadInSeconds = 7,
    [string]$AppData = '',
    [string]$OutputRoot = '',
    [ValidateRange(64,1024)][int]$MaxTraceMB = 768,
    [switch]$NoPrompt,
    [switch]$Preflight,
    [switch]$RecorderSmokeTest,
    [switch]$Watchdog,
    [string]$WatchdogFolder = '',
    [string]$Instance = '',
    [int]$OwnerPid = 0,
    [int]$PresentMonPid = 0
)
$ErrorActionPreference = 'Stop'
$script:Wpr = Join-Path $env:WINDIR 'System32\wpr.exe'
$script:Utf8 = New-Object Text.UTF8Encoding($false)

function Quote-Argument([string]$Value) {
    # Windows argv quoting, including a directory ending in a backslash.
    return '"' + ([regex]::Replace(([regex]::Replace($Value, '(\\*)"', '$1$1\"')), '(\\+)$', '$1$1')) + '"'
}
function Run-Tool([string]$File, [string[]]$Arguments) {
    $si = New-Object Diagnostics.ProcessStartInfo
    $si.FileName = $File
    $si.Arguments = ($Arguments | ForEach-Object { Quote-Argument $_ }) -join ' '
    $si.UseShellExecute = $false; $si.CreateNoWindow = $true
    $si.RedirectStandardOutput = $true; $si.RedirectStandardError = $true
    $p = [Diagnostics.Process]::Start($si)
    $out = $p.StandardOutput.ReadToEndAsync(); $err = $p.StandardError.ReadToEndAsync()
    $p.WaitForExit()
    $result = @{code=$p.ExitCode; text=($out.Result + $err.Result)}
    $p.Dispose()
    return $result
}
function Save-Json($Value, [string]$Path) {
    [IO.File]::WriteAllText($Path, ($Value | ConvertTo-Json -Depth 10), $script:Utf8)
}
function Wpr-Own([string[]]$Arguments) {
    return Run-Tool $script:Wpr ($Arguments + @('-instancename', $script:InstanceName))
}
function Stop-OwnPresentMon([int]$ProcessId, [string]$SessionName) {
    $exe = Join-Path $PSScriptRoot 'tools\PresentMon.exe'
    if ((Test-Path -LiteralPath $exe) -and $ProcessId -gt 0 -and $SessionName -match '^Anthology_[0-9a-f]{32}$') {
        $p = Get-Process -Id $ProcessId -ErrorAction SilentlyContinue
        # A crashed producer can leave an ETW session behind. Close our random
        # name even when its original PID no longer exists.
        $r = Run-Tool $exe @('--session_name', $SessionName, '--terminate_existing_session')
        if ($p -and $p.Path -eq $exe -and -not $p.WaitForExit(6000)) {
            $identity = Get-CimInstance Win32_Process -Filter ('ProcessId='+$ProcessId)
            if ($identity -and $identity.CommandLine -match [regex]::Escape($SessionName)) {
                $p.Kill(); $p.WaitForExit()
            }
        }
    }
}

# This detached guardian outlives a closed recorder window. It owns only the
# named WPR/PresentMon sessions created by this invocation.
if ($Watchdog) {
    if ($Instance -notmatch '^Anthology_[0-9a-f]{32}$' -or $OwnerPid -le 0 -or
        -not (Test-Path -LiteralPath (Join-Path $WatchdogFolder 'session.json'))) { exit 2 }
    $script:InstanceName = $Instance
    $done = Join-Path $WatchdogFolder 'capture-complete.flag'
    $deadline = [DateTime]::UtcNow.AddSeconds($Seconds + $LeadInSeconds + 180)
    while ([DateTime]::UtcNow -lt $deadline -and (Get-Process -Id $OwnerPid -ErrorAction SilentlyContinue)) {
        if (Test-Path -LiteralPath $done) { exit 0 }
        Start-Sleep -Seconds 1
    }
    if (Test-Path -LiteralPath $done) { exit 0 }
    $status = Wpr-Own @('-status')
    [IO.File]::WriteAllText((Join-Path $WatchdogFolder 'watchdog-status.txt'), $status.text, $script:Utf8)
    $r = Wpr-Own @('-stop', (Join-Path $WatchdogFolder 'camera.etl'), 'Interrupted Anthology capture', '-skipPdbGen', '-compress')
    [IO.File]::WriteAllText((Join-Path $WatchdogFolder 'watchdog-stop.txt'), $r.text, $script:Utf8)
    if ($r.code -ne 0) { $null = Wpr-Own @('-cancel') }
    Stop-OwnPresentMon $PresentMonPid $Instance
    [IO.File]::WriteAllText((Join-Path $WatchdogFolder 'INTERRUPTED.txt'),
        'Recorder closed or timed out. Partial trace recovered; send this entire folder. session.json is incomplete.', $script:Utf8)
    exit 0
}

function Resolve-GameData($Game, [string]$ExplicitAppData) {
    $bin = [IO.Path]::GetDirectoryName($Game.ExecutablePath)
    $gameRoot = if ([IO.Path]::GetFileName($bin) -eq 'bin') { [IO.Path]::GetDirectoryName($bin) } else { $bin }
    $fsName = 'fsgame.ltx'; $ltxName = 'user.ltx'
    if ($Game.CommandLine -match '(?i)(?:^|\s)-fsltx\s+(?:"([^"]+)"|(\S+))') {
        $fsName = if ($Matches[1]) { $Matches[1] } else { $Matches[2] }
    }
    if ($Game.CommandLine -match '(?i)(?:^|\s)-ltx\s+(?:"([^"]+)"|(\S+))') {
        $ltxName = if ($Matches[1]) { $Matches[1] } else { $Matches[2] }
    }
    $fs = if ([IO.Path]::IsPathRooted($fsName)) { $fsName } else { Join-Path $gameRoot $fsName }
    $resolved = @{ '$fs_root$' = $gameRoot }
    $definitions = @{}
    if (Test-Path -LiteralPath $fs) {
        foreach ($line in [IO.File]::ReadAllLines($fs)) {
            if ($line -match '^\s*(\$[\w]+\$)\s*=\s*([^;]+)') {
                $fields = @($Matches[2].Split('|') | ForEach-Object {$_.Trim()})
                if ($fields.Count -ge 3) { $definitions[$Matches[1]] = $fields }
            }
        }
        for ($pass=0; $pass -lt 16; $pass++) {
            foreach ($key in @($definitions.Keys)) {
                if ($resolved.ContainsKey($key)) { continue }
                $f = $definitions[$key]; $base = [Environment]::ExpandEnvironmentVariables($f[2])
                if ($base.StartsWith('$')) {
                    if (-not $resolved.ContainsKey($base)) { continue }
                    $base = $resolved[$base]
                } elseif (-not [IO.Path]::IsPathRooted($base)) { $base = Join-Path $gameRoot $base }
                $extra = if ($f.Count -ge 4) { $f[3] } else { '' }
                if ($extra) { $base = Join-Path $base $extra }
                $resolved[$key] = [IO.Path]::GetFullPath($base)
            }
        }
    }
    $source = 'fsgame'
    $app = $resolved['$app_data_root$']
    if ($ExplicitAppData) { $app = [IO.Path]::GetFullPath($ExplicitAppData); $source = 'explicit' }
    if (-not $app) { $app = Join-Path $gameRoot 'appdata'; $source = 'fallback-appdata' }
    $logs = if (-not $ExplicitAppData -and $resolved.ContainsKey('$logs$')) { $resolved['$logs$'] } else { Join-Path $app 'logs' }
    $config = if ([IO.Path]::IsPathRooted($ltxName)) { $ltxName } else { Join-Path $app $ltxName }
    return @{ game_root=$gameRoot; fsgame_path=$fs; appdata=$app; log_directory=$logs; user_config=$config; resolution=$source }
}
function Redact-Text([string]$Text) {
    # Plain-text exports are reduced; the ETL itself still contains process/file paths.
    $Text = [regex]::Replace($Text, '(?im)^.*(?:password|passwd|authorization|access_token|refresh_token|command\s*line|\btoken\s*[:=]).*$', '[REDACTED SENSITIVE LINE]')
    $Text = [regex]::Replace($Text, '(?i)\b(?:\d{1,3}\.){3}\d{1,3}(?::\d+)?\b', '<IP>')
    $Text = [regex]::Replace($Text, '(?i)\b(?:[0-9a-f]{1,4}:){2,}[0-9a-f:]+\b', '<IPv6>')
    if ($env:USERPROFILE) { $Text = $Text.Replace($env:USERPROFILE, '<USERPROFILE>') }
    return $Text
}
function Save-LogTail([string]$Source, [long]$Start, [string]$Destination) {
    if (-not (Test-Path -LiteralPath $Source)) { return @{available=$false} }
    $s = [IO.File]::Open($Source, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
    try {
        $rotated = $s.Length -lt $Start
        if ($rotated) { $Start = 0 }
        $length = $s.Length
        $truncated = $length - $Start -gt 4MB
        if ($truncated) { $Start = $length - 4MB }
        $null = $s.Seek($Start, [IO.SeekOrigin]::Begin)
        $bytes = New-Object byte[] ([int]($length - $Start))
        $read = 0
        while ($read -lt $bytes.Length) {
            $n = $s.Read($bytes, $read, $bytes.Length-$read)
            if ($n -eq 0) { break }; $read += $n
        }
        $text = [Text.Encoding]::GetEncoding(1251).GetString($bytes,0,$read)
        [IO.File]::WriteAllText($Destination, (Redact-Text $text), $script:Utf8)
        return @{available=$true; rotated_or_truncated=$rotated; size_limit_applied=$truncated; start_byte=$Start; end_byte=$length; bytes_read=$read}
    } finally { $s.Dispose() }
}
function Save-StartupContext([string]$Source, [string]$Destination) {
    if (-not (Test-Path -LiteralPath $Source)) { return @{available=$false} }
    $s=[IO.File]::Open($Source,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::ReadWrite)
    try {
        $length=$s.Length; $bytes=New-Object byte[] ([int][Math]::Min($length,256KB))
        $read=0
        while($read -lt $bytes.Length){
            $n=$s.Read($bytes,$read,$bytes.Length-$read)
            if($n -eq 0){break};$read+=$n
        }
        $text=[Text.Encoding]::GetEncoding(1251).GetString($bytes,0,$read)
        $truncated=$length -gt $read
        if($truncated){
            $lastNewline=$text.LastIndexOf("`n")
            $text=if($lastNewline -ge 0){$text.Substring(0,$lastNewline+1)}else{''}
        }
        $excluded=0
        $lines=@(foreach($line in ($text -split '\r?\n')){
            # Earlier stall/profile output is not evidence from this recording.
            if($line -match '(?i)\[[^\]\r\n]*(?:stall|profiler|/profile|render-gpu|texture-residency|texture-stream)[^\]\r\n]*\]'){
                $excluded++
            }else{$line}
        })
        $captured=[DateTime]::UtcNow.ToString('o')
        $header="STARTUP CONTEXT SNAPSHOT - NOT CAPTURE-TIME PERFORMANCE EVIDENCE`r`nCaptured UTC: $captured`r`nFirst at most 256 KiB of the same log; prior stall/profile lines excluded.`r`nThis file is not used by the frame/stall analyzer.`r`n---`r`n"
        [IO.File]::WriteAllText($Destination,($header+(Redact-Text ($lines -join "`r`n"))),$script:Utf8)
        return @{available=$true;captured_utc=$captured;bytes_read=$read;source_size=$length;input_limit_bytes=256KB;
            truncated=$truncated;excluded_performance_lines=$excluded;purpose='startup_context_only_not_capture_evidence'}
    }finally{$s.Dispose()}
}
function Get-FreeBytes([string]$Folder) {
    $drive = New-Object IO.DriveInfo([IO.Path]::GetPathRoot([IO.Path]::GetFullPath($Folder)))
    return $drive.AvailableFreeSpace
}
function Write-ReportArchive([string]$Folder) {
    $Folder=[IO.Path]::GetFullPath($Folder)
    $jsonPath=Join-Path $Folder 'session.json'
    $metadata=Get-Content -LiteralPath $jsonPath -Raw -Encoding UTF8 | ConvertFrom-Json
    $zipPath=$Folder+'.zip'; $pending=$zipPath+'.pending'
    try {
        if((Test-Path -LiteralPath $zipPath) -or (Test-Path -LiteralPath $pending)){throw 'Report ZIP already exists; existing report was preserved.'}
        # Windows PowerShell 5.1 does not load ZipArchiveMode through FileSystem.
        Add-Type -AssemblyName System.IO.Compression
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        $metadata | Add-Member -NotePropertyName packaging_complete -NotePropertyValue $true -Force
        $metadata | Add-Member -NotePropertyName package_path -NotePropertyValue $zipPath -Force
        Save-Json $metadata $jsonPath
        $zip=[IO.Compression.ZipFile]::Open($pending,[IO.Compression.ZipArchiveMode]::Create)
        try {
            foreach($file in Get-ChildItem -LiteralPath $Folder -File){
                if($file.Name -in @('capture-complete.flag','packaging-error.txt')){continue}
                [void][IO.Compression.ZipFileExtensions]::CreateEntryFromFile($zip,$file.FullName,$file.Name,[IO.Compression.CompressionLevel]::Optimal)
            }
        } finally {$zip.Dispose()}
        $check=[IO.Compression.ZipFile]::OpenRead($pending)
        try {
            if(-not $check.GetEntry('session.json')){throw 'Missing session.json in report ZIP.'}
            foreach($entry in $check.Entries){
                $stream=$entry.Open(); $hash=[Security.Cryptography.SHA256]::Create()
                try{$packedHash=[BitConverter]::ToString($hash.ComputeHash($stream)).Replace('-','')}finally{$stream.Dispose();$hash.Dispose()}
                if($packedHash -ne (Get-FileHash -LiteralPath (Join-Path $Folder $entry.FullName) -Algorithm SHA256).Hash){throw ('ZIP readback mismatch: '+$entry.FullName)}
            }
        } finally {$check.Dispose()}
        Move-Item -LiteralPath $pending -Destination $zipPath
        return $zipPath
    } catch {
        $metadata | Add-Member -NotePropertyName packaging_complete -NotePropertyValue $false -Force
        $metadata | Add-Member -NotePropertyName packaging_error -NotePropertyValue $_.Exception.Message -Force
        Save-Json $metadata $jsonPath
        [IO.File]::WriteAllText((Join-Path $Folder 'packaging-error.txt'),($_ | Out-String),$script:Utf8)
        throw
    }
}

$captureMutex=$null; $mutexOwned=$false
try {
    if (-not (Test-Path -LiteralPath $script:Wpr)) { throw 'Windows Performance Recorder (wpr.exe) не найден. Нужна Windows 10/11 с WPR.' }
    $games = @(Get-CimInstance Win32_Process | Where-Object {$_.Name -match '^(?:AnomalyDX(?:8|9|10|11).*|Anomaly)\.exe$' -and $_.ExecutablePath})
    if ($RecorderSmokeTest) {
        # Tests collector lifecycle only. It deliberately produces no game frames.
        $games = @(Get-CimInstance Win32_Process -Filter ('ProcessId='+$PID))
        $GamePid=$PID; $Seconds=5; $LeadInSeconds=0; $NoPrompt=$true
    }
    if ($GamePid -gt 0) { $games = @($games | Where-Object ProcessId -EQ $GamePid) }
    if ($Preflight) {
        $candidates = @($games | ForEach-Object {@{pid=$_.ProcessId; name=$_.Name; executable=$_.ExecutablePath; data=(Resolve-GameData $_ $AppData)}})
        @{wpr=$script:Wpr; profile=(Join-Path $PSScriptRoot 'Camera.wprp'); presentmon_available=(Test-Path -LiteralPath (Join-Path $PSScriptRoot 'tools\PresentMon.exe')); candidates=$candidates} | ConvertTo-Json -Depth 6
        exit 0
    }
    $admin = (New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    if (-not $admin) {
        if ($NoPrompt) { throw 'Для записи WPR нужны права администратора. Запустите START.cmd и подтвердите UAC.' }
        $elevatedArgs = @('-NoLogo','-NoProfile','-ExecutionPolicy','Bypass','-File',(Join-Path $PSScriptRoot 'Capture.ps1'),'-Seconds',"$Seconds",'-LeadInSeconds',"$LeadInSeconds",'-MaxTraceMB',"$MaxTraceMB")
        if ($GamePid) { $elevatedArgs += @('-GamePid',"$GamePid") }
        if ($AppData) { $elevatedArgs += @('-AppData',$AppData) }
        if ($OutputRoot) { $elevatedArgs += @('-OutputRoot',$OutputRoot) }
        Start-Process -FilePath 'powershell.exe' -Verb RunAs -ArgumentList (($elevatedArgs | ForEach-Object { Quote-Argument $_ }) -join ' ') -Wait
        exit 0
    }
    $captureMutex=New-Object Threading.Mutex($false,'Local\AnthologyPlayerProfiler')
    try { $mutexOwned=$captureMutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $mutexOwned=$true }
    if(-not $mutexOwned){throw 'Другая копия профилировщика уже работает. Завершите её запись.'}
    if ($games.Count -eq 0) { throw 'Игра Anomaly не найдена. Сначала запустите игру обычным способом и загрузите место с фризами.' }
    if ($games.Count -gt 1) {
        $games | ForEach-Object { Write-Host ($_.ProcessId.ToString()+' — '+$_.ExecutablePath) }
        if ($NoPrompt) { throw 'Запущено несколько игр; укажите -GamePid.' }
        [int]$chosen = Read-Host 'Введите PID нужной игры из списка'
        $games = @($games | Where-Object ProcessId -EQ $chosen)
        if ($games.Count -ne 1) { throw 'Неверный PID игры.' }
    }
    $game = $games[0]; $GamePid = [int]$game.ProcessId
    $paths = Resolve-GameData $game $AppData
    if (-not $OutputRoot) { $OutputRoot = Join-Path $PSScriptRoot 'Reports' }
    $OutputRoot = [IO.Path]::GetFullPath($OutputRoot)
    $null = New-Item -ItemType Directory -Path $OutputRoot -Force
    if ((Get-FreeBytes $OutputRoot) -lt 3GB) { throw 'Для временной трассы и отчёта требуется хотя бы 3 ГБ свободного места на диске отчётов.' }
    Write-Host 'Профилировщик фризов Anthology' -ForegroundColor Cyan
    Write-Host ('Игра: '+$game.ExecutablePath)
    Write-Host ('Данные игры: '+$paths.appdata)
    Write-Host 'Загрузите проблемное место. Запись: четыре равных этапа.'
    Write-Host '1) Стойте без движения. 2) Медленно поворачивайте камеру.'
    Write-Host '3) Быстро поворачивайте камеру. 4) Повторите те же повороты.'
    Write-Host 'Каждый этап отмечается звуком. F10 — отметить фриз. Ctrl+C здесь — завершить запись.'
    Write-Host 'Игра, моды и сохранения не меняются. Отчёт сохраняется только на вашем ПК.'
    if (-not $NoPrompt) { $null = Read-Host 'Нажмите Enter, когда сцена загружена' }
} catch {
    Write-Host $_.Exception.Message -ForegroundColor Red
    if (-not $NoPrompt) { $null = Read-Host 'Enter — закрыть' }
    exit 1
}

Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class AnthologyCaptureNative {
 [StructLayout(LayoutKind.Sequential)] public struct Point { public int X,Y; }
 [StructLayout(LayoutKind.Sequential)] public struct Msg { public IntPtr Hwnd; public uint Message; public UIntPtr WParam; public IntPtr LParam; public uint Time; public Point Pt; public uint Private; }
 [StructLayout(LayoutKind.Sequential)] public struct Io { public ulong ReadOps,WriteOps,OtherOps,ReadBytes,WriteBytes,OtherBytes; }
 [StructLayout(LayoutKind.Sequential)] public struct Memory { public uint Length,Load; public ulong TotalPhys,AvailPhys,TotalPageFile,AvailPageFile,TotalVirtual,AvailVirtual,AvailExtendedVirtual; }
 [DllImport("user32.dll")] public static extern bool RegisterHotKey(IntPtr h,int id,uint modifiers,uint key);
 [DllImport("user32.dll")] public static extern bool UnregisterHotKey(IntPtr h,int id);
 [DllImport("user32.dll")] public static extern bool PeekMessage(out Msg msg,IntPtr h,uint min,uint max,uint flags);
 [DllImport("user32.dll")] static extern IntPtr GetForegroundWindow();
 [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr hwnd,out uint pid);
 [DllImport("kernel32.dll")] public static extern bool GetProcessIoCounters(IntPtr h,out Io io);
 [DllImport("kernel32.dll")] public static extern bool GlobalMemoryStatusEx(ref Memory memory);
 public static uint ForegroundPid() { uint id; GetWindowThreadProcessId(GetForegroundWindow(),out id); return id; }
}
'@

$script:InstanceName = 'Anthology_' + [Guid]::NewGuid().ToString('N')
$folder = Join-Path $OutputRoot ((Get-Date -Format 'yyyyMMdd-HHmmss')+'-'+$script:InstanceName.Substring(10,8))
$null = New-Item -ItemType Directory -Path $folder
$temp = Join-Path $folder 'wpr-temp'; $null = New-Item -ItemType Directory -Path $temp
$sessionPath = Join-Path $folder 'session.json'
$sampleFile = Join-Path $folder 'samples.csv'
$state = [ordered]@{schema_version=1; collector_version='1.0.0'; pid=$GamePid; executable=$game.ExecutablePath;
    exe_sha256=(Get-FileHash -LiteralPath $game.ExecutablePath -Algorithm SHA256).Hash;
    exe_version=[Diagnostics.FileVersionInfo]::GetVersionInfo($game.ExecutablePath).FileVersion;
    paths=$paths; seconds_requested=$Seconds; lead_in_seconds=$LeadInSeconds; qpc_frequency=[Diagnostics.Stopwatch]::Frequency;
    start_utc=$null; qpc_start=$null; markers=@(); trace_saved=$false; completed=$false; warnings=@();
    wpr_instance=$script:InstanceName; log_start_bytes=0; capture_reason='not_started'; max_trace_mb=$MaxTraceMB;
    recorder_smoke_test=[bool]$RecorderSmokeTest}
$log = Get-ChildItem -LiteralPath $paths.log_directory -Filter 'xray*.log' -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTimeUtc -Descending | Select-Object -First 1
if ($log) { $state.log_start_bytes=$log.Length; $state.log_start_mtime_utc=$log.LastWriteTimeUtc.ToString('o') }
$state.log_available_at_start = [bool]$log
$beforeConfigHash = if (Test-Path -LiteralPath $paths.user_config) { (Get-FileHash -LiteralPath $paths.user_config -Algorithm SHA256).Hash } else { $null }
$wprStarted=$false; $hotkey=$false; $present=$null; $guardian=$null; $writer=$null; $failure=$null
$ctrlWasInput=$false
Save-Json $state $sessionPath

function Add-CaptureMarker([string]$Label) {
    $qpc = [Diagnostics.Stopwatch]::GetTimestamp()
    $elapsed = ($qpc - $state.qpc_start) / [double]$state.qpc_frequency
    $r = Wpr-Own @('-marker',$Label)
    $state.markers += @{label=$Label; qpc=$qpc; elapsed_seconds=$elapsed; utc=[DateTime]::UtcNow.ToString('o'); wpr_exit=$r.code}
}
function Write-ResourceSample([long]$Qpc, [double]$Elapsed) {
    $gp.Refresh()
    $io=New-Object AnthologyCaptureNative+Io; $ioOk=[AnthologyCaptureNative]::GetProcessIoCounters($gp.Handle,[ref]$io)
    $memory=New-Object AnthologyCaptureNative+Memory; $memory.Length=[Runtime.InteropServices.Marshal]::SizeOf($memory)
    $memOk=[AnthologyCaptureNative]::GlobalMemoryStatusEx([ref]$memory)
    $dt=($Qpc-$sampleState.qpc)/[double]$state.qpc_frequency; $cpuTime=$gp.TotalProcessorTime.TotalSeconds
    if($dt -le 0){return}
    $values=@($Elapsed,$Qpc,[AnthologyCaptureNative]::ForegroundPid(),
        (100*($cpuTime-$sampleState.cpu)/$dt/[Environment]::ProcessorCount),($gp.WorkingSet64/1MB),($gp.PrivateMemorySize64/1MB),
        $(if($ioOk){([double]$io.ReadBytes-$sampleState.io.ReadBytes)/$dt}else{[double]::NaN}),
        $(if($ioOk){([double]$io.WriteBytes-$sampleState.io.WriteBytes)/$dt}else{[double]::NaN}),
        $(if($memOk){$memory.AvailPhys/1MB}else{[double]::NaN}))
    $writer.WriteLine(($values | ForEach-Object {[Convert]::ToString($_,[Globalization.CultureInfo]::InvariantCulture)}) -join ',')
    $sampleState.cpu=$cpuTime; $sampleState.qpc=$Qpc; if($ioOk){$sampleState.io=$io}
}
try {
    $os=Get-CimInstance Win32_OperatingSystem
    $cpu=@(Get-CimInstance Win32_Processor | Select-Object Name,NumberOfCores,NumberOfLogicalProcessors,MaxClockSpeed)
    $gpu=@(Get-CimInstance Win32_VideoController | Select-Object Name,DriverVersion,DriverDate,VideoModeDescription)
    Save-Json @{os=$os.Caption; os_version=$os.Version; os_build=$os.BuildNumber; cpu=$cpu; gpu=$gpu;
        total_ram_mb=[math]::Round($os.TotalVisibleMemorySize/1024); logical_cpu_count=[Environment]::ProcessorCount;
        power_plan=(Run-Tool 'powercfg.exe' @('/getactivescheme')).text} (Join-Path $folder 'system.json')
    if ($beforeConfigHash) {
        $config=[Text.Encoding]::GetEncoding(1251).GetString([IO.File]::ReadAllBytes($paths.user_config))
        [IO.File]::WriteAllText((Join-Path $folder 'user.ltx'), (Redact-Text $config), $script:Utf8)
    }
    if($log){
        try{$state.startup_context=Save-StartupContext $log.FullName (Join-Path $folder 'startup_context.log')}
        catch{$state.warnings+=('Optional startup context unavailable: '+$_.Exception.Message)}
    }
    $r=Wpr-Own @('-start',((Join-Path $PSScriptRoot 'Camera.wprp')+'!Camera'),'-filemode','-recordtempto',$temp)
    [IO.File]::WriteAllText((Join-Path $folder 'wpr-start.txt'),$r.text,$script:Utf8)
    if ($r.code -ne 0) { throw ('Не удалось начать WPR, код '+$r.code+'. Чужая запись не остановлена. '+$r.text) }
    $wprStarted=$true
    $pm=Join-Path $PSScriptRoot 'tools\PresentMon.exe'
    if (Test-Path -LiteralPath $pm) {
        $pmArgs=@('--process_id',"$GamePid",'--output_file',(Join-Path $folder 'frames.csv'),'--session_name',$script:InstanceName,
            '--qpc_time','--timed',"$($Seconds+$LeadInSeconds+2)",'--terminate_after_timed','--terminate_on_proc_exit','--no_console_stats','--no_track_input')
        $present=Start-Process -FilePath $pm -ArgumentList (($pmArgs | ForEach-Object {Quote-Argument $_}) -join ' ') -PassThru -WindowStyle Hidden -RedirectStandardOutput (Join-Path $folder 'presentmon-stdout.txt') -RedirectStandardError (Join-Path $folder 'presentmon-stderr.txt')
        $state.presentmon_pid=$present.Id
    } else { $state.warnings += 'PresentMon missing: per-frame CSV unavailable; ETL still recorded.' }
    $guardArgs=@('-NoLogo','-NoProfile','-ExecutionPolicy','Bypass','-File',(Join-Path $PSScriptRoot 'Capture.ps1'),'-Watchdog','-WatchdogFolder',$folder,'-Instance',$script:InstanceName,'-OwnerPid',"$PID",'-Seconds',"$Seconds",'-LeadInSeconds',"$LeadInSeconds")
    if ($present) { $guardArgs += @('-PresentMonPid',"$($present.Id)") }
    $guardian=Start-Process -FilePath 'powershell.exe' -ArgumentList (($guardArgs | ForEach-Object {Quote-Argument $_}) -join ' ') -WindowStyle Hidden -PassThru
    $hotkey=[AnthologyCaptureNative]::RegisterHotKey([IntPtr]::Zero,47522,0x4000,0x79)
    if (-not $hotkey) { $state.warnings += 'F10 unavailable: another application owns this hotkey.'; Write-Host 'F10 занят другим приложением. Этапы всё равно будут записаны.' }
    try { $ctrlWasInput=[Console]::TreatControlCAsInput; [Console]::TreatControlCAsInput=$true } catch {}
    Write-Host ('Переключитесь в игру. Начало через '+$LeadInSeconds+' секунд.')
    if ($LeadInSeconds) { Start-Sleep -Seconds $LeadInSeconds }
    $state.start_utc=[DateTime]::UtcNow.ToString('o'); $state.qpc_start=[Diagnostics.Stopwatch]::GetTimestamp()
    $state.capture_reason='duration'; Save-Json $state $sessionPath
    $writer=New-Object IO.StreamWriter($sampleFile,$false,$script:Utf8)
    $writer.WriteLine('elapsed_seconds,qpc,foreground_pid,process_cpu_percent,working_set_mb,private_mb,read_bytes_per_sec,write_bytes_per_sec,available_ram_mb')
    $writer.AutoFlush=$true
    $gp=Get-Process -Id $GamePid
    $previousCpu=$gp.TotalProcessorTime.TotalSeconds; $previousQpc=[Diagnostics.Stopwatch]::GetTimestamp()
    $previousIo=New-Object AnthologyCaptureNative+Io; [void][AnthologyCaptureNative]::GetProcessIoCounters($gp.Handle,[ref]$previousIo)
    $sampleState=@{cpu=$previousCpu;qpc=$previousQpc;io=$previousIo}
    $phase=-1; $lastSample=-1.0
    while ($true) {
        $qpc=[Diagnostics.Stopwatch]::GetTimestamp(); $elapsed=($qpc-$state.qpc_start)/[double]$state.qpc_frequency
        if ($elapsed -ge $Seconds) { break }
        if ($gp.HasExited) { $state.capture_reason='game_exit'; break }
        $nextPhase=[Math]::Min(3,[int][Math]::Floor($elapsed/($Seconds/4.0)))
        if ($phase -ne $nextPhase) {
            $phase=$nextPhase; Add-CaptureMarker @('StandStill','SlowTurn','FastTurn','RepeatTurn')[$phase]
            Write-Host @('Этап 1: стойте без движения.','Этап 2: медленные повороты.','Этап 3: быстрые повороты.','Этап 4: повторите те же повороты.')[$phase]
            try { [Console]::Beep(600+($phase*150),180) } catch {}
        }
        $msg=New-Object AnthologyCaptureNative+Msg
        while ([AnthologyCaptureNative]::PeekMessage([ref]$msg,[IntPtr]::Zero,0,0,1)) {
            if ($msg.Message -eq 0x312 -and $msg.WParam.ToUInt64() -eq 47522) { Add-CaptureMarker 'UserFreeze' }
        }
        try {
            if ([Console]::KeyAvailable) {
                $key=[Console]::ReadKey($true)
                if ($key.Key -eq [ConsoleKey]::C -and ($key.Modifiers -band [ConsoleModifiers]::Control)) { $state.capture_reason='user_stop'; break }
            }
        } catch {}
        if ($elapsed-$lastSample -ge 1) {
            $lastSample=$elapsed; Write-ResourceSample $qpc $elapsed
            $traceBytes=(Get-ChildItem -LiteralPath $temp -File -Recurse | Measure-Object Length -Sum).Sum
            if ($traceBytes -gt ($MaxTraceMB*1MB) -or (Get-FreeBytes $OutputRoot) -lt 2GB) { $state.capture_reason='disk_budget'; break }
        }
        Start-Sleep -Milliseconds 100
    }
    Add-CaptureMarker 'CaptureEnd'
} catch {
    $failure=$_.Exception.Message; $state.capture_reason='collector_error'; $state.warnings += $failure
    Write-Host $failure -ForegroundColor Red
} finally {
    if($writer -and $gp -and -not $gp.HasExited){
        try {
            $lastQpc=[Diagnostics.Stopwatch]::GetTimestamp()
            Write-ResourceSample $lastQpc (($lastQpc-$state.qpc_start)/[double]$state.qpc_frequency)
        } catch { $state.warnings += 'Final resource sample unavailable.' }
    }
    if($writer){$writer.Dispose()}
    if($hotkey){[void][AnthologyCaptureNative]::UnregisterHotKey([IntPtr]::Zero,47522)}
    try{[Console]::TreatControlCAsInput=$ctrlWasInput}catch{}
    $state.capture_end_utc=[DateTime]::UtcNow.ToString('o'); $state.qpc_end=[Diagnostics.Stopwatch]::GetTimestamp()
    if($wprStarted){
        Write-Host 'Сохраняю трассу. Не закрывайте окно; это может занять минуту.'
        $status=Wpr-Own @('-status','collectors','-details')
        [IO.File]::WriteAllText((Join-Path $folder 'collectors-before-stop.txt'),$status.text,$script:Utf8)
        $stop=Wpr-Own @('-stop',(Join-Path $folder 'camera.etl'),'Anthology camera rotation stutters','-skipPdbGen','-compress')
        [IO.File]::WriteAllText((Join-Path $folder 'wpr-stop.txt'),$stop.text,$script:Utf8)
        $state.wpr_stop_exit=$stop.code
        $trace=Get-Item -LiteralPath (Join-Path $folder 'camera.etl') -ErrorAction SilentlyContinue
        $state.trace_saved=($stop.code -eq 0 -and $null -ne $trace -and $trace.Length -gt 0)
        if(-not $state.trace_saved){$null=Wpr-Own @('-cancel');$state.warnings+='WPR save failed; own named recording was cancelled.'}
        $wprStarted=$false
    }
    if($present){
        Stop-OwnPresentMon $present.Id $script:InstanceName
        $present.Refresh(); if($present.HasExited){$state.presentmon_exit=$present.ExitCode}
        $frames=Get-Item -LiteralPath (Join-Path $folder 'frames.csv') -ErrorAction SilentlyContinue
        $state.frames_csv_available=($null -ne $frames -and $frames.Length -gt 0 -and @(Get-Content -LiteralPath $frames.FullName -TotalCount 2).Count -gt 1)
        if(-not $state.frames_csv_available){$state.warnings+='PresentMon did not produce frames.csv.'}
    }
    [IO.File]::WriteAllText((Join-Path $folder 'capture-complete.flag'),'done',$script:Utf8)
    try {
        if($log){$state.log_export=Save-LogTail $log.FullName $state.log_start_bytes (Join-Path $folder 'xray_capture.log')}
        if($beforeConfigHash -and (Test-Path -LiteralPath $paths.user_config)){
            $state.user_ltx_same_at_end=((Get-FileHash -LiteralPath $paths.user_config -Algorithm SHA256).Hash -eq $beforeConfigHash)
        }
    } catch { $state.warnings += ('Optional log/config export failed: '+$_.Exception.Message) }
    $state.completed=($null -eq $failure -and $state.trace_saved)
    Save-Json $state $sessionPath
}

try {
    $analyzer=Join-Path $PSScriptRoot 'Analyze.ps1'
    if(Test-Path -LiteralPath $analyzer){ & $analyzer -SessionDir $folder }
    # WPR temporary files are never included in the upload archive.
    $zipPath=Write-ReportArchive $folder
    # Only the owned scratch directory, and only after successful stop + ZIP.
    if($state.trace_saved -and (Test-Path -LiteralPath $temp)){
        $scratch=[IO.Path]::GetFullPath($temp)
        $expected=[IO.Path]::GetFullPath((Join-Path $folder 'wpr-temp'))
        $sessionPrefix=[IO.Path]::GetFullPath($folder).TrimEnd('\')+'\'
        if($scratch -ne $expected -or -not $scratch.StartsWith($sessionPrefix,[StringComparison]::OrdinalIgnoreCase)){
            throw 'Unexpected scratch path; cleanup refused.'
        }
        Remove-Item -LiteralPath $scratch -Recurse -Force
    }
    Write-Host ('Отчёт: '+$zipPath) -ForegroundColor Green
    Write-Host 'Пришлите этот ZIP вместе с описанием места, действий и режима игры (одиночная/хост/клиент).'
    if(-not $state.trace_saved){Write-Host 'Трасса не сохранена. ZIP содержит диагностику ошибки записи.' -ForegroundColor Yellow}
} catch { Write-Host ('Упаковка не завершена: '+$_.Exception.Message+'. Данные сохранены в '+$folder) -ForegroundColor Red; $failure=$_.Exception.Message }
if($mutexOwned){$captureMutex.ReleaseMutex()};if($captureMutex){$captureMutex.Dispose()}
if(-not $NoPrompt){$null=Read-Host 'Enter — закрыть'}
if($failure -or -not $state.trace_saved){exit 1}
exit 0

$ErrorActionPreference='Stop'
$root=Split-Path -Parent $PSScriptRoot
$source=Join-Path $root 'payload\Capture.ps1'
$tokens=$null;$errors=$null
$ast=[Management.Automation.Language.Parser]::ParseFile($source,[ref]$tokens,[ref]$errors)
if($errors.Count){throw ($errors | Out-String)}
$checks=0
function Check($Condition,[string]$Message){if(-not $Condition){throw $Message};$script:checks++}
foreach($name in @('Quote-Argument','Resolve-GameData','Redact-Text','Save-LogTail','Save-StartupContext','Write-ResourceSample','Save-Json','Write-ReportArchive')){
    $fn=$ast.Find({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $name},$true)
    Check ($null -ne $fn) ('Missing helper '+$name)
    Invoke-Expression $fn.Extent.Text
}
$native=$ast.Find({param($n) $n -is [Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Add-Type' -and $n.Extent.Text.Contains('public static class AnthologyCaptureNative')},$true)
Invoke-Expression $native.Extent.Text
$script:Utf8=New-Object Text.UTF8Encoding($false)
Check ((Quote-Argument 'C:\space here\') -eq '"C:\space here\\"') 'Trailing backslash argv quoting'
Check ((Quote-Argument 'a"b') -eq '"a\"b"') 'Quote escaping'
$safe=Redact-Text "password=secret`nIP=192.168.1.20:5445`n[frame] dt=120`ncommand line: -secret x"
Check (-not $safe.Contains('secret')) 'Password/command line redaction'
Check (-not $safe.Contains('192.168.1.20')) 'IP redaction'
Check ($safe.Contains('[frame] dt=120')) 'Performance markers preserved'
$fixture=Join-Path $PSScriptRoot 'collector fixture'
$null=New-Item -ItemType Directory -Path (Join-Path $fixture 'bin') -Force
$fs=@'
$logs$ = true | false | $app_data_root$ | logs\
$app_data_root$ = true | false | $other$ | profile\
$other$ = true | false | $fs_root$ | alternate\
'@
[IO.File]::WriteAllText((Join-Path $fixture 'fsgame custom.ltx'),$fs,$script:Utf8)
$game=[pscustomobject]@{ExecutablePath=(Join-Path $fixture 'bin\AnomalyDX11AVX.exe');CommandLine='"AnomalyDX11AVX.exe" -fsltx "fsgame custom.ltx" -ltx alternate.ltx -password SECRET'}
$data=Resolve-GameData $game ''
Check ($data.appdata.TrimEnd('\') -eq (Join-Path $fixture 'alternate\profile')) 'Chained aliases'
Check ($data.log_directory.TrimEnd('\') -eq (Join-Path $fixture 'alternate\profile\logs')) 'Logs alias'
Check ($data.user_config -eq (Join-Path $fixture 'alternate\profile\alternate.ltx')) 'Custom -ltx'
Check (-not ($data | ConvertTo-Json).Contains('SECRET')) 'Command line excluded'
$explicit=Resolve-GameData $game (Join-Path $fixture 'overwrite')
Check ($explicit.log_directory -eq (Join-Path $fixture 'overwrite\logs')) 'Explicit MO2 appdata'
[IO.File]::WriteAllText((Join-Path $fixture 'fsgame custom.ltx'),'$app_data_root$ = true|false|$loop$' + "`n" + '$loop$ = true|false|$app_data_root$',$script:Utf8)
$cycle=Resolve-GameData $game ''
Check ($cycle.resolution -eq 'fallback-appdata') 'Cyclic aliases bounded'
$log=Join-Path $fixture 'xray.log';$tail=Join-Path $fixture 'tail.log'
[IO.File]::WriteAllText($log,"old`nnew 10.0.0.1`n",[Text.Encoding]::GetEncoding(1251))
$export=Save-LogTail $log 4 $tail
Check ($export.start_byte -eq 4 -and -not $export.rotated_or_truncated) 'Log byte offset'
Check (([IO.File]::ReadAllText($tail)).Trim() -eq 'new <IP>') 'Only new sanitized log exported'
$export=Save-LogTail $log 100 $tail
Check ($export.rotated_or_truncated -and $export.start_byte -eq 0) 'Log truncation handled'
$missing=Save-LogTail (Join-Path $fixture 'missing.log') 0 $tail
Check (-not $missing.available) 'Missing log is optional'
$startup=Join-Path $fixture 'startup_context.log'
$startupText="Engine version 1.5.3`nLoaded db/configs/scripts_anthology.xdb0`n[addon] loaded v2.1`n[render-stall] old=9000`n[render-gpu/profile] old=10000`n[script-profiler] old=8000`npassword=secret`nIP=10.0.0.1`n"
[IO.File]::WriteAllText($log,$startupText,[Text.Encoding]::GetEncoding(1251))
$context=Save-StartupContext $log $startup
$exportedContext=[IO.File]::ReadAllText($startup)
Check ($context.available -and $context.excluded_performance_lines -eq 3) 'Prior stall/profile lines excluded from startup snapshot'
Check (-not $exportedContext.Contains('old=') -and -not $exportedContext.Contains('secret') -and -not $exportedContext.Contains('10.0.0.1')) 'Startup snapshot is sanitized'
Check ($exportedContext.Contains('[addon] loaded v2.1') -and $exportedContext.Contains('scripts_anthology.xdb0')) 'Addon version and XDB context retained'
Check ($exportedContext.Contains('NOT CAPTURE-TIME PERFORMANCE EVIDENCE')) 'Startup context cannot masquerade as capture evidence'
[IO.File]::WriteAllText($log,($startupText+('x'*262144)+"`nOUTSIDE_LIMIT`n"),[Text.Encoding]::GetEncoding(1251))
$bounded=Save-StartupContext $log $startup
Check ($bounded.bytes_read -eq 256KB -and $bounded.truncated) 'Startup read bounded to 256 KiB'
Check (-not ([IO.File]::ReadAllText($startup)).Contains('OUTSIDE_LIMIT')) 'No log beyond startup read limit'
$missingContext=Save-StartupContext (Join-Path $fixture 'missing.log') $startup
Check (-not $missingContext.available) 'Missing startup context is optional'
$gp=Get-Process -Id $PID
$state=@{qpc_frequency=[Diagnostics.Stopwatch]::Frequency}
$io=New-Object AnthologyCaptureNative+Io
Check ([AnthologyCaptureNative]::GetProcessIoCounters($gp.Handle,[ref]$io)) 'Live IO counters'
$qpc=[Diagnostics.Stopwatch]::GetTimestamp()
$sampleState=@{qpc=$qpc;cpu=$gp.TotalProcessorTime.TotalSeconds;io=$io}
$samples=Join-Path $fixture 'samples.csv'
$writer=New-Object IO.StreamWriter($samples,$false,$script:Utf8)
try{
    Start-Sleep -Milliseconds 30
    Write-ResourceSample ([Diagnostics.Stopwatch]::GetTimestamp()) 0.03
    Start-Sleep -Milliseconds 30
    Write-ResourceSample ([Diagnostics.Stopwatch]::GetTimestamp()) 0.06
}finally{$writer.Dispose()}
$lines=[IO.File]::ReadAllLines($samples)
Check ($lines.Count -eq 2) 'Resource samples write twice'
Check ($lines[0].Split(',').Count -eq 9) 'Analyzer schema has nine columns'
Check ([double]::Parse($lines[0].Split(',')[8],[Globalization.CultureInfo]::InvariantCulture) -gt 0) 'Available RAM measured'
$zipFixture=Join-Path $fixture ('zip-'+[Guid]::NewGuid().ToString('N'))
$null=New-Item -ItemType Directory -Path (Join-Path $zipFixture 'wpr-temp') -Force
Save-Json @{completed=$true} (Join-Path $zipFixture 'session.json')
[IO.File]::WriteAllBytes((Join-Path $zipFixture 'camera.etl'),[byte[]]@(0,255,1,2,128,7))
[IO.File]::WriteAllText((Join-Path $zipFixture 'capture-complete.flag'),'done')
[IO.File]::WriteAllText((Join-Path $zipFixture 'wpr-temp\scratch.etl'),'exclude')
$packed=Write-ReportArchive $zipFixture
Check (Test-Path -LiteralPath $packed) 'Report ZIP written'
$z=[IO.Compression.ZipFile]::OpenRead($packed)
try{
    Check ($z.Entries.Count -eq 2) 'Only report files included'
    Check ($z.GetEntry('camera.etl').Length -eq 6) 'Binary ETL retained'
    $reader=New-Object IO.StreamReader($z.GetEntry('session.json').Open())
    try{$packedState=$reader.ReadToEnd() | ConvertFrom-Json}finally{$reader.Dispose()}
    Check ($packedState.packaging_complete -and $packedState.package_path -eq $packed) 'ZIP metadata complete'
}finally{$z.Dispose()}
$beforeHash=(Get-FileHash -LiteralPath $packed -Algorithm SHA256).Hash
$refused=$false
try{Write-ReportArchive $zipFixture}catch{$refused=$true}
Check $refused 'Existing ZIP is not overwritten'
Check ((Get-FileHash -LiteralPath $packed -Algorithm SHA256).Hash -eq $beforeHash) 'Existing report retained byte for byte'
Check (Test-Path -LiteralPath (Join-Path $zipFixture 'packaging-error.txt')) 'Packaging errors are preserved'
Write-Output ('PASS '+$checks+' collector checks (no ETW started).')

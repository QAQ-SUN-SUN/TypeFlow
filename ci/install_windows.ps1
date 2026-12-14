[CmdletBinding()]
param(
    [switch]$Uninstall,
    [string]$Python = (Join-Path $env:LOCALAPPDATA 'Programs\Python\Python312\python.exe')
)

$ErrorActionPreference = 'Stop'
$name = 'TypeFlowReleaseTags'
$root = Join-Path $env:LOCALAPPDATA 'TypeFlowRelease'
$worker = Join-Path $root 'ci\watch_tags.py'
$task = Get-ScheduledTask -TaskName $name -TaskPath '\' -ErrorAction SilentlyContinue
if ($task -and $task.Actions.Arguments -notcontains ('"{0}" --scheduled' -f $worker)) {
    throw 'A different task already uses this name.'
}
if ($task -and $task.State -eq 'Running') { throw 'Wait for the current poll to finish.' }
if ($Uninstall) {
    if ($task) { Unregister-ScheduledTask -TaskName $name -TaskPath '\' -Confirm:$false }
    return
}

if (!(Test-Path -LiteralPath $Python)) { $Python = (Get-Command python.exe).Source }
$pythonw = Join-Path (Split-Path -Parent $Python) 'pythonw.exe'
if (!(Test-Path -LiteralPath $pythonw)) { throw 'Specify -Python with a full CPython installation.' }
& $Python -c "import sys; sys.exit(sys.version_info < (3, 9))"
if ($LASTEXITCODE -ne 0) { throw 'Requires Python 3.9 or later.' }
foreach ($exe in 'git.exe','gh.exe') { Get-Command $exe | Out-Null }
$canPush = & gh.exe api repos/QAQ-SUN-SUN/TypeFlow --jq '.permissions.push'
if ($LASTEXITCODE -ne 0 -or $canPush -ne 'true') { throw 'GitHub write access required.' }
$config = Join-Path (Split-Path -Parent $PSScriptRoot) 'build\ci-settings.json'
$copyConfig = $false
if (!(Get-Command gcloud.cmd -ErrorAction SilentlyContinue)) {
    Write-Warning 'Cloud SDK missing. Windows can publish, server builds will wait for gcloud.cmd.'
}
if (Test-Path -LiteralPath $config) {
    try {
        $settings = Get-Content -LiteralPath $config -Raw -Encoding UTF8 | ConvertFrom-Json
        $copyConfig = $settings.project -and $settings.bucket -cmatch '^gs://[a-z0-9.-]+$'
    } catch { Write-Warning 'Cannot read CI settings.' }
}
if (!$copyConfig) {
    Write-Warning 'No valid CI settings to copy. Keeping installed settings. Server builds require explicit GCP project and bucket.'
}

New-Item -ItemType Directory -Force -Path "$root\ci","$root\build" | Out-Null
if (!(Test-Path -LiteralPath "$root\.git")) {
    & git.exe init -q $root
    if ($LASTEXITCODE -ne 0) { throw 'Cannot initialize build repository.' }
}
foreach ($file in 'watch_tags.py','windows_queue.py','cloud_check.py','cloudbuild.yaml','release.py') {
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot $file) -Destination "$root\ci" -Force
}
if ($copyConfig) { Copy-Item -LiteralPath $config -Destination "$root\build" -Force }
& $Python -X utf8 $worker --init
if ($LASTEXITCODE -ne 0) { throw 'Cannot initialize remote tag baseline.' }

$user = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
$principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Limited
$action = New-ScheduledTaskAction -Execute $pythonw -Argument ('"{0}" --scheduled' -f $worker) -WorkingDirectory $root
$login = New-ScheduledTaskTrigger -AtLogOn -User $user
$timer = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(5) -RepetitionInterval (New-TimeSpan -Minutes 5)
$options = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Hours 2)
Register-ScheduledTask -TaskName $name -TaskPath '\' -Principal $principal -Trigger @($login,$timer) -Action $action -Settings $options -Description 'Publish Windows and server releases independently from TypeFlow tags' -Force | Out-Null
Write-Output "Installed $name. Log: $root\build\tag-worker.log"

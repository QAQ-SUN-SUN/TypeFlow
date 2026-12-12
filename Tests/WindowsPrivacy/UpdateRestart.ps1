# Run in Windows PowerShell. Only exercises temporary, non-TypeFlow test programs.
$ErrorActionPreference = 'Stop'
$base = Join-Path ([IO.Path]::GetTempPath()) ("TypeFlow " + [char]0x6d4b + " ' " + [guid]::NewGuid())
$null = New-Item -ItemType Directory -Path $base
try {
    $helper = (Resolve-Path "$PSScriptRoot\..\..\windows\scripts\apply_quiet_update.ps1").Path
    $probe = Join-Path $base 'probe.exe'
    Add-Type -OutputAssembly $probe -OutputType ConsoleApplication -TypeDefinition @'
using System;
using System.IO;
class RestartProbe {
    public static void Main(string[] args) {
        if (args.Length == 1 && args[0] == "--old") {
            System.Threading.Thread.Sleep(3500);
            return;
        }
        File.AppendAllText(Path.Combine(AppDomain.CurrentDomain.BaseDirectory, "starts"),
            Path.GetFileName(Environment.GetCommandLineArgs()[0]) + ":" + string.Join(",", args) + "\n");
    }
}
'@
    foreach ($mode in 'interactive', 'quiet', 'bad-hash', 'failed-launch') {
        $dir = (New-Item -ItemType Directory -Path (Join-Path $base $mode)).FullName
        $work = (New-Item -ItemType Directory -Path (Join-Path $dir 'stage')).FullName
        $target = Join-Path $dir 'TypeFlow.exe'
        $staged = Join-Path $work 'TypeFlow.exe'
        $script = Join-Path $work 'apply.ps1'
        $marker = Join-Path $dir 'starts'
        Copy-Item -LiteralPath $helper -Destination $script
        Copy-Item -LiteralPath $probe -Destination $target
        Copy-Item -LiteralPath $probe -Destination $staged
        if ($mode -eq 'failed-launch') { [IO.File]::WriteAllText($staged, 'invalid') }
        else { [IO.File]::AppendAllText($staged, 'new') }
        $old = (Get-FileHash -LiteralPath $target).Hash
        $new = (Get-FileHash -LiteralPath $staged).Hash
        if ($mode -eq 'bad-hash') { [IO.File]::AppendAllText($staged, 'changed') }
        $parentId = 2147483647
        if ($mode -eq 'interactive') {
            $parent = Start-Process -FilePath $target -ArgumentList '--old' -WindowStyle Hidden -PassThru
            $parentId = $parent.Id
        }
        $arguments = @('-NoProfile','-NonInteractive','-ExecutionPolicy','RemoteSigned','-File', $script,
            $parentId, $target, $old, $new)
        if ($mode -ne 'quiet') { $arguments += '-Restart' }
        # Windows PowerShell converts redirected native stderr to error records.
        # The negative cases intentionally write diagnostics and exit nonzero.
        try {
            $ErrorActionPreference = 'Continue'
            $output = & "$PSHOME\powershell.exe" @arguments 2>&1
            $success = $LASTEXITCODE -eq 0
        } finally { $ErrorActionPreference = 'Stop' }
        if ($mode -eq 'interactive' -and !$parent.HasExited) { throw 'Worker did not wait for the parent' }
        $valid = $mode -in 'interactive','quiet'
        if ($success -ne $valid) { throw "$mode unexpected exit: $output" }
        $expected = if ($valid) { $new } else { $old }
        if ((Get-FileHash -LiteralPath $target).Hash -ne $expected) { throw "$mode wrong target" }
        if ($valid -and (Get-FileHash -LiteralPath "$target.bak").Hash -ne $old) { throw 'Backup mismatch' }
        if ($mode -ne 'quiet') {
            for ($i = 0; $i -lt 60 -and !(Test-Path -LiteralPath $marker); $i++) { Start-Sleep -Milliseconds 100 }
            if ([IO.File]::ReadAllText($marker) -ne ("TypeFlow.exe:--startup" + [char]10)) { throw "$mode restart failed" }
        } elseif (Test-Path -LiteralPath $marker) { throw 'Quiet exit relaunched app' }
        Write-Host "$mode OK"
    }
} finally {
    $resolved = [IO.Path]::GetFullPath($base)
    if ([IO.Path]::GetDirectoryName($resolved) -eq [IO.Path]::GetTempPath().TrimEnd('\') -and
        [IO.Path]::GetFileName($resolved).StartsWith('TypeFlow ')) {
        Remove-Item -LiteralPath $resolved -Recurse -Force
    }
}

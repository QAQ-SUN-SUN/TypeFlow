# Run after windows/scripts/build_tsf.ps1. Never load or register a DLL.
$ErrorActionPreference = 'Stop'
$archive = Join-Path $PSScriptRoot '..\..\windows\tsf\dist\TypeFlow-Windows-TSF-x64.zip'
$root = Join-Path ([IO.Path]::GetTempPath()) "TypeFlow TSF $([guid]::NewGuid())"
$package = Join-Path $root 'package'
$install = Join-Path $root 'installed'
$dll = Join-Path $package 'TypeFlowTSF.dll'
$native = Join-Path $install 'TypeFlowTSF.dll'
$wow = Join-Path $install 'x86\TypeFlowTSF.dll'
$views = @{}
$events = [Collections.Generic.List[string]]::new()
$fail = ''

function Check($Result, $Message) { if (!$Result) { throw $Message } }
function Expect-Failure([scriptblock]$Action, $Pattern) {
    try { & $Action }
    catch { if ("$_" -match $Pattern) { return }; throw }
    throw "Expected failure: $Pattern"
}
try {
    Expand-Archive -LiteralPath $archive -DestinationPath $package
    . "$package\tsf_common.ps1"
    function Get-TsfRegistration($Arch) { $views[$Arch] }
    function Test-TsfProfile { return [bool]$views.x64 }
    function Grant-TsfAccess($Item) { Check ($Item.Target.StartsWith($install)) 'Unsafe path' }
    function Start-Process($FilePath, $ArgumentList, $WindowStyle, [switch]$Wait, [switch]$PassThru) {
        Check ($Wait -and $PassThru) 'Must wait for regsvr32'
        if ($FilePath -eq "$env:SystemRoot\System32\regsvr32.exe") { $a = 'x64'; $path = $native }
        elseif ($FilePath -eq "$env:SystemRoot\SysWOW64\regsvr32.exe") { $a = 'x86'; $path = $wow }
        else { throw "Unexpected process $FilePath" }
        Check ($ArgumentList.EndsWith(' "' + $path + '"') -and [IO.File]::Exists($path)) 'Wrong DLL'
        $op = if ($ArgumentList -like '/s /u *') { "remove-$a" } else { "add-$a" }
        $events.Add($op)
        if ($script:fail -eq "cancel-$a") { $script:fail = ''; throw [OperationCanceledException]::new('cancelled') }
        if ($op.StartsWith('remove')) { $views.Remove($a) } else { $views[$a] = $path }
        if ($script:fail -eq $op) { $script:fail = ''; return @{ ExitCode = 5 } }
        return @{ ExitCode = 0 }
    }

    $fail = 'add-x64'
    Expect-Failure { Invoke-TsfChange $install $dll } 'regsvr32'
    Check (!$views.Count -and !(Test-Path $native) -and !(Test-Path $wow)) 'Partial first install'
    $legacy = Join-Path $root 'legacy.dll'
    Copy-Item -LiteralPath $dll -Destination $legacy
    Invoke-TsfChange $install $legacy
    Check ($views.Count -eq 1 -and !$views.x86) 'Expected legacy x64-only install'
    $events.Clear()
    $fail = 'add-x86'
    Expect-Failure { Invoke-TsfChange $install $dll } 'regsvr32'
    Check (($events -join ',') -eq 'add-x86,remove-x86' -and $views.x64 -and !(Test-Path $wow)) 'Native profile affected'

    $events.Clear()
    Invoke-TsfChange $install $dll
    Check (($events -join ',') -eq 'add-x86,add-x64') 'Wrong registration order'
    [IO.File]::AppendAllText($wow, 'old-x86')
    [IO.File]::AppendAllText($native, 'old-x64')
    $old = (Get-FileHash $wow,$native).Hash -join ','
    $events.Clear()
    $fail = 'add-x64'
    Expect-Failure { Invoke-TsfChange $install $dll } 'regsvr32'
    Check ((($events -join ',') -notmatch 'remove') -and $views.Count -eq 2) 'Repair removed existing profile'
    Check (((Get-FileHash $wow,$native).Hash -join ',') -eq $old) 'Repair did not restore both DLLs'
    $fail = 'cancel-x64'
    Expect-Failure { Invoke-TsfChange $install $dll } 'cancelled'
    Check (((Get-FileHash $wow,$native).Hash -join ',') -eq $old -and $views.Count -eq 2) 'Cancellation rollback failed'
    $guard = [IO.File]::Open((Join-Path $install '.tsf.lock'), 'OpenOrCreate', 'ReadWrite', 'None')
    try { Expect-Failure { Invoke-TsfChange $install $dll } 'FileStream|ctor|new|\.tsf\.lock' }
    finally { $guard.Dispose() }

    $busy = [IO.File]::OpenRead($native)
    try { Expect-Failure { Invoke-TsfChange $install $dll } 'Move' }
    finally { $busy.Dispose() }
    Check (((Get-FileHash $wow,$native).Hash -join ',') -eq $old) 'Lock rollback failed'
    $loaded = [IO.File]::Open($wow, 'Open', 'Read', 'Read,Delete')
    try { Invoke-TsfChange $install $dll }
    finally { $loaded.Dispose() }
    Check ((Get-FileHash $wow).Hash -eq (Get-FileHash "$package\x86\TypeFlowTSF.dll").Hash) 'Hot swap failed'
    $fail = 'remove-x64'
    Expect-Failure { Invoke-TsfChange $install -Uninstall } 'regsvr32'
    Check ($views.Count -eq 2 -and (Test-Path $wow) -and (Test-Path $native)) 'Uninstall rollback failed'

    $events.Clear()
    [IO.File]::AppendAllText("$package\x86\TypeFlowTSF.dll", 'tampered')
    Expect-Failure { Invoke-TsfChange $install $dll } 'hash'
    Copy-Item $dll "$package\x86\TypeFlowTSF.dll" -Force
    Expect-Failure { Invoke-TsfChange $install $dll } 'x86 PE'
    Check (!$events.Count) 'Invalid package triggered registration'
    Invoke-TsfChange $install -Uninstall
    Check (!$views.Count -and !(Test-Path $native) -and !(Test-Path $wow)) 'Uninstall failed'
    Write-Host 'TSF package, legacy, repair, locks, rollback and uninstall passed.'
} finally {
    if ((Split-Path $root -Parent) -eq [IO.Path]::GetTempPath().TrimEnd('\') -and (Test-Path $root)) {
        Remove-Item -LiteralPath $root -Recurse -Force
    }
}

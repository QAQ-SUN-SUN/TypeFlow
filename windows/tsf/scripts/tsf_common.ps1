# Shared by both package entry points. Keep compatible with Windows PowerShell 5.1.
function Get-TsfInstallDirectory {
    if (![Environment]::Is64BitProcess) { throw 'Run in 64-bit PowerShell on x64 Windows.' }
    $principal = [Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())
    if (!$principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        throw 'Run PowerShell as Administrator.'
    }
    Join-Path ([Environment]::GetFolderPath('ProgramFiles')) 'TypeFlow'
}

function Assert-TsfDll($Path, $Arch) {
    $reader = [IO.BinaryReader]::new([IO.File]::OpenRead($Path))
    try {
        if ($reader.ReadUInt16() -ne 0x5a4d) { throw "Invalid DOS header: $Path" }
        $reader.BaseStream.Position = 0x3c
        $reader.BaseStream.Position = $reader.ReadUInt32()
        $machine = if ($Arch -eq 'x86') { 0x14c } else { 0x8664 }
        if ($reader.ReadUInt32() -ne 0x4550 -or $reader.ReadUInt16() -ne $machine) {
            throw "Expected a $Arch PE file: $Path"
        }
    } finally { $reader.Dispose() }
}

function Invoke-TsfRegistration($Item, [switch]$Remove) {
    $system = if ($Item.Arch -eq 'x86') { 'SysWOW64' } else { 'System32' }
    $options = if ($Remove) { '/s /u' } else { '/s' }
    # regsvr32 is a GUI application. Always wait and inspect its actual exit code.
    $process = Start-Process -FilePath "$env:SystemRoot\$system\regsvr32.exe" -WindowStyle Hidden -Wait -PassThru -ArgumentList (
        $options + ' "' + $Item.Target + '"')
    if ($process.ExitCode -ne 0) { throw "$system regsvr32 $options failed ($($process.ExitCode)): $($Item.Target)" }
}

function Grant-TsfAccess($Item) {
    # AppContainers need RX on both the directory and the DLL.
    & "$env:SystemRoot\System32\icacls.exe" $Item.Directory /grant '*S-1-15-2-1:(OI)(CI)(RX)' /Q
    if ($LASTEXITCODE) { throw "icacls failed: $($Item.Directory)" }
    & "$env:SystemRoot\System32\icacls.exe" $Item.Target /grant '*S-1-15-2-1:(RX)' /Q
    if ($LASTEXITCODE) { throw "icacls failed: $($Item.Target)" }
}

function Get-TsfRegistration($Arch) {
    $view = if ($Arch -eq 'x86') { 'Registry32' } else { 'Registry64' }
    $root = [Microsoft.Win32.RegistryKey]::OpenBaseKey('LocalMachine', $view)
    $key = $root.OpenSubKey('Software\Classes\CLSID\{9F5B2C8E-7D41-4A1E-B8C3-6E1F2A9D4B01}\InprocServer32')
    try { if ($key) { $key.GetValue('') } }
    finally { if ($key) { $key.Dispose() }; $root.Dispose() }
}

function Test-TsfProfile {
    Test-Path -LiteralPath 'HKLM:\SOFTWARE\Microsoft\CTF\TIP\{9F5B2C8E-7D41-4A1E-B8C3-6E1F2A9D4B01}'
}

function Remove-TsfBackups($Directory) {
    Get-ChildItem -LiteralPath $Directory -Filter 'TypeFlowTSF.dll.old.*' -File -ErrorAction SilentlyContinue |
        ForEach-Object {
            try { [IO.File]::Delete($_.FullName) }
            catch { Write-Warning "Still in use. Close the application and retry cleanup: $($_.FullName)" }
        }
}

function Invoke-TsfChange($InstallDir, $DllPath, [switch]$Uninstall) {
    $name = 'TypeFlowTSF.dll'
    $sources = @{}
    $hashes = @{}
    if (!$Uninstall) {
        $sources.x64 = (Resolve-Path -LiteralPath $DllPath).Path
        $package = Split-Path -Parent $sources.x64
        $x86 = Join-Path $package "x86\$name"
        $manifest = Join-Path $package 'tsf-hashes.json'
        if (Test-Path -LiteralPath $manifest) {
            $expected = Get-Content -LiteralPath $manifest -Raw | ConvertFrom-Json
            if (!$expected.x64 -or !$expected.x86) { throw 'Incomplete TSF hash manifest.' }
            $sources.x86 = $x86
        } elseif (Test-Path -LiteralPath $x86) {
            throw 'Incomplete dual-architecture package: missing tsf-hashes.json.'
        } else {
            # Legacy x64-only builds leave any existing WOW64 install untouched.
            $expected = $null
        }
        foreach ($arch in $sources.Keys) {
            Assert-TsfDll $sources[$arch] $arch
            $hashes[$arch] = (Get-FileHash -LiteralPath $sources[$arch] -Algorithm SHA256).Hash
            if ($expected -and $hashes[$arch] -ne $expected.$arch) { throw "Invalid $arch DLL hash." }
        }
    }

    [IO.Directory]::CreateDirectory($InstallDir) | Out-Null
    $lock = [IO.FileStream]::new((Join-Path $InstallDir '.tsf.lock'), 'OpenOrCreate', 'ReadWrite', 'None', 1, 'DeleteOnClose')
    $items = @()
    $committed = $false
    try {
        $hadProfile = Test-TsfProfile
        # Preflight both views, then rotate files before calling either registrar.
        # The native registrar changes shared state, so it always runs last.
        foreach ($arch in 'x86','x64') {
            if (!$Uninstall -and !$sources[$arch]) { continue }
            $dir = if ($arch -eq 'x86') { Join-Path $InstallDir 'x86' } else { $InstallDir }
            $target = Join-Path $dir $name
            $registered = Get-TsfRegistration $arch
            if ($registered -and $registered -ne $target) { throw "Another $arch install is registered: $registered" }
            $exists = [IO.File]::Exists($target)
            if ($Uninstall -and !$exists) {
                if ($registered) { throw "Repair before uninstall: missing $target" }
                continue
            }
            $items += @{
                Arch = $arch; Directory = $dir; Target = $target; Exists = $exists
                Registered = $registered; Backup = "$target.old.$([guid]::NewGuid())"
                CopyStarted = $false; Attempted = $false
            }
        }
        if (!$Uninstall) {
            foreach ($item in $items) {
                [IO.Directory]::CreateDirectory($item.Directory) | Out-Null
                $source = $sources[$item.Arch]
                if ($source -ne $item.Target) {
                    if ($item.Exists) { [IO.File]::Move($item.Target, $item.Backup) }
                    $item.CopyStarted = $true
                    [IO.File]::Copy($source, $item.Target)
                }
                if ((Get-FileHash -LiteralPath $item.Target -Algorithm SHA256).Hash -ne $hashes[$item.Arch]) {
                    throw "Installed DLL hash mismatch: $($item.Target)"
                }
                Grant-TsfAccess $item
            }
        }
        foreach ($item in $items) {
            $item.Attempted = $true
            Invoke-TsfRegistration $item -Remove:$Uninstall
        }
        if ($Uninstall) {
            foreach ($item in $items) {
                [IO.File]::Move($item.Target, $item.Backup)
            }
        }
        $committed = $true
        foreach ($dir in $InstallDir,(Join-Path $InstallDir 'x86')) { Remove-TsfBackups $dir }
    } finally {
        if (!$committed) {
            foreach ($item in $items) {
                # Never /u an existing native install. Its profile is shared.
                $preserveProfile = $item.Arch -eq 'x64' -and ($hadProfile -or $item.Exists)
                if (!$Uninstall -and $item.Attempted -and !$item.Registered -and !$preserveProfile) {
                    try { Invoke-TsfRegistration $item -Remove }
                    catch { Write-Warning "Rollback unregister failed: $_" }
                }
                try {
                    if ($item.CopyStarted -and [IO.File]::Exists($item.Target)) {
                        $discard = "$($item.Target).old.$([guid]::NewGuid())"
                        [IO.File]::Move($item.Target, $discard)
                        try { [IO.File]::Delete($discard) } catch { Write-Warning "Still in use: $discard" }
                    }
                    if ([IO.File]::Exists($item.Backup)) { [IO.File]::Move($item.Backup, $item.Target) }
                    # An in-place upgrade keeps the same COM path. Do not run
                    # legacy registrars that can delete the TIP on failure.
                    if ($Uninstall -and $item.Attempted -and $item.Registered -and $item.Exists) {
                        Invoke-TsfRegistration $item
                    }
                } catch { Write-Warning "Rollback failed for $($item.Target). Check $($item.Backup): $_" }
            }
        }
        $lock.Dispose()
    }
}

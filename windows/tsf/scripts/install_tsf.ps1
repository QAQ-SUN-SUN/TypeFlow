[CmdletBinding()]
param(
    [Parameter(Mandatory = $false)]
    [string]$DllPath
)

$ErrorActionPreference = "Stop"

function Test-IsAdministrator {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Remove-OldBackupDlls {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Directory
    )

    if (-not (Test-Path -LiteralPath $Directory)) {
        return
    }

    $backups = Get-ChildItem -LiteralPath $Directory -Filter "TypeFlowTSF.dll.old.*" -File -ErrorAction SilentlyContinue
    foreach ($backup in $backups) {
        try {
            Remove-Item -LiteralPath $backup.FullName -Force -ErrorAction Stop
            Write-Host "Cleaned up old DLL backup: $($backup.Name)"
        } catch {
            Write-Host "Skipping locked backup (still loaded by a process): $($backup.Name)"
        }
    }
}

if (-not (Test-IsAdministrator)) {
    Write-Error "Please run this script from an elevated (Administrator) PowerShell prompt."
    exit 1
}

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
if ([string]::IsNullOrWhiteSpace($DllPath)) {
    $candidates = @(
        (Join-Path $scriptDir "TypeFlowTSF.dll"),
        (Join-Path (Split-Path -Parent $scriptDir) "build\Release\TypeFlowTSF.dll"),
        (Join-Path (Split-Path -Parent $scriptDir) "TypeFlowTSF.dll")
    )
    foreach ($candidate in $candidates) {
        if (Test-Path -LiteralPath $candidate) {
            $DllPath = $candidate
            break
        }
    }
}

if ([string]::IsNullOrWhiteSpace($DllPath) -or -not (Test-Path -LiteralPath $DllPath)) {
    Write-Error "TypeFlowTSF.dll not found. Pass -DllPath <path-to-TypeFlowTSF.dll> or place the DLL next to this script."
    exit 1
}

$sourceDll = (Resolve-Path -LiteralPath $DllPath).Path
$installDir = Join-Path $env:ProgramFiles "TypeFlow"
$targetDll = Join-Path $installDir "TypeFlowTSF.dll"

if (-not (Test-Path -LiteralPath $installDir)) {
    New-Item -ItemType Directory -Path $installDir -Force | Out-Null
}

# Clean up any previously rotated .old.* DLLs that are no longer held by active processes.
Remove-OldBackupDlls -Directory $installDir

$isSamePath = [string]::Equals($sourceDll, $targetDll, [StringComparison]::OrdinalIgnoreCase)
$hotSwapped = $false

if (-not $isSamePath) {
    if (Test-Path -LiteralPath $targetDll) {
        try {
            Write-Host "Copying $sourceDll -> $targetDll"
            Copy-Item -LiteralPath $sourceDll -Destination $targetDll -Force -ErrorAction Stop
        } catch {
            # Active processes (e.g. Explorer/Edge/Notepad) hold a file lock on the loaded DLL.
            # On Windows, a locked DLL can be renamed in-place so the new binary can take its path.
            $timestamp = Get-Date -Format "yyyyMMddHHmmssfff"
            $backupName = "TypeFlowTSF.dll.old.$timestamp"
            $backupPath = Join-Path $installDir $backupName
            Write-Warning "Target DLL is locked by active processes. Hot-swapping via rename to $backupName..."
            Move-Item -LiteralPath $targetDll -Destination $backupPath -Force -ErrorAction Stop
            Copy-Item -LiteralPath $sourceDll -Destination $targetDll -Force -ErrorAction Stop
            $hotSwapped = $true
        }
    } else {
        Write-Host "Copying $sourceDll -> $targetDll"
        Copy-Item -LiteralPath $sourceDll -Destination $targetDll -Force -ErrorAction Stop
    }
}

# Grant ALL APPLICATION PACKAGES (S-1-15-2-1) Read & Execute permission so UWP,
# Edge, and Windows 11 Notepad can load the TSF COM DLL inside AppContainer.
Write-Host "Granting ALL APPLICATION PACKAGES (RX) permissions via icacls..."
& icacls.exe $installDir /grant "*S-1-15-2-1:(OI)(CI)(RX)" /Q
if ($LASTEXITCODE -ne 0) {
    Write-Error "icacls failed on $installDir with exit code $LASTEXITCODE."
    exit $LASTEXITCODE
}

& icacls.exe $targetDll /grant "*S-1-15-2-1:(RX)" /Q
if ($LASTEXITCODE -ne 0) {
    Write-Error "icacls failed on $targetDll with exit code $LASTEXITCODE."
    exit $LASTEXITCODE
}

Write-Host "Registering TypeFlow TSF text service..."
& regsvr32.exe /s $targetDll
if ($LASTEXITCODE -ne 0) {
    Write-Error "regsvr32 failed with exit code $LASTEXITCODE."
    exit $LASTEXITCODE
}

if ($hotSwapped) {
    Write-Host "TypeFlow TSF hot-swapped and registered successfully! Newly opened apps will load the updated DLL immediately; existing apps will switch after restart or re-activation." -ForegroundColor Green
} else {
    Write-Host "TypeFlow TSF installed successfully! Press Win + Space to switch to TypeFlow." -ForegroundColor Green
}

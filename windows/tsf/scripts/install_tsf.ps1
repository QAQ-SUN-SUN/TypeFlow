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

# Best-effort cleanup of stale hot-replaced DLL backups from earlier upgrades.
Get-ChildItem -LiteralPath $installDir -Filter "TypeFlowTSF.dll.old.*" -ErrorAction SilentlyContinue | ForEach-Object {
    Remove-Item -LiteralPath $_.FullName -Force -ErrorAction SilentlyContinue
}

if (Test-Path -LiteralPath $targetDll) {
    Write-Host "Unregistering existing TypeFlowTSF.dll..."
    & regsvr32.exe /u /s $targetDll
}

Write-Host "Copying $sourceDll -> $targetDll"
try {
    Copy-Item -LiteralPath $sourceDll -Destination $targetDll -Force
} catch {
    # Windows allows renaming a loaded DLL even when processes hold a file lock on it.
    $backupName = "TypeFlowTSF.dll.old.$(Get-Date -Format 'yyyyMMddHHmmss')"
    $backupPath = Join-Path $installDir $backupName
    Write-Host "Existing DLL is loaded by active apps; hot-replacing via rename -> $backupName" -ForegroundColor Yellow
    Move-Item -LiteralPath $targetDll -Destination $backupPath -Force
    Copy-Item -LiteralPath $sourceDll -Destination $targetDll -Force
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

Write-Host "TypeFlow TSF installed successfully! Press Win + Space to switch to TypeFlow." -ForegroundColor Green

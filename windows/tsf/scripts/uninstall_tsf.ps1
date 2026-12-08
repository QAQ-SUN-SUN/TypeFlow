[CmdletBinding()]
param()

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

$installDir = Join-Path $env:ProgramFiles "TypeFlow"
$targetDll = Join-Path $installDir "TypeFlowTSF.dll"

if (-not (Test-Path -LiteralPath $targetDll)) {
    Write-Host "TypeFlowTSF.dll is not installed at $targetDll."
    exit 0
}

Write-Host "Unregistering TypeFlow TSF text service..."
& regsvr32.exe /u /s $targetDll
if ($LASTEXITCODE -ne 0) {
    Write-Warning "regsvr32 /u returned exit code $LASTEXITCODE. Attempting file cleanup anyway."
}

try {
    Remove-Item -LiteralPath $targetDll -Force
    Write-Host "Removed $targetDll" -ForegroundColor Green
} catch {
    Write-Warning "Could not delete $targetDll right now (it may still be loaded by running applications). Sign out or reboot and delete it manually."
}

if ((Test-Path -LiteralPath $installDir) -and ((Get-ChildItem -LiteralPath $installDir -Force | Measure-Object).Count -eq 0)) {
    Remove-Item -LiteralPath $installDir -Force -ErrorAction SilentlyContinue
}

Write-Host "TypeFlow TSF uninstallation completed." -ForegroundColor Green

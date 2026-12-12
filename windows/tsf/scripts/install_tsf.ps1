[CmdletBinding()]
param([string]$DllPath)

$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\tsf_common.ps1"
$installDir = Get-TsfInstallDirectory
if (!$DllPath) {
    foreach ($relative in 'TypeFlowTSF.dll','..\build\Release\TypeFlowTSF.dll','..\TypeFlowTSF.dll') {
        $candidate = Join-Path $PSScriptRoot $relative
        if (Test-Path -LiteralPath $candidate -PathType Leaf) { $DllPath = $candidate; break }
    }
}
if (!$DllPath) { throw 'Extract the entire TSF package or specify -DllPath <x64 DLL>.' }

Invoke-TsfChange -InstallDir $installDir -DllPath $DllPath
Write-Host 'TypeFlow TSF installed. Reopen applications and press Win + Space to switch.' -ForegroundColor Green

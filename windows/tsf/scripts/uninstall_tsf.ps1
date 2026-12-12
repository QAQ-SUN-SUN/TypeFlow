[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\tsf_common.ps1"
$installDir = Get-TsfInstallDirectory
if (Test-Path -LiteralPath $installDir) {
    Invoke-TsfChange -InstallDir $installDir -Uninstall
}
Write-Host 'TypeFlow TSF uninstalled. Reopen applications to unload old DLLs.' -ForegroundColor Green

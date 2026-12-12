param([int]$ParentId, [string]$Target, [string]$OldHash, [string]$NewHash, [switch]$Restart)
$ErrorActionPreference = 'Stop'
$staged = Join-Path $PSScriptRoot 'TypeFlow.exe'
$backup = "$Target.bak"
function Start-TypeFlowTray {
    Start-Process -FilePath $Target -ArgumentList '--startup' -WorkingDirectory (Split-Path -LiteralPath $Target) -WindowStyle Hidden
}
try {
    $parent = Get-Process -Id $ParentId -ErrorAction SilentlyContinue
    if ($parent -and -not $parent.WaitForExit(60000)) { exit 2 }
    if ((Get-FileHash -LiteralPath $Target).Hash -ne $OldHash) { exit 3 }
    $replaced = $false
    try {
        if ((Get-FileHash -LiteralPath $staged).Hash -ne $NewHash) { throw 'Staged file changed' }
        [System.IO.File]::Replace($staged, $Target, $backup)
        $replaced = $true
        if ($Restart) { Start-TypeFlowTray }
    } catch {
        if ($replaced -and (Get-FileHash -LiteralPath $backup).Hash -eq $OldHash) {
            [System.IO.File]::Replace($backup, $Target, $staged)
        }
        if ($Restart -and (Get-FileHash -LiteralPath $Target).Hash -eq $OldHash) { Start-TypeFlowTray }
        throw
    }
} finally {
    Remove-Item -LiteralPath $staged -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $PSCommandPath -Force -ErrorAction SilentlyContinue
    [System.IO.Directory]::Delete($PSScriptRoot)
}

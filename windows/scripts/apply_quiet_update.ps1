param([int]$ParentId, [string]$Target, [string]$OldHash, [string]$NewHash)
$ErrorActionPreference = 'Stop'
$staged = Join-Path $PSScriptRoot 'TypeFlow.exe'
try {
    $parent = Get-Process -Id $ParentId -ErrorAction SilentlyContinue
    if ($parent -and -not $parent.WaitForExit(30000)) { return }
    if ((Get-FileHash -LiteralPath $staged).Hash -ne $NewHash) { return }
    if ((Get-FileHash -LiteralPath $Target).Hash -ne $OldHash) { return }
    [System.IO.File]::Replace($staged, $Target, "$Target.bak")
} finally {
    Remove-Item -LiteralPath $staged -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $PSCommandPath -Force -ErrorAction SilentlyContinue
    [System.IO.Directory]::Delete($PSScriptRoot)
}

param(
    [switch]$SelfContained = $true,
    [string]$ReleaseTag
)

$ErrorActionPreference = "Stop"
$RootDir = Split-Path -Parent $PSScriptRoot
$OutDir = Join-Path $RootDir "dist"

Write-Host "==> Building TypeFlow for Windows (win-x64)..." -ForegroundColor Cyan

$PublishArgs = @(
    "publish",
    (Join-Path $RootDir "TypeFlow.csproj"),
    "-c", "Release",
    "-r", "win-x64",
    "-o", $OutDir,
    "-p:PublishSingleFile=true",
    "-p:IncludeNativeLibrariesForSelfExtract=true"
)

if ($SelfContained) {
    $PublishArgs += @("--self-contained", "true")
} else {
    $PublishArgs += @("--self-contained", "false")
}

if ($ReleaseTag) {
    if ($ReleaseTag -notmatch '^v?(\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?)$') {
        throw "Invalid release tag: $ReleaseTag"
    }
    $PublishArgs += "-p:Version=$($Matches[1])"
}
& dotnet @PublishArgs
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

Write-Host ""
Write-Host "Done! Executable ready at: $(Join-Path $OutDir 'TypeFlow.exe')" -ForegroundColor Green

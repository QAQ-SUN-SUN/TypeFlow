param(
    [switch]$SelfContained = $true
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

& dotnet @PublishArgs

Write-Host ""
Write-Host "Done! Executable ready at: $(Join-Path $OutDir 'TypeFlow.exe')" -ForegroundColor Green

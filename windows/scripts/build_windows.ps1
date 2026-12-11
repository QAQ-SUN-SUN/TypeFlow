param(
    [switch]$SelfContained = $true,
    [string]$ReleaseTag,
    [string]$RimeRuntimeDir = $env:TYPEFLOW_RIME_RUNTIME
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

if ($RimeRuntimeDir) {
    $bundle = Join-Path $OutDir 'rime'
    $libraries = @(Get-ChildItem -LiteralPath $RimeRuntimeDir -Filter '*.dll' -File)
    if (-not ($libraries.Name -contains 'rime.dll' -or $libraries.Name -contains 'librime.dll')) {
        throw 'Expected an x64 rime.dll or librime.dll in RimeRuntimeDir'
    }
    $libraries | Copy-Item -Destination $bundle -Force
    Copy-Item -LiteralPath (Join-Path $RimeRuntimeDir 'data') -Destination $bundle -Recurse -Force
}
if (-not (Test-Path (Join-Path $OutDir 'rime/typeflow_pinyin.schema.yaml'))) { throw 'Missing TypeFlow Rime templates' }

Write-Host ""
Write-Host "Done! Executable ready at: $(Join-Path $OutDir 'TypeFlow.exe')" -ForegroundColor Green

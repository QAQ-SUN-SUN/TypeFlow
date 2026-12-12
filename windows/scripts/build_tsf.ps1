[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$tsf = Join-Path (Split-Path -Parent $PSScriptRoot) 'tsf'
. "$tsf\scripts\tsf_common.ps1"

$cmake = (Get-Command cmake.exe -ErrorAction SilentlyContinue).Source
if (!$cmake) {
    $vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
    $cmake = & $vswhere -latest -products * -find 'Common7\IDE\CommonExtensions\Microsoft\CMake\CMake\bin\cmake.exe'
}
if (!$cmake) { throw 'Install CMake and Visual Studio C++ x64/x86 build tools.' }

$files = [ordered]@{}
$hashes = [ordered]@{}
foreach ($platform in 'x64','Win32') {
    $build = Join-Path $tsf "build\$platform"
    & $cmake -S $tsf -B $build -A $platform
    if ($LASTEXITCODE) { throw "CMake configure failed: $platform" }
    & $cmake --build $build --config Release --target TypeFlowTSF
    if ($LASTEXITCODE) { throw "CMake build failed: $platform" }
    $dll = Join-Path $build 'Release\TypeFlowTSF.dll'
    $arch = if ($platform -eq 'Win32') { 'x86' } else { 'x64' }
    Assert-TsfDll $dll $arch
    $hashes[$arch] = (Get-FileHash -LiteralPath $dll -Algorithm SHA256).Hash.ToLowerInvariant()
    $entry = if ($arch -eq 'x86') { 'x86/TypeFlowTSF.dll' } else { 'TypeFlowTSF.dll' }
    $files[$entry] = $dll
}
foreach ($script in 'install_tsf.ps1','uninstall_tsf.ps1','tsf_common.ps1') {
    $files[$script] = Join-Path $tsf "scripts\$script"
}
$dist = Join-Path $tsf 'dist'
[IO.Directory]::CreateDirectory($dist) | Out-Null
$files['tsf-hashes.json'] = Join-Path $dist 'tsf-hashes.json'
$hashes | ConvertTo-Json | Set-Content -LiteralPath $files['tsf-hashes.json'] -Encoding Ascii

# Explicit ZIP names keep '/' on Windows PowerShell too. Never include stale dist files.
Add-Type -AssemblyName System.IO.Compression,System.IO.Compression.FileSystem
$output = Join-Path $dist 'TypeFlow-Windows-TSF-x64.zip'
$stream = [IO.File]::Create($output)
try {
    $zip = [IO.Compression.ZipArchive]::new($stream, 'Create')
    try {
        foreach ($file in $files.GetEnumerator()) {
            [IO.Compression.ZipFileExtensions]::CreateEntryFromFile($zip, $file.Value, $file.Key) | Out-Null
        }
    } finally { $zip.Dispose() }
} finally { $stream.Dispose() }
Get-FileHash -LiteralPath $output -Algorithm SHA256

# Windows 跨架构选词回归

在仓库根目录用 PowerShell 执行。需要 Visual Studio 2022 的 x86、x64 C++ 工具链、CMake、.NET 8 和可信的 x64 Rime 运行库。示例复用本机 TypeFlow 的 Rime DLL，测试使用临时词库。

```powershell
$ErrorActionPreference = 'Stop'
$clients = foreach ($arch in 'Win32', 'x64') {
    $build = Join-Path $PWD "dist/command-$arch"
    cmake -S Tests/WindowsPrivacy/CommandBridge -B $build -G 'Visual Studio 17 2022' -A $arch | Out-Host
    if ($LASTEXITCODE) { throw "Configure failed ($arch)" }
    cmake --build $build --config Release | Out-Host
    if ($LASTEXITCODE) { throw "Build failed ($arch)" }
    (Resolve-Path "$build/Release/TypeFlowCommandTest.exe").Path
}
$env:TYPEFLOW_TEST_COMMAND_CLIENTS = $clients -join ';'
$env:TYPEFLOW_TEST_RIME_DLL = (Resolve-Path "$env:LOCALAPPDATA/TypeFlow/rime/rime.dll").Path
$env:TYPEFLOW_TEST_IDLE = '1'
dotnet run --project Tests/WindowsPrivacy -c Release
```

确认日志中 32 位和 64 位客户端各有 window、event 两项成功结果。测试程序用独立命名管道分别验证真实消息窗口和模拟通知投递失败，覆盖事件唤醒、页序高位不同、重复请求和实际 Rime 选词。无需注册 DLL，不访问游戏或正在编辑的文本。仍需在真实的普通窗口和提权窗口分别确认鼠标交互。

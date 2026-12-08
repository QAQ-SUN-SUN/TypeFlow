# TypeFlow Windows TSF 独立系统输入法

`windows/tsf/` 实现了基于 Windows Text Services Framework (TSF) 的原生 C++20 COM DLL（`TypeFlowTSF.dll`），让 TypeFlow 作为独立系统输入法出现在 Windows `Win + Space` 语言栏中，并在宿主文档上下文中**原生原地替换**拼音文本（无需剪贴板、无需模拟退格），同时兼容 UWP、Edge、新版记事本等现代应用。

## 核心特性

- **系统输入法集成**：注册为 `zh-CN` (`0x0804`) 键盘输入法，支持 `Win + Space` 随时切入/切出；切回其他输入法时自动 `Deactivate` 让出所有按键。
- **直通盲打 + 原地替换**：平时普通按键直接放行，内部维护光标前输入缓冲；按下单键 **`Caps Lock`** 或 **`Alt + Enter`** 触发主机流式转换，通过 `ITfEditSession` 原生替换光标前拼音。
- **保留大小写切换**：`Shift + Caps Lock` 放行给系统，不影响正常大小写切换。
- **一键还原**：转换后按 **`Esc`** 可通过 `ITfEditSession` 原地还原为原始拼音。
- **与 `TypeFlow.exe` 共享配置**：自动读取 `%APPDATA%\TypeFlow\config.json`（`HostUrl`、`AccessToken`、`SelectedProfileId`、`ProtectedTerms`、`SuppressTrailingPeriod`、`AddCjkSpacing`）；若配置文件不存在，默认回退至 `http://127.0.0.1:8765`。

## 编译方式

### 方式一：直接下载 GitHub Actions 产物

在仓库的 GitHub Actions 页面下载 `TypeFlow-Windows-TSF-x64` 产物压缩包，内含编译好的 `TypeFlowTSF.dll` 与安装/卸载脚本。

### 方式二：本地 CMake + Visual Studio (MSVC x64) 编译

环境要求：
- Visual Studio 2022（安装「使用 C++ 的桌面开发」工作负载）
- CMake 3.20+

```powershell
cd windows/tsf
cmake -S . -B build -G "Visual Studio 17 2022" -A x64
cmake --build build --config Release
# 编译产物位于 windows\tsf\build\Release\TypeFlowTSF.dll
```

## 安装与卸载

> **注意**：注册 TSF COM DLL 需要管理员权限。

### 安装

以**管理员身份**打开 PowerShell，运行：

```powershell
# 如果 TypeFlowTSF.dll 与脚本在同一目录，或位于 windows\tsf\build\Release\
.\install_tsf.ps1

# 或显式指定 DLL 路径
.\install_tsf.ps1 -DllPath .\build\Release\TypeFlowTSF.dll
```

安装脚本会自动完成：
1. 将 `TypeFlowTSF.dll` 复制到 `C:\Program Files\TypeFlow\TypeFlowTSF.dll`；
2. 使用 `icacls` 赋予 `ALL APPLICATION PACKAGES` (`*S-1-15-2-1`) 读取与执行 `(RX)` 权限（确保 UWP / Edge / 新版记事本可加载）；
3. 调用 `regsvr32 /s` 注册 COM CLSID、TSF Profile 与系统能力类别。

### 启用与使用

1. 确保主机端已启动 `python3 server/typeflow_server.py`（若使用非默认地址或访问令牌，可先用 `TypeFlow.exe` 图形界面保存配置到 `%APPDATA%\TypeFlow\config.json`）。
2. 按 **`Win + Space`** 切换到 **TypeFlow** 输入法。
3. 直接盲打拼音（支持退格修正），按 **`Caps Lock`** 或 **`Alt + Enter`** 即可原地替换为中文；按 **`Esc`** 还原原始拼音；按 **`Shift + Caps Lock`** 正常切换大小写。

### 卸载

以**管理员身份**打开 PowerShell，运行：

```powershell
.\uninstall_tsf.ps1
```

如果个别已打开的应用仍持有 DLL 句柄导致无法立即删除文件，注销或重启 Windows 后再手动删除 `C:\Program Files\TypeFlow\TypeFlowTSF.dll` 即可。

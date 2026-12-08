# TypeFlow Windows TSF 独立系统输入法（薄壳架构）

`windows/tsf/` 实现了基于 Windows Text Services Framework (TSF) 的原生 C++20 COM DLL（`TypeFlowTSF.dll`），采用**「薄壳 TSF + 守护进程保险丝 + 异步 Named Pipe IPC」**架构，让 TypeFlow 作为独立系统输入法出现在 Windows `Win + Space` 语言栏中，并在宿主文档上下文中**零阻塞原生原地替换**文本（无需剪贴板、无需 `SendInput`），兼容 UWP、Edge、新版记事本等现代应用。

## 架构设计

```text
用户按键 ──► [TSF 薄壳 TypeFlowTSF.dll]
                 ├─ 保险丝检测 WaitNamedPipeW(\\.\pipe\TypeFlow_TSF_IPC, 0)
                 │    └─ 守护进程离线 ──► 100% 纯直通 (*pfEaten = FALSE)，绝不锁死键盘
                 ├─ 普通按键微秒级记录到预光标缓冲区并原样直通
                 ├─ 后台异步同步焦点与隐藏消息窗口 HWND (TypeFlowTsfMsgWnd)
                 └─ 收到 WM_TYPEFLOW_TRIGGER (或 Alt+Enter)
                      └─ 后台工作线程通过 Named Pipe 请求 TypeFlow.exe 转换
                           └─ PostMessageW(WM_TYPEFLOW_APPLY_RESULT) 回到 STA 线程
                                └─ 校验 seq 与焦点后执行 ITfEditSession 原地替换
```

### 核心特性

- **零阻塞 UI 线程**：TSF 按键回调内无任何同步网络调用或阻塞等待，严禁调用 `SendInput`，彻底杜绝键盘卡死。
- **内置守护进程保险丝**：每次按键回调先通过非阻塞 `WaitNamedPipeW(L"\\\\.\\pipe\\TypeFlow_TSF_IPC", 0)` 检测 `TypeFlow.exe` 是否在线；一旦守护进程未启动或异常退出，TSF 立即退化为 100% 纯直通放行。
- **无灯闪烁的 Caps Lock 协作**：TSF 不在内部拦截 `VK_CAPITAL`，由 `TypeFlow.exe` 守护进程的 `WH_KEYBOARD_LL` 在内核翻转大小写状态之前无痛吞掉 `Caps Lock`，并通过 `PostMessageW(msgHwnd, WM_TYPEFLOW_TRIGGER, actionCode, 0)` 异步通知 TSF 触发转换（`0 = convert`、`1 = polish`、`2 = translate`）。
- **Alt + Enter 与 Esc 撤销**：保留 `Alt + Enter` 直接触发转换与 `Esc` 原地撤销上次替换的轻量拦截；支持 `ITfEditSession`（`TF_ES_ASYNCDONTCARE | TF_ES_READWRITE`）原地替换。
- **热替换安装**：`install_tsf.ps1` 支持在旧版 DLL 被活跃进程占锁时自动重命名为 `TypeFlowTSF.dll.old.<timestamp>` 并部署新版，同时清理历史可删除的 `.old.*` 文件。

## Named Pipe IPC 协议

TSF 与 `TypeFlow.exe` 之间通过 `\\.\pipe\TypeFlow_TSF_IPC` 使用单行 UTF-8 JSON（`\n` 结尾）通信：

- **焦点同步（单向，后台短超时发送）**：
  ```json
  {"type":"focus","active":true,"hwnd":123456,"msgHwnd":789012,"pid":4321}
  ```
- **文本转换（后台工作线程请求，默认 8 秒超时）**：
  - 请求：
    ```json
    {"type":"transform","action":"convert","text":"nihao","hwnd":123456}
    ```
  - 响应：
    ```json
    {"ok":true,"text":"你好"}
    ```

## 编译方式

### 方式一：直接下载 GitHub Actions 产物

在仓库的 GitHub Actions 页面下载 `TypeFlow-Windows-TSF-x64` 产物压缩包，内含编译好的 `TypeFlowTSF.dll` 与安装/卸载脚本。

### 方式二：本地 CMake + Visual Studio (MSVC x64) 编译

环境要求：
- Visual Studio 2022 / VS 2022 Build Tools（安装「使用 C++ 的桌面开发」工作负载）
- CMake 3.20+

```powershell
cd windows/tsf
cmake -S . -B build -G "Visual Studio 17 2022" -A x64
cmake --build build --config Release
# 编译产物位于 windows\tsf\build\Release\TypeFlowTSF.dll
```

## 安装与卸载

> **注意**：注册 TSF COM DLL 需要管理员权限。

### 安装与热替换升级

以**管理员身份**打开 PowerShell，运行：

```powershell
# 如果 TypeFlowTSF.dll 与脚本在同一目录，或位于 windows\tsf\build\Release\
.\install_tsf.ps1

# 或显式指定 DLL 路径
.\install_tsf.ps1 -DllPath .\build\Release\TypeFlowTSF.dll
```

安装脚本会自动完成：
1. 清理历史可删除的 `TypeFlowTSF.dll.old.*` 备份文件；
2. 将 `TypeFlowTSF.dll` 复制到 `C:\Program Files\TypeFlow\TypeFlowTSF.dll`（若旧版 DLL 正被活跃进程占用，自动重命名为 `TypeFlowTSF.dll.old.<timestamp>` 完成热替换）；
3. 使用 `icacls` 赋予 `ALL APPLICATION PACKAGES` (`*S-1-15-2-1`) 读取与执行 `(RX)` 权限（确保 UWP / Edge / 新版记事本可加载）；
4. 调用 `regsvr32 /s` 注册 COM CLSID、TSF Profile 与系统能力类别。

### 启用与使用

1. 启动主机服务（如 `python3 server/typeflow_server.py`）以及 Windows 守护进程 `TypeFlow.exe`。
2. 按 **`Win + Space`** 切换到 **TypeFlow** 输入法。
3. 直接盲打拼音（支持退格修正），按 **`Caps Lock`**（由守护进程异步触发）或 **`Alt + Enter`** 即可无阻塞原地替换；按 **`Esc`** 还原原始输入。若关闭 `TypeFlow.exe`，TSF 会自动触发保险丝退化为纯直通键盘，不影响任何正常输入。

### 卸载

以**管理员身份**打开 PowerShell，运行：

```powershell
.\uninstall_tsf.ps1
```

如果个别已打开的应用仍持有 DLL 句柄导致无法立即删除文件，注销或重启 Windows 后再手动删除 `C:\Program Files\TypeFlow\TypeFlowTSF.dll` 即可。

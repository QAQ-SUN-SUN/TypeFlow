using Microsoft.Win32.SafeHandles;
using System.Runtime.InteropServices;

namespace TypeFlow.Core;

internal enum TargetArchitecture { Unknown, X86, X64, Arm32, Arm64 }
internal enum CompatibilitySignal
{
    Foreground, Focus, Recovered, ModeQuery, ModePosted, ModePostFailed,
    LocalRequest, EngineResponse, Negotiating, DesktopRequested, DesktopSuppressed, FallbackCommand
}

// No text, request data or process/window identifiers leave the collector.
internal readonly record struct CompatibilitySnapshot(
    bool HasTarget, bool HasTsf, TargetArchitecture Architecture, bool Focus, bool Recovered, bool ModeQuery,
    bool? LocalMode, bool? EngineReady, bool LocalRequest, bool EngineResponse,
    CompatibilitySignal? Candidate, bool ModePostFailed, bool FallbackCommand)
{
    internal string Describe()
    {
        if (!HasTarget) return "未观测到外部窗口。请切到目标应用，选择 TypeFlow 并在空白输入框中试用。";
        const string unknown = "未观测";
        var architecture = Architecture switch
        {
            TargetArchitecture.X86 => "x86", TargetArchitecture.X64 => "x64",
            TargetArchitecture.Arm32 => "ARM32", TargetArchitecture.Arm64 => "ARM64",
            _ => "未知"
        };
        var focus = Recovered ? "本地请求恢复" : Focus ? "已收到通知" : unknown;
        var mode = LocalMode switch { true => "本地", false => "非本地", null => unknown };
        var engine = EngineReady switch { true => "就绪", false => "未就绪", null => unknown };
        var candidate = Candidate switch
        {
            CompatibilitySignal.Negotiating => "已提供 TSF 候选，绘制归属未定",
            CompatibilitySignal.DesktopRequested => "已请求桌面浮窗",
            CompatibilitySignal.DesktopSuppressed => "桌面浮窗受抑制，宿主绘制未确认",
            _ => unknown
        };
        return $"{(HasTsf ? "最近的外部 TSF 会话" : "仅观测到外部窗口")}\n" +
               $"目标架构  {architecture}　·　TSF 焦点  {focus}　·　模式查询  {(ModeQuery ? "已收到" : unknown)}\n" +
               $"托盘模式  {mode}　·　Rime  {engine}　·　本地处理  {(EngineResponse ? "引擎已返回" : LocalRequest ? "已收到请求" : unknown)}\n" +
               $"候选绘制  {candidate}（实际可见性未知）\n" +
               $"窗口通信  {(FallbackCommand ? "通知受限，已通过备用管道取回操作" : ModePostFailed ? "模式通知投递失败" : unknown)}";
    }
}

internal sealed class CompatibilityDiagnostics
{
    private readonly object gate = new();
    private readonly Func<(nint Window, uint Pid)> foreground;
    private readonly Func<uint, TargetArchitecture> architecture;
    private readonly Func<long> now;
    private readonly uint ownPid;
    private volatile bool running;
    private long deadline;
    private (nint Window, uint Pid) target;
    private nint service;
    private CompatibilitySnapshot snapshot;

    internal CompatibilityDiagnostics(Func<(nint, uint)> foreground,
        Func<uint, TargetArchitecture>? architecture = null, Func<long>? now = null, uint? ownPid = null)
    {
        this.foreground = foreground;
        this.architecture = architecture ?? QueryArchitecture;
        this.now = now ?? (() => Environment.TickCount64);
        this.ownPid = ownPid ?? (uint)Environment.ProcessId;
    }

    internal void Start()
    {
        lock (gate)
        {
            Clear();
            deadline = now() + 60_000;
            running = true;
        }
    }

    internal void Clear()
    {
        lock (gate)
        {
            running = false;
            target = default;
            service = 0;
            deadline = 0;
            snapshot = default;
        }
    }

    private long Remaining()
    {
        if (!running) return 0;
        long remaining = deadline - now();
        if (remaining > 0) return remaining;
        running = false;
        target = default;
        service = 0;
        return 0;
    }

    internal (int Seconds, CompatibilitySnapshot Snapshot) Read()
    {
        lock (gate)
        {
            // Even an application with no TSF traffic can have a known architecture.
            Observe(CompatibilitySignal.Foreground);
            return ((int)((Remaining() + 999) / 1000), snapshot);
        }
    }

    internal void Observe(CompatibilitySignal signal, nint window = 0, uint pid = 0, nint sender = 0,
        bool? localMode = null, bool? engineReady = null)
    {
        if (!running) return;
        lock (gate)
        {
            if (Remaining() == 0) return;
            var current = foreground();
            if (current.Pid == ownPid)
            {
                // Preserve the report, but a later return to the same editor is a new session.
                target = default;
                service = 0;
                return;
            }
            if (current.Window == 0 || current.Pid == 0) return;
            // An intervening task switcher or tray window must not erase a TSF session.
            if (signal == CompatibilitySignal.Foreground)
            {
                if (snapshot.HasTsf) return;
            }
            else if (current != (window, pid) || sender == 0) return;
            if (current != target || sender != 0 && service != 0 && sender != service)
            {
                target = current;
                service = 0;
                snapshot = new() { HasTarget = true, Architecture = architecture(current.Pid) };
            }
            if (signal == CompatibilitySignal.Foreground) return;
            service = sender;
            snapshot = snapshot with { HasTsf = true };
            snapshot = signal switch
            {
                CompatibilitySignal.Focus => snapshot with { Focus = true },
                CompatibilitySignal.Recovered => snapshot with { Recovered = true },
                CompatibilitySignal.FallbackCommand => snapshot with { FallbackCommand = true },
                CompatibilitySignal.ModeQuery or CompatibilitySignal.ModePosted or CompatibilitySignal.ModePostFailed =>
                    snapshot with
                    {
                        ModeQuery = snapshot.ModeQuery || signal == CompatibilitySignal.ModeQuery,
                        ModePostFailed = snapshot.ModePostFailed || signal == CompatibilitySignal.ModePostFailed,
                        LocalMode = localMode, EngineReady = engineReady
                    },
                CompatibilitySignal.LocalRequest => snapshot with { LocalRequest = true },
                CompatibilitySignal.EngineResponse => snapshot with { EngineResponse = true },
                CompatibilitySignal.Negotiating or CompatibilitySignal.DesktopRequested or CompatibilitySignal.DesktopSuppressed =>
                    snapshot with { Candidate = signal },
                _ => snapshot
            };
        }
    }

    internal static TargetArchitecture QueryArchitecture(uint pid)
    {
        // PROCESS_QUERY_LIMITED_INFORMATION only. No process memory access.
        using var process = OpenProcess(0x1000, false, pid);
        try
        {
            if (!process.IsInvalid && IsWow64Process2(process, out var machine, out var native))
                return (machine == 0 ? native : machine) switch
                {
                    0x014c => TargetArchitecture.X86, 0x8664 => TargetArchitecture.X64,
                    0x01c4 => TargetArchitecture.Arm32, 0xaa64 => TargetArchitecture.Arm64,
                    _ => TargetArchitecture.Unknown
                };
        }
        catch (EntryPointNotFoundException) { } // Older Windows.
        return TargetArchitecture.Unknown;
    }

    [DllImport("kernel32.dll")]
    private static extern SafeProcessHandle OpenProcess(uint access, bool inherit, uint pid);
    [DllImport("kernel32.dll")]
    private static extern bool IsWow64Process2(SafeProcessHandle handle, out ushort machine, out ushort native);
}

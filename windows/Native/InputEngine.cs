using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;
using TypeFlow.Core;

namespace TypeFlow.Native;

public sealed class ActiveSession
{
    public required TransformAction Action { get; init; }
    public required string OriginalText { get; init; }
    public required List<string> Candidates { get; init; }
    public int SelectedIndex { get; set; }
    public int CurrentCharCount { get; set; }
    public required System.Drawing.Rectangle CaretRect { get; init; }
    public int LatencyMs { get; init; }
}

public sealed class InputEngine : IDisposable
{
    private IntPtr _keyboardHook = IntPtr.Zero;
    private IntPtr _mouseHook = IntPtr.Zero;
    private Win32Api.LowLevelProc? _kbProc;
    private Win32Api.LowLevelProc? _mouseProc;

    private readonly StringBuilder _shadowBuffer = new();
    private IntPtr _lastForegroundWindow = IntPtr.Zero;

    private ActiveSession? _activeSession;
    private CancellationTokenSource? _inFlightCts;

    private bool _rightShiftDownAlone;
    private long _lastRightShiftTapTick;
    private const long DoubleTapThresholdMs = 350;

    public event Action<TransformAction, string, System.Drawing.Rectangle>? ShowLoading;
    public event Action<ActiveSession>? ShowReady;
    public event Action<string, System.Drawing.Rectangle, double>? ShowError;
    public event Action? HideHud;

    public void Start()
    {
        _kbProc = KeyboardHookCallback;
        _mouseProc = MouseHookCallback;

        using var process = Process.GetCurrentProcess();
        using var module = process.MainModule;
        var hMod = Win32Api.GetModuleHandle(module?.ModuleName);

        _keyboardHook = Win32Api.SetWindowsHookEx(Win32Api.WH_KEYBOARD_LL, _kbProc, hMod, 0);
        _mouseHook = Win32Api.SetWindowsHookEx(Win32Api.WH_MOUSE_LL, _mouseProc, hMod, 0);
    }

    public void Stop()
    {
        CancelInFlight();
        _activeSession = null;

        if (_keyboardHook != IntPtr.Zero)
        {
            Win32Api.UnhookWindowsHookEx(_keyboardHook);
            _keyboardHook = IntPtr.Zero;
        }
        if (_mouseHook != IntPtr.Zero)
        {
            Win32Api.UnhookWindowsHookEx(_mouseHook);
            _mouseHook = IntPtr.Zero;
        }
    }

    public void Dispose() => Stop();

    public void NotifyHudAutoHidden()
    {
        _activeSession = null;
    }

    public void SelectCandidateFromHud(int index)
    {
        _ = SwitchCandidateAsync(index);
    }

    public void RevertFromHud()
    {
        _ = RevertSessionAsync();
    }

    private IntPtr MouseHookCallback(int nCode, IntPtr wParam, IntPtr lParam)
    {
        if (nCode >= 0)
        {
            int msg = wParam.ToInt32();
            if (msg == Win32Api.WM_LBUTTONDOWN || msg == Win32Api.WM_RBUTTONDOWN)
            {
                _shadowBuffer.Clear();
            }
        }
        return Win32Api.CallNextHookEx(_mouseHook, nCode, wParam, lParam);
    }

    private IntPtr KeyboardHookCallback(int nCode, IntPtr wParam, IntPtr lParam)
    {
        if (nCode < 0)
        {
            return Win32Api.CallNextHookEx(_keyboardHook, nCode, wParam, lParam);
        }

        var config = ConfigStore.Shared.Config;
        if (!config.IsEnabled)
        {
            return Win32Api.CallNextHookEx(_keyboardHook, nCode, wParam, lParam);
        }

        var kb = Marshal.PtrToStructure<Win32Api.KBDLLHOOKSTRUCT>(lParam);

        if ((kb.flags & Win32Api.LLKHF_INJECTED) != 0)
        {
            return Win32Api.CallNextHookEx(_keyboardHook, nCode, wParam, lParam);
        }

        int msg = wParam.ToInt32();
        bool isKeyDown = msg == Win32Api.WM_KEYDOWN || msg == Win32Api.WM_SYSKEYDOWN;
        bool isKeyUp = msg == Win32Api.WM_KEYUP || msg == Win32Api.WM_SYSKEYUP;
        int vk = (int)kb.vkCode;

        var fg = Win32Api.GetForegroundWindow();
        if (fg != _lastForegroundWindow)
        {
            _lastForegroundWindow = fg;
            _shadowBuffer.Clear();
            if (_activeSession != null)
            {
                _activeSession = null;
                HideHud?.Invoke();
            }
        }

        if (config.EnableDoubleTapRightShift && vk == Win32Api.VK_RSHIFT)
        {
            if (isKeyDown)
            {
                bool otherMod = Win32Api.IsKeyDown(Win32Api.VK_CONTROL)
                             || Win32Api.IsKeyDown(Win32Api.VK_MENU)
                             || Win32Api.IsKeyDown(Win32Api.VK_LWIN)
                             || Win32Api.IsKeyDown(Win32Api.VK_RWIN);
                if (!otherMod)
                {
                    _rightShiftDownAlone = true;
                }
            }
            else if (isKeyUp && _rightShiftDownAlone)
            {
                _rightShiftDownAlone = false;
                long now = Environment.TickCount64;
                if (now - _lastRightShiftTapTick <= DoubleTapThresholdMs)
                {
                    _lastRightShiftTapTick = 0;
                    _ = TriggerTransformAsync(TransformAction.Convert);
                }
                else
                {
                    _lastRightShiftTapTick = now;
                }
            }
            return Win32Api.CallNextHookEx(_keyboardHook, nCode, wParam, lParam);
        }

        if (!isKeyDown)
        {
            return Win32Api.CallNextHookEx(_keyboardHook, nCode, wParam, lParam);
        }

        _rightShiftDownAlone = false;

        if (_inFlightCts != null)
        {
            if (vk == Win32Api.VK_ESCAPE)
            {
                CancelInFlight();
                return (IntPtr)1;
            }
            CancelInFlight();
        }

        if (_activeSession != null)
        {
            if (HandleActiveSessionKey(vk))
            {
                return (IntPtr)1;
            }
            else
            {
                _activeSession = null;
                HideHud?.Invoke();
            }
        }

        bool ctrl = Win32Api.IsKeyDown(Win32Api.VK_CONTROL);
        bool alt = Win32Api.IsKeyDown(Win32Api.VK_MENU);
        bool shift = Win32Api.IsKeyDown(Win32Api.VK_SHIFT);
        bool win = Win32Api.IsKeyDown(Win32Api.VK_LWIN) || Win32Api.IsKeyDown(Win32Api.VK_RWIN);

        if (!win)
        {
            if (alt && shift && !ctrl && vk == Win32Api.VK_RETURN)
            {
                _ = TriggerTransformAsync(TransformAction.Polish);
                return (IntPtr)1;
            }

            if (ctrl && alt && !shift && vk == Win32Api.VK_RETURN)
            {
                _ = TriggerTransformAsync(TransformAction.Translate);
                return (IntPtr)1;
            }

            if (MatchesConvertHotkey(config.ConvertHotkey, vk, ctrl, alt, shift))
            {
                _ = TriggerTransformAsync(TransformAction.Convert);
                return (IntPtr)1;
            }
        }

        UpdateShadowBuffer(vk, kb.scanCode, ctrl, alt, win);
        return Win32Api.CallNextHookEx(_keyboardHook, nCode, wParam, lParam);
    }

    private static bool MatchesConvertHotkey(HotkeyOption opt, int vk, bool ctrl, bool alt, bool shift) => opt switch
    {
        HotkeyOption.AltEnter => alt && !ctrl && !shift && vk == Win32Api.VK_RETURN,
        HotkeyOption.ShiftEnter => shift && !ctrl && !alt && vk == Win32Api.VK_RETURN,
        HotkeyOption.CtrlEnter => ctrl && !alt && !shift && vk == Win32Api.VK_RETURN,
        HotkeyOption.AltSpace => alt && !ctrl && !shift && vk == Win32Api.VK_SPACE,
        HotkeyOption.CtrlBacktick => ctrl && !alt && !shift && vk == Win32Api.VK_OEM_3,
        _ => false
    };

    private bool HandleActiveSessionKey(int vk)
    {
        var session = _activeSession;
        if (session == null) return false;

        bool anyMod = Win32Api.IsKeyDown(Win32Api.VK_CONTROL)
                   || Win32Api.IsKeyDown(Win32Api.VK_MENU)
                   || Win32Api.IsKeyDown(Win32Api.VK_SHIFT);
        if (anyMod) return false;

        if (vk == Win32Api.VK_ESCAPE)
        {
            _ = RevertSessionAsync();
            return true;
        }

        if (vk == Win32Api.VK_RETURN)
        {
            _activeSession = null;
            HideHud?.Invoke();
            return true;
        }

        if (session.Candidates.Count > 1)
        {
            if (vk >= 0x31 && vk <= 0x34)
            {
                int idx = vk - 0x31;
                if (idx < session.Candidates.Count)
                {
                    _ = SwitchCandidateAsync(idx);
                    return true;
                }
            }

            if (vk == Win32Api.VK_DOWN)
            {
                int next = (session.SelectedIndex + 1) % session.Candidates.Count;
                _ = SwitchCandidateAsync(next);
                return true;
            }

            if (vk == Win32Api.VK_UP)
            {
                int prev = (session.SelectedIndex - 1 + session.Candidates.Count) % session.Candidates.Count;
                _ = SwitchCandidateAsync(prev);
                return true;
            }
        }

        return false;
    }

    private void UpdateShadowBuffer(int vk, uint scanCode, bool ctrl, bool alt, bool win)
    {
        if (vk is Win32Api.VK_SHIFT or Win32Api.VK_LSHIFT or Win32Api.VK_RSHIFT
            or Win32Api.VK_CONTROL or Win32Api.VK_LCONTROL or Win32Api.VK_RCONTROL
            or Win32Api.VK_MENU or Win32Api.VK_LMENU or Win32Api.VK_RMENU
            or Win32Api.VK_LWIN or Win32Api.VK_RWIN)
        {
            return;
        }

        if (win || alt) return;

        if (ctrl)
        {
            if (vk == Win32Api.VK_BACK)
            {
                while (_shadowBuffer.Length > 0 && _shadowBuffer[^1] == ' ')
                    _shadowBuffer.Length--;
                while (_shadowBuffer.Length > 0 && _shadowBuffer[^1] != ' ')
                    _shadowBuffer.Length--;
            }
            else
            {
                _shadowBuffer.Clear();
            }
            return;
        }

        switch (vk)
        {
            case Win32Api.VK_BACK:
                if (_shadowBuffer.Length > 0) _shadowBuffer.Length--;
                return;

            case Win32Api.VK_RETURN:
            case Win32Api.VK_TAB:
            case Win32Api.VK_ESCAPE:
            case Win32Api.VK_LEFT:
            case Win32Api.VK_RIGHT:
            case Win32Api.VK_UP:
            case Win32Api.VK_DOWN:
            case Win32Api.VK_HOME:
            case Win32Api.VK_END:
            case Win32Api.VK_PRIOR:
            case Win32Api.VK_NEXT:
            case Win32Api.VK_DELETE:
                _shadowBuffer.Clear();
                return;
        }

        var ch = Win32Api.VirtualKeyToChar((uint)vk, scanCode);
        if (!string.IsNullOrEmpty(ch))
        {
            foreach (var c in ch)
            {
                if (c >= 0x20 && c != 0x7F)
                {
                    _shadowBuffer.Append(c);
                }
            }
            if (_shadowBuffer.Length > 300)
            {
                _shadowBuffer.Remove(0, _shadowBuffer.Length - 300);
            }
        }
    }

    private async Task TriggerTransformAsync(TransformAction action)
    {
        CancelInFlight();
        _activeSession = null;

        var targetWindow = Win32Api.GetForegroundWindow();
        var caretRect = Win32Api.GetCaretScreenRect();
        var config = ConfigStore.Shared.Config.Clone();

        string? grabbedText = null;
        bool fromSelection = false;

        string? selected = await TextInjector.TryGrabSelectedTextAsync();
        if (!string.IsNullOrWhiteSpace(selected))
        {
            grabbedText = selected;
            fromSelection = true;
        }
        else
        {
            var rawBuffer = _shadowBuffer.ToString();
            if (!string.IsNullOrWhiteSpace(rawBuffer))
            {
                grabbedText = rawBuffer;
                fromSelection = false;
            }
        }

        if (string.IsNullOrWhiteSpace(grabbedText))
        {
            ShowError?.Invoke("未检测到可转换的文本，请先输入拼音或选中内容", caretRect, 2.2);
            return;
        }

        var cts = new CancellationTokenSource();
        _inFlightCts = cts;
        var token = cts.Token;

        ShowLoading?.Invoke(action, "", caretRect);

        try
        {
            var result = await HostClient.Shared.StreamTransformAsync(
                grabbedText,
                action,
                config,
                partials =>
                {
                    if (token.IsCancellationRequested || _inFlightCts != cts) return;
                    var primary = partials.FirstOrDefault() ?? "";
                    ShowLoading?.Invoke(action, primary, caretRect);
                },
                token);

            if (token.IsCancellationRequested || _inFlightCts != cts) return;

            if (Win32Api.GetForegroundWindow() != targetWindow)
            {
                _inFlightCts = null;
                HideHud?.Invoke();
                return;
            }

            _inFlightCts = null;
            var primaryResult = result.Candidates[0];

            await TextInjector.ReplaceTextAsync(
                backspacesToDelete: fromSelection ? 0 : grabbedText.Length,
                newText: primaryResult,
                replaceSelection: fromSelection);

            _shadowBuffer.Clear();

            var session = new ActiveSession
            {
                Action = action,
                OriginalText = grabbedText,
                Candidates = result.Candidates,
                SelectedIndex = 0,
                CurrentCharCount = primaryResult.Length,
                CaretRect = caretRect,
                LatencyMs = result.TotalMs
            };
            _activeSession = session;
            ShowReady?.Invoke(session);
        }
        catch (OperationCanceledException)
        {
            // Cancelled by user
        }
        catch (Exception ex)
        {
            if (_inFlightCts == cts)
            {
                _inFlightCts = null;
            }
            ShowError?.Invoke(ex.Message, caretRect, 3.5);
        }
    }

    private async Task SwitchCandidateAsync(int index)
    {
        var session = _activeSession;
        if (session == null || index < 0 || index >= session.Candidates.Count || index == session.SelectedIndex)
            return;

        var chosen = session.Candidates[index];
        await TextInjector.ReplaceTextAsync(session.CurrentCharCount, chosen, replaceSelection: false);

        session.SelectedIndex = index;
        session.CurrentCharCount = chosen.Length;
        ShowReady?.Invoke(session);
    }

    private async Task RevertSessionAsync()
    {
        var session = _activeSession;
        if (session == null) return;

        _activeSession = null;
        HideHud?.Invoke();

        await TextInjector.ReplaceTextAsync(session.CurrentCharCount, session.OriginalText, replaceSelection: false);
        _shadowBuffer.Clear();
        _shadowBuffer.Append(session.OriginalText);
    }

    private void CancelInFlight()
    {
        if (_inFlightCts != null)
        {
            _inFlightCts.Cancel();
            _inFlightCts.Dispose();
            _inFlightCts = null;
            HideHud?.Invoke();
        }
    }
}

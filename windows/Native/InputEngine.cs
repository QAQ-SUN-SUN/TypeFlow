using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;
using TypeFlow.Core;

namespace TypeFlow.Native;

public sealed class ActiveSession
{
    internal nint SourceWindow { get; init; }
    internal string RequestId { get; init; } = "";
    internal TypeFlowConfig? RequestConfig { get; init; }
    internal ClientLatencySample? Timing { get; init; }
    public required TransformAction Action { get; init; }
    public required string OriginalText { get; init; }
    public required List<string> Candidates { get; init; }
    public int SelectedIndex { get; set; }
    public int CurrentCharCount { get; set; }
    public bool TrailingEnter { get; init; }
    public required System.Drawing.Rectangle CaretRect { get; init; }
    public int LatencyMs { get; init; }
}

public sealed class InputEngine : IDisposable
{
    private IntPtr _keyboardHook = IntPtr.Zero;
    private IntPtr _mouseHook = IntPtr.Zero;
    internal nint CandidateWindow { get; set; }
    private Win32Api.LowLevelProc? _kbProc;
    private Win32Api.LowLevelProc? _mouseProc;

    private readonly StringBuilder _shadowBuffer = new();
    private string _processName = "";
    private bool _leftShiftAlone;
    private MinecraftInput? _game;
    private nint _observedWindow;
    private bool _probing, _gameShortcutDown;
    private readonly System.Windows.Threading.DispatcherTimer _gameTimer = new()
        { Interval = TimeSpan.FromMilliseconds(80) };
    internal event Action<string>? ModeChanged;
    private IntPtr _lastForegroundWindow = IntPtr.Zero;

    private ActiveSession? _activeSession;
    private CancellationTokenSource? _inFlightCts;
    private long _inputRevision;

    private bool _rightShiftDownAlone;
    private long _lastRightShiftTapTick;
    private const long DoubleTapThresholdMs = 350;

    private bool _capsLockDown;
    private bool _swallowingCapsLock;
    private long _lastCapsLockTapTick;
    private CancellationTokenSource? _capsLockPendingCts;
    private const long CapsLockDoubleTapThresholdMs = 300;

    private CancellationTokenSource? _autoPauseCts;
    private long _autoPauseVersion;

    public event Action<TransformAction, string, System.Drawing.Rectangle>? ShowLoading;
    public event Action<ActiveSession>? ShowReady;
    public event Action<string, System.Drawing.Rectangle, double>? ShowError;
    public event Action? HideHud;

    public void Start()
    {
        _gameTimer.Tick += ProbeGame;
        _gameTimer.Start();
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
        _gameTimer.Stop();
        _gameTimer.Tick -= ProbeGame;
        ObserveWindow(0, "");
        CancelAutoPauseTimer();
        CancelCapsLockPendingTimer();
        CancelInFlight();
        _activeSession = null;
        _capsLockDown = false;
        _swallowingCapsLock = false;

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

    private static void Report(ActiveSession session, bool reverted = false)
    {
        if (session.RequestConfig == null || string.IsNullOrEmpty(session.RequestId)) return;
        var index = session.SelectedIndex;
        _ = HostClient.Shared.SendFeedbackAsync(session.RequestConfig, session.RequestId,
            reverted ? "reverted" : index == 0 ? "accepted_first" : "accepted_other", index,
            session.OriginalText, reverted ? session.Candidates[index] : session.Candidates[0],
            reverted ? session.OriginalText : session.Candidates[index], timing: session.Timing, sourceWindow: session.SourceWindow);
    }

    public void NotifyHudAutoHidden()
    {
        if (_activeSession != null) Report(_activeSession);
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

    private void ResetShift()
    {
        _leftShiftAlone = _rightShiftDownAlone = false;
        _lastRightShiftTapTick = 0;
    }

    private void ObserveWindow(nint window, string process)
    {
        if (_observedWindow == window) return;
        _observedWindow = window;
        bool leavingGame = _game != null;
        _game = MinecraftWindow.Matches(window, process) ? new MinecraftInput() : null;
        if (!leavingGame && _game == null) return;
        _gameShortcutDown = false;
        ApplyGameMode();
    }

    private async void ProbeGame(object? sender, EventArgs args)
    {
        var window = ConfigStore.Shared.Config.IsEnabled ? Win32Api.GetForegroundWindow() : 0;
        if (_observedWindow != window) ObserveWindow(window, WindowsAppCategory.ProcessName(window) ?? "");
        if (_game is not { } game || _probing) return;
        _probing = true;
        try
        {
            var sample = await Task.Run(() => MinecraftWindow.Probe(window));
            if (_game != game || Win32Api.GetForegroundWindow() != window) return;
            var editing = game.Editing;
            game.Observe(sample.Caret, sample.Context);
            if (game.Editing != editing) ApplyGameMode();
        }
        finally { _probing = false; }
    }

    private void ApplyGameMode()
    {
        ResetShift();
        _game?.CancelShift();
        _shadowBuffer.Clear();
        CancelAutoPauseTimer();
        CancelCapsLockPendingTimer();
        CancelInFlight();
        _capsLockDown = _swallowingCapsLock = false;
        if (_activeSession != null)
        {
            _activeSession = null;
            HideHud?.Invoke();
        }
        TsfIpcServer.Shared.SetMinecraftMode(_game == null ? 0 : _observedWindow,
            _game is { Editing: true }, _game is { Editing: true, Ascii: false });
    }

    private IntPtr MouseHookCallback(int nCode, IntPtr wParam, IntPtr lParam)
    {
        if (nCode >= 0)
        {
            int msg = wParam.ToInt32();
            if (msg == Win32Api.WM_LBUTTONDOWN || msg == Win32Api.WM_RBUTTONDOWN)
            {
                if (_game != null) { _game.CancelShift(); ResetShift(); }
                var point = Marshal.PtrToStructure<Win32Api.POINT>(lParam);
                if (Win32Api.WindowFromPoint(point) != CandidateWindow && TsfIpcServer.Shared.TryGetActiveTsfMsgHwnd(out var service))
                    TsfIpcServer.Shared.ResetAfterPointerDown(service);
                _inputRevision++;
                _shadowBuffer.Clear();
                CancelAutoPauseTimer();
                CancelCapsLockPendingTimer();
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
        if (isKeyDown) _inputRevision++;

        var fg = Win32Api.GetForegroundWindow();
        if (fg != _lastForegroundWindow)
        {
            _processName = WindowsAppCategory.ProcessName(fg) ?? "";
            ResetShift();
            _lastForegroundWindow = fg;
            _shadowBuffer.Clear();
            CancelAutoPauseTimer();
            CancelCapsLockPendingTimer();
            if (_activeSession != null)
            {
                _activeSession = null;
                HideHud?.Invoke();
            }
        }

        ObserveWindow(fg, _processName);
        if (_game is { } game)
        {
            // Ctrl+Alt+F10 is a temporary override for custom, self-drawn widgets.
            if (vk == 0x79 && (_gameShortcutDown || (isKeyDown && Win32Api.IsKeyDown(Win32Api.VK_CONTROL)
                && Win32Api.IsKeyDown(Win32Api.VK_MENU) && !Win32Api.IsKeyDown(Win32Api.VK_SHIFT))))
            {
                if (!_gameShortcutDown)
                {
                    game.Toggle();
                    game.Ascii = false;
                    ApplyGameMode();
                    ModeChanged?.Invoke(game.Editing ? "中" : "En");
                }
                _gameShortcutDown = !isKeyUp;
                return (IntPtr)1;
            }
            if (game.Editing && isKeyDown && (vk == Win32Api.VK_ESCAPE || (vk == Win32Api.VK_RETURN && game.ManualInput)) &&
                !TsfIpcServer.Shared.IsComposingActive)
            {
                game.Close();
                ApplyGameMode();
            }
            if (!game.Editing)
                return Win32Api.CallNextHookEx(_keyboardHook, nCode, wParam, lParam);
            if (vk is Win32Api.VK_LSHIFT or Win32Api.VK_RSHIFT)
            {
                if (isKeyDown) game.BeginShift(vk, Environment.TickCount64);
                if (isKeyUp && !game.EndShift(vk, Environment.TickCount64)) ResetShift();
            }
        }

        bool dev = WindowsAppCategory.IsDevelopmentApp(_processName, config.DevProcesses);
        bool ascii = _game?.Ascii ?? config.AppAsciiModes.GetValueOrDefault(_processName, dev && config.EnableAutoAsciiForDevApps);
        if (vk == Win32Api.VK_LSHIFT)
        {
            if (isKeyDown) _leftShiftAlone = true;
            if (isKeyUp && _leftShiftAlone && _processName.Length > 0)
            {
                _leftShiftAlone = false;
                ascii = !ascii;
                if (_game != null)
                {
                    _game.Ascii = ascii;
                    TsfIpcServer.Shared.SetMinecraftMode(fg, true, !ascii);
                }
                else ConfigStore.Shared.Update(c => c.AppAsciiModes[_processName] = ascii);
                CancelAutoPauseTimer();
                _shadowBuffer.Clear();
                ModeChanged?.Invoke(ascii ? "En" : "中");
            }
        }
        else if (isKeyDown) _leftShiftAlone = false;
        bool allowAuto = !ascii && !(dev && config.DisableAutoTriggerInDevApps);
        bool isTsfActive = TsfIpcServer.Shared.TryGetActiveTsfMsgHwnd(out IntPtr tsfMsgHwnd);

        void Trigger(TransformAction action)
        {
            if (isTsfActive) DispatchTsfTrigger(tsfMsgHwnd, action, Stopwatch.GetTimestamp());
            else _ = TriggerTransformAsync(action);
        }

        if (vk == Win32Api.VK_CAPITAL && (config.EnableCapsLockTrigger || _swallowingCapsLock))
        {
            if (isKeyDown)
            {
                if (_swallowingCapsLock && _capsLockDown)
                {
                    // Swallow key auto-repeat while Caps Lock is held down.
                    return (IntPtr)1;
                }

                bool capsCtrl = Win32Api.IsKeyDown(Win32Api.VK_CONTROL);
                bool capsAlt = Win32Api.IsKeyDown(Win32Api.VK_MENU);
                bool capsShift = Win32Api.IsKeyDown(Win32Api.VK_SHIFT);
                bool capsWin = Win32Api.IsKeyDown(Win32Api.VK_LWIN) || Win32Api.IsKeyDown(Win32Api.VK_RWIN);

                // Shift + Caps Lock (or any modifier + Caps Lock) passes through to preserve system Caps Lock toggle.
                if (config.EnableCapsLockTrigger && !capsShift && !capsCtrl && !capsAlt && !capsWin)
                {
                    _capsLockDown = true;
                    _swallowingCapsLock = true;
                    _rightShiftDownAlone = false;
                    CancelAutoPauseTimer();

                    long triggerTimestamp = Stopwatch.GetTimestamp();
                    if (!config.EnableCapsLockDoubleTapAction)
                    {
                        if (isTsfActive)
                        {
                            DispatchTsfTrigger(tsfMsgHwnd, TransformAction.Convert, triggerTimestamp);
                        }
                        else
                        {
                            _ = TriggerTransformAsync(TransformAction.Convert, triggerTimestamp: triggerTimestamp);
                        }
                    }
                    else
                    {
                        long now = Environment.TickCount64;
                        if (_capsLockPendingCts != null && now - _lastCapsLockTapTick <= CapsLockDoubleTapThresholdMs)
                        {
                            CancelCapsLockPendingTimer();
                            _lastCapsLockTapTick = 0;
                            if (isTsfActive)
                            {
                                DispatchTsfTrigger(tsfMsgHwnd, TransformAction.Polish, triggerTimestamp);
                            }
                            else
                            {
                                _ = TriggerTransformAsync(TransformAction.Polish, triggerTimestamp: triggerTimestamp);
                            }
                        }
                        else
                        {
                            CancelCapsLockPendingTimer();
                            _lastCapsLockTapTick = now;
                            ScheduleCapsLockSingleTap(isTsfActive, triggerTimestamp);
                        }
                    }

                    return (IntPtr)1;
                }
            }
            else if (isKeyUp && _swallowingCapsLock)
            {
                _capsLockDown = false;
                _swallowingCapsLock = false;
                return (IntPtr)1;
            }

            return Win32Api.CallNextHookEx(_keyboardHook, nCode, wParam, lParam);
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
                    CancelAutoPauseTimer();
                    Trigger(TransformAction.Convert);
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
        CancelAutoPauseTimer();

        bool ctrl = Win32Api.IsKeyDown(Win32Api.VK_CONTROL);
        bool alt = Win32Api.IsKeyDown(Win32Api.VK_MENU);
        bool shift = Win32Api.IsKeyDown(Win32Api.VK_SHIFT);
        bool win = Win32Api.IsKeyDown(Win32Api.VK_LWIN) || Win32Api.IsKeyDown(Win32Api.VK_RWIN);

        if (!win)
        {
            if (alt && shift && !ctrl && vk == Win32Api.VK_RETURN)
            {
                Trigger(TransformAction.Polish);
                return (IntPtr)1;
            }

            if (ctrl && alt && !shift && vk == Win32Api.VK_RETURN)
            {
                Trigger(TransformAction.Translate);
                return (IntPtr)1;
            }

            if (MatchesConvertHotkey(config.ConvertHotkey, vk, ctrl, alt, shift))
            {
                Trigger(TransformAction.Convert);
                return (IntPtr)1;
            }
        }

        if (isTsfActive)
        {
            // When TypeFlow TSF IME is active, delegate in-place replacement to TSF and avoid
            // competing WPF shadow-buffer / TextInjector backspace edits.
            _shadowBuffer.Clear();
            if (isKeyDown) {
                CancelAutoPauseTimer();
                if (allowAuto && config.EnablePausePreview && vk >= 0x41 && vk <= 0x5A)
                    ScheduleAutoPauseTrigger(600, "", tsfMsgHwnd);
            }
            if (_activeSession != null || _inFlightCts != null)
            {
                CancelInFlight();
                _activeSession = null;
                HideHud?.Invoke();
            }
            return Win32Api.CallNextHookEx(_keyboardHook, nCode, wParam, lParam);
        }

        if (_inFlightCts != null)
        {
            if (vk == Win32Api.VK_ESCAPE)
            {
                CancelCapsLockPendingTimer();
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
                Report(_activeSession);
                _activeSession = null;
                HideHud?.Invoke();
            }
        }

        string? resolvedChar = null;
        if (!ctrl && !alt && !win && !IsNonTextKey(vk))
        {
            resolvedChar = Win32Api.VirtualKeyToChar((uint)vk, kb.scanCode);
        }

        if (allowAuto && config.EnableAutoBoundaryTrigger && !ctrl && !alt && !win &&
            _inFlightCts == null && _activeSession == null && _shadowBuffer.Length > 0)
        {
            long triggerTimestamp = Stopwatch.GetTimestamp();
            if (vk == Win32Api.VK_RETURN && !shift)
            {
                var bufferText = _shadowBuffer.ToString();
                if (PinyinDetector.Analyze(bufferText, config.ProtectedTerms).IsHighConfidencePinyin)
                {
                    _shadowBuffer.Clear();
                    _ = TriggerTransformAsync(
                        TransformAction.Convert,
                        fromAutoTrigger: true,
                        overrideBufferText: bufferText,
                        trailingBoundaryChar: null,
                        trailingEnter: true,
                        triggerTimestamp: triggerTimestamp);
                    return (IntPtr)1;
                }
            }
            else if (resolvedChar is { Length: 1 } && IsBoundaryPunctuation(resolvedChar[0]))
            {
                var bufferText = _shadowBuffer.ToString();
                if (PinyinDetector.Analyze(bufferText, config.ProtectedTerms).IsHighConfidencePinyin)
                {
                    _shadowBuffer.Clear();
                    _ = TriggerTransformAsync(
                        TransformAction.Convert,
                        fromAutoTrigger: true,
                        overrideBufferText: bufferText,
                        trailingBoundaryChar: resolvedChar[0],
                        trailingEnter: false,
                        triggerTimestamp: triggerTimestamp);
                    return (IntPtr)1;
                }
            }
        }

        UpdateShadowBuffer(vk, ctrl, alt, win, resolvedChar, config, allowAuto);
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
            Report(session);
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

    private static bool IsBoundaryPunctuation(char c) => c is ',' or '.' or '?' or '!';

    private static bool IsNonTextKey(int vk) => vk is
        Win32Api.VK_SHIFT or Win32Api.VK_LSHIFT or Win32Api.VK_RSHIFT
        or Win32Api.VK_CONTROL or Win32Api.VK_LCONTROL or Win32Api.VK_RCONTROL
        or Win32Api.VK_MENU or Win32Api.VK_LMENU or Win32Api.VK_RMENU
        or Win32Api.VK_LWIN or Win32Api.VK_RWIN
        or Win32Api.VK_CAPITAL
        or Win32Api.VK_BACK or Win32Api.VK_RETURN or Win32Api.VK_TAB or Win32Api.VK_ESCAPE
        or Win32Api.VK_LEFT or Win32Api.VK_RIGHT or Win32Api.VK_UP or Win32Api.VK_DOWN
        or Win32Api.VK_HOME or Win32Api.VK_END or Win32Api.VK_PRIOR or Win32Api.VK_NEXT
        or Win32Api.VK_DELETE;

    private void UpdateShadowBuffer(int vk, bool ctrl, bool alt, bool win, string? resolvedChar, TypeFlowConfig config, bool allowAuto)
    {
        if (vk is Win32Api.VK_SHIFT or Win32Api.VK_LSHIFT or Win32Api.VK_RSHIFT
            or Win32Api.VK_CONTROL or Win32Api.VK_LCONTROL or Win32Api.VK_RCONTROL
            or Win32Api.VK_MENU or Win32Api.VK_LMENU or Win32Api.VK_RMENU
            or Win32Api.VK_LWIN or Win32Api.VK_RWIN
            or Win32Api.VK_CAPITAL)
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

        if (!string.IsNullOrEmpty(resolvedChar))
        {
            bool appended = false;
            foreach (var c in resolvedChar)
            {
                if (c >= 0x20 && c != 0x7F)
                {
                    _shadowBuffer.Append(c);
                    appended = true;
                }
            }
            if (_shadowBuffer.Length > 300)
            {
                _shadowBuffer.Remove(0, _shadowBuffer.Length - 300);
            }

            if (appended && allowAuto && (config.EnableAutoPauseTrigger || config.EnablePausePreview) && _inFlightCts == null && _activeSession == null)
            {
                var snapshot = _shadowBuffer.ToString();
                if (PinyinDetector.Analyze(snapshot, config.ProtectedTerms).IsHighConfidencePinyin)
                {
                    ScheduleAutoPauseTrigger(config.EnablePausePreview ? 600 : config.AutoPauseDelayMs, snapshot);
                }
            }
        }
    }

    private static int ToTsfActionCode(TransformAction action) => action switch
    {
        TransformAction.Convert => 0,
        TransformAction.Polish => 1,
        TransformAction.Translate => 2,
        _ => 0
    };

    private static void DispatchTsfTrigger(IntPtr tsfMsgHwnd, TransformAction action, long triggerTimestamp)
    {
        if (tsfMsgHwnd == IntPtr.Zero || !Win32Api.IsWindow(tsfMsgHwnd))
        {
            return;
        }

        int actionCode = ToTsfActionCode(action);
        // Stopwatch and native TSF use QueryPerformanceCounter on Windows.
        IntPtr timestamp = IntPtr.Size == 8 ? new IntPtr(triggerTimestamp) : IntPtr.Zero;
        Win32Api.PostMessage(tsfMsgHwnd, Win32Api.WM_TYPEFLOW_TRIGGER, (IntPtr)actionCode, timestamp);
    }

    private void ScheduleCapsLockSingleTap(bool tsfMode, long triggerTimestamp)
    {
        var cts = new CancellationTokenSource();
        _capsLockPendingCts = cts;
        var token = cts.Token;

        _ = Task.Run(async () =>
        {
            try
            {
                await Task.Delay((int)CapsLockDoubleTapThresholdMs, token);
            }
            catch (OperationCanceledException)
            {
                return;
            }

            var dispatcher = System.Windows.Application.Current?.Dispatcher;
            if (dispatcher == null) return;

            _ = dispatcher.InvokeAsync(() =>
            {
                if (token.IsCancellationRequested || _capsLockPendingCts != cts) return;
                _capsLockPendingCts = null;
                _lastCapsLockTapTick = 0;
                cts.Dispose();

                if (TsfIpcServer.Shared.TryGetActiveTsfMsgHwnd(out IntPtr currentTsfMsgHwnd))
                {
                    DispatchTsfTrigger(currentTsfMsgHwnd, TransformAction.Convert, triggerTimestamp);
                }
                else if (!tsfMode)
                {
                    _ = TriggerTransformAsync(TransformAction.Convert, triggerTimestamp: triggerTimestamp);
                }
            });
        });
    }

    private void CancelCapsLockPendingTimer()
    {
        if (_capsLockPendingCts != null)
        {
            _capsLockPendingCts.Cancel();
            _capsLockPendingCts.Dispose();
            _capsLockPendingCts = null;
        }
    }

    private void ScheduleAutoPauseTrigger(int delayMs, string expectedBuffer, IntPtr tsfWindow = default)
    {
        CancelAutoPauseTimer();

        var clampedDelay = Math.Clamp(delayMs, 250, 1500);
        var expectedVersion = ++_autoPauseVersion;
        var expectedWindow = _lastForegroundWindow;
        var cts = new CancellationTokenSource();
        _autoPauseCts = cts;
        var token = cts.Token;

        _ = Task.Run(async () =>
        {
            try
            {
                await Task.Delay(clampedDelay, token);
            }
            catch (OperationCanceledException)
            {
                return;
            }

            var dispatcher = System.Windows.Application.Current?.Dispatcher;
            if (dispatcher == null) return;

            _ = dispatcher.InvokeAsync(() =>
            {
                if (token.IsCancellationRequested || _autoPauseCts != cts || _autoPauseVersion != expectedVersion)
                {
                    return;
                }

                _autoPauseCts = null;
                cts.Dispose();

                var cfg = ConfigStore.Shared.Config;
                if (!cfg.IsEnabled || Win32Api.GetForegroundWindow() != expectedWindow) return;
                if (tsfWindow != IntPtr.Zero)
                {
                    if (cfg.EnablePausePreview && TsfIpcServer.Shared.TryGetActiveTsfMsgHwnd(out var active) && active == tsfWindow)
                        Win32Api.PostMessage(active, Win32Api.WM_TYPEFLOW_PREVIEW, IntPtr.Zero, IntPtr.Zero);
                    return;
                }
                if (!cfg.EnableAutoPauseTrigger && !cfg.EnablePausePreview) return;
                if (TsfIpcServer.Shared.TryGetActiveTsfMsgHwnd(out _)) return;
                if (_inFlightCts != null || _activeSession != null) return;
                if (Win32Api.GetForegroundWindow() != expectedWindow) return;
                if (!string.Equals(_shadowBuffer.ToString(), expectedBuffer, StringComparison.Ordinal)) return;

                if (cfg.EnablePausePreview)
                    PausePreview.Shared.Start(expectedBuffer, expectedWindow, "win-hook", cfg.Clone());
                else
                    _ = TriggerTransformAsync(TransformAction.Convert, fromAutoTrigger: true);
            });
        });
    }

    private void CancelAutoPauseTimer()
    {
        _autoPauseVersion++;
        if (_autoPauseCts != null)
        {
            _autoPauseCts.Cancel();
            _autoPauseCts.Dispose();
            _autoPauseCts = null;
        }
    }

    private static string AppendBoundaryPunctuationIfNeeded(string candidate, char boundaryChar)
    {
        if (string.IsNullOrEmpty(candidate)) return boundaryChar.ToString();

        char last = candidate[^1];
        bool alreadyEnded = boundaryChar switch
        {
            ',' => last is ',' or '，',
            '.' => last is '.' or '。',
            '?' => last is '?' or '？',
            '!' => last is '!' or '！',
            _ => last == boundaryChar
        };

        return alreadyEnded ? candidate : candidate + boundaryChar;
    }

    private async Task TriggerTransformAsync(
        TransformAction action,
        bool fromAutoTrigger = false,
        string? overrideBufferText = null,
        char? trailingBoundaryChar = null,
        bool trailingEnter = false,
        long? triggerTimestamp = null)
    {
        var timing = new ClientTransformTiming(triggerTimestamp ?? Stopwatch.GetTimestamp());
        long inputRevision = _inputRevision;
        CancelAutoPauseTimer();
        CancelInFlight();
        _activeSession = null;

        var targetWindow = Win32Api.GetForegroundWindow();
        var caretRect = Win32Api.GetCaretScreenRect();
        var config = ConfigStore.Shared.Config.Clone();

        if (await Task.Run(() => LocalPrivacyGate.BlocksForeground(targetWindow)) ||
            Win32Api.GetForegroundWindow() != targetWindow || _inputRevision != inputRevision)
            return;

        string? grabbedText = null;
        bool fromSelection = false;

        if (overrideBufferText != null)
        {
            grabbedText = overrideBufferText;
            fromSelection = false;
        }
        else if (fromAutoTrigger)
        {
            var rawBuffer = _shadowBuffer.ToString();
            if (!string.IsNullOrWhiteSpace(rawBuffer))
            {
                grabbedText = rawBuffer;
                fromSelection = false;
            }
        }
        else
        {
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
        }

        if (string.IsNullOrWhiteSpace(grabbedText))
        {
            if (!fromAutoTrigger)
            {
                ShowError?.Invoke("未检测到可转换的文本，请先输入拼音或选中内容", caretRect, 2.2);
            }
            return;
        }

        var cts = new CancellationTokenSource();
        _inFlightCts = cts;
        var token = cts.Token;

        ShowLoading?.Invoke(action, "", caretRect);

        try
        {
            var appCategory = await Task.Run(() => WindowsAppCategory.ForWindow(targetWindow), token);
            var reused = action == TransformAction.Convert && config.EnablePausePreview
                ? PausePreview.Shared.Take(grabbedText, targetWindow, "win-hook") : null;
            if (reused != null) timing = reused.Timing;
            var result = await (reused?.Result.WaitAsync(token) ?? HostClient.Shared.StreamTimedTransformAsync(
                grabbedText,
                action,
                config,
                partials =>
                {
                    if (token.IsCancellationRequested || _inFlightCts != cts) return;
                    var primary = partials.FirstOrDefault() ?? "";
                    ShowLoading?.Invoke(action, primary, caretRect);
                },
                token,
                clientTag: "win-hook",
                appCategory: appCategory,
                timing: timing));

            if (token.IsCancellationRequested || _inFlightCts != cts) return;

            if (Win32Api.GetForegroundWindow() != targetWindow || _inputRevision != inputRevision)
            {
                _inFlightCts = null;
                HideHud?.Invoke();
                return;
            }

            _inFlightCts = null;

            var finalCandidates = trailingBoundaryChar.HasValue
                ? result.Candidates.Select(c => AppendBoundaryPunctuationIfNeeded(c, trailingBoundaryChar.Value)).ToList()
                : result.Candidates;

            var primaryResult = finalCandidates[0];

            var insertionTimestamp = await TextInjector.ReplaceTextAsync(
                backspacesToDelete: fromSelection ? 0 : grabbedText.Length,
                newText: primaryResult,
                replaceSelection: fromSelection);

            if (insertionTimestamp == null) { HideHud?.Invoke(); return; }
            var sample = insertionTimestamp is long timestamp ? timing.Complete(timestamp) : null;

            if (trailingEnter)
            {
                TextInjector.SendVirtualKey(Win32Api.VK_RETURN);
            }

            _shadowBuffer.Clear();

            var originalForRevert = trailingBoundaryChar.HasValue
                ? grabbedText + trailingBoundaryChar.Value
                : grabbedText;

            var session = new ActiveSession
            {
                SourceWindow = targetWindow,
                RequestId = result.RequestId,
                RequestConfig = config,
                Timing = sample,
                Action = action,
                OriginalText = originalForRevert,
                Candidates = finalCandidates,
                SelectedIndex = 0,
                CurrentCharCount = primaryResult.Length + (trailingEnter ? 1 : 0),
                TrailingEnter = trailingEnter,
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
        if (await TextInjector.ReplaceTextAsync(session.CurrentCharCount, chosen, replaceSelection: false) == null) return;
        if (session.TrailingEnter)
        {
            TextInjector.SendVirtualKey(Win32Api.VK_RETURN);
        }

        session.SelectedIndex = index;
        session.CurrentCharCount = chosen.Length + (session.TrailingEnter ? 1 : 0);
        ShowReady?.Invoke(session);
    }

    private async Task RevertSessionAsync()
    {
        var session = _activeSession;
        if (session == null) return;

        _activeSession = null;
        HideHud?.Invoke();

        if (await TextInjector.ReplaceTextAsync(session.CurrentCharCount, session.OriginalText, replaceSelection: false) != null)
            Report(session, reverted: true);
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

using System.Diagnostics;
using System.IO;
using System.IO.Pipes;
using System.Security.AccessControl;
using System.Security.Principal;
using System.Text;
using System.Text.Encodings.Web;
using System.Text.Json;
using TypeFlow.Native;

namespace TypeFlow.Core;

/// <summary>
/// Named Pipe IPC server bridging the out-of-process TypeFlow TSF text service DLL
/// (including AppContainer / UWP processes such as Edge and modern Notepad) with the
/// TypeFlow Windows daemon.
/// </summary>
public sealed partial class TsfIpcServer : IDisposable
{
    public const string DefaultPipeName = "TypeFlow_TSF_IPC";

    public static TsfIpcServer Shared { get; } = new();
    internal CompatibilityDiagnostics Diagnostics { get; }

    private static readonly TimeSpan TransformTimeout = TimeSpan.FromSeconds(35);
    private const int MaxPendingCommitTimings = 64;
    private static readonly UTF8Encoding Utf8NoBom = new(encoderShouldEmitUTF8Identifier: false);
    private static readonly JsonSerializerOptions ResponseJsonOptions = new()
    {
        Encoder = JavaScriptEncoder.UnsafeRelaxedJsonEscaping
    };

    private readonly string _pipeName;
    private readonly object _lifecycleLock = new();
    private readonly object _stateLock = new();
    private readonly Dictionary<string, PendingCommitTiming> _pendingCommitTimings = new();

    private sealed record PendingCommitTiming(ClientTransformTiming Timing, TypeFlowConfig Config, long ExpiresAt);

    private CancellationTokenSource? _cts;
    private Task? _acceptLoopTask;
    private NamedPipeServerStream? _pendingServerPipe;
    private bool _running;

    private bool _isTsfActive;
    private IntPtr _activeFocusHwnd;
    private IntPtr _activeTsfMsgHwnd;
    private uint _activePid;
    private DateTime _lastFocusUtc = DateTime.MinValue;
    private ActiveSession? _activeTsfSession;
    private long _transformSeq, _focusSequence;

    public event Action<TransformAction, string, System.Drawing.Rectangle>? ShowLoading;
    public event Action<ActiveSession>? ShowReady;
    public event Action<string, System.Drawing.Rectangle, double>? ShowError;
    public event Action? HideHud;

    public TsfIpcServer(string pipeName = DefaultPipeName)
        : this(pipeName, FocusedWindow, OwnsFocusedWindow, RimeEngine.Shared) { }

    internal TsfIpcServer(string pipeName, Func<nint> focusedWindow,
        Func<nint, nint, uint, bool> ownsFocusedWindow, RimeEngine rime,
        CompatibilityDiagnostics? diagnostics = null)
    {
        _pipeName = string.IsNullOrWhiteSpace(pipeName) ? DefaultPipeName : pipeName;
        _focusedWindow = focusedWindow;
        _ownsFocusedWindow = ownsFocusedWindow;
        _rime = rime;
        Diagnostics = diagnostics ?? new(() =>
        {
            var window = _focusedWindow();
            Win32Api.GetWindowThreadProcessId(window, out var pid);
            return (window, pid);
        });
    }

    public string PipeName => _pipeName;

    public bool IsRunning
    {
        get
        {
            lock (_lifecycleLock)
            {
                return _running;
            }
        }
    }

    public bool IsTsfActive
    {
        get
        {
            lock (_stateLock)
            {
                return _isTsfActive;
            }
        }
    }

    public IntPtr ActiveFocusHwnd
    {
        get
        {
            lock (_stateLock)
            {
                return _activeFocusHwnd;
            }
        }
    }

    public IntPtr ActiveTsfMsgHwnd
    {
        get
        {
            lock (_stateLock)
            {
                return _activeTsfMsgHwnd;
            }
        }
    }

    public uint ActivePid
    {
        get
        {
            lock (_stateLock)
            {
                return _activePid;
            }
        }
    }

    public DateTime LastFocusUtc
    {
        get
        {
            lock (_stateLock)
            {
                return _lastFocusUtc;
            }
        }
    }

    public void Start()
    {
        lock (_lifecycleLock)
        {
            if (_running)
            {
                return;
            }

            _cts = new CancellationTokenSource();
            _running = true;
            var token = _cts.Token;
            _acceptLoopTask = Task.Run(() => AcceptLoopAsync(token), CancellationToken.None);
        }
    }

    public void Stop()
    {
        Task? loopTask;
        CancellationTokenSource? cts;
        NamedPipeServerStream? pendingPipe;

        lock (_lifecycleLock)
        {
            if (!_running)
            {
                ClearFocusState();
                return;
            }

            _running = false;
            cts = _cts;
            _cts = null;
            loopTask = _acceptLoopTask;
            _acceptLoopTask = null;
            pendingPipe = _pendingServerPipe;
            _pendingServerPipe = null;
        }

        ClearFocusState();

        try
        {
            cts?.Cancel();
        }
        catch
        {
            // Ignore cancellation errors during shutdown.
        }

        try
        {
            pendingPipe?.Dispose();
        }
        catch
        {
            // Ignore dispose errors during shutdown.
        }

        if (loopTask != null)
        {
            try
            {
                loopTask.Wait(TimeSpan.FromSeconds(2));
            }
            catch
            {
                // Ignore loop teardown errors.
            }
        }

        try
        {
            cts?.Dispose();
        }
        catch
        {
            // Ignore dispose errors.
        }
    }

    public void Dispose() => Stop();

    /// <summary>
    /// Returns true only when TypeFlow TSF is currently active and its message window handle is valid.
    /// </summary>
    internal bool SendCandidateCommand(int index)
    {
        lock (_stateLock)
        {
            if (_activeTsfSession == null || !TryGetActiveTsfMsgHwnd(out var hwnd)) return false;
            if (index >= -1 && index < _activeTsfSession.Candidates.Count)
                Win32Api.PostMessage(hwnd, Win32Api.WM_APP + 0x104, (IntPtr)(index + 1), IntPtr.Zero);
            return true;
        }
    }

    public bool TryGetActiveTsfMsgHwnd(out IntPtr msgHwnd)
    {
        IntPtr candidate;
        bool active;

        lock (_stateLock)
        {
            active = _isTsfActive;
            candidate = _activeTsfMsgHwnd;
        }

        if (!active || candidate == IntPtr.Zero)
        {
            msgHwnd = IntPtr.Zero;
            return false;
        }

        if (!Win32Api.IsWindow(candidate))
        {
            lock (_stateLock)
            {
                if (_activeTsfMsgHwnd == candidate)
                {
                    _isTsfActive = false;
                    _activeFocusHwnd = IntPtr.Zero;
                    _activeTsfMsgHwnd = IntPtr.Zero;
                    _activePid = 0;
                }
            }

            msgHwnd = IntPtr.Zero;
            return false;
        }

        msgHwnd = candidate;
        return true;
    }

    private void ClearFocusState()
    {
        bool hadSession;
        lock (_stateLock)
        {
            _isTsfActive = false;
            _activeFocusHwnd = IntPtr.Zero;
            _activeTsfMsgHwnd = IntPtr.Zero;
            _activePid = 0;
            _lastFocusUtc = DateTime.MinValue;
            ResetLocal();
            localMode = false;
            hadSession = _activeTsfSession != null;
            _activeTsfSession = null;
            _pendingCommitTimings.Clear();
        }

        if (hadSession)
        {
            HideHud?.Invoke();
        }
    }

    private static PipeSecurity CreatePipeSecurity()
    {
        var security = new PipeSecurity();

        using var identity = WindowsIdentity.GetCurrent();
        if (identity.User != null)
        {
            security.AddAccessRule(new PipeAccessRule(
                identity.User,
                PipeAccessRights.FullControl,
                AccessControlType.Allow));
        }

        // ALL APPLICATION PACKAGES (AppContainer / UWP sandboxed apps like Edge & modern Notepad)
        var allAppPackagesSid = new SecurityIdentifier("S-1-15-2-1");
        security.AddAccessRule(new PipeAccessRule(
            allAppPackagesSid,
            PipeAccessRights.ReadWrite,
            AccessControlType.Allow));

        var authenticatedUsersSid = new SecurityIdentifier(WellKnownSidType.AuthenticatedUserSid, null);
        security.AddAccessRule(new PipeAccessRule(
            authenticatedUsersSid,
            PipeAccessRights.ReadWrite,
            AccessControlType.Allow));

        return security;
    }

    private NamedPipeServerStream CreateServerPipe(PipeSecurity pipeSecurity)
    {
        return NamedPipeServerStreamAcl.Create(
            _pipeName,
            PipeDirection.InOut,
            NamedPipeServerStream.MaxAllowedServerInstances,
            PipeTransmissionMode.Byte,
            PipeOptions.Asynchronous,
            inBufferSize: 64 * 1024,
            outBufferSize: 64 * 1024,
            pipeSecurity: pipeSecurity);
    }

    private async Task AcceptLoopAsync(CancellationToken ct)
    {
        var pipeSecurity = CreatePipeSecurity();
        NamedPipeServerStream? standby = null;

        while (!ct.IsCancellationRequested)
        {
            NamedPipeServerStream? serverPipe = null;
            try
            {
                serverPipe = standby ?? CreateServerPipe(pipeSecurity);
                standby = null;

                lock (_lifecycleLock)
                {
                    if (!_running || ct.IsCancellationRequested)
                    {
                        serverPipe.Dispose();
                        return;
                    }
                    _pendingServerPipe = serverPipe;
                }

                await serverPipe.WaitForConnectionAsync(ct).ConfigureAwait(false);

                lock (_lifecycleLock)
                {
                    if (_pendingServerPipe == serverPipe)
                    {
                        _pendingServerPipe = null;
                    }
                }

                // A TSF click has two back-to-back requests: fetch the command,
                // then apply it to the same page. Publish the next instance before
                // the current handler can reply and close the last pipe handle.
                // Never retry a key that might already have been processed.
                try { standby = CreateServerPipe(pipeSecurity); }
                catch (IOException) { /* Service this connection even at the instance limit. */ }
                var connectedPipe = serverPipe;
                serverPipe = null;
                _ = Task.Run(() => HandleClientAsync(connectedPipe, ct), CancellationToken.None);
            }
            catch (OperationCanceledException)
            {
                serverPipe?.Dispose();
                break;
            }
            catch (ObjectDisposedException)
            {
                serverPipe?.Dispose();
                if (ct.IsCancellationRequested)
                {
                    break;
                }
            }
            catch (IOException)
            {
                serverPipe?.Dispose();
                if (ct.IsCancellationRequested)
                {
                    break;
                }
                await DelayQuietlyAsync(50, ct).ConfigureAwait(false);
            }
            catch
            {
                serverPipe?.Dispose();
                if (ct.IsCancellationRequested)
                {
                    break;
                }
                await DelayQuietlyAsync(100, ct).ConfigureAwait(false);
            }
        }
        standby?.Dispose();
    }

    private async Task HandleClientAsync(NamedPipeServerStream pipe, CancellationToken serverCt)
    {
        using (pipe)
        {
            try
            {
                using var reader = new StreamReader(
                    pipe,
                    Utf8NoBom,
                    detectEncodingFromByteOrderMarks: false,
                    bufferSize: 4096,
                    leaveOpen: true);
                using var writer = new StreamWriter(
                    pipe,
                    Utf8NoBom,
                    bufferSize: 4096,
                    leaveOpen: true)
                {
                    NewLine = "\n",
                    AutoFlush = true
                };

                var line = await reader.ReadLineAsync(serverCt).ConfigureAwait(false);
                if (string.IsNullOrWhiteSpace(line))
                {
                    return;
                }

                var responseJson = await ProcessMessageAsync(line, pipe, serverCt).ConfigureAwait(false);
                await writer.WriteLineAsync(responseJson.AsMemory(), serverCt).ConfigureAwait(false);
                await writer.FlushAsync(serverCt).ConfigureAwait(false);

                try
                {
                    pipe.WaitForPipeDrain();
                }
                catch
                {
                    // Client may close immediately after reading the response line.
                }
            }
            catch
            {
                // Best-effort short connection handling; never crash the daemon.
            }
        }
    }

    private async Task<string> ProcessMessageAsync(string rawJson, NamedPipeServerStream pipe, CancellationToken ct)
    {
        try
        {
            using var doc = JsonDocument.Parse(rawJson);
            var root = doc.RootElement;
            if (root.ValueKind != JsonValueKind.Object)
            {
                return SerializeError("IPC message must be a JSON object");
            }

            var type = GetStringProperty(root, "type");
            if (type == "takeCommand") return TakeCommand(root, pipe);
            if (type == "localMode") return QueryLocalMode(root, pipe);
            if (type == "local") return HandleLocal(root, pipe);
            if (string.Equals(type, "focus", StringComparison.OrdinalIgnoreCase))
            {
                if (!Win32Api.GetNamedPipeClientProcessId(pipe.SafePipeHandle, out uint caller) ||
                    caller != GetUInt32Property(root, "pid")) return "{}";
                return HandleFocusMessage(root);
            }

            if (string.Equals(type, "transform", StringComparison.OrdinalIgnoreCase) || type == "preview")
            {
                return await HandleTransformMessageAsync(root, ct).ConfigureAwait(false);
            }

            if (string.Equals(type, "feedback", StringComparison.OrdinalIgnoreCase))
            {
                return HandleFeedbackMessage(root);
            }

            if (string.Equals(type, "transform_commit", StringComparison.OrdinalIgnoreCase))
            {
                return HandleTransformCommitMessage(root);
            }

            if (string.Equals(type, "hud", StringComparison.OrdinalIgnoreCase))
            {
                return HandleHudMessage(root);
            }

            return SerializeError($"Unsupported message type: {type ?? "(null)"}");
        }
        catch (JsonException ex)
        {
            return SerializeError($"Invalid JSON payload: {ex.Message}");
        }
        catch (Exception ex)
        {
            return SerializeError(ex.Message);
        }
    }

    private void ActivateFocus(nint hwnd, nint service, uint pid, long seq)
    {
        if (hwnd != _activeFocusHwnd || service != _activeTsfMsgHwnd) ResetLocal();
        _focusSequence = Math.Max(seq, _focusSequence);
        _isTsfActive = true;
        _activeFocusHwnd = hwnd;
        _activeTsfMsgHwnd = service;
        _activePid = pid;
        _lastFocusUtc = DateTime.UtcNow;
        UpdateLocalMode();
    }

    private string HandleFocusMessage(JsonElement root)
    {
        bool active = GetBoolProperty(root, "active", defaultValue: false);
        IntPtr hwnd = GetHandleProperty(root, "hwnd");
        IntPtr msgHwnd = GetHandleProperty(root, "msgHwnd");
        uint pid = GetUInt32Property(root, "pid");

        bool shouldHideHud = false;
        long seq = GetTimestampProperty(root, "seq");
        lock (_stateLock)
        {
            if (seq > 0 && seq <= _focusSequence) return "{\"ok\":true}";
            if (active)
            {
                // A background document can also report focus while the foreground editor is idle.
                if (_isTsfActive && _activeFocusHwnd != 0 && msgHwnd != _activeTsfMsgHwnd &&
                    _focusedWindow() == _activeFocusHwnd &&
                    (hwnd != _activeFocusHwnd || !_ownsFocusedWindow(hwnd, msgHwnd, pid)))
                    return "{\"ok\":true}";
                ActivateFocus(hwnd, msgHwnd, pid, seq);
                Diagnostics.Observe(CompatibilitySignal.Focus, hwnd, pid, msgHwnd);
            }
            // Focus notifications are edges, not heartbeats. A different TSF instance
            // being torn down cannot expire the current editor's focus, even after hours.
            else if (msgHwnd != 0 && msgHwnd == _activeTsfMsgHwnd && pid == _activePid)
            {
                _focusSequence = Math.Max(seq, _focusSequence);
                ResetLocal();
                _isTsfActive = false;
                _activeFocusHwnd = IntPtr.Zero;
                _activeTsfMsgHwnd = IntPtr.Zero;
                _activePid = 0;
                _lastFocusUtc = DateTime.UtcNow;
                if (_activeTsfSession != null)
                {
                    _activeTsfSession = null;
                    shouldHideHud = true;
                }
            }
        }

        if (shouldHideHud)
        {
            HideHud?.Invoke();
        }

        return "{\"ok\":true}";
    }

    private async Task<string> HandleTransformMessageAsync(JsonElement root, CancellationToken ct)
    {
        var text = GetStringProperty(root, "text");
        if (string.IsNullOrWhiteSpace(text))
        {
            return SerializeError("输入文本为空");
        }

        var actionName = GetStringProperty(root, "action");
        var action = ParseAction(actionName);
        var caretRect = ParseCaretRect(root);
        var sourceWindow = GetHandleProperty(root, "hwnd");
        if (await Task.Run(() => LocalPrivacyGate.BlocksForeground(sourceWindow), ct).ConfigureAwait(false))
            return SerializeError("当前输入框受本地隐私保护");
        if (GetStringProperty(root, "type") == "preview")
        {
            var settings = ConfigStore.Shared.Config.Clone();
            if (settings.IsEnabled && settings.EnablePausePreview)
                PausePreview.Shared.Start(text, sourceWindow, "win-tsf", settings);
            return "{\"ok\":true}";
        }
        var appCategory = WindowsAppCategory.ForWindow(sourceWindow);
        var triggerTimestamp = GetTimestampProperty(root, "triggerTimestamp");
        var now = Stopwatch.GetTimestamp();
        var timing = triggerTimestamp > 0 && triggerTimestamp <= now &&
            Stopwatch.GetElapsedTime(triggerTimestamp, now) <= TransformTimeout
            ? new ClientTransformTiming(triggerTimestamp)
            : null;
        var config = ConfigStore.Shared.Config.Clone();
        var mySeq = Interlocked.Increment(ref _transformSeq);

        lock (_stateLock)
        {
            _activeTsfSession = null;
        }

        ShowLoading?.Invoke(action, text, caretRect);

        using var linkedCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
        linkedCts.CancelAfter(TransformTimeout);

        try
        {
            var reused = action == TransformAction.Convert && config.EnablePausePreview
                ? PausePreview.Shared.Take(text, sourceWindow, "win-tsf") : null;
            if (reused != null) timing = reused.Timing;
            var result = await (reused?.Result.WaitAsync(linkedCts.Token) ?? HostClient.Shared.StreamTimedTransformAsync(
                text,
                action,
                config,
                onPartial: partials =>
                {
                    if (Volatile.Read(ref _transformSeq) != mySeq) return;
                    var primary = partials.Count > 0 ? partials[0] : null;
                    if (!string.IsNullOrEmpty(primary))
                    {
                        ShowLoading?.Invoke(action, $"{text} → {primary}", caretRect);
                    }
                },
                linkedCts.Token,
                clientTag: "win-tsf",
                appCategory: appCategory,
                timing: timing)).ConfigureAwait(false);

            var primaryText = result.Candidates.Count > 0 ? result.Candidates[0] : "";
            var session = new ActiveSession
            {
                RequestId = result.RequestId,
                RequestConfig = config,
                SourceWindow = sourceWindow,
                Action = action,
                OriginalText = text,
                Candidates = result.Candidates,
                SelectedIndex = 0,
                CurrentCharCount = primaryText.Length,
                TrailingEnter = false,
                CaretRect = caretRect,
                LatencyMs = result.TotalMs
            };

            if (Volatile.Read(ref _transformSeq) == mySeq)
            {
                lock (_stateLock)
                {
                    _activeTsfSession = session;
                }
                ShowReady?.Invoke(CloneSession(session));
            }

            var payload = new Dictionary<string, object?>
            {
                ["ok"] = true,
                ["text"] = primaryText,
                ["candidates"] = result.Candidates,
                ["latencyMs"] = result.TotalMs,
                ["requestId"] = result.RequestId
            };
            if (config.EnableAiFeedback && LearningPolicy.AllowsApp(config, WindowsAppCategory.ProcessName(sourceWindow)) &&
                LearningPolicy.AllowsText(config, text, primaryText) && timing != null && !linkedCts.IsCancellationRequested &&
                !string.IsNullOrWhiteSpace(result.RequestId) && TryTrackCommit(result.RequestId, timing, config))
            {
                payload["timingTracked"] = true;
            }
            return JsonSerializer.Serialize(payload, ResponseJsonOptions);
        }
        catch (OperationCanceledException) when (!ct.IsCancellationRequested)
        {
            const string timeoutMsg = "转换请求超时";
            if (Volatile.Read(ref _transformSeq) == mySeq)
            {
                ShowError?.Invoke(timeoutMsg, caretRect, 3.0);
            }
            return SerializeError(timeoutMsg);
        }
        catch (Exception ex)
        {
            if (Volatile.Read(ref _transformSeq) == mySeq)
            {
                ShowError?.Invoke(ex.Message, caretRect, 3.0);
            }
            return SerializeError(ex.Message);
        }
    }

    private bool TryTrackCommit(string requestId, ClientTransformTiming timing, TypeFlowConfig config)
    {
        var now = Stopwatch.GetTimestamp();
        var expiresAt = now + (long)(TransformTimeout.TotalSeconds * Stopwatch.Frequency);

        lock (_stateLock)
        {
            foreach (var (id, pending) in _pendingCommitTimings)
            {
                if (pending.ExpiresAt <= now) _pendingCommitTimings.Remove(id);
            }

            return _pendingCommitTimings.Count < MaxPendingCommitTimings &&
                _pendingCommitTimings.TryAdd(requestId, new PendingCommitTiming(timing, config, expiresAt));
        }
    }

    private string HandleTransformCommitMessage(JsonElement root)
    {
        var requestId = GetStringProperty(root, "requestId");
        var committedTimestamp = GetTimestampProperty(root, "committedTimestamp");
        var now = Stopwatch.GetTimestamp();
        if (string.IsNullOrWhiteSpace(requestId) || committedTimestamp <= 0 || committedTimestamp > now)
        {
            return "{\"ok\":true}";
        }

        PendingCommitTiming? pending;
        lock (_stateLock)
        {
            _pendingCommitTimings.Remove(requestId, out pending);
        }

        if (pending != null && pending.ExpiresAt > now && pending.Timing.Complete(committedTimestamp) is { } sample)
        {
            _ = HostClient.Shared.SendTimingAsync(pending.Config, requestId, sample);
        }
        return "{\"ok\":true}";
    }

    private string HandleFeedbackMessage(JsonElement root)
    {
        var requestId = GetStringProperty(root, "requestId") ?? "";
        var outcome = GetStringProperty(root, "outcome") ?? "";
        var selectedIndex = GetInt32Property(root, "selectedIndex", defaultValue: 0);
        var original = GetStringProperty(root, "original") ?? "";
        var rejected = GetStringProperty(root, "rejected") ?? "";
        var accepted = GetStringProperty(root, "accepted") ?? "";

        if (!string.IsNullOrWhiteSpace(outcome))
        {
            ActiveSession? session;
            lock (_stateLock) session = _activeTsfSession;
            if (session?.RequestConfig == null || session.RequestId != requestId || session.OriginalText != original ||
                selectedIndex < 0 || selectedIndex >= session.Candidates.Count ||
                outcome != "reverted" && (session.Candidates[selectedIndex] != accepted || session.Candidates[0] != rejected))
                return "{\"ok\":true}";
            _ = HostClient.Shared.SendFeedbackAsync(session.RequestConfig, requestId, outcome, selectedIndex,
                original, rejected, accepted, sourceWindow: session.SourceWindow);

            if (string.Equals(outcome, "accepted_first", StringComparison.OrdinalIgnoreCase)
                || string.Equals(outcome, "accepted_other", StringComparison.OrdinalIgnoreCase)
                || string.Equals(outcome, "reverted", StringComparison.OrdinalIgnoreCase))
            {
                lock (_stateLock)
                {
                    if (_activeTsfSession != session) return "{\"ok\":true}";
                    _activeTsfSession = null;
                }
                HideHud?.Invoke();
            }
        }

        return "{\"ok\":true}";
    }

    private string HandleHudMessage(JsonElement root)
    {
        var action = GetStringProperty(root, "action");
        if (string.Equals(action, "hide", StringComparison.OrdinalIgnoreCase))
        {
            lock (_stateLock)
            {
                _activeTsfSession = null;
            }
            HideHud?.Invoke();
            return "{\"ok\":true}";
        }

        if (string.Equals(action, "select", StringComparison.OrdinalIgnoreCase))
        {
            int index = GetInt32Property(root, "index", defaultValue: -1);
            ActiveSession? snapshot = null;
            lock (_stateLock)
            {
                if (_activeTsfSession != null && index >= 0 && index < _activeTsfSession.Candidates.Count)
                {
                    _activeTsfSession.SelectedIndex = index;
                    snapshot = CloneSession(_activeTsfSession);
                }
            }

            if (snapshot != null)
            {
                ShowReady?.Invoke(snapshot);
            }
            return "{\"ok\":true}";
        }

        return "{\"ok\":true}";
    }

    private static ActiveSession CloneSession(ActiveSession source) => new()
    {
        Action = source.Action,
        OriginalText = source.OriginalText,
        Candidates = [.. source.Candidates],
        SelectedIndex = source.SelectedIndex,
        CurrentCharCount = source.CurrentCharCount,
        TrailingEnter = source.TrailingEnter,
        CaretRect = source.CaretRect,
        LatencyMs = source.LatencyMs
    };

    private static System.Drawing.Rectangle ParseCaretRect(JsonElement root)
    {
        if (TryGetPropertyIgnoreCase(root, "caretRect", out var rectObj) && rectObj.ValueKind == JsonValueKind.Object)
        {
            int x = GetInt32Property(rectObj, "x", defaultValue: 0);
            int y = GetInt32Property(rectObj, "y", defaultValue: 0);
            int w = GetInt32Property(rectObj, "w", defaultValue: 0);
            int h = GetInt32Property(rectObj, "h", defaultValue: 0);

            if (w > 0 || h > 0 || x != 0 || y != 0)
            {
                return new System.Drawing.Rectangle(x, y, Math.Max(2, w), Math.Max(18, h));
            }
        }

        return Win32Api.GetCaretScreenRect();
    }

    private static TransformAction ParseAction(string? raw)
    {
        if (string.Equals(raw, "polish", StringComparison.OrdinalIgnoreCase))
        {
            return TransformAction.Polish;
        }
        if (string.Equals(raw, "translate", StringComparison.OrdinalIgnoreCase))
        {
            return TransformAction.Translate;
        }
        return TransformAction.Convert;
    }

    private static string SerializeError(string message)
    {
        var payload = new Dictionary<string, object?>
        {
            ["ok"] = false,
            ["error"] = string.IsNullOrWhiteSpace(message) ? "Unknown error" : message
        };
        return JsonSerializer.Serialize(payload, ResponseJsonOptions);
    }

    private static string? GetStringProperty(JsonElement obj, string name)
    {
        if (TryGetPropertyIgnoreCase(obj, name, out var prop) && prop.ValueKind == JsonValueKind.String)
        {
            return prop.GetString();
        }
        return null;
    }

    private static bool GetBoolProperty(JsonElement obj, string name, bool defaultValue)
    {
        if (TryGetPropertyIgnoreCase(obj, name, out var prop))
        {
            if (prop.ValueKind == JsonValueKind.True) return true;
            if (prop.ValueKind == JsonValueKind.False) return false;
        }
        return defaultValue;
    }

    private static IntPtr GetHandleProperty(JsonElement obj, string name)
    {
        if (TryGetPropertyIgnoreCase(obj, name, out var prop))
        {
            if (prop.ValueKind == JsonValueKind.Number)
            {
                if (prop.TryGetInt64(out var signed))
                {
                    return new IntPtr(signed);
                }
                if (prop.TryGetUInt64(out var unsigned))
                {
                    return unchecked((IntPtr)(long)unsigned);
                }
            }
            else if (prop.ValueKind == JsonValueKind.String && long.TryParse(prop.GetString(), out var parsed))
            {
                return new IntPtr(parsed);
            }
        }
        return IntPtr.Zero;
    }

    private static uint GetUInt32Property(JsonElement obj, string name)
    {
        if (TryGetPropertyIgnoreCase(obj, name, out var prop) && prop.ValueKind == JsonValueKind.Number)
        {
            if (prop.TryGetUInt32(out var val))
            {
                return val;
            }
            if (prop.TryGetInt64(out var signed) && signed >= 0 && signed <= uint.MaxValue)
            {
                return (uint)signed;
            }
        }
        return 0;
    }

    private static int GetInt32Property(JsonElement obj, string name, int defaultValue)
    {
        if (TryGetPropertyIgnoreCase(obj, name, out var prop) && prop.ValueKind == JsonValueKind.Number)
        {
            if (prop.TryGetInt32(out var val))
            {
                return val;
            }
            if (prop.TryGetDouble(out var dbl) && !double.IsNaN(dbl) && !double.IsInfinity(dbl))
            {
                return (int)Math.Round(dbl);
            }
        }
        return defaultValue;
    }

    private static long GetTimestampProperty(JsonElement obj, string name)
    {
        return obj.TryGetProperty(name, out var prop) && prop.ValueKind == JsonValueKind.Number &&
            prop.TryGetInt64(out var timestamp) ? timestamp : 0;
    }

    private static bool TryGetPropertyIgnoreCase(JsonElement obj, string name, out JsonElement value)
    {
        if (obj.TryGetProperty(name, out value))
        {
            return true;
        }
        foreach (var prop in obj.EnumerateObject())
        {
            if (string.Equals(prop.Name, name, StringComparison.OrdinalIgnoreCase))
            {
                value = prop.Value;
                return true;
            }
        }
        value = default;
        return false;
    }

    private static async Task DelayQuietlyAsync(int ms, CancellationToken ct)
    {
        try
        {
            await Task.Delay(ms, ct).ConfigureAwait(false);
        }
        catch (OperationCanceledException)
        {
            // Shutting down.
        }
    }
}

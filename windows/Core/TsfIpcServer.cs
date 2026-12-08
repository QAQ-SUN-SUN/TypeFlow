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
public sealed class TsfIpcServer : IDisposable
{
    public const string DefaultPipeName = "TypeFlow_TSF_IPC";

    public static TsfIpcServer Shared { get; } = new();

    private static readonly TimeSpan FocusStaleTimeout = TimeSpan.FromSeconds(30);
    private static readonly TimeSpan TransformTimeout = TimeSpan.FromSeconds(35);
    private static readonly UTF8Encoding Utf8NoBom = new(encoderShouldEmitUTF8Identifier: false);
    private static readonly JsonSerializerOptions ResponseJsonOptions = new()
    {
        Encoder = JavaScriptEncoder.UnsafeRelaxedJsonEscaping
    };

    private readonly string _pipeName;
    private readonly object _lifecycleLock = new();
    private readonly object _stateLock = new();

    private CancellationTokenSource? _cts;
    private Task? _acceptLoopTask;
    private NamedPipeServerStream? _pendingServerPipe;
    private bool _running;

    private bool _isTsfActive;
    private IntPtr _activeFocusHwnd;
    private IntPtr _activeTsfMsgHwnd;
    private uint _activePid;
    private DateTime _lastFocusUtc = DateTime.MinValue;

    public TsfIpcServer(string pipeName = DefaultPipeName)
    {
        _pipeName = string.IsNullOrWhiteSpace(pipeName) ? DefaultPipeName : pipeName;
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
        lock (_stateLock)
        {
            _isTsfActive = false;
            _activeFocusHwnd = IntPtr.Zero;
            _activeTsfMsgHwnd = IntPtr.Zero;
            _activePid = 0;
            _lastFocusUtc = DateTime.MinValue;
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

        while (!ct.IsCancellationRequested)
        {
            NamedPipeServerStream? serverPipe = null;
            try
            {
                serverPipe = CreateServerPipe(pipeSecurity);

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

                var responseJson = await ProcessMessageAsync(line, serverCt).ConfigureAwait(false);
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

    private async Task<string> ProcessMessageAsync(string rawJson, CancellationToken ct)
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
            if (string.Equals(type, "focus", StringComparison.OrdinalIgnoreCase))
            {
                return HandleFocusMessage(root);
            }

            if (string.Equals(type, "transform", StringComparison.OrdinalIgnoreCase))
            {
                return await HandleTransformMessageAsync(root, ct).ConfigureAwait(false);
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

    private string HandleFocusMessage(JsonElement root)
    {
        bool active = GetBoolProperty(root, "active", defaultValue: false);
        IntPtr hwnd = GetHandleProperty(root, "hwnd");
        IntPtr msgHwnd = GetHandleProperty(root, "msgHwnd");
        uint pid = GetUInt32Property(root, "pid");
        var nowUtc = DateTime.UtcNow;

        lock (_stateLock)
        {
            if (active)
            {
                _isTsfActive = true;
                _activeFocusHwnd = hwnd;
                _activeTsfMsgHwnd = msgHwnd;
                _activePid = pid;
                _lastFocusUtc = nowUtc;
            }
            else
            {
                bool matchesCurrent = msgHwnd == IntPtr.Zero
                    || _activeTsfMsgHwnd == IntPtr.Zero
                    || msgHwnd == _activeTsfMsgHwnd;
                bool currentInvalid = _activeTsfMsgHwnd != IntPtr.Zero && !Win32Api.IsWindow(_activeTsfMsgHwnd);
                bool timedOut = _lastFocusUtc != DateTime.MinValue && (nowUtc - _lastFocusUtc) > FocusStaleTimeout;

                if (matchesCurrent || currentInvalid || timedOut)
                {
                    _isTsfActive = false;
                    _activeFocusHwnd = IntPtr.Zero;
                    _activeTsfMsgHwnd = IntPtr.Zero;
                    _activePid = 0;
                    _lastFocusUtc = nowUtc;
                }
            }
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
        var config = ConfigStore.Shared.Config.Clone();

        using var linkedCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
        linkedCts.CancelAfter(TransformTimeout);

        try
        {
            var result = await HostClient.Shared.StreamTransformAsync(
                text,
                action,
                config,
                onPartial: null,
                linkedCts.Token).ConfigureAwait(false);

            var primaryText = result.Candidates.Count > 0 ? result.Candidates[0] : "";
            var payload = new Dictionary<string, object?>
            {
                ["ok"] = true,
                ["text"] = primaryText,
                ["candidates"] = result.Candidates,
                ["latencyMs"] = result.TotalMs
            };
            return JsonSerializer.Serialize(payload, ResponseJsonOptions);
        }
        catch (OperationCanceledException) when (!ct.IsCancellationRequested)
        {
            return SerializeError("转换请求超时");
        }
        catch (Exception ex)
        {
            return SerializeError(ex.Message);
        }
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

using System.IO;
using System.IO.Pipes;
using System.Text.Json;
using TypeFlow.Native;

namespace TypeFlow.Core;

public sealed partial class TsfIpcServer
{
    // A notification is only a wake-up. The owning TSF thread has to present
    // its full 64-bit session and page numbers before it can consume a command.
    private const int CancelComposition = -1;
    // WM_TYPEFLOW_TAKE_COMMAND in TextService.h. 0x108 belongs to host UI actions.
    private const uint WakeCommand = Win32Api.WM_APP + 0x109;
    private bool commandCapable, modePostFailed;
    private int? pendingCommand;
    private EventWaitHandle? commandSignal;
    private string signalId = "";

    private string PrepareCommandPage(bool capable)
    {
        commandCapable = capable;
        if (!capable) return "";
        if (commandSignal != null) return signalId;
        if (!modePostFailed) return "";
        // Only elevated/blocked windows need a second wake mechanism. The
        // client opens the event with SYNCHRONIZE access, never write access.
        var id = Guid.NewGuid().ToString("N");
        try
        {
            commandSignal = new EventWaitHandle(false, EventResetMode.AutoReset,
                @"Local\TypeFlow.Cmd." + id, out bool created);
            if (created) return signalId = id;
            commandSignal.Dispose();
            commandSignal = null;
        }
        catch (Exception ex) when (ex is UnauthorizedAccessException or IOException or WaitHandleCannotBeOpenedException)
        {
            // Keyboard composition remains available even if a signal cannot be created.
        }
        return "";
    }

    private void DiscardCommand(bool endSession)
    {
        commandCapable = false;
        pendingCommand = null;
        if (endSession)
        {
            commandSignal?.Dispose();
            commandSignal = null;
            signalId = "";
        }
        else commandSignal?.Reset();
    }

    private void QueueCommand(int action)
    {
        if (pendingCommand.HasValue && action != CancelComposition) return;
        pendingCommand = action;
        if (commandSignal != null) commandSignal.Set();
        else if (!Win32Api.PostMessage(_activeTsfMsgHwnd, WakeCommand, 0, 0)) pendingCommand = null;
    }

    internal void ResetAfterPointerDown(nint service)
    {
        lock (_stateLock)
        {
            if (!_isTsfActive || service == 0 || _activeTsfMsgHwnd != service) return;
            if (commandCapable) QueueCommand(CancelComposition);
            else
            {
                // Legacy x64 reads LPARAM. x86 reconstructs QPC from both halves.
                long stamp = System.Diagnostics.Stopwatch.GetTimestamp();
                Win32Api.PostMessage(service, Win32Api.WM_APP + 0x107, (nint)(stamp >> 32), (nint)stamp);
            }
        }
    }

    private string TakeCommand(JsonElement root, NamedPipeServerStream pipe)
    {
        var hwnd = GetHandleProperty(root, "hwnd");
        var service = GetHandleProperty(root, "service");
        var epoch = GetTimestampProperty(root, "epoch");
        var seq = GetTimestampProperty(root, "seq");
        lock (_stateLock)
        {
            if (!_isTsfActive || hwnd == 0 || hwnd != _activeFocusHwnd || service != _activeTsfMsgHwnd ||
                !Win32Api.GetNamedPipeClientProcessId(pipe.SafePipeHandle, out uint pid) || pid != _activePid ||
                !_ownsFocusedWindow(hwnd, service, pid) || hwnd != _focusedWindow()) return "{}";
            if (!localMode) return "{\"ok\":true,\"command\":-1}";
            if (!commandCapable || pendingCommand is not int action ||
                !clock.Target.Matches(hwnd, service, epoch) || clock.Revision != seq) return "{}";
            pendingCommand = null;
            commandSignal?.Reset();
            if (commandSignal != null) Diagnostics.Observe(CompatibilitySignal.FallbackCommand, hwnd, pid, service);
            return JsonSerializer.Serialize(new { ok = true, command = action });
        }
    }
}

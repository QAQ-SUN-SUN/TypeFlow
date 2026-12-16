using System.Runtime.InteropServices;
using System.Text;
using TypeFlow.Core;

namespace TypeFlow.Native;

internal static class MinecraftWindow
{
    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern int GetWindowText(nint window, StringBuilder text, int capacity);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern nint FindWindowEx(nint parent, nint after, string className, string? title);

    [DllImport("user32.dll", EntryPoint = "SendMessageTimeoutW")]
    private static extern nint SendMessageTimeout(nint window, uint message, nint wParam,
        nint lParam, uint flags, uint timeout, out nuint result);

    internal static bool Matches(nint window, string process)
    {
        if (!MinecraftInput.IsJava(process)) return false;
        var name = new StringBuilder(64);
        var title = new StringBuilder(512);
        Win32Api.GetClassName(window, name, name.Capacity);
        GetWindowText(window, title, title.Capacity);
        return MinecraftInput.Matches(process, name.ToString(), title.ToString());
    }

    private static nint FindService(nint window, uint thread, uint pid)
    {
        bool Owned(nint hwnd) => Win32Api.GetWindowThreadProcessId(hwnd, out var owner) == thread && owner == pid;
        var server = TsfIpcServer.Shared;
        if (server.ActiveFocusHwnd == window && server.TryGetActiveTsfMsgHwnd(out var active) && Owned(active))
            return active;

        // Detaching the IME can drop TSF document focus while the service still
        // exists. Its message-only window can confirm the disabled state.
        nint service = 0;
        while ((service = FindWindowEx(-3, service, "TypeFlowTsfMsgWnd", null)) != 0)
            if (Owned(service)) return service;
        return 0;
    }

    // Run off the keyboard hook. IMM must be queried by the game's own thread.
    internal static (bool Caret, int Context) Probe(nint window)
    {
        var thread = Win32Api.GetWindowThreadProcessId(window, out var pid);
        var info = new Win32Api.GUITHREADINFO { cbSize = Marshal.SizeOf<Win32Api.GUITHREADINFO>() };
        if (thread == 0 || !Win32Api.GetGUIThreadInfo(thread, ref info) || info.hwndFocus != window)
            return default;
        var caret = info.hwndCaret == window && info.rcCaret.Bottom > info.rcCaret.Top;
        var service = FindService(window, thread, pid);
        const uint abortIfHungOrDestroyed = 0x0002 | 0x0020;
        if (service == 0 || SendMessageTimeout(service, Win32Api.WM_APP + 0x10A, 0, window,
            abortIfHungOrDestroyed, 30, out var result) == 0)
            return (caret, 0);
        return (caret, (int)result);
    }
}

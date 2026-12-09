using System.Diagnostics;

namespace TypeFlow.Native;

internal static class WindowsAppCategory
{
    public static string? ForWindow(IntPtr hwnd)
    {
        if (hwnd == IntPtr.Zero) return null;
        Win32Api.GetWindowThreadProcessId(hwnd, out var processId);
        if (processId == 0) return null;

        try
        {
            using var process = Process.GetProcessById((int)processId);
            return process.ProcessName.ToLowerInvariant() switch
            {
                "wechat" or "weixin" or "qq" or "feishu" or "dingtalk" or "teams" or "ms-teams" or
                    "slack" or "discord" or "telegram" or "whatsapp" => "chat",
                "winword" or "wps" or "wpp" or "et" or "excel" or "powerpnt" or "onenote" or
                    "notepad" or "wordpad" or "soffice.bin" => "document",
                "code" or "code - insiders" or "devenv" or "rider64" or "idea64" or "pycharm64" or
                    "webstorm64" or "sublime_text" or "cursor" => "code",
                "chrome" or "msedge" or "firefox" or "brave" or "opera" or "vivaldi" => "browser",
                _ => "other"
            };
        }
        catch
        {
            // The target may exit or be inaccessible. Category is optional.
            return null;
        }
    }
}

using System.Diagnostics;

namespace TypeFlow.Native;

public static class WindowsAppCategory
{
    public const string DefaultDevProcesses = "code, code - insiders, devenv, rider64, idea64, pycharm64, webstorm64, sublime_text, cursor, windowsterminal, wt, powershell, pwsh, cmd, wezterm-gui, alacritty, mintty, conhost, openconsole";
    private static string Normalize(string name)
    {
        var normalized = name.Trim().ToLowerInvariant();
        return normalized.EndsWith(".exe", StringComparison.Ordinal) ? normalized[..^4] : normalized;
    }
    public static bool IsDevelopmentApp(string name, string processes) =>
        processes.Split([',', ';', '\n'], StringSplitOptions.RemoveEmptyEntries).Any(item => Normalize(item) == Normalize(name));
    public static string? ForWindow(IntPtr hwnd) => ProcessName(hwnd) is { } name ? Classify(name) : null;
    public static string Classify(string name) => Normalize(name) switch
            {
                "wechat" or "weixin" or "qq" or "feishu" or "dingtalk" or "teams" or "ms-teams" or
                    "slack" or "discord" or "telegram" or "whatsapp" => "chat",
                "winword" or "wps" or "wpp" or "et" or "excel" or "powerpnt" or "onenote" or
                    "notepad" or "wordpad" or "soffice.bin" => "document",
                "code" or "code - insiders" or "devenv" or "rider64" or "idea64" or "pycharm64" or
                    "webstorm64" or "sublime_text" or "cursor" => "code",
                "windowsterminal" or "wt" or "powershell" or "pwsh" or "cmd" or "wezterm-gui" or
                    "alacritty" or "mintty" or "conhost" or "openconsole" or "windows terminal" => "terminal",
                "chrome" or "msedge" or "firefox" or "brave" or "opera" or "vivaldi" => "browser",
                _ => "other"
            };
    internal static string? ProcessName(IntPtr hwnd)
    {
        if (hwnd == IntPtr.Zero) return null;
        Win32Api.GetWindowThreadProcessId(hwnd, out var processId);
        if (processId == 0) return null;

        try
        {
            using var process = Process.GetProcessById((int)processId);
            return process.ProcessName.ToLowerInvariant();
        }
        catch
        {
            // The target may exit or be inaccessible. Category is optional.
            return null;
        }
    }
}

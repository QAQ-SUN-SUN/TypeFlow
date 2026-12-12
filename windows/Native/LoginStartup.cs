using Microsoft.Win32;
using System.IO;

namespace TypeFlow.Native;

internal static class LoginStartup
{
    private const string RunKey = @"Software\Microsoft\Windows\CurrentVersion\Run";
    private const string ValueName = "TypeFlow";
    private const string Argument = "--startup";

    internal static bool IsBackgroundLaunch(string[] args) =>
        args.Contains(Argument, StringComparer.OrdinalIgnoreCase);

    internal static string CommandFor(string? path)
    {
        if (string.IsNullOrEmpty(path) || !Path.IsPathFullyQualified(path) ||
            !string.Equals(Path.GetFileName(path), "TypeFlow.exe", StringComparison.OrdinalIgnoreCase))
            throw new InvalidOperationException("请从固定目录运行 TypeFlow.exe 后再启用自动启动。");

        var command = $"\"{path}\" {Argument}";
        if (command.Length > 260)
            throw new InvalidOperationException("路径过长，请将 TypeFlow 放在较短的路径下。");
        return command;
    }

    internal static bool IsEnabled()
    {
        using var key = Registry.CurrentUser.OpenSubKey(RunKey);
        return key?.GetValue(ValueName) is string value &&
            string.Equals(value, CommandFor(Environment.ProcessPath), StringComparison.OrdinalIgnoreCase);
    }

    internal static void SetEnabled(bool enabled)
    {
        using var key = Registry.CurrentUser.CreateSubKey(RunKey);
        if (enabled)
            key.SetValue(ValueName, CommandFor(Environment.ProcessPath), RegistryValueKind.String);
        else if (IsEnabled())
            key.DeleteValue(ValueName, throwOnMissingValue: false);
    }
}

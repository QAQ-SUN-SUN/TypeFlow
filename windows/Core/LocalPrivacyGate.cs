using System.Diagnostics;
using System.Text.RegularExpressions;
using System.Windows.Automation;
using TypeFlow.Native;

namespace TypeFlow.Core;

internal static class LocalPrivacyGate
{
    private static readonly Regex Sensitive = new(
        @"(?:\b(?:sk-|gh[pousr]_|AIza|AKIA|xox[baprs]-|tf_|AQ\.|eyJ)[\w.-]{12,}|Bearer\s+\S+|-----BEGIN [A-Z ]*PRIVATE KEY|(?<!\d)(?:\d[ -]?){15,19}(?!\d)|(?<!\d)1[3-9]\d{9}(?!\d)|[\w.+-]+@[\w.-]+\.[A-Za-z]{2,}|^\d{4,8}$|(?:验证码|校验码|动态码|verification code|otp)\s*[:：]?\s*[a-z0-9]{4,8}|(?:密码|口令|password|passwd|pwd|secret|api_key|token)\s*(?:[:=：]|是)\s*\S+|(?:省|市|区|县|路|街|小区|公寓).{0,80}(?:\d+|[一二三四五六七八九十]+)\s*(?:号|栋|幢|室|单元))",
        RegexOptions.IgnoreCase | RegexOptions.CultureInvariant);
    private static readonly Regex Tokens = new(@"[!-~]{12,}");

    internal static bool IsSensitive(string value)
    {
        if (value.Length > 16384 || Sensitive.IsMatch(value.Trim())) return true;
        foreach (Match match in Tokens.Matches(value))
        {
            var token = match.Value;
            int classes = (token.Any(char.IsLower) ? 1 : 0) + (token.Any(char.IsUpper) ? 1 : 0)
                + (token.Any(char.IsDigit) ? 1 : 0) + (token.Any(c => !char.IsLetterOrDigit(c)) ? 1 : 0);
            if (classes < 3) continue;
            var entropy = token.GroupBy(c => c).Sum(group =>
            {
                var p = (double)group.Count() / token.Length;
                return -p * Math.Log2(p);
            });
            if (entropy >= 3.5) return true;
        }
        return false;
    }

    internal static bool BlocksForeground(IntPtr sourceWindow = default)
    {
        try
        {
            var window = Win32Api.GetForegroundWindow();
            Win32Api.GetWindowThreadProcessId(window, out var id);
            if (sourceWindow != IntPtr.Zero)
            {
                Win32Api.GetWindowThreadProcessId(sourceWindow, out var sourceId);
                if (sourceId != id) return true;
            }
            using var process = Process.GetProcessById((int)id);
            string name = process.ProcessName.ToLowerInvariant();
            if (new[] { "1password", "bitwarden", "keepass", "lastpass", "dashlane", "credentialui", "logonui" }.Any(name.Contains))
                return true;
            var focused = AutomationElement.FocusedElement;
            return focused == null || focused.Current.IsPassword;
        }
        catch
        {
            return true;
        }
    }
}

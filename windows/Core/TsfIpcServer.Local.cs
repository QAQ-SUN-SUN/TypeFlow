using System.Runtime.InteropServices;
using System.Text.Json;
using TypeFlow.Native;

namespace TypeFlow.Core;

internal readonly record struct LocalTarget(nint Window, nint Service, long Epoch)
{
    internal bool Matches(nint focused, nint activeService, long epoch) =>
        Window != 0 && Service != 0 && Window == focused && Service == activeService && Epoch == epoch;
}

internal sealed class LocalSessionClock
{
    internal LocalTarget Target { get; private set; }
    internal long Revision { get; private set; }
    private long endedEpoch;

    internal bool Advance(LocalTarget next, nint focused, nint activeService, long seq, out bool changed)
    {
        changed = Target != next;
        if (!next.Matches(focused, activeService, next.Epoch) || seq <= Revision ||
            next.Epoch <= endedEpoch || next.Epoch < Target.Epoch || changed && next.Epoch == Target.Epoch) return false;
        if (changed) End();
        Target = next;
        Revision = seq;
        return true;
    }

    internal void End()
    {
        endedEpoch = Math.Max(endedEpoch, Target.Epoch);
        Target = default;
    }
}

internal sealed record ComposingView(string Preedit, string[] Items, int Highlight, int Page,
    System.Drawing.Rectangle Caret, Action<int> Pick);

public sealed partial class TsfIpcServer
{
    internal event Action<ComposingView>? ShowComposing;
    private readonly LocalSessionClock clock = new();
    private string preedit = "", previous = "", calculator = "";
    private string[] choices = [];
    private int[] indices = [];
    private int highlight, page;
    private sealed record LearnedEdit(long Seq, string Code, string Word, string OriginalCode, string OriginalWord, int Rank, string Previous, bool Trim);
    private LearnedEdit? learning;
    private bool localMode;
    private (bool Enabled, bool Strict)? deploymentSettings;

    private static nint FocusedWindow()
    {
        var thread = Win32Api.GetWindowThreadProcessId(Win32Api.GetForegroundWindow(), out _);
        var info = new Win32Api.GUITHREADINFO { cbSize = Marshal.SizeOf<Win32Api.GUITHREADINFO>() };
        return thread != 0 && Win32Api.GetGUIThreadInfo(thread, ref info) ? info.hwndFocus : 0;
    }

    internal void ConfigureLocal()
    {
        var c = ConfigStore.Shared.Config;
        var settings = (c.EnableLocalRime, c.StrictPinyin);
        if (settings != deploymentSettings)
        {
            deploymentSettings = settings;
            if (settings.EnableLocalRime) RimeEngine.Shared.Redeploy();
        }
        UpdateLocalMode();
    }
    internal void UpdateLocalMode()
    {
        lock (_stateLock)
        {
            if (!_isTsfActive || _activeTsfMsgHwnd == 0) return;
            var c = ConfigStore.Shared.Config;
            var process = WindowsAppCategory.ProcessName(_activeFocusHwnd) ?? "";
            var dev = WindowsAppCategory.IsDevelopmentApp(process, c.DevProcesses);
            localMode = c.IsEnabled && c.EnableLocalRime && RimeEngine.Shared.Ready &&
                !c.AppAsciiModes.GetValueOrDefault(process, dev && c.EnableAutoAsciiForDevApps);
            if (!localMode) ResetLocal();
            Win32Api.PostMessage(_activeTsfMsgHwnd, Win32Api.WM_APP + 0x105, localMode ? 1 : 0, _activeFocusHwnd);
        }
    }
    private void EndPreedit()
    {
        bool visible = preedit.Length > 0;
        calculator = preedit = "";
        choices = []; indices = []; highlight = page = 0;
        RimeEngine.Shared.SetComposing(false);
        if (visible) HideHud?.Invoke();
    }
    private void ResetLocal()
    {
        EndPreedit();
        previous = "";
        learning = null;
        clock.End();
    }

    // Return must reach the schema's commit_raw_input binding, even with a highlighted choice.
    internal static int CandidateIndex(int key, int highlighted) => key switch
    {
        ' ' => highlighted,
        >= '1' and <= '9' => key - '1',
        _ => -1
    };

    private string HandleLocal(JsonElement root)
    {
        lock (_stateLock)
        {
            var hwnd = GetHandleProperty(root, "hwnd");
            var service = GetHandleProperty(root, "service");
            var epoch = GetTimestampProperty(root, "epoch");
            var seq = GetTimestampProperty(root, "seq");
            var target = new LocalTarget(hwnd, service, epoch);
            if (!localMode || !_isTsfActive || hwnd != _activeFocusHwnd ||
                !target.Matches(FocusedWindow(), _activeTsfMsgHwnd, epoch)) return "{}";
            var key = GetInt32Property(root, "key", 0);
            if (key == -2)
            {
                if (clock.Target == target && learning is { } ev && ev.Seq == seq)
                {
                    learning = null;
                    var config = ConfigStore.Shared.Config.Clone();
                    if (config.EnableLearning)
                    {
                        _ = Task.Run(() =>
                        {
                            if (LocalPrivacyGate.BlocksForeground(hwnd) || !ConfigStore.Shared.Config.EnableLearning ||
                                new[] { ev.Code, ev.Word, ev.OriginalCode, ev.OriginalWord, ev.Previous }.Any(LocalPrivacyGate.IsSensitive)) return;
                            LocalCandidateReranker.Shared.Record(ev.Code, ev.Word, ev.Rank, ev.Previous);
                            object item = ev.Trim ? new { type = "trim_commit", original_code = ev.OriginalCode,
                                original_text = ev.OriginalWord, kept_text = ev.Word } :
                                new { type = "commit", code = ev.Code, text = ev.Word, rank = ev.Rank, prev_text = ev.Previous };
                            LearningSyncManager.Shared.Record(item, config);
                        });
                    }
                }
                return "{}";
            }
            if (!clock.Advance(target, hwnd, _activeTsfMsgHwnd, seq, out var changed)) return "{}";
            if (key < 0) { ResetLocal(); return "{}"; }
            if (changed) { EndPreedit(); previous = ""; learning = null; }
            var caret = ParseCaretRect(root);
            string Finish(string text, bool learn = false, bool trim = false, string code = "", string original = "", int rank = 1)
            {
                if (learn && text.Length > 0)
                    learning = new(seq, code, text, preedit, original, rank, previous, trim);
                previous = learn ? text : "";
                EndPreedit();
                return JsonSerializer.Serialize(new { ok = true, commit = text }, ResponseJsonOptions);
            }
            string Show(string committed = "")
            {
                RimeEngine.Shared.SetComposing(true);
                ShowComposing?.Invoke(new(preedit, choices, highlight, page, caret, index =>
                {
                    lock (_stateLock)
                        if (clock.Revision == seq && clock.Target == target && FocusedWindow() == hwnd)
                            Win32Api.PostMessage(service, Win32Api.WM_APP + 0x106, index, (nint)seq);
                }));
                return JsonSerializer.Serialize(new { ok = true, text = preedit, commit = committed }, ResponseJsonOptions);
            }

            if (key == 0xff1b) return Finish("");
            if (key is >= 0x10000 and < 0x10009) key = calculator.Length > 0 ? 32 : '1' + key - 0x10000;
            if (calculator.Length > 0 || key == '=' && preedit.Length == 0)
            {
                if (key is 32 or 0xff0d) return choices.Length > 0 ? Finish(choices[0]) : Show();
                if (key == 0xff08) calculator = calculator[..^1];
                else if (calculator.Length < 128 && "=0123456789.+-*/".Contains((char)key)) calculator += (char)key;
                else return Show();
                if (calculator.Length == 0) return Finish("");
                preedit = calculator;
                var result = OfflineTools.Calculate(calculator[1..]);
                choices = result == null ? [] : [result];
                return Show();
            }
            if (choices.Length > 0)
            {
                if (key is 0xff51 or 0xff53 or 0xff52 or 0xff54)
                {
                    highlight = Math.Clamp(highlight + (key is 0xff51 or 0xff52 ? -1 : 1), 0, choices.Length - 1);
                    return Show();
                }
                if (key is '[' or ']')
                {
                    var word = choices[highlight];
                    var trimmed = OfflineTools.Trim(word, preedit, key == ']');
                    return Finish(trimmed.Text, true, true, trimmed.Code, word, highlight + 1);
                }
                int selected = CandidateIndex(key, highlight);
                if (selected >= 0)
                {
                    if (selected >= choices.Length) return Show();
                    if (indices[selected] < 0) return Finish(choices[selected]);
                    key = '1' + indices[selected];
                    highlight = selected;
                }
            }
            if (preedit.Length == 0 && key < 128 && char.IsPunctuation((char)key) &&
                OfflineTools.UseAscii((char)key, ConfigStore.Shared.Config.ProgrammerPunctuation, GetBoolProperty(root, "afterDigit", false)))
                return Finish(((char)key).ToString());
            var state = RimeEngine.Shared.Key(key, ConfigStore.Shared.Config.ProgrammerPunctuation);
            if (state == null) { if (preedit.Length != 0) return Show(); return "{}"; }
            if (state.Preedit.Length == 0) return Finish(state.Commit, key != 0xff0d && choices.Length > 0, code: preedit, rank: highlight + 1);
            preedit = state.Preedit;
            page = state.Page;
            indices = LocalCandidateReranker.Shared.Rank(state.Items, preedit, previous);
            choices = indices.Select(i => state.Items[i]).ToArray();
            highlight = 0;
            if (page == 0 && OfflineTools.Calendar(preedit.Replace(" ", ""), DateTime.Now) is string date)
            { choices = [date, .. choices.Take(8)]; indices = [-1, .. indices.Take(8)]; }
            return Show(state.Commit);
        }
    }
}

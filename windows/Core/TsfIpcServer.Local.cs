using System.IO.Pipes;
using System.Runtime.InteropServices;
using System.Text;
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

    internal bool CanStart(long epoch, long seq) =>
        epoch > endedEpoch && epoch > Target.Epoch && seq > Revision;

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
    private readonly Func<nint> _focusedWindow;
    private readonly Func<nint, nint, uint, bool> _ownsFocusedWindow;
    private readonly RimeEngine _rime;
    internal event Action<ComposingView>? ShowComposing;
    private readonly LocalSessionClock clock = new();
    private string preedit = "", previous = "", calculator = "";
    private string[] choices = [];
    private int[] indices = [];
    private int highlight, page;
    private bool localMode;
    private ComposingView? deferredView;
    private (bool Enabled, RimeSchemaOptions Schema)? deploymentSettings;

    private static nint FocusedWindow()
    {
        var foreground = Win32Api.GetForegroundWindow();
        var thread = Win32Api.GetWindowThreadProcessId(foreground, out _);
        var info = new Win32Api.GUITHREADINFO { cbSize = Marshal.SizeOf<Win32Api.GUITHREADINFO>() };
        if (thread == 0 || !Win32Api.GetGUIThreadInfo(thread, ref info)) return 0;
        return info.hwndFocus != 0 ? info.hwndFocus : foreground;
    }

    private static bool OwnsFocusedWindow(nint hwnd, nint service, uint clientPid)
    {
        uint thread = Win32Api.GetWindowThreadProcessId(hwnd, out var pid);
        if (thread == 0 || pid != clientPid ||
            Win32Api.GetWindowThreadProcessId(service, out var owner) != thread || owner != pid) return false;
        var name = new StringBuilder(64);
        return Win32Api.GetClassName(service, name, name.Capacity) > 0 && name.ToString() == "TypeFlowTsfMsgWnd";
    }

    internal void ConfigureLocal()
    {
        var c = ConfigStore.Shared.Config;
        var settings = (Enabled: c.EnableLocalRime, Schema: RimeSchemaOptions.FromConfig(c));
        if (settings != deploymentSettings)
        {
            deploymentSettings = settings;
            if (settings.Enabled) _rime.Redeploy();
        }
        UpdateLocalMode();
    }
    private bool UseLocalMode(TypeFlowConfig c, string process) =>
        c.IsEnabled && c.EnableLocalRime && _rime.Ready &&
        !c.AppAsciiModes.GetValueOrDefault(process, c.EnableAutoAsciiForDevApps &&
            WindowsAppCategory.IsDevelopmentApp(process, c.DevProcesses));

    private string QueryLocalMode(JsonElement root, NamedPipeServerStream pipe)
    {
        var hwnd = GetHandleProperty(root, "hwnd");
        var service = GetHandleProperty(root, "service");
        lock (_stateLock)
        {
            if (hwnd == 0 || hwnd != _focusedWindow() ||
                !Win32Api.GetNamedPipeClientProcessId(pipe.SafePipeHandle, out var pid) ||
                !_ownsFocusedWindow(hwnd, service, pid)) return "{}";
            var enabled = UseLocalMode(ConfigStore.Shared.Config, WindowsAppCategory.ProcessName(hwnd) ?? "");
            Diagnostics.Observe(CompatibilitySignal.ModeQuery, hwnd, pid, service, enabled, _rime.Ready);
            return enabled ? "{\"ok\":true}" : "{}";
        }
    }

    internal void UpdateLocalMode()
    {
        lock (_stateLock)
        {
            if (!_isTsfActive || _activeTsfMsgHwnd == 0) return;
            var c = ConfigStore.Shared.Config;
            var process = WindowsAppCategory.ProcessName(_activeFocusHwnd) ?? "";
            learningCategory = c.EnableLearning && LearningPolicy.AllowsApp(c, process)
                ? WindowsAppCategory.Classify(process) : "";
            localMode = UseLocalMode(c, process);
            if (!localMode)
            {
                commandSignal?.Set();
                ResetLocal();
            }
            modePostFailed = !Win32Api.PostMessage(_activeTsfMsgHwnd, Win32Api.WM_APP + 0x105, localMode ? 1 : 0, _activeFocusHwnd);
            Diagnostics.Observe(modePostFailed ? CompatibilitySignal.ModePostFailed : CompatibilitySignal.ModePosted,
                _activeFocusHwnd, _activePid, _activeTsfMsgHwnd, localMode, _rime.Ready);
        }
    }
    private void EndPreedit()
    {
        bool visible = preedit.Length > 0;
        DiscardCommand(endSession: true);
        deferredView = null;
        calculator = preedit = "";
        choices = []; indices = []; highlight = page = 0;
        _rime.SetComposing(false);
        if (visible) HideHud?.Invoke();
    }
    private void ResetLocal()
    {
        EndPreedit();
        ClearLearning();
        clock.End();
    }

    // Return must reach the schema's commit_raw_input binding, even with a highlighted choice.
    internal static int CandidateIndex(int key, int highlighted) => key switch
    {
        ' ' => highlighted,
        >= '1' and <= '9' => key - '1',
        _ => -1
    };

    private string HandleLocal(JsonElement root, NamedPipeServerStream pipe)
    {
        lock (_stateLock)
        {
            var hwnd = GetHandleProperty(root, "hwnd");
            var service = GetHandleProperty(root, "service");
            var epoch = GetTimestampProperty(root, "epoch");
            var seq = GetTimestampProperty(root, "seq");
            var target = new LocalTarget(hwnd, service, epoch);
            var key = GetInt32Property(root, "key", 0);
            if (hwnd == 0 || service == 0 || hwnd != _focusedWindow() ||
                !Win32Api.GetNamedPipeClientProcessId(pipe.SafePipeHandle, out var clientPid)) return "{}";
            if (!_isTsfActive || hwnd != _activeFocusHwnd || service != _activeTsfMsgHwnd)
            {
                // A focus notification can be lost during daemon restart or a focus race.
                // Only a new physical key from the foreground TSF thread may rebind.
                if (key < 32 || key > 126 || epoch <= _focusSequence || !clock.CanStart(epoch, seq) ||
                    !_ownsFocusedWindow(hwnd, service, clientPid)) return "{}";
                ActivateFocus(hwnd, service, clientPid, seq);
                Diagnostics.Observe(CompatibilitySignal.Recovered, hwnd, clientPid, service);
            }
            else if (clientPid != _activePid) return "{}";
            if (!localMode) return "{}";
            // UI-less hosts decide whether to draw this exact page themselves.
            if (key is -10 or -11)
            {
                if (clock.Target == target && clock.Revision == seq && deferredView is { } view)
                {
                    Diagnostics.Observe(key == -10 ? CompatibilitySignal.DesktopRequested : CompatibilitySignal.DesktopSuppressed,
                        hwnd, clientPid, service);
                    if (key == -10) ShowComposing?.Invoke(view);
                    else HideHud?.Invoke();
                }
                return "{}";
            }
            if (key == -2)
            {
                if (clock.Target == target) ConfirmLearning(seq, hwnd);
                return "{}";
            }
            // Native TSF verified that Backspace removed this many trailing characters.
            if (key is <= -3 and >= -9)
            {
                if (clock.Target == target) ConfirmLearning(seq, hwnd, -key - 2);
                return "{}";
            }
            if (!clock.Advance(target, hwnd, _activeTsfMsgHwnd, seq, out var changed)) return "{}";
            DiscardCommand(endSession: false);
            if (key < 0) { ResetLocal(); return "{}"; }
            Diagnostics.Observe(CompatibilitySignal.LocalRequest, hwnd, _activePid, service);
            if (changed) { EndPreedit(); ClearLearning(); }
            ObserveLearning(key, hwnd);
            var caret = ParseCaretRect(root);
            string Finish(string text, bool learn = false, string? edge = null, string original = "")
            {
                if (learn && text.Length > 0)
                    PrepareLearning(seq, hwnd, text, edge, original);
                else if (key != 0xff08) ClearLearning();
                EndPreedit();
                return JsonSerializer.Serialize(new { ok = true, commit = text,
                    watchTail = learning is { Word.Edge: null } && text.Length > 1 && LearningPolicy.ShortWord(text) }, ResponseJsonOptions);
            }
            string Show(string committed = "")
            {
                _rime.SetComposing(true);
                var signal = PrepareCommandPage(GetBoolProperty(root, "candidateUI", false) &&
                                                GetBoolProperty(root, "commandV1", false));
                var view = new ComposingView(preedit, choices, highlight, page, caret, index =>
                {
                    lock (_stateLock)
                    {
                        if (clock.Revision != seq || clock.Target != target || _focusedWindow() != hwnd ||
                            index < 0 || index >= 9 || index >= choices.Length) return;
                        if (commandCapable) QueueCommand(index);
                        else Win32Api.PostMessage(service, Win32Api.WM_APP + 0x106, index, (nint)seq);
                    }
                });
                if (GetBoolProperty(root, "candidateUI", false))
                {
                    deferredView = view;
                    Diagnostics.Observe(CompatibilitySignal.Negotiating, hwnd, _activePid, service);
                    return JsonSerializer.Serialize(new { ok = true, text = preedit, commit = committed,
                        candidateUI = true, candidates = choices, selection = highlight, signal }, ResponseJsonOptions);
                }
                deferredView = null;
                Diagnostics.Observe(CompatibilitySignal.DesktopRequested, hwnd, _activePid, service);
                ShowComposing?.Invoke(view);
                return JsonSerializer.Serialize(new { ok = true, text = preedit, commit = committed }, ResponseJsonOptions);
            }

            if (key == 0xff1b) return Finish("");
            // Absolute indices into the displayed, reranked page. Moving the
            // highlight must never feed a selection key into Rime.
            if (key is >= 0x10010 and < 0x10019)
            {
                if (key - 0x10010 >= choices.Length) return "{}";
                highlight = key - 0x10010;
                return Show();
            }
            if (key is >= 0x10000 and < 0x10009)
            {
                if (key - 0x10000 >= choices.Length) return "{}";
                key = calculator.Length > 0 ? 32 : '1' + key - 0x10000;
            }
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
                    if (indices[highlight] < 0) return Finish(word);
                    var trimmed = OfflineTools.Trim(word, preedit, key == ']');
                    return Finish(trimmed.Text, true, key == ']' ? "last" : "first", word);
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
            var state = _rime.Key(key, ConfigStore.Shared.Config.ProgrammerPunctuation);
            if (state == null) { if (preedit.Length != 0) return Show(); return "{}"; }
            Diagnostics.Observe(CompatibilitySignal.EngineResponse, hwnd, _activePid, service);
            if (state.Preedit.Length == 0) return Finish(state.Commit, key != 0xff0d && choices.Length > 0 && state.Commit == choices[highlight]);
            preedit = state.Preedit;
            page = state.Page;
            pageSize = state.PageSize;
            var settings = ConfigStore.Shared.Config;
            var hints = settings.EnableLearning && learningCategory.Length > 0 &&
                LearningPolicy.AllowsText(settings, preedit, previous) ? sessionHints : null;
            var ranker = LocalCandidateReranker.Shared;
            indices = ranker.Rank(state.Items, preedit, previous, hints, learningCategory);
            // Rime may offer only completions ("ABC" for "AB") or split a mixed-case
            // name into Chinese syllables. Keep the literal selectable as one unit.
            bool literal = page == 0 && preedit.Any(char.IsAsciiLetterUpper) && preedit.All(char.IsAsciiLetter);
            if (literal)
                indices = [-1, .. indices.Where(i => state.Items[i] != preedit).Take(8)];
            choices = indices.Select(i => i < 0 ? preedit : state.Items[i]).ToArray();
            highlight = 0;
            if (page == 0 && OfflineTools.Calendar(preedit.Replace(" ", ""), DateTime.Now) is string date)
            { choices = [date, .. choices.Take(8)]; indices = [-1, .. indices.Take(8)]; }
            if (page == 0 && settings.EnableEmojiSuggestions)
                (choices, indices) = EmojiSuggester.Inject(choices, indices, preedit, enabled: true);
            if (page == 0 && choices.Length is > 0 and < 9 &&
                hints?.Complete(learningCategory, previous, preedit) is { } next &&
                !choices.Contains(next.Word) && !ranker.IsBlocked(next.Code, next.Word) &&
                !ranker.IsBlocked(preedit, next.Word) && !ranker.IsBlocked("", previous) &&
                LearningPolicy.AllowsText(settings, next.Code, next.Word))
            { choices = [.. choices, next.Word]; indices = [.. indices, -1]; }
            return Show(state.Commit);
        }
    }
}

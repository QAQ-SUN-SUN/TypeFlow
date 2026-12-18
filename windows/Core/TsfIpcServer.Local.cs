using System.Diagnostics;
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

internal enum CandidateControlAction
{
    Pin,
    Unpin,
    Demote,
    ResetDefault,
    BlockContext,
    BlockCode,
    BlockWord
}

internal sealed record ComposingView(string Preedit, string[] Items, int Highlight, int Page,
    System.Drawing.Rectangle Caret, Action<int> Pick, bool IsPrediction = false,
    Action<int, CandidateControlAction>? Control = null, Func<int, bool>? IsPinned = null, bool HasContext = false,
    Action? ExpirePrediction = null);

public sealed partial class TsfIpcServer
{
    private readonly Func<nint> _focusedWindow;
    private readonly Func<nint, nint, uint, bool> _ownsFocusedWindow;
    private readonly RimeEngine _rime;
    internal event Action<ComposingView>? ShowComposing;
    private readonly LocalSessionClock clock = new();
    private string preedit = "", previous = "", calculator = "", predictionAnchor = "";
    private string[] choices = [], predictions = [];
    private int[] indices = [];
    private int highlight, page;
    private bool englishMode;
    private bool localMode;
    private ComposingView? deferredView;
    private (bool Enabled, RimeSchemaOptions Schema)? deploymentSettings;
    private int _isComposingActive;
    private long _lastTypingActivityUtcTicks = DateTime.UtcNow.Ticks;

    internal bool IsComposingActive => Volatile.Read(ref _isComposingActive) != 0;
    internal DateTime LastTypingActivityUtc => new(Interlocked.Read(ref _lastTypingActivityUtcTicks), DateTimeKind.Utc);

    private void TouchTypingActivity() =>
        Interlocked.Exchange(ref _lastTypingActivityUtcTicks, DateTime.UtcNow.Ticks);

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
    private nint minecraftWindow;
    private bool minecraftEditing, minecraftChinese;

    internal void SetMinecraftMode(nint window, bool editing, bool chinese)
    {
        lock (_stateLock)
        {
            if (minecraftWindow == window && minecraftEditing == editing && minecraftChinese == chinese) return;
            var previous = minecraftWindow;
            minecraftWindow = window;
            minecraftEditing = editing;
            minecraftChinese = chinese;
            if (_activeFocusHwnd != 0 && (_activeFocusHwnd == window || _activeFocusHwnd == previous))
                UpdateLocalMode();
        }
    }

    private bool UseLocalMode(TypeFlowConfig c, string process, nint hwnd) =>
        c.IsEnabled && c.EnableLocalRime && _rime.Ready &&
        (hwnd != 0 && hwnd == minecraftWindow ? minecraftChinese :
            !MinecraftWindow.Matches(hwnd, process) && (c.AppAsciiModes.ContainsKey(process) ||
                !c.EnableAutoAsciiForDevApps || !WindowsAppCategory.IsDevelopmentApp(process, c.DevProcesses)));

    private string QueryLocalMode(JsonElement root, NamedPipeServerStream pipe)
    {
        var hwnd = GetHandleProperty(root, "hwnd");
        var service = GetHandleProperty(root, "service");
        lock (_stateLock)
        {
            if (hwnd == 0 || hwnd != _focusedWindow() ||
                !Win32Api.GetNamedPipeClientProcessId(pipe.SafePipeHandle, out var pid) ||
                !_ownsFocusedWindow(hwnd, service, pid)) return "{}";
            var enabled = UseLocalMode(ConfigStore.Shared.Config, WindowsAppCategory.ProcessName(hwnd) ?? "", hwnd);
            Diagnostics.Observe(CompatibilitySignal.ModeQuery, hwnd, pid, service, enabled, _rime.Ready);
            return enabled ? "{\"ok\":true}" : "{}";
        }
    }

    internal void UpdateLocalMode()
    {
        lock (_stateLock)
        {
            var c = ConfigStore.Shared.Config;
            if (!c.EnableNextWordPrediction && predictions.Length > 0)
                DismissPredictions(hideHud: true);
            if (!_isTsfActive || _activeTsfMsgHwnd == 0) return;
            var process = WindowsAppCategory.ProcessName(_activeFocusHwnd) ?? "";
            learningCategory = c.EnableLearning && LearningPolicy.AllowsApp(c, process)
                ? WindowsAppCategory.Classify(process) : "";
            localMode = UseLocalMode(c, process, _activeFocusHwnd);
            bool english = localMode && _activeFocusHwnd != minecraftWindow && c.AppAsciiModes.GetValueOrDefault(process);
            if (english != englishMode && localMode && clock.Target.Window != 0)
                Win32Api.PostMessage(_activeTsfMsgHwnd, Win32Api.WM_APP + 0x105, 0, _activeFocusHwnd);
            if (!localMode || english != englishMode)
            {
                commandSignal?.Set();
                ResetLocal();
            }
            englishMode = english;
            modePostFailed = !Win32Api.PostMessage(_activeTsfMsgHwnd, Win32Api.WM_APP + 0x105, localMode ? 1 : 0, _activeFocusHwnd);
            // 0x105 also disables local Rime on older DLLs. The extra message
            // stops TSF from retaining movement keys for later AI conversions.
            if (_activeFocusHwnd != 0 && (_activeFocusHwnd == minecraftWindow
                    ? !minecraftEditing : MinecraftWindow.Matches(_activeFocusHwnd, process)))
                Win32Api.PostMessage(_activeTsfMsgHwnd, Win32Api.WM_APP + 0x10B, 0, _activeFocusHwnd);
            Diagnostics.Observe(modePostFailed ? CompatibilitySignal.ModePostFailed : CompatibilitySignal.ModePosted,
                _activeFocusHwnd, _activePid, _activeTsfMsgHwnd, localMode, _rime.Ready);
        }
    }
    private void ClearPredictions(bool hideHud = false)
    {
        bool had = predictions.Length > 0;
        predictions = [];
        predictionAnchor = "";
        if (hideHud && had && preedit.Length == 0) HideHud?.Invoke();
    }
    // The TSF client also caches the count for digit and Escape routing.
    private void DismissPredictions(bool hideHud)
    {
        Win32Api.PostMessage(clock.Target.Service, Win32Api.WM_APP + 0x106, 0x39, (nint)clock.Revision);
        ClearPredictions(hideHud);
    }
    private void EndPreedit(bool hideHud = true)
    {
        bool visible = preedit.Length > 0;
        DiscardCommand(endSession: true);
        deferredView = null;
        calculator = preedit = "";
        _rime.English.Clear();
        choices = []; indices = []; highlight = page = 0;
        Volatile.Write(ref _isComposingActive, 0);
        _rime.SetComposing(false);
        if (hideHud && visible) HideHud?.Invoke();
    }
    private void ResetLocal()
    {
        EndPreedit(hideHud: true);
        ClearPredictions(hideHud: true);
        ClearLearning();
        ResetSessionTrackers();
        clock.End();
    }

    private ComposingView BuildPredictionView(long seq, LocalTarget target, nint hwnd, nint service, System.Drawing.Rectangle caret)
    {
        return new ComposingView(predictionAnchor, predictions, -1, 0, caret, index =>
        {
            lock (_stateLock)
            {
                if (clock.Revision != seq || clock.Target != target || _focusedWindow() != hwnd ||
                    !ConfigStore.Shared.Config.EnableNextWordPrediction || index < 0 || index >= 9 || index >= predictions.Length) return;
                Win32Api.PostMessage(service, Win32Api.WM_APP + 0x106, 0x30 + index, (nint)seq);
            }
        },
        IsPrediction: true,
        Control: (index, action) => HandleCandidateControl(seq, target, hwnd, service, caret, index, action, isPrediction: true),
        IsPinned: null,
        HasContext: !string.IsNullOrEmpty(predictionAnchor),
        ExpirePrediction: () =>
        {
            lock (_stateLock)
            {
                if (clock.Revision == seq && clock.Target == target && predictions.Length > 0)
                    DismissPredictions(hideHud: false);
            }
        });
    }

    private ComposingView BuildComposingView(long seq, LocalTarget target, nint hwnd, nint service, System.Drawing.Rectangle caret)
    {
        bool hasContext = !string.IsNullOrEmpty(PrevContextString());
        return new ComposingView(preedit, choices, highlight, page, caret, index =>
        {
            lock (_stateLock)
            {
                if (clock.Revision != seq || clock.Target != target || _focusedWindow() != hwnd ||
                    index < 0 || index >= 9 || index >= choices.Length) return;
                if (commandCapable) QueueCommand(index);
                else Win32Api.PostMessage(service, Win32Api.WM_APP + 0x106, index, (nint)seq);
            }
        },
        IsPrediction: false,
        Control: englishMode ? null : (index, action) => HandleCandidateControl(seq, target, hwnd, service, caret, index, action, isPrediction: false),
        IsPinned: index =>
        {
            lock (_stateLock)
            {
                return clock.Revision == seq && clock.Target == target &&
                    index >= 0 && index < choices.Length &&
                    LocalCandidateReranker.Shared.IsPinned(preedit, choices[index]);
            }
        },
        HasContext: hasContext);
    }

    private void HandleCandidateControl(long seq, LocalTarget target, nint hwnd, nint service,
        System.Drawing.Rectangle caret, int index, CandidateControlAction action, bool isPrediction)
    {
        ComposingView? refreshedView = null;
        bool shouldHide = false;

        lock (_stateLock)
        {
            if (clock.Revision != seq || clock.Target != target || _focusedWindow() != hwnd) return;
            TouchTypingActivity();
            var cfg = ConfigStore.Shared.Config.Clone();
            string text;
            string code;
            string prev;
            if (isPrediction)
            {
                if (!cfg.EnableNextWordPrediction || index < 0 || index >= predictions.Length) return;
                text = predictions[index].Trim();
                code = "";
                prev = predictionAnchor;
            }
            else
            {
                if (index < 0 || index >= choices.Length) return;
                text = choices[index].Trim();
                code = LearningPolicy.Compact(preedit);
                prev = PrevContextString();
            }

            if (text.Length is < 1 or > 120 || text.Any(char.IsControl) || LocalPrivacyGate.IsSensitive(text))
                return;

            string op;
            string opCode = code;
            string opPrev = "";
            bool recordCorrectionMetric = false;

            switch (action)
            {
                case CandidateControlAction.Pin when !isPrediction && code.Length > 0:
                    op = "pin";
                    break;
                case CandidateControlAction.Unpin when !isPrediction && code.Length > 0:
                    op = "unpin";
                    break;
                case CandidateControlAction.Demote when !isPrediction && code.Length > 0:
                    op = "demote";
                    recordCorrectionMetric = true;
                    break;
                case CandidateControlAction.ResetDefault when !isPrediction && code.Length > 0:
                    op = "reset";
                    recordCorrectionMetric = true;
                    break;
                case CandidateControlAction.BlockContext when prev.Length > 0:
                    op = "block_context";
                    opCode = "";
                    opPrev = prev;
                    recordCorrectionMetric = true;
                    break;
                case CandidateControlAction.BlockCode when !isPrediction && code.Length > 0:
                    op = "block";
                    recordCorrectionMetric = true;
                    break;
                case CandidateControlAction.BlockWord:
                    op = "block";
                    opCode = "";
                    recordCorrectionMetric = true;
                    break;
                default:
                    return;
            }

            // Updates LocalCandidateReranker.Shared synchronously before awaiting host sync/queue.
            _ = LearningSyncManager.Shared.ApplyControlAsync(cfg, op, opCode, text, opPrev);
            if (recordCorrectionMetric)
                TypingMetricsStore.Shared.RecordLearnedCorrectionOrBlock();

            if (isPrediction)
            {
                predictions = predictions.Where(p => !string.Equals(p.Trim(), text, StringComparison.Ordinal)).ToArray();
                if (predictions.Length == 0)
                {
                    DismissPredictions(hideHud: false);
                    shouldHide = true;
                }
                else
                {
                    refreshedView = BuildPredictionView(seq, target, hwnd, service, caret);
                }
            }
            else
            {
                if (action is CandidateControlAction.BlockCode or CandidateControlAction.BlockWord)
                {
                    var nextChoices = new List<string>(choices.Length);
                    var nextIndices = new List<int>(indices.Length);
                    for (int i = 0; i < choices.Length; i++)
                    {
                        if (string.Equals(choices[i].Trim(), text, StringComparison.Ordinal)) continue;
                        nextChoices.Add(choices[i]);
                        if (i < indices.Length) nextIndices.Add(indices[i]);
                    }
                    choices = nextChoices.ToArray();
                    indices = nextIndices.ToArray();
                }
                else if (choices.Length > 1)
                {
                    bool personalize = cfg.EnableLearning && learningCategory.Length > 0 &&
                        LearningPolicy.AllowsText(cfg, preedit, previous);
                    var order = LocalCandidateReranker.Shared.Rank(
                        choices, preedit, previous, personalize ? sessionHints : null,
                        learningCategory, personalize, term => LearningPolicy.AllowsText(cfg, term),
                        prevContext: PrevContextString());
                    choices = order.Select(i => choices[i]).ToArray();
                    indices = order.Select(i => i < indices.Length ? indices[i] : -2).ToArray();
                }

                highlight = choices.Length == 0 ? 0 : Math.Clamp(highlight, 0, choices.Length - 1);
                if (choices.Length == 0)
                    shouldHide = true;
                else
                    refreshedView = BuildComposingView(seq, target, hwnd, service, caret);
            }
        }

        if (shouldHide) HideHud?.Invoke();
        else if (refreshedView != null) ShowComposing?.Invoke(refreshedView);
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
            if (key == -12)
            {
                if (clock.Target == target) ClearPredictions(hideHud: true);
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
            TouchTypingActivity();
            Diagnostics.Observe(CompatibilitySignal.LocalRequest, hwnd, _activePid, service);
            if (changed) { EndPreedit(); ClearPredictions(hideHud: true); ClearLearning(); ResetSessionTrackers(); }
            if (preedit.Length == 0)
            {
                if (key == 0xff08)
                {
                    misselectionTracker.RecordBackspace();
                    ConsecutivePhraseTracker.Shared.ResetChain();
                }
                else if (key is 0xff50 or 0xff51 or 0xff52 or 0xff53 or 0xff54 or 0xff55 or 0xff56 or 0xff57)
                {
                    ResetSessionTrackers();
                }
            }
            if (!englishMode) ObserveLearning(key, hwnd);
            var caret = ParseCaretRect(root);
            string Finish(string rawText, bool learn = false, string? edge = null, string original = "", int caretBack = 0)
            {
                TouchTypingActivity();
                if (learn && rawText.Length > 0)
                    PrepareLearning(seq, hwnd, rawText, edge, original);
                else if (key != 0xff08)
                {
                    ClearLearning();
                    if (key is not (>= 0x10030 and < 0x10039))
                        ResetSessionTrackers();
                }
                var cfg = ConfigStore.Shared.Config;
                bool autoSpace = englishMode && cfg.EnglishAutoSpace && rawText.EndsWith(' ') &&
                    (key != ' ' || highlight != 0);
                bool watchTail = caretBack == 0 && learning is { Word.Edge: null } &&
                    rawText.Length > 1 && LearningPolicy.ShortWord(rawText);

                string[] nextPreds = [];
                if (cfg.EnableNextWordPrediction && caretBack == 0 &&
                    rawText.Length is >= 1 and <= 6 && rawText.All(c => c is >= '\u4e00' and <= '\u9fff'))
                {
                    bool predictPersonal = cfg.EnableLearning && learningCategory.Length > 0 &&
                        LearningPolicy.AllowsText(cfg, rawText, preedit);
                    var predContext = BuildPredictionContext(rawText);
                    var predSw = Stopwatch.StartNew();
                    nextPreds = NextWordPredictor.Predict(predContext, LocalCandidateReranker.Shared, sessionHints,
                        learningCategory, 5, predictPersonal, term => LearningPolicy.AllowsText(cfg, term));
                    predSw.Stop();
                    if (predictPersonal && nextPreds.Length > 0)
                    {
                        TypingMetricsStore.Shared.RecordCandidateGeneration(
                            "", predContext, nextPreds[0], predSw.Elapsed.TotalMilliseconds, hadInitialsRecall: false);
                    }
                }

                if (nextPreds.Length > 0)
                {
                    EndPreedit(hideHud: false);
                    predictions = nextPreds;
                    predictionAnchor = rawText;
                    ShowComposing?.Invoke(BuildPredictionView(seq, target, hwnd, service, caret));
                }
                else
                {
                    bool hadPreds = predictions.Length > 0;
                    ClearPredictions();
                    EndPreedit(hideHud: true);
                    if (hadPreds) HideHud?.Invoke();
                }

                return JsonSerializer.Serialize(new
                {
                    ok = true,
                    commit = rawText,
                    autoSpace,
                    watchTail,
                    caretBack,
                    predictionCount = predictions.Length
                }, ResponseJsonOptions);
            }
            string Show(string committed = "")
            {
                Volatile.Write(ref _isComposingActive, 1);
                TouchTypingActivity();
                _rime.SetComposing(true);
                var signal = PrepareCommandPage(GetBoolProperty(root, "candidateUI", false) &&
                                                GetBoolProperty(root, "commandV1", false));
                var view = BuildComposingView(seq, target, hwnd, service, caret);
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
            if (englishMode)
            {
                var english = _rime.English;
                if (key is >= 'a' and <= 'z' or >= 'A' and <= 'Z')
                {
                    english.Type((char)key, ConfigStore.Shared.Config.EnglishAutoCapitalize &&
                        GetBoolProperty(root, "sentenceStart", false));
                }
                else if (preedit.Length == 0) return "{}";
                else if (key == 0xff08)
                {
                    english.Backspace();
                    if (english.Raw.Length == 0) return Finish("");
                }
                else if (key == 0xff0d) return Finish(english.Raw);
                else if (key is 0xff51 or 0xff52 or 0xff53 or 0xff54)
                {
                    highlight = Math.Clamp(highlight + (key is 0xff51 or 0xff52 ? -1 : 1), 0, choices.Length - 1);
                    return Show();
                }
                else if (key is >= 0x10010 and < 0x10019)
                {
                    if (key - 0x10010 >= choices.Length) return "{}";
                    highlight = key - 0x10010;
                    return Show();
                }
                else
                {
                    // Keep number keys literal for identifiers such as abc123.
                    int selected = key is >= 0x10000 and < 0x10009 ? key - 0x10000 : key == ' ' ? highlight : -1;
                    if (selected >= 0 && selected < choices.Length)
                    {
                        bool space = key == ' ' || ConfigStore.Shared.Config.EnglishAutoSpace;
                        return Finish(choices[selected] + (space ? " " : ""));
                    }
                    if (key is >= '0' and <= '9' or '@' or '_') return Finish(english.Raw + (char)key);
                    if (key is >= 32 and <= 126) return Finish(preedit + (char)key);
                    return "{}";
                }
                if (english.Raw.Length >= 128) return Finish(english.Text);
                preedit = english.Text;
                choices = english.Candidates();
                highlight = page = 0;
                return Show();
            }
            if (key is >= 0x10030 and < 0x10039)
            {
                int predIdx = key - 0x10030;
                if (!ConfigStore.Shared.Config.EnableNextWordPrediction || predIdx >= predictions.Length)
                {
                    ClearPredictions(hideHud: true);
                    return "{}";
                }
                var chosen = predictions[predIdx];
                var anchor = predictionAnchor;
                var predReply = Finish(chosen);
                var predCfg = ConfigStore.Shared.Config;
                var process = WindowsAppCategory.ProcessName(hwnd);
                if (predCfg.EnableLearning && anchor.Length > 0 &&
                    LearningPolicy.AllowsApp(predCfg, process) &&
                    LearningPolicy.AllowsText(predCfg, anchor, chosen))
                {
                    var pair = new ConfirmedWord("", chosen, 1, anchor, null, "");
                    learning = new(seq, pair, [], predCfg.Clone(), process!, Environment.TickCount64, Prediction: true);
                }
                return predReply;
            }
            if (predictions.Length > 0) ClearPredictions();
            if (key == 0x10020)
            {
                if (choices.Length == 0 || highlight < 0 || highlight >= choices.Length) return Show();
                var word = choices[highlight].Trim();
                if (word.Length is >= 1 and <= 120 && !word.Any(char.IsControl) && !LocalPrivacyGate.IsSensitive(word))
                {
                    LocalCandidateReranker.Shared.BlockLocalTerm(word);
                    var nextChoices = new List<string>(choices.Length);
                    var nextIndices = new List<int>(indices.Length);
                    for (int i = 0; i < choices.Length; i++)
                    {
                        if (string.Equals(choices[i].Trim(), word, StringComparison.Ordinal)) continue;
                        nextChoices.Add(choices[i]);
                        if (i < indices.Length) nextIndices.Add(indices[i]);
                    }
                    choices = nextChoices.ToArray();
                    indices = nextIndices.ToArray();
                    highlight = choices.Length == 0 ? 0 : Math.Clamp(highlight, 0, choices.Length - 1);
                    var delCfg = ConfigStore.Shared.Config.Clone();
                    if (!string.IsNullOrWhiteSpace(delCfg.HostUrl) && (delCfg.EnableLearningUpload || delCfg.EnableAutoLexiconSync))
                        _ = Task.Run(async () => { try { await HostClient.Shared.BlockTermAsync(delCfg, word); } catch { } });
                }
                return Show();
            }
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
                    if (indices[highlight] == -1) return Finish(word);
                    var trimmed = OfflineTools.Trim(word, preedit, key == ']');
                    return Finish(trimmed.Text, true, key == ']' ? "last" : "first", word);
                }
                int selected = CandidateIndex(key, highlight);
                if (selected >= 0)
                {
                    if (selected >= choices.Length) return Show();
                    if (indices[selected] == -2)
                    {
                        highlight = selected;
                        return Finish(choices[selected], learn: true);
                    }
                    if (indices[selected] < 0) return Finish(choices[selected]);
                    key = '1' + indices[selected];
                    highlight = selected;
                }
            }
            if (preedit.Length == 0 && key is >= 32 and < 128)
            {
                var punctCfg = ConfigStore.Shared.Config;
                bool afterDigit = GetBoolProperty(root, "afterDigit", false);
                if (punctCfg.EnableAutoPairPunctuation &&
                    !OfflineTools.UseAscii((char)key, punctCfg.ProgrammerPunctuation, afterDigit) &&
                    OfflineTools.TryAutoPair((char)key) is { } autoPair)
                    return Finish(autoPair.Pair, learn: false, caretBack: autoPair.CaretBack);
                if (char.IsPunctuation((char)key) &&
                    OfflineTools.UseAscii((char)key, punctCfg.ProgrammerPunctuation, afterDigit))
                    return Finish(((char)key).ToString());
            }
            var state = _rime.Key(key, ConfigStore.Shared.Config.ProgrammerPunctuation);
            if (state == null) { if (preedit.Length != 0) return Show(); return "{}"; }
            Diagnostics.Observe(CompatibilitySignal.EngineResponse, hwnd, _activePid, service);
            // Never acknowledge a first letter unless the engine produced visible text.
            if (preedit.Length == 0 && state.Preedit.Length == 0 && state.Commit.Length == 0 &&
                key is >= 'a' and <= 'z' or >= 'A' and <= 'Z')
            {
                ResetLocal();
                return "{}";
            }
            if (state.Preedit.Length == 0) return Finish(state.Commit, key != 0xff0d && choices.Length > 0 && state.Commit == choices[highlight]);
            preedit = state.Preedit;
            page = state.Page;
            pageSize = state.PageSize;
            var settings = ConfigStore.Shared.Config;
            bool personalize = settings.EnableLearning && learningCategory.Length > 0 &&
                LearningPolicy.AllowsText(settings, preedit, previous);
            var hints = personalize ? sessionHints : null;
            bool Allowed(string value) => LearningPolicy.AllowsText(settings, value);
            var ranker = LocalCandidateReranker.Shared;
            var prevCtx = PrevContextString();
            // Keep mixed-case names selectable as one literal unit.
            bool literal = page == 0 && preedit.Any(char.IsAsciiLetterUpper) && preedit.All(char.IsAsciiLetter);
            var rankSw = Stopwatch.StartNew();
            (choices, indices) = ranker.RankPage(state.Items, preedit, previous, hints, learningCategory,
                personalize, Allowed, recall: page == 0 && !literal, prevContext: prevCtx);
            if (literal)
            {
                indices = [-1, .. indices.Where(i => state.Items[i] != preedit).Take(8)];
                choices = indices.Select(i => i < 0 ? preedit : state.Items[i]).ToArray();
            }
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
            rankSw.Stop();
            if (personalize && choices.Length > 0)
            {
                bool isInitialsQuery = page == 0 && !literal &&
                    TypingMetricsStore.ClassifyMode(preedit, choices[0]) == InputModeBucket.Initials;
                bool hadInitialsRecall = isInitialsQuery && indices.Contains(-2);
                TypingMetricsStore.Shared.RecordCandidateGeneration(
                    preedit, prevCtx, choices[0], rankSw.Elapsed.TotalMilliseconds, hadInitialsRecall);
            }
            return Show(state.Commit);
        }
    }
}

using TypeFlow.Native;

namespace TypeFlow.Core;

public sealed partial class TsfIpcServer
{
    private readonly CompositionLearning corrections = new();
    private readonly SessionPreferences sessionHints = new();
    private string learningCategory = "";
    private sealed record PendingLearning(long Seq, ConfirmedWord Word, LearningSignal[] Corrections,
        TypeFlowConfig Config, string Process, long Time, bool Prediction = false);
    private PendingLearning? learning, lastCommit;
    private long learningRevision;
    private int pageSize = 5;
    private int DisplayRank => CompositionLearning.DisplayRank(page, pageSize, highlight) +
        (page > 0 && pageSize < 9 && OfflineTools.Calendar(preedit.Replace(" ", ""), DateTime.Now) != null ? 1 : 0);

    private void ClearLearning()
    {
        corrections.Clear();
        learning = lastCommit = null;
        previous = "";
    }

    private void ObserveLearning(int key, nint hwnd)
    {
        var revision = ConfigStore.Shared.Config.LearningRevision;
        if (revision != learningRevision)
        {
            ClearLearning();
            sessionHints.Clear();
            ClearPredictions(hideHud: true);
            learningRevision = revision;
        }
        if (learning != null) ClearLearning(); // No success acknowledgement for the previous edit.
        lastCommit = null;
        var config = ConfigStore.Shared.Config;
        if (!config.EnableLearning && !config.EnableLearningUpload) { ClearLearning(); return; }
        if (key == 0xff08 && (!LearningPolicy.AllowsApp(config, WindowsAppCategory.ProcessName(hwnd)) ||
            !LearningPolicy.AllowsText(config, preedit))) { ClearLearning(); return; }
        corrections.Observe(key, preedit, Environment.TickCount64);
    }

    private void PrepareLearning(long seq, nint hwnd, string text, string? edge, string original)
    {
        var config = ConfigStore.Shared.Config;
        var process = WindowsAppCategory.ProcessName(hwnd);
        if (!config.EnableLearning && !config.EnableLearningUpload || !LearningPolicy.AllowsApp(config, process) ||
            !LearningPolicy.AllowsText(config, preedit, text, original, previous))
        {
            ClearLearning();
            return;
        }
        var now = Environment.TickCount64;
        var word = new ConfirmedWord(preedit, text, DisplayRank, previous, edge, original);
        var edits = edge == null ? corrections.Finish(preedit, text, now) : [];
        corrections.Clear();
        learning = new(seq, word, edits, config.Clone(), process!, now);
    }

    private void ConfirmLearning(long seq, nint hwnd, int deleted = 0)
    {
        var pending = deleted == 0 ? learning : lastCommit;
        if (pending == null || pending.Seq != seq) return;
        learning = lastCommit = null;
        var word = pending.Word;
        if (deleted > 0)
        {
            previous = "";
            if (word.Edge != null || deleted >= word.Word.Length || Environment.TickCount64 - pending.Time > 3000) return;
            word = word with { Word = word.Word[..^deleted], Edge = "first", Original = word.Word };
        }
        else if (!pending.Prediction && word.Edge == null && LearningPolicy.ShortWord(word.Word)) lastCommit = pending;
        previous = "";
        var target = clock.Target;
        var signals = deleted == 0 ? pending.Corrections.ToList() : [];
        if (word.Signal() is { } main) signals.Add(main);
        if (signals.Count == 0 && !pending.Prediction) return;
        _ = Task.Run(() =>
        {
            var blocked = WindowsAppCategory.ProcessName(hwnd) != pending.Process || LocalPrivacyGate.BlocksForeground(hwnd);
            lock (_stateLock)
            {
                if (clock.Target != target || pending.Config.LearningRevision != ConfigStore.Shared.Config.LearningRevision) return;
                if (blocked) { ClearLearning(); return; }
                if (!pending.Prediction && pending.Config.EnableLearning && word.Edge == null &&
                    !LocalCandidateReranker.Shared.IsBlocked(word.Code, word.Word))
                    sessionHints.Record(WindowsAppCategory.Classify(pending.Process), word.Code, word.Word, word.Previous);
                if (clock.Revision == seq && (pending.Prediction || deleted > 0 || lastCommit == pending) &&
                    LearningPolicy.ShortWord(word.Word) && word.Word.Length <= 6) previous = word.Word;
            }
            if (pending.Prediction)
            {
                LearningSyncManager.Shared.RecordPrediction(word, pending.Config, pending.Process);
                return;
            }
            foreach (var signal in signals)
                LearningSyncManager.Shared.Record(signal.Event, pending.Config, pending.Process, signal.Preference);
        });
    }
}

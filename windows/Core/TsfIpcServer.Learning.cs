using TypeFlow.Native;

namespace TypeFlow.Core;

public sealed partial class TsfIpcServer
{
    private readonly CompositionLearning corrections = new();
    private readonly SessionPreferences sessionHints = new();
    private readonly MisselectionTracker misselectionTracker = new();
    private readonly List<string> recentCommittedWords = [];
    private string learningCategory = "";
    private sealed record PendingLearning(long Seq, ConfirmedWord Word, LearningSignal[] Corrections,
        TypeFlowConfig Config, string Process, long Time, bool Prediction = false, bool WasRecalled = false);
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

    private void ResetSessionTrackers()
    {
        misselectionTracker.Reset();
        ConsecutivePhraseTracker.Shared.ResetChain();
        recentCommittedWords.Clear();
    }

    private string PrevContextString()
    {
        if (recentCommittedWords.Count == 0) return previous;
        var combined = string.Concat(recentCommittedWords);
        int end = combined.Length;
        int start = end;
        while (start > 0 && end - start < 12 && combined[start - 1] is >= '\u4E00' and <= '\u9FFF')
            start--;
        return start < end ? combined[start..end] : previous;
    }

    private string BuildPredictionContext(string rawText)
    {
        var combined = recentCommittedWords.Count > 0
            ? string.Concat(recentCommittedWords) + rawText
            : rawText;
        int end = combined.Length;
        int start = end;
        while (start > 0 && end - start < 12 && combined[start - 1] is >= '\u4E00' and <= '\u9FFF')
            start--;
        return start < end ? combined[start..end] : rawText;
    }

    private void AppendRecentWord(string text)
    {
        text = (text ?? "").Trim();
        if (text.Length == 0 || !text.All(ch => ch is >= '\u4E00' and <= '\u9FFF'))
        {
            recentCommittedWords.Clear();
            return;
        }
        recentCommittedWords.Add(text);
        while (recentCommittedWords.Count > 3)
            recentCommittedWords.RemoveAt(0);
    }

    private void ObserveLearning(int key, nint hwnd)
    {
        var revision = ConfigStore.Shared.Config.LearningRevision;
        if (revision != learningRevision)
        {
            ClearLearning();
            ResetSessionTrackers();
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
            ResetSessionTrackers();
            return;
        }
        var now = Environment.TickCount64;
        var top1 = choices.Length > 0 ? choices[0] : "";
        var prevCtx = PrevContextString();
        bool wasRecalled = highlight >= 0 && highlight < indices.Length && indices[highlight] == -2;
        var word = new ConfirmedWord(preedit, text, DisplayRank, previous, edge, original, top1, prevCtx, learningCategory);
        var edits = edge == null ? corrections.Finish(preedit, text, now) : [];
        corrections.Clear();
        learning = new(seq, word, edits, config.Clone(), process!, now, Prediction: false, WasRecalled: wasRecalled);
    }

    private void ConfirmLearning(long seq, nint hwnd, int deleted = 0)
    {
        if (deleted > 0)
        {
            misselectionTracker.RecordBackspace(deleted);
            ConsecutivePhraseTracker.Shared.ResetChain();
        }
        var pending = deleted == 0 ? learning : lastCommit;
        if (pending == null || pending.Seq != seq) return;
        learning = lastCommit = null;
        var word = pending.Word;
        if (deleted > 0)
        {
            previous = "";
            recentCommittedWords.Clear();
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
                if (blocked) { ClearLearning(); ResetSessionTrackers(); return; }
                if (!pending.Prediction && pending.Config.EnableLearning && word.Edge == null &&
                    !LocalCandidateReranker.Shared.IsBlocked(word.Code, word.Word))
                    sessionHints.Record(WindowsAppCategory.Classify(pending.Process), word.Code, word.Word, word.Previous);
                if (clock.Revision == seq && (pending.Prediction || deleted > 0 || lastCommit == pending) &&
                    LearningPolicy.ShortWord(word.Word) && word.Word.Length <= 6) previous = word.Word;
                if (deleted == 0 && (pending.Prediction || word.Edge == null))
                    AppendRecentWord(word.Word);
            }
            if (pending.Prediction)
            {
                LearningSyncManager.Shared.RecordPrediction(word, pending.Config, pending.Process);
                return;
            }
            if (deleted == 0 && word.Edge == null)
            {
                var correction = misselectionTracker.ConsumeCorrectionIfMatched(word.Code, word.Word);
                if (correction != null)
                {
                    LearningSyncManager.Shared.RecordMisselect(
                        pending.Config, correction.Code, correction.WrongText, correction.RightText,
                        correction.WrongRank, word.Rank, correction.PrevText, word.Category, pending.Process);
                    TypingMetricsStore.Shared.RecordQuickDeleteRetype();
                    TypingMetricsStore.Shared.RecordLearnedCorrectionOrBlock();
                }

                misselectionTracker.RecordCommit(word.Code, word.Word, word.Rank, word.Previous);

                if (pending.Config.EnableLearning)
                {
                    var promoted = ConsecutivePhraseTracker.Shared.RecordCommit(word.Code, word.Word);
                    foreach (var (phraseCode, phrase) in promoted)
                    {
                        if (LearningPolicy.AllowsText(pending.Config, phraseCode, phrase))
                            LocalCandidateReranker.Shared.RegisterSpeculativePhrase(phraseCode, phrase);
                    }
                }

                var compactCode = LearningPolicy.Compact(word.Code);
                int savedKeystrokes = TypingMetricsStore.ClassifyMode(word.Code, word.Word) == InputModeBucket.Initials &&
                    word.Word.Length > 0
                    ? Math.Max(0, word.Word.Length * 3 - compactCode.Length)
                    : 0;
                bool wasLearned = pending.WasRecalled || LocalCandidateReranker.Shared.IsPinned(word.Code, word.Word);
                TypingMetricsStore.Shared.RecordCommit(
                    word.Code, word.Word, Math.Max(0, word.Rank - 1),
                    wasRecalled: pending.WasRecalled, wasLearned: wasLearned, savedKeystrokes: savedKeystrokes);
            }
            foreach (var signal in signals)
                LearningSyncManager.Shared.Record(signal.Event, pending.Config, pending.Process, signal.Preference);
        });
    }
}

using TypeFlow.Native;
using System.Diagnostics;

namespace TypeFlow.Core;

internal sealed class PausePreview
{
    internal static PausePreview Shared { get; } = new();
    private readonly object _lock = new();
    private sealed record Entry(string Text, IntPtr Window, string Client, CancellationTokenSource Cancel, PreviewResult Preview);
    internal sealed record PreviewResult(Task<HostStreamResult> Result, string? AppCategory, ClientTransformTiming Timing);
    private Entry? _pending;

    private PausePreview() => ConfigStore.Shared.ConfigChanged += () =>
    {
        lock (_lock)
        {
            _pending?.Cancel.Cancel();
            _pending = null;
        }
    };

    internal void Start(string text, IntPtr window, string client, TypeFlowConfig config)
    {
        if (text.Length < 6 || !PinyinDetector.Analyze(text, config.ProtectedTerms).IsHighConfidencePinyin) return;
        lock (_lock)
        {
            if (_pending is { } same && same.Text == text && same.Window == window && same.Client == client) return;
            _pending?.Cancel.Cancel();
            var cancel = new CancellationTokenSource();
            var timing = new ClientTransformTiming(Stopwatch.GetTimestamp());
            var category = WindowsAppCategory.ForWindow(window);
            var result = new PreviewResult(RunAsync(text, window, client, config, category, timing, cancel.Token), category, timing);
            var entry = new Entry(text, window, client, cancel, result);
            _pending = entry;
            _ = ExpireAsync(entry);
        }
    }

    private static async Task<HostStreamResult> RunAsync(string text, IntPtr window, string client, TypeFlowConfig config, string? category, ClientTransformTiming timing, CancellationToken token)
    {
        if (await Task.Run(() => LocalPrivacyGate.BlocksForeground(window)).ConfigureAwait(false))
            throw new HostClientException("当前输入框受本地隐私保护");
        return await HostClient.Shared.StreamTimedTransformAsync(text, TransformAction.Convert, config,
            null, token, client, category, timing).ConfigureAwait(false);
    }

    private async Task ExpireAsync(Entry entry)
    {
        try
        {
            await entry.Preview.Result.ConfigureAwait(false);
            await Task.Delay(TimeSpan.FromSeconds(5)).ConfigureAwait(false);
        }
        catch (Exception) { /* A failed preview can be retried by the explicit conversion. */ }
        lock (_lock)
        {
            if (ReferenceEquals(entry, _pending)) _pending = null;
            entry.Cancel.Dispose();
        }
    }

    internal PreviewResult? Take(string text, IntPtr window, string client)
    {
        lock (_lock)
        {
            if (_pending is not { } entry || entry.Text != text || entry.Window != window || entry.Client != client)
                return null;
            _pending = null;
            return entry.Preview;
        }
    }
}

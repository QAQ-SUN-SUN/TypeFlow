using System.Diagnostics;
using System.Text.Json.Serialization;

namespace TypeFlow.Core;

internal sealed class ClientTransformTiming(long triggerTimestamp)
{
    private long _requestSentTimestamp;
    private long _firstCandidateTimestamp;

    public void RecordRequestSent(long timestamp) => _requestSentTimestamp = timestamp;

    public void RecordFirstCandidate(long timestamp) => _firstCandidateTimestamp = timestamp;

    public ClientLatencySample? Complete(long committedTimestamp)
    {
        if (triggerTimestamp <= 0 || _requestSentTimestamp < triggerTimestamp ||
            _firstCandidateTimestamp < _requestSentTimestamp || committedTimestamp < _firstCandidateTimestamp)
        {
            return null;
        }

        return new ClientLatencySample(
            ElapsedMs(_requestSentTimestamp),
            ElapsedMs(_firstCandidateTimestamp),
            ElapsedMs(committedTimestamp));
    }

    private long ElapsedMs(long timestamp) =>
        Stopwatch.GetElapsedTime(triggerTimestamp, timestamp).Ticks / TimeSpan.TicksPerMillisecond;
}

internal sealed record ClientLatencySample(
    [property: JsonPropertyName("request_sent_ms")] long RequestSentMs,
    [property: JsonPropertyName("first_token_ms")] long FirstTokenMs,
    [property: JsonPropertyName("committed_ms")] long CommittedMs);

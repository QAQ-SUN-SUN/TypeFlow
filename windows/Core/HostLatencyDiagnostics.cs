using System.Diagnostics;
using System.IO;
using System.Net;
using System.Net.Http;
using System.Net.Sockets;
using System.Text.Json;

namespace TypeFlow.Core;

internal sealed record HostLatencyRoute(
    int? TcpConnectMs,
    int? HealthMs,
    int? FirstCandidateMs,
    int? ServerFirstTokenMs,
    int? TransformMs,
    string? HealthError,
    string? TransformError);

internal sealed record HostLatencyReport(
    HostLatencyRoute Direct,
    HostLatencyRoute? SystemProxy,
    string? ProxyStatus);

public sealed partial class HostClient
{
    private static readonly TimeSpan HealthProbeTimeout = TimeSpan.FromSeconds(5);
    private static readonly TimeSpan TransformProbeTimeout = TimeSpan.FromSeconds(12);
    private const string DiagnosticInput = "jin tian tian qi hen hao";
    private const string DiagnosticClient = "win-diagnostics";

    internal async Task<HostLatencyReport> DiagnoseLatencyAsync(TypeFlowConfig config, CancellationToken ct)
    {
        var baseUrl = NormalizeBaseUrl(config.HostUrl);
        if (!Uri.TryCreate(baseUrl, UriKind.Absolute, out var hostUri)
            || string.IsNullOrEmpty(hostUri.Host)
            || !string.IsNullOrEmpty(hostUri.UserInfo)
            || !string.IsNullOrEmpty(hostUri.Query)
            || !string.IsNullOrEmpty(hostUri.Fragment))
        {
            throw new HostClientException("请填写有效的 TypeFlow 主机地址");
        }

        var probeConfig = new TypeFlowConfig
        {
            HostUrl = baseUrl,
            AccessToken = config.AccessToken,
            SelectedProfileId = config.SelectedProfileId,
            EnableMultiCandidates = false
        };
        var healthUri = new Uri($"{baseUrl}/health");
        var transformUri = new Uri($"{baseUrl}/v1/transform");
        var direct = await ProbeRouteAsync(healthUri, probeConfig, proxy: null, ct).ConfigureAwait(false);

        IWebProxy? systemProxy;
        try
        {
            systemProxy = await Task.Run(() => ResolveSystemProxy(transformUri), ct)
                .WaitAsync(HealthProbeTimeout, ct).ConfigureAwait(false);
        }
        catch (TimeoutException)
        {
            ct.ThrowIfCancellationRequested();
            return new HostLatencyReport(direct, null, "查询系统代理超时。");
        }
        catch (Exception) when (!ct.IsCancellationRequested)
        {
            return new HostLatencyReport(direct, null, "无法读取系统代理设置。");
        }

        if (systemProxy is null)
        {
            return new HostLatencyReport(direct, null, "系统代理设置对此主机使用直连。");
        }

        var proxied = await ProbeRouteAsync(healthUri, probeConfig, systemProxy, ct).ConfigureAwait(false);
        return new HostLatencyReport(direct, proxied, null);
    }

    private static IWebProxy? ResolveSystemProxy(Uri destination)
    {
        var systemProxy = HttpClient.DefaultProxy;
        if (systemProxy.IsBypassed(destination)) return null;

        // Use the same resolved route for both health and transform measurements.
        var proxyUri = systemProxy.GetProxy(destination);
        return proxyUri is null || proxyUri.Equals(destination)
            ? null
            : new ResolvedProxy(proxyUri, systemProxy.Credentials);
    }

    private sealed class ResolvedProxy(Uri proxyUri, ICredentials? credentials) : IWebProxy
    {
        public ICredentials? Credentials { get; set; } = credentials;
        public Uri GetProxy(Uri destination) => proxyUri;
        public bool IsBypassed(Uri host) => false;
    }

    private async Task<HostLatencyRoute> ProbeRouteAsync(
        Uri healthUri, TypeFlowConfig config, IWebProxy? proxy, CancellationToken ct)
    {
        int tcpConnectMs = -1;
        using var http = new HttpClient(new SocketsHttpHandler
        {
            UseProxy = proxy is not null,
            Proxy = proxy,
            AllowAutoRedirect = false,
            ConnectTimeout = HealthProbeTimeout,
            ConnectCallback = async (context, token) =>
            {
                var socket = new Socket(SocketType.Stream, ProtocolType.Tcp) { NoDelay = true };
                try
                {
                    var watch = Stopwatch.StartNew();
                    await socket.ConnectAsync(context.DnsEndPoint, token).ConfigureAwait(false);
                    Interlocked.CompareExchange(ref tcpConnectMs, (int)watch.ElapsedMilliseconds, -1);
                    return new NetworkStream(socket, ownsSocket: true);
                }
                catch
                {
                    socket.Dispose();
                    throw;
                }
            }
        }) { MaxResponseContentBufferSize = 64 * 1024 };

        int? healthMs = null;
        string? healthError = null;
        using (var timeout = CancellationTokenSource.CreateLinkedTokenSource(ct))
        {
            timeout.CancelAfter(HealthProbeTimeout);
            try
            {
                var watch = Stopwatch.StartNew();
                using var response = await http.GetAsync(healthUri, timeout.Token).ConfigureAwait(false);
                response.EnsureSuccessStatusCode();
                var elapsed = (int)watch.ElapsedMilliseconds;
                using var body = JsonDocument.Parse(await response.Content.ReadAsStringAsync(timeout.Token).ConfigureAwait(false));
                if (body.RootElement.ValueKind == JsonValueKind.Object
                    && body.RootElement.TryGetProperty("ok", out var ok) && ok.ValueKind == JsonValueKind.True)
                {
                    healthMs = elapsed;
                }
                else
                {
                    healthError = "主机返回了无效的健康检查结果。";
                }
            }
            catch (OperationCanceledException) when (!ct.IsCancellationRequested)
            {
                healthError = "健康检查超时。";
            }
            catch (HttpRequestException ex)
            {
                healthError = DescribeProbeHttpError(ex);
            }
            catch (JsonException)
            {
                healthError = "主机返回了无效的健康检查结果。";
            }
        }

        int? transformMs = null;
        HostStreamResult? transform = null;
        string? transformError = null;
        bool proxyWouldSeeToken = proxy is not null && healthUri.Scheme == Uri.UriSchemeHttp
            && !string.IsNullOrWhiteSpace(config.AccessToken);
        if (healthError is not null)
        {
            transformError = "健康检查未通过，已跳过转换。";
        }
        else if (proxyWouldSeeToken)
        {
            transformError = "当前主机使用 HTTP，已跳过需要令牌的代理转换。";
        }
        else
        {
            using var timeout = CancellationTokenSource.CreateLinkedTokenSource(ct);
            timeout.CancelAfter(TransformProbeTimeout);
            try
            {
                var watch = Stopwatch.StartNew();
                transform = await StreamTransformCoreAsync(http, DiagnosticInput, TransformAction.Convert,
                    config, onPartial: null, timeout.Token, DiagnosticClient).ConfigureAwait(false);
                transformMs = (int)watch.ElapsedMilliseconds;
            }
            catch (OperationCanceledException) when (!ct.IsCancellationRequested)
            {
                transformError = "转换超时。";
            }
            catch (HttpRequestException ex)
            {
                transformError = DescribeProbeHttpError(ex);
            }
            catch (HostClientException)
            {
                transformError = "主机未完成转换，请检查访问令牌和所选模型。";
            }
            catch (Exception ex) when (ex is IOException or JsonException)
            {
                transformError = "主机未返回完整的转换响应。";
            }
        }

        ct.ThrowIfCancellationRequested();
        int connectMs = Volatile.Read(ref tcpConnectMs);
        return new HostLatencyRoute(connectMs >= 0 ? connectMs : null, healthMs, transform?.FirstCandidateMs,
            transform?.ServerTtftMs, transformMs, healthError, transformError);
    }

    private static string DescribeProbeHttpError(HttpRequestException error)
    {
        if (error.StatusCode is HttpStatusCode statusCode)
        {
            return $"HTTP {(int)statusCode}。";
        }

        return error.HttpRequestError switch
        {
            HttpRequestError.NameResolutionError => "域名解析失败。",
            HttpRequestError.ConnectionError => "连接失败。",
            HttpRequestError.SecureConnectionError => "TLS 连接失败。",
            HttpRequestError.ProxyTunnelError => "代理隧道连接失败。",
            _ => "主机请求失败。"
        };
    }
}

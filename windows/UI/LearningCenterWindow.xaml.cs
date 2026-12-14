using System.Net;
using System.Net.Http;
using System.Windows;
using System.Windows.Controls;
using TypeFlow.Core;
using MessageBox = System.Windows.MessageBox;

namespace TypeFlow.UI;

public partial class LearningCenterWindow : Window
{
    private readonly TypeFlowConfig config = ConfigStore.Shared.Config.Clone();
    private readonly CancellationTokenSource lifetime = new();
    private readonly Dictionary<string, List<LearningItem>> cache = new();
    private string Kind => ((ComboBoxItem)Category.SelectedItem).Tag.ToString()!;
    private bool busy;

    public LearningCenterWindow()
    {
        InitializeComponent();
        Host.Text = Uri.TryCreate(config.HostUrl, UriKind.Absolute, out var url)
            ? $"主机 {url.Host}   ·   仅显示已上传的记录" : "仅显示主机已收到的记录";
        Category.SelectionChanged += async (_, _) => { Query.Clear(); await LoadRows(); };
        Loaded += async (_, _) => await LoadRows();
        Closed += (_, _) => lifetime.Cancel();
    }

    private void SelectRow(object sender, SelectionChangedEventArgs e)
    {
        if (Kind == "metrics")
        {
            Change.Visibility = Pin.Visibility = DemoteButton.Visibility = ResetDefaultButton.Visibility = Visibility.Collapsed;
            return;
        }
        var item = Rows.SelectedItem as LearningItem;
        Change.Content = item?.ActionTitle;
        Change.Visibility = item?.ActionTitle.Length > 0 ? Visibility.Visible : Visibility.Collapsed;
        bool canWordControl = item is { Kind: "word" or "demoted" } && !string.IsNullOrEmpty(item.Code);
        Pin.Visibility = item is { Kind: "memory", Source: "learned" } or { Kind: "word" or "entry" or "demoted" }
            ? Visibility.Visible : Visibility.Collapsed;
        Pin.Content = item is { Kind: "memory" }
            ? "置顶记忆"
            : (item?.Pinned == true ? "取消置顶" : "置顶");
        DemoteButton.Visibility = canWordControl ? Visibility.Visible : Visibility.Collapsed;
        ResetDefaultButton.Visibility = canWordControl ? Visibility.Visible : Visibility.Collapsed;
    }

    private void FilterChanged(object sender, TextChangedEventArgs e) => Filter();

    private void Filter()
    {
        if (Rows == null || Category.SelectedItem == null || Kind == "metrics") return;
        var query = Query.Text.Trim();
        var all = cache.GetValueOrDefault(Kind) ?? [];
        var filtered = all.Where(x => new[] { x.Text, x.Code, x.Previous, x.Label, x.StatusBadge }
            .Any(field => field.Contains(query, StringComparison.OrdinalIgnoreCase))).ToList();
        Rows.ItemsSource = filtered;
        Total.Text = $"{filtered.Count} / {all.Count} 条";
        Empty.Visibility = filtered.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
        Empty.Text = query.Length > 0 ? "没有匹配的记录" : "暂无记录";
    }

    private void SetBusy(bool value)
    {
        busy = value;
        Category.IsEnabled = Reload.IsEnabled = Rows.IsEnabled = Change.IsEnabled =
            Query.IsEnabled = Pin.IsEnabled = DemoteButton.IsEnabled =
            ResetDefaultButton.IsEnabled = ResetMetricsButton.IsEnabled = !value;
    }

    private void RefreshMetrics(string notice = "")
    {
        var snap = TypingMetricsStore.Shared.Snapshot();
        static string Pct(double value) => $"{value * 100.0:F1}%";
        static string FormatMode(string label, ModeMetrics m)
        {
            if (m.Commits <= 0) return $"{label}：暂无数据";
            double top1 = (double)m.Top1Hits / m.Commits * 100.0;
            double page1 = (double)m.Page1Hits / m.Commits * 100.0;
            double reselect = (double)m.ManualReselections / m.Commits * 100.0;
            return $"{label}：{m.Commits} 次  ·  首选 {top1:F1}%  ·  首屏 {page1:F1}%  ·  改选 {reselect:F1}%  ·  省键 {m.SavedKeystrokes}";
        }

        MetricTop1Rate.Text = snap.TotalCommits > 0 ? Pct(snap.Top1HitRate) : "—";
        MetricPage1Rate.Text = snap.TotalCommits > 0 ? Pct(snap.Page1HitRate) : "—";
        MetricReselectRate.Text = snap.TotalCommits > 0 ? Pct(snap.ManualReselectionRate) : "—";
        MetricQdrRate.Text = snap.TotalCommits > 0
            ? $"{Pct(snap.QuickDeleteRetypeRate)} ({snap.QuickDeletePerThousand:F1}‰)"
            : "—";
        MetricInitialsRecall.Text = Pct(snap.InitialsRecallRate);
        MetricStability.Text = Pct(snap.Top1StabilityRate);
        MetricMislearning.Text = Pct(snap.MislearningRate);
        MetricLatency.Text = $"{snap.LatencyP50Ms:F1} / {snap.LatencyP95Ms:F1} ms";
        MetricSavedKeys.Text = snap.SavedKeystrokes.ToString();

        MetricFullBreakdown.Text = FormatMode("全拼", snap.ByMode[InputModeBucket.Full]);
        MetricInitialsBreakdown.Text = FormatMode("简拼", snap.ByMode[InputModeBucket.Initials]);
        MetricMixedBreakdown.Text = FormatMode("混拼", snap.ByMode[InputModeBucket.Mixed]);

        Total.Text = $"累计 {snap.TotalCommits} 次选词";
        Status.Text = string.IsNullOrEmpty(notice)
            ? "本机输入体验统计仅保存在当前设备，不会上传到主机。"
            : notice;
    }

    private void ResetMetrics(object sender, RoutedEventArgs e)
    {
        if (busy) return;
        TypingMetricsStore.Shared.Reset();
        RefreshMetrics("已清空本机输入体验统计。");
    }

    private async void Refresh(object sender, RoutedEventArgs e)
    {
        if (Kind == "metrics")
        {
            RefreshMetrics("已刷新本机统计。");
            return;
        }
        cache.Clear();
        await LoadRows();
    }

    private async Task LoadRows(string notice = "")
    {
        var kind = Kind;
        if (kind == "metrics")
        {
            Rows.Visibility = Empty.Visibility = SearchLabel.Visibility = Query.Visibility = Visibility.Collapsed;
            Change.Visibility = Pin.Visibility = DemoteButton.Visibility = ResetDefaultButton.Visibility = Visibility.Collapsed;
            MetricsPanel.Visibility = Visibility.Visible;
            RefreshMetrics(notice);
            return;
        }

        MetricsPanel.Visibility = Visibility.Collapsed;
        Rows.Visibility = SearchLabel.Visibility = Query.Visibility = Visibility.Visible;
        SetBusy(true);
        Rows.Columns[^1].Header = kind == "blocked" ? "到期时间" : "最近记录";
        Rows.Columns[^1].SortMemberPath = kind == "blocked" ? "Expires" : "Timestamp";
        try
        {
            if (!cache.ContainsKey(kind))
            {
                Filter();
                Empty.Text = "正在读取…";
                Status.Text = notice;
                var json = await HostClient.Shared.ReadLearningCenter(config, kind, lifetime.Token);
                if (lifetime.IsCancellationRequested) return;
                if (kind == "memory")
                    cache[kind] = [.. LearningItem.Parse(json, "pinned"), .. LearningItem.Parse(json, "learned")];
                else if (kind == "entry") cache[kind] = LearningItem.Parse(json, "entries").ToList();
                else
                {
                    var items = LearningItem.Parse(json, "items").ToList();
                    var demotedSection = LearningItem.TryParse(json, "demoted").ToList();
                    var devices = LearningItem.Parse(json, "devices").ToList();
                    var words = items.Where(x => x.Kind is "word" or "demoted")
                        .Concat(demotedSection)
                        .OrderByDescending(x => x.Pinned)
                        .ThenByDescending(x => x.Timestamp)
                        .ToList();
                    cache["word"] = words;
                    foreach (var key in new[] { "context", "typo", "blocked" })
                        cache[key] = items.Where(x => x.Kind == key).OrderByDescending(x => x.Timestamp).ToList();
                    cache["device"] = devices;
                }
            }
            Filter();
            Status.Text = notice + (kind switch
            {
                "blocked" => "解除屏蔽后可重新学习，旧权重不会自动恢复。",
                "context" => "搭配表示相邻短词。屏蔽整词会影响它的所有搭配。",
                "device" => "最近记录为设备上报时间，不代表设备当前在线。",
                "entry" => "可返回「词库与学习」添加词条或修改拼音。",
                _ => "修改会影响使用同一主机的设备。可在「词库与学习」立即同步。"
            });
        }
        catch (Exception ex)
        {
            Empty.Text = "暂时无法读取记录";
            Status.Text = notice + Describe(ex);
        }
        finally { SetBusy(false); }
    }

    private static string Describe(Exception ex) => ex switch
    {
        HttpRequestException { StatusCode: HttpStatusCode.NotFound } => "主机不支持此功能，请更新主机。",
        HttpRequestException { StatusCode: HttpStatusCode.Unauthorized or HttpStatusCode.Forbidden } => "请检查主机访问令牌。",
        HostClientException => ex.Message,
        _ => "请检查主机连接与版本，再刷新记录。"
    };

    private async void PinItem(object sender, RoutedEventArgs e)
    {
        if (busy || Rows.SelectedItem is not LearningItem item) return;
        if (item.Kind is "word" or "demoted" && !string.IsNullOrEmpty(item.Code))
        {
            var op = item.Pinned ? "unpin" : "pin";
            var title = item.Pinned ? "取消置顶" : "置顶";
            var detail = item.Pinned
                ? $"取消编码「{item.Code}」对「{item.Text}」的首位固定。"
                : $"输入编码「{item.Code}」时优先固定「{item.Text}」在首位。";
            await ApplyControl(item, op, title, detail, recordCorrection: false);
            return;
        }
        await Apply(true);
    }

    private async void DemoteItem(object sender, RoutedEventArgs e)
    {
        if (busy || Rows.SelectedItem is not LearningItem item) return;
        await ApplyControl(item, "demote", "降低优先级",
            $"降低编码「{item.Code}」下「{item.Text}」的排序权重，并在 14 天内逐渐衰减。", recordCorrection: true);
    }

    private async void ResetDefaultItem(object sender, RoutedEventArgs e)
    {
        if (busy || Rows.SelectedItem is not LearningItem item) return;
        await ApplyControl(item, "reset", "恢复默认词频",
            $"清除编码「{item.Code}」下「{item.Text}」的本地与主机学习权重、置顶及降权状态。", recordCorrection: true);
    }

    private async void ChangeItem(object sender, RoutedEventArgs e) => await Apply(false);

    private async Task ApplyControl(LearningItem item, string op, string title, string detail, bool recordCorrection)
    {
        if (MessageBox.Show(this, $"要对「{item.Text}」执行“{title}”吗？\n{detail}\n这会影响共用主机的设备。",
                title, MessageBoxButton.OKCancel, MessageBoxImage.Question, MessageBoxResult.Cancel) != MessageBoxResult.OK) return;
        SetBusy(true);
        try
        {
            var synced = await HostClient.Shared.ControlLearningItemAsync(config, op, item, lifetime.Token);
            if (recordCorrection)
                TypingMetricsStore.Shared.RecordLearnedCorrectionOrBlock();
            cache.Clear();
            if (!lifetime.IsCancellationRequested)
                await LoadRows(synced ? "主机已处理。" : "已在本机生效，待联网后同步到主机。");
        }
        catch (Exception ex) { Status.Text = Describe(ex); }
        finally { SetBusy(false); }
    }

    private async Task Apply(bool pin)
    {
        if (busy || Rows.SelectedItem is not LearningItem item) return;
        var title = pin ? "置顶记忆" : item.ActionTitle;
        var detail = pin ? "主机会优先匹配这条 AI 记忆，并尝试同步到个人词库。" : item.Confirmation;
        if (MessageBox.Show(this, $"要对「{item.Text}」执行“{title}”吗？\n{detail}\n这会影响共用主机的设备。",
                title, MessageBoxButton.OKCancel, MessageBoxImage.Question, MessageBoxResult.Cancel) != MessageBoxResult.OK) return;
        SetBusy(true);
        try
        {
            var host = HostClient.Shared;
            if (pin) await host.PinLearningItem(config, item);
            else await host.ChangeLearningItem(config, item);
            cache.Clear();
            if (!lifetime.IsCancellationRequested) await LoadRows("主机已处理。");
        }
        catch (Exception ex) { Status.Text = Describe(ex); }
        finally { SetBusy(false); }
    }
}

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
        var item = Rows.SelectedItem as LearningItem;
        Change.Content = item?.ActionTitle;
        Change.Visibility = item?.ActionTitle.Length > 0 ? Visibility.Visible : Visibility.Collapsed;
        Pin.Visibility = item is { Kind: "memory", Source: "learned" } or { Kind: "word" or "entry" }
            ? Visibility.Visible : Visibility.Collapsed;
    }

    private void FilterChanged(object sender, TextChangedEventArgs e) => Filter();

    private void Filter()
    {
        if (Rows == null || Category.SelectedItem == null) return;
        var query = Query.Text.Trim();
        var all = cache.GetValueOrDefault(Kind) ?? [];
        var filtered = all.Where(x => new[] { x.Text, x.Code, x.Previous, x.Label }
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
            Query.IsEnabled = Pin.IsEnabled = !value;
    }

    private async void Refresh(object sender, RoutedEventArgs e)
    {
        cache.Clear();
        await LoadRows();
    }

    private async Task LoadRows(string notice = "")
    {
        var kind = Kind;
        SetBusy(true);
        Rows.Columns[5].Header = kind == "blocked" ? "到期时间" : "最近记录";
        Rows.Columns[5].SortMemberPath = kind == "blocked" ? "Expires" : "Timestamp";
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
                    var devices = LearningItem.Parse(json, "devices").ToList();
                    foreach (var key in new[] { "word", "context", "typo", "blocked" })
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

    private async void PinItem(object sender, RoutedEventArgs e) => await Apply(true);
    private async void ChangeItem(object sender, RoutedEventArgs e) => await Apply(false);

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

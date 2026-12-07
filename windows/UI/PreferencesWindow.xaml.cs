using System.Windows;
using System.Windows.Controls;
using TypeFlow.Core;

namespace TypeFlow.UI;

public partial class PreferencesWindow : Window
{
    private bool _loadingUi;

    public PreferencesWindow()
    {
        InitializeComponent();
        InitControls();
        LoadFromStore();
    }

    private void InitControls()
    {
        HotkeyComboBox.ItemsSource = Enum.GetValues<HotkeyOption>()
            .Select(o => new KeyValuePair<HotkeyOption, string>(o, o.GetDisplayName()))
            .ToList();
        HotkeyComboBox.DisplayMemberPath = "Value";
        HotkeyComboBox.SelectedValuePath = "Key";
    }

    public void LoadFromStore()
    {
        _loadingUi = true;
        try
        {
            var cfg = ConfigStore.Shared.Config;
            HostUrlBox.Text = cfg.HostUrl;
            AccessTokenBox.Text = cfg.AccessToken;

            ProfilesListBox.ItemsSource = cfg.CachedProfiles.ToList();
            if (!string.IsNullOrEmpty(cfg.SelectedProfileId))
            {
                var found = cfg.CachedProfiles.FirstOrDefault(p => p.Id == cfg.SelectedProfileId);
                if (found != null) ProfilesListBox.SelectedItem = found;
            }

            HotkeyComboBox.SelectedValue = cfg.ConvertHotkey;
            DoubleRightShiftCheck.IsChecked = cfg.EnableDoubleTapRightShift;
            SuppressPeriodCheck.IsChecked = cfg.SuppressTrailingPeriod;
            AddCjkSpacingCheck.IsChecked = cfg.AddCjkSpacing;
            MultiCandidatesCheck.IsChecked = cfg.EnableMultiCandidates;
            AutoHideSlider.Value = cfg.CandidateAutoHideSeconds;
            AutoHideLabel.Text = $"候选浮窗自动隐藏：{cfg.CandidateAutoHideSeconds:F1} 秒";

            TermsTextBox.Text = string.Join(", ", cfg.ProtectedTerms);
            TermsCountText.Text = $"当前已保护 {cfg.ProtectedTerms.Count} 个词汇";
            PlayModelLabel.Text = $"当前模型：{cfg.GetActiveProfileDisplayName()}";
        }
        finally
        {
            _loadingUi = false;
        }
    }

    private async void SaveAndSyncBtn_Click(object sender, RoutedEventArgs e)
    {
        var url = HostUrlBox.Text.Trim();
        var token = AccessTokenBox.Text.Trim();
        ConfigStore.Shared.Update(cfg =>
        {
            cfg.HostUrl = url;
            cfg.AccessToken = token;
        });

        SaveAndSyncBtn.IsEnabled = false;
        SyncStatusText.Text = "正在连接主机…";
        try
        {
            var resp = await HostClient.Shared.FetchProfilesAsync(url, token);
            ConfigStore.Shared.Update(cfg =>
            {
                cfg.CachedProfiles = resp.Profiles;
                if (string.IsNullOrEmpty(cfg.SelectedProfileId) ||
                    !resp.Profiles.Any(p => p.Id == cfg.SelectedProfileId))
                {
                    cfg.SelectedProfileId = resp.ActiveProfileId;
                }
            });
            LoadFromStore();
            SyncStatusText.Text = $"已连接，同步到 {resp.Profiles.Count} 个预留模型接口";
        }
        catch (Exception ex)
        {
            SyncStatusText.Text = $"失败：{ex.Message}";
        }
        finally
        {
            SaveAndSyncBtn.IsEnabled = true;
        }
    }

    private void ProfilesListBox_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (_loadingUi) return;
        if (ProfilesListBox.SelectedItem is RemoteProfileInfo prof)
        {
            ConfigStore.Shared.Update(cfg => cfg.SelectedProfileId = prof.Id);
            PlayModelLabel.Text = $"当前模型：{prof.Name}";
        }
    }

    private void BehaviorControl_Changed(object sender, RoutedEventArgs e)
    {
        if (_loadingUi) return;
        ConfigStore.Shared.Update(cfg =>
        {
            if (HotkeyComboBox.SelectedValue is HotkeyOption opt)
                cfg.ConvertHotkey = opt;
            cfg.EnableDoubleTapRightShift = DoubleRightShiftCheck.IsChecked == true;
            cfg.SuppressTrailingPeriod = SuppressPeriodCheck.IsChecked == true;
            cfg.AddCjkSpacing = AddCjkSpacingCheck.IsChecked == true;
            cfg.EnableMultiCandidates = MultiCandidatesCheck.IsChecked == true;
        });
    }

    private void AutoHideSlider_ValueChanged(object sender, RoutedPropertyChangedEventArgs<double> e)
    {
        if (_loadingUi) return;
        AutoHideLabel.Text = $"候选浮窗自动隐藏：{e.NewValue:F1} 秒";
        ConfigStore.Shared.Update(cfg => cfg.CandidateAutoHideSeconds = e.NewValue);
    }

    private void TermsTextBox_TextChanged(object sender, TextChangedEventArgs e)
    {
        if (_loadingUi) return;
        var parsed = TermsTextBox.Text
            .Split([',', '，', '\n', '\r'], StringSplitOptions.RemoveEmptyEntries)
            .Select(s => s.Trim())
            .Where(s => !string.IsNullOrEmpty(s))
            .ToList();
        ConfigStore.Shared.Update(cfg => cfg.ProtectedTerms = parsed);
        TermsCountText.Text = $"当前已保护 {parsed.Count} 个词汇";
    }

    private void ResetTermsBtn_Click(object sender, RoutedEventArgs e)
    {
        var defaults = TypeFlowConfig.DefaultProtectedTerms();
        ConfigStore.Shared.Update(cfg => cfg.ProtectedTerms = defaults);
        LoadFromStore();
    }

    private async void PlayRunBtn_Click(object sender, RoutedEventArgs e)
    {
        var input = PlayInputBox.Text;
        if (string.IsNullOrWhiteSpace(input)) return;

        var action = TransformAction.Convert;
        if (PlayActionCombo.SelectedItem is ComboBoxItem item && item.Tag is string tag)
        {
            action = tag switch
            {
                "Polish" => TransformAction.Polish,
                "Translate" => TransformAction.Translate,
                _ => TransformAction.Convert
            };
        }

        PlayRunBtn.IsEnabled = false;
        PlayRunBtn.Content = "转换中…";
        PlayMetricsText.Text = "";
        PlayOutputBox.Text = "";

        try
        {
            var cfg = ConfigStore.Shared.Config.Clone();
            var result = await HostClient.Shared.StreamTransformAsync(
                input,
                action,
                cfg,
                partials => Dispatcher.Invoke(() =>
                {
                    PlayOutputBox.Text = FormatCandidates(partials);
                }),
                CancellationToken.None);

            PlayOutputBox.Text = FormatCandidates(result.Candidates);
            PlayMetricsText.Text = $"首字 {result.TtftMs}ms · 总耗时 {result.TotalMs}ms";
        }
        catch (Exception ex)
        {
            PlayOutputBox.Text = $"错误：{ex.Message}";
        }
        finally
        {
            PlayRunBtn.IsEnabled = true;
            PlayRunBtn.Content = "运行测试";
        }
    }

    private static string FormatCandidates(List<string> candidates)
    {
        if (candidates.Count <= 1) return candidates.FirstOrDefault() ?? "";
        return string.Join(Environment.NewLine, candidates.Select((c, i) => $"{i + 1}. {c}"));
    }
}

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
            CapsLockTriggerCheck.IsChecked = cfg.EnableCapsLockTrigger;
            CapsLockDoubleTapCheck.IsChecked = cfg.EnableCapsLockDoubleTapAction;
            CapsLockDoubleTapCheck.IsEnabled = cfg.EnableCapsLockTrigger;

            int autoPauseMs = Math.Clamp(cfg.AutoPauseDelayMs, 250, 1500);
            AutoPauseTriggerCheck.IsChecked = cfg.EnableAutoPauseTrigger;
            AutoPauseDelaySlider.Value = autoPauseMs;
            AutoPauseDelaySlider.IsEnabled = cfg.EnableAutoPauseTrigger;
            AutoPauseDelayLabel.Text = $"停顿延迟：{autoPauseMs} ms";
            AutoBoundaryTriggerCheck.IsChecked = cfg.EnableAutoBoundaryTrigger;

            SuppressPeriodCheck.IsChecked = cfg.SuppressTrailingPeriod;
            AddCjkSpacingCheck.IsChecked = cfg.AddCjkSpacing;
            MultiCandidatesCheck.IsChecked = cfg.EnableMultiCandidates;
            AutoHideSlider.Value = cfg.CandidateAutoHideSeconds;
            AutoHideLabel.Text = $"候选浮窗自动隐藏：{cfg.CandidateAutoHideSeconds:F1} 秒";

            TermsTextBox.Text = string.Join(", ", cfg.ProtectedTerms);
            TermsCountText.Text = $"当前已保护 {cfg.ProtectedTerms.Count} 个词汇";
            PlayModelLabel.Text = $"当前模型：{cfg.GetActiveProfileDisplayName()}";
            AutoCheckUpdatesCheck.IsChecked = cfg.AutoCheckUpdates;
            VersionStatusText.Text = $"当前版本：v{UpdateManager.CurrentVersion}";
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

    private void AutoCheckUpdatesCheck_Changed(object sender, RoutedEventArgs e)
    {
        if (_loadingUi) return;
        ConfigStore.Shared.Update(cfg => cfg.AutoCheckUpdates = AutoCheckUpdatesCheck.IsChecked == true);
    }

    private async void CheckUpdateBtn_Click(object sender, RoutedEventArgs e)
    {
        CheckUpdateBtn.IsEnabled = false;
        VersionStatusText.Text = "正在检查更新…";
        try
        {
            var res = await UpdateManager.Shared.CheckForUpdatesAsync(ConfigStore.Shared.Config, force: true);
            if (!res.HasUpdate)
            {
                VersionStatusText.Text = $"当前已是最新版本（v{UpdateManager.CurrentVersion}）";
                return;
            }

            VersionStatusText.Text = $"发现新版本 v{res.LatestVersion}（当前 v{res.CurrentVersion}）";
            if (System.Windows.Application.Current is App app)
            {
                await app.CheckAndPromptUpdateAsync(interactive: true);
            }
        }
        catch (Exception ex)
        {
            VersionStatusText.Text = $"检查更新失败：{ex.Message}";
        }
        finally
        {
            CheckUpdateBtn.IsEnabled = true;
        }
    }

    private void BehaviorControl_Changed(object sender, RoutedEventArgs e)
    {
        if (_loadingUi) return;

        bool capsEnabled = CapsLockTriggerCheck.IsChecked == true;
        CapsLockDoubleTapCheck.IsEnabled = capsEnabled;

        bool autoPauseEnabled = AutoPauseTriggerCheck.IsChecked == true;
        AutoPauseDelaySlider.IsEnabled = autoPauseEnabled;

        ConfigStore.Shared.Update(cfg =>
        {
            if (HotkeyComboBox.SelectedValue is HotkeyOption opt)
                cfg.ConvertHotkey = opt;
            cfg.EnableDoubleTapRightShift = DoubleRightShiftCheck.IsChecked == true;
            cfg.EnableCapsLockTrigger = capsEnabled;
            cfg.EnableCapsLockDoubleTapAction = CapsLockDoubleTapCheck.IsChecked == true;
            cfg.EnableAutoPauseTrigger = autoPauseEnabled;
            cfg.EnableAutoBoundaryTrigger = AutoBoundaryTriggerCheck.IsChecked == true;
            cfg.SuppressTrailingPeriod = SuppressPeriodCheck.IsChecked == true;
            cfg.AddCjkSpacing = AddCjkSpacingCheck.IsChecked == true;
            cfg.EnableMultiCandidates = MultiCandidatesCheck.IsChecked == true;
        });
    }

    private void AutoPauseDelaySlider_ValueChanged(object sender, RoutedPropertyChangedEventArgs<double> e)
    {
        if (_loadingUi) return;
        int ms = Math.Clamp((int)Math.Round(e.NewValue), 250, 1500);
        AutoPauseDelayLabel.Text = $"停顿延迟：{ms} ms";
        ConfigStore.Shared.Update(cfg => cfg.AutoPauseDelayMs = ms);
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

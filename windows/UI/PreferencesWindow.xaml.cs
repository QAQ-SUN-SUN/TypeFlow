using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using TypeFlow.Core;

namespace TypeFlow.UI;

public partial class PreferencesWindow : Window
{
    private bool _loadingUi = true;
    private CancellationTokenSource? _playRequest;
    private CancellationTokenSource? _latencyDiagnosis;
    private readonly CompatibilityDiagnostics _compatibility;
    private readonly System.Windows.Threading.DispatcherTimer _compatibilityTimer = new() { Interval = TimeSpan.FromMilliseconds(250) };

    public PreferencesWindow() : this(TsfIpcServer.Shared.Diagnostics) { }

    internal PreferencesWindow(CompatibilityDiagnostics compatibility)
    {
        _compatibility = compatibility;
        InitializeComponent();
        _compatibilityTimer.Tick += RefreshCompatibility;
        Width = Math.Min(Width, SystemParameters.WorkArea.Width);
        Height = Math.Min(Height, SystemParameters.WorkArea.Height);
        RimeEngine.Shared.Changed += RefreshRime;
        InitControls();
        LoadFromStore();
        LearningSyncManager.Shared.EntriesChanged += RefreshTerms;
        ShowCachedTerms();
        ClipboardSyncManager.Shared.ItemsChanged += RefreshClipboard;
        ShowClipboardItems();
    }

    protected override void OnClosed(EventArgs e)
    {
        ClearCompatibility();
        _latencyDiagnosis?.Cancel();
        _playRequest?.Cancel();
        RimeEngine.Shared.Changed -= RefreshRime;
        LearningSyncManager.Shared.EntriesChanged -= RefreshTerms;
        ClipboardSyncManager.Shared.ItemsChanged -= RefreshClipboard;
        base.OnClosed(e);
    }

    private void ToggleCompatibility(object sender, RoutedEventArgs e)
    {
        if (CompatibilityPanel.Visibility == Visibility.Visible)
        {
            ClearCompatibility();
            return;
        }
        _compatibility.Start();
        ModelTestPanel.Visibility = Visibility.Collapsed;
        CompatibilityPanel.Visibility = Visibility.Visible;
        CompatibilityButton.Content = "关闭并清除";
        _compatibilityTimer.Start();
        RefreshCompatibility(this, EventArgs.Empty);
    }

    private void RefreshCompatibility(object? sender, EventArgs e)
    {
        var (seconds, result) = _compatibility.Read();
        CompatibilityStatus.Text = seconds == 0 ? "兼容诊断已结束 · 结果已冻结" : $"兼容诊断 · 剩余 {seconds} 秒";
        CompatibilityResult.Text = result.Describe();
        if (seconds == 0) _compatibilityTimer.Stop();
    }

    private void ClearCompatibility()
    {
        _compatibilityTimer.Stop();
        _compatibility.Clear();
        CompatibilityResult.Text = CompatibilityStatus.Text = "";
        CompatibilityPanel.Visibility = Visibility.Collapsed;
        CompatibilityButton.Content = "启动兼容诊断（60 秒）";
        ModelTestPanel.Visibility = Visibility.Visible;
    }

    private void DeployRime(object sender, RoutedEventArgs e) => RimeEngine.Shared.Redeploy(whenIdle: true);
    private void RefreshRime() => Dispatcher.BeginInvoke(() => RimeStatus.Text = ConfigStore.Shared.Config.EnableLocalRime ? RimeEngine.Shared.Status : "已关闭，使用云端模式");

    private void OpenLearningCenter(object sender, RoutedEventArgs e) =>
        new LearningCenterWindow { Owner = this }.ShowDialog();

    private void InitControls()
    {
        HotkeyComboBox.ItemsSource = Enum.GetValues<HotkeyOption>()
            .Select(o => new KeyValuePair<HotkeyOption, string>(o, o.GetDisplayName()))
            .ToList();
        HotkeyComboBox.DisplayMemberPath = "Value";
        HotkeyComboBox.SelectedValuePath = "Key";

        PinyinSchemeComboBox.ItemsSource = PinyinSchemes.All;
        PinyinSchemeComboBox.DisplayMemberPath = "Value";
        PinyinSchemeComboBox.SelectedValuePath = "Key";
    }

    private void UpdateFuzzyControlsEnabled(string scheme, bool strict)
    {
        bool enabled = !strict && PinyinSchemes.Normalize(scheme) == PinyinSchemes.Quanpin;
        FuzzyZhChShCheck.IsEnabled = enabled;
        FuzzyNasalCheck.IsEnabled = enabled;
        FuzzyLNCheck.IsEnabled = enabled;
        FuzzyFHCheck.IsEnabled = enabled;
        FuzzyRLCheck.IsEnabled = enabled;
        FuzzyIangUangCheck.IsEnabled = enabled;
    }

    public void LoadFromStore()
    {
        _loadingUi = true;
        try
        {
            var cfg = ConfigStore.Shared.Config;
            HostUrlBox.Text = cfg.HostUrl;
            AccessTokenBox.Password = cfg.AccessToken;
            PreserveColloquialCheck.IsChecked = cfg.PreserveColloquial;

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
            SyncEnabled.IsChecked = cfg.EnableAutoLexiconSync;
            ClipboardSyncCheck.IsChecked = cfg.EnableClipboardSync;
            LocalRime.IsChecked = cfg.EnableLocalRime;
            string scheme = PinyinSchemes.Normalize(cfg.PinyinScheme);
            PinyinSchemeComboBox.SelectedValue = scheme;
            Strict.IsChecked = cfg.StrictPinyin;
            FuzzyZhChShCheck.IsChecked = cfg.FuzzyZhChSh;
            FuzzyNasalCheck.IsChecked = cfg.FuzzyNasal;
            FuzzyLNCheck.IsChecked = cfg.FuzzyLN;
            FuzzyFHCheck.IsChecked = cfg.FuzzyFH;
            FuzzyRLCheck.IsChecked = cfg.FuzzyRL;
            FuzzyIangUangCheck.IsChecked = cfg.FuzzyIangUang;
            UpdateFuzzyControlsEnabled(scheme, cfg.StrictPinyin);
            EmojiSuggestionsCheck.IsChecked = cfg.EnableEmojiSuggestions;
            NextWordPredictionCheck.IsChecked = cfg.EnableNextWordPrediction;
            Programmer.IsChecked = cfg.ProgrammerPunctuation;
            RefreshRime();
            LearningEnabled.IsChecked = cfg.EnableLearning;
            UploadEnabled.IsChecked = cfg.EnableLearningUpload;
            FeedbackEnabled.IsChecked = cfg.EnableAiFeedback;
            BlockedApps.Text = cfg.NoLearningApps;
            BlockedTerms.Text = cfg.NoLearningTerms;
            DevAuto.IsChecked = cfg.DisableAutoTriggerInDevApps;
            DevAscii.IsChecked = cfg.EnableAutoAsciiForDevApps;
            DevProcesses.Text = cfg.DevProcesses;
            PausePreviewCheck.IsChecked = cfg.EnablePausePreview;
            AutoPauseTriggerCheck.IsChecked = cfg.EnableAutoPauseTrigger;
            AutoPauseDelaySlider.Value = autoPauseMs;
            AutoPauseDelaySlider.IsEnabled = cfg.EnableAutoPauseTrigger;
            AutoPauseDelayLabel.Text = $"停顿延迟：{autoPauseMs} ms";
            AutoBoundaryTriggerCheck.IsChecked = cfg.EnableAutoBoundaryTrigger;

            SuppressPeriodCheck.IsChecked = cfg.SuppressTrailingPeriod;
            AddCjkSpacingCheck.IsChecked = cfg.AddCjkSpacing;
            EnglishAutoSpaceCheck.IsChecked = cfg.EnglishAutoSpace;
            EnglishAutoCapitalizeCheck.IsChecked = cfg.EnglishAutoCapitalize;
            AutoPairPunctuationCheck.IsChecked = cfg.EnableAutoPairPunctuation;
            MultiCandidatesCheck.IsChecked = cfg.EnableMultiCandidates;
            AutoHideSlider.Value = cfg.CandidateAutoHideSeconds;
            AutoHideLabel.Text = $"候选浮窗自动隐藏：{cfg.CandidateAutoHideSeconds:F1} 秒";

            TermsTextBox.Text = string.Join(", ", cfg.ProtectedTerms);
            TermsCountText.Text = $"当前已保护 {cfg.ProtectedTerms.Count} 个词汇";
            PlayModelLabel.Text = $"当前模型：{cfg.GetActiveProfileDisplayName()}";
            AutoCheckUpdatesCheck.IsChecked = cfg.AutoCheckUpdates;
            SilentUpdatesCheck.IsChecked = cfg.SilentAppUpdates;
            VersionStatusText.Text = $"当前版本：v{UpdateManager.CurrentVersion}";
        }
        finally
        {
            _loadingUi = false;
        }
    }

    private async void SaveAndSyncBtn_Click(object sender, RoutedEventArgs e)
    {
        var uri = HostClient.ParseBaseUrl(HostUrlBox.Text);
        if (uri == null)
        {
            SyncStatusText.Text = "请填写主机基础地址（如 https://ime.example.com），不要包含账号、查询参数或片段。";
            HostUrlBox.Focus();
            return;
        }
        var url = uri.OriginalString.TrimEnd('/');
        HostUrlBox.Text = url;
        var token = AccessTokenBox.Password.Trim();
        ConfigStore.Shared.Update(cfg =>
        {
            if (cfg.HostUrl != url || cfg.AccessToken != token)
                TermsList.ItemsSource = MemoryList.ItemsSource = null;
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
            SyncStatusText.Text = $"已连接，已同步 {resp.Profiles.Count} 个模型";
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
        ConfigStore.Shared.Update(cfg =>
        {
            cfg.AutoCheckUpdates = AutoCheckUpdatesCheck.IsChecked == true;
            cfg.SilentAppUpdates = SilentUpdatesCheck.IsChecked == true;
        });
    }

    private async void CheckUpdateBtn_Click(object sender, RoutedEventArgs e)
    {
        CheckUpdateBtn.IsEnabled = false;
        VersionStatusText.Text = "正在检查更新…";
        try
        {
            if (System.Windows.Application.Current is App app)
            {
                await app.CheckAndPromptUpdateAsync(interactive: true, status: text => VersionStatusText.Text = text);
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

        string scheme = PinyinSchemes.Normalize(PinyinSchemeComboBox.SelectedValue as string);
        bool strict = Strict.IsChecked == true;
        UpdateFuzzyControlsEnabled(scheme, strict);

        ConfigStore.Shared.Update(cfg =>
        {
            if (HotkeyComboBox.SelectedValue is HotkeyOption opt)
                cfg.ConvertHotkey = opt;
            cfg.PreserveColloquial = PreserveColloquialCheck.IsChecked == true;
            cfg.EnableDoubleTapRightShift = DoubleRightShiftCheck.IsChecked == true;
            cfg.EnableCapsLockTrigger = capsEnabled;
            cfg.EnableCapsLockDoubleTapAction = CapsLockDoubleTapCheck.IsChecked == true;
            cfg.EnableAutoLexiconSync = SyncEnabled.IsChecked == true;
            cfg.EnableClipboardSync = ClipboardSyncCheck.IsChecked == true;
            cfg.EnableLocalRime = LocalRime.IsChecked == true;
            cfg.PinyinScheme = scheme;
            cfg.StrictPinyin = strict;
            cfg.FuzzyZhChSh = FuzzyZhChShCheck.IsChecked == true;
            cfg.FuzzyNasal = FuzzyNasalCheck.IsChecked == true;
            cfg.FuzzyLN = FuzzyLNCheck.IsChecked == true;
            cfg.FuzzyFH = FuzzyFHCheck.IsChecked == true;
            cfg.FuzzyRL = FuzzyRLCheck.IsChecked == true;
            cfg.FuzzyIangUang = FuzzyIangUangCheck.IsChecked == true;
            cfg.EnableEmojiSuggestions = EmojiSuggestionsCheck.IsChecked == true;
            cfg.EnableNextWordPrediction = NextWordPredictionCheck.IsChecked == true;
            cfg.ProgrammerPunctuation = Programmer.IsChecked == true;
            cfg.EnableLearning = LearningEnabled.IsChecked == true;
            cfg.EnableLearningUpload = UploadEnabled.IsChecked == true;
            cfg.EnableAiFeedback = FeedbackEnabled.IsChecked == true;
            cfg.NoLearningApps = BlockedApps.Text;
            cfg.NoLearningTerms = BlockedTerms.Text;
            cfg.DisableAutoTriggerInDevApps = DevAuto.IsChecked == true;
            cfg.EnableAutoAsciiForDevApps = DevAscii.IsChecked == true;
            cfg.DevProcesses = DevProcesses.Text;
            cfg.EnablePausePreview = PausePreviewCheck.IsChecked == true;
            cfg.EnableAutoPauseTrigger = autoPauseEnabled;
            cfg.EnableAutoBoundaryTrigger = AutoBoundaryTriggerCheck.IsChecked == true;
            cfg.SuppressTrailingPeriod = SuppressPeriodCheck.IsChecked == true;
            cfg.AddCjkSpacing = AddCjkSpacingCheck.IsChecked == true;
            cfg.EnglishAutoSpace = EnglishAutoSpaceCheck.IsChecked == true;
            cfg.EnglishAutoCapitalize = EnglishAutoCapitalizeCheck.IsChecked == true;
            cfg.EnableAutoPairPunctuation = AutoPairPunctuationCheck.IsChecked == true;
            cfg.EnableMultiCandidates = MultiCandidatesCheck.IsChecked == true;
        });
        RefreshRime();
    }

    private void RefreshTerms() => Dispatcher.InvokeAsync(ShowCachedTerms);

    private void RefreshClipboard() => Dispatcher.InvokeAsync(ShowClipboardItems);

    private void ShowClipboardItems()
    {
        var selectedId = (ClipboardList.SelectedItem as SyncedClipboardItem)?.Id;
        var items = ClipboardSyncManager.Shared.Items.ToList();
        ClipboardList.ItemsSource = items;
        if (!string.IsNullOrEmpty(selectedId))
        {
            var match = items.FirstOrDefault(i => i.Id == selectedId);
            if (match != null) ClipboardList.SelectedItem = match;
        }
        ClipboardStatusText.Text = ClipboardSyncManager.Shared.LastStatus;
    }

    private void SetClipboardButtonsEnabled(bool enabled)
    {
        ClipboardActionsPanel.IsEnabled = enabled;
        ClipboardList.IsEnabled = enabled;
    }

    private async void ClipboardSyncNowBtn_Click(object sender, RoutedEventArgs e)
    {
        SetClipboardButtonsEnabled(false);
        ClipboardStatusText.Text = "正在同步云端剪贴板…";
        try
        {
            await ClipboardSyncManager.Shared.SyncNowAsync(force: true);
        }
        finally
        {
            SetClipboardButtonsEnabled(true);
            ShowClipboardItems();
        }
    }

    private async void ClipboardPushBtn_Click(object sender, RoutedEventArgs e)
    {
        SetClipboardButtonsEnabled(false);
        ClipboardStatusText.Text = "正在推送本机剪贴板…";
        try
        {
            await ClipboardSyncManager.Shared.PushCurrentClipboardAsync();
        }
        finally
        {
            SetClipboardButtonsEnabled(true);
            ShowClipboardItems();
        }
    }

    private void ClipboardCopyBtn_Click(object sender, RoutedEventArgs e)
    {
        if (ClipboardList.SelectedItem is SyncedClipboardItem item)
        {
            ClipboardSyncManager.Shared.CopyToLocalClipboard(item.Text);
            ClipboardStatusText.Text = ClipboardSyncManager.Shared.LastStatus;
        }
    }

    private void ClipboardList_MouseDoubleClick(object sender, MouseButtonEventArgs e)
    {
        if (ClipboardList.SelectedItem is SyncedClipboardItem item)
        {
            ClipboardSyncManager.Shared.CopyToLocalClipboard(item.Text);
            ClipboardStatusText.Text = ClipboardSyncManager.Shared.LastStatus;
        }
    }

    private async void ClipboardDeleteBtn_Click(object sender, RoutedEventArgs e)
    {
        if (ClipboardList.SelectedItem is not SyncedClipboardItem item) return;
        SetClipboardButtonsEnabled(false);
        ClipboardStatusText.Text = "正在删除选中记录…";
        try
        {
            await ClipboardSyncManager.Shared.DeleteItemAsync(item.Id);
        }
        finally
        {
            SetClipboardButtonsEnabled(true);
            ShowClipboardItems();
        }
    }

    private async void ClipboardClearBtn_Click(object sender, RoutedEventArgs e)
    {
        var answer = System.Windows.MessageBox.Show(
            "确定要清空云端所有已同步的剪贴板记录吗？",
            "清空云端剪贴板",
            MessageBoxButton.YesNo,
            MessageBoxImage.Question,
            MessageBoxResult.No);
        if (answer != MessageBoxResult.Yes) return;

        SetClipboardButtonsEnabled(false);
        ClipboardStatusText.Text = "正在清空云端剪贴板…";
        try
        {
            await ClipboardSyncManager.Shared.ClearAllAsync();
        }
        finally
        {
            SetClipboardButtonsEnabled(true);
            ShowClipboardItems();
        }
    }

    private void ShowCachedTerms()
    {
        var entries = LearningSyncManager.Shared.CachedEntries(ConfigStore.Shared.Config);
        TermsList.ItemsSource = null;
        if (entries == null) return;
        try
        {
            using var doc = System.Text.Json.JsonDocument.Parse(entries);
            TermsList.ItemsSource = Rows(doc.RootElement, "entries", "同步").ToList();
        }
        catch (Exception ex) when (ex is System.Text.Json.JsonException or KeyNotFoundException or InvalidOperationException)
        {
            LearningStatus.Text = "无法读取个人词库缓存，请点击「立即同步」。";
        }
    }

    private sealed record LearningRow(string Id, string Term, string Pinyin, string Source)
    {
        public override string ToString() => $"[{Source}]  {Term}   {Pinyin}";
    }

    private static IEnumerable<LearningRow> Rows(System.Text.Json.JsonElement root, string key, string fallback)
    {
        foreach (var entry in root.GetProperty(key).EnumerateArray())
        {
            string Field(string name) => entry.TryGetProperty(name, out var value) ? value.ToString() : "";
            var source = Field("source") switch
            {
                "pinned" => "置顶", "learned" or "auto_learned" or "ai_learned" or "commit_learned" or "retype_learned" or "trim_learned" => "自动学习",
                "frequent" => "常用", _ => fallback
            };
            yield return new LearningRow(Field("id"), Field("term"), Field("pinyin"), source);
        }
    }

    private async void ManageLearning(object sender, RoutedEventArgs e)
    {
        var button = (System.Windows.Controls.Button)sender;
        SyncLearningBtn.IsEnabled = LearningPanel.IsEnabled = false;
        LearningStatus.Text = "正在同步…";
        try
        {
            var cfg = ConfigStore.Shared.Config.Clone();
            var host = HostClient.Shared;
            var term = LearnTerm.Text.Trim();
            var code = LearnPinyin.Text.Trim();
            switch (button.Tag as string)
            {
                case "add": case "pin":
                    if (term.Length == 0 || code.Length == 0) throw new ArgumentException("请填写词条与全拼");
                    await host.AddTerm(cfg, term, code, Equals(button.Tag, "pin"));
                    break;
                case "delete":
                    if (TermsList.SelectedItem is not LearningRow row) throw new ArgumentException("请选择词条");
                    await host.DeleteTerm(cfg, row.Id, row.Term, row.Pinyin.Replace(" ", ""));
                    break;
                case "forget":
                    if (MemoryList.SelectedItem is not LearningRow memory) throw new ArgumentException("请选择记忆");
                    await host.DeleteMemory(cfg, memory.Id);
                    break;
            }
            await LearningSyncManager.Shared.SyncAsync(cfg);
            var memories = System.Text.Json.JsonSerializer.Deserialize<System.Text.Json.JsonElement>(await host.Memory(cfg));
            if (!LearningPolicy.SameHost(cfg, ConfigStore.Shared.Config)) return;
            ShowCachedTerms();
            MemoryList.ItemsSource = Rows(memories, "pinned", "置顶").Concat(Rows(memories, "learned", "自动学习")).ToList();
            LearningStatus.Text = $"已同步 {DateTime.Now:T}";
        }
        catch (Exception ex) { LearningStatus.Text = ex.Message; }
        finally { SyncLearningBtn.IsEnabled = LearningPanel.IsEnabled = true; }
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
        if (_playRequest is not null)
        {
            _playRequest.Cancel();
            return;
        }
        var input = PlayInputBox.Text;
        if (string.IsNullOrWhiteSpace(input))
        {
            PlayMetricsText.Text = "请先输入要测试的文本。";
            PlayInputBox.Focus();
            return;
        }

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

        using var request = new CancellationTokenSource();
        _playRequest = request;
        CompatibilityButton.IsEnabled = false;
        PlayRunBtn.Content = "取消测试";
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
                request.Token);

            PlayOutputBox.Text = FormatCandidates(result.Candidates);
            PlayMetricsText.Text = $"首字 {result.TtftMs}ms · 总耗时 {result.TotalMs}ms";
        }
        catch (OperationCanceledException) when (request.IsCancellationRequested)
        {
            PlayMetricsText.Text = "测试已取消";
        }
        catch (Exception ex)
        {
            PlayOutputBox.Text = $"错误：{ex.Message}";
        }
        finally
        {
            _playRequest = null;
            CompatibilityButton.IsEnabled = true;
            PlayRunBtn.Content = "运行测试";
        }
    }

    private static string FormatCandidates(List<string> candidates)
    {
        if (candidates.Count <= 1) return candidates.FirstOrDefault() ?? "";
        return string.Join(Environment.NewLine, candidates.Select((c, i) => $"{i + 1}. {c}"));
    }

    private async void LatencyRunBtn_Click(object sender, RoutedEventArgs e)
    {
        if (_latencyDiagnosis is not null)
        {
            _latencyDiagnosis.Cancel();
            return;
        }

        using var diagnosis = new CancellationTokenSource();
        _latencyDiagnosis = diagnosis;
        LatencyRunBtn.Content = "取消诊断";
        LatencyStatusText.Text = "正在测试主机路径与模型响应…";
        LatencyReportBox.Clear();

        try
        {
            var config = new TypeFlowConfig
            {
                HostUrl = HostUrlBox.Text.Trim(),
                AccessToken = AccessTokenBox.Password.Trim(),
                SelectedProfileId = ConfigStore.Shared.Config.SelectedProfileId
            };
            var report = await HostClient.Shared.DiagnoseLatencyAsync(config, diagnosis.Token);
            LatencyReportBox.Text = FormatLatencyReport(report);
            LatencyStatusText.Text = "诊断完成（每条路径单次测量）";
        }
        catch (OperationCanceledException) when (diagnosis.IsCancellationRequested)
        {
            LatencyStatusText.Text = "诊断已取消";
        }
        catch (HostClientException ex)
        {
            LatencyStatusText.Text = ex.Message;
        }
        catch (Exception)
        {
            LatencyStatusText.Text = "诊断失败，请检查主机及代理设置。";
        }
        finally
        {
            _latencyDiagnosis = null;
            LatencyRunBtn.Content = "一键延迟诊断";
        }
    }

    private static string FormatLatencyReport(HostLatencyReport report)
    {
        var direct = report.Direct;
        var proxy = report.SystemProxy;
        var findings = new List<string>();

        if (direct.HealthMs is not int directHealth)
        {
            findings.Add(proxy?.HealthMs is not null
                ? "直连健康检查失败，系统代理路径可以访问主机。"
                : "直连健康检查失败，先检查客户端到主机的连接。");
        }
        else if (proxy is not null)
        {
            if (proxy.HealthMs is not int proxyHealth)
            {
                findings.Add("直连可以访问主机，系统代理路径的健康检查失败。");
            }
            else if (proxyHealth >= directHealth + 150 && proxyHealth >= directHealth * 2)
            {
                findings.Add($"代理路径的健康检查慢了 {proxyHealth - directHealth} ms，客户端到主机的代理路径有额外等待。");
            }
            else if (proxy.FirstCandidateMs is int proxyCandidate && proxy.ServerFirstTokenMs is int proxyUpstream
                && direct.FirstCandidateMs is int directCandidate && direct.ServerFirstTokenMs is int directUpstream
                && (proxyCandidate - proxyUpstream) - (directCandidate - directUpstream) >= 150)
            {
                findings.Add("走代理时首候选等待更长，差异主要来自主机上游首字计时之外的阶段。代理转发或流式缓冲都可能影响这段耗时。");
            }
        }

        if (direct.FirstCandidateMs is int firstCandidate && direct.ServerFirstTokenMs is int firstToken
            && firstToken >= 300 && firstToken * 2 >= firstCandidate)
        {
            findings.Add("直连的首候选等待主要发生在主机请求上游的阶段，包含上游网络及模型生成。");
        }
        else if (direct.HealthMs is not null && direct.TransformMs is null)
        {
            findings.Add("已连接主机，直连转换未完成。");
        }

        if (findings.Count == 0)
        {
            findings.Add(direct.ServerFirstTokenMs is null
                ? "主机未提供上游首字耗时，本次无法进一步区分模型延迟。"
                : "本次测量的代理路径和上游首字耗时未显示明显瓶颈。");
        }

        string proxySummary = proxy is null ? report.ProxyStatus ?? "未进行代理探测。" : FormatLatencyRoute(proxy);
        findings.Add("");
        findings.Add("直连");
        findings.Add(FormatLatencyRoute(direct));
        findings.Add("");
        findings.Add("系统代理");
        findings.Add(proxySummary);
        return string.Join(Environment.NewLine, findings);
    }

    private static string FormatLatencyRoute(HostLatencyRoute route)
    {
        static string Milliseconds(int? elapsed) => elapsed is int value ? $"{value} ms" : "未测得";

        return string.Join(Environment.NewLine,
            $"首跳 TCP 建连（含地址解析）　{Milliseconds(route.TcpConnectMs)}",
            $"/health 请求往返　{route.HealthError ?? Milliseconds(route.HealthMs)}",
            route.TransformError ?? $"转换首候选　{Milliseconds(route.FirstCandidateMs)}　主机侧上游首字　{Milliseconds(route.ServerFirstTokenMs)}　转换完成　{Milliseconds(route.TransformMs)}");
    }
}

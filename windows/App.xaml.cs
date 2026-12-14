using System.Drawing;
using System.Threading;
using System.Windows;
using TypeFlow.Core;
using TypeFlow.Native;
using TypeFlow.UI;

namespace TypeFlow;

public partial class App : System.Windows.Application
{
    private Mutex? _singleInstanceMutex;
    private System.Windows.Forms.NotifyIcon? _trayIcon;
    private InputEngine? _engine;
    private FloatingCandidateWindow? _hud;
    private PreferencesWindow? _prefsWindow;
    private UpdateCheckResult? _availableUpdate;
    private QuietAppUpdate? _pendingUpdate;
    private System.Windows.Threading.DispatcherTimer? _idleUpdateTimer;
    private bool _updating;
    private CancellationTokenSource? _updateChecks;
    private (bool Auto, bool Silent, string Host, string Token, string Channel, string Repo) _updateSettings;

    protected override void OnStartup(StartupEventArgs e)
    {
        base.OnStartup(e);
        var background = LoginStartup.IsBackgroundLaunch(e.Args);

        _singleInstanceMutex = new Mutex(true, "Global\\TypeFlow_Windows_SingleInstance", out bool createdNew);
        if (!createdNew)
        {
            if (!background)
                System.Windows.MessageBox.Show("TypeFlow 已经在后台运行，请查看系统托盘图标。", "TypeFlow");
            Shutdown();
            return;
        }

        _hud = new FloatingCandidateWindow();
        _engine = new InputEngine { CandidateWindow = new System.Windows.Interop.WindowInteropHelper(_hud).EnsureHandle() };

        _engine.ModeChanged += mode => _hud.ShowMode(mode);
        _engine.ShowLoading += (action, preview, rect) =>
            Dispatcher.Invoke(() => _hud.ShowLoading(action, preview, rect));

        _engine.ShowReady += session =>
            Dispatcher.Invoke(() => _hud.ShowReady(session, ConfigStore.Shared.Config.CandidateAutoHideSeconds));

        _engine.ShowError += (msg, rect, sec) =>
            Dispatcher.Invoke(() => _hud.ShowError(msg, rect, sec));

        _engine.HideHud += () =>
            Dispatcher.Invoke(() => _hud.HideImmediate());

        _hud.CandidateClicked += idx => { if (!TsfIpcServer.Shared.SendCandidateCommand(idx)) _engine.SelectCandidateFromHud(idx); };
        _hud.RevertClicked += () => { if (!TsfIpcServer.Shared.SendCandidateCommand(-1)) _engine.RevertFromHud(); };
        _hud.AutoHidden += () => _engine.NotifyHudAutoHidden();

        TsfIpcServer.Shared.ShowLoading += (action, preview, rect) =>
            RunOnUi(() => _hud?.ShowLoading(action, preview, rect));

        TsfIpcServer.Shared.ShowReady += session =>
            RunOnUi(() => _hud?.ShowReady(session, ConfigStore.Shared.Config.CandidateAutoHideSeconds));

        TsfIpcServer.Shared.ShowError += (msg, rect, sec) =>
            RunOnUi(() => _hud?.ShowError(msg, rect, sec));

        TsfIpcServer.Shared.HideHud += () =>
            RunOnUi(() => _hud?.HideImmediate());

        TsfIpcServer.Shared.ShowComposing += view => RunOnUi(() => _hud?.ShowComposing(view));
        LearningSyncManager.Shared.Start();
        ClipboardSyncManager.Shared.Start();
        RimeEngine.Shared.Changed += TsfIpcServer.Shared.UpdateLocalMode;
        TsfIpcServer.Shared.ConfigureLocal();
        SetupTrayIcon();
        ConfigStore.Shared.ConfigChanged += () => Dispatcher.Invoke(() =>
        {
            RebuildTrayMenu();
            TsfIpcServer.Shared.ConfigureLocal();
            ConfigureUpdateChecks();
        });

        TsfIpcServer.Shared.Start();
        _engine.Start();
        if (!background) ShowPreferences();
        _ = SyncProfilesQuietlyAsync();
        ConfigureUpdateChecks();
    }

    private void RunOnUi(Action action)
    {
        if (Dispatcher.HasShutdownStarted || Dispatcher.HasShutdownFinished)
        {
            return;
        }
        try
        {
            _ = Dispatcher.InvokeAsync(action);
        }
        catch
        {
            // Ignore shutdown races.
        }
    }

    private static Icon CreateTrayIcon()
    {
        using var stream = GetResourceStream(new Uri("/Assets/TypeFlow.ico", UriKind.Relative)).Stream;
        return new Icon(stream, System.Windows.Forms.SystemInformation.SmallIconSize);
    }

    private void SetupTrayIcon()
    {
        _trayIcon = new System.Windows.Forms.NotifyIcon
        {
            Icon = CreateTrayIcon(),
            Visible = true,
            Text = "TypeFlow"
        };
        _trayIcon.DoubleClick += (_, _) => Dispatcher.Invoke(ShowPreferences);
        _trayIcon.MouseClick += (_, args) =>
        {
            if (args.Button == System.Windows.Forms.MouseButtons.Left)
            {
                Dispatcher.Invoke(ShowPreferences);
            }
        };
        RebuildTrayMenu();
    }

    private void RebuildTrayMenu()
    {
        if (_trayIcon == null) return;
        var cfg = ConfigStore.Shared.Config;

        var menu = new System.Windows.Forms.ContextMenuStrip();

        var header = new System.Windows.Forms.ToolStripMenuItem($"当前模型：{cfg.GetActiveProfileDisplayName()}")
        {
            Enabled = false
        };
        menu.Items.Add(header);

        var profilesSubmenu = new System.Windows.Forms.ToolStripMenuItem("切换主机模型");
        if (cfg.CachedProfiles.Count == 0)
        {
            var emptyItem = new System.Windows.Forms.ToolStripMenuItem("尚未同步（点设置拉取）") { Enabled = false };
            profilesSubmenu.DropDownItems.Add(emptyItem);
        }
        else
        {
            foreach (var prof in cfg.CachedProfiles)
            {
                var p = prof;
                var item = new System.Windows.Forms.ToolStripMenuItem(p.Name)
                {
                    Checked = p.Id == cfg.SelectedProfileId
                };
                item.Click += (_, _) => ConfigStore.Shared.Update(c => c.SelectedProfileId = p.Id);
                profilesSubmenu.DropDownItems.Add(item);
            }
        }
        menu.Items.Add(profilesSubmenu);

        menu.Items.Add(new System.Windows.Forms.ToolStripSeparator());

        var enabledItem = new System.Windows.Forms.ToolStripMenuItem("启用 TypeFlow 快捷键监听")
        {
            Checked = cfg.IsEnabled
        };
        enabledItem.Click += (_, _) => ConfigStore.Shared.Update(c => c.IsEnabled = !c.IsEnabled);
        menu.Items.Add(enabledItem);

        var loginItem = new System.Windows.Forms.ToolStripMenuItem("登录 Windows 时自动启动");
        menu.Opening += (_, _) =>
        {
            try
            {
                loginItem.Checked = LoginStartup.IsEnabled();
                loginItem.Enabled = true;
                loginItem.ToolTipText = "";
            }
            catch (Exception ex)
            {
                loginItem.Enabled = false;
                loginItem.ToolTipText = ex.Message;
            }
        };
        loginItem.Click += (_, _) =>
        {
            try { LoginStartup.SetEnabled(!loginItem.Checked); }
            catch (Exception ex)
            {
                System.Windows.MessageBox.Show($"无法更改自动启动设置：{ex.Message}", "TypeFlow",
                    MessageBoxButton.OK, MessageBoxImage.Warning);
            }
        };
        menu.Items.Add(loginItem);

        var periodItem = new System.Windows.Forms.ToolStripMenuItem("禁止句尾自动加句号")
        {
            Checked = cfg.SuppressTrailingPeriod
        };
        periodItem.Click += (_, _) => ConfigStore.Shared.Update(c => c.SuppressTrailingPeriod = !c.SuppressTrailingPeriod);
        menu.Items.Add(periodItem);

        menu.Items.Add(new System.Windows.Forms.ToolStripSeparator());

        var prefsItem = new System.Windows.Forms.ToolStripMenuItem("偏好设置与测试台…");
        prefsItem.Click += (_, _) => ShowPreferences();
        menu.Items.Add(prefsItem);

        var updateLabel = _pendingUpdate != null && _availableUpdate != null
            ? $"立即更新到 v{_availableUpdate.LatestVersion}（免确认静默重启）"
            : _availableUpdate is { HasUpdate: true }
                ? $"立即更新到 v{_availableUpdate.LatestVersion}…"
                : $"检查更新 (v{UpdateManager.CurrentVersion})…";
        var updateItem = new System.Windows.Forms.ToolStripMenuItem(updateLabel);
        updateItem.Click += (_, _) => _ = CheckAndPromptUpdateAsync(interactive: true);
        menu.Items.Add(updateItem);

        if (_availableUpdate?.TsfPackageAsset is { } tsfAsset && UpdateManager.NeedsTsfUpgrade(tsfAsset))
        {
            var update = _availableUpdate;
            var tsfItem = new System.Windows.Forms.ToolStripMenuItem("更新 TSF 底层组件（需管理员授权）…");
            tsfItem.Click += (_, _) => _ = UpgradeTsfFromTrayAsync(update, tsfAsset);
            menu.Items.Add(tsfItem);
        }

        var exitItem = new System.Windows.Forms.ToolStripMenuItem("退出 TypeFlow");
        exitItem.Click += (_, _) => ExitApp();
        menu.Items.Add(exitItem);

        _trayIcon.ContextMenuStrip = menu;
    }

    private void ShowPreferences()
    {
        if (_prefsWindow == null || !_prefsWindow.IsLoaded)
        {
            _prefsWindow = new PreferencesWindow();
            _prefsWindow.Closed += (_, _) => _prefsWindow = null;
        }
        _prefsWindow.LoadFromStore();
        _prefsWindow.Show();
        _prefsWindow.Activate();
    }

    private async Task SyncProfilesQuietlyAsync()
    {
        try
        {
            var cfg = ConfigStore.Shared.Config;
            var resp = await HostClient.Shared.FetchProfilesAsync(cfg.HostUrl, cfg.AccessToken);
            ConfigStore.Shared.Update(c =>
            {
                c.CachedProfiles = resp.Profiles;
                if (string.IsNullOrEmpty(c.SelectedProfileId))
                {
                    c.SelectedProfileId = resp.ActiveProfileId;
                }
            });
        }
        catch
        {
            // Host might not be started yet; user can sync later from Preferences
        }
    }

    private void ConfigureUpdateChecks()
    {
        var cfg = ConfigStore.Shared.Config;
        var settings = (cfg.AutoCheckUpdates, cfg.SilentAppUpdates, cfg.HostUrl, cfg.AccessToken, cfg.UpdateChannel, cfg.UpdateRepo);
        if (_updateSettings == settings) return;
        _updateSettings = settings;
        StopUpdateChecks();
        _availableUpdate = null;
        RebuildTrayMenu();
        if (cfg.AutoCheckUpdates)
        {
            _updateChecks = new CancellationTokenSource();
            _ = CheckUpdatesQuietlyAsync(cfg.Clone(), _updateChecks);
        }
    }

    private void StopUpdateChecks()
    {
        StopIdleUpdateWatcher();
        _updateChecks?.Cancel();
        _updateChecks = null;
        Interlocked.Exchange(ref _pendingUpdate, null)?.Discard();
    }

    private bool HasOpenUiWindow()
    {
        if (_prefsWindow?.IsVisible == true) return true;
        foreach (Window w in Windows)
        {
            if (w is LearningCenterWindow && w.IsVisible) return true;
        }
        return false;
    }

    private void StartIdleUpdateWatcher()
    {
        RunOnUi(() =>
        {
            if (_pendingUpdate == null) return;
            if (_idleUpdateTimer == null)
            {
                _idleUpdateTimer = new System.Windows.Threading.DispatcherTimer
                {
                    Interval = TimeSpan.FromSeconds(15)
                };
                _idleUpdateTimer.Tick += (_, _) => TryApplyPendingUpdateIfIdle();
            }
            if (!_idleUpdateTimer.IsEnabled) _idleUpdateTimer.Start();
        });
    }

    private void StopIdleUpdateWatcher()
    {
        if (_idleUpdateTimer == null) return;
        if (Dispatcher.CheckAccess())
            _idleUpdateTimer.Stop();
        else
            RunOnUi(() => _idleUpdateTimer?.Stop());
    }

    private void TryApplyPendingUpdateIfIdle()
    {
        var cfg = ConfigStore.Shared.Config;
        var readiness = new SilentUpdateReadiness(
            IsSilentUpdatesEnabled: cfg.AutoCheckUpdates && cfg.SilentAppUpdates,
            HasPreparedUpdate: _pendingUpdate != null,
            IsUpdating: _updating,
            IsComposing: TsfIpcServer.Shared.IsComposingActive,
            HasOpenUIWindow: HasOpenUiWindow(),
            LastActivityUtc: TsfIpcServer.Shared.LastTypingActivityUtc);
        if (!readiness.ShouldApplySilently(DateTime.UtcNow)) return;

        var pending = Interlocked.Exchange(ref _pendingUpdate, null);
        if (pending == null) return;

        _updating = true;
        StopIdleUpdateWatcher();
        _updateChecks?.Cancel();
        try
        {
            pending.ApplyAfterExit(restart: true);
            ExitApp();
        }
        catch
        {
            pending.Discard();
            _updating = false;
            RebuildTrayMenu();
        }
    }

    private async Task UpgradeTsfFromTrayAsync(UpdateCheckResult update, UpdateAssetInfo tsfAsset)
    {
        if (_updating) return;
        _updating = true;
        try
        {
            var config = ConfigStore.Shared.Config.Clone();
            var host = HostClient.ParseBaseUrl(config.HostUrl);
            bool remoteHttp = update.Source != "github_direct" && host is { Scheme: "http", IsLoopback: false };
            if (remoteHttp)
            {
                var confirm = System.Windows.MessageBox.Show(
                    $"更新主机 {host!.Authority} 使用未加密的 HTTP。是否仍要继续更新 TSF 底层组件？",
                    "TypeFlow 更新 TSF 组件",
                    MessageBoxButton.YesNo,
                    MessageBoxImage.Warning,
                    MessageBoxResult.No);
                if (confirm != MessageBoxResult.Yes) return;
            }
            await UpdateManager.Shared.UpgradeInstalledTsfOnlyAsync(config, tsfAsset, remoteHttp);
            RunOnUi(RebuildTrayMenu);
            System.Windows.MessageBox.Show(
                "TSF 底层组件更新完成。已打开的编辑器或游戏需重新打开以加载新组件。",
                "TypeFlow 更新 TSF 组件",
                MessageBoxButton.OK,
                MessageBoxImage.Information);
        }
        catch (System.ComponentModel.Win32Exception ex) when (ex.NativeErrorCode == 1223)
        {
            // User cancelled UAC; nothing to alert.
        }
        catch (Exception ex)
        {
            System.Windows.MessageBox.Show(
                $"更新 TSF 底层组件失败：{ex.Message}",
                "TypeFlow 更新 TSF 组件",
                MessageBoxButton.OK,
                MessageBoxImage.Warning);
        }
        finally
        {
            _updating = false;
        }
    }

    private async Task CheckUpdatesQuietlyAsync(TypeFlowConfig cfg, CancellationTokenSource checks)
    {
        var ct = checks.Token;
        try
        {
            await Task.Delay(4000, ct);
            do
            {
                try
                {
                    var res = await UpdateManager.Shared.CheckForUpdatesAsync(cfg, ct: ct, trustedManifestOnly: cfg.SilentAppUpdates);
                    ct.ThrowIfCancellationRequested();
                    if (res.HasUpdate)
                    {
                        _availableUpdate = res;
                        RunOnUi(RebuildTrayMenu);
                        if (cfg.SilentAppUpdates)
                        {
                            var pending = await Task.Run(() => QuietAppUpdate.PrepareAsync(cfg, res, ct), ct);
                            if (ct.IsCancellationRequested) pending?.Discard();
                            else
                            {
                                _pendingUpdate = pending;
                                RunOnUi(RebuildTrayMenu);
                                if (pending != null) StartIdleUpdateWatcher();
                            }
                            if (pending != null) return;
                        }
                        else
                        {
                            RunOnUi(() => _trayIcon?.ShowBalloonTip(4500, $"TypeFlow 发现新版本 v{res.LatestVersion}",
                                "右键托盘图标点击「立即更新」可升级。", System.Windows.Forms.ToolTipIcon.Info));
                        }
                    }
                }
                catch (Exception) when (!ct.IsCancellationRequested) { /* Retry without interrupting input. */ }
                if (!cfg.SilentAppUpdates) return;
                await Task.Delay(TimeSpan.FromHours(6), ct);
            } while (!ct.IsCancellationRequested);
        }
        catch (Exception) when (ct.IsCancellationRequested) { }
        finally
        {
            if (ReferenceEquals(_updateChecks, checks)) _updateChecks = null;
            checks.Dispose();
        }
    }

    public async Task CheckAndPromptUpdateAsync(bool interactive, Action<string>? status = null)
    {
        if (_updating) { status?.Invoke("已有更新任务正在进行。"); return; }
        _updating = true;
        try
        {
            var config = ConfigStore.Shared.Config.Clone();
            var res = _pendingUpdate != null && _availableUpdate != null ? _availableUpdate :
                await UpdateManager.Shared.CheckForUpdatesAsync(config, force: interactive);
            if (!res.HasUpdate)
            {
                status?.Invoke($"当前已是最新版本（v{UpdateManager.CurrentVersion}）");
                if (interactive && status == null)
                {
                    System.Windows.MessageBox.Show(
                        $"当前已是最新版本（v{UpdateManager.CurrentVersion}）。",
                        "TypeFlow 检查更新",
                        MessageBoxButton.OK,
                        MessageBoxImage.Information);
                }
                return;
            }

            _availableUpdate = res;
            status?.Invoke($"发现新版本 v{res.LatestVersion}（当前 v{res.CurrentVersion}）");
            RunOnUi(RebuildTrayMenu);

            var notes = string.IsNullOrWhiteSpace(res.ReleaseNotes)
                ? ""
                : $"\n\n更新说明：\n{(res.ReleaseNotes.Length > 300 ? res.ReleaseNotes[..300] + "…" : res.ReleaseNotes)}";

            var host = HostClient.ParseBaseUrl(config.HostUrl);
            bool remoteHttp = res.Source != "github_direct" && host is { Scheme: "http", IsLoopback: false };
            bool needsTsf = UpdateManager.NeedsTsfUpgrade(res.TsfPackageAsset);

            var readyPending = ReferenceEquals(res, _availableUpdate) &&
                string.Equals(_pendingUpdate?.NewHash, res.AppExeAsset?.Sha256, StringComparison.OrdinalIgnoreCase)
                ? _pendingUpdate : null;
            if (readyPending != null && !needsTsf && !remoteHttp)
            {
                var claimed = Interlocked.Exchange(ref _pendingUpdate, null);
                if (claimed != null)
                {
                    StopUpdateChecks();
                    await UpdateManager.Shared.ApplyUpdateAsync(config, res, claimed, confirmedHttp: false, onProgress: status, includeTsf: false);
                    ExitApp();
                    return;
                }
            }

            var warning = remoteHttp ? $"更新主机 {host!.Authority} 使用未加密的 HTTP。安装包和校验值均可能被篡改，建议改用 HTTPS。\n\n" : "";
            var tsfNote = needsTsf
                ? "\n\n本次更新包含 TSF 底层组件变更，稍后将请求管理员权限；如取消授权，主程序仍会继续静默更新。"
                : "";
            var answer = System.Windows.MessageBox.Show(
                $"{warning}发现新版本 v{res.LatestVersion}（当前 v{res.CurrentVersion}）。是否立即更新并自动重启 TypeFlow？请先完成正在输入的内容。{tsfNote}{notes}",
                "TypeFlow 发现新版本",
                MessageBoxButton.YesNo,
                remoteHttp ? MessageBoxImage.Warning : MessageBoxImage.Question, MessageBoxResult.No);

            if (answer != MessageBoxResult.Yes) return;
            if (!LearningPolicy.SameHost(config, ConfigStore.Shared.Config))
                throw new InvalidOperationException("更新主机已更改，请重新检查更新。");

            var pending = ReferenceEquals(res, _availableUpdate) &&
                string.Equals(_pendingUpdate?.NewHash, res.AppExeAsset?.Sha256, StringComparison.OrdinalIgnoreCase)
                ? Interlocked.Exchange(ref _pendingUpdate, null) : null;
            StopUpdateChecks();
            await UpdateManager.Shared.ApplyUpdateAsync(config, res, pending, remoteHttp, status, includeTsf: needsTsf);
            ExitApp();
        }
        catch (Exception ex)
        {
            status?.Invoke($"更新失败：{ex.Message}");
            if (interactive)
            {
                System.Windows.MessageBox.Show($"检查或应用更新失败：{ex.Message}", "TypeFlow 更新", MessageBoxButton.OK, MessageBoxImage.Warning);
            }
        }
        finally { _updating = false; }
    }

    private void ExitApp()
    {
        Shutdown();
    }

    protected override void OnExit(ExitEventArgs e)
    {
        LearningSyncManager.Shared.Stop();
        ClipboardSyncManager.Shared.Stop();
        StopIdleUpdateWatcher();
        _updateChecks?.Cancel();
        if (Interlocked.Exchange(ref _pendingUpdate, null) is { } pending)
        {
            try { pending.ApplyAfterExit(); }
            catch (Exception) { pending.Discard(); }
        }
        _engine?.Dispose();
        TsfIpcServer.Shared.Dispose();
        if (_trayIcon != null)
        {
            _trayIcon.Visible = false;
            _trayIcon.Dispose();
        }
        RimeEngine.Shared.Dispose();
        _singleInstanceMutex?.Dispose();
        base.OnExit(e);
    }
}

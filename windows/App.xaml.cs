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
        LearningSyncManager.Shared.Start();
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
        using var bmp = new Bitmap(32, 32);
        using (var g = Graphics.FromImage(bmp))
        {
            g.SmoothingMode = System.Drawing.Drawing2D.SmoothingMode.AntiAlias;
            g.Clear(Color.Transparent);
            using var bgBrush = new SolidBrush(Color.FromArgb(64, 136, 255));
            g.FillEllipse(bgBrush, 1, 1, 30, 30);
            using var font = new Font("Segoe UI", 16, System.Drawing.FontStyle.Bold, GraphicsUnit.Pixel);
            using var textBrush = new SolidBrush(Color.White);
            var sf = new StringFormat
            {
                Alignment = StringAlignment.Center,
                LineAlignment = StringAlignment.Center
            };
            g.DrawString("T", font, textBrush, new RectangleF(0, 1, 32, 31), sf);
        }

        IntPtr hIcon = bmp.GetHicon();
        try
        {
            return (Icon)Icon.FromHandle(hIcon).Clone();
        }
        finally
        {
            Win32Api.DestroyIcon(hIcon);
        }
    }

    private void SetupTrayIcon()
    {
        _trayIcon = new System.Windows.Forms.NotifyIcon
        {
            Icon = CreateTrayIcon(),
            Visible = true,
            Text = "TypeFlow — 免切换 AI 输入法"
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

        var updateLabel = _availableUpdate is { HasUpdate: true }
            ? $"立即更新到 v{_availableUpdate.LatestVersion}…"
            : $"检查更新 (v{UpdateManager.CurrentVersion})…";
        var updateItem = new System.Windows.Forms.ToolStripMenuItem(_pendingUpdate is null
            ? updateLabel : $"v{_availableUpdate?.LatestVersion} 已就绪，退出后更新");
        updateItem.Click += (_, _) => _ = CheckAndPromptUpdateAsync(interactive: true);
        menu.Items.Add(updateItem);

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
        _updateChecks?.Cancel();
        _updateChecks = null;
        _pendingUpdate?.Discard();
        _pendingUpdate = null;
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
                        RebuildTrayMenu();
                        if (cfg.SilentAppUpdates)
                        {
                            var pending = await Task.Run(() => QuietAppUpdate.PrepareAsync(cfg, res, ct), ct);
                            if (ct.IsCancellationRequested) pending?.Discard();
                            else
                            {
                                _pendingUpdate = pending;
                                RebuildTrayMenu();
                            }
                            if (pending != null) return;
                        }
                        else
                        {
                            _trayIcon?.ShowBalloonTip(4500, $"TypeFlow 发现新版本 v{res.LatestVersion}",
                                "右键托盘图标点击「立即更新」可升级。", System.Windows.Forms.ToolTipIcon.Info);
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

    public async Task CheckAndPromptUpdateAsync(bool interactive)
    {
        try
        {
            var res = await UpdateManager.Shared.CheckForUpdatesAsync(ConfigStore.Shared.Config, force: interactive);
            if (!res.HasUpdate)
            {
                if (interactive)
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
            RunOnUi(RebuildTrayMenu);

            var notes = string.IsNullOrWhiteSpace(res.ReleaseNotes)
                ? ""
                : $"\n\n更新说明：\n{(res.ReleaseNotes.Length > 300 ? res.ReleaseNotes[..300] + "…" : res.ReleaseNotes)}";

            var answer = System.Windows.MessageBox.Show(
                $"发现新版本 v{res.LatestVersion}（当前 v{res.CurrentVersion}）。是否立即下载并自动更新？{notes}",
                "TypeFlow 发现新版本",
                MessageBoxButton.YesNo,
                MessageBoxImage.Question);

            if (answer != MessageBoxResult.Yes) return;

            var applied = await UpdateManager.Shared.ApplyUpdateAsync(res);
            if (applied.AppReplacedAndRestarting)
            {
                StopUpdateChecks();
                RunOnUi(ExitApp);
            }
            else if (interactive)
            {
                System.Windows.MessageBox.Show(applied.Message, "TypeFlow 更新", MessageBoxButton.OK, MessageBoxImage.Information);
            }
        }
        catch (Exception ex)
        {
            if (interactive)
            {
                System.Windows.MessageBox.Show($"检查或应用更新失败：{ex.Message}", "TypeFlow 更新", MessageBoxButton.OK, MessageBoxImage.Warning);
            }
        }
    }

    private void ExitApp()
    {
        _engine?.Dispose();
        TsfIpcServer.Shared.Dispose();
        if (_trayIcon != null)
        {
            _trayIcon.Visible = false;
            _trayIcon.Dispose();
        }
        _singleInstanceMutex?.ReleaseMutex();
        _singleInstanceMutex?.Dispose();
        Shutdown();
    }

    protected override void OnExit(ExitEventArgs e)
    {
        LearningSyncManager.Shared.Stop();
        _updateChecks?.Cancel();
        if (_pendingUpdate is { } pending)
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
        base.OnExit(e);
    }
}

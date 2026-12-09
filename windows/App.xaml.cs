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

    protected override void OnStartup(StartupEventArgs e)
    {
        base.OnStartup(e);

        _singleInstanceMutex = new Mutex(true, "Global\\TypeFlow_Windows_SingleInstance", out bool createdNew);
        if (!createdNew)
        {
            System.Windows.MessageBox.Show("TypeFlow 已经在后台运行，请查看系统托盘图标。", "TypeFlow");
            Shutdown();
            return;
        }

        _hud = new FloatingCandidateWindow();
        _engine = new InputEngine();

        _engine.ShowLoading += (action, preview, rect) =>
            Dispatcher.Invoke(() => _hud.ShowLoading(action, preview, rect));

        _engine.ShowReady += session =>
            Dispatcher.Invoke(() => _hud.ShowReady(session, ConfigStore.Shared.Config.CandidateAutoHideSeconds));

        _engine.ShowError += (msg, rect, sec) =>
            Dispatcher.Invoke(() => _hud.ShowError(msg, rect, sec));

        _engine.HideHud += () =>
            Dispatcher.Invoke(() => _hud.HideImmediate());

        _hud.CandidateClicked += idx => _engine.SelectCandidateFromHud(idx);
        _hud.RevertClicked += () => _engine.RevertFromHud();
        _hud.AutoHidden += () => _engine.NotifyHudAutoHidden();

        TsfIpcServer.Shared.ShowLoading += (action, preview, rect) =>
            RunOnUi(() => _hud?.ShowLoading(action, preview, rect));

        TsfIpcServer.Shared.ShowReady += session =>
            RunOnUi(() => _hud?.ShowReady(session, ConfigStore.Shared.Config.CandidateAutoHideSeconds));

        TsfIpcServer.Shared.ShowError += (msg, rect, sec) =>
            RunOnUi(() => _hud?.ShowError(msg, rect, sec));

        TsfIpcServer.Shared.HideHud += () =>
            RunOnUi(() => _hud?.HideImmediate());

        SetupTrayIcon();
        ConfigStore.Shared.ConfigChanged += () => Dispatcher.Invoke(RebuildTrayMenu);

        TsfIpcServer.Shared.Start();
        _engine.Start();
        ShowPreferences();
        _ = SyncProfilesQuietlyAsync();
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
        _engine?.Dispose();
        TsfIpcServer.Shared.Dispose();
        if (_trayIcon != null)
        {
            _trayIcon.Visible = false;
            _trayIcon.Dispose();
        }
        base.OnExit(e);
    }
}

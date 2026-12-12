using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Threading;
using TypeFlow.Core;
using TypeFlow.Native;
using Rectangle = System.Drawing.Rectangle;
using Screen = System.Windows.Forms.Screen;

namespace TypeFlow.UI;

public partial class FloatingCandidateWindow : Window
{
    private readonly DispatcherTimer _autoHideTimer;
    private readonly DispatcherTimer _visibilityTimer = new(DispatcherPriority.Background);
    private Rectangle _anchor;
    private nint _foreground, _obstacle;
    public event Action<int>? CandidateClicked;
    public event Action? RevertClicked;
    public event Action? AutoHidden;

    public FloatingCandidateWindow()
    {
        InitializeComponent();
        _visibilityTimer.Tick += (_, _) =>
        {
            _visibilityTimer.Interval = TimeSpan.FromMilliseconds(300);
            if (!IsVisible || _foreground != Win32Api.GetForegroundWindow() || Win32Api.IsExclusivePresentation())
            {
                HideImmediate();
                return;
            }
            PlaceWindow(checkCover: true);
        };
        IsVisibleChanged += (_, _) =>
        {
            if (IsVisible) return;
            _visibilityTimer.Stop();
            _obstacle = 0;
        };
        Closed += (_, _) => _visibilityTimer.Stop();
        _autoHideTimer = new DispatcherTimer();
        _autoHideTimer.Tick += (_, _) =>
        {
            _autoHideTimer.Stop();
            Hide();
            AutoHidden?.Invoke();
        };
    }

    protected override void OnSourceInitialized(EventArgs e)
    {
        base.OnSourceInitialized(e);
        var hwnd = new WindowInteropHelper(this).Handle;
        int exStyle = Win32Api.GetWindowLong(hwnd, Win32Api.GWL_EXSTYLE);
        Win32Api.SetWindowLong(hwnd, Win32Api.GWL_EXSTYLE, exStyle | Win32Api.WS_EX_TOPMOST | Win32Api.WS_EX_NOACTIVATE | Win32Api.WS_EX_TOOLWINDOW);
        Win32Api.SetWindowPos(hwnd, Win32Api.HWND_TOPMOST, 0, 0, 0, 0,
            Win32Api.SWP_NOMOVE | Win32Api.SWP_NOSIZE | Win32Api.SWP_NOACTIVATE | Win32Api.SWP_FRAMECHANGED);
    }

    private Border Choice(int index, string text, bool selected, Action<int> pick, bool local)
    {
        var row = new DockPanel();
        row.Children.Add(new TextBlock
        {
            Text = (index + 1).ToString(),
            FontWeight = FontWeights.SemiBold,
            FontSize = 12,
            Foreground = System.Windows.Media.Brushes.White,
            Opacity = selected ? 1 : 0.7,
            Margin = new Thickness(0, 2, 7, 0)
        });
        row.Children.Add(new TextBlock
        {
            Text = text,
            FontSize = local ? 16 : 14,
            FontWeight = selected ? FontWeights.SemiBold : FontWeights.Normal,
            TextWrapping = TextWrapping.Wrap,
            MaxWidth = 390
        });
        var choice = new Border
        {
            Style = (Style)FindResource("Choice"),
            Tag = selected ? "selected" : null,
            Child = row
        };
        choice.MouseLeftButtonUp += (_, _) => pick(index);
        return choice;
    }

    internal void ShowComposing(ComposingView view)
    {
        _autoHideTimer.Stop();
        ReadyPanel.Visibility = LoadingPanel.Visibility = ErrorPanel.Visibility = Visibility.Collapsed;
        ComposingPanel.Visibility = Visibility.Visible;
        PreeditText.Text = view.Preedit;
        PageText.Text = $"第 {view.Page + 1} 页";
        LocalChoices.Children.Clear();
        for (int i = 0; i < view.Items.Length; i++)
            LocalChoices.Children.Add(Choice(i, view.Items[i], i == view.Highlight, view.Pick, local: true));
        PositionAndShow(view.Caret);
    }

    public void ShowLoading(TransformAction action, string preview, System.Drawing.Rectangle caretRect)
    {
        ComposingPanel.Visibility = Visibility.Collapsed;
        _autoHideTimer.Stop();
        LoadingPanel.Visibility = Visibility.Visible;
        ReadyPanel.Visibility = Visibility.Collapsed;
        ErrorPanel.Visibility = Visibility.Collapsed;

        CancelHint.Visibility = Visibility.Visible;
        LoadingTitleText.Text = $"{action.GetTitle()}中…";
        if (string.IsNullOrEmpty(preview))
        {
            LoadingPreviewText.Visibility = Visibility.Collapsed;
        }
        else
        {
            LoadingPreviewText.Text = preview;
            LoadingPreviewText.Visibility = Visibility.Visible;
        }

        PositionAndShow(caretRect);
    }

    public void ShowReady(ActiveSession session, double autoHideSeconds)
    {
        ComposingPanel.Visibility = Visibility.Collapsed;
        _autoHideTimer.Stop();
        LoadingPanel.Visibility = Visibility.Collapsed;
        ReadyPanel.Visibility = Visibility.Visible;
        ErrorPanel.Visibility = Visibility.Collapsed;

        CandidatesHost.Children.Clear();
        for (int i = 0; i < session.Candidates.Count; i++)
            CandidatesHost.Children.Add(Choice(i, session.Candidates[i], i == session.SelectedIndex,
                index => CandidateClicked?.Invoke(index), local: false));

        SwitchHintText.Visibility = session.Candidates.Count > 1 ? Visibility.Visible : Visibility.Collapsed;
        SwitchHintText.Text = $"1-{session.Candidates.Count} 切换";
        LatencyText.Text = $"{session.LatencyMs} ms";

        PositionAndShow(session.CaretRect);

        if (autoHideSeconds > 0)
        {
            _autoHideTimer.Interval = TimeSpan.FromSeconds(autoHideSeconds);
            _autoHideTimer.Start();
        }
    }

    public void ShowError(string message, System.Drawing.Rectangle caretRect, double autoHideSeconds)
    {
        ComposingPanel.Visibility = Visibility.Collapsed;
        _autoHideTimer.Stop();
        LoadingPanel.Visibility = Visibility.Collapsed;
        ReadyPanel.Visibility = Visibility.Collapsed;
        ErrorPanel.Visibility = Visibility.Visible;

        ErrorMessageText.Text = message;
        PositionAndShow(caretRect);

        if (autoHideSeconds > 0)
        {
            _autoHideTimer.Interval = TimeSpan.FromSeconds(autoHideSeconds);
            _autoHideTimer.Start();
        }
    }

    public void ShowMode(string mode)
    {
        ComposingPanel.Visibility = Visibility.Collapsed;
        LoadingPanel.Visibility = Visibility.Visible;
        ReadyPanel.Visibility = ErrorPanel.Visibility = LoadingPreviewText.Visibility = Visibility.Collapsed;
        CancelHint.Visibility = Visibility.Collapsed;
        LoadingTitleText.Text = mode;
        PositionAndShow(Win32Api.GetCaretScreenRect());
        _autoHideTimer.Stop();
        _autoHideTimer.Interval = TimeSpan.FromSeconds(0.85);
        _autoHideTimer.Start();
    }

    public void HideImmediate()
    {
        _autoHideTimer.Stop();
        if (IsVisible)
        {
            Hide();
        }
    }

    private void PositionAndShow(System.Drawing.Rectangle caretScreenPx)
    {
        // A topmost WPF window can interrupt exclusive D3D presentation.
        // Host-rendered TSF candidates do not use this window.
        if (Win32Api.IsExclusivePresentation())
        {
            HideImmediate();
            return;
        }
        var foreground = Win32Api.GetForegroundWindow();
        if (_foreground != foreground) _obstacle = 0;
        _foreground = foreground;
        _anchor = caretScreenPx;
        if (_anchor.Height <= 0 || !Screen.AllScreens.Any(s =>
                s.Bounds.Contains(_anchor.Location) && _anchor.Height <= s.Bounds.Height))
            _anchor = Win32Api.GetCaretScreenRect();
        if (!IsVisible)
        {
            Show();
        }

        UpdateLayout();

        PlaceWindow(checkCover: false);
        // Let WPF paint before hit-testing. Keep checking while composing because
        // shell flyouts can animate over us after the last keystroke.
        if (!_visibilityTimer.IsEnabled)
        {
            _visibilityTimer.Interval = TimeSpan.FromMilliseconds(75);
            _visibilityTimer.Start();
        }
    }

    private static Rectangle BoundsOf(nint hwnd) =>
        hwnd != 0 && Win32Api.GetWindowRect(hwnd, out var r)
            ? Rectangle.FromLTRB(r.Left, r.Top, r.Right, r.Bottom) : Rectangle.Empty;

    private static nint CoverAt(nint hwnd, Rectangle bounds, int inset, nint only = 0)
    {
        // Probe opaque interior points, not the transparent shadow or rounded corners.
        int middle = bounds.Top + bounds.Height / 2;
        int pad = Math.Min(inset, Math.Min(bounds.Width, bounds.Height) / 2);
        nint Hit(int x, int y)
        {
            var hit = Win32Api.WindowFromPoint(new() { X = x, Y = y });
            if (hit == 0 || hit == hwnd) return 0;
            var root = Win32Api.GetAncestor(hit, 2 /* GA_ROOT */);
            return root == hwnd || (only != 0 && root != only) ? 0 : root;
        }
        var blocker = Hit(bounds.Left + bounds.Width / 2, middle);
        if (blocker == 0) blocker = Hit(bounds.Left + pad, bounds.Top + pad);
        if (blocker == 0) blocker = Hit(bounds.Right - pad, bounds.Top + pad);
        if (blocker == 0) blocker = Hit(bounds.Left + pad, bounds.Bottom - pad);
        if (blocker == 0) blocker = Hit(bounds.Right - pad, bounds.Bottom - pad);
        return blocker;
    }

    private void PlaceWindow(bool checkCover)
    {
        var hwnd = new WindowInteropHelper(this).Handle;
        var current = BoundsOf(hwnd);
        if (current.Width <= 0 || current.Height <= 0) return;
        int gap = (int)Math.Ceiling(8 * System.Windows.Media.VisualTreeHelper.GetDpi(this).DpiScaleX);
        var work = Screen.FromPoint(_anchor.Location).WorkingArea;
        if (checkCover)
        {
            var cover = CoverAt(hwnd, current, gap * 3);
            if (cover != 0)
            {
                // First reclaim normal topmost order without activating the window.
                Win32Api.SetWindowPos(hwnd, Win32Api.HWND_TOPMOST, 0, 0, 0, 0,
                    Win32Api.SWP_NOMOVE | Win32Api.SWP_NOSIZE | Win32Api.SWP_NOACTIVATE);
                _obstacle = CoverAt(hwnd, current, gap * 3);
            }
            else if (_obstacle != 0)
            {
                var normal = CandidatePlacement.Place(work, _anchor, current.Size, gap);
                // The normal position can span both a shell panel and the editor
                // underneath. Look for this panel specifically to avoid oscillation.
                if (CoverAt(hwnd, normal, gap * 3, _obstacle) == 0) _obstacle = 0;
            }
        }
        var target = CandidatePlacement.Place(work, _anchor, current.Size, gap, BoundsOf(_obstacle));
        if (checkCover && target.Location == current.Location) return;
        Win32Api.SetWindowPos(hwnd, Win32Api.HWND_TOPMOST, target.X, target.Y, 0, 0,
            Win32Api.SWP_NOSIZE | Win32Api.SWP_NOACTIVATE);
    }

    private void RevertHintText_MouseLeftButtonUp(object sender, MouseButtonEventArgs e)
    {
        RevertClicked?.Invoke();
    }
}

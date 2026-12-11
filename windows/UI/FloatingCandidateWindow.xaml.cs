using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Threading;
using TypeFlow.Core;
using TypeFlow.Native;

namespace TypeFlow.UI;

public partial class FloatingCandidateWindow : Window
{
    private readonly DispatcherTimer _autoHideTimer;
    public event Action<int>? CandidateClicked;
    public event Action? RevertClicked;
    public event Action? AutoHidden;

    public FloatingCandidateWindow()
    {
        InitializeComponent();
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

    internal void ShowComposing(ComposingView view)
    {
        _autoHideTimer.Stop();
        ReadyPanel.Visibility = LoadingPanel.Visibility = ErrorPanel.Visibility = Visibility.Collapsed;
        ComposingPanel.Visibility = Visibility.Visible;
        PreeditText.Text = $"{view.Preedit}    第 {view.Page + 1} 页";
        LocalChoices.Children.Clear();
        for (int i = 0; i < view.Items.Length; i++)
        {
            int index = i;
            var label = new TextBlock { Text = $"{i + 1} {view.Items[i]}", Padding = new Thickness(5, 3, 5, 3),
                Foreground = System.Windows.Media.Brushes.White, Background = i == view.Highlight ?
                System.Windows.Media.Brushes.SteelBlue : System.Windows.Media.Brushes.Transparent };
            label.MouseLeftButtonUp += (_, _) => view.Pick(index);
            LocalChoices.Children.Add(label);
        }
        PositionAndShow(view.Caret);
    }

    public void ShowLoading(TransformAction action, string preview, System.Drawing.Rectangle caretRect)
    {
        ComposingPanel.Visibility = Visibility.Collapsed;
        _autoHideTimer.Stop();
        LoadingPanel.Visibility = Visibility.Visible;
        ReadyPanel.Visibility = Visibility.Collapsed;
        ErrorPanel.Visibility = Visibility.Collapsed;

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
        {
            int idx = i;
            bool selected = i == session.SelectedIndex;

            var rowBorder = new Border
            {
                CornerRadius = new CornerRadius(6),
                Padding = new Thickness(7, 5, 7, 5),
                Margin = new Thickness(0, 1, 0, 1),
                Background = selected
                    ? new SolidColorBrush(System.Windows.Media.Color.FromArgb(48, 86, 156, 255))
                    : System.Windows.Media.Brushes.Transparent,
                Cursor = System.Windows.Input.Cursors.Hand
            };

            var rowPanel = new StackPanel
            {
                Orientation = System.Windows.Controls.Orientation.Horizontal
            };

            var badge = new Border
            {
                Width = 17,
                Height = 17,
                CornerRadius = new CornerRadius(4),
                Margin = new Thickness(0, 1, 8, 0),
                VerticalAlignment = VerticalAlignment.Top,
                Background = selected
                    ? new SolidColorBrush(System.Windows.Media.Color.FromRgb(64, 136, 255))
                    : new SolidColorBrush(System.Windows.Media.Color.FromArgb(30, 255, 255, 255)),
                Child = new TextBlock
                {
                    Text = (i + 1).ToString(),
                    Foreground = selected ? System.Windows.Media.Brushes.White : new SolidColorBrush(System.Windows.Media.Color.FromRgb(165, 175, 190)),
                    FontSize = 10.5,
                    FontWeight = FontWeights.Bold,
                    FontFamily = new System.Windows.Media.FontFamily("Consolas"),
                    HorizontalAlignment = System.Windows.HorizontalAlignment.Center,
                    VerticalAlignment = VerticalAlignment.Center
                }
            };

            var text = new TextBlock
            {
                Text = session.Candidates[i],
                Foreground = new SolidColorBrush(System.Windows.Media.Color.FromRgb(245, 247, 250)),
                FontSize = 13.5,
                FontWeight = selected ? FontWeights.Medium : FontWeights.Normal,
                TextWrapping = TextWrapping.Wrap,
                MaxWidth = 390
            };

            rowPanel.Children.Add(badge);
            rowPanel.Children.Add(text);
            rowBorder.Child = rowPanel;
            rowBorder.MouseLeftButtonUp += (_, _) => CandidateClicked?.Invoke(idx);
            CandidatesHost.Children.Add(rowBorder);
        }

        SwitchHintText.Visibility = session.Candidates.Count > 1 ? Visibility.Visible : Visibility.Collapsed;
        SwitchHintText.Text = $"1-{session.Candidates.Count} 切换";
        LatencyText.Text = $"{session.LatencyMs}ms";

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
        if (!IsVisible)
        {
            Show();
        }

        UpdateLayout();

        var source = PresentationSource.FromVisual(this);
        double dpiX = source?.CompositionTarget?.TransformToDevice.M11 ?? 1.0;
        double dpiY = source?.CompositionTarget?.TransformToDevice.M22 ?? 1.0;

        double anchorX = caretScreenPx.Left / dpiX;
        double anchorBottomY = caretScreenPx.Bottom / dpiY;
        double anchorTopY = caretScreenPx.Top / dpiY;

        var screen = System.Windows.Forms.Screen.FromPoint(new System.Drawing.Point(caretScreenPx.Left, caretScreenPx.Top));
        var workArea = screen.WorkingArea;
        double waLeft = workArea.Left / dpiX;
        double waTop = workArea.Top / dpiY;
        double waRight = workArea.Right / dpiX;
        double waBottom = workArea.Bottom / dpiY;

        double width = ActualWidth > 0 ? ActualWidth : 260;
        double height = ActualHeight > 0 ? ActualHeight : 64;

        double left = anchorX;
        if (left + width > waRight - 8) left = waRight - width - 8;
        if (left < waLeft + 8) left = waLeft + 8;

        double top = anchorBottomY + 6;
        if (top + height > waBottom - 8)
        {
            top = anchorTopY - height - 6;
        }
        if (top < waTop + 8) top = waTop + 8;

        Left = left;
        Top = top;
        PromoteTopmost();
    }

    private void PromoteTopmost()
    {
        Topmost = true;
        var hwnd = new WindowInteropHelper(this).Handle;
        if (hwnd == IntPtr.Zero) return;
        Win32Api.SetWindowPos(
            hwnd,
            Win32Api.HWND_TOPMOST,
            0, 0, 0, 0,
            Win32Api.SWP_NOMOVE | Win32Api.SWP_NOSIZE | Win32Api.SWP_NOACTIVATE | Win32Api.SWP_SHOWWINDOW);
    }

    private void RevertHintText_MouseLeftButtonUp(object sender, MouseButtonEventArgs e)
    {
        RevertClicked?.Invoke();
    }
}

using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Threading;
using TypeFlow.Core;
using TypeFlow.Native;

namespace TypeFlow.UI;

public partial class FloatingCandidateWindow : Window
{
    private readonly DispatcherTimer _autoHideTimer;
    private Action? _expirePrediction;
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
            if (ComposingPanel.Visibility == Visibility.Visible) _expirePrediction?.Invoke();
            _expirePrediction = null;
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

    private ContextMenu BuildCandidateContextMenu(int index, ComposingView view)
    {
        var menu = new ContextMenu();
        if (view.IsPrediction)
        {
            menu.Opened += (_, _) => _autoHideTimer.Stop();
            menu.Closed += (_, _) =>
            {
                if (IsVisible && ComposingPanel.Visibility == Visibility.Visible)
                {
                    _autoHideTimer.Interval = TimeSpan.FromSeconds(4.0);
                    _autoHideTimer.Start();
                }
            };
        }

        void AddAction(string header, CandidateControlAction action)
        {
            var item = new MenuItem { Header = header };
            item.Click += (_, _) => view.Control?.Invoke(index, action);
            menu.Items.Add(item);
        }

        if (view.IsPrediction)
        {
            AddAction("不再推荐此搭配", CandidateControlAction.BlockContext);
            AddAction("屏蔽整词", CandidateControlAction.BlockWord);
        }
        else
        {
            bool pinned = view.IsPinned?.Invoke(index) == true;
            AddAction(pinned ? "取消此编码置顶" : "固定此编码首位",
                pinned ? CandidateControlAction.Unpin : CandidateControlAction.Pin);
            AddAction("降低优先级", CandidateControlAction.Demote);
            AddAction("恢复默认词频", CandidateControlAction.ResetDefault);
            if (view.HasContext)
                AddAction("不再推荐此搭配", CandidateControlAction.BlockContext);
            menu.Items.Add(new Separator());
            AddAction("屏蔽此编码", CandidateControlAction.BlockCode);
            AddAction("屏蔽整词", CandidateControlAction.BlockWord);
        }

        return menu;
    }

    internal void ShowComposing(ComposingView view)
    {
        _autoHideTimer.Stop();
        if (view.IsPrediction && !ConfigStore.Shared.Config.EnableNextWordPrediction)
        {
            HideImmediate();
            return;
        }
        _expirePrediction = view.ExpirePrediction;
        ReadyPanel.Visibility = LoadingPanel.Visibility = ErrorPanel.Visibility = Visibility.Collapsed;
        ComposingPanel.Visibility = Visibility.Visible;
        PreeditText.Text = view.IsPrediction ? $"联想 · {view.Preedit}" : view.Preedit;
        PageText.Text = view.IsPrediction ? "1-5 选词 · Esc 隐藏" : $"第 {view.Page + 1} 页";
        LocalChoices.Children.Clear();
        for (int i = 0; i < view.Items.Length; i++)
        {
            var choice = Choice(i, view.Items[i], !view.IsPrediction && i == view.Highlight, view.Pick, local: true);
            if (view.Control != null)
                choice.ContextMenu = BuildCandidateContextMenu(i, view);
            LocalChoices.Children.Add(choice);
        }
        PositionAndShow(view.Caret);
        if (view.IsPrediction)
        {
            _autoHideTimer.Interval = TimeSpan.FromSeconds(4.0);
            _autoHideTimer.Start();
        }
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
        _expirePrediction = null;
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
        if (caretScreenPx.Height <= 0) caretScreenPx = Win32Api.GetCaretScreenRect();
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

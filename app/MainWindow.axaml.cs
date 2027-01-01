using Avalonia.Controls;
using Avalonia.Interactivity;

namespace CommandCenter;

public partial class MainWindow : Window
{
    private (double Width, double Height)? _normalSize;

    public MainWindow() => InitializeComponent();

    // The user's close hides the window to the tray. Other reasons (tray Exit, sign-out, shutdown) must
    // close it, or Windows reports that this app blocks sign-out.
    protected override void OnClosing(WindowClosingEventArgs e)
    {
        if (e.CloseReason == WindowCloseReason.WindowClosing)
        {
            e.Cancel = true;
            Hide();
        }
        base.OnClosing(e);
    }

    /// <summary>Compact = only the top 5 in a small window that stays on top.</summary>
    public void SetCompact(bool compact)
    {
        CompactToggle.IsChecked = compact;
        DetailPanel.IsVisible = !compact;
        TitleText.IsVisible = !compact;   // the window title bar already says it, and the buttons need the room
        if (compact)
        {
            _normalSize ??= (Width, Height);
            (Width, Height) = (460, 440);
        }
        else if (_normalSize is { } size)
        {
            (Width, Height) = size;
            _normalSize = null;
        }
        Topmost = compact;
        TopmostToggle.IsChecked = compact;
    }

    private void OnCompact(object? sender, RoutedEventArgs e) => SetCompact(CompactToggle.IsChecked == true);

    private void OnTopmost(object? sender, RoutedEventArgs e) => Topmost = TopmostToggle.IsChecked == true;

    private void OnRefresh(object? sender, RoutedEventArgs e) => App.RunCollectorNow();

    private void OnOpenPage(object? sender, RoutedEventArgs e) => App.Open((DataContext as DashboardView)?.Page);

    private void OnLink(object? sender, RoutedEventArgs e) => App.Open((sender as Control)?.Tag as Uri);
}

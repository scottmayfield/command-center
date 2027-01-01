using Avalonia;
using Avalonia.Controls;
using Avalonia.Interactivity;
using Avalonia.Layout;

namespace CommandCenter;

public partial class MainWindow : Window
{
    // At this width and above, Do next moves into a left rail and the cards take the rest of the width.
    private const double WideFrom = 1500;
    // Below this width the header buttons move under the title.
    private const double NarrowBelow = 900;
    private const double Gap = 24;

    private (double Width, double Height)? _normalSize;
    private bool _compact;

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

    protected override void OnSizeChanged(SizeChangedEventArgs e)
    {
        base.OnSizeChanged(e);
        ApplyLayout(e.NewSize.Width);
    }

    private void ApplyLayout(double width)
    {
        if (width >= WideFrom && !_compact)
        {
            var rail = Math.Clamp(width * 0.3, 460, 620);
            BodyGrid.RowDefinitions = [];
            BodyGrid.ColumnDefinitions = [new ColumnDefinition(rail, GridUnitType.Pixel), new ColumnDefinition(Gap, GridUnitType.Pixel), new ColumnDefinition(1, GridUnitType.Star)];
            MoveTo(NeedsHumanHost, Rail);   // under Do next in the rail
            Place(Rail, row: 0, column: 0);
            Place(SourcesSection, row: 0, column: 2);
        }
        else
        {
            BodyGrid.ColumnDefinitions = [];
            BodyGrid.RowDefinitions = [new RowDefinition(GridLength.Auto), new RowDefinition(Gap, GridUnitType.Pixel),
                new RowDefinition(GridLength.Auto), new RowDefinition(Gap, GridUnitType.Pixel), new RowDefinition(GridLength.Auto)];
            MoveTo(NeedsHumanHost, BodyGrid);   // static rows: after the cards, so the cards stay above the fold
            Place(Rail, row: 0, column: 0);
            Place(SourcesSection, row: 2, column: 0);
            Place(NeedsHumanHost, row: 4, column: 0);
        }

        var narrow = width < NarrowBelow;
        DockPanel.SetDock(Buttons, narrow ? Dock.Bottom : Dock.Right);
        Buttons.Margin = narrow ? new Thickness(0, 6, 0, 0) : new Thickness(12, 0, 0, 0);
        Buttons.HorizontalAlignment = narrow ? HorizontalAlignment.Left : HorizontalAlignment.Right;
    }

    private static void Place(Control control, int row, int column)
    {
        Grid.SetRow(control, row);
        Grid.SetColumn(control, column);
    }

    private static void MoveTo(Control control, Panel target)
    {
        if (control.Parent == target) return;
        (control.Parent as Panel)?.Children.Remove(control);
        Place(control, 0, 0);
        target.Children.Add(control);
    }

    /// <summary>Compact = only the top 5 in a small window that stays on top.</summary>
    public void SetCompact(bool compact)
    {
        _compact = compact;
        CompactToggle.IsChecked = compact;
        SourcesSection.IsVisible = !compact;
        NeedsHumanHost.IsVisible = !compact;
        FreshChips.IsVisible = !compact;
        TitleText.IsVisible = !compact;   // the window title bar already says it, and the buttons need the room
        if (compact)
        {
            _normalSize ??= (Width, Height);
            (Width, Height) = (480, 520);
        }
        else if (_normalSize is { } size)
        {
            (Width, Height) = size;
            _normalSize = null;
        }
        Topmost = compact;
        TopmostToggle.IsChecked = compact;
        ApplyLayout(Width);
    }

    private void OnCompact(object? sender, RoutedEventArgs e) => SetCompact(CompactToggle.IsChecked == true);

    private void OnTopmost(object? sender, RoutedEventArgs e) => Topmost = TopmostToggle.IsChecked == true;

    private void OnRefresh(object? sender, RoutedEventArgs e) => App.RunCollectorNow();

    private void OnOpenPage(object? sender, RoutedEventArgs e) => App.Open((DataContext as DashboardView)?.Page);

    private void OnLink(object? sender, RoutedEventArgs e) => App.Open((sender as Control)?.Tag as Uri);
}

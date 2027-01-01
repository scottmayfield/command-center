using Avalonia;
using Avalonia.Controls;

namespace CommandCenter;

/// <summary>
/// Columns of equal width, as many as fit at MinColumnWidth. Each child goes into the shortest column,
/// so cards of different heights pack without the holes a WrapPanel leaves.
/// </summary>
public sealed class MasonryPanel : Panel
{
    public static readonly StyledProperty<double> MinColumnWidthProperty =
        AvaloniaProperty.Register<MasonryPanel, double>(nameof(MinColumnWidth), 380);

    public static readonly StyledProperty<double> SpacingProperty =
        AvaloniaProperty.Register<MasonryPanel, double>(nameof(Spacing), 12);

    static MasonryPanel() => AffectsMeasure<MasonryPanel>(MinColumnWidthProperty, SpacingProperty);

    public double MinColumnWidth { get => GetValue(MinColumnWidthProperty); set => SetValue(MinColumnWidthProperty, value); }
    public double Spacing { get => GetValue(SpacingProperty); set => SetValue(SpacingProperty, value); }

    protected override Size MeasureOverride(Size availableSize)
    {
        var (columns, columnWidth, width) = Columns(availableSize.Width);
        var heights = new double[columns];
        foreach (var child in Children)
        {
            if (!child.IsVisible) continue;
            child.Measure(new Size(columnWidth, double.PositiveInfinity));
            heights[Shortest(heights)] += child.DesiredSize.Height + Spacing;
        }
        return new Size(width, Math.Max(0, heights.Max() - Spacing));
    }

    protected override Size ArrangeOverride(Size finalSize)
    {
        var (columns, columnWidth, _) = Columns(finalSize.Width);
        var heights = new double[columns];
        foreach (var child in Children)
        {
            if (!child.IsVisible) continue;
            var column = Shortest(heights);
            child.Arrange(new Rect(column * (columnWidth + Spacing), heights[column], columnWidth, child.DesiredSize.Height));
            heights[column] += child.DesiredSize.Height + Spacing;
        }
        return finalSize;
    }

    private (int Columns, double ColumnWidth, double Width) Columns(double available)
    {
        // Unbounded width (for example a horizontal StackPanel parent): one column at the minimum width.
        var width = double.IsInfinity(available) ? MinColumnWidth : available;
        var columns = Math.Max(1, (int)((width + Spacing) / (MinColumnWidth + Spacing)));
        return (columns, (width - Spacing * (columns - 1)) / columns, width);
    }

    private static int Shortest(double[] heights)
    {
        var best = 0;
        for (var i = 1; i < heights.Length; i++)
            if (heights[i] < heights[best]) best = i;
        return best;
    }
}

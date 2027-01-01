using System.Text.Json;
using Avalonia.Media;

namespace CommandCenter;

// Mirrors command-center.json from collector/Update-CommandCenter.ps1 (schemaVersion 1).
public sealed record DashboardData(
    int SchemaVersion, DateTimeOffset GeneratedAt, string Status, Counts Counts,
    List<DashboardItem> Top, List<Source> Sources, List<NeedsHuman> NeedsHuman, string? HtmlUrl)
{
    private static readonly JsonSerializerOptions Options = new(JsonSerializerDefaults.Web);

    public static DashboardData? Load(string path)
    {
        // Open briefly with full sharing. If this read blocks the collector's replace, the collector retries.
        using var stream = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
        return JsonSerializer.Deserialize<DashboardData>(stream, Options);
    }
}

public sealed record Counts(int Alerts, int NewAlerts, int Actions);
public sealed record DashboardItem(string Id, string Source, string Severity, int Score, string Title, string? Detail, string? Url, bool IsNew);
public sealed record Source(string Id, string Title, string? Summary, string? Error, string? ReportUrl, DateTimeOffset? LastCheck,
    RunInfo? LastRun, int? IntervalMinutes, bool Stale, List<DashboardItem> Items);
public sealed record RunInfo(string? State, int? ExitCode);
public sealed record NeedsHuman(string Title, string? Reason);

public enum TrayState { Unknown, Green, Amber, Red }

public sealed record ItemView(string Icon, IBrush Brush, string Title, string Detail, bool HasDetail, string Source, Uri? Link, bool IsNew, string Tip);
public sealed record SourceView(string Title, string HealthIcon, IBrush HealthBrush, string HealthText, string Meta,
    string Summary, bool HasSummary, string Error, bool HasError, IReadOnlyList<ItemView> Items,
    string MoreText, bool HasMore, Uri? Report, bool HasReport, bool HasFooter);
public sealed record FreshView(string Icon, IBrush Brush, string Text, string Tip);
public sealed record NeedsHumanView(string Title, string Reason);

// What the window shows. Rebuilt from the last data every 30 s, so the ages stay current.
public sealed record DashboardView(
    string StatusIcon, IBrush StatusBrush, string StatusText, string UpdatedText,
    bool IsDataOld, string DataOldText, IReadOnlyList<FreshView> Fresh,
    IReadOnlyList<ItemView> Top, bool TopIsEmpty,
    IReadOnlyList<SourceView> Sources, IReadOnlyList<NeedsHumanView> NeedsHuman, bool HasNeedsHuman,
    Uri? Page, TrayState Tray, string TrayText)
{
    // Status colors with a distinct icon each, so color is never the only signal.
    public static readonly IBrush Good = new SolidColorBrush(Color.Parse("#0aac23"));
    public static readonly IBrush Warning = new SolidColorBrush(Color.Parse("#fbb315"));
    public static readonly IBrush Critical = new SolidColorBrush(Color.Parse("#dc3c3d"));
    public static readonly IBrush Info = new SolidColorBrush(Color.Parse("#8a8a8a"));

    // The collector runs every 5 minutes; three missed runs means it has stopped.
    private static readonly TimeSpan CollectorStale = TimeSpan.FromMinutes(15);
    private const int ItemsPerCard = 5;

    public static DashboardView Build(DashboardData? data, string? loadError, DateTimeOffset now)
    {
        if (data is null)
        {
            var message = loadError ?? "Waiting for the first collector run.";
            return new("…", Info, "No data", message, true, message, [], [], true, [], [], false, null, TrayState.Unknown,
                "Command Center: no data");
        }

        // ✓ and ✕, not ✔ and ✖: those fall back to the color emoji font, which ignores Foreground.
        var (icon, brush, tray) = data.Status switch
        {
            "red" => ("✕", Critical, TrayState.Red),
            "amber" => ("▲", Warning, TrayState.Amber),
            _ => ("✓", Good, TrayState.Green),
        };
        var c = data.Counts;
        var alerts = c.Alerts == 0 ? "No alerts" : $"{c.Alerts} alert{(c.Alerts == 1 ? "" : "s")}{(c.NewAlerts > 0 ? $" ({c.NewAlerts} new)" : "")}";
        var status = $"{alerts} · {c.Actions} actions";

        var age = now - data.GeneratedAt;
        var isOld = age > CollectorStale;
        var oldText = isOld
            ? $"This data is {Ago(data.GeneratedAt, now)} old. The collector runs every 5 minutes: check the task \"\\Claude\\Command Center - collect\" in Task Scheduler."
            : "";
        if (loadError is not null) oldText = $"{loadError} {oldText}".Trim();

        var fresh = data.Sources.Where(s => s.IntervalMinutes is not null).Select(s =>
        {
            var bad = IsBroken(s) || s.Stale;
            var when = s.LastCheck is { } t ? $"{Ago(t, now)} ago" : "never";
            return new FreshView(bad ? "✕" : "✓", bad ? Critical : Good, $"{s.Title} · {when}", s.Summary ?? "");
        }).ToList();
        var sources = data.Sources.Select(s => BuildSource(s, now)).ToList();
        var needs = data.NeedsHuman.Select(n => new NeedsHumanView(n.Title, n.Reason ?? "")).ToList();
        var top = data.Top.Select(BuildItem).ToList();

        return new(icon, brush, status, $"Updated {Ago(data.GeneratedAt, now)} ago",
            isOld || loadError is not null, oldText, fresh, top, top.Count == 0, sources, needs, needs.Count > 0,
            ToUri(data.HtmlUrl), isOld ? TrayState.Unknown : tray,
            isOld ? "Command Center: data is old" : $"Command Center: {status}");
    }

    private static bool IsBroken(Source s) => !string.IsNullOrEmpty(s.Error) || s.LastRun?.State is "failed" or "killed";

    private static SourceView BuildSource(Source s, DateTimeOffset now)
    {
        var (icon, brush, health) =
            !string.IsNullOrEmpty(s.Error) ? ("✕", Critical, "error")
            : s.LastRun?.State is "failed" or "killed" ? ("✕", Critical, $"run {s.LastRun.State}")
            : s.Stale ? ("▲", Warning, "stale")
            : ("✓", Good, s.IntervalMinutes is null ? "ok" : "fresh");

        var meta = new List<string>();
        if (s.LastCheck is { } checkedAt) meta.Add($"checked {Ago(checkedAt, now)} ago");
        if (s.IntervalMinutes is { } minutes) meta.Add(minutes >= 1440 ? "daily" : $"every {minutes} min");
        meta.Add(s.Items.Count == 1 ? "1 item" : $"{s.Items.Count} items");

        var items = s.Items.Take(ItemsPerCard).Select(BuildItem).ToList();
        var more = s.Items.Count - items.Count;
        var report = ToUri(s.ReportUrl);
        return new(s.Title, icon, brush, health, string.Join(" · ", meta), s.Summary ?? "", !string.IsNullOrEmpty(s.Summary),
            s.Error ?? "", !string.IsNullOrEmpty(s.Error), items, $"+{more} more on the HTML page", more > 0,
            report, report is not null, more > 0 || report is not null);
    }

    private static ItemView BuildItem(DashboardItem i)
    {
        var (icon, brush) = i.Severity switch
        {
            "alert" => ("✕", Critical),
            "action" => ("▲", Warning),
            _ => ("●", Info),
        };
        var detail = i.Detail ?? "";
        var tip = detail.Length > 0 ? $"{i.Title}\n{detail}" : i.Title;
        return new(icon, brush, i.Title, detail, detail.Length > 0, i.Source, ToUri(i.Url), i.IsNew && i.Severity != "info", tip);
    }

    public static string Ago(DateTimeOffset then, DateTimeOffset now)
    {
        var age = now - then;
        if (age.TotalMinutes < 1) return "under a minute";
        if (age.TotalMinutes < 60) return $"{(int)age.TotalMinutes} min";
        if (age.TotalHours < 48) return $"{(int)age.TotalHours} h";
        return $"{(int)age.TotalDays} d";
    }

    private static Uri? ToUri(string? url) => Uri.TryCreate(url, UriKind.Absolute, out var uri) ? uri : null;
}

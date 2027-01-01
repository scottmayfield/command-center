using System.Diagnostics;
using Avalonia;
using Avalonia.Controls;
using Avalonia.Controls.ApplicationLifetimes;
using Avalonia.Markup.Xaml;
using Avalonia.Media;
using Avalonia.Media.Imaging;
using Avalonia.Threading;

namespace CommandCenter;

public partial class App : Application
{
    private const string CollectTask = @"\Claude\Command Center - collect";

    private static readonly string DefaultJsonPath = Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "claude-agents", "command-center", "command-center.json");

    private IClassicDesktopStyleApplicationLifetime? _desktop;
    private MainWindow? _window;
    private TrayIcon? _tray;
    private TrayState? _shownTrayState;
    private readonly Dictionary<TrayState, WindowIcon> _icons = [];
    private string _jsonPath = DefaultJsonPath;
    private DashboardData? _data;
    private string? _loadError;
    private FileSystemWatcher? _watcher;
    private readonly DispatcherTimer _debounce = new() { Interval = TimeSpan.FromMilliseconds(500) };
    private readonly DispatcherTimer _tick = new() { Interval = TimeSpan.FromSeconds(30) };

    public override void Initialize() => AvaloniaXamlLoader.Load(this);

    public override void OnFrameworkInitializationCompleted()
    {
        if (ApplicationLifetime is IClassicDesktopStyleApplicationLifetime desktop)
        {
            _desktop = desktop;
            // Usage: CommandCenter.exe [path\command-center.json] [--compact] [--size 1600x900] [--screenshot out.png]
            var args = desktop.Args ?? [];
            string? Option(string name) => Array.IndexOf(args, name) is var i and >= 0 && i + 1 < args.Length ? args[i + 1] : null;
            var screenshot = Option("--screenshot");
            var size = Option("--size");
            _jsonPath = args.FirstOrDefault(a => !a.StartsWith("--") && a != screenshot && a != size) ?? DefaultJsonPath;

            _icons[TrayState.Unknown] = Dot(Color.Parse("#8a8a8a"));
            _icons[TrayState.Green] = Dot(Color.Parse("#0aac23"));
            _icons[TrayState.Amber] = Dot(Color.Parse("#fbb315"));
            _icons[TrayState.Red] = Dot(Color.Parse("#dc3c3d"));

            _window = new MainWindow();
            if (size?.Split('x') is [var w, var h] && double.TryParse(w, out var width) && double.TryParse(h, out var height))
                (_window.Width, _window.Height) = (width, height);
            if (args.Contains("--compact")) _window.SetCompact(true);
            desktop.MainWindow = _window;
            if (screenshot is null) CreateTray();
            else _window.Opened += async (_, _) => await SaveScreenshotAndExit(screenshot);

            Reload();
            _debounce.Tick += (_, _) => { _debounce.Stop(); Reload(); };
            _tick.Tick += (_, _) => Reload();
            _tick.Start();
            StartWatching();
        }
        base.OnFrameworkInitializationCompleted();
    }

    private void StartWatching()
    {
        var dir = Path.GetDirectoryName(_jsonPath)!;
        Directory.CreateDirectory(dir);
        // The collector writes command-center.json.tmp and renames it over the file; the filter matches both names.
        _watcher = new FileSystemWatcher(dir, Path.GetFileName(_jsonPath) + "*")
        {
            NotifyFilter = NotifyFilters.FileName | NotifyFilters.LastWrite | NotifyFilters.Size,
        };
        FileSystemEventHandler changed = (_, _) => Dispatcher.UIThread.Post(() => { _debounce.Stop(); _debounce.Start(); });
        _watcher.Changed += changed;
        _watcher.Created += changed;
        _watcher.Renamed += (s, e) => changed(s, e);
        _watcher.EnableRaisingEvents = true;
    }

    private void Reload()
    {
        try
        {
            _data = DashboardData.Load(_jsonPath);
            _loadError = null;
        }
        catch (Exception ex) when (ex is FileNotFoundException or DirectoryNotFoundException)
        {
            _loadError = $"No data yet: {_jsonPath} does not exist. Run the collector task.";
        }
        catch (Exception ex) when (ex is IOException or System.Text.Json.JsonException or UnauthorizedAccessException)
        {
            // Keep the last good data; the next tick tries again.
            _loadError = _data is null ? $"Cannot read {_jsonPath}: {ex.Message}" : null;
        }

        var view = DashboardView.Build(_data, _loadError, DateTimeOffset.Now);
        _window!.DataContext = view;
        if (_shownTrayState != view.Tray)
        {
            _shownTrayState = view.Tray;
            _window.Icon = _icons[view.Tray];
            if (_tray is not null) _tray.Icon = _icons[view.Tray];
        }
        if (_tray is not null) _tray.ToolTipText = view.TrayText;
    }

    private void CreateTray()
    {
        var menu = new NativeMenu();
        menu.Add(MenuItem("Show", ShowWindow));
        menu.Add(MenuItem("Compact, on top", () => { ShowWindow(); _window!.SetCompact(true); }));
        menu.Add(MenuItem("Refresh now", RunCollectorNow));
        menu.Add(new NativeMenuItemSeparator());
        menu.Add(MenuItem("Exit", () => _desktop!.Shutdown()));
        _tray = new TrayIcon { Menu = menu, ToolTipText = "Command Center", Icon = _icons[TrayState.Unknown] };
        _tray.Clicked += (_, _) => ShowWindow();
        TrayIcon.SetIcons(this, [_tray]);

        // A second launch (for example the desktop icon) sets this signal instead of starting another copy.
        if (Program.ShowSignal is { } signal)
        {
            new Thread(() => { while (signal.WaitOne()) Dispatcher.UIThread.Post(ShowWindow); })
            { IsBackground = true, Name = "show-signal" }.Start();
        }
    }

    private static NativeMenuItem MenuItem(string header, Action action)
    {
        var item = new NativeMenuItem(header);
        item.Click += (_, _) => action();
        return item;
    }

    private void ShowWindow()
    {
        _window!.Show();
        if (_window.WindowState == WindowState.Minimized) _window.WindowState = WindowState.Normal;
        _window.Activate();
    }

    private static WindowIcon Dot(Color color)
    {
        using var bitmap = new RenderTargetBitmap(new PixelSize(32, 32), new Vector(96, 96));
        using (var context = bitmap.CreateDrawingContext())
            context.DrawEllipse(new SolidColorBrush(color), null, new Point(16, 16), 13, 13);
        using var stream = new MemoryStream();
        bitmap.Save(stream, PngBitmapEncoderOptions.Default);
        stream.Position = 0;
        return new WindowIcon(stream);
    }

    // Verification aid: render the window to a PNG and exit, without a tray icon.
    private async Task SaveScreenshotAndExit(string path)
    {
        await Task.Delay(1500);
        var size = new PixelSize((int)_window!.Bounds.Width, (int)_window.Bounds.Height);
        using (var bitmap = new RenderTargetBitmap(size, new Vector(96, 96)))
        {
            bitmap.Render(_window);
            bitmap.Save(path, PngBitmapEncoderOptions.Default);
        }
        _desktop!.Shutdown();
    }

    public static void RunCollectorNow()
    {
        var start = new ProcessStartInfo("schtasks.exe") { CreateNoWindow = true, UseShellExecute = false };
        foreach (var arg in new[] { "/run", "/tn", CollectTask }) start.ArgumentList.Add(arg);
        try { Process.Start(start)?.Dispose(); }
        catch (Exception ex) { Trace.WriteLine($"Cannot start {CollectTask}: {ex.Message}"); }
    }

    public static void Open(Uri? uri)
    {
        if (uri is null) return;
        var target = uri.IsFile ? uri.LocalPath : uri.AbsoluteUri;
        try { Process.Start(new ProcessStartInfo(target) { UseShellExecute = true })?.Dispose(); }
        catch (Exception ex) { Trace.WriteLine($"Cannot open {target}: {ex.Message}"); }
    }
}

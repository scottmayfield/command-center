using Avalonia;
using Avalonia.Controls;

namespace CommandCenter;

internal static class Program
{
    private const string ShowSignalName = @"Local\CommandCenter.Show";

    /// <summary>Set by a second launch; the running copy then shows its window. Null in a second copy.</summary>
    internal static EventWaitHandle? ShowSignal { get; private set; }

    [STAThread]
    public static void Main(string[] args)
    {
        // One tray icon: a second start (desktop icon, logon task) asks the running copy to show itself and exits.
        using var mutex = new Mutex(true, @"Local\CommandCenter.SingleInstance", out var first);
        if (!first && !args.Contains("--screenshot"))
        {
            if (OperatingSystem.IsWindows() && EventWaitHandle.TryOpenExisting(ShowSignalName, out var show))
                using (show) show.Set();
            return;
        }
        // Created before the UI starts, so a launch during startup is not lost. Not disposed: the listener
        // thread waits on it until the process exits, and Windows closes the handle then.
        // Named events are Windows-only; elsewhere a second launch just exits.
        ShowSignal = first && OperatingSystem.IsWindows() ? new EventWaitHandle(false, EventResetMode.AutoReset, ShowSignalName) : null;
        // Closing the window hides it to the tray; only the tray menu's Exit ends the app.
        BuildAvaloniaApp().StartWithClassicDesktopLifetime(args, ShutdownMode.OnExplicitShutdown);
    }

    public static AppBuilder BuildAvaloniaApp() =>
        AppBuilder.Configure<App>().UsePlatformDetect().LogToTrace();
}

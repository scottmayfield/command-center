using Avalonia;
using Avalonia.Controls;

namespace CommandCenter;

internal static class Program
{
    [STAThread]
    public static void Main(string[] args)
    {
        // One tray icon: a second start (the logon task plus a manual start) exits at once.
        using var mutex = new Mutex(true, @"Local\CommandCenter.SingleInstance", out var first);
        if (!first && !args.Contains("--screenshot")) return;
        // Closing the window hides it to the tray; only the tray menu's Exit ends the app.
        BuildAvaloniaApp().StartWithClassicDesktopLifetime(args, ShutdownMode.OnExplicitShutdown);
    }

    public static AppBuilder BuildAvaloniaApp() =>
        AppBuilder.Configure<App>().UsePlatformDetect().LogToTrace();
}

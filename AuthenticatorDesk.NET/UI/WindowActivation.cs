using System.Runtime.InteropServices;

namespace AuthenticatorDesk.UI;

internal sealed class WindowActivation : IDisposable
{
    // Use the UI thread's dispatcher, not the main window handle: WinForms
    // recreates that handle when the window moves into or out of the tray.
    private readonly WindowsFormsSynchronizationContext _ui = new();
    private readonly RegisteredWaitHandle _wait;
    private MainForm? _mainForm;
    private bool _pending;
    private volatile bool _disposed;

    internal WindowActivation(WaitHandle request)
    {
        _wait = ThreadPool.RegisterWaitForSingleObject(
            request, OnRequest, null, Timeout.Infinite, executeOnlyOnce: false);
    }

    internal void Attach(MainForm form)
    {
        // Run after the initial hide queued by --minimized or StartMinimized.
        form.Shown += (_, _) => form.BeginInvoke(() =>
        {
            _mainForm = form;
            if (_pending)
            {
                _pending = false;
                form.ShowFromTray();
            }
        });
    }

    private void OnRequest(object? state, bool timedOut)
    {
        if (_disposed || timedOut)
        {
            return;
        }

        try
        {
            _ui.Post(_ => RestoreWindow(), null);
        }
        catch (InvalidOperationException)
        {
            // The UI dispatcher can lose its handle while the message loop exits.
        }
    }

    private void RestoreWindow()
    {
        if (_disposed)
        {
            return;
        }

        if (_mainForm is not null)
        {
            _mainForm.ShowFromTray();
            return;
        }

        // GetActiveWindow can be null once the startup password dialog loses
        // focus. Keep the request for the main window after a successful unlock.
        _pending = true;
        var dialog = Application.OpenForms.OfType<Form>()
            .LastOrDefault(form => form.Visible);
        Activate(dialog?.Handle ?? GetActiveWindow());
    }

    internal static void Activate(nint window)
    {
        if (window == 0)
        {
            return;
        }

        // An open modal dialog must receive input instead of its disabled owner.
        var popup = GetLastActivePopup(window);
        var target = popup != 0 && IsWindowVisible(popup) ? popup : window;
        if (IsIconic(target))
        {
            ShowWindow(target, 9); // SW_RESTORE
        }

        SetForegroundWindow(target);
    }

    public void Dispose()
    {
        _disposed = true;
        _wait.Unregister(null);
        _ui.Dispose();
    }

    [DllImport("user32.dll")]
    private static extern nint GetActiveWindow();

    [DllImport("user32.dll")]
    private static extern nint GetLastActivePopup(nint window);

    [DllImport("user32.dll")]
    private static extern bool IsWindowVisible(nint window);

    [DllImport("user32.dll")]
    private static extern bool IsIconic(nint window);

    [DllImport("user32.dll")]
    private static extern bool ShowWindow(nint window, int command);

    [DllImport("user32.dll")]
    private static extern bool SetForegroundWindow(nint window);
}

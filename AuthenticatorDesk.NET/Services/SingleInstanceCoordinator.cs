using System.IO.MemoryMappedFiles;
using System.Runtime.InteropServices;

namespace AuthenticatorDesk.Services;

internal sealed class SingleInstanceCoordinator(string name) : IDisposable
{
    // Create the channel before electing the owner so that even a launch during
    // startup can signal it. AutoReset keeps a request until the UI is ready.
    private readonly EventWaitHandle _activation = new(
        false, EventResetMode.AutoReset, name + ".Activate");
    private readonly MemoryMappedFile _owner = MemoryMappedFile.CreateOrOpen(
        name + ".ProcessId", sizeof(int));
    private readonly Mutex _mutex = new(false, name);
    private bool _ownsMutex;

    internal WaitHandle ActivationRequest => _activation;

    internal bool TryAcquireOrActivate()
    {
        using var view = _owner.CreateViewAccessor(0, sizeof(int));
        try
        {
            _ownsMutex = _mutex.WaitOne(0);
        }
        catch (AbandonedMutexException)
        {
            // WaitOne granted ownership after the previous process crashed.
            _ownsMutex = true;
        }

        if (_ownsMutex)
        {
            view.Write(0, Environment.ProcessId);
            return true;
        }

        // The owner may still be publishing its PID. Delegate only to that
        // process, and signal it even if Windows declines foreground access.
        var processId = 0;
        if (SpinWait.SpinUntil(
                () => (processId = view.ReadInt32(0)) > 0,
                TimeSpan.FromSeconds(1)))
        {
            AllowSetForegroundWindow(processId);
        }

        _activation.Set();
        return false;
    }

    public void Dispose()
    {
        if (_ownsMutex)
        {
            _mutex.ReleaseMutex();
            _ownsMutex = false;
        }

        _mutex.Dispose();
        _owner.Dispose();
        _activation.Dispose();
    }

    [DllImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool AllowSetForegroundWindow(int processId);
}

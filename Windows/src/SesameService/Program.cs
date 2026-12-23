using System.ServiceProcess;
using SesameEngine;

namespace SesameService;

/// <summary>
/// Mode A Session-0 Windows Service hosting SesameCoordinatorEngine + BLE GATT Server +
/// Secure Credential Provider Pipe Bridge + UI Control Pipe Server.
/// Handles native Windows SCM session lock/unlock and laptop power/wake events directly.
/// </summary>
public sealed class SesameWindowsService : ServiceBase
{
    public const string ServiceNameConst = "OpenSesameProximityService";

    private SesameCoordinatorEngine? _engine;
    private UiNamedPipeServer? _uiPipe;

    public SesameWindowsService()
    {
        ServiceName = ServiceNameConst;
        CanHandleSessionChangeEvent = true;
        CanHandlePowerEvent = true;
        CanStop = true;
        CanShutdown = true;
    }

    protected override void OnStart(string[] args)
    {
        _engine = new SesameCoordinatorEngine(runningInSystemService: true);
        _uiPipe = new UiNamedPipeServer(_engine);
        _uiPipe.Start();
        _ = _engine.StartAsync();
    }

    protected override void OnStop()
    {
        _uiPipe?.Dispose();
        _engine?.Dispose();
    }

    protected override void OnShutdown()
    {
        OnStop();
    }

    protected override void OnSessionChange(SessionChangeDescription changeDescription)
    {
        switch (changeDescription.Reason)
        {
            case SessionChangeReason.SessionLock:
                _engine?.NotifySessionLocked();
                break;
            case SessionChangeReason.SessionUnlock:
            case SessionChangeReason.SessionLogon:
                _engine?.NotifySessionUnlocked();
                break;
        }
    }

    protected override bool OnPowerEvent(PowerBroadcastStatus powerStatus)
    {
        switch (powerStatus)
        {
            case PowerBroadcastStatus.ResumeAutomatic:
            case PowerBroadcastStatus.ResumeSuspend:
                _engine?.NotifySystemWake();
                break;
        }
        return true;
    }

    public static async Task Main(string[] args)
    {
        if (args.Contains("--console", StringComparer.OrdinalIgnoreCase))
        {
            Console.WriteLine("Running OpenSesame Service in foreground console mode. Press Ctrl+C to exit.");
            using var engine = new SesameCoordinatorEngine(runningInSystemService: true);
            using var uiPipe = new UiNamedPipeServer(engine);
            uiPipe.Start();
            await engine.StartAsync();
            var tcs = new TaskCompletionSource();
            Console.CancelKeyPress += (_, e) => { e.Cancel = true; tcs.TrySetResult(); };
            await tcs.Task;
            return;
        }

        Run(new SesameWindowsService());
    }
}

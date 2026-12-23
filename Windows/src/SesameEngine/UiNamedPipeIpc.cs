using System.IO.Pipes;
using System.Security.AccessControl;
using System.Security.Principal;
using System.Text;
using System.Text.Json;
using SesameCore;

namespace SesameEngine;

/// <summary>
/// Local Named Pipe server allowing SesameApp (WPF UI) to inspect status and control SesameService (Session 0).
/// Blocks all network callers (NetworkSid denied).
/// </summary>
public sealed class UiNamedPipeServer : IDisposable
{
    private readonly SesameCoordinatorEngine _engine;
    private readonly CancellationTokenSource _cts = new();
    private Task? _loopTask;

    public UiNamedPipeServer(SesameCoordinatorEngine engine)
    {
        _engine = engine;
    }

    public void Start()
    {
        _loopTask ??= Task.Run(() => ServeLoopAsync(_cts.Token));
    }

    private async Task ServeLoopAsync(CancellationToken ct)
    {
        while (!ct.IsCancellationRequested)
        {
            NamedPipeServerStream? server = null;
            try
            {
                var security = new PipeSecurity();
                security.AddAccessRule(new PipeAccessRule(
                    new SecurityIdentifier(WellKnownSidType.LocalSystemSid, null),
                    PipeAccessRights.FullControl,
                    AccessControlType.Allow));
                security.AddAccessRule(new PipeAccessRule(
                    new SecurityIdentifier(WellKnownSidType.AuthenticatedUserSid, null),
                    PipeAccessRights.ReadWrite,
                    AccessControlType.Allow));
                security.AddAccessRule(new PipeAccessRule(
                    new SecurityIdentifier(WellKnownSidType.NetworkSid, null),
                    PipeAccessRights.FullControl,
                    AccessControlType.Deny));

                server = NamedPipeServerStreamAcl.Create(
                    SesamePipeNames.UiControlPipe,
                    PipeDirection.InOut,
                    NamedPipeServerStream.MaxAllowedServerInstances,
                    PipeTransmissionMode.Byte,
                    PipeOptions.Asynchronous,
                    16384,
                    65536,
                    security);

                await server.WaitForConnectionAsync(ct);
                var clientPipe = server;
                server = null;
                _ = Task.Run(() => HandleClientAsync(clientPipe, ct), ct);
            }
            catch (OperationCanceledException)
            {
                break;
            }
            catch
            {
                server?.Dispose();
                await Task.Delay(300, ct).ContinueWith(_ => { });
            }
        }
    }

    private async Task HandleClientAsync(NamedPipeServerStream pipe, CancellationToken ct)
    {
        using (pipe)
        using (var reader = new StreamReader(pipe, Encoding.UTF8, leaveOpen: true))
        using (var writer = new StreamWriter(pipe, new UTF8Encoding(false), leaveOpen: true) { AutoFlush = true })
        {
            try
            {
                var line = await reader.ReadLineAsync(ct);
                if (string.IsNullOrWhiteSpace(line)) return;

                var request = JsonSerializer.Deserialize<PipeCommandRequest>(line);
                if (request is null) return;

                var response = await _engine.HandleCommandAsync(request);
                var responseJson = JsonSerializer.Serialize(response);
                await writer.WriteLineAsync(responseJson);
            }
            catch { }
        }
    }

    public void Dispose()
    {
        _cts.Cancel();
        _cts.Dispose();
    }
}

/// <summary>
/// Thin Named Pipe client used by SesameApp when SesameService is installed and running (Mode A).
/// </summary>
public static class UiNamedPipeClient
{
    public static async Task<PipeCommandResponse?> SendAsync(PipeCommandRequest request, int timeoutMs = 1500)
    {
        try
        {
            using var pipe = new NamedPipeClientStream(".", SesamePipeNames.UiControlPipe, PipeDirection.InOut, PipeOptions.Asynchronous);
            await pipe.ConnectAsync(timeoutMs);

            using var writer = new StreamWriter(pipe, new UTF8Encoding(false), leaveOpen: true) { AutoFlush = true };
            using var reader = new StreamReader(pipe, Encoding.UTF8, leaveOpen: true);

            await writer.WriteLineAsync(JsonSerializer.Serialize(request));
            var respLine = await reader.ReadLineAsync();
            if (string.IsNullOrWhiteSpace(respLine)) return null;
            return JsonSerializer.Deserialize<PipeCommandResponse>(respLine);
        }
        catch
        {
            return null;
        }
    }
}

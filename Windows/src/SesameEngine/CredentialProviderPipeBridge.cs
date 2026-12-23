using System.IO.Pipes;
using System.Security.AccessControl;
using System.Security.Principal;
using System.Text;
using System.Text.Encodings.Web;
using System.Text.Json;
using SesameCore;

namespace SesameEngine;

/// <summary>
/// Secure ACL-locked Named Pipe server communicating strictly between SesameService (LocalSystem)
/// and SesameCredProvider.dll running inside Windows LogonUI.exe (LocalSystem).
/// Rejects all non-SYSTEM/non-Admin callers and network connections.
/// </summary>
public sealed class CredentialProviderPipeBridge : IDisposable
{
    private readonly CancellationTokenSource _cts = new();
    private readonly SemaphoreSlim _sendLock = new(1, 1);
    private NamedPipeServerStream? _activeClient;
    private Task? _acceptLoop;

    public bool IsCredProviderConnected => _activeClient is { IsConnected: true };

    public void Start()
    {
        if (_acceptLoop is not null) return;
        _acceptLoop = Task.Run(() => AcceptLoopAsync(_cts.Token));
    }

    private async Task AcceptLoopAsync(CancellationToken ct)
    {
        while (!ct.IsCancellationRequested)
        {
            NamedPipeServerStream? pipe = null;
            try
            {
                var security = new PipeSecurity();
                security.AddAccessRule(new PipeAccessRule(
                    new SecurityIdentifier(WellKnownSidType.LocalSystemSid, null),
                    PipeAccessRights.FullControl,
                    AccessControlType.Allow));
                security.AddAccessRule(new PipeAccessRule(
                    new SecurityIdentifier(WellKnownSidType.BuiltinAdministratorsSid, null),
                    PipeAccessRights.FullControl,
                    AccessControlType.Allow));
                security.AddAccessRule(new PipeAccessRule(
                    new SecurityIdentifier(WellKnownSidType.NetworkSid, null),
                    PipeAccessRights.FullControl,
                    AccessControlType.Deny));

                pipe = NamedPipeServerStreamAcl.Create(
                    SesamePipeNames.CredProviderUnlockPipe,
                    PipeDirection.InOut,
                    1,
                    PipeTransmissionMode.Byte,
                    PipeOptions.Asynchronous,
                    4096,
                    4096,
                    security);

                await pipe.WaitForConnectionAsync(ct);

                var old = Interlocked.Exchange(ref _activeClient, pipe);
                old?.Dispose();

                // Hold until LogonUI disconnects (e.g. after unlock completes)
                var readBuf = new byte[64];
                while (pipe.IsConnected && !ct.IsCancellationRequested)
                {
                    int n = await pipe.ReadAsync(readBuf, ct);
                    if (n == 0) break;
                }
            }
            catch (OperationCanceledException)
            {
                break;
            }
            catch
            {
                await Task.Delay(500, ct).ContinueWith(_ => { });
            }
            finally
            {
                if (ReferenceEquals(_activeClient, pipe))
                {
                    Interlocked.CompareExchange(ref _activeClient, null, pipe);
                }
                pipe?.Dispose();
            }
        }
    }

    /// <summary>
    /// Dispatches a one-shot unlock credential to LogonUI's SesameCredProvider.dll over the SYSTEM-only pipe.
    /// </summary>
    public async Task<bool> TryDispatchUnlockAsync(StoredWindowsCredential credential, CancellationToken ct = default)
    {
        await _sendLock.WaitAsync(ct);
        try
        {
            var pipe = _activeClient;
            if (pipe is null || !pipe.IsConnected)
                return false;

            var jsonOptions = new JsonSerializerOptions
            {
                Encoder = JavaScriptEncoder.UnsafeRelaxedJsonEscaping
            };
            var payload = JsonSerializer.Serialize(new
            {
                cmd = "UNLOCK",
                domain = credential.Domain,
                username = credential.Username,
                password = credential.Password
            }, jsonOptions) + "\n";

            var bytes = Encoding.UTF8.GetBytes(payload);
            try
            {
                await pipe.WriteAsync(bytes, ct);
                await pipe.FlushAsync(ct);
                return true;
            }
            finally
            {
                Array.Clear(bytes, 0, bytes.Length);
            }
        }
        catch
        {
            return false;
        }
        finally
        {
            _sendLock.Release();
        }
    }

    public void Dispose()
    {
        _cts.Cancel();
        _activeClient?.Dispose();
        _sendLock.Dispose();
        _cts.Dispose();
    }
}

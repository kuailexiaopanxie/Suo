using System.IO.Pipes;
using System.Security.AccessControl;
using System.Security.Principal;
using System.Text;
using System.Text.Encodings.Web;
using System.Text.Json;
using SesameCore;

namespace SesameEngine;

public sealed record CredProviderTelemetryEvent(
    string EventType,
    int? Cpus,
    string? Domain,
    string? User,
    bool? HasSid,
    string? NtStatusHex,
    string? SubStatusHex,
    DateTimeOffset ReceivedAt);

/// <summary>
/// Secure ACL-locked multi-instance Named Pipe server communicating strictly between SesameService (LocalSystem)
/// and SesameCredProvider.dll running inside Windows LogonUI.exe (LocalSystem).
/// Supports concurrent LogonUI provider instances, waits for LogonUI connection after display wake,
/// and receives bidirectional status + NTSTATUS telemetry back from LogonUI.
/// </summary>
public sealed class CredentialProviderPipeBridge : IDisposable
{
    private sealed class ClientSlot : IDisposable
    {
        public NamedPipeServerStream Pipe { get; }
        public SemaphoreSlim WriteLock { get; } = new(1, 1);
        public DateTimeOffset ConnectedAt { get; } = DateTimeOffset.UtcNow;

        public ClientSlot(NamedPipeServerStream pipe) => Pipe = pipe;

        public void Dispose()
        {
            try { Pipe.Dispose(); } catch { }
            try { WriteLock.Dispose(); } catch { }
        }
    }

    private readonly CancellationTokenSource _cts = new();
    private readonly object _clientsGate = new();
    private readonly List<ClientSlot> _clients = new();
    private readonly SemaphoreSlim _dispatchLock = new(1, 1);
    private Task? _acceptLoop;

    private string? _lastProviderStatus;
    private CredProviderTelemetryEvent? _lastResultEvent;
    private long _resultSequence;

    public bool IsCredProviderConnected
    {
        get
        {
            lock (_clientsGate)
            {
                return _clients.Any(c => c.Pipe.IsConnected);
            }
        }
    }

    public int ConnectedClientCount
    {
        get
        {
            lock (_clientsGate)
            {
                return _clients.Count(c => c.Pipe.IsConnected);
            }
        }
    }

    public string? LastProviderStatus
    {
        get { lock (_clientsGate) return _lastProviderStatus; }
    }

    public event Action<CredProviderTelemetryEvent>? ProviderEventReceived;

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
                    NamedPipeServerStream.MaxAllowedServerInstances,
                    PipeTransmissionMode.Byte,
                    PipeOptions.Asynchronous,
                    4096,
                    4096,
                    security);

                await pipe.WaitForConnectionAsync(ct);

                var slot = new ClientSlot(pipe);
                pipe = null; // ownership transferred to MonitorClientPipeAsync
                lock (_clientsGate)
                {
                    _clients.Add(slot);
                }

                // Immediately accept subsequent LogonUI instances without blocking on this client!
                _ = Task.Run(() => MonitorClientPipeAsync(slot, ct), ct);
            }
            catch (OperationCanceledException)
            {
                pipe?.Dispose();
                break;
            }
            catch
            {
                pipe?.Dispose();
                await Task.Delay(300, ct).ContinueWith(_ => { });
            }
        }
    }

    private async Task MonitorClientPipeAsync(ClientSlot slot, CancellationToken ct)
    {
        try
        {
            using var reader = new StreamReader(slot.Pipe, Encoding.UTF8, detectEncodingFromByteOrderMarks: false, bufferSize: 1024, leaveOpen: true);
            while (slot.Pipe.IsConnected && !ct.IsCancellationRequested)
            {
                string? line = await reader.ReadLineAsync(ct);
                if (line is null) break;
                if (!string.IsNullOrWhiteSpace(line))
                {
                    HandleIncomingTelemetryLine(line);
                }
            }
        }
        catch
        {
            // Pipe disconnected when LogonUI exits after unlock
        }
        finally
        {
            lock (_clientsGate)
            {
                _clients.Remove(slot);
            }
            slot.Dispose();
        }
    }

    private void HandleIncomingTelemetryLine(string line)
    {
        try
        {
            using var doc = JsonDocument.Parse(line);
            var root = doc.RootElement;
            string evt = root.TryGetProperty("evt", out var e) ? (e.GetString() ?? "") : "";
            if (string.IsNullOrEmpty(evt)) return;

            int? cpus = root.TryGetProperty("cpus", out var c) && c.TryGetInt32(out int ci) ? ci : null;
            string? domain = root.TryGetProperty("domain", out var d) ? d.GetString() : null;
            string? user = root.TryGetProperty("user", out var u) ? u.GetString() : null;
            bool? hasSid = root.TryGetProperty("hasSid", out var s) && s.ValueKind is JsonValueKind.True or JsonValueKind.False
                ? s.GetBoolean()
                : null;
            string? ntStatus = root.TryGetProperty("ntStatus", out var ns) ? ns.GetString() : null;
            string? subStatus = root.TryGetProperty("subStatus", out var ss) ? ss.GetString() : null;

            var telemetry = new CredProviderTelemetryEvent(
                evt, cpus, domain, user, hasSid, ntStatus, subStatus, DateTimeOffset.UtcNow);

            lock (_clientsGate)
            {
                _lastProviderStatus = evt switch
                {
                    "READY" => $"LogonUI已连接 (cpus={cpus})",
                    "ARMED" => $"已装填凭据 ({domain}\\{user}, sid={hasSid})",
                    "SERIALIZED" => $"已提交系统验证 ({domain}\\{user})",
                    "RESULT" => $"系统返回 {ntStatus} / {subStatus}",
                    _ => evt
                };

                if (evt == "RESULT")
                {
                    _lastResultEvent = telemetry;
                    Interlocked.Increment(ref _resultSequence);
                }
            }

            ProviderEventReceived?.Invoke(telemetry);
        }
        catch
        {
            // Ignore malformed diagnostic line
        }
    }

    public long CaptureResultSequence() => Interlocked.Read(ref _resultSequence);

    public CredProviderTelemetryEvent? TryGetResultSince(long previousSequence)
    {
        if (Interlocked.Read(ref _resultSequence) <= previousSequence) return null;
        lock (_clientsGate) return _lastResultEvent;
    }

    /// <summary>
    /// Waits briefly for LogonUI's SesameCredProvider.dll to connect after display wake,
    /// then dispatches a one-shot unlock credential over the SYSTEM-only pipe.
    /// </summary>
    public async Task<bool> TryDispatchUnlockAsync(
        StoredWindowsCredential credential,
        int waitForClientTimeoutMs = 4000,
        CancellationToken ct = default)
    {
        await _dispatchLock.WaitAsync(ct);
        try
        {
            var deadline = DateTimeOffset.UtcNow.AddMilliseconds(Math.Max(200, waitForClientTimeoutMs));
            List<ClientSlot> targets;

            while (true)
            {
                lock (_clientsGate)
                {
                    targets = _clients
                        .Where(c => c.Pipe.IsConnected)
                        .OrderByDescending(c => c.ConnectedAt)
                        .ToList();
                }

                if (targets.Count > 0 || DateTimeOffset.UtcNow >= deadline)
                    break;

                await Task.Delay(100, ct);
            }

            if (targets.Count == 0)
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
            bool anySent = false;
            try
            {
                foreach (var slot in targets)
                {
                    try
                    {
                        await slot.WriteLock.WaitAsync(ct);
                        try
                        {
                            if (!slot.Pipe.IsConnected) continue;
                            await slot.Pipe.WriteAsync(bytes, ct);
                            await slot.Pipe.FlushAsync(ct);
                            anySent = true;
                        }
                        finally
                        {
                            slot.WriteLock.Release();
                        }
                    }
                    catch
                    {
                        // Stale LogonUI instance disconnected; continue to remaining live slots
                    }
                }
                return anySent;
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
            _dispatchLock.Release();
        }
    }

    public void Dispose()
    {
        _cts.Cancel();
        List<ClientSlot> snapshot;
        lock (_clientsGate)
        {
            snapshot = _clients.ToList();
            _clients.Clear();
        }
        foreach (var s in snapshot) s.Dispose();
        _dispatchLock.Dispose();
        _cts.Dispose();
    }
}

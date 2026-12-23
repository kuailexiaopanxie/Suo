using System.Buffers.Binary;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace SesameCore;

/// <summary>
/// Shared BLE GATT UUIDs and wire-compatible HMAC-SHA256 Challenge-Response protocol
/// matching macOS SuoCore and iOS SuoCompanion byte-for-byte.
/// </summary>
public static class SuoGattConstants
{
    public const string ServiceUuidString = "53554F4B-0001-4000-8000-00805F9B34FB";
    public const string ChallengeCharUuidString = "53554F4B-0002-4000-8000-00805F9B34FB";
    public const string ResponseCharUuidString = "53554F4B-0003-4000-8000-00805F9B34FB";
    public const string StatusCharUuidString = "53554F4B-0004-4000-8000-00805F9B34FB";

    public static readonly Guid ServiceUuid = Guid.Parse(ServiceUuidString);
    public static readonly Guid ChallengeCharUuid = Guid.Parse(ChallengeCharUuidString);
    public static readonly Guid ResponseCharUuid = Guid.Parse(ResponseCharUuidString);
    public static readonly Guid StatusCharUuid = Guid.Parse(StatusCharUuidString);

    public const byte ProtocolVersion = 1;
}

public sealed record QrPairingPayload
{
    [JsonPropertyName("v")]
    public int Version { get; init; } = SuoGattConstants.ProtocolVersion;

    [JsonPropertyName("macId")]
    public string MacId { get; init; } = "";

    [JsonPropertyName("macName")]
    public string MacName { get; init; } = "";

    [JsonPropertyName("serviceUUID")]
    public string ServiceUuid { get; init; } = SuoGattConstants.ServiceUuidString;

    [JsonPropertyName("secretBase64")]
    public string SecretBase64 { get; init; } = "";

    [JsonPropertyName("expiresAt")]
    public double ExpiresAt { get; init; }

    public QrPairingPayload() { }

    public QrPairingPayload(
        string macId,
        string macName,
        byte[] secret,
        string serviceUuid = SuoGattConstants.ServiceUuidString,
        double validForSeconds = 180.0,
        DateTimeOffset? now = null)
    {
        var baseTime = now ?? DateTimeOffset.UtcNow;
        Version = SuoGattConstants.ProtocolVersion;
        MacId = macId;
        MacName = macName;
        ServiceUuid = serviceUuid;
        SecretBase64 = Convert.ToBase64String(secret);
        ExpiresAt = baseTime.AddSeconds(validForSeconds).ToUnixTimeMilliseconds() / 1000.0;
    }

    [JsonIgnore]
    public byte[]? SecretBytes
    {
        get
        {
            try
            {
                var raw = Convert.FromBase64String(SecretBase64);
                return raw.Length == 32 ? raw : null;
            }
            catch
            {
                return null;
            }
        }
    }

    public bool IsExpired(DateTimeOffset? now = null)
    {
        var current = (now ?? DateTimeOffset.UtcNow).ToUnixTimeMilliseconds() / 1000.0;
        return current > ExpiresAt;
    }

    public string EncodeQrString()
    {
        return JsonSerializer.Serialize(this);
    }

    public static QrPairingPayload? Decode(string qrText)
    {
        try
        {
            var payload = JsonSerializer.Deserialize<QrPairingPayload>(qrText);
            if (payload is null) return null;
            if (payload.Version != SuoGattConstants.ProtocolVersion) return null;
            if (payload.SecretBytes is null) return null;
            return payload;
        }
        catch
        {
            return null;
        }
    }
}

[Flags]
public enum ChallengeFlags : byte
{
    None = 0,
    ScreenLocked = 1 << 0,
    HighFrequencyMode = 1 << 1,
    PairingHandshake = 1 << 2
}

/// <summary>
/// 22-byte binary challenge pushed by Windows GATT Server over BLE Notify.
/// </summary>
public sealed class ChallengePacket : IEquatable<ChallengePacket>
{
    public const int ByteLength = 22;

    public byte Version { get; }
    public ChallengeFlags Flags { get; }
    public uint Sequence { get; }
    public byte[] Nonce { get; }

    public ChallengePacket(ChallengeFlags flags, uint sequence, byte[]? nonce = null)
    {
        Version = SuoGattConstants.ProtocolVersion;
        Flags = flags;
        Sequence = sequence;
        Nonce = nonce is { Length: 16 } ? (byte[])nonce.Clone() : SuoCryptoAuth.RandomBytes(16);
    }

    public byte[] Encode()
    {
        var buf = new byte[ByteLength];
        buf[0] = Version;
        buf[1] = (byte)Flags;
        BinaryPrimitives.WriteUInt32BigEndian(buf.AsSpan(2, 4), Sequence);
        Buffer.BlockCopy(Nonce, 0, buf, 6, 16);
        return buf;
    }

    public static ChallengePacket? Decode(ReadOnlySpan<byte> data)
    {
        if (data.Length != ByteLength) return null;
        if (data[0] != SuoGattConstants.ProtocolVersion) return null;
        var flags = (ChallengeFlags)data[1];
        var seq = BinaryPrimitives.ReadUInt32BigEndian(data.Slice(2, 4));
        var nonce = data.Slice(6, 16).ToArray();
        return new ChallengePacket(flags, seq, nonce);
    }

    public bool Equals(ChallengePacket? other)
    {
        if (other is null) return false;
        return Version == other.Version
            && Flags == other.Flags
            && Sequence == other.Sequence
            && Nonce.AsSpan().SequenceEqual(other.Nonce);
    }

    public override bool Equals(object? obj) => Equals(obj as ChallengePacket);

    public override int GetHashCode() => HashCode.Combine(Version, Flags, Sequence);
}

[Flags]
public enum ResponseFlags : byte
{
    None = 0,
    Heartbeat = 1 << 0,
    FaceIdUnlockApproved = 1 << 1,
    RemoteLockRequested = 1 << 2,
    PairingConfirm = 1 << 3
}

public sealed record VerifiedResponse(
    ResponseFlags Flags,
    int Rssi,
    uint Sequence,
    byte[] Nonce,
    string PhoneName);

public enum ResponseVerificationFailure
{
    MalformedPacket,
    UnsupportedVersion,
    InvalidSignature,
    ChallengeMismatchOrReplayed
}

public static class ResponseVerificationFailureExtensions
{
    public static string TechnicalDescription(this ResponseVerificationFailure failure) => failure switch
    {
        ResponseVerificationFailure.MalformedPacket => "响应报文长度或密钥格式无效",
        ResponseVerificationFailure.UnsupportedVersion => "协议版本不匹配",
        ResponseVerificationFailure.InvalidSignature => "HMAC-SHA256 签名校验失败（双端密钥不一致）",
        ResponseVerificationFailure.ChallengeMismatchOrReplayed => "Challenge 序号已过期或重复（防重放拦截）",
        _ => "未知校验异常"
    };
}

public sealed record ResponseVerificationResult(
    VerifiedResponse? Verified,
    ResponseVerificationFailure? Failure)
{
    public bool IsSuccess => Verified is not null;
    public static ResponseVerificationResult Ok(VerifiedResponse response) => new(response, null);
    public static ResponseVerificationResult Fail(ResponseVerificationFailure failure) => new(null, failure);
}

/// <summary>
/// Constant-time HMAC-SHA256 signer and anti-replay verifier matching Swift CryptoKit implementation byte-for-byte.
/// </summary>
public static class SuoCryptoAuth
{
    public static byte[] RandomBytes(int count)
    {
        var bytes = new byte[count];
        RandomNumberGenerator.Fill(bytes);
        return bytes;
    }

    public static byte[] GenerateSharedSecret() => RandomBytes(32);

    public static byte[] SignResponse(
        ChallengePacket challenge,
        int rssi,
        ResponseFlags flags,
        string phoneName,
        string macId,
        byte[] secret)
    {
        var clampedRssi = (sbyte)Math.Clamp(rssi, -120, 20);
        var nameBytes = Encoding.UTF8.GetBytes(phoneName ?? "");
        if (nameBytes.Length > 32)
        {
            nameBytes = nameBytes[..32];
        }

        var bodyLen = 24 + nameBytes.Length;
        var body = new byte[bodyLen];
        body[0] = SuoGattConstants.ProtocolVersion;
        body[1] = (byte)flags;
        body[2] = unchecked((byte)clampedRssi);
        BinaryPrimitives.WriteUInt32BigEndian(body.AsSpan(3, 4), challenge.Sequence);
        Buffer.BlockCopy(challenge.Nonce, 0, body, 7, 16);
        body[23] = (byte)nameBytes.Length;
        Buffer.BlockCopy(nameBytes, 0, body, 24, nameBytes.Length);

        var macIdBytes = Encoding.UTF8.GetBytes(macId);
        var macInput = new byte[bodyLen + macIdBytes.Length];
        Buffer.BlockCopy(body, 0, macInput, 0, bodyLen);
        Buffer.BlockCopy(macIdBytes, 0, macInput, bodyLen, macIdBytes.Length);

        var tag = HMACSHA256.HashData(secret, macInput);

        var packet = new byte[bodyLen + 32];
        Buffer.BlockCopy(body, 0, packet, 0, bodyLen);
        Buffer.BlockCopy(tag, 0, packet, bodyLen, 32);
        return packet;
    }

    public static VerifiedResponse? VerifyResponse(
        ReadOnlySpan<byte> packet,
        IReadOnlyList<ChallengePacket> validChallenges,
        string macId,
        byte[] secret)
    {
        var res = VerifyResponseDetailed(packet, validChallenges, macId, secret);
        return res.Verified;
    }

    public static ResponseVerificationResult VerifyResponseDetailed(
        ReadOnlySpan<byte> packet,
        IReadOnlyList<ChallengePacket> validChallenges,
        string macId,
        byte[] secret)
    {
        if (packet.Length < 56 || secret.Length != 32)
            return ResponseVerificationResult.Fail(ResponseVerificationFailure.MalformedPacket);

        if (packet[0] != SuoGattConstants.ProtocolVersion)
            return ResponseVerificationResult.Fail(ResponseVerificationFailure.UnsupportedVersion);

        int nameLen = packet[23];
        int bodyEnd = 24 + nameLen;
        if (packet.Length != bodyEnd + 32)
            return ResponseVerificationResult.Fail(ResponseVerificationFailure.MalformedPacket);

        var body = packet.Slice(0, bodyEnd);
        var receivedTag = packet.Slice(bodyEnd, 32);

        var macIdBytes = Encoding.UTF8.GetBytes(macId);
        var macInput = new byte[bodyEnd + macIdBytes.Length];
        body.CopyTo(macInput.AsSpan(0, bodyEnd));
        Buffer.BlockCopy(macIdBytes, 0, macInput, bodyEnd, macIdBytes.Length);

        var expectedTag = HMACSHA256.HashData(secret, macInput);
        if (!CryptographicOperations.FixedTimeEquals(receivedTag, expectedTag))
            return ResponseVerificationResult.Fail(ResponseVerificationFailure.InvalidSignature);

        var seq = BinaryPrimitives.ReadUInt32BigEndian(packet.Slice(3, 4));
        var nonce = packet.Slice(7, 16).ToArray();

        bool challengeMatched = false;
        for (int i = 0; i < validChallenges.Count; i++)
        {
            var c = validChallenges[i];
            if (c.Sequence == seq && c.Nonce.AsSpan().SequenceEqual(nonce))
            {
                challengeMatched = true;
                break;
            }
        }
        if (!challengeMatched)
            return ResponseVerificationResult.Fail(ResponseVerificationFailure.ChallengeMismatchOrReplayed);

        var flags = (ResponseFlags)packet[1];
        var rssi = (int)unchecked((sbyte)packet[2]);
        var phoneName = Encoding.UTF8.GetString(packet.Slice(24, nameLen));

        return ResponseVerificationResult.Ok(new VerifiedResponse(flags, rssi, seq, nonce, phoneName));
    }
}

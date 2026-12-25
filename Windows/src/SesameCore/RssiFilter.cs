namespace SesameCore;

/// <summary>
/// Maneuver-adaptive 3-point time-pruned median + 1D Kalman RSSI filter matching Swift SuoCore.RSSIFilter.
/// </summary>
public sealed class RssiFilter
{
    private readonly record struct TimedSample(DateTimeOffset Timestamp, double Value);

    private readonly int _medianWindowSize;
    private readonly double _windowMaxAgeSeconds;
    private readonly double _processNoiseQ;
    private readonly double _measurementNoiseR;
    private readonly int _maxSamplesHistory;

    private readonly List<TimedSample> _rawWindow = new();
    private readonly List<RssiSample> _samples = new();
    private double? _estimateX;
    private double _errorCovarianceP = 1.0;
    private double _lastInnovation = 0.0;

    public RssiFilter(
        int medianWindowSize = 3,
        double windowMaxAgeSeconds = 6.5,
        double processNoiseQ = 0.55,
        double measurementNoiseR = 2.8,
        int maxSamplesHistory = 60)
    {
        _medianWindowSize = Math.Max(1, medianWindowSize);
        _windowMaxAgeSeconds = Math.Max(0.5, windowMaxAgeSeconds);
        _processNoiseQ = processNoiseQ;
        _measurementNoiseR = measurementNoiseR;
        _maxSamplesHistory = maxSamplesHistory;
    }

    public double? CurrentFilteredRssi => _estimateX;
    public int WindowCapacity => _medianWindowSize;
    public double WindowMaxAgeSeconds => _windowMaxAgeSeconds;
    public int ActiveWindowCount => _rawWindow.Count;
    public IReadOnlyList<RssiSample> Samples => _samples.ToArray();

    public double? RecentSpreadDb
    {
        get
        {
            if (_samples.Count < 3) return null;
            int start = Math.Max(0, _samples.Count - 4);
            double minV = double.MaxValue, maxV = double.MinValue;
            for (int i = start; i < _samples.Count; i++)
            {
                double v = _samples[i].RawRssi;
                if (v < minV) minV = v;
                if (v > maxV) maxV = v;
            }
            return maxV - minV;
        }
    }

    public static bool IsValidRssi(int rssi, bool allowPositiveCloseRange = false)
    {
        if (rssi == 127 || rssi < -115) return false;
        return allowPositiveCloseRange ? rssi <= 20 : rssi < 0;
    }

    public double? Process(
        int rawRssi,
        bool allowPositiveCloseRange = false,
        DateTimeOffset? timestamp = null,
        DeviceMotionState motionState = DeviceMotionState.Unknown)
    {
        if (!IsValidRssi(rawRssi, allowPositiveCloseRange))
            return _estimateX;

        var now = timestamp ?? DateTimeOffset.UtcNow;
        int normalizedRaw = rawRssi >= 0 ? -25 : rawRssi;
        double value = normalizedRaw;

        double activeMaxAge = motionState switch
        {
            DeviceMotionState.Stationary => Math.Max(12.0, _windowMaxAgeSeconds),
            DeviceMotionState.Moving => Math.Min(2.2, _windowMaxAgeSeconds),
            _ => _windowMaxAgeSeconds
        };
        int activeMaxCount = motionState == DeviceMotionState.Stationary
            ? Math.Max(5, _medianWindowSize)
            : _medianWindowSize;

        _rawWindow.RemoveAll(s => (now - s.Timestamp).TotalSeconds > activeMaxAge);
        _rawWindow.Add(new TimedSample(now, value));
        if (_rawWindow.Count > activeMaxCount)
        {
            _rawWindow.RemoveRange(0, _rawWindow.Count - activeMaxCount);
        }

        double medianValue = ComputeMedian(_rawWindow.Select(s => s.Value).ToArray());

        double filtered;
        if (_estimateX is double prevX)
        {
            double innovation = medianValue - prevX;
            bool isConsistentTrend = (innovation * _lastInnovation > 0) && Math.Abs(innovation) >= 4.5;
            bool isConfirmedLargeStep = (_rawWindow.Count >= _medianWindowSize) && Math.Abs(innovation) >= 9.5;

            double effectiveQ;
            double effectiveR;
            switch (motionState)
            {
                case DeviceMotionState.Stationary:
                    effectiveQ = 0.08;
                    effectiveR = 6.0;
                    break;
                case DeviceMotionState.Moving:
                    effectiveQ = (isConfirmedLargeStep || isConsistentTrend) ? 8.5 : Math.Max(2.4, _processNoiseQ * 4.0);
                    effectiveR = 1.6;
                    break;
                default:
                    effectiveQ = (isConfirmedLargeStep || isConsistentTrend)
                        ? Math.Max(6.5, _processNoiseQ * 10.0)
                        : _processNoiseQ;
                    effectiveR = _measurementNoiseR;
                    break;
            }

            double predictedP = _errorCovarianceP + effectiveQ;
            double kalmanGain = predictedP / (predictedP + effectiveR);
            double updatedX = prevX + kalmanGain * innovation;

            _errorCovarianceP = (1.0 - kalmanGain) * predictedP;
            _estimateX = updatedX;
            _lastInnovation = innovation;
            filtered = updatedX;
        }
        else
        {
            _estimateX = medianValue;
            _errorCovarianceP = 1.0;
            _lastInnovation = 0.0;
            filtered = medianValue;
        }

        _samples.Add(new RssiSample(now, normalizedRaw, filtered));
        if (_samples.Count > _maxSamplesHistory)
        {
            _samples.RemoveRange(0, _samples.Count - _maxSamplesHistory);
        }

        return filtered;
    }

    public void Reset()
    {
        _rawWindow.Clear();
        _samples.Clear();
        _estimateX = null;
        _errorCovarianceP = 1.0;
        _lastInnovation = 0.0;
    }

    /// <summary>
    /// Smooth UI-only reference distance in meters anchored to the calibrated desk RSSI,
    /// optionally scaled by the user's real-world far calibration point to fit actual room & antenna path-loss slope.
    /// </summary>
    public static double ReferenceMeters(double rssi, double nearAnchor, double? farAnchor = null)
    {
        double rawDrop = nearAnchor - rssi;
        if (rawDrop <= 0)
            return Math.Max(0.2, 0.4 + rawDrop * 0.02);

        double roomScale = 1.0;
        if (farAnchor is double far)
        {
            double farSpan = Math.Clamp(nearAnchor - far, 10.0, 36.0);
            roomScale = farSpan / 18.0;
        }
        double drop = rawDrop / roomScale;

        (double Drop, double Meters)[] anchors =
        [
            (0.0, 0.4),
            (11.0, 1.0),
            (18.0, 3.0),
            (26.0, 5.0),
            (38.0, 9.0)
        ];

        for (int i = 0; i < anchors.Length - 1; i++)
        {
            var a = anchors[i];
            var b = anchors[i + 1];
            if (drop <= b.Drop)
            {
                double t = (drop - a.Drop) / (b.Drop - a.Drop);
                return a.Meters + t * (b.Meters - a.Meters);
            }
        }
        return Math.Min(15.0, 9.0 + (drop - 38.0) * 0.35);
    }

    public static string DescribeSignalTrend(
        IReadOnlyList<RssiSample> samples,
        double? currentRssi,
        double lockThreshold,
        double unlockThreshold)
    {
        if (currentRssi is not double rssi)
            return "暂未收到手机信号";

        if (samples.Count >= 3)
        {
            int start = Math.Max(0, samples.Count - 4);
            double minRaw = double.MaxValue, maxRaw = double.MinValue;
            for (int i = start; i < samples.Count; i++)
            {
                double v = samples[i].RawRssi;
                if (v < minRaw) minRaw = v;
                if (v > maxRaw) maxRaw = v;
            }
            if (maxRaw - minRaw >= 12.0)
                return "信号不稳定，正在观察";

            double delta = samples[^1].FilteredRssi - samples[start].FilteredRssi;
            if (rssi <= lockThreshold) return "手机可能正在远离";
            if (delta <= -4.5) return "信号正在减弱";
        }

        if (rssi <= lockThreshold) return "手机可能正在远离";
        if (rssi >= unlockThreshold) return "信号较强，手机距离较近";
        return "信号平稳，正在观察";
    }

    private static double ComputeMedian(double[] values)
    {
        Array.Sort(values);
        int mid = values.Length / 2;
        return (values.Length % 2 == 1) ? values[mid] : (values[mid - 1] + values[mid]) / 2.0;
    }
}

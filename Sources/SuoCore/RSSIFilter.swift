import Foundation

/// Low-latency maneuver-adaptive RSSI filter:
/// 1. Time-pruned 3-point median window eliminates single-packet multipath spikes without multi-second group delay;
/// 2. Adaptive 1D Kalman gain stays smooth while stationary (`K ~ 0.36`), and immediately boosts gain (`K ~ 0.76`)
///    when consecutive directional movement (walking away or approaching) is detected.
public final class RSSIFilter {
    private struct TimedSample {
        let timestamp: Date
        let value: Double
    }

    private let medianWindowSize: Int
    private let windowMaxAgeSeconds: TimeInterval
    private let processNoiseQ: Double
    private let measurementNoiseR: Double

    private var rawWindow: [TimedSample] = []
    private var estimateX: Double?
    private var errorCovarianceP: Double = 1.0
    private var lastInnovation: Double = 0.0

    public private(set) var samples: [RSSISample] = []
    private let maxSamplesHistory: Int

    public init(
        medianWindowSize: Int = 3,
        windowMaxAgeSeconds: TimeInterval = 6.5,
        processNoiseQ: Double = 0.55,
        measurementNoiseR: Double = 2.8,
        maxSamplesHistory: Int = 60
    ) {
        self.medianWindowSize = max(1, medianWindowSize)
        self.windowMaxAgeSeconds = max(0.5, windowMaxAgeSeconds)
        self.processNoiseQ = processNoiseQ
        self.measurementNoiseR = measurementNoiseR
        self.maxSamplesHistory = maxSamplesHistory
    }

    public var currentFilteredRSSI: Double? {
        estimateX
    }

    /// Read-only diagnostic metadata about the active median sampling window.
    public var windowCapacity: Int { medianWindowSize }
    public var windowMaxAge: TimeInterval { windowMaxAgeSeconds }
    public var activeWindowCount: Int { rawWindow.count }

    /// Peak-to-peak dB spread across the most recent valid samples (read-only stability metric).
    public var recentSpreadDB: Double? {
        let recent = samples.suffix(4).map { Double($0.rawRSSI) }
        guard recent.count >= 3, let minV = recent.min(), let maxV = recent.max() else { return nil }
        return maxV - minV
    }

    /// Aggregates a multi-channel RSSI burst (3-4 rapid reads across frequency-hopped BLE channels)
    /// using an asymmetric upper-envelope estimator that rejects deep destructive multipath nulls
    /// while also protecting against an isolated positive outlier.
    public static func aggregateBurst(_ samples: [Int], allowPositiveCloseRange: Bool = true) -> Int? {
        let valid = samples
            .filter { isValidRssiSample($0, allowPositiveCloseRange: allowPositiveCloseRange) }
            .sorted()
        guard !valid.isEmpty else { return nil }
        switch valid.count {
        case 1:
            return valid[0]
        case 2:
            return valid[1]
        case 3:
            if valid[2] - valid[1] > 8 {
                return valid[1]
            }
            return Int(floor(Double(valid[1] + valid[2]) / 2.0 + 0.5))
        default:
            // 2nd-highest (75th percentile): rejects up to 2 simultaneous deep-faded channels and 1 freak spike
            return valid[valid.count - 2]
        }
    }

    private static func isValidRssiSample(_ rssi: Int, allowPositiveCloseRange: Bool) -> Bool {
        isValidRSSI(rssi, allowPositiveCloseRange: allowPositiveCloseRange)
    }

    /// Smooth UI-only reference distance in meters anchored to the user's calibrated desk RSSI,
    /// optionally scaled by the user's real-world far calibration point to fit actual room & antenna path-loss slope.
    public static func referenceMeters(
        forRSSI rssi: Double,
        nearAnchor: Double,
        farAnchor: Double? = nil
    ) -> Double {
        let rawDrop = nearAnchor - rssi
        if rawDrop <= 0 {
            return max(0.2, (0.4 + rawDrop * 0.02))
        }
        let roomScale: Double
        if let farAnchor {
            let farSpan = max(10.0, min(36.0, nearAnchor - farAnchor))
            roomScale = farSpan / 18.0
        } else {
            roomScale = 1.0
        }
        let drop = rawDrop / roomScale
        let anchors: [(drop: Double, meters: Double)] = [
            (0.0, 0.4),
            (11.0, 1.0),
            (18.0, 3.0),
            (26.0, 5.0),
            (38.0, 9.0)
        ]
        for idx in 0..<(anchors.count - 1) {
            let a = anchors[idx]
            let b = anchors[idx + 1]
            if drop <= b.drop {
                let t = (drop - a.drop) / (b.drop - a.drop)
                return a.meters + t * (b.meters - a.meters)
            }
        }
        let extra = (drop - 38.0) * 0.35
        return min(15.0, 9.0 + extra)
    }

    /// Read-only plain-language signal stability & trend classification over recent filtered samples.
    public static func describeSignalTrend(
        samples: [RSSISample],
        currentRSSI: Double?,
        lockThreshold: Double,
        unlockThreshold: Double
    ) -> String {
        guard let rssi = currentRSSI else {
            return "暂未收到有效信号"
        }
        let recent = Array(samples.suffix(4))
        if recent.count >= 3 {
            let rawValues = recent.map { Double($0.rawRSSI) }
            if let minV = rawValues.min(), let maxV = rawValues.max(), (maxV - minV) >= 12.0 {
                return "信号不稳定，正在观察"
            }
            let delta = recent.last!.filteredRSSI - recent.first!.filteredRSSI
            if rssi <= lockThreshold {
                return "手机可能正在远离"
            }
            if delta <= -4.5 {
                return "信号正在减弱"
            }
        }
        if rssi <= lockThreshold {
            return "手机可能正在远离"
        }
        if rssi >= unlockThreshold {
            return "信号较强，手机距离较近"
        }
        return "信号平稳，正在观察"
    }

    public static func isValidRSSI(_ rssi: Int, allowPositiveCloseRange: Bool = false) -> Bool {
        guard rssi != 127 && rssi >= -115 else { return false }
        if allowPositiveCloseRange {
            return rssi <= 20
        }
        return rssi < 0
    }

    @discardableResult
    public func process(
        rawRSSI: Int,
        allowPositiveCloseRange: Bool = false,
        motionState: DeviceMotionState = .unknown,
        timestamp: Date = Date()
    ) -> Double? {
        guard Self.isValidRSSI(rawRSSI, allowPositiveCloseRange: allowPositiveCloseRange) else {
            return estimateX
        }

        let normalizedRaw = rawRSSI >= 0 ? -25 : rawRSSI
        let value = Double(normalizedRaw)

        // Motion-adaptive window sizing:
        // - stationary: wider 5-sample / 12s median window absorbs multipath & hand shadowing while motionless
        // - moving: tight 3-sample / 2.2s window flushes old desk samples immediately upon walking away
        // - unknown (legacy / paused IMU): balanced 3-sample / 6.5s window
        let activeMaxAge: TimeInterval
        let activeMaxCount: Int
        switch motionState {
        case .stationary:
            activeMaxAge = max(12.0, windowMaxAgeSeconds)
            activeMaxCount = max(5, medianWindowSize)
        case .moving:
            activeMaxAge = min(2.2, windowMaxAgeSeconds)
            activeMaxCount = medianWindowSize
        case .unknown:
            activeMaxAge = windowMaxAgeSeconds
            activeMaxCount = medianWindowSize
        }

        rawWindow.removeAll { timestamp.timeIntervalSince($0.timestamp) > activeMaxAge }
        rawWindow.append(TimedSample(timestamp: timestamp, value: value))
        if rawWindow.count > activeMaxCount {
            rawWindow.removeFirst(rawWindow.count - activeMaxCount)
        }

        let medianValue = Self.median(of: rawWindow.map(\.value))

        let filtered: Double
        if let prevX = estimateX {
            let innovation = medianValue - prevX
            let isConsistentTrend = (innovation * lastInnovation > 0) && abs(innovation) >= 4.5
            let isConfirmedLargeStep = (rawWindow.count >= medianWindowSize) && abs(innovation) >= 9.5

            let effectiveQ: Double
            let effectiveR: Double
            switch motionState {
            case .stationary:
                // Phone is physically motionless on desk: heavily damp RF fades without freezing convergence
                effectiveQ = 0.08
                effectiveR = 6.0
            case .moving:
                // Phone picked up / walking: aggressive responsiveness for instant lock & unlock
                effectiveQ = (isConfirmedLargeStep || isConsistentTrend) ? 8.5 : max(2.4, processNoiseQ * 4.0)
                effectiveR = 1.6
            case .unknown:
                effectiveQ = (isConfirmedLargeStep || isConsistentTrend)
                    ? max(6.5, processNoiseQ * 10.0)
                    : processNoiseQ
                effectiveR = measurementNoiseR
            }

            let predictedP = errorCovarianceP + effectiveQ
            let kalmanGain = predictedP / (predictedP + effectiveR)
            let updatedX = prevX + kalmanGain * innovation
            errorCovarianceP = (1.0 - kalmanGain) * predictedP
            estimateX = updatedX
            lastInnovation = innovation
            filtered = updatedX
        } else {
            estimateX = medianValue
            errorCovarianceP = 1.0
            lastInnovation = 0.0
            filtered = medianValue
        }

        samples.append(RSSISample(timestamp: timestamp, rawRSSI: normalizedRaw, filteredRSSI: filtered))
        if samples.count > maxSamplesHistory {
            samples.removeFirst(samples.count - maxSamplesHistory)
        }
        return filtered
    }

    public func reset() {
        rawWindow.removeAll()
        estimateX = nil
        errorCovarianceP = 1.0
        lastInnovation = 0.0
        samples.removeAll()
    }

    public static func estimateDistanceMeters(
        rssi: Double,
        rssiAtOneMeter: Double = -58.0,
        pathLossExponent: Double = 2.2
    ) -> Double {
        let safeN = max(1.5, min(4.0, pathLossExponent))
        let exponent = (rssiAtOneMeter - rssi) / (10.0 * safeN)
        let rawMeters = pow(10.0, exponent)
        return max(0.1, min(30.0, rawMeters))
    }

    public static func estimateRSSI(
        forDistanceMeters meters: Double,
        rssiAtOneMeter: Double = -58.0,
        pathLossExponent: Double = 2.2
    ) -> Double {
        let safeMeters = max(0.1, min(30.0, meters))
        let safeN = max(1.5, min(4.0, pathLossExponent))
        let rawRSSI = rssiAtOneMeter - 10.0 * safeN * log10(safeMeters)
        return max(-102.0, min(-30.0, rawRSSI))
    }

    private static func median(of values: [Double]) -> Double {
        let sorted = values.sorted()
        let mid = sorted.count / 2
        if sorted.count % 2 == 1 {
            return sorted[mid]
        } else {
            return (sorted[mid - 1] + sorted[mid]) / 2.0
        }
    }
}

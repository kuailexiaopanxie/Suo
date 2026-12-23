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
        windowMaxAgeSeconds: TimeInterval = 2.2,
        processNoiseQ: Double = 0.65,
        measurementNoiseR: Double = 2.6,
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

    /// Smooth UI-only reference distance in meters anchored to the user's calibrated desk RSSI,
    /// aligning seamlessly with the three distance presets (`near` ≈ 1.0 m, `medium` ≈ 3.0 m, `far` ≈ 5.0 m).
    public static func referenceMeters(forRSSI rssi: Double, nearAnchor: Double) -> Double {
        let drop = nearAnchor - rssi
        if drop <= 0 {
            return max(0.2, (0.4 + drop * 0.02))
        }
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
    public func process(rawRSSI: Int, allowPositiveCloseRange: Bool = false, timestamp: Date = Date()) -> Double? {
        guard Self.isValidRSSI(rawRSSI, allowPositiveCloseRange: allowPositiveCloseRange) else {
            return estimateX
        }

        let normalizedRaw = rawRSSI >= 0 ? -25 : rawRSSI
        let value = Double(normalizedRaw)

        // Drop stale samples older than windowMaxAgeSeconds so old desk readings never lag fresh movement
        rawWindow.removeAll { timestamp.timeIntervalSince($0.timestamp) > windowMaxAgeSeconds }
        rawWindow.append(TimedSample(timestamp: timestamp, value: value))
        if rawWindow.count > medianWindowSize {
            rawWindow.removeFirst(rawWindow.count - medianWindowSize)
        }

        let medianValue = Self.median(of: rawWindow.map(\.value))

        let filtered: Double
        if let prevX = estimateX {
            let innovation = medianValue - prevX
            let isConsistentTrend = (innovation * lastInnovation > 0) && abs(innovation) >= 5.0
            let isLargeStep = abs(innovation) >= 8.5

            // Boost process noise during active walking / approaching maneuver for sub-second response
            let effectiveQ: Double
            if isLargeStep || isConsistentTrend {
                effectiveQ = max(6.5, processNoiseQ * 10.0)
            } else {
                effectiveQ = processNoiseQ
            }

            let predictedP = errorCovarianceP + effectiveQ
            let kalmanGain = predictedP / (predictedP + measurementNoiseR)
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

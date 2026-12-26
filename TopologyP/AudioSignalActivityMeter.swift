import Darwin
import Foundation
import Synchronization

enum AudioSignalActivityClock {
    private static let secondsPerTick: Double = {
        var info = mach_timebase_info_data_t()
        guard mach_timebase_info(&info) == KERN_SUCCESS, info.denom > 0 else { return 1e-9 }
        return Double(info.numer) / Double(info.denom) / 1_000_000_000.0
    }()

    static func nowHostTicks() -> UInt64 {
        mach_continuous_time()
    }

    static func elapsedSeconds(from earlier: UInt64, to later: UInt64) -> TimeInterval {
        guard earlier > 0, later > earlier else { return 0 }
        return Double(later - earlier) * secondsPerTick
    }

    static func ticks(forSeconds seconds: TimeInterval) -> UInt64 {
        guard seconds.isFinite, seconds > 0, secondsPerTick > 0 else { return 0 }
        let scaled = (seconds / secondsPerTick).rounded(.up)
        guard scaled.isFinite, scaled >= 0 else { return 0 }
        if scaled >= Double(UInt64.max) {
            return UInt64.max
        }
        return UInt64(scaled)
    }
}

struct AudioSignalActivitySnapshot: Equatable, Sendable {
    static let silent = AudioSignalActivitySnapshot(latestPeak: 0, lastAudibleHostTicks: 0)

    let latestPeak: Float
    let lastAudibleHostTicks: UInt64

    func secondsSinceAudible(
        now: UInt64 = AudioSignalActivityClock.nowHostTicks()
    ) -> TimeInterval? {
        guard lastAudibleHostTicks > 0 else { return nil }
        return AudioSignalActivityClock.elapsedSeconds(from: lastAudibleHostTicks, to: now)
    }

    func wasAudible(
        within window: TimeInterval,
        now: UInt64 = AudioSignalActivityClock.nowHostTicks()
    ) -> Bool {
        guard let elapsed = secondsSinceAudible(now: now) else { return false }
        return elapsed <= window
    }

    func wasAudible(after referenceHostTicks: UInt64) -> Bool {
        lastAudibleHostTicks > referenceHostTicks
    }
}

/// Lock-free, allocation-free signal activity detector safe to call on Core
/// Audio realtime capture and render callbacks. Distinguishes live audio from
/// continuously rendered digital silence.
final class AudioSignalActivityMeter: Sendable {
    /// -80 dBFS: far above floating-point zero/dither, well below quiet music.
    static let defaultAudibleThreshold: Float = 1e-4

    private let audibleThreshold: Float
    private let latestPeakBits = Atomic<UInt32>(0)
    private let lastAudibleHostTicks = Atomic<UInt64>(0)

    init(audibleThreshold: Float = defaultAudibleThreshold) {
        self.audibleThreshold = (audibleThreshold.isFinite && audibleThreshold >= 0)
            ? audibleThreshold
            : Self.defaultAudibleThreshold
    }

    func recordStereoInterleaved(
        _ samples: UnsafePointer<Float>,
        frameCount: UInt32,
        hostTicks: UInt64 = AudioSignalActivityClock.nowHostTicks()
    ) {
        guard frameCount > 0 else { return }
        var peak: Float = 0
        let sampleCount = Int(frameCount) &* 2
        var index = 0
        while index < sampleCount {
            let value = samples[index]
            let magnitude = value < 0 ? -value : value
            if magnitude.isFinite && magnitude > peak {
                peak = magnitude
            }
            index &+= 1
        }
        latestPeakBits.store(peak.bitPattern, ordering: .relaxed)
        if peak >= audibleThreshold {
            lastAudibleHostTicks.store(hostTicks, ordering: .relaxed)
        }
    }

    func snapshot() -> AudioSignalActivitySnapshot {
        AudioSignalActivitySnapshot(
            latestPeak: Float(bitPattern: latestPeakBits.load(ordering: .relaxed)),
            lastAudibleHostTicks: lastAudibleHostTicks.load(ordering: .relaxed)
        )
    }
}

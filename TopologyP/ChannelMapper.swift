import Foundation

/// Prepared, deterministic PCM channel mapping for the topology-P boundary.
/// The map is selected during route preparation and used by the AudioConverter.
enum ChannelMapper {
    enum Failure: Error, Equatable {
        case unsupportedInputChannels(Int)
    }

    struct StereoMap: Equatable, Sendable {
        let leftSourceChannel: Int
        let rightSourceChannel: Int
    }

    /// Core Audio's standard interleaved ordering starts with front-left and
    /// front-right. Mono duplicates its sole channel; surround/LFE channels
    /// are intentionally not mixed into the primary stereo program path.
    static func preferredStereoMap(inputChannels: Int) throws -> StereoMap {
        switch inputChannels {
        case 1:
            return StereoMap(leftSourceChannel: 0, rightSourceChannel: 0)
        case 2...8:
            return StereoMap(leftSourceChannel: 0, rightSourceChannel: 1)
        default:
            throw Failure.unsupportedInputChannels(inputChannels)
        }
    }

}

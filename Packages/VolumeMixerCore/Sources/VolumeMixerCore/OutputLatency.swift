import CoreAudio
import Foundation

/// 실제 출력 장치가 보고하는 출력 지연. 값은 그 장치의 샘플레이트 기준 프레임이다.
struct OutputDeviceLatency: Equatable, Sendable {
    var deviceFrames: UInt32
    var safetyOffsetFrames: UInt32
    var streamFrames: UInt32
    var sampleRate: Double

    /// 초 단위 지연. 샘플레이트를 모르면 nil이다.
    var seconds: Double? {
        guard sampleRate > 0 else { return nil }
        return (Double(deviceFrames) + Double(safetyOffsetFrames) + Double(streamFrames)) / sampleRate
    }

    /// 장치의 출력 지연을 읽는다. 샘플레이트를 읽지 못하면 nil이다.
    static func read(_ device: AudioObjectID) -> OutputDeviceLatency? {
        let output = kAudioObjectPropertyScopeOutput
        guard let rate = AudioProperty.read(device, propertyAddress(kAudioDevicePropertyNominalSampleRate), as: Float64.self), rate > 0 else {
            return nil
        }
        // 스트림이 여럿이면 첫 스트림의 값을 쓴다. 영상 앱도 보통 첫 스트림의 값을 쓴다.
        let streams = AudioProperty.readArray(device, propertyAddress(kAudioDevicePropertyStreams, scope: output), as: AudioObjectID.self)
        let stream = streams.first.flatMap { AudioProperty.read($0, propertyAddress(kAudioStreamPropertyLatency), as: UInt32.self) }
        return OutputDeviceLatency(
            deviceFrames: AudioProperty.read(device, propertyAddress(kAudioDevicePropertyLatency, scope: output), as: UInt32.self) ?? 0,
            safetyOffsetFrames: AudioProperty.read(device, propertyAddress(kAudioDevicePropertySafetyOffset, scope: output), as: UInt32.self) ?? 0,
            streamFrames: stream ?? 0,
            sampleRate: rate
        )
    }
}

/// 가상 장치가 보고할 출력 지연을 정한다.
///
/// 영상 앱은 출력 장치가 보고한 지연만큼 화면을 늦춰 소리와 맞춘다. 가상 장치로 보낸 소리는 볼륨 믹서가 쌓아 두는
/// 양만큼 기다린 뒤 실제 장치로 나가고, 실제 장치에서 그 장치의 지연만큼 더 늦어지므로 둘을 더한다.
/// 영상 앱은 가상 장치의 입출력 버퍼만큼 늦어진다고 보고 따로 더하지만, 볼륨 믹서는 소리를 바로 가져가므로
/// 그만큼은 실제로 늦어지지 않는다. 대신 실제 장치의 입출력 버퍼만큼 늦어지고, 둘은 보통 크기가 같아 넣지 않는다.
enum OutputLatency {
    /// 보고할 수 있는 가장 큰 값(48 kHz에서 2초). 드라이버도 같은 상한을 쓴다.
    static let maximumFrames: UInt32 = 96_000

    /// 보고할 지연(sampleRate 기준 프레임). 다중 출력은 가장 늦은 장치에 맞춘다.
    static func reportedFrames(bufferedFrames: UInt32, devices: [OutputDeviceLatency], sampleRate: Double) -> UInt32 {
        let slowest = devices.compactMap(\.seconds).max() ?? 0
        let frames = Double(bufferedFrames) + (slowest * sampleRate).rounded()
        return UInt32(min(max(frames, 0), Double(maximumFrames)))
    }
}

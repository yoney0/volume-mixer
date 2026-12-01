import Testing
@testable import VolumeMixerCore

@Suite("출력 지연")
struct OutputLatencyTests {
    private let rate = 48_000.0

    private func device(_ latency: UInt32, safety: UInt32 = 0, stream: UInt32 = 0, rate: Double = 48_000) -> OutputDeviceLatency {
        OutputDeviceLatency(deviceFrames: latency, safetyOffsetFrames: safety, streamFrames: stream, sampleRate: rate)
    }

    @Test("쌓아 두는 소리에 실제 장치의 지연, 안전 여유, 스트림 지연을 더한다")
    func addsDeviceLatency() {
        // 내장 스피커가 보고한 값.
        #expect(OutputLatency.reportedFrames(bufferedFrames: 1_200, devices: [device(60, safety: 48, stream: 690)], sampleRate: rate) == 1_998)
        // AirPods가 보고한 값.
        #expect(OutputLatency.reportedFrames(bufferedFrames: 1_200, devices: [device(7_680)], sampleRate: rate) == 8_880)
    }

    @Test("샘플레이트가 다른 장치의 지연은 시간으로 바꿔 더한다")
    func convertsSampleRate() {
        // 44.1 kHz의 441프레임은 10ms이고, 48 kHz에서는 480프레임이다.
        #expect(OutputLatency.reportedFrames(bufferedFrames: 1_200, devices: [device(441, rate: 44_100)], sampleRate: rate) == 1_680)
    }

    @Test("여러 장치로 내보내면 가장 늦은 장치에 맞춘다")
    func followsSlowestDevice() {
        let devices = [device(60, safety: 48, stream: 690), device(7_680)]
        #expect(OutputLatency.reportedFrames(bufferedFrames: 1_200, devices: devices, sampleRate: rate) == 8_880)
    }

    @Test("장치의 지연을 모르면 쌓아 두는 소리만 보고한다")
    func fallsBackToBufferedFrames() {
        #expect(OutputLatency.reportedFrames(bufferedFrames: 1_200, devices: [], sampleRate: rate) == 1_200)
        #expect(OutputLatency.reportedFrames(bufferedFrames: 1_200, devices: [device(7_680, rate: 0)], sampleRate: rate) == 1_200)
    }

    @Test("너무 큰 값은 상한으로 자른다")
    func clampsToMaximum() {
        let huge = device(.max, safety: .max, stream: .max)
        #expect(OutputLatency.reportedFrames(bufferedFrames: 1_200, devices: [huge], sampleRate: rate) == OutputLatency.maximumFrames)
    }
}

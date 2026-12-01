import Testing
@testable import VolumeMixerCore

/// 가상 장치 번호를 10으로 두고 앱 하나의 상태를 구한다.
private func status(volume: AppVolume? = nil, devices: Set<UInt32>, isActive: Bool = true) -> AppAudioStatus? {
    AppVolumeController.driverStatus(volume: volume, outputDevices: devices, virtualDevice: 10, isActive: isActive)
}

@Suite("드라이버를 쓸 때 앱 상태")
struct AppDriverStatusTests {
    @Test("가상 장치를 거치지 않는 앱은 음량을 바꾸기 전에도 조절할 수 없다")
    func directOutputIsUnsupportedAtAnyVolume() {
        #expect(status(devices: [20]) == .failed(.unsupportedOutput))
        #expect(status(volume: .unity, devices: [20]) == .failed(.unsupportedOutput))
        #expect(status(volume: AppVolume(level: 0.5), devices: [20, 30]) == .failed(.unsupportedOutput))
    }

    @Test("가상 장치로 내보내는 앱은 음량을 바꿨을 때만 상태가 있다")
    func virtualOutputIsAdjustable() {
        #expect(status(devices: [10]) == nil)
        #expect(status(volume: .unity, devices: [10]) == nil)
        #expect(status(volume: AppVolume(level: 0.5), devices: [10]) == .active)
        #expect(status(volume: AppVolume(level: 0.5), devices: [10, 20]) == .active)
        #expect(status(volume: AppVolume(isMuted: true), devices: [10], isActive: false) == .waitingForApp)
    }

    @Test("출력 장치를 아직 모르는 앱은 조절할 수 있는 것으로 본다")
    func unknownOutputIsAdjustable() {
        #expect(status(devices: []) == nil)
        #expect(status(volume: AppVolume(level: 0.5), devices: [], isActive: false) == .waitingForApp)
    }
}

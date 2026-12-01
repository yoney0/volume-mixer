import CGainProcessor
import CoreAudio
import Foundation
import os

private let logger = Logger(subsystem: "com.yun.VolumeMixer", category: "router")

/// 가상 오디오 드라이버와 주고받는 값.
public enum VirtualOutputDevice {
    public static let uid = "com.yun.VolumeMixer.Device"

    private static func fourCC(_ text: String) -> AudioObjectPropertySelector {
        text.utf8.reduce(0) { ($0 << 8) | UInt32($1) }
    }

    static let pullSelector = fourCC("vmpl")
    static let gainsSelector = fourCC("vmgn")
    static let softwareControlsSelector = fourCC("vmsw")
    static let statusSelector = fourCC("vmst")
    static let latencySelector = fourCC("vmlt")
    static let softwareVolumeFlag: Int32 = 1
    static let softwareMuteFlag: Int32 = 2

    private static let targetKey = "virtualOutput.targetUID"

    /// 사용자가 고른 실제 출력 장치.
    static var targetUID: String? {
        get { UserDefaults.standard.string(forKey: targetKey) }
        set { UserDefaults.standard.set(newValue, forKey: targetKey) }
    }

    /// 드라이버가 설치돼 있으면 장치를 돌려준다.
    public static func find() -> AudioObjectID? {
        deviceID(forUID: uid)
    }

    static func deviceID(forUID uid: String) -> AudioObjectID? {
        var address = propertyAddress(kAudioHardwarePropertyTranslateUIDToDevice)
        var qualifier = uid as CFString
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = withUnsafePointer(to: &qualifier) { pointer in
            AudioObjectGetPropertyData(audioSystemObject, &address, UInt32(MemoryLayout<CFString>.size), pointer, &size, &device)
        }
        return status == noErr && device != kAudioObjectUnknown ? device : nil
    }
}

/// 가상 장치의 소리를 실제 출력 장치로 내보내는 작업 하나. 작업 큐에서 만들고 멈춘다.
final class VirtualOutputPump: @unchecked Sendable {
    private static let capacityFrames: UInt32 = 16_384
    /// 버퍼에 유지할 소리의 양(약 25ms). 끊김과 지연 사이의 균형이다.
    static let targetFillFrames: UInt32 = 1_200
    static let sourceRate = 48_000.0
    private static let pollInterval: UInt32 = 2_500

    let route: OutputRoute
    private let virtualDevice: AudioObjectID
    private let router: OpaquePointer
    private var outputDevice = AudioObjectID(kAudioObjectUnknown)
    private var aggregateDevice = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private let isCancelled = OSAllocatedUnfairLock(initialState: false)
    private let threadFinished = DispatchSemaphore(value: 0)
    private var didStartThread = false

    init?(virtualDevice: AudioObjectID, device: AudioObjectID, route: OutputRoute) {
        guard let router = VMOutputRouterCreate(Self.capacityFrames) else { return nil }
        self.virtualDevice = virtualDevice
        self.route = route
        self.router = router
        outputDevice = device

        // 다중 출력은 구성 장치를 복제한 비공개 통합 장치로 내보낸다.
        if route.subDevices.first?.uid != route.deviceUID || route.subDevices.count > 1 {
            guard createAggregate() else {
                VMOutputRouterDestroy(router)
                return nil
            }
        }
        let rate = AudioProperty.read(outputDevice, propertyAddress(kAudioDevicePropertyNominalSampleRate), as: Double.self) ?? Self.sourceRate
        VMOutputRouterConfigure(router, Self.sourceRate, rate, route.leftChannel, route.rightChannel, Self.targetFillFrames)

        var status = AudioDeviceCreateIOProcID(outputDevice, VMOutputRouterIOProc, UnsafeMutableRawPointer(router), &procID)
        if status == noErr {
            status = AudioDeviceStart(outputDevice, procID)
        }
        guard status == noErr else {
            logger.error("output start failed status=\(status)")
            releaseOutput()
            VMOutputRouterDestroy(router)
            return nil
        }
        startPulling()
        logger.notice("pump started device=\(route.deviceUID, privacy: .public) rate=\(rate)")
    }

    private func createAggregate() -> Bool {
        let subDevices: [[String: Any]] = route.subDevices.map {
            [kAudioSubDeviceUIDKey: $0.uid, kAudioSubDeviceDriftCompensationKey: $0.usesDriftCompensation]
        }
        let composition: [String: Any] = [
            kAudioAggregateDeviceNameKey: "VolumeMixer Output",
            kAudioAggregateDeviceUIDKey: VolumeMixerIdentifiers.tapDeviceUIDPrefix + UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: route.mainSubDeviceUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: route.isStacked,
            kAudioAggregateDeviceSubDeviceListKey: subDevices,
        ]
        let status = AudioHardwareCreateAggregateDevice(composition as CFDictionary, &aggregateDevice)
        guard status == noErr else {
            logger.error("aggregate failed status=\(status)")
            aggregateDevice = AudioObjectID(kAudioObjectUnknown)
            return false
        }
        outputDevice = aggregateDevice
        return true
    }

    private func startPulling() {
        didStartThread = true
        let thread = Thread { [self] in
            while !isCancelled.withLock({ $0 }) {
                pullOnce()
                usleep(Self.pollInterval)
            }
            threadFinished.signal()
        }
        thread.name = "VolumeMixer output pump"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    private func pullOnce() {
        var address = propertyAddress(VirtualOutputDevice.pullSelector)
        var value: Unmanaged<CFData>?
        var size = UInt32(MemoryLayout<Unmanaged<CFData>?>.size)
        let status = withUnsafeMutablePointer(to: &value) { pointer in
            AudioObjectGetPropertyData(virtualDevice, &address, 0, nil, &size, pointer)
        }
        guard status == noErr, let data = value?.takeRetainedValue() else { return }
        let length = CFDataGetLength(data)
        let headerSize = MemoryLayout<Float64>.size
        guard length > headerSize, let bytes = CFDataGetBytePtr(data) else { return }
        let frames = UInt32((length - headerSize) / (2 * MemoryLayout<Float>.size))
        (bytes + headerSize).withMemoryRebound(to: Float.self, capacity: Int(frames) * 2) { samples in
            VMOutputRouterWrite(router, samples, frames)
        }
    }

    var statistics: String {
        "frames=\(VMOutputRouterRenderedFrameCount(router)) interpolated=\(VMOutputRouterInterpolatedFrameCount(router)) underruns=\(VMOutputRouterUnderrunCount(router)) skips=\(VMOutputRouterSkipCount(router)) peak=\(VMOutputRouterTakeOutputPeak(router))"
    }

    private func releaseOutput() {
        if let procID {
            AudioDeviceStop(outputDevice, procID)
            AudioDeviceDestroyIOProcID(outputDevice, procID)
        }
        procID = nil
        if aggregateDevice != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(aggregateDevice)
            aggregateDevice = AudioObjectID(kAudioObjectUnknown)
        }
    }

    func stop() {
        isCancelled.withLock { $0 = true }
        if didStartThread {
            threadFinished.wait()
        }
        releaseOutput()
        let finalStatistics = statistics
        VMOutputRouterDestroy(router)
        logger.notice("pump stopped \(finalStatistics, privacy: .public)")
    }
}

/// 시스템의 기본 출력을 가상 장치로 두고, 그 소리를 사용자가 고른 실제 장치로 내보낸다.
///
/// 다른 앱이나 시스템 설정이 기본 출력을 바꾸면 사용자의 선택으로 보고 실제 장치만 바꾼 뒤, 기본 출력은
/// 다시 가상 장치로 되돌린다. macOS 볼륨 키가 가상 장치의 볼륨을 바꾸면 실제 장치에 그대로 넘기고, 실제 장치마다 값을 기억한다.
@MainActor
public final class VirtualOutputRouter {
    /// 소리가 멈춘 뒤 실제 장치를 놓아 줄 때까지의 시간. 잠깐 멈출 때마다 장치가 다시 열리지 않게 한다.
    private static let idleLinger: TimeInterval = 2

    public let virtualDevice: AudioObjectID
    public private(set) var targetUID: String?
    /// 실제 출력 장치가 바뀌면 호출된다.
    public var onTargetChanged: (() -> Void)?

    private let worker = DispatchQueue(label: "com.yun.VolumeMixer.output-router", qos: .userInitiated)
    private nonisolated(unsafe) var pump: VirtualOutputPump?
    private var pumpRoute: OutputRoute?
    private var stopTask: Task<Void, Never>?
    private var settleTask: Task<Void, Never>?
    private var isStarted = false
    private var systemListeners: [AudioPropertyListener] = []
    private var virtualListeners: [AudioPropertyListener] = []
    private var targetListeners: [AudioPropertyListener] = []
    /// 마지막으로 드라이버에 알린 지연. 값이 바뀔 때만 기록을 남긴다.
    private var reportedLatencyFrames: UInt32?
    private let volumeSync: SystemVolumeSync

    public init?() {
        guard let device = VirtualOutputDevice.find() else { return nil }
        virtualDevice = device
        volumeSync = SystemVolumeSync(virtual: AudioDeviceVolumeEndpoint(device: device))
    }

    private var target: AudioObjectID? {
        targetUID.flatMap(VirtualOutputDevice.deviceID(forUID:))
    }

    // MARK: - 시작과 종료

    public func start() {
        guard !isStarted else { return }
        isStarted = true

        // 지금 쓰던 장치를 실제 출력으로 삼는다. 이미 가상 장치라면 지난번 선택을 쓴다.
        let current = readDefaultOutput()
        if let current, current != virtualDevice, let uid = uid(of: current) {
            targetUID = uid
        } else {
            targetUID = VirtualOutputDevice.targetUID
        }
        if target == nil {
            targetUID = fallbackTargetUID()
        }
        VirtualOutputDevice.targetUID = targetUID

        systemListeners = [
            AudioPropertyListener(object: audioSystemObject, address: propertyAddress(kAudioHardwarePropertyDefaultOutputDevice)) { [weak self] in
                self?.handleDefaultOutputChanged()
            },
            AudioPropertyListener(object: audioSystemObject, address: propertyAddress(kAudioHardwarePropertyDevices)) { [weak self] in
                self?.handleDevicesChanged()
            },
        ].compactMap { $0 }

        let runningAddress = propertyAddress(kAudioDevicePropertyDeviceIsRunningSomewhere)
        virtualListeners = DeviceControls.listenerAddresses(virtualDevice, .output).compactMap { address in
            AudioPropertyListener(object: virtualDevice, address: address) { [weak self] in
                self?.volumeSync.virtualDidChange()
            }
        }
        if let listener = AudioPropertyListener(object: virtualDevice, address: runningAddress, handler: { [weak self] in
            self?.updatePump()
        }) {
            virtualListeners.append(listener)
        }

        attachTarget()
        assertVirtualDefault()
        updatePump()
    }

    /// 앱을 끝내기 전에 호출한다. 기본 출력을 실제 장치로 되돌린다.
    public func stop() {
        guard isStarted else { return }
        isStarted = false
        (systemListeners + virtualListeners + targetListeners).forEach { $0.invalidate() }
        systemListeners = []
        virtualListeners = []
        targetListeners = []
        stopTask?.cancel()
        settleTask?.cancel()
        volumeSync.saveNow()
        if let target {
            AudioProperty.write(audioSystemObject, propertyAddress(kAudioHardwarePropertyDefaultOutputDevice), value: target)
        }
        worker.sync { [self] in
            pump?.stop()
            pump = nil
        }
        pumpRoute = nil
        setGains([:])
    }

    // MARK: - 앱별 음량

    /// 키는 번들 ID 또는 "pid:번호"이고 값은 배율이다.
    public func setGains(_ gains: [String: Float]) {
        var address = propertyAddress(VirtualOutputDevice.gainsSelector)
        var value = gains as CFDictionary
        let status = withUnsafeMutablePointer(to: &value) { pointer in
            AudioObjectSetPropertyData(virtualDevice, &address, 0, nil, UInt32(MemoryLayout<CFDictionary>.size), pointer)
        }
        if status != noErr {
            logger.error("set gains failed status=\(status)")
        }
    }

    public var statusDescription: String {
        var address = propertyAddress(VirtualOutputDevice.statusSelector)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = withUnsafeMutablePointer(to: &value) { pointer in
            AudioObjectGetPropertyData(virtualDevice, &address, 0, nil, &size, pointer)
        }
        var lines = ["router target=\(targetUID ?? "-") pump=\(worker.sync { [self] in pump?.statistics ?? "stopped" })"]
        if status == noErr, let text = value?.takeRetainedValue() as String?,
           let first = text.split(separator: "\n").first {
            lines.append("driver \(first)")
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - 기본 출력과 장치 변화

    private func readDefaultOutput() -> AudioObjectID? {
        AudioProperty.read(audioSystemObject, propertyAddress(kAudioHardwarePropertyDefaultOutputDevice), as: AudioObjectID.self)
    }

    private func assertVirtualDefault() {
        AudioProperty.write(audioSystemObject, propertyAddress(kAudioHardwarePropertyDefaultOutputDevice), value: virtualDevice)
    }

    private func uid(of device: AudioObjectID) -> String? {
        AudioProperty.readString(device, propertyAddress(kAudioDevicePropertyDeviceUID))
    }

    private func handleDefaultOutputChanged() {
        guard let current = readDefaultOutput(), current != virtualDevice else { return }
        // 사용자가 소리 메뉴 등에서 다른 장치를 골랐다.
        if let uid = uid(of: current), AudioProperty.channelCount(current, scope: kAudioObjectPropertyScopeOutput) > 0 {
            setTarget(uid)
        }
        assertVirtualDefault()
    }

    private func handleDevicesChanged() {
        if target == nil {
            setTarget(fallbackTargetUID())
        } else if let target, let route = OutputRouteResolver().route(forDevice: target), pumpRoute != nil, pumpRoute != route {
            // 다중 출력의 구성 장치가 연결되거나 끊겼다.
            reportLatency()
            updatePump(force: true)
        }
    }

    /// 쓰던 장치가 사라졌을 때 쓸 장치. 내장 장치를 우선한다.
    private func fallbackTargetUID() -> String? {
        let devices = AudioProperty.readArray(audioSystemObject, propertyAddress(kAudioHardwarePropertyDevices), as: AudioObjectID.self)
        let outputs = devices.filter { device in
            device != virtualDevice
                && AudioProperty.channelCount(device, scope: kAudioObjectPropertyScopeOutput) > 0
                && uid(of: device)?.hasPrefix(VolumeMixerIdentifiers.tapDeviceUIDPrefix) == false
        }
        let builtIn = outputs.first {
            AudioProperty.read($0, propertyAddress(kAudioDevicePropertyTransportType), as: UInt32.self) == kAudioDeviceTransportTypeBuiltIn
        }
        return (builtIn ?? outputs.first).flatMap(uid(of:))
    }

    private func setTarget(_ uid: String?) {
        guard uid != targetUID else { return }
        targetUID = uid
        VirtualOutputDevice.targetUID = uid
        logger.notice("target=\(uid ?? "-", privacy: .public)")
        attachTarget()
        updatePump(force: true)
        onTargetChanged?()
    }

    // MARK: - 볼륨과 음소거

    /// 실제 장치의 변화를 구독하고, 볼륨을 어디서 적용할지 드라이버에 알린 뒤 그 장치의 볼륨을 맞춘다.
    /// 소리를 내보내기 전에 호출해야 이전 장치의 볼륨으로 잠깐 나가지 않는다.
    private func attachTarget() {
        targetListeners.forEach { $0.invalidate() }
        targetListeners = []
        settleTask?.cancel()
        settleTask = nil
        guard let target else {
            volumeSync.attach(uid: nil, endpoint: nil)
            return
        }
        var addresses = DeviceControls.listenerAddresses(target, .output)
        addresses.append(propertyAddress(kAudioDevicePropertyNominalSampleRate))
        addresses.append(propertyAddress(kAudioDevicePropertyLatency, scope: kAudioObjectPropertyScopeOutput))
        addresses.append(propertyAddress(kAudioDevicePropertySafetyOffset, scope: kAudioObjectPropertyScopeOutput))
        targetListeners = addresses.compactMap { address in
            AudioPropertyListener(object: target, address: address) { [weak self] in
                self?.handleTargetChanged(selector: address.mSelector)
            }
        }
        let controls = DeviceControls.controls(target, .output)
        var flags: Int32 = 0
        if controls?.canSetVolume != true || controls?.volume == nil {
            flags |= VirtualOutputDevice.softwareVolumeFlag
        }
        if controls?.canSetMute != true {
            flags |= VirtualOutputDevice.softwareMuteFlag
        }
        var address = propertyAddress(VirtualOutputDevice.softwareControlsSelector)
        var value = flags as CFNumber
        withUnsafeMutablePointer(to: &value) { pointer in
            _ = AudioObjectSetPropertyData(virtualDevice, &address, 0, nil, UInt32(MemoryLayout<CFNumber>.size), pointer)
        }
        reportLatency()
        if volumeSync.attach(uid: targetUID, endpoint: AudioDeviceVolumeEndpoint(device: target)) {
            settleTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(SystemVolumeSync.settleDuration))
                guard let self, !Task.isCancelled else { return }
                self.volumeSync.finishSettling()
            }
        }
    }

    /// 패널이나 MCP가 실제 출력 장치의 볼륨이나 음소거를 바로 바꾸기 직전에 부른다.
    /// 시스템 볼륨을 함께 맞추고, 장치가 늦게 알려 오는 값이 시스템 볼륨을 되돌리지 않게 한다.
    public func targetWillChange(device: AudioObjectID, volume: Float?, muted: Bool?) {
        guard device == target else { return }
        volumeSync.targetWillChange(volume: volume, muted: muted)
    }

    private func handleTargetChanged(selector: AudioObjectPropertySelector) {
        switch selector {
        case kAudioDevicePropertyNominalSampleRate:
            reportLatency()
            updatePump(force: true)
        case kAudioDevicePropertyLatency, kAudioDevicePropertySafetyOffset:
            reportLatency()
        default:
            volumeSync.targetDidChange()
        }
    }

    // MARK: - 지연

    /// 영상 앱이 화면을 소리에 맞출 수 있게, 소리가 실제로 늦게 나오는 시간을 드라이버에 알린다.
    /// 드라이버는 같은 값이면 무시하고, 값이 바뀔 때만 입출력을 잠깐 멈추고 바꾼다.
    private func reportLatency() {
        guard let target, let route = OutputRouteResolver().route(forDevice: target) else { return }
        let devices = route.subDevices
            .compactMap { VirtualOutputDevice.deviceID(forUID: $0.uid) }
            .compactMap(OutputDeviceLatency.read)
        let frames = OutputLatency.reportedFrames(
            bufferedFrames: VirtualOutputPump.targetFillFrames,
            devices: devices,
            sampleRate: VirtualOutputPump.sourceRate
        )
        var address = propertyAddress(VirtualOutputDevice.latencySelector)
        var value = Int32(frames) as CFNumber
        let status = withUnsafeMutablePointer(to: &value) { pointer in
            AudioObjectSetPropertyData(virtualDevice, &address, 0, nil, UInt32(MemoryLayout<CFNumber>.size), pointer)
        }
        if status != noErr {
            logger.error("set latency failed status=\(status)")
        } else if frames != reportedLatencyFrames {
            reportedLatencyFrames = frames
            logger.notice("latency=\(frames)")
        }
    }

    // MARK: - 소리 내보내기

    private var isVirtualRunning: Bool {
        (AudioProperty.read(virtualDevice, propertyAddress(kAudioDevicePropertyDeviceIsRunningSomewhere), as: UInt32.self) ?? 0) != 0
    }

    /// 어떤 앱이든 가상 장치로 소리를 낼 때만 실제 장치를 연다.
    private func updatePump(force: Bool = false) {
        guard isStarted else { return }
        if isVirtualRunning, let target, let route = OutputRouteResolver().route(forDevice: target) {
            stopTask?.cancel()
            stopTask = nil
            guard force || pumpRoute != route else { return }
            pumpRoute = route
            let virtualDevice = virtualDevice
            worker.async { [self] in
                pump?.stop()
                pump = VirtualOutputPump(virtualDevice: virtualDevice, device: target, route: route)
            }
        } else if pumpRoute != nil, stopTask == nil {
            stopTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(Self.idleLinger))
                guard let self, !Task.isCancelled else { return }
                self.stopTask = nil
                self.pumpRoute = nil
                self.worker.async { [self] in
                    self.pump?.stop()
                    self.pump = nil
                }
            }
        }
    }
}

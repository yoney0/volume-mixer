import AudioToolbox
import CoreAudio
import Foundation
import Observation

public enum AudioScope: String, Sendable {
    case input
    case output

    var coreAudio: AudioObjectPropertyScope {
        switch self {
        case .input: kAudioObjectPropertyScopeInput
        case .output: kAudioObjectPropertyScopeOutput
        }
    }
}

public struct AudioDevice: Identifiable, Equatable, Sendable {
    public struct Controls: Equatable, Sendable {
        /// 하드웨어 볼륨이 없으면 nil이다.
        public var volume: Float?
        public var canSetVolume: Bool
        public var isMuted: Bool?
        public var canSetMute: Bool
    }

    public let id: AudioObjectID
    public let uid: String
    public let name: String
    public let transportType: UInt32
    public var output: Controls?
    public var input: Controls?

    /// 다중 출력이나 통합 장치. 볼륨은 구성 장치에서 조절한다.
    public var isAggregate: Bool { transportType == kAudioDeviceTransportTypeAggregate }

    public func controls(for scope: AudioScope) -> Controls? {
        scope == .input ? input : output
    }
}

/// 장치 볼륨과 음소거 읽기, 쓰기. 장치마다 지원하는 속성이 달라 순서대로 시도한다.
enum DeviceControls {
    private enum VolumeAccess {
        case virtualMain
        case mainElement
        case channels([UInt32])
    }

    private static func virtualMainAddress(_ scope: AudioScope) -> AudioObjectPropertyAddress {
        propertyAddress(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, scope: scope.coreAudio)
    }

    private static func channels(_ device: AudioObjectID, _ scope: AudioScope) -> [UInt32] {
        let count = AudioProperty.channelCount(device, scope: scope.coreAudio)
        return count > 0 ? Array(1...UInt32(count)) : []
    }

    private static func volumeAccess(_ device: AudioObjectID, _ scope: AudioScope) -> VolumeAccess? {
        if AudioProperty.exists(device, virtualMainAddress(scope)) {
            return .virtualMain
        }
        let main = propertyAddress(kAudioDevicePropertyVolumeScalar, scope: scope.coreAudio)
        if AudioProperty.exists(device, main) {
            return .mainElement
        }
        let available = channels(device, scope).filter {
            AudioProperty.exists(device, propertyAddress(kAudioDevicePropertyVolumeScalar, scope: scope.coreAudio, element: $0))
        }
        return available.isEmpty ? nil : .channels(available)
    }

    static func controls(_ device: AudioObjectID, _ scope: AudioScope) -> AudioDevice.Controls? {
        guard AudioProperty.channelCount(device, scope: scope.coreAudio) > 0 else { return nil }

        var volume: Float?
        var canSetVolume = false
        switch volumeAccess(device, scope) {
        case .virtualMain:
            let address = virtualMainAddress(scope)
            volume = AudioProperty.read(device, address, as: Float32.self)
            canSetVolume = AudioProperty.isSettable(device, address)
        case .mainElement:
            let address = propertyAddress(kAudioDevicePropertyVolumeScalar, scope: scope.coreAudio)
            volume = AudioProperty.read(device, address, as: Float32.self)
            canSetVolume = AudioProperty.isSettable(device, address)
        case .channels(let elements):
            let addresses = elements.map { propertyAddress(kAudioDevicePropertyVolumeScalar, scope: scope.coreAudio, element: $0) }
            let values = addresses.compactMap { AudioProperty.read(device, $0, as: Float32.self) }
            volume = values.isEmpty ? nil : values.reduce(0, +) / Float(values.count)
            canSetVolume = addresses.contains { AudioProperty.isSettable(device, $0) }
        case nil:
            break
        }

        let muteAddresses = muteAddresses(device, scope)
        let muted = muteAddresses.compactMap { AudioProperty.read(device, $0, as: UInt32.self) }
        return AudioDevice.Controls(
            volume: volume,
            canSetVolume: canSetVolume,
            isMuted: muted.isEmpty ? nil : muted.allSatisfy { $0 != 0 },
            canSetMute: muteAddresses.contains { AudioProperty.isSettable(device, $0) }
        )
    }

    private static func muteAddresses(_ device: AudioObjectID, _ scope: AudioScope) -> [AudioObjectPropertyAddress] {
        let main = propertyAddress(kAudioDevicePropertyMute, scope: scope.coreAudio)
        if AudioProperty.exists(device, main) {
            return [main]
        }
        return channels(device, scope)
            .map { propertyAddress(kAudioDevicePropertyMute, scope: scope.coreAudio, element: $0) }
            .filter { AudioProperty.exists(device, $0) }
    }

    static func setVolume(_ volume: Float, device: AudioObjectID, scope: AudioScope) {
        let value = Float32(min(max(volume, 0), 1))
        switch volumeAccess(device, scope) {
        case .virtualMain:
            AudioProperty.write(device, virtualMainAddress(scope), value: value)
        case .mainElement:
            AudioProperty.write(device, propertyAddress(kAudioDevicePropertyVolumeScalar, scope: scope.coreAudio), value: value)
        case .channels(let elements):
            for element in elements {
                AudioProperty.write(device, propertyAddress(kAudioDevicePropertyVolumeScalar, scope: scope.coreAudio, element: element), value: value)
            }
        case nil:
            break
        }
    }

    static func setMuted(_ muted: Bool, device: AudioObjectID, scope: AudioScope) {
        let value: UInt32 = muted ? 1 : 0
        for address in muteAddresses(device, scope) {
            AudioProperty.write(device, address, value: value)
        }
    }

    static func listenerAddresses(_ device: AudioObjectID, _ scope: AudioScope) -> [AudioObjectPropertyAddress] {
        var addresses = [virtualMainAddress(scope), propertyAddress(kAudioDevicePropertyVolumeScalar, scope: scope.coreAudio)]
        addresses.append(contentsOf: channels(device, scope).map { propertyAddress(kAudioDevicePropertyVolumeScalar, scope: scope.coreAudio, element: $0) })
        addresses.append(contentsOf: muteAddresses(device, scope))
        return addresses.filter { AudioProperty.exists(device, $0) }
    }
}

/// 사용자에게 보여 줄 기본 출력 장치를 찾는다.
private enum ResolvedDefaultOutput {
    /// 기본 출력이 가상 장치이면 실제로 소리가 나가는 장치를 뜻한다.
    static func deviceID() -> AudioObjectID? {
        guard let device = AudioProperty.read(audioSystemObject, propertyAddress(kAudioHardwarePropertyDefaultOutputDevice), as: AudioObjectID.self),
              device != kAudioObjectUnknown else {
            return nil
        }
        if AudioProperty.readString(device, propertyAddress(kAudioDevicePropertyDeviceUID)) == VirtualOutputDevice.uid {
            return VirtualOutputDevice.targetUID.flatMap(VirtualOutputDevice.deviceID(forUID:))
        }
        return device
    }
}

/// 장치 목록, 기본 입출력, 장치별 볼륨과 음소거를 관리한다.
@MainActor
@Observable
public final class AudioDeviceController {
    public private(set) var devices: [AudioDevice] = []
    public private(set) var defaultOutputID = AudioObjectID(kAudioObjectUnknown)
    public private(set) var defaultInputID = AudioObjectID(kAudioObjectUnknown)
    /// 시스템 볼륨과 음소거. macOS 볼륨 키가 조절하는 값이다. 가상 드라이버가 있을 때만 값이 있다.
    ///
    /// 드라이버가 실제 장치의 볼륨으로 넘기고, 실제 장치에 볼륨이 없으면 소프트웨어로 적용한다.
    public private(set) var systemOutput: AudioDevice.Controls?

    @ObservationIgnored private var systemListeners: [AudioPropertyListener] = []
    @ObservationIgnored private var deviceListeners: [AudioObjectID: [AudioPropertyListener]] = [:]
    @ObservationIgnored private var systemOutputDevice: AudioObjectID?
    @ObservationIgnored private var systemOutputListeners: [AudioPropertyListener] = []
    /// 출력 장치의 볼륨이나 음소거를 바로 바꾸기 직전에 부른다. 가상 장치를 쓸 때 시스템 볼륨을 함께 맞추는 데 쓴다.
    @ObservationIgnored public var outputWillChange: ((_ device: AudioObjectID, _ volume: Float?, _ muted: Bool?) -> Void)?

    public init() {}

    public var outputDevices: [AudioDevice] { devices.filter { $0.output != nil } }
    public var inputDevices: [AudioDevice] { devices.filter { $0.input != nil } }

    public func start() {
        let selectors = [
            kAudioHardwarePropertyDevices,
            kAudioHardwarePropertyDefaultOutputDevice,
            kAudioHardwarePropertyDefaultInputDevice,
        ]
        systemListeners = selectors.compactMap { selector in
            AudioPropertyListener(object: audioSystemObject, address: propertyAddress(selector)) { [weak self] in
                self?.refreshAll()
            }
        }
        refreshAll()
    }

    public func stop() {
        systemListeners.forEach { $0.invalidate() }
        systemListeners.removeAll()
        deviceListeners.values.flatMap { $0 }.forEach { $0.invalidate() }
        deviceListeners.removeAll()
        systemOutputListeners.forEach { $0.invalidate() }
        systemOutputListeners.removeAll()
        systemOutputDevice = nil
    }

    public func setDefaultDevice(_ device: AudioDevice, scope: AudioScope) {
        let selector = scope == .output ? kAudioHardwarePropertyDefaultOutputDevice : kAudioHardwarePropertyDefaultInputDevice
        AudioProperty.write(audioSystemObject, propertyAddress(selector), value: device.id)
    }

    public func setVolume(_ volume: Float, device: AudioDevice, scope: AudioScope) {
        if scope == .output {
            outputWillChange?(device.id, volume, nil)
        }
        DeviceControls.setVolume(volume, device: device.id, scope: scope)
        refresh(device: device.id)
    }

    public func setMuted(_ muted: Bool, device: AudioDevice, scope: AudioScope) {
        if scope == .output {
            outputWillChange?(device.id, nil, muted)
        }
        DeviceControls.setMuted(muted, device: device.id, scope: scope)
        refresh(device: device.id)
    }

    public func setSystemVolume(_ volume: Float) {
        guard let systemOutputDevice else { return }
        DeviceControls.setVolume(volume, device: systemOutputDevice, scope: .output)
        readSystemOutput()
    }

    public func setSystemMuted(_ muted: Bool) {
        guard let systemOutputDevice else { return }
        DeviceControls.setMuted(muted, device: systemOutputDevice, scope: .output)
        readSystemOutput()
    }

    /// 실제 출력 장치가 바뀌었을 때 호출한다.
    public func refreshNow() {
        refreshAll()
    }

    private func refreshAll() {
        let ids = AudioProperty.readArray(audioSystemObject, propertyAddress(kAudioHardwarePropertyDevices), as: AudioObjectID.self)
        var result: [AudioDevice] = []
        for id in ids {
            guard let device = readDevice(id) else { continue }
            result.append(device)
        }
        result.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }

        let current = Set(result.map(\.id))
        for (id, listeners) in deviceListeners where !current.contains(id) {
            listeners.forEach { $0.invalidate() }
            deviceListeners.removeValue(forKey: id)
        }
        for device in result where deviceListeners[device.id] == nil {
            deviceListeners[device.id] = makeListeners(for: device.id)
        }

        let newOutput = ResolvedDefaultOutput.deviceID() ?? AudioObjectID(kAudioObjectUnknown)
        let newInput = AudioProperty.read(audioSystemObject, propertyAddress(kAudioHardwarePropertyDefaultInputDevice), as: AudioObjectID.self) ?? AudioObjectID(kAudioObjectUnknown)
        if result != devices { devices = result }
        if newOutput != defaultOutputID { defaultOutputID = newOutput }
        if newInput != defaultInputID { defaultInputID = newInput }
        refreshSystemOutput()
    }

    /// 가상 장치는 장치 목록에 넣지 않으므로 따로 구독한다.
    private func refreshSystemOutput() {
        let device = VirtualOutputDevice.find()
        if device != systemOutputDevice {
            systemOutputListeners.forEach { $0.invalidate() }
            systemOutputDevice = device
            systemOutputListeners = device.map { device in
                DeviceControls.listenerAddresses(device, .output).compactMap { address in
                    AudioPropertyListener(object: device, address: address) { [weak self] in
                        self?.readSystemOutput()
                    }
                }
            } ?? []
        }
        readSystemOutput()
    }

    private func readSystemOutput() {
        let updated = systemOutputDevice.flatMap { DeviceControls.controls($0, .output) }
        if updated != systemOutput { systemOutput = updated }
    }

    private func refresh(device id: AudioObjectID) {
        guard let index = devices.firstIndex(where: { $0.id == id }), let updated = readDevice(id) else { return }
        if devices[index] != updated {
            devices[index] = updated
        }
    }

    private func readDevice(_ id: AudioObjectID) -> AudioDevice? {
        guard let uid = AudioProperty.readString(id, propertyAddress(kAudioDevicePropertyDeviceUID)),
              !uid.hasPrefix(VolumeMixerIdentifiers.tapDeviceUIDPrefix),
              uid != VirtualOutputDevice.uid else {
            return nil
        }
        return AudioDevice(
            id: id,
            uid: uid,
            name: AudioProperty.readString(id, propertyAddress(kAudioObjectPropertyName)) ?? uid,
            transportType: AudioProperty.read(id, propertyAddress(kAudioDevicePropertyTransportType), as: UInt32.self) ?? 0,
            output: DeviceControls.controls(id, .output),
            input: DeviceControls.controls(id, .input)
        )
    }

    private func makeListeners(for id: AudioObjectID) -> [AudioPropertyListener] {
        let addresses = DeviceControls.listenerAddresses(id, .output) + DeviceControls.listenerAddresses(id, .input)
        return addresses.compactMap { address in
            AudioPropertyListener(object: id, address: address) { [weak self] in
                self?.refresh(device: id)
            }
        }
    }
}

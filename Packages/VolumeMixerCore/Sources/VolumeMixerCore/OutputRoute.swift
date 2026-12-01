import CoreAudio
import Foundation

/// 음량을 조절한 소리를 내보낼 경로.
public struct OutputRoute: Hashable, Sendable {
    public struct SubDevice: Hashable, Sendable {
        public var uid: String
        public var usesDriftCompensation: Bool

        public init(uid: String, usesDriftCompensation: Bool) {
            self.uid = uid
            self.usesDriftCompensation = usesDriftCompensation
        }
    }

    public var deviceUID: String
    public var mainSubDeviceUID: String
    public var subDevices: [SubDevice]
    public var isStacked: Bool
    /// 왼쪽, 오른쪽에 쓸 채널 번호(0부터 시작).
    public var leftChannel: UInt32
    public var rightChannel: UInt32

    public init(deviceUID: String, mainSubDeviceUID: String, subDevices: [SubDevice], isStacked: Bool, leftChannel: UInt32 = 0, rightChannel: UInt32 = 1) {
        self.deviceUID = deviceUID
        self.mainSubDeviceUID = mainSubDeviceUID
        self.subDevices = subDevices
        self.isStacked = isStacked
        self.leftChannel = leftChannel
        self.rightChannel = rightChannel
    }
}

/// 앱의 소리를 어디로 다시 내보낼지 정한다.
public enum OutputRouteDecision: Equatable, Sendable {
    case defaultOutput
    case device(AudioObjectID)
    case unsupported

    /// 앱이 기본 출력과 다른 장치 하나만 쓰면 그 장치로 내보낸다. 기본 출력으로 보내면 앱의 소리가
    /// 경로를 바꾸거나, 가상 장치를 거쳐 다시 그 앱으로 들어가 소리가 울릴 수 있다.
    /// 탭은 앱의 모든 출력을 막으므로, 여러 장치나 숨겨진 장치로 내보내는 앱은 일부 경로의 소리를
    /// 잃지 않도록 지원하지 않는다.
    public static func decide(
        processDevices: Set<AudioObjectID>,
        defaultDevices: Set<AudioObjectID>,
        publicOutputDevices: [AudioObjectID]
    ) -> OutputRouteDecision {
        if processDevices.isSubset(of: defaultDevices) {
            return .defaultOutput
        }
        if processDevices.count == 1, let device = processDevices.first, publicOutputDevices.contains(device) {
            return .device(device)
        }
        return .unsupported
    }
}

/// 현재 장치 상태에서 출력 경로를 만든다. 호출할 때마다 Core Audio를 읽는다.
struct OutputRouteResolver {
    private let deviceIDsByUID: [String: AudioObjectID]
    private let publicOutputDevices: [AudioObjectID]
    private let defaultDevice: AudioObjectID?
    private let defaultRoute: OutputRoute?
    private let defaultDevices: Set<AudioObjectID>

    init() {
        let devices = AudioProperty.readArray(audioSystemObject, propertyAddress(kAudioHardwarePropertyDevices), as: AudioObjectID.self)
        var byUID: [String: AudioObjectID] = [:]
        var outputs: [AudioObjectID] = []
        for device in devices {
            guard let uid = AudioProperty.readString(device, propertyAddress(kAudioDevicePropertyDeviceUID)),
                  !uid.hasPrefix(VolumeMixerIdentifiers.tapDeviceUIDPrefix) else {
                continue
            }
            byUID[uid] = device
            if AudioProperty.channelCount(device, scope: kAudioObjectPropertyScopeOutput) > 0 {
                outputs.append(device)
            }
        }
        deviceIDsByUID = byUID
        publicOutputDevices = outputs

        let current = AudioProperty.read(audioSystemObject, propertyAddress(kAudioHardwarePropertyDefaultOutputDevice), as: AudioObjectID.self)
        defaultDevice = current.flatMap { $0 == kAudioObjectUnknown ? nil : $0 }
        if let defaultDevice {
            let route = Self.makeRoute(device: defaultDevice, deviceIDsByUID: byUID)
            defaultRoute = route
            var members: Set<AudioObjectID> = [defaultDevice]
            for sub in route?.subDevices ?? [] {
                if let id = byUID[sub.uid] {
                    members.insert(id)
                }
            }
            defaultDevices = members
        } else {
            defaultRoute = nil
            defaultDevices = []
        }
    }

    /// 특정 장치로 내보내는 경로.
    func route(forDevice device: AudioObjectID) -> OutputRoute? {
        Self.makeRoute(device: device, deviceIDsByUID: deviceIDsByUID)
    }

    /// 앱이 현재 쓰는 장치 목록으로 경로를 고른다.
    func route(forProcessDevices processDevices: Set<AudioObjectID>) -> Result<OutputRoute, AppVolumeError> {
        switch OutputRouteDecision.decide(processDevices: processDevices, defaultDevices: defaultDevices, publicOutputDevices: publicOutputDevices) {
        case .defaultOutput:
            guard let defaultRoute else { return .failure(.noOutputDevice) }
            return .success(defaultRoute)
        case .device(let device):
            guard let route = Self.makeRoute(device: device, deviceIDsByUID: deviceIDsByUID) else {
                return .failure(.unsupportedOutput)
            }
            return .success(route)
        case .unsupported:
            return .failure(.unsupportedOutput)
        }
    }

    /// 일반 장치는 그대로 쓰고, 다중 출력이나 통합 장치는 구성 장치를 복제한다.
    /// 다중 출력을 하위 장치로 직접 넣으면 통합 장치에 출력 스트림이 생기지 않기 때문이다.
    private static func makeRoute(device: AudioObjectID, deviceIDsByUID: [String: AudioObjectID]) -> OutputRoute? {
        guard let uid = AudioProperty.readString(device, propertyAddress(kAudioDevicePropertyDeviceUID)) else {
            return nil
        }
        let preferred = AudioProperty.readArray(
            device,
            propertyAddress(kAudioDevicePropertyPreferredChannelsForStereo, scope: kAudioObjectPropertyScopeOutput),
            as: UInt32.self
        )
        let left = preferred.count == 2 && preferred[0] > 0 ? preferred[0] - 1 : 0
        let right = preferred.count == 2 && preferred[1] > 0 ? preferred[1] - 1 : 1

        let transport = AudioProperty.read(device, propertyAddress(kAudioDevicePropertyTransportType), as: UInt32.self)
        if transport == kAudioDeviceTransportTypeAggregate,
           let composition = AudioProperty.readDictionary(device, propertyAddress(kAudioAggregateDevicePropertyComposition)) {
            return makeRoute(composition: composition, deviceUID: uid, availableUIDs: Set(deviceIDsByUID.keys), left: left, right: right)
        }
        return OutputRoute(
            deviceUID: uid,
            mainSubDeviceUID: uid,
            subDevices: [OutputRoute.SubDevice(uid: uid, usesDriftCompensation: false)],
            isStacked: false,
            leftChannel: left,
            rightChannel: right
        )
    }

    /// 지금 연결되지 않은 구성 장치는 뺀다. 장치가 연결되면 경로가 달라져 세션을 다시 만든다.
    static func makeRoute(composition: [String: Any], deviceUID: String, availableUIDs: Set<String>, left: UInt32, right: UInt32) -> OutputRoute? {
        let entries = composition[kAudioAggregateDeviceSubDeviceListKey] as? [[String: Any]] ?? []
        let isStacked = (composition[kAudioAggregateDeviceIsStackedKey] as? Int ?? 0) != 0
        let configuredMain = composition[kAudioAggregateDeviceMainSubDeviceKey] as? String

        let available = entries.compactMap { entry -> OutputRoute.SubDevice? in
            guard let uid = entry[kAudioSubDeviceUIDKey] as? String, availableUIDs.contains(uid) else {
                return nil
            }
            let drift = (entry[kAudioSubDeviceDriftCompensationKey] as? Int ?? 0) != 0
            return OutputRoute.SubDevice(uid: uid, usesDriftCompensation: drift)
        }
        guard let first = available.first else { return nil }

        let main = available.contains { $0.uid == configuredMain } ? configuredMain! : first.uid
        // 기준 장치를 뺀 나머지는 시계가 다르므로 드리프트 보정이 필요하다.
        let subDevices = available.map { sub in
            OutputRoute.SubDevice(uid: sub.uid, usesDriftCompensation: sub.uid == main ? false : true)
        }
        return OutputRoute(
            deviceUID: deviceUID,
            mainSubDeviceUID: main,
            subDevices: subDevices,
            isStacked: isStacked,
            leftChannel: left,
            rightChannel: right
        )
    }
}

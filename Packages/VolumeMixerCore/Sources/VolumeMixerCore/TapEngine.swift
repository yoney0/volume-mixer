import CGainProcessor
import CoreAudio
import Foundation
import os

private let logger = Logger(subsystem: "com.yun.VolumeMixer", category: "tap")

/// 오디오 스레드와 공유하는 음량 처리기. 세션과 메인 스레드가 함께 보유한다.
final class GainHandle: @unchecked Sendable {
    let pointer: OpaquePointer

    init?(gain: Float) {
        guard let pointer = VMGainProcessorCreate(gain, 0) else { return nil }
        self.pointer = pointer
    }

    deinit {
        VMGainProcessorDestroy(pointer)
    }

    func setGain(_ gain: Float) {
        VMGainProcessorSetTargetGain(pointer, gain)
    }
}

/// 앱 하나의 탭, 비공개 통합 장치, 오디오 콜백을 묶는다. 작업 큐에서만 사용한다.
final class CoreAudioTapSession {
    private let description: CATapDescription
    private let gain: GainHandle
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?

    init(target: TapTarget, route: OutputRoute, gain: GainHandle) throws(AppVolumeError) {
        self.gain = gain

        let description = CATapDescription()
        description.name = "VolumeMixer"
        description.uuid = UUID()
        description.isMixdown = true
        description.isMono = false
        description.isExclusive = false
        description.isPrivate = true
        description.muteBehavior = .mutedWhenTapped
        description.isProcessRestoreEnabled = true
        Self.apply(target, to: description)
        self.description = description

        do throws(AppVolumeError) {
            try start(route: route)
        } catch {
            stop()
            throw error
        }
    }

    private static func apply(_ target: TapTarget, to description: CATapDescription) {
        description.bundleIDs = target.bundleIDs.sorted()
        description.processes = target.processObjects.sorted()
    }

    private func start(route: OutputRoute) throws(AppVolumeError) {
        var status = AudioHardwareCreateProcessTap(description, &tapID)
        guard status == noErr else {
            tapID = AudioObjectID(kAudioObjectUnknown)
            throw .tapCreationFailed(status)
        }

        let subDevices: [[String: Any]] = route.subDevices.map {
            [
                kAudioSubDeviceUIDKey: $0.uid,
                kAudioSubDeviceDriftCompensationKey: $0.usesDriftCompensation,
            ]
        }
        let composition: [String: Any] = [
            kAudioAggregateDeviceNameKey: "VolumeMixer Tap",
            kAudioAggregateDeviceUIDKey: VolumeMixerIdentifiers.tapDeviceUIDPrefix + UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: route.mainSubDeviceUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: route.isStacked,
            // 앱이 소리를 내기 시작할 때 오디오 처리를 시작한다. 그전까지 출력 장치를 깨우지 않는다.
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: subDevices,
            kAudioAggregateDeviceTapListKey: [
                [
                    kAudioSubTapDriftCompensationKey: true,
                    kAudioSubTapUIDKey: description.uuid.uuidString,
                ],
            ],
        ]
        status = AudioHardwareCreateAggregateDevice(composition as CFDictionary, &aggregateID)
        guard status == noErr else {
            aggregateID = AudioObjectID(kAudioObjectUnknown)
            throw .aggregateCreationFailed(status)
        }

        let sampleRate = AudioProperty.read(aggregateID, propertyAddress(kAudioDevicePropertyNominalSampleRate), as: Double.self) ?? 48_000
        VMGainProcessorSetSampleRate(gain.pointer, sampleRate)
        VMGainProcessorSetOutputChannels(gain.pointer, route.leftChannel, route.rightChannel)
        VMGainProcessorSetTapChannelCount(gain.pointer, 2)

        let clientData = UnsafeMutableRawPointer(gain.pointer)
        status = AudioDeviceCreateIOProcID(aggregateID, VMGainProcessorIOProc, clientData, &procID)
        guard status == noErr else {
            procID = nil
            throw .ioStartFailed(status)
        }
        status = AudioDeviceStart(aggregateID, procID)
        guard status == noErr else {
            throw .ioStartFailed(status)
        }
    }

    /// 탭 대상만 바꾼다. 소리가 끊기지 않는다.
    func update(target: TapTarget) -> OSStatus {
        Self.apply(target, to: description)
        var address = propertyAddress(kAudioTapPropertyDescription)
        var reference = Unmanaged.passUnretained(description)
        return withUnsafeMutablePointer(to: &reference) { pointer in
            AudioObjectSetPropertyData(tapID, &address, 0, nil, UInt32(MemoryLayout<Unmanaged<CATapDescription>>.size), pointer)
        }
    }

    func stop() {
        if aggregateID != kAudioObjectUnknown, let procID {
            AudioDeviceStop(aggregateID, procID)
            AudioDeviceDestroyIOProcID(aggregateID, procID)
        }
        procID = nil
        if aggregateID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(aggregateID)
            aggregateID = AudioObjectID(kAudioObjectUnknown)
        }
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
    }
}

/// 세션 생성과 제거는 수십 ms가 걸릴 수 있어 별도 직렬 큐에서 처리한다.
final class TapWorker: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.yun.VolumeMixer.tap-worker", qos: .userInitiated)
    private var sessions: [AppID: CoreAudioTapSession] = [:]

    func start(_ app: AppID, target: TapTarget, route: OutputRoute, gain: GainHandle, completion: @escaping @Sendable (AppVolumeError?) -> Void) {
        queue.async { [self] in
            sessions.removeValue(forKey: app)?.stop()
            do throws(AppVolumeError) {
                sessions[app] = try CoreAudioTapSession(target: target, route: route, gain: gain)
                logger.notice("session started app=\(app.bundleID, privacy: .public) device=\(route.deviceUID, privacy: .public)")
                completion(nil)
            } catch {
                logger.error("session failed app=\(app.bundleID, privacy: .public) error=\(String(describing: error), privacy: .public)")
                completion(error)
            }
        }
    }

    func stop(_ app: AppID) {
        queue.async { [self] in
            sessions.removeValue(forKey: app)?.stop()
            logger.notice("session stopped app=\(app.bundleID, privacy: .public)")
        }
    }

    func update(_ app: AppID, target: TapTarget) {
        queue.async { [self] in
            guard let status = sessions[app]?.update(target: target), status != noErr else { return }
            logger.error("target update failed app=\(app.bundleID, privacy: .public) status=\(status)")
        }
    }

    /// 앱을 끝낼 때 호출한다. 모든 세션이 정리될 때까지 기다린다.
    func stopAllAndWait() {
        queue.sync {
            sessions.values.forEach { $0.stop() }
            sessions.removeAll()
        }
    }
}

/// 재조정 결과를 실제 세션에 적용한다.
@MainActor
final class TapEngine {
    private let worker = TapWorker()
    private var gains: [AppID: GainHandle] = [:]
    /// 앞선 시작 요청의 결과가 늦게 도착해도 무시하기 위한 세대 번호.
    private var generations: [AppID: Int] = [:]

    var onSessionStarted: ((AppID) -> Void)?
    var onSessionFailed: ((AppID, AppVolumeError) -> Void)?

    func perform(_ actions: [TapAction]) {
        for action in actions {
            switch action {
            case .start(let app, let target, let route, let gain),
                 .restart(let app, let target, let route, let gain):
                start(app, target: target, route: route, gain: gain)
            case .stop(let app):
                generations[app, default: 0] += 1
                gains.removeValue(forKey: app)
                worker.stop(app)
            case .setGain(let app, let gain):
                gains[app]?.setGain(gain)
            case .updateTarget(let app, let target):
                worker.update(app, target: target)
            }
        }
    }

    /// 슬라이더를 움직이는 동안 재조정을 기다리지 않고 바로 반영한다.
    func setGainImmediately(_ gain: Float, for app: AppID) {
        gains[app]?.setGain(gain)
    }

    func stopAllAndWait() {
        worker.stopAllAndWait()
        gains.removeAll()
    }

    private func start(_ app: AppID, target: TapTarget, route: OutputRoute, gain: Float) {
        guard let handle = GainHandle(gain: gain) else {
            onSessionFailed?(app, .ioStartFailed(-1))
            return
        }
        let generation = generations[app, default: 0] + 1
        generations[app] = generation
        gains[app] = handle
        worker.start(app, target: target, route: route, gain: handle) { [weak self] error in
            Task { @MainActor [weak self] in
                guard let self, self.generations[app] == generation else { return }
                if let error {
                    self.gains.removeValue(forKey: app)
                    self.onSessionFailed?(app, error)
                } else {
                    self.onSessionStarted?(app)
                }
            }
        }
    }
}

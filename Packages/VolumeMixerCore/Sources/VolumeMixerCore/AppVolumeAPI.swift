import CoreAudio
import Foundation

/// 앱 식별자. 앱을 다시 실행해도 유지되도록 PID 대신 번들 ID를 쓴다.
public struct AppID: Hashable, Codable, Sendable, CustomStringConvertible {
    public let bundleID: String

    public init(bundleID: String) {
        self.bundleID = bundleID
    }

    public var description: String { bundleID }
}

/// 사용자가 원하는 앱 음량.
public struct AppVolume: Equatable, Codable, Sendable {
    /// 슬라이더 위치. 0.0...1.0
    public var level: Float
    public var isMuted: Bool

    public init(level: Float = 1, isMuted: Bool = false) {
        self.level = level.isFinite ? min(max(level, 0), 1) : 1
        self.isMuted = isMuted
    }

    public static let unity = AppVolume()

    /// 음량 100%이고 음소거가 아니면 탭이 필요 없다.
    public var isUnity: Bool { level >= 1 && !isMuted }

    /// 오디오에 곱할 실제 배율.
    public var gain: Float { isMuted ? 0 : VolumeCurve.gain(forLevel: level) }
}

/// 패널의 앱 목록에 넣을지 정한다.
public enum AppListing {
    /// 소리가 멈춘 앱을 목록에 남겨 두는 시간.
    public static let recentlyPlayedDuration: TimeInterval = 60

    /// 소리를 내는 중이거나, 방금 소리를 냈거나, 음량을 조절해 둔 앱을 표시한다.
    public static func isListed(isPlaying: Bool, lastPlayedAt: Date?, volume: AppVolume, now: Date) -> Bool {
        if isPlaying || !volume.isUnity {
            return true
        }
        guard let lastPlayedAt else { return false }
        return now.timeIntervalSince(lastPlayedAt) < recentlyPlayedDuration
    }
}

/// 슬라이더 위치를 사람의 청감에 가까운 배율로 바꾼다.
public enum VolumeCurve {
    public static func gain(forLevel level: Float) -> Float {
        let clamped = level.isFinite ? min(max(level, 0), 1) : 1
        return clamped * clamped
    }
}

public enum AppVolumeError: Error, Equatable, Sendable {
    case permissionDenied
    case noOutputDevice
    /// 앱이 숨겨진 장치로 출력하고 있어 안전하게 다시 내보낼 곳을 알 수 없다.
    case unsupportedOutput
    case tapCreationFailed(OSStatus)
    case aggregateCreationFailed(OSStatus)
    case ioStartFailed(OSStatus)
}

public enum AppAudioStatus: Equatable, Sendable {
    /// 탭 없음. 원음 그대로 출력된다.
    case passthrough
    /// 탭 구성 중.
    case starting
    /// 탭으로 음량을 조절하는 중.
    case active
    /// 탭은 준비됐고 앱이 소리를 내지 않는다.
    case waitingForApp
    case failed(AppVolumeError)
}

/// 패널에 표시할 앱 정보.
public struct AudioApp: Identifiable, Equatable, Sendable {
    public let id: AppID
    public var name: String
    public var bundleURL: URL?
    public var isPlaying: Bool
    public var volume: AppVolume
    public var status: AppAudioStatus

    public init(id: AppID, name: String, bundleURL: URL?, isPlaying: Bool, volume: AppVolume, status: AppAudioStatus) {
        self.id = id
        self.name = name
        self.bundleURL = bundleURL
        self.isPlaying = isPlaying
        self.volume = volume
        self.status = status
    }
}

/// 앱별 볼륨을 지정하는 API.
///
/// setter는 원하는 상태만 기록하고 바로 반환한다. 앱이 꺼져 있거나 장치가 바뀌어도 호출 방식은 같고,
/// 실제 적용 결과와 실패는 `status(of:)`로 확인한다.
@MainActor
public protocol AppVolumeControlling: AnyObject {
    var apps: [AudioApp] { get }
    func volume(of app: AppID) -> AppVolume
    func status(of app: AppID) -> AppAudioStatus
    func setVolume(_ level: Float, for app: AppID)
    func setMuted(_ muted: Bool, for app: AppID)
    func reset(_ app: AppID)
}

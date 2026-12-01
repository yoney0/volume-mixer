import CoreAudio
import Foundation

/// 시스템 오디오 녹음 권한.
///
/// 공개 API가 없어 TCC의 비공개 함수를 동적으로 찾아 쓴다. 함수를 찾지 못하면 허용된 것으로 보고
/// 탭 생성을 시도하며, 이때는 시스템이 직접 권한을 묻는다.
public enum AudioCapturePermission {
    public enum State: Equatable, Sendable {
        case authorized
        case denied
        case notDetermined
    }

    private typealias PreflightFunction = @convention(c) (CFString, CFDictionary?) -> Int
    private typealias RequestFunction = @convention(c) (CFString, CFDictionary?, @escaping @convention(block) (Bool) -> Void) -> Void

    private static var service: CFString { "kTCCServiceAudioCapture" as CFString }

    private static func symbol(_ name: String) -> UnsafeMutableRawPointer? {
        guard let handle = dlopen("/System/Library/PrivateFrameworks/TCC.framework/Versions/A/TCC", RTLD_NOW) else {
            return nil
        }
        return dlsym(handle, name)
    }

    public static func current() -> State {
        guard let pointer = symbol("TCCAccessPreflight") else {
            return .authorized
        }
        let function = unsafeBitCast(pointer, to: PreflightFunction.self)
        switch function(service, nil) {
        case 0: return .authorized
        case 1: return .denied
        default: return .notDetermined
        }
    }

    /// 권한 창을 띄우고 사용자의 응답을 기다린다.
    public static func request() async -> Bool {
        guard let pointer = symbol("TCCAccessRequest") else {
            return true
        }
        let function = unsafeBitCast(pointer, to: RequestFunction.self)
        return await withCheckedContinuation { continuation in
            function(service, nil) { granted in
                continuation.resume(returning: granted)
            }
        }
    }

    /// 시스템 설정의 해당 권한 화면.
    public static let settingsURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture")!
}

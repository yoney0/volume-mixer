import Foundation

/// 마우스 휠과 트랙패드 입력을 볼륨 변화량으로 바꾼다.
public enum VolumeScroll {
    /// 트랙패드를 이만큼(포인트) 밀면 볼륨 전체 범위를 지난다.
    public static let pointsPerFullRange = 400.0

    /// 위나 오른쪽으로 민 양이다. 자연스러운 스크롤 설정과 상관없이 위와 오른쪽이 양수이고, 더 많이 움직인 축을 따른다.
    /// 손을 뗀 뒤의 관성 입력은 볼륨이 혼자 움직이지 않도록 0으로 본다.
    public static func amount(
        deltaX: Double,
        deltaY: Double,
        isDirectionInverted: Bool,
        isMomentum: Bool
    ) -> Double {
        guard !isMomentum else { return 0 }
        let up = isDirectionInverted ? -deltaY : deltaY
        let right = isDirectionInverted ? deltaX : -deltaX
        return abs(deltaY) >= abs(deltaX) ? up : right
    }

    /// 트랙패드로 민 양을 볼륨 변화량으로 바꾼다. 민 거리에 비례한다.
    public static func change(forPreciseAmount amount: Double) -> Float {
        Float(amount / pointsPerFullRange)
    }
}

/// 마우스 휠을 돌리는 빠르기에 따라 한 칸에 움직일 퍼센트를 정한다.
///
/// 초당 7칸보다 느리게 돌리면 한 칸에 1%, 초당 7칸 이상이면 5%, 초당 20칸 이상이면 10%씩 움직인다.
/// 빠르기는 칸 사이의 시간으로 잰다. 시스템이 휠 입력에 붙이는 가속은 스크롤 속도 설정과 마우스에 따라 크게 달라 쓰지 않는다.
public struct WheelAcceleration: Sendable {
    /// 휠을 초당 notchesPerSecond칸 이상으로 돌리면 한 칸에 percent만큼 움직인다.
    public struct Level: Sendable {
        public let notchesPerSecond: Double
        public let percent: Int
    }

    /// 가장 느릴 때 한 칸에 움직이는 퍼센트. 첫 단계보다 느리게 돌리면 이만큼 움직인다.
    public static let minimumPercent = 1
    /// 빠르기 단계. 느린 단계부터 차례로 둔다. 단계 사이의 값은 쓰지 않는다.
    public static let levels = [
        Level(notchesPerSecond: 7, percent: 5),
        Level(notchesPerSecond: 20, percent: 10),
    ]
    /// 가장 빠르게 돌릴 때 한 칸에 움직이는 퍼센트.
    public static var maximumPercent: Int { levels.last?.percent ?? minimumPercent }
    /// 입력이 이 시간 넘게 끊기거나 방향이 바뀌면 다시 1%부터 시작한다.
    public static let resetInterval: TimeInterval = 0.3
    /// 빠르기를 새로 잴 때 칸 사이 시간의 처음 값. 첫 단계의 경계에서 시작하므로, 그보다 느리게 돌리면
    /// 처음부터 끝까지 1%로 움직이고, 처음 값 때문에 잠깐 빨라졌다가 돌아오는 일이 없다.
    private static let startInterval: TimeInterval = 1 / (levels.first?.notchesPerSecond ?? 1)
    /// 새 칸 사이 시간을 평균에 반영하는 비율. 휠이 한 번 튀어도 가장 큰 단계로 바로 뛰지 않고, 이어 돌릴수록 점점 빨라진다.
    private static let smoothing = 0.5

    private var averageInterval = WheelAcceleration.startInterval
    private var lastTime: TimeInterval?
    private var lastDirection = 0

    public init() {}

    /// 이번 칸에 움직일 퍼센트. direction은 커지는 쪽이 양수, 작아지는 쪽이 음수다.
    public mutating func percent(direction: Int, at time: TimeInterval) -> Int {
        let sign = direction.signum()
        defer {
            self.lastTime = time
            self.lastDirection = sign
        }
        guard let previous = lastTime, sign == lastDirection, time - previous < Self.resetInterval else {
            averageInterval = Self.startInterval
            return Self.minimumPercent
        }
        averageInterval += (max(time - previous, 0) - averageInterval) * Self.smoothing
        let rate = 1 / averageInterval
        return Self.levels.last(where: { rate >= $0.notchesPerSecond })?.percent ?? Self.minimumPercent
    }
}

/// 스크롤 입력을 목록에서 움직일 칸 수로 바꾼다. 손가락이나 휠을 아래로 밀면 양수다.
public struct ScrollStepper: Sendable {
    /// 트랙패드를 이만큼(포인트) 밀면 한 칸 움직인다.
    public static let pointsPerStep = 30.0
    /// 트랙패드 입력이 이 시간 동안 끊기면 쌓인 거리를 버린다.
    public static let resetInterval: TimeInterval = 0.3

    private var pendingPoints = 0.0
    private var lastEventTime: TimeInterval = 0

    public init() {}

    /// 마우스 휠은 입력 한 번이 한 칸이다. 관성 입력은 목록이 혼자 움직이지 않도록 무시한다.
    public mutating func steps(
        deltaY: Double,
        hasPreciseDeltas: Bool,
        isDirectionInverted: Bool,
        isMomentum: Bool,
        at time: TimeInterval
    ) -> Int {
        guard !isMomentum else { return 0 }
        let down = isDirectionInverted ? deltaY : -deltaY
        guard down != 0 else { return 0 }
        guard hasPreciseDeltas else { return down > 0 ? 1 : -1 }

        if time - lastEventTime >= Self.resetInterval {
            pendingPoints = 0
        }
        lastEventTime = time
        pendingPoints += down
        let steps = Int((pendingPoints / Self.pointsPerStep).rounded(.towardZero))
        pendingPoints -= Double(steps) * Self.pointsPerStep
        return steps
    }
}

/// 연속된 스크롤을 누적한다.
///
/// 장치가 볼륨을 일정한 단계로 반올림하면, 읽어 온 값에 작은 변화를 더하는 것만으로는 값이 움직이지 않는다.
/// 입력이 이어지는 동안에는 읽어 온 값 대신 누적한 값에 더한다.
public struct VolumeScrollAccumulator: Sendable {
    /// 마지막 입력 후 이 시간이 지나면 실제 값에서 다시 시작한다.
    public static let resetInterval: TimeInterval = 0.5

    private var target: Float?
    private var lastEventTime: TimeInterval = 0

    public init() {}

    /// 트랙패드처럼 잘게 이어지는 변화량을 더한다.
    public mutating func apply(change: Float, current: Float, at time: TimeInterval) -> Float {
        record(min(max(start(current: current, at: time) + change, 0), 1), at: time)
    }

    /// 마우스 휠처럼 1% 단위로 움직인다. 값이 1% 눈금 사이에 있으면 움직이는 쪽의 가장 가까운 눈금까지를 첫 1%로 센다.
    public mutating func apply(percentSteps steps: Int, current: Float, at time: TimeInterval) -> Float {
        let percent = Double(start(current: current, at: time)) * 100
        // 0.45처럼 Float로 정확히 나타낼 수 없는 값도 45% 눈금 위에 있는 것으로 본다.
        let snapped = abs(percent - percent.rounded()) < 0.01 ? percent.rounded() : percent
        let next = steps >= 0 ? snapped.rounded(.down) + Double(steps) : snapped.rounded(.up) + Double(steps)
        return record(Float(min(max(next, 0), 100) / 100), at: time)
    }

    private func start(current: Float, at time: TimeInterval) -> Float {
        if let target, time - lastEventTime < Self.resetInterval {
            return target
        }
        return current
    }

    private mutating func record(_ value: Float, at time: TimeInterval) -> Float {
        target = value
        lastEventTime = time
        return value
    }
}

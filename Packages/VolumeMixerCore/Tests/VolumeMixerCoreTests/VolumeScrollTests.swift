import Foundation
import Testing
import VolumeMixerCore

private func amount(
    x: Double = 0,
    y: Double = 0,
    inverted: Bool = false,
    momentum: Bool = false
) -> Double {
    VolumeScroll.amount(deltaX: x, deltaY: y, isDirectionInverted: inverted, isMomentum: momentum)
}

private func isClose(_ value: Float, _ expected: Float) -> Bool {
    abs(value - expected) < 0.0001
}

@Suite("볼륨 스크롤")
struct VolumeScrollTests {
    @Test("자연스러운 스크롤 설정과 상관없이 위로 밀면 커진다")
    func upIncreases() {
        #expect(amount(y: 40, inverted: false) > 0)
        #expect(amount(y: -40, inverted: true) > 0)
        #expect(amount(y: -40, inverted: false) < 0)
        #expect(amount(y: 40, inverted: true) < 0)
    }

    @Test("자연스러운 스크롤 설정과 상관없이 오른쪽으로 밀면 커진다")
    func rightIncreases() {
        #expect(amount(x: -40, inverted: false) > 0)
        #expect(amount(x: 40, inverted: true) > 0)
        #expect(amount(x: 40, inverted: false) < 0)
        #expect(amount(x: -40, inverted: true) < 0)
    }

    @Test("더 많이 움직인 축을 따른다")
    func followsDominantAxis() {
        #expect(amount(x: 5, y: 40) > 0)
        #expect(amount(x: 40, y: 5) < 0)
    }

    @Test("트랙패드는 움직인 거리에 비례한다")
    func preciseDeltasAreProportional() {
        #expect(isClose(VolumeScroll.change(forPreciseAmount: VolumeScroll.pointsPerFullRange), 1))
        #expect(isClose(VolumeScroll.change(forPreciseAmount: 40), Float(40 / VolumeScroll.pointsPerFullRange)))
    }

    @Test("관성 입력과 움직임 없는 입력은 무시한다")
    func ignoresMomentumAndZero() {
        #expect(amount(y: 40, momentum: true) == 0)
        #expect(amount() == 0)
    }
}

@Suite("휠 가속")
struct WheelAccelerationTests {
    /// 같은 방향으로 일정한 간격의 칸을 넣고, 칸마다 움직인 퍼센트를 돌려준다.
    private func percents(count: Int, interval: TimeInterval, direction: Int = 1) -> [Int] {
        var acceleration = WheelAcceleration()
        return (0..<count).map { acceleration.percent(direction: direction, at: 100 + Double($0) * interval) }
    }

    /// 같은 빠르기로 오래 돌렸을 때 한 칸에 움직이는 퍼센트.
    private func steadyPercent(notchesPerSecond: Double) -> Int? {
        percents(count: 30, interval: 1 / notchesPerSecond).last
    }

    @Test("초당 7칸보다 느리게 돌리면 처음부터 끝까지 한 칸에 1%씩 움직인다")
    func slowWheelMovesOnePercent() {
        #expect(percents(count: 10, interval: 0.2).allSatisfy { $0 == 1 })
        #expect(percents(count: 10, interval: 0.15).allSatisfy { $0 == 1 })
    }

    @Test("초당 7칸 미만은 1%, 7칸 이상은 5%, 20칸 이상은 10%다")
    func steadySpeedUsesLevels() {
        #expect(steadyPercent(notchesPerSecond: 4) == 1)
        #expect(steadyPercent(notchesPerSecond: 6.5) == 1)
        #expect(steadyPercent(notchesPerSecond: 7.5) == 5)
        #expect(steadyPercent(notchesPerSecond: 10) == 5)
        #expect(steadyPercent(notchesPerSecond: 19) == 5)
        #expect(steadyPercent(notchesPerSecond: 21) == 10)
        #expect(steadyPercent(notchesPerSecond: 60) == 10)
    }

    @Test("한 칸은 1%, 5%, 10% 가운데 하나다")
    func onlyDefinedLevels() {
        for rate in stride(from: 5.0, through: 80, by: 1) {
            #expect(percents(count: 20, interval: 1 / rate).allSatisfy { [1, 5, 10].contains($0) })
        }
    }

    @Test("빠르게 이어 돌리면 한 칸이 점점 커지고 상한을 넘지 않는다")
    func fastWheelAccelerates() {
        let steps = percents(count: 12, interval: 0.02)
        #expect(steps.first == WheelAcceleration.minimumPercent)
        #expect(zip(steps, steps.dropFirst()).allSatisfy { $0 <= $1 })
        #expect(steps.last == WheelAcceleration.maximumPercent)
        #expect(steps.allSatisfy { $0 <= WheelAcceleration.maximumPercent })
    }

    @Test("작아지는 쪽도 같은 크기로 움직인다")
    func directionDoesNotChangeSize() {
        #expect(percents(count: 12, interval: 0.02, direction: -1) == percents(count: 12, interval: 0.02))
    }

    @Test("천천히 돌리다 휠이 한 번 튀어도 가장 큰 단계로 뛰지 않는다")
    func singleQuickTickStaysSmall() {
        var acceleration = WheelAcceleration()
        _ = acceleration.percent(direction: 1, at: 100)
        #expect(acceleration.percent(direction: 1, at: 100.2) == 1)
        #expect(acceleration.percent(direction: 1, at: 100.205) < WheelAcceleration.maximumPercent)
    }

    @Test("방향을 바꾸거나 잠시 멈추면 다시 1%부터 시작한다")
    func resetsOnReverseOrPause() {
        var acceleration = WheelAcceleration()
        var time = 100.0
        for _ in 0..<12 {
            _ = acceleration.percent(direction: 1, at: time)
            time += 0.02
        }
        #expect(acceleration.percent(direction: -1, at: time) == 1)
        for _ in 0..<12 {
            time += 0.02
            _ = acceleration.percent(direction: -1, at: time)
        }
        time += WheelAcceleration.resetInterval + 0.01
        #expect(acceleration.percent(direction: -1, at: time) == 1)
    }
}

@Suite("목록 스크롤")
struct ScrollStepperTests {
    private func steps(
        _ stepper: inout ScrollStepper,
        y: Double,
        precise: Bool = true,
        inverted: Bool = false,
        momentum: Bool = false,
        at time: TimeInterval = 100
    ) -> Int {
        stepper.steps(deltaY: y, hasPreciseDeltas: precise, isDirectionInverted: inverted, isMomentum: momentum, at: time)
    }

    @Test("자연스러운 스크롤 설정과 상관없이 아래로 밀면 다음 항목으로 간다")
    func downMovesToNext() {
        var stepper = ScrollStepper()
        #expect(steps(&stepper, y: -1, precise: false, inverted: false) == 1)
        #expect(steps(&stepper, y: 1, precise: false, inverted: true) == 1)
        #expect(steps(&stepper, y: 1, precise: false, inverted: false) == -1)
        #expect(steps(&stepper, y: -1, precise: false, inverted: true) == -1)
    }

    @Test("마우스 휠은 세기와 상관없이 입력 한 번이 한 칸이다")
    func wheelMovesOneStepPerEvent() {
        var stepper = ScrollStepper()
        #expect(steps(&stepper, y: -0.1, precise: false) == 1)
        #expect(steps(&stepper, y: -40, precise: false) == 1)
        #expect(steps(&stepper, y: 40, precise: false) == -1)
    }

    @Test("트랙패드는 일정 거리가 쌓여야 움직이고, 남은 거리를 이어 간다")
    func trackpadAccumulates() {
        var stepper = ScrollStepper()
        #expect(steps(&stepper, y: -20, at: 100.00) == 0)
        #expect(steps(&stepper, y: -20, at: 100.01) == 1)
        #expect(steps(&stepper, y: -20, at: 100.02) == 1)
        #expect(steps(&stepper, y: -70, at: 100.03) == 2)
        #expect(steps(&stepper, y: 15, at: 100.04) == 0)
        #expect(steps(&stepper, y: 30, at: 100.05) == -1)
    }

    @Test("트랙패드 입력이 끊기면 쌓인 거리를 버린다")
    func trackpadResetsAfterPause() {
        var stepper = ScrollStepper()
        #expect(steps(&stepper, y: -20, at: 100) == 0)
        #expect(steps(&stepper, y: -20, at: 100 + ScrollStepper.resetInterval + 0.01) == 0)
        #expect(steps(&stepper, y: -10, at: 100 + ScrollStepper.resetInterval + 0.02) == 1)
    }

    @Test("관성 입력과 움직임 없는 입력은 무시한다")
    func ignoresMomentumAndZero() {
        var stepper = ScrollStepper()
        #expect(steps(&stepper, y: -40, momentum: true) == 0)
        #expect(steps(&stepper, y: -1, precise: false, momentum: true) == 0)
        #expect(steps(&stepper, y: 0) == 0)
        #expect(steps(&stepper, y: 0, precise: false) == 0)
    }
}

@Suite("볼륨 스크롤 누적")
struct VolumeScrollAccumulatorTests {
    @Test("장치가 값을 반올림해도 작은 변화가 쌓인다")
    func accumulatesThroughRounding() {
        var accumulator = VolumeScrollAccumulator()
        var result: Float = 0
        // 장치가 반올림해 읽어 온 값은 계속 0.5로 같다.
        for index in 0..<4 {
            result = accumulator.apply(change: 0.0025, current: 0.5, at: Double(index) * 0.01)
        }
        #expect(isClose(result, 0.51))
    }

    @Test("입력이 멈췄다 다시 시작하면 실제 값에서 시작한다")
    func restartsFromCurrentValue() {
        var accumulator = VolumeScrollAccumulator()
        _ = accumulator.apply(change: 0.1, current: 0.5, at: 1)
        // 그사이 볼륨 키로 값이 바뀌었다.
        let result = accumulator.apply(change: 0.1, current: 0.2, at: 1 + VolumeScrollAccumulator.resetInterval)
        #expect(isClose(result, 0.3))
    }

    @Test("범위를 넘지 않고, 끝에서 방향을 바꾸면 바로 움직인다")
    func clampsAndReversesImmediately() {
        var accumulator = VolumeScrollAccumulator()
        #expect(accumulator.apply(change: 0.5, current: 0.9, at: 0) == 1)
        #expect(accumulator.apply(change: 0.5, current: 1, at: 0.01) == 1)
        #expect(isClose(accumulator.apply(change: -0.1, current: 1, at: 0.02), 0.9))
        #expect(accumulator.apply(change: -2, current: 0.9, at: 0.03) == 0)
    }

    @Test("휠은 1% 눈금에 맞춰 움직인다")
    func wheelSnapsToWholePercents() {
        var up = VolumeScrollAccumulator()
        #expect(isClose(up.apply(percentSteps: 1, current: 0.454, at: 0), 0.46))
        #expect(isClose(up.apply(percentSteps: 3, current: 0.454, at: 0.01), 0.49))
        var down = VolumeScrollAccumulator()
        #expect(isClose(down.apply(percentSteps: -1, current: 0.454, at: 0), 0.45))
        #expect(isClose(down.apply(percentSteps: -2, current: 0.454, at: 0.01), 0.43))
    }

    @Test("눈금 위의 값은 Float 오차가 있어도 한 칸을 온전히 움직인다")
    func wheelTreatsNearGridValuesAsOnGrid() {
        var up = VolumeScrollAccumulator()
        #expect(isClose(up.apply(percentSteps: 1, current: 0.45, at: 0), 0.46))
        var down = VolumeScrollAccumulator()
        #expect(isClose(down.apply(percentSteps: -1, current: 0.45, at: 0), 0.44))
    }

    @Test("휠도 범위를 넘지 않는다")
    func wheelClamps() {
        var accumulator = VolumeScrollAccumulator()
        #expect(accumulator.apply(percentSteps: 10, current: 0.95, at: 0) == 1)
        #expect(isClose(accumulator.apply(percentSteps: -10, current: 1, at: 0.01), 0.9))
        #expect(accumulator.apply(percentSteps: -100, current: 0.9, at: 0.02) == 0)
    }
}

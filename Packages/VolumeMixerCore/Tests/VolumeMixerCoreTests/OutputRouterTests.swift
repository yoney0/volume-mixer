import CGainProcessor
import CoreAudio
import Foundation
import Testing

/// 인터리브 스테레오 출력 버퍼를 만들어 한 번 렌더링한다.
private func render(_ router: OpaquePointer, frames: Int, channels: UInt32 = 2) -> [Float] {
    let count = frames * Int(channels)
    let pointer = UnsafeMutablePointer<Float>.allocate(capacity: count)
    defer { pointer.deallocate() }
    pointer.initialize(repeating: 9, count: count)
    let list = AudioBufferList.allocate(maximumBuffers: 1)
    defer { free(list.unsafeMutablePointer) }
    list[0] = AudioBuffer(mNumberChannels: channels, mDataByteSize: UInt32(count * MemoryLayout<Float>.size), mData: pointer)
    VMOutputRouterRender(router, list.unsafeMutablePointer)
    return Array(UnsafeBufferPointer(start: pointer, count: count))
}

/// 왼쪽 채널에 프레임 번호를, 오른쪽 채널에 음수를 넣는다.
private func ramp(from start: Int, frames: Int) -> [Float] {
    (start..<(start + frames)).flatMap { [Float($0), -Float($0)] }
}

private func makeRouter(capacity: UInt32 = 4_096, target: UInt32 = 256, sourceRate: Double = 48_000, deviceRate: Double = 48_000) -> OpaquePointer {
    let router = VMOutputRouterCreate(capacity)!
    VMOutputRouterConfigure(router, sourceRate, deviceRate, 0, 1, target)
    return router
}

@Suite("출력 라우터")
struct OutputRouterTests {
    @Test("목표량이 찰 때까지는 무음이다")
    func buffersBeforeStarting() {
        let router = makeRouter()
        defer { VMOutputRouterDestroy(router) }
        ramp(from: 0, frames: 100).withUnsafeBufferPointer { VMOutputRouterWrite(router, $0.baseAddress!, 100) }
        #expect(render(router, frames: 10) == [Float](repeating: 0, count: 20))
    }

    @Test("샘플레이트가 같으면 소리를 그대로 내보낸다")
    func passesThroughExactly() {
        let router = makeRouter()
        defer { VMOutputRouterDestroy(router) }
        ramp(from: 0, frames: 1_000).withUnsafeBufferPointer { VMOutputRouterWrite(router, $0.baseAddress!, 1_000) }
        // 시작하면 최근 256프레임 분량만 남기고 그 위치부터 재생한다.
        let output = render(router, frames: 100)
        #expect(output == ramp(from: 744, frames: 100))
        #expect(render(router, frames: 50) == ramp(from: 844, frames: 50))
    }

    @Test("소리가 모자라면 무음으로 채우고 다시 쌓일 때까지 기다린다")
    func underrunRecovers() {
        let router = makeRouter(target: 100)
        defer { VMOutputRouterDestroy(router) }
        ramp(from: 0, frames: 100).withUnsafeBufferPointer { VMOutputRouterWrite(router, $0.baseAddress!, 100) }
        let output = render(router, frames: 200)
        #expect(output[0] == 0)
        #expect(output[2] == 1)
        #expect(output[398] == 0)
        #expect(VMOutputRouterUnderrunCount(router) == 1)

        // 목표량이 다시 찰 때까지는 무음이다.
        ramp(from: 100, frames: 50).withUnsafeBufferPointer { VMOutputRouterWrite(router, $0.baseAddress!, 50) }
        #expect(render(router, frames: 10) == [Float](repeating: 0, count: 20))
    }

    @Test("너무 밀리면 건너뛰어 지연을 되돌린다")
    func skipsWhenFarBehind() {
        let router = makeRouter(capacity: 8_192, target: 100)
        defer { VMOutputRouterDestroy(router) }
        ramp(from: 0, frames: 100).withUnsafeBufferPointer { VMOutputRouterWrite(router, $0.baseAddress!, 100) }
        _ = render(router, frames: 10)
        ramp(from: 100, frames: 2_000).withUnsafeBufferPointer { VMOutputRouterWrite(router, $0.baseAddress!, 2_000) }
        let output = render(router, frames: 10)
        #expect(output[0] == 2_000)
        #expect(VMOutputRouterSkipCount(router) == 1)
    }

    @Test("샘플레이트가 다르면 비율에 맞춰 변환한다")
    func convertsSampleRate() {
        let router = makeRouter(target: 256, sourceRate: 48_000, deviceRate: 96_000)
        defer { VMOutputRouterDestroy(router) }
        ramp(from: 0, frames: 1_000).withUnsafeBufferPointer { VMOutputRouterWrite(router, $0.baseAddress!, 1_000) }
        let output = render(router, frames: 5)
        let left = stride(from: 0, to: output.count, by: 2).map { output[$0] }
        // 보간 필터의 계수 합은 1이고 좌우 대칭이라 직선은 직선으로 나온다. 값이 커서 float 반올림 오차만 허용한다.
        for (value, expected) in zip(left, [744, 744.5, 745, 745.5, 746] as [Float]) {
            #expect(abs(value - expected) < 0.01)
        }
    }

    @Test("버퍼가 많이 차면 조금 빠르게, 적으면 조금 느리게 재생한다")
    func correctsClockDrift() {
        let router = makeRouter(capacity: 16_384, target: 1_000)
        defer { VMOutputRouterDestroy(router) }
        ramp(from: 0, frames: 1_000).withUnsafeBufferPointer { VMOutputRouterWrite(router, $0.baseAddress!, 1_000) }
        _ = render(router, frames: 10)
        // 쓰는 쪽이 빠른 상황을 만든다.
        ramp(from: 1_000, frames: 3_000).withUnsafeBufferPointer { VMOutputRouterWrite(router, $0.baseAddress!, 3_000) }
        var last: [Float] = []
        for _ in 0..<200 {
            last = render(router, frames: 8)
        }
        let step = last[2] - last[0]
        #expect(step > 1)
        #expect(step <= 1.004)
        #expect(VMOutputRouterSkipCount(router) == 0)
    }

    @Test("지정한 출력 채널에만 쓰고, 모노 장치에는 합쳐 보낸다")
    func mapsChannels() {
        let mapped = VMOutputRouterCreate(4_096)!
        defer { VMOutputRouterDestroy(mapped) }
        VMOutputRouterConfigure(mapped, 48_000, 48_000, 2, 3, 10)
        [Float](repeating: 0.5, count: 40).withUnsafeBufferPointer { VMOutputRouterWrite(mapped, $0.baseAddress!, 20) }
        #expect(Array(render(mapped, frames: 2, channels: 4).prefix(4)) == [0, 0, 0.5, 0.5])

        let mono = VMOutputRouterCreate(4_096)!
        defer { VMOutputRouterDestroy(mono) }
        VMOutputRouterConfigure(mono, 48_000, 48_000, 0, 1, 10)
        (0..<20).flatMap { _ in [Float(0.75), Float(0.25)] }.withUnsafeBufferPointer { VMOutputRouterWrite(mono, $0.baseAddress!, 20) }
        #expect(render(mono, frames: 2, channels: 1) == [0.5, 0.5])
    }

    @Test("링 크기를 넘게 넣어도 최근 소리만 남긴다")
    func oversizedWrite() {
        let router = makeRouter(capacity: 128, target: 16)
        defer { VMOutputRouterDestroy(router) }
        ramp(from: 0, frames: 1_000).withUnsafeBufferPointer { VMOutputRouterWrite(router, $0.baseAddress!, 1_000) }
        let output = render(router, frames: 2)
        #expect(output[0] == 984)
    }
}

// MARK: - 음질

/// 재현할 수 있는 잡음을 만든다. 값이 조금만 바뀌어도 비교에서 드러난다.
private func noise(frames: Int) -> [Float] {
    var state: UInt32 = 0x1234_5678
    return (0..<(frames * 2)).map { _ in
        state = state &* 1_664_525 &+ 1_013_904_223
        return Float(Int32(bitPattern: state)) / Float(Int32.max)
    }
}

/// 두 채널에 같은 사인파를 넣는다. 위상은 프레임 번호로 정해 이어 붙여도 끊기지 않는다.
private func sine(frequency: Double, sampleRate: Double = 48_000, from start: Int, frames: Int, amplitude: Float = 0.5) -> [Float] {
    (start..<(start + frames)).flatMap { frame -> [Float] in
        let value = amplitude * Float(sin(2 * Double.pi * frequency * Double(frame) / sampleRate))
        return [value, value]
    }
}

private func write(_ router: OpaquePointer, _ samples: [Float]) {
    samples.withUnsafeBufferPointer {
        VMOutputRouterWrite(router, $0.baseAddress!, UInt32(samples.count / 2))
    }
}

private func leftChannel(_ samples: [Float]) -> [Float] {
    stride(from: 0, to: samples.count, by: 2).map { samples[$0] }
}

private func rootMeanSquare(_ samples: [Float]) -> Double {
    (samples.reduce(0) { $0 + Double($1) * Double($1) } / Double(samples.count)).squareRoot()
}

private func decibels(_ value: Double, relativeTo reference: Double) -> Double {
    20 * log10(value / reference)
}

@Suite("출력 라우터 음질")
struct OutputRouterQualityTests {
    @Test("샘플레이트가 같으면 어떤 소리도 한 비트도 바뀌지 않는다")
    func bitExact() {
        let target = 1_200
        let router = makeRouter(capacity: 16_384, target: UInt32(target))
        defer { VMOutputRouterDestroy(router) }
        let blocks = 200
        let blockFrames = 512
        let source = noise(frames: target + blocks * blockFrames)

        write(router, Array(source[0..<(target * 2)]))
        var output: [Float] = []
        for block in 0..<blocks {
            output += render(router, frames: blockFrames)
            let start = (target + block * blockFrames) * 2
            write(router, Array(source[start..<(start + blockFrames * 2)]))
        }
        #expect(output.map(\.bitPattern) == source[0..<output.count].map(\.bitPattern))
        #expect(VMOutputRouterInterpolatedFrameCount(router) == 0)
        #expect(VMOutputRouterRenderedFrameCount(router) == UInt64(blocks * blockFrames))
    }

    @Test("시계 보정이 끝나면 샘플 자리로 돌아와 다시 그대로 내보낸다")
    func returnsToExactAfterCorrection() {
        let router = makeRouter(capacity: 16_384, target: 1_000)
        defer { VMOutputRouterDestroy(router) }
        var written = 0
        func feed(_ frames: Int) {
            write(router, ramp(from: written, frames: frames))
            written += frames
        }
        feed(1_000)
        _ = render(router, frames: 256)
        feed(256)
        // 쓰는 쪽이 앞서 버퍼가 목표보다 60% 많이 쌓인 상황을 만든다.
        feed(600)

        for _ in 0..<2_000 {
            _ = render(router, frames: 256)
            feed(256)
        }
        let interpolated = VMOutputRouterInterpolatedFrameCount(router)
        #expect(interpolated > 0)
        #expect(interpolated < VMOutputRouterRenderedFrameCount(router) / 2)
        #expect(VMOutputRouterSkipCount(router) == 0)

        // 이제 프레임 번호가 정수로 하나씩 이어져야 한다.
        for _ in 0..<20 {
            let output = render(router, frames: 256)
            let left = leftChannel(output)
            for (current, next) in zip(left, left.dropFirst()) {
                #expect(next == current + 1)
            }
            #expect(left[0] == left[0].rounded())
            feed(256)
        }
        #expect(VMOutputRouterInterpolatedFrameCount(router) == interpolated)
    }

    @Test("보정 중에도 고음이 줄지 않는다", arguments: [
        (frequency: 1_000.0, tolerance: 0.02),
        (frequency: 5_000.0, tolerance: 0.02),
        (frequency: 10_000.0, tolerance: 0.02),
        (frequency: 16_000.0, tolerance: 0.1),
    ])
    func keepsHighFrequenciesDuringCorrection(frequency: Double, tolerance: Double) {
        let amplitude: Float = 0.5
        let router = makeRouter(capacity: 16_384, target: 1_000)
        defer { VMOutputRouterDestroy(router) }
        var written = 0
        func feed(_ frames: Int) {
            write(router, sine(frequency: frequency, from: written, frames: frames, amplitude: amplitude))
            written += frames
        }
        // 버퍼를 목표의 세 배로 채워 보정이 계속되게 한다.
        feed(1_000)
        _ = render(router, frames: 8)
        feed(2_008)

        let reference = Double(amplitude) / 2.0.squareRoot()
        let blockFrames = 480
        // 보정이 켜질 때까지 기다린다.
        for _ in 0..<50 {
            _ = render(router, frames: blockFrames)
            feed(blockFrames)
        }
        let before = VMOutputRouterInterpolatedFrameCount(router)
        // 읽는 위치의 소수 부분이 한 바퀴 이상 돌도록 충분히 듣는다. 0.3%이면 333프레임에 한 바퀴다.
        var worst = 0.0
        for _ in 0..<50 {
            let left = leftChannel(render(router, frames: blockFrames))
            feed(blockFrames)
            // 소수 부분이 거의 변하지 않는 짧은 구간으로 나눠 가장 나쁜 값을 본다.
            for start in stride(from: 0, to: blockFrames - 48, by: 48) {
                let level = decibels(rootMeanSquare(Array(left[start..<(start + 48)])), relativeTo: reference)
                worst = max(worst, abs(level))
            }
        }
        #expect(VMOutputRouterInterpolatedFrameCount(router) > before)
        #expect(worst < tolerance, "최대 차이 \(worst) dB")
    }

    @Test("샘플레이트를 변환해도 음량이 유지되고 접힘 소리가 줄어든다")
    func resamples() {
        func outputLevel(frequency: Double) -> Double {
            let router = makeRouter(capacity: 16_384, target: 1_000, sourceRate: 48_000, deviceRate: 44_100)
            defer { VMOutputRouterDestroy(router) }
            var written = 0
            func feed(_ frames: Int) {
                write(router, sine(frequency: frequency, from: written, frames: frames))
                written += frames
            }
            feed(1_000)
            var collected: [Float] = []
            for block in 0..<40 {
                let left = leftChannel(render(router, frames: 441))
                if block >= 5 {
                    collected += left
                }
                feed(480)
            }
            return rootMeanSquare(collected)
        }
        let reference = 0.5 / 2.0.squareRoot()
        #expect(abs(decibels(outputLevel(frequency: 1_000), relativeTo: reference)) < 0.05)
        // 44.1kHz로 내려가면 22.05kHz 위의 소리는 접혀 들리므로 줄여야 한다.
        #expect(decibels(outputLevel(frequency: 23_500), relativeTo: reference) < -20)
    }
}

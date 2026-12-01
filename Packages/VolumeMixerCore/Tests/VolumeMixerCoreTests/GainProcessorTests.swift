import CGainProcessor
import CoreAudio
import Foundation
import Testing

/// 버퍼 목록을 직접 구성해 처리기를 호출한다.
private func withBufferList<R>(_ channels: [[Float]], stride: [UInt32], _ body: (UnsafeMutablePointer<AudioBufferList>) -> R) -> (R, [[Float]]) {
    let count = channels.count
    let list = AudioBufferList.allocate(maximumBuffers: max(count, 1))
    defer { free(list.unsafeMutablePointer) }
    list.count = count
    var storage = channels
    var pointers: [UnsafeMutablePointer<Float>] = []
    for index in 0..<count {
        let pointer = UnsafeMutablePointer<Float>.allocate(capacity: storage[index].count)
        pointer.initialize(from: storage[index], count: storage[index].count)
        pointers.append(pointer)
        list[index] = AudioBuffer(
            mNumberChannels: stride[index],
            mDataByteSize: UInt32(storage[index].count * MemoryLayout<Float>.size),
            mData: pointer
        )
    }
    let result = body(list.unsafeMutablePointer)
    for index in 0..<count {
        storage[index] = Array(UnsafeBufferPointer(start: pointers[index], count: storage[index].count))
        pointers[index].deallocate()
    }
    return (result, storage)
}

/// 음량 변화가 끝난 상태에서 한 번 처리한 출력을 돌려준다.
private func process(gain: Float, input: [[Float]], inputChannels: [UInt32], output: [[Float]], outputChannels: [UInt32], configure: (OpaquePointer) -> Void = { _ in }) -> [[Float]] {
    let processor = VMGainProcessorCreate(gain, 48_000)!
    defer { VMGainProcessorDestroy(processor) }
    configure(processor)
    let (result, _) = withBufferList(input, stride: inputChannels) { inputList in
        withBufferList(output, stride: outputChannels) { outputList in
            VMGainProcessorProcess(processor, inputList, outputList)
        }.1
    }
    return result
}

@Suite("음량 처리기")
struct GainProcessorTests {
    private let stereoInput: [Float] = [0.5, -0.5, 0.25, -0.25]

    @Test("인터리브 스테레오 입력에 배율을 적용한다")
    func interleaved() {
        let output = process(gain: 0.5, input: [stereoInput], inputChannels: [2], output: [[Float](repeating: 9, count: 4)], outputChannels: [2])
        #expect(output == [[0.25, -0.25, 0.125, -0.125]])
    }

    @Test("배율 0이면 완전히 무음이다")
    func silence() {
        let output = process(gain: 0, input: [stereoInput], inputChannels: [2], output: [[Float](repeating: 9, count: 4)], outputChannels: [2])
        #expect(output == [[0, 0, 0, 0]])
    }

    @Test("탭 앞에 출력 장치의 입력 채널이 있으면 건너뛴다")
    func skipsDeviceInputStream() {
        let microphone: [Float] = [0.9, 0.9]
        let output = process(gain: 1, input: [microphone, stereoInput], inputChannels: [1, 2], output: [[Float](repeating: 9, count: 4)], outputChannels: [2])
        #expect(output == [stereoInput])
    }

    @Test("채널이 분리된 입력과 출력을 처리한다")
    func nonInterleaved() {
        let output = process(gain: 1, input: [[0.1, 0.2], [0.3, 0.4]], inputChannels: [1, 1], output: [[9, 9], [9, 9]], outputChannels: [1, 1])
        #expect(output == [[0.1, 0.2], [0.3, 0.4]])
    }

    @Test("모노 출력 장치에는 좌우를 합쳐 보낸다")
    func monoOutput() {
        let output = process(gain: 1, input: [[0.5, 0.25]], inputChannels: [2], output: [[9]], outputChannels: [1])
        #expect(output == [[0.375]])
    }

    @Test("지정한 출력 채널에만 쓰고 나머지는 비운다")
    func channelMapping() {
        let output = process(gain: 1, input: [[0.5, 0.25]], inputChannels: [2], output: [[9, 9, 9, 9]], outputChannels: [4]) {
            VMGainProcessorSetOutputChannels($0, 2, 3)
        }
        #expect(output == [[0, 0, 0.5, 0.25]])
    }

    @Test("입력이 없으면 출력은 무음이다")
    func noInput() {
        let processor = VMGainProcessorCreate(1, 48_000)!
        defer { VMGainProcessorDestroy(processor) }
        let (_, output) = withBufferList([[9, 9]], stride: [2]) { outputList in
            VMGainProcessorProcess(processor, nil, outputList)
        }
        #expect(output == [[0, 0]])
    }

    @Test("출력이 없어도 입력 크기를 측정한다")
    func noOutput() {
        let processor = VMGainProcessorCreate(1, 48_000)!
        defer { VMGainProcessorDestroy(processor) }
        _ = withBufferList([[0.5, 0.25]], stride: [2]) { inputList in
            VMGainProcessorProcess(processor, inputList, nil)
        }
        #expect(VMGainProcessorTakeInputPeak(processor) == 0.5)
        #expect(VMGainProcessorTakeOutputPeak(processor) == 0)
        #expect(VMGainProcessorFramesProcessed(processor) == 1)
    }

    @Test("음량을 바꾸면 값이 튀지 않고 부드럽게 변한다")
    func smoothing() {
        let processor = VMGainProcessorCreate(1, 48_000)!
        defer { VMGainProcessorDestroy(processor) }
        VMGainProcessorSetTargetGain(processor, 0)
        let frames = 9_600
        let input = [Float](repeating: 1, count: frames * 2)
        let (output, _) = withBufferList([input], stride: [2]) { inputList in
            withBufferList([[Float](repeating: 0, count: frames * 2)], stride: [2]) { outputList in
                VMGainProcessorProcess(processor, inputList, outputList)
            }.1
        }
        let left = (0..<frames).map { output[0][$0 * 2] }
        // 첫 샘플은 1에 가깝고 값이 계속 줄어들며, 200ms 뒤에는 0에 도달한다.
        #expect(left[0] > 0.99)
        #expect(left[480] > 0.3 && left[480] < 0.45)
        #expect(left[frames - 1] == 0)
        #expect(zip(left, left.dropFirst()).allSatisfy { $0 >= $1 })
    }

    @Test("잘못된 값은 0으로 처리한다")
    func invalidGain() {
        let processor = VMGainProcessorCreate(1, 48_000)!
        defer { VMGainProcessorDestroy(processor) }
        VMGainProcessorSetTargetGain(processor, .nan)
        #expect(VMGainProcessorGetTargetGain(processor) == 0)
        VMGainProcessorSetTargetGain(processor, -1)
        #expect(VMGainProcessorGetTargetGain(processor) == 0)
    }
}

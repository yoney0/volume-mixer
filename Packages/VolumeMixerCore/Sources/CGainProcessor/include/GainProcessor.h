#ifndef GAIN_PROCESSOR_H
#define GAIN_PROCESSOR_H

#include <CoreAudio/CoreAudio.h>
#include <stdint.h>

#if __has_attribute(swift_name)
#define VM_SWIFT_NAME(name) __attribute__((swift_name(#name)))
#else
#define VM_SWIFT_NAME(name)
#endif

#ifdef __cplusplus
extern "C" {
#endif

/// 오디오 스레드와 메인 스레드가 공유하는 불투명 상태.
typedef struct VMGainProcessor VMGainProcessor;

/// 초기 음량을 지정해 처리기를 만든다. 실패하면 NULL을 반환한다.
VMGainProcessor *_Nullable VMGainProcessorCreate(float initialGain, double sampleRate);
void VMGainProcessorDestroy(VMGainProcessor *_Nonnull processor);

/// 어느 스레드에서나 호출할 수 있다. 값은 0 이상으로 제한된다.
void VMGainProcessorSetTargetGain(VMGainProcessor *_Nonnull processor, float gain);
float VMGainProcessorGetTargetGain(const VMGainProcessor *_Nonnull processor);

/// 장치의 샘플레이트에 맞춰 음량 변화 속도를 정한다. 오디오 시작 전에 호출한다.
void VMGainProcessorSetSampleRate(VMGainProcessor *_Nonnull processor, double sampleRate);

/// 출력 장치에서 왼쪽, 오른쪽으로 쓸 채널(0부터 시작)을 정한다. 오디오 시작 전에 호출한다.
void VMGainProcessorSetOutputChannels(VMGainProcessor *_Nonnull processor, uint32_t left, uint32_t right);
/// 입력 끝에서 몇 개 채널이 탭인지 정한다. 오디오 시작 전에 호출한다.
void VMGainProcessorSetTapChannelCount(VMGainProcessor *_Nonnull processor, uint32_t count);

/// 진단용 값. 읽으면 최고값은 0으로 초기화된다.
float VMGainProcessorTakeInputPeak(VMGainProcessor *_Nonnull processor);
float VMGainProcessorTakeOutputPeak(VMGainProcessor *_Nonnull processor);
uint64_t VMGainProcessorFramesProcessed(const VMGainProcessor *_Nonnull processor);

/// 입력의 탭 채널에 음량을 적용해 출력에 쓴다. 메모리 할당과 잠금을 하지 않는다.
void VMGainProcessorProcess(VMGainProcessor *_Nonnull processor,
                            const AudioBufferList *_Nullable input,
                            AudioBufferList *_Nullable output);

/// AudioDeviceCreateIOProcID에 넘기는 콜백. clientData는 VMGainProcessor다.
OSStatus VMGainProcessorIOProc(AudioObjectID device,
                               const AudioTimeStamp *_Nonnull now,
                               const AudioBufferList *_Nonnull inputData,
                               const AudioTimeStamp *_Nonnull inputTime,
                               AudioBufferList *_Nonnull outputData,
                               const AudioTimeStamp *_Nonnull outputTime,
                               void *_Nullable clientData);

#ifdef __cplusplus
}
#endif

#endif

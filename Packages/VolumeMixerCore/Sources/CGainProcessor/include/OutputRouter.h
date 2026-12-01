#ifndef OUTPUT_ROUTER_H
#define OUTPUT_ROUTER_H

#include <CoreAudio/CoreAudio.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// 가상 장치에서 받은 소리를 실제 출력 장치로 넘기는 버퍼.
/// 쓰는 스레드와 읽는 오디오 스레드가 각각 하나일 때 잠금 없이 동작한다.
///
/// 샘플레이트가 같으면 샘플을 그대로 복사한다. 두 장치의 시계 차이가 쌓였을 때만 잠깐 재생 속도를 보정하고,
/// 그동안과 샘플레이트가 다른 장치에서는 고품질 보간(windowed sinc)을 쓴다.
typedef struct VMOutputRouter VMOutputRouter;

VMOutputRouter *_Nullable VMOutputRouterCreate(uint32_t capacityFrames);
void VMOutputRouterDestroy(VMOutputRouter *_Nonnull router);

/// 오디오 시작 전에 호출한다. targetFillFrames는 버퍼에 유지할 소리의 양이고 지연 시간을 결정한다.
void VMOutputRouterConfigure(VMOutputRouter *_Nonnull router,
                             double sourceRate,
                             double deviceRate,
                             uint32_t leftChannel,
                             uint32_t rightChannel,
                             uint32_t targetFillFrames);

/// 인터리브 스테레오 float 소리를 넣는다.
void VMOutputRouterWrite(VMOutputRouter *_Nonnull router, const float *_Nonnull samples, uint32_t frames);

/// 출력 버퍼를 채운다. 메모리 할당과 잠금을 하지 않는다.
void VMOutputRouterRender(VMOutputRouter *_Nonnull router, AudioBufferList *_Nullable output);

uint64_t VMOutputRouterUnderrunCount(const VMOutputRouter *_Nonnull router);
uint64_t VMOutputRouterSkipCount(const VMOutputRouter *_Nonnull router);
/// 내보낸 프레임 수.
uint64_t VMOutputRouterRenderedFrameCount(const VMOutputRouter *_Nonnull router);
/// 그중 보간한 프레임 수. 나머지는 샘플을 그대로 복사했다.
uint64_t VMOutputRouterInterpolatedFrameCount(const VMOutputRouter *_Nonnull router);
float VMOutputRouterTakeOutputPeak(VMOutputRouter *_Nonnull router);

/// AudioDeviceCreateIOProcID에 넘기는 콜백. clientData는 VMOutputRouter다.
OSStatus VMOutputRouterIOProc(AudioObjectID device,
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

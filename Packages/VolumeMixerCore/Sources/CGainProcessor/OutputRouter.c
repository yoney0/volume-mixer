#include "OutputRouter.h"

#include <math.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

/// 버퍼 양이 목표에서 이만큼 벗어나면 재생 속도 보정을 시작한다. 그 전에는 샘플을 그대로 복사한다.
static const double kStartCorrectionRatio = 0.25;
/// 이만큼 되돌아오면 보정을 멈춘다. 경계에서 보정이 자주 켜지고 꺼지지 않게 한다.
static const double kStopCorrectionRatio = 0.1;
/// 두 장치의 시계 차이를 메우는 재생 속도 조절 범위. 음높이 변화가 들리지 않는 수준으로 둔다.
static const double kMaximumRateCorrection = 0.003;
/// 버퍼 양의 변화를 얼마나 천천히 따라갈지 정한다.
static const double kFillSmoothing = 0.02;
/// 목표의 이 배수를 넘으면 지연이 커지지 않도록 건너뛴다.
static const double kSkipAheadRatio = 6.0;
/// 보정이 끝난 뒤 읽는 위치를 샘플 자리로 되돌리는 재생 속도 차이.
static const double kSettleRate = 0.001;

/// 보간 필터(Kaiser 창을 씌운 sinc). 탭 수를 늘리면 고음이 더 평탄해지고 계산이 늘어난다.
enum {
    kKernelTaps = 32,
    kKernelPhases = 256,
};
static const double kKaiserBeta = 8.0;
/// 샘플레이트를 변환할 때 차단 주파수를 나이퀴스트보다 이만큼 낮춰 접힘을 줄인다.
static const double kResampleCutoffMargin = 0.96;

struct VMOutputRouter {
    float *ring;
    float *kernel;
    uint32_t capacity;
    _Atomic uint64_t writePosition;
    /// 이하 오디오 스레드만 사용한다.
    double readPosition;
    double smoothedFill;
    int buffering;
    int correcting;
    /// 보정이 끝난 뒤 샘플 자리로 돌아갈 방향. 마지막 보정과 같은 방향으로 움직여 앞뒤로 흔들리지 않게 한다.
    double settleDirection;
    /// 시작 전에 정하고 이후에는 읽기만 한다.
    double baseRatio;
    int isUnityRatio;
    uint32_t leftChannel;
    uint32_t rightChannel;
    uint32_t targetFill;
    /// 진단용.
    _Atomic uint64_t underruns;
    _Atomic uint64_t skips;
    _Atomic uint64_t renderedFrames;
    _Atomic uint64_t interpolatedFrames;
    _Atomic float outputPeak;
};

static double VMBesselI0(double x) {
    const double half = x / 2;
    double sum = 1;
    double term = 1;
    for (int k = 1; k < 40; k++) {
        term *= (half / k) * (half / k);
        sum += term;
        if (term < 1e-14 * sum) {
            break;
        }
    }
    return sum;
}

/// 읽는 위치의 소수 부분마다 필터 계수를 계산한다. 메모리 할당 없이 미리 만들어 두고 오디오 스레드에서 읽기만 한다.
static void VMRouterBuildKernel(float *kernel, double cutoff) {
    const double center = kKernelTaps / 2 - 1;
    const double halfWidth = kKernelTaps / 2;
    const double windowScale = VMBesselI0(kKaiserBeta);
    for (int phase = 0; phase <= kKernelPhases; phase++) {
        const double fraction = (double)phase / kKernelPhases;
        double row[kKernelTaps];
        double sum = 0;
        for (int tap = 0; tap < kKernelTaps; tap++) {
            const double distance = (double)tap - center - fraction;
            const double x = M_PI * cutoff * distance;
            const double sinc = fabs(x) < 1e-12 ? 1 : sin(x) / x;
            const double normalized = distance / halfWidth;
            const double inside = 1 - normalized * normalized;
            const double window = inside > 0 ? VMBesselI0(kKaiserBeta * sqrt(inside)) / windowScale : 0;
            row[tap] = sinc * window;
            sum += row[tap];
        }
        for (int tap = 0; tap < kKernelTaps; tap++) {
            kernel[phase * kKernelTaps + tap] = (float)(row[tap] / sum);
        }
    }
}

VMOutputRouter *VMOutputRouterCreate(uint32_t capacityFrames) {
    if (capacityFrames < 2) {
        return NULL;
    }
    VMOutputRouter *router = calloc(1, sizeof(VMOutputRouter));
    if (router == NULL) {
        return NULL;
    }
    router->ring = calloc((size_t)capacityFrames * 2, sizeof(float));
    router->kernel = malloc((size_t)(kKernelPhases + 1) * kKernelTaps * sizeof(float));
    if (router->ring == NULL || router->kernel == NULL) {
        free(router->ring);
        free(router->kernel);
        free(router);
        return NULL;
    }
    VMRouterBuildKernel(router->kernel, 1);
    router->capacity = capacityFrames;
    router->baseRatio = 1;
    router->isUnityRatio = 1;
    router->settleDirection = 1;
    router->rightChannel = 1;
    router->targetFill = capacityFrames / 8;
    router->buffering = 1;
    return router;
}

void VMOutputRouterDestroy(VMOutputRouter *router) {
    free(router->ring);
    free(router->kernel);
    free(router);
}

void VMOutputRouterConfigure(VMOutputRouter *router, double sourceRate, double deviceRate, uint32_t leftChannel, uint32_t rightChannel, uint32_t targetFillFrames) {
    router->baseRatio = sourceRate > 0 && deviceRate > 0 ? sourceRate / deviceRate : 1;
    router->isUnityRatio = fabs(router->baseRatio - 1) < 1e-12;
    if (router->isUnityRatio) {
        // 차단 주파수가 나이퀴스트이면 소수 부분이 0일 때 필터가 입력을 그대로 통과시킨다.
        // 그래서 그대로 복사하는 구간과 보간하는 구간 사이에 소리가 튀지 않는다.
        VMRouterBuildKernel(router->kernel, 1);
    } else {
        const double limit = router->baseRatio > 1 ? 1 / router->baseRatio : 1;
        VMRouterBuildKernel(router->kernel, limit * kResampleCutoffMargin);
    }
    router->leftChannel = leftChannel;
    router->rightChannel = rightChannel;
    router->targetFill = targetFillFrames > 0 ? targetFillFrames : 1;
    router->smoothedFill = router->targetFill;
    router->buffering = 1;
    router->correcting = 0;
}

void VMOutputRouterWrite(VMOutputRouter *router, const float *samples, uint32_t frames) {
    uint64_t position = atomic_load_explicit(&router->writePosition, memory_order_relaxed);
    if (frames > router->capacity) {
        samples += (size_t)(frames - router->capacity) * 2;
        position += frames - router->capacity;
        frames = router->capacity;
    }
    uint32_t offset = (uint32_t)(position % router->capacity);
    uint32_t first = frames < router->capacity - offset ? frames : router->capacity - offset;
    memcpy(&router->ring[(size_t)offset * 2], samples, (size_t)first * 2 * sizeof(float));
    if (first < frames) {
        memcpy(router->ring, samples + (size_t)first * 2, (size_t)(frames - first) * 2 * sizeof(float));
    }
    atomic_store_explicit(&router->writePosition, position + frames, memory_order_release);
}

/// 버퍼 목록에서 채널 번호에 해당하는 위치를 찾는다.
static float *VMRouterFindChannel(AudioBufferList *list, uint32_t channel, uint32_t *stride) {
    uint32_t remaining = channel;
    for (uint32_t index = 0; index < list->mNumberBuffers; index++) {
        AudioBuffer *buffer = &list->mBuffers[index];
        if (remaining < buffer->mNumberChannels) {
            *stride = buffer->mNumberChannels;
            return buffer->mData != NULL ? (float *)buffer->mData + remaining : NULL;
        }
        remaining -= buffer->mNumberChannels;
    }
    *stride = 0;
    return NULL;
}

/// 샘플 사이의 소리를 계산한다. 필터 표 사이는 선형으로 이어 위치가 조금씩 움직여도 값이 매끄럽게 변하게 한다.
static inline void VMRouterInterpolate(const VMOutputRouter *router, uint64_t index, double fraction, float *left, float *right) {
    const double scaled = fraction * kKernelPhases;
    const uint32_t phase = (uint32_t)scaled;
    const float blend = (float)(scaled - phase);
    const float *lower = &router->kernel[phase * kKernelTaps];
    const float *upper = lower + kKernelTaps;
    const uint32_t capacity = router->capacity;
    uint32_t slot = (uint32_t)((index + capacity + 1 - kKernelTaps / 2) % capacity);
    float sumLeft = 0;
    float sumRight = 0;
    for (int tap = 0; tap < kKernelTaps; tap++) {
        const float coefficient = lower[tap] + (upper[tap] - lower[tap]) * blend;
        sumLeft += router->ring[slot * 2] * coefficient;
        sumRight += router->ring[slot * 2 + 1] * coefficient;
        slot = slot + 1 == capacity ? 0 : slot + 1;
    }
    *left = sumLeft;
    *right = sumRight;
}

void VMOutputRouterRender(VMOutputRouter *router, AudioBufferList *output) {
    if (output == NULL) {
        return;
    }
    uint32_t outputFrames = UINT32_MAX;
    uint32_t outputChannels = 0;
    for (uint32_t index = 0; index < output->mNumberBuffers; index++) {
        AudioBuffer *buffer = &output->mBuffers[index];
        if (buffer->mData != NULL) {
            memset(buffer->mData, 0, buffer->mDataByteSize);
        }
        if (buffer->mNumberChannels > 0) {
            uint32_t frames = buffer->mDataByteSize / (uint32_t)sizeof(float) / buffer->mNumberChannels;
            if (frames < outputFrames) {
                outputFrames = frames;
            }
        }
        outputChannels += buffer->mNumberChannels;
    }
    if (outputFrames == UINT32_MAX || outputFrames == 0) {
        return;
    }
    uint32_t leftStride = 0;
    uint32_t rightStride = 0;
    float *leftOut = VMRouterFindChannel(output, router->leftChannel, &leftStride);
    float *rightOut = VMRouterFindChannel(output, router->rightChannel, &rightStride);
    if (leftOut == NULL) {
        return;
    }
    const int mono = outputChannels == 1 || rightOut == NULL || rightOut == leftOut;

    const uint64_t writePosition = atomic_load_explicit(&router->writePosition, memory_order_acquire);
    const double target = router->targetFill;
    double available = (double)writePosition - router->readPosition;

    if (router->buffering) {
        if (available < target) {
            return;
        }
        router->buffering = 0;
        router->readPosition = (double)writePosition - target;
        router->smoothedFill = target;
        available = target;
    } else if (available > target * kSkipAheadRatio || available > (double)router->capacity * 0.9) {
        // 출력이 멈췄다가 돌아오면 밀린 소리를 버리고 지연을 되돌린다.
        router->readPosition = (double)writePosition - target;
        router->smoothedFill = target;
        available = target;
        atomic_fetch_add_explicit(&router->skips, 1, memory_order_relaxed);
    }

    router->smoothedFill += (available - router->smoothedFill) * kFillSmoothing;
    const double error = (router->smoothedFill - target) / target;
    if (router->correcting) {
        if (fabs(error) < kStopCorrectionRatio) {
            router->correcting = 0;
        }
    } else if (fabs(error) > kStartCorrectionRatio) {
        router->correcting = 1;
    }
    double correction = 0;
    if (router->correcting) {
        correction = fmin(fmax(error * 0.01, -kMaximumRateCorrection), kMaximumRateCorrection);
        router->settleDirection = correction < 0 ? -1 : 1;
    }

    double position = router->readPosition;
    double step = router->baseRatio * (1.0 + correction);
    // 보정이 끝났는데 읽는 위치가 샘플 사이에 있으면 샘플 자리까지 마저 움직인 뒤 그대로 복사한다.
    int settling = !router->correcting && router->isUnityRatio && position != floor(position);
    if (settling) {
        step = 1.0 + router->settleDirection * kSettleRate;
    }

    const uint32_t capacity = router->capacity;
    uint32_t rendered = 0;
    uint32_t interpolated = 0;
    float peak = 0;
    for (uint32_t frame = 0; frame < outputFrames; frame++) {
        const uint64_t index = (uint64_t)position;
        const double fraction = position - (double)index;
        float left;
        float right;
        if (fraction == 0) {
            if (index >= writePosition) {
                // 소리가 모자라면 무음으로 두고 버퍼가 다시 찰 때까지 기다린다.
                router->buffering = 1;
                atomic_fetch_add_explicit(&router->underruns, 1, memory_order_relaxed);
                break;
            }
            const uint32_t slot = (uint32_t)(index % capacity) * 2;
            left = router->ring[slot];
            right = router->ring[slot + 1];
        } else {
            if (index + kKernelTaps / 2 >= writePosition) {
                router->buffering = 1;
                atomic_fetch_add_explicit(&router->underruns, 1, memory_order_relaxed);
                break;
            }
            VMRouterInterpolate(router, index, fraction, &left, &right);
            interpolated++;
        }
        if (mono) {
            leftOut[frame * leftStride] = 0.5f * (left + right);
        } else {
            leftOut[frame * leftStride] = left;
            rightOut[frame * rightStride] = right;
        }
        const float magnitude = fmaxf(fabsf(left), fabsf(right));
        if (magnitude > peak) {
            peak = magnitude;
        }
        rendered++;
        position += step;
        if (settling) {
            const double nextFraction = fraction + (step - 1.0);
            if (nextFraction >= 1.0 || nextFraction < 0.0) {
                // 샘플 자리를 지났다. 남은 차이는 샘플의 0.1%보다 작아 들리지 않는다.
                position = round(position);
                step = 1.0;
                settling = 0;
            }
        }
    }
    router->readPosition = position;
    atomic_fetch_add_explicit(&router->renderedFrames, rendered, memory_order_relaxed);
    atomic_fetch_add_explicit(&router->interpolatedFrames, interpolated, memory_order_relaxed);

    float current = atomic_load_explicit(&router->outputPeak, memory_order_relaxed);
    if (peak > current) {
        atomic_store_explicit(&router->outputPeak, peak, memory_order_relaxed);
    }
}

uint64_t VMOutputRouterUnderrunCount(const VMOutputRouter *router) {
    return atomic_load_explicit(&((VMOutputRouter *)router)->underruns, memory_order_relaxed);
}

uint64_t VMOutputRouterSkipCount(const VMOutputRouter *router) {
    return atomic_load_explicit(&((VMOutputRouter *)router)->skips, memory_order_relaxed);
}

uint64_t VMOutputRouterRenderedFrameCount(const VMOutputRouter *router) {
    return atomic_load_explicit(&((VMOutputRouter *)router)->renderedFrames, memory_order_relaxed);
}

uint64_t VMOutputRouterInterpolatedFrameCount(const VMOutputRouter *router) {
    return atomic_load_explicit(&((VMOutputRouter *)router)->interpolatedFrames, memory_order_relaxed);
}

float VMOutputRouterTakeOutputPeak(VMOutputRouter *router) {
    return atomic_exchange_explicit(&router->outputPeak, 0.0f, memory_order_relaxed);
}

OSStatus VMOutputRouterIOProc(AudioObjectID device,
                              const AudioTimeStamp *now,
                              const AudioBufferList *inputData,
                              const AudioTimeStamp *inputTime,
                              AudioBufferList *outputData,
                              const AudioTimeStamp *outputTime,
                              void *clientData) {
    (void)device;
    (void)now;
    (void)inputData;
    (void)inputTime;
    (void)outputTime;
    if (clientData != NULL) {
        VMOutputRouterRender((VMOutputRouter *)clientData, outputData);
    }
    return noErr;
}

#include "GainProcessor.h"

#include <math.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

/// 음량 변화가 약 63% 진행되는 시간(초). 슬라이더를 움직일 때 나는 잡음을 막는다.
static const double kGainSmoothingSeconds = 0.010;
/// 목표값과 이 값보다 가까우면 바로 맞춘다.
static const float kGainSnapThreshold = 1.0e-5f;

struct VMGainProcessor {
    _Atomic float targetGain;
    _Atomic float inputPeak;
    _Atomic float outputPeak;
    _Atomic uint64_t framesProcessed;
    /// 오디오 스레드만 읽고 쓴다.
    float currentGain;
    float smoothingCoefficient;
    /// 시작 전에 정하고 이후에는 읽기만 한다.
    uint32_t outputLeft;
    uint32_t outputRight;
    uint32_t tapChannelCount;
};

typedef struct {
    const float *_Nullable samples;
    uint32_t stride;
} VMChannel;

VMGainProcessor *VMGainProcessorCreate(float initialGain, double sampleRate) {
    VMGainProcessor *processor = calloc(1, sizeof(VMGainProcessor));
    if (processor == NULL) {
        return NULL;
    }
    float gain = isfinite(initialGain) && initialGain > 0.0f ? initialGain : 0.0f;
    double rate = sampleRate > 0.0 ? sampleRate : 48000.0;
    atomic_init(&processor->targetGain, gain);
    atomic_init(&processor->inputPeak, 0.0f);
    atomic_init(&processor->outputPeak, 0.0f);
    atomic_init(&processor->framesProcessed, 0);
    processor->currentGain = gain;
    VMGainProcessorSetSampleRate(processor, rate);
    processor->outputLeft = 0;
    processor->outputRight = 1;
    processor->tapChannelCount = 2;
    return processor;
}

void VMGainProcessorDestroy(VMGainProcessor *processor) {
    free(processor);
}

void VMGainProcessorSetTargetGain(VMGainProcessor *processor, float gain) {
    float value = isfinite(gain) && gain > 0.0f ? gain : 0.0f;
    atomic_store_explicit(&processor->targetGain, value, memory_order_relaxed);
}

float VMGainProcessorGetTargetGain(const VMGainProcessor *processor) {
    return atomic_load_explicit(&((VMGainProcessor *)processor)->targetGain, memory_order_relaxed);
}

void VMGainProcessorSetSampleRate(VMGainProcessor *processor, double sampleRate) {
    double rate = sampleRate > 0.0 ? sampleRate : 48000.0;
    processor->smoothingCoefficient = (float)(1.0 - exp(-1.0 / (kGainSmoothingSeconds * rate)));
}

void VMGainProcessorSetOutputChannels(VMGainProcessor *processor, uint32_t left, uint32_t right) {
    processor->outputLeft = left;
    processor->outputRight = right;
}

void VMGainProcessorSetTapChannelCount(VMGainProcessor *processor, uint32_t count) {
    processor->tapChannelCount = count;
}

float VMGainProcessorTakeInputPeak(VMGainProcessor *processor) {
    return atomic_exchange_explicit(&processor->inputPeak, 0.0f, memory_order_relaxed);
}

float VMGainProcessorTakeOutputPeak(VMGainProcessor *processor) {
    return atomic_exchange_explicit(&processor->outputPeak, 0.0f, memory_order_relaxed);
}

uint64_t VMGainProcessorFramesProcessed(const VMGainProcessor *processor) {
    return atomic_load_explicit(&((VMGainProcessor *)processor)->framesProcessed, memory_order_relaxed);
}

/// 버퍼 목록에서 채널 번호에 해당하는 위치를 찾는다. 인터리브 여부와 무관하게 동작한다.
static VMChannel VMFindChannel(const AudioBufferList *list, uint32_t firstBuffer, uint32_t channel) {
    uint32_t remaining = channel;
    for (uint32_t index = firstBuffer; index < list->mNumberBuffers; index++) {
        const AudioBuffer *buffer = &list->mBuffers[index];
        if (remaining < buffer->mNumberChannels) {
            VMChannel found = {NULL, 0};
            if (buffer->mData != NULL) {
                found.samples = (const float *)buffer->mData + remaining;
                found.stride = buffer->mNumberChannels;
            }
            return found;
        }
        remaining -= buffer->mNumberChannels;
    }
    VMChannel none = {NULL, 0};
    return none;
}

static uint32_t VMFrameCount(const AudioBuffer *buffer) {
    if (buffer->mNumberChannels == 0) {
        return 0;
    }
    return buffer->mDataByteSize / (uint32_t)sizeof(float) / buffer->mNumberChannels;
}

static float VMStoreMax(_Atomic float *slot, float value) {
    float current = atomic_load_explicit(slot, memory_order_relaxed);
    while (value > current &&
           !atomic_compare_exchange_weak_explicit(slot, &current, value, memory_order_relaxed, memory_order_relaxed)) {
    }
    return value;
}

void VMGainProcessorProcess(VMGainProcessor *processor, const AudioBufferList *input, AudioBufferList *output) {
    uint32_t outputFrames = UINT32_MAX;
    uint32_t outputChannels = 0;
    if (output != NULL) {
        for (uint32_t index = 0; index < output->mNumberBuffers; index++) {
            AudioBuffer *buffer = &output->mBuffers[index];
            if (buffer->mData != NULL) {
                memset(buffer->mData, 0, buffer->mDataByteSize);
            }
            uint32_t frames = VMFrameCount(buffer);
            if (frames < outputFrames) {
                outputFrames = frames;
            }
            outputChannels += buffer->mNumberChannels;
        }
    }
    if (outputFrames == UINT32_MAX) {
        outputFrames = 0;
    }

    // 탭은 입력 스트림의 맨 끝에 온다. 출력 장치에 입력 채널이 있으면 그 앞에 놓인다.
    VMChannel left = {NULL, 0};
    VMChannel right = {NULL, 0};
    uint32_t frames = 0;
    if (input != NULL && input->mNumberBuffers > 0 && processor->tapChannelCount > 0) {
        uint32_t channelsFromEnd = 0;
        uint32_t firstBuffer = input->mNumberBuffers;
        while (firstBuffer > 0 && channelsFromEnd < processor->tapChannelCount) {
            firstBuffer--;
            channelsFromEnd += input->mBuffers[firstBuffer].mNumberChannels;
        }
        uint32_t skip = channelsFromEnd > processor->tapChannelCount ? channelsFromEnd - processor->tapChannelCount : 0;
        left = VMFindChannel(input, firstBuffer, skip);
        right = processor->tapChannelCount > 1 ? VMFindChannel(input, firstBuffer, skip + 1) : left;
        frames = VMFrameCount(&input->mBuffers[firstBuffer]);
    }

    VMChannel outLeft = {NULL, 0};
    VMChannel outRight = {NULL, 0};
    if (output != NULL) {
        outLeft = VMFindChannel(output, 0, processor->outputLeft);
        outRight = VMFindChannel(output, 0, processor->outputRight);
    }
    float *leftOut = (float *)outLeft.samples;
    float *rightOut = (float *)outRight.samples;
    const int monoOutput = outputChannels == 1 || rightOut == NULL || rightOut == leftOut;

    const float target = atomic_load_explicit(&processor->targetGain, memory_order_relaxed);
    const float coefficient = processor->smoothingCoefficient;
    float gain = processor->currentGain;
    float inputPeak = 0.0f;
    float outputPeak = 0.0f;

    if (left.samples == NULL) {
        // 처리할 입력이 없으면 음량만 목표값에 맞춘다.
        gain = target;
        frames = 0;
    }

    for (uint32_t frame = 0; frame < frames; frame++) {
        const float inL = left.samples[frame * left.stride];
        const float inR = right.samples != NULL ? right.samples[frame * right.stride] : inL;

        gain += (target - gain) * coefficient;
        if (fabsf(target - gain) < kGainSnapThreshold) {
            gain = target;
        }

        const float absIn = fmaxf(fabsf(inL), fabsf(inR));
        if (absIn > inputPeak) {
            inputPeak = absIn;
        }

        if (leftOut == NULL || frame >= outputFrames) {
            continue;
        }
        float outL;
        float outR;
        if (monoOutput) {
            outL = 0.5f * (inL + inR) * gain;
            outR = outL;
            leftOut[frame * outLeft.stride] = outL;
        } else {
            outL = inL * gain;
            outR = inR * gain;
            leftOut[frame * outLeft.stride] = outL;
            rightOut[frame * outRight.stride] = outR;
        }
        const float absOut = fmaxf(fabsf(outL), fabsf(outR));
        if (absOut > outputPeak) {
            outputPeak = absOut;
        }
    }
    processor->currentGain = gain;

    VMStoreMax(&processor->inputPeak, inputPeak);
    VMStoreMax(&processor->outputPeak, outputPeak);
    atomic_fetch_add_explicit(&processor->framesProcessed, frames, memory_order_relaxed);
}

OSStatus VMGainProcessorIOProc(AudioObjectID device,
                               const AudioTimeStamp *now,
                               const AudioBufferList *inputData,
                               const AudioTimeStamp *inputTime,
                               AudioBufferList *outputData,
                               const AudioTimeStamp *outputTime,
                               void *clientData) {
    (void)device;
    (void)now;
    (void)inputTime;
    (void)outputTime;
    if (clientData != NULL) {
        VMGainProcessorProcess((VMGainProcessor *)clientData, inputData, outputData);
    }
    return noErr;
}

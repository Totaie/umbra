#include "sdl.h"

#include <Limelight.h>

SdlAudioRenderer::SdlAudioRenderer()
    : m_AudioDevice(0),
      m_AudioBuffer(nullptr)
{
    SDL_assert(!SDL_WasInit(SDL_INIT_AUDIO));

    if (SDL_InitSubSystem(SDL_INIT_AUDIO) != 0) {
        SDL_LogError(SDL_LOG_CATEGORY_APPLICATION,
                     "SDL_InitSubSystem(SDL_INIT_AUDIO) failed: %s",
                     SDL_GetError());
        SDL_assert(SDL_WasInit(SDL_INIT_AUDIO));
    }
}

bool SdlAudioRenderer::prepareForPlayback(const OPUS_MULTISTREAM_CONFIGURATION* opusConfig)
{
    SDL_AudioSpec want, have;

    SDL_zero(want);
    want.freq = opusConfig->sampleRate;
    want.format = AUDIO_F32SYS;
    want.channels = opusConfig->channelCount;

    // On PulseAudio systems, setting a value too small can cause underruns for other
    // applications sharing this output device. We impose a floor of 480 samples (10 ms)
    // to mitigate this issue. Otherwise, we will buffer up to 3 frames of audio which
    // is 15 ms at regular 5 ms frames and 30 ms at 10 ms frames for slow connections.
    // The buffering helps avoid audio underruns due to network jitter.
    want.samples = SDL_max(480, opusConfig->samplesPerFrame * 3);

    m_FrameDurationMs = opusConfig->samplesPerFrame / (opusConfig->sampleRate / 1000);
    m_FrameSize = opusConfig->samplesPerFrame *
                  opusConfig->channelCount *
                  getAudioBufferSampleSize();

    m_AudioDevice = SDL_OpenAudioDevice(NULL, 0, &want, &have, 0);
    if (m_AudioDevice == 0) {
        SDL_LogError(SDL_LOG_CATEGORY_APPLICATION,
                     "Failed to open audio device: %s",
                     SDL_GetError());
        return false;
    }

    m_AudioBuffer = SDL_malloc(m_FrameSize);
    if (m_AudioBuffer == nullptr) {
        SDL_LogError(SDL_LOG_CATEGORY_APPLICATION,
                     "Failed to allocate audio buffer");
        return false;
    }

    SDL_LogInfo(SDL_LOG_CATEGORY_APPLICATION,
                "Desired audio buffer: %u samples (%u bytes)",
                want.samples,
                want.samples * want.channels * getAudioBufferSampleSize());

    SDL_LogInfo(SDL_LOG_CATEGORY_APPLICATION,
                "Obtained audio buffer: %u samples (%u bytes)",
                have.samples,
                have.size);

    SDL_LogInfo(SDL_LOG_CATEGORY_APPLICATION,
                "SDL audio driver: %s",
                SDL_GetCurrentAudioDriver());

    m_DeviceBufferMs = have.samples * 1000 / have.freq;

    // Start playback
    SDL_PauseAudioDevice(m_AudioDevice, 0);

    return true;
}

SdlAudioRenderer::~SdlAudioRenderer()
{
    if (m_AudioDevice != 0) {
        // Stop playback
        SDL_PauseAudioDevice(m_AudioDevice, 1);
        SDL_CloseAudioDevice(m_AudioDevice);
    }

    if (m_AudioBuffer != nullptr) {
        SDL_free(m_AudioBuffer);
    }

    SDL_QuitSubSystem(SDL_INIT_AUDIO);
    SDL_assert(!SDL_WasInit(SDL_INIT_AUDIO));
}

void* SdlAudioRenderer::getAudioBuffer(int*)
{
    return m_AudioBuffer;
}

bool SdlAudioRenderer::submitAudio(int bytesWritten)
{
    if (bytesWritten == 0) {
        // Nothing to do
        return true;
    }

    // Adaptive jitter buffer. The device holds 10-15 ms, enough on a LAN; over the internet
    // packets arrive unevenly (one remote link swung 22-67 ms), the queue runs dry between
    // bursts and every gap is a crackle. When it has run dry - the time since the last frame
    // is longer than what was queued then plus the device's own buffer - hold more before
    // playing: pause, fill to the new target, play. While it stays fed, ease back down.
    const Uint64 nowMs = SDL_GetTicks();
    const Uint32 queuedMs = SDL_GetQueuedAudioSize(m_AudioDevice) / m_FrameSize * m_FrameDurationMs;
    if (m_LastSubmitMs != 0 && !m_Priming &&
        nowMs - m_LastSubmitMs > (Uint64) m_QueuedAfterLastMs + m_DeviceBufferMs + m_FrameDurationMs) {
        const Uint32 gapMs = (Uint32) (nowMs - m_LastSubmitMs);
        m_TargetMs = SDL_min(120u, SDL_max(m_TargetMs + 15, SDL_min(gapMs, 60u)));
        m_Priming = true;
        m_LastDryMs = nowMs;
        m_LastEaseMs = nowMs;
        SDL_PauseAudioDevice(m_AudioDevice, 1);
        SDL_LogInfo(SDL_LOG_CATEGORY_APPLICATION,
                    "Audio ran dry (%u ms between frames); now buffering %u ms",
                    gapMs, m_TargetMs);
    }
    else if (m_TargetMs > 0 && nowMs - m_LastDryMs > 60000 && nowMs - m_LastEaseMs > 60000) {
        m_TargetMs = m_TargetMs > 10 ? m_TargetMs - 10 : 0;
        m_LastEaseMs = nowMs;
        SDL_LogInfo(SDL_LOG_CATEGORY_APPLICATION,
                    "Audio steady for a minute; now buffering %u ms",
                    m_TargetMs);
    }
    if (m_Priming && queuedMs >= m_TargetMs) {
        m_Priming = false;
        SDL_PauseAudioDevice(m_AudioDevice, 0);
    }
    m_LastSubmitMs = nowMs;

    // Don't queue if there's already more audio waiting in Umbra's audio queue than the
    // buffer is meant to hold (30 ms when there's no extra buffering).
    if (LiGetPendingAudioDuration() > (int) SDL_max(30u, m_TargetMs)) {
        m_QueuedAfterLastMs = queuedMs;
        return true;
    }

    // Provide backpressure on the queue to ensure too many frames don't build up
    // in SDL's audio queue, but don't wait forever to avoid a deadlock if the
    // audio device fails.
    for (int i = 0; i < 100; i++) {
        // Our device may enter a permanent error status upon removal, so we need
        // to recreate the audio device to pick up the new default audio device.
        if (SDL_GetAudioDeviceStatus(m_AudioDevice) == SDL_AUDIO_STOPPED) {
            return false;
        }

        // Only queue more samples where there is 50 ms (or the jitter buffer and 30 ms
        // more) or less in SDL's queue. Paused while it fills, the queue won't drain.
        if (m_Priming || SDL_GetQueuedAudioSize(m_AudioDevice) / m_FrameSize * m_FrameDurationMs <= SDL_max(50u, m_TargetMs + 30)) {
            break;
        }

        SDL_Delay(1);
    }

    if (SDL_QueueAudio(m_AudioDevice, m_AudioBuffer, bytesWritten) < 0) {
        SDL_LogError(SDL_LOG_CATEGORY_APPLICATION,
                     "Failed to queue audio sample: %s",
                     SDL_GetError());
    }
    m_QueuedAfterLastMs = SDL_GetQueuedAudioSize(m_AudioDevice) / m_FrameSize * m_FrameDurationMs;
    if (m_Priming && m_QueuedAfterLastMs >= m_TargetMs) {
        m_Priming = false;
        SDL_PauseAudioDevice(m_AudioDevice, 0);
    }

    return true;
}

IAudioRenderer::AudioFormat SdlAudioRenderer::getAudioBufferFormat()
{
    return AudioFormat::Float32NE;
}

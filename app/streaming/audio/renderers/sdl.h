#pragma once

#include "renderer.h"
#include "SDL_compat.h"

class SdlAudioRenderer : public IAudioRenderer
{
public:
    SdlAudioRenderer();

    virtual ~SdlAudioRenderer();

    virtual bool prepareForPlayback(const OPUS_MULTISTREAM_CONFIGURATION* opusConfig);

    virtual void* getAudioBuffer(int* size);

    virtual bool submitAudio(int bytesWritten);

    virtual AudioFormat getAudioBufferFormat();

private:
    SDL_AudioDeviceID m_AudioDevice;
    void* m_AudioBuffer;
    Uint32 m_FrameSize;
    Uint32 m_FrameDurationMs;
    Uint32 m_DeviceBufferMs = 0;

    // Adaptive jitter buffer: how much audio to hold before playing, raised each time
    // the stream runs dry and lowered slowly while it doesn't (see submitAudio).
    Uint32 m_TargetMs = 0;
    bool m_Priming = false;
    Uint64 m_LastSubmitMs = 0;
    Uint32 m_QueuedAfterLastMs = 0;
    Uint64 m_LastDryMs = 0;
    Uint64 m_LastEaseMs = 0;
};

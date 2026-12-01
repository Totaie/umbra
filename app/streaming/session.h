#pragma once

#include <QSemaphore>
#include <QQuickWindow>

#include <atomic>
#include <memory>
#include <mutex>

#include <Limelight.h>
#include <opus_multistream.h>
#include "settings/streamingpreferences.h"
#include "input/input.h"
#include "video/decoder.h"
#include "audio/renderers/renderer.h"
#include "video/overlaymanager.h"
#include "video/overlaymenupanel.h"
#include "video/overlaymenubutton.h"
#include "video/overlaytoast.h"
#ifndef STEAM_LINK
#include "micstream.h"
#include "spanscreens.h"
#endif

namespace FileMappingUx {
struct ProbeState;
struct MountState;
}

class SupportedVideoFormatList : public QList<int>
{
public:
    operator int() const
    {
        int value = 0;

        for (const int v : *this) {
            value |= v;
        }

        return value;
    }

    void
    removeByMask(int mask)
    {
        int i = 0;
        while (i < this->length()) {
            if (this->value(i) & mask) {
                this->removeAt(i);
            }
            else {
                i++;
            }
        }
    }

    void
    deprioritizeByMask(int mask)
    {
        QList<int> deprioritizedList;

        int i = 0;
        while (i < this->length()) {
            if (this->value(i) & mask) {
                deprioritizedList.append(this->takeAt(i));
            }
            else {
                i++;
            }
        }

        this->append(std::move(deprioritizedList));
    }

    int maskByServerCodecModes(int serverCodecModes)
    {
        int mask = 0;

        const QMap<int, int> mapping = {
            {SCM_H264, VIDEO_FORMAT_H264},
            {SCM_H264_HIGH8_444, VIDEO_FORMAT_H264_HIGH8_444},
            {SCM_HEVC, VIDEO_FORMAT_H265},
            {SCM_HEVC_MAIN10, VIDEO_FORMAT_H265_MAIN10},
            {SCM_HEVC_REXT8_444, VIDEO_FORMAT_H265_REXT8_444},
            {SCM_HEVC_REXT10_444, VIDEO_FORMAT_H265_REXT10_444},
            {SCM_AV1_MAIN8, VIDEO_FORMAT_AV1_MAIN8},
            {SCM_AV1_MAIN10, VIDEO_FORMAT_AV1_MAIN10},
            {SCM_AV1_HIGH8_444, VIDEO_FORMAT_AV1_HIGH8_444},
            {SCM_AV1_HIGH10_444, VIDEO_FORMAT_AV1_HIGH10_444},
        };

        for (QMap<int, int>::const_iterator it = mapping.cbegin(); it != mapping.cend(); ++it) {
            if (serverCodecModes & it.key()) {
                mask |= it.value();
                serverCodecModes &= ~it.key();
            }
        }

        // Make sure nobody forgets to update this for new SCM values
        SDL_assert(serverCodecModes == 0);

        int val = *this;
        return val & mask;
    }
};

class Session : public QObject
{
    Q_OBJECT

    friend class SdlInputHandler;
    friend class DeferredSessionCleanupTask;
    friend class AsyncConnectionStartThread;

public:
    explicit Session(NvComputer* computer, NvApp& app, StreamingPreferences *preferences = nullptr);
    virtual ~Session();

    Q_INVOKABLE bool initialize(QQuickWindow* qtWindow);
    Q_INVOKABLE void start();
    Q_INVOKABLE void interrupt();

    // Lay the host's displays out across this PC's screens for this session, whatever
    // the "Stream to all screens" setting says. Call before start().
    Q_INVOKABLE void streamToAllScreens() { m_SpanRequested = true; }
    Q_PROPERTY(QStringList launchWarnings MEMBER m_LaunchWarnings NOTIFY launchWarningsChanged);

    // Which machine this session is for, so the connect screen can say so. Fixed for
    // the life of the session - the computer is chosen before one is constructed.
    Q_PROPERTY(QString hostName READ getHostName CONSTANT);
    Q_PROPERTY(QString hostAddress READ getHostAddress CONSTANT);
    Q_PROPERTY(QString hostVersion READ getHostVersion CONSTANT);

    QString getHostName() const;
    QString getHostAddress() const;

    // Umbra Host's own version, empty when the host didn't report one. Shown while
    // connecting so which build is on the other end is never a question.
    QString getHostVersion() const;

    static
    void getDecoderInfo(SDL_Window* window,
                        bool& isHardwareAccelerated, bool& isFullScreenOnly,
                        bool& isHdrSupported, QSize& maxResolution);

    static Session* get()
    {
        return s_ActiveSession;
    }

    Overlay::OverlayManager& getOverlayManager()
    {
        return m_OverlayManager;
    }

    void flushWindowEvents();

    void setShouldExit(bool quitHostApp = false);

signals:
    void stageStarting(QString stage);

    void stageFailed(QString stage, int errorCode, QString failingPorts);

    void connectionStarted();

    void displayLaunchError(QString text);

    void quitStarting();

    void sessionFinished(int portTestResult);

    // Emitted after sessionFinished() when the session is ready to be destroyed
    void readyForDeletion();

    void launchWarningsChanged();

private:
    void exec();

    bool startConnectionAsync();

    // Attempt to silently re-establish a streaming session after an
    // unexpected network interruption. Returns true if streaming resumed.
    bool tryReconnect();

    // Emit the appropriate error dialog for a connection termination code.
    void displayTerminationError(int errorCode);

    bool validateLaunch(SDL_Window* testWindow);

    void emitLaunchWarning(QString text);

    bool populateDecoderProperties(SDL_Window* window);

    IAudioRenderer* createAudioRenderer(const POPUS_MULTISTREAM_CONFIGURATION opusConfig);

    bool initializeAudioRenderer();

    bool testAudio(int audioConfiguration);

    int getAudioRendererCapabilities(int audioConfiguration);

    void getWindowDimensions(int& x, int& y,
                             int& width, int& height);

    void toggleFullscreen();

    // The clipboard shortcuts. Each returns false when the shortcut is not ours to
    // handle, and the key should go to the host like any other.
    bool clipboardCopyFromHost();
    bool clipboardPasteToHost();

    // The shared clipboard, when the shortcuts are off. Ctrl+V is about to go to the
    // host: true when it has to wait for this machine's clipboard to get there first,
    // in which case the paste is sent for it afterwards. And Ctrl+C or Ctrl+X went to
    // the host, so its clipboard is worth a look now.
    bool clipboardBeforeHostPaste();
    void clipboardAfterHostCopy();

    // Qt-based overlay menu
    void showQtOverlayMenu();
    void hideQtOverlayMenu();
    void toggleQtOverlayMenu();
    bool isStreamingWindowVisible() const;
    void syncQtOverlayWindowsWithSdlWindowState();
    void dispatchQtMenuAction(OverlayMenuPanel::MenuAction action);
    void requestRuntimeBitrateChange(int bitrateKbps);

    // Pull the host's display list so the menu can name them and Ctrl+Shift+D knows
    // where to wrap. Best effort - a host that doesn't answer just hides the submenu.
    void refreshHostDisplays();
    void refreshHostDisplaysLater();
    void applyHostDisplays(QStringList displays, int current);

    // Spread this stream across every screen, from the in-session menu: the other
    // screens get a window each, pinned to the host display that matches. Returns an
    // empty string on success or a message to show the user.
    QString launchAdditionalDisplays();

    // Stream to all screens (see SpanScreens). The windows this one started, or this
    // window is one of, and which host display it shows.
    bool isSpanChild() const { return !m_Preferences->spanGroup.isEmpty(); }
    void planSpanScreens(class NvHTTP& http);
    // The host's displays for a spread, restored first if a stream left some switched
    // off. problem receives why there aren't enough, for the user.
    QVector<SpanScreens::HostDisplay> readHostDisplaysForSpan(class NvHTTP& http, QString& problem);
    QString startSpanWindows(const QVector<SpanScreens::Placement>& others);
    void showStreamingToast(const QString& message, int durationMs = 2000);
    void updateFileMappingMenuState();
    bool openFileMappingMountPath();
#ifdef Q_OS_WIN32
    void queryDisplayHdrBrightness(float& maxNits, float& minNits, float& maxFullNits);
#endif

    void notifyMouseEmulationMode(bool enabled);

    static
    bool queueTouchpadFrameFlush();

    void updateOptimalWindowDisplayMode();

    enum class DecoderAvailability {
        None,
        Software,
        Hardware
    };

    static
    DecoderAvailability getDecoderAvailability(SDL_Window* window,
                                               StreamingPreferences::VideoDecoderSelection vds,
                                               int videoFormat, int width, int height, int frameRate);

    static
    bool chooseDecoder(StreamingPreferences::VideoDecoderSelection vds,
                       StreamingPreferences::RendererSelection renderer,
                       SDL_Window* window, int videoFormat, int width, int height,
                       int frameRate, bool enableVsync, bool enableFramePacing,
                       bool enableVideoEnhancement, bool ignoreAspectRatio, bool testOnly,
                       IVideoDecoder*& chosenDecoder);

    static
    void clStageStarting(int stage);

    static
    void clStageFailed(int stage, int errorCode);

    static
    void clConnectionTerminated(int errorCode);

    static
    void clLogMessage(const char* format, ...);

    static
    void clRumble(unsigned short controllerNumber, unsigned short lowFreqMotor, unsigned short highFreqMotor);

    static
    void clConnectionStatusUpdate(int connectionStatus);

    static
    void clSetHdrMode(bool enabled, void* hdrMetadata);

    static
    void clRumbleTriggers(uint16_t controllerNumber, uint16_t leftTrigger, uint16_t rightTrigger);

    static
    void clSetMotionEventState(uint16_t controllerNumber, uint8_t motionType, uint16_t reportRateHz);

    static
    void clSetControllerLED(uint16_t controllerNumber, uint8_t r, uint8_t g, uint8_t b);

    static
    void clSetAdaptiveTriggers(uint16_t controllerNumber, uint8_t eventFlags, uint8_t typeLeft, uint8_t typeRight, uint8_t *left, uint8_t *right);

    static
    void clClipboardData(const char* data, int length);

    static
    void clCursorUpdate(const LI_CURSOR_UPDATE* update);

    static
    int arInit(int audioConfiguration,
               const POPUS_MULTISTREAM_CONFIGURATION opusConfig,
               void* arContext, int arFlags);

    static
    void arCleanup();

    static
    void arDecodeAndPlaySample(char* sampleData, int sampleLength);

    static
    int drSetup(int videoFormat, int width, int height, int frameRate, void*, int);

    static
    void drCleanup();

    void startMicrophone();
    void stopMicrophone();

    void startSunshineAbr();
    void stopSunshineAbr();
    // Adaptive bitrate decided here, for hosts that take runtime bitrate changes but
    // don't run a controller of their own (Umbra Host).
    void startLocalAbr();
    void runLocalAbr();
    void sendSunshineAbrFeedback();
    void startFileMappingUxProbe();
    void processFileMappingUxProbeResult();
    void startFileMappingMount();
    void processFileMappingMountResult();
    void cleanupFileMappingMount();
    void startFileMappingSmokeProbe();

    static
    int drSubmitDecodeUnit(PDECODE_UNIT du);

    StreamingPreferences* m_Preferences;
    bool m_IsFullScreen;
    SupportedVideoFormatList m_SupportedVideoFormats; // Sorted in order of descending priority
    STREAM_CONFIGURATION m_StreamConfig;
    DECODER_RENDERER_CALLBACKS m_VideoCallbacks;
    AUDIO_RENDERER_CALLBACKS m_AudioCallbacks;
    NvComputer* m_Computer;
    NvApp m_App;
    SDL_Window* m_Window;
    IVideoDecoder* m_VideoDecoder;
    SDL_mutex* m_DecoderLock;
    bool m_AudioDisabled;
    bool m_AudioMuted;
    Uint32 m_FullScreenFlag;
    QQuickWindow* m_QtWindow;
    bool m_UnexpectedTermination;
    SdlInputHandler* m_InputHandler;
    int m_MouseEmulationRefCount;
    int m_FlushingWindowEventsRef;
    QStringList m_LaunchWarnings;
    bool m_ShouldExit;

    // Stream to all screens. Screen bounds and the screen this window opens on are
    // read on the GUI thread in initialize(); the plan is made with the host's layout
    // just before launch.
    QVector<QRect> m_ClientScreenBounds;
    int m_StartDisplayIndex = 0;
    bool m_SpanRequested = false;
    // Why this session isn't spread across the screens it was asked to be, for a toast.
    QString m_SpanNote;
    bool m_SpanPlanned = false;
    int m_PinnedHostDisplay = -1;
    QString m_PinnedHostDisplayName;
    QVector<SpanScreens::Placement> m_SpanOthers;
    SpanScreens::Lifeline* m_SpanLifeline = nullptr;
    SpanScreens::Tether* m_SpanTether = nullptr;
    bool m_SpanQuitSent = false;

    // Graceful reconnect state
    bool m_ConnectionInterrupted;        // set by clConnectionTerminated for recoverable errors
    bool m_SuppressConnectionErrorDialog; // suppress error dialogs during reconnect attempts
    bool m_HasReceivedVideo;             // true after the first decode unit of the current connection
    int m_LastTerminationErrorCode;      // stored to show final error if reconnect gives up

    bool m_AsyncConnectionSuccess;
    int m_PortTestResults;

    int m_ActiveVideoFormat;
    int m_ActiveVideoWidth;
    int m_ActiveVideoHeight;
    int m_ActiveVideoFrameRate;

    OpusMSDecoder* m_OpusDecoder;
    IAudioRenderer* m_AudioRenderer;
    OPUS_MULTISTREAM_CONFIGURATION m_ActiveAudioConfig;
    OPUS_MULTISTREAM_CONFIGURATION m_OriginalAudioConfig;
    int m_AudioSampleCount;
    Uint32 m_DropAudioEndTime;

    // When a sample last arrived, and whether we've already complained about the
    // current silence. Audio going quiet until a reconnect is the sort of thing that
    // leaves no trace at all otherwise: the audio path only runs when a packet arrives.
    Uint32 m_LastAudioSampleTicks;
    bool m_AudioGapReported;

    Overlay::OverlayManager m_OverlayManager;
    bool m_WasCapturedBeforeMenu;  // 菜单打开前鼠标是否处于捕获状态
    bool m_DeferCaptureRestore;    // 延迟恢复鼠标捕获（全屏切换等）
    bool m_PendingMicToggle;       // 延迟麦克风切换（避免堆损坏）
    bool m_SunshineAbrEnabled;
    Uint32 m_LastAbrFeedbackTicks;
    RTP_VIDEO_STATS m_LastAbrVideoStats;
    std::shared_ptr<std::atomic_bool> m_AbrFeedbackInFlight;
    std::shared_ptr<std::atomic_int> m_AbrCurrentBitrateKbps;
    bool m_LocalAbrEnabled;
    int m_LocalAbrMaxKbps;
    Uint32 m_LocalAbrLastChangeTicks;
    int m_LocalAbrCleanIntervals;
    std::shared_ptr<std::atomic_bool> m_LocalAbrFailed;
    static constexpr Uint32 LOCAL_ABR_INTERVAL_MS = 1000;
    static constexpr Uint32 LOCAL_ABR_SETTLE_MS = 2500;
    static constexpr int LOCAL_ABR_MIN_KBPS = 3000;
    static constexpr int LOCAL_ABR_CLEAN_INTERVALS_TO_RAISE = 10;
    OverlayMenuPanel* m_MenuPanel; // Qt-based overlay menu window
    OverlayMenuButton* m_MenuButton; // Qt-based floating menu button
    OverlayToast* m_Toast;           // Qt-based toast notification
    OverlayMenuPanel::FileMappingState m_FileMappingState;
    QString m_FileMappingDetail;
    QString m_FileMappingToast;
    bool m_FileMappingToastPending;
    std::shared_ptr<FileMappingUx::ProbeState> m_FileMappingProbeState;
    std::shared_ptr<FileMappingUx::MountState> m_FileMappingMountState;
    bool m_HostDisplaysFetched;
    QString m_FileMappingMountPath;
    QString m_FileMappingSessionId;
    class ClipboardHelperClient* m_ClipboardHelper; // Bidirectional clipboard sync helper process; nullptr when stream not active
    std::mutex m_CursorUpdateMutex;
    std::shared_ptr<RemoteCursorUpdate> m_PendingCursorUpdate;
    bool m_CursorUpdateEventQueued = false;

    static CONNECTION_LISTENER_CALLBACKS k_ConnCallbacks;
    static Session* s_ActiveSession;
    static QSemaphore s_ActiveSessionSemaphore;
#ifndef STEAM_LINK
    MicStream* m_MicStream;
#else
    void* m_MicStream;
#endif
};

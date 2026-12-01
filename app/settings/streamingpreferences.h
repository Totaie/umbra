#pragma once

#include <QObject>
#include <QRect>
#include <QQmlEngine>

// Bumped when a default changes in a way that should also reach people who already
// have settings saved. See the migration at the end of reload().
#define UMBRA_DEFAULTS_REVISION 2

class StreamingPreferences : public QObject
{
    Q_OBJECT

public:
    static StreamingPreferences* get(QQmlEngine *qmlEngine = nullptr);

    Q_INVOKABLE static int
    getDefaultBitrate(int width, int height, int fps, bool yuv444);

    Q_INVOKABLE void save();

    void reload();

    enum AudioConfig
    {
        AC_STEREO,
        AC_51_SURROUND,
        AC_71_SURROUND,
        AC_714_SURROUND
    };
    Q_ENUM(AudioConfig)

    enum VideoCodecConfig
    {
        VCC_AUTO,
        VCC_FORCE_H264,
        VCC_FORCE_HEVC,
        VCC_FORCE_HEVC_HDR_DEPRECATED, // Kept for backwards compatibility
        VCC_FORCE_AV1
    };
    Q_ENUM(VideoCodecConfig)

    enum VideoDecoderSelection
    {
        VDS_AUTO,
        VDS_FORCE_HARDWARE,
        VDS_FORCE_SOFTWARE
    };
    Q_ENUM(VideoDecoderSelection)

    // Mac only (for now)
    enum RendererSelection
    {
        RS_PROBE_ONLY = -1, // Only valid for probing decoder properties
        RS_AUTO,
        RS_VULKAN,
        RS_METAL,
        RS_AVSBDL
    };
    Q_ENUM(RendererSelection)

    enum WindowMode
    {
        WM_FULLSCREEN,
        WM_FULLSCREEN_DESKTOP,
        WM_WINDOWED
    };
    Q_ENUM(WindowMode)

    enum UIDisplayMode
    {
        UI_WINDOWED,
        UI_MAXIMIZED,
        UI_FULLSCREEN
    };
    Q_ENUM(UIDisplayMode)

    // New entries must go at the end of the enum
    // to avoid renumbering existing entries (which
    // would affect existing user preferences).
    enum Language
    {
        LANG_AUTO,
        LANG_EN,
        LANG_FR,
        LANG_ZH_CN,
        LANG_DE,
        LANG_NB_NO,
        LANG_RU,
        LANG_ES,
        LANG_JA,
        LANG_VI,
        LANG_TH,
        LANG_KO,
        LANG_HU,
        LANG_NL,
        LANG_SV,
        LANG_TR,
        LANG_UK,
        LANG_ZH_TW,
        LANG_PT,
        LANG_PT_BR,
        LANG_EL,
        LANG_IT,
        LANG_HI,
        LANG_PL,
        LANG_CS,
        LANG_HE,
        LANG_CKB,
        LANG_LT,
        LANG_ET,
        LANG_BG,
        LANG_EO,
        LANG_TA,
    };
    Q_ENUM(Language);

    enum CaptureSysKeysMode
    {
        CSK_OFF,
        CSK_FULLSCREEN,
        CSK_ALWAYS,
    };
    Q_ENUM(CaptureSysKeysMode);

    enum BackgroundMode
    {
        // Fetch a random image from the internet, refreshed weekly. This is the
        // behaviour Umbra inherited, and it means the app talks to a third party
        // image host on first run, so it has to be possible to turn off.
        BG_RANDOM,
        // A file the user chose. Also what drag and drop onto the PC list sets.
        BG_CUSTOM,
        // No wallpaper at all - just the theme's own surface colour.
        BG_NONE,
    };
    Q_ENUM(BackgroundMode);

    // The in-session menu is opened from the floating button, the way Parsec and
    // the rest of them do it. The edge triggers this replaced - put the pointer on
    // the very edge of the window and a panel slid out - are gone: on a desktop
    // session you touch that edge constantly just using the remote machine, and a
    // menu that appears uninvited over what you were doing is worse than one that
    // waits behind a button. Values 0 and 1 were those edges; see the migration in
    // reload() for what happens to anyone who had them saved.
    enum OverlayMenuPosition
    {
        OMP_DISABLED   = 3,  // No in-session menu at all
        OMP_BUTTON     = 4,  // Floating button on the streaming window (default)
    };
    Q_ENUM(OverlayMenuPosition);

    enum HdrMode
    {
        HDR_PQ  = 1,   // HDR10/PQ (SMPTE ST 2084) - default
        HDR_HLG = 2,   // HLG (Hybrid Log-Gamma, ARIB STD-B67)
    };
    Q_ENUM(HdrMode);

    enum HdrBrightnessMode
    {
        HBM_HOST_DEFAULT = 0,
        HBM_AUTO = 1,
        HBM_MANUAL = 2,
    };
    Q_ENUM(HdrBrightnessMode);

    enum GamepadQuitCombo
    {
        GQC_DEFAULT         = 0,  // Start + Select + L1 + R1 (original)
        GQC_SELECT_L1_R1_X  = 1,  // Select + L1 + R1 + X (avoids Start+Select conflict)
        GQC_SELECT_L1_R1_Y  = 2,  // Select + L1 + R1 + Y
        GQC_START_L1_R1_A   = 3,  // Start + L1 + R1 + A (avoids Select conflict)
        GQC_START_L1_R1_B   = 4,  // Start + L1 + R1 + B (avoids Select conflict)
        GQC_L1_R1_X_Y       = 5,  // L1 + R1 + X + Y (no Select/Start at all)
        GQC_L1_R1_A_B       = 6,  // L1 + R1 + A + B (no Select/Start at all)
    };
    Q_ENUM(GamepadQuitCombo);

    Q_PROPERTY(int width MEMBER width NOTIFY displayModeChanged)
    Q_PROPERTY(int height MEMBER height NOTIFY displayModeChanged)
    Q_PROPERTY(int fps MEMBER fps NOTIFY displayModeChanged)
    Q_PROPERTY(int bitrateKbps MEMBER bitrateKbps NOTIFY bitrateChanged)
    Q_PROPERTY(bool autoAdjustBitrate MEMBER autoAdjustBitrate NOTIFY autoAdjustBitrateChanged)
    Q_PROPERTY(bool enableSunshineAbr MEMBER enableSunshineAbr NOTIFY enableSunshineAbrChanged)
    Q_PROPERTY(bool adaptiveBitrate MEMBER adaptiveBitrate NOTIFY adaptiveBitrateChanged)
    Q_PROPERTY(bool ignoreAspectRatio MEMBER ignoreAspectRatio NOTIFY ignoreAspectRatioChanged)
    Q_PROPERTY(bool enableVsync MEMBER enableVsync NOTIFY enableVsyncChanged)
    Q_PROPERTY(bool gameOptimizations MEMBER gameOptimizations NOTIFY gameOptimizationsChanged)
    Q_PROPERTY(bool playAudioOnHost MEMBER playAudioOnHost NOTIFY playAudioOnHostChanged)
    Q_PROPERTY(bool multiController MEMBER multiController NOTIFY multiControllerChanged)
    Q_PROPERTY(bool enableMdns MEMBER enableMdns NOTIFY enableMdnsChanged)
    Q_PROPERTY(bool quitAppAfter MEMBER quitAppAfter NOTIFY quitAppAfterChanged)
    Q_PROPERTY(bool absoluteMouseMode MEMBER absoluteMouseMode NOTIFY absoluteMouseModeChanged)
    Q_PROPERTY(bool showLocalCursor MEMBER showLocalCursor NOTIFY showLocalCursorChanged)
    Q_PROPERTY(bool absoluteTouchMode MEMBER absoluteTouchMode NOTIFY absoluteTouchModeChanged)
    Q_PROPERTY(bool enableNativeTouchpad MEMBER enableNativeTouchpad NOTIFY enableNativeTouchpadChanged)
    Q_PROPERTY(bool framePacing MEMBER framePacing NOTIFY framePacingChanged)
    Q_PROPERTY(bool videoEnhancement MEMBER videoEnhancement NOTIFY videoEnhancementChanged)
    Q_PROPERTY(bool streamResolutionScale MEMBER streamResolutionScale NOTIFY streamResolutionScaleChanged)
    Q_PROPERTY(int streamResolutionScaleRatio MEMBER streamResolutionScaleRatio NOTIFY streamResolutionScaleRatioChanged)
    Q_PROPERTY(bool remoteResolution MEMBER remoteResolution NOTIFY remoteResolutionChanged)
    Q_PROPERTY(int remoteResolutionWidth MEMBER remoteResolutionWidth NOTIFY remoteResolutionWidthChanged)
    Q_PROPERTY(int remoteResolutionHeight MEMBER remoteResolutionHeight NOTIFY remoteResolutionHeightChanged)
    Q_PROPERTY(bool remoteFps MEMBER remoteFps NOTIFY remoteFpsChanged)
    Q_PROPERTY(int remoteFpsRate MEMBER remoteFpsRate NOTIFY remoteFpsRateChanged)
    Q_PROPERTY(bool connectionWarnings MEMBER connectionWarnings NOTIFY connectionWarningsChanged)
    Q_PROPERTY(bool configurationWarnings MEMBER configurationWarnings NOTIFY configurationWarningsChanged)
    Q_PROPERTY(bool richPresence MEMBER richPresence NOTIFY richPresenceChanged)
    Q_PROPERTY(bool gamepadMouse MEMBER gamepadMouse NOTIFY gamepadMouseChanged)
    Q_PROPERTY(bool detectNetworkBlocking MEMBER detectNetworkBlocking NOTIFY detectNetworkBlockingChanged)
    Q_PROPERTY(bool showPerformanceOverlay MEMBER showPerformanceOverlay NOTIFY showPerformanceOverlayChanged)
    Q_PROPERTY(AudioConfig audioConfig MEMBER audioConfig NOTIFY audioConfigChanged)
    Q_PROPERTY(VideoCodecConfig videoCodecConfig MEMBER videoCodecConfig NOTIFY videoCodecConfigChanged)
    Q_PROPERTY(bool enableHdr MEMBER enableHdr NOTIFY enableHdrChanged)
    Q_PROPERTY(HdrMode hdrMode MEMBER hdrMode NOTIFY hdrModeChanged)
    Q_PROPERTY(HdrBrightnessMode hdrBrightnessMode MEMBER hdrBrightnessMode NOTIFY hdrBrightnessModeChanged)
    Q_PROPERTY(double hdrMaxBrightness MEMBER hdrMaxBrightness NOTIFY hdrBrightnessValuesChanged)
    Q_PROPERTY(double hdrMinBrightness MEMBER hdrMinBrightness NOTIFY hdrBrightnessValuesChanged)
    Q_PROPERTY(double hdrMaxAverageBrightness MEMBER hdrMaxAverageBrightness NOTIFY hdrBrightnessValuesChanged)
    Q_PROPERTY(bool enableYUV444 MEMBER enableYUV444 NOTIFY enableYUV444Changed)
    Q_PROPERTY(VideoDecoderSelection videoDecoderSelection MEMBER videoDecoderSelection NOTIFY videoDecoderSelectionChanged)
    Q_PROPERTY(RendererSelection rendererSelection MEMBER rendererSelection NOTIFY rendererSelectionChanged)
    Q_PROPERTY(WindowMode windowMode MEMBER windowMode NOTIFY windowModeChanged)
    Q_PROPERTY(WindowMode recommendedFullScreenMode MEMBER recommendedFullScreenMode CONSTANT)
    Q_PROPERTY(UIDisplayMode uiDisplayMode MEMBER uiDisplayMode NOTIFY uiDisplayModeChanged)
    Q_PROPERTY(bool swapMouseButtons MEMBER swapMouseButtons NOTIFY mouseButtonsChanged)
    Q_PROPERTY(bool clipboardShortcuts MEMBER clipboardShortcuts NOTIFY clipboardShortcutsChanged)
    Q_PROPERTY(bool swapWinAltKeys MEMBER swapWinAltKeys NOTIFY swapWinAltKeysChanged)
    Q_PROPERTY(bool muteOnFocusLoss MEMBER muteOnFocusLoss NOTIFY muteOnFocusLossChanged)
    Q_PROPERTY(bool backgroundGamepad MEMBER backgroundGamepad NOTIFY backgroundGamepadChanged)
    Q_PROPERTY(GamepadQuitCombo gamepadQuitCombo MEMBER gamepadQuitCombo NOTIFY gamepadQuitComboChanged)
    Q_PROPERTY(bool reverseScrollDirection MEMBER reverseScrollDirection NOTIFY reverseScrollDirectionChanged)
    Q_PROPERTY(bool swapFaceButtons MEMBER swapFaceButtons NOTIFY swapFaceButtonsChanged)
    Q_PROPERTY(bool keepAwake MEMBER keepAwake NOTIFY keepAwakeChanged)
    Q_PROPERTY(CaptureSysKeysMode captureSysKeysMode MEMBER captureSysKeysMode NOTIFY captureSysKeysModeChanged)
    Q_PROPERTY(BackgroundMode backgroundMode MEMBER backgroundMode NOTIFY umbraSettingsChanged)
    Q_PROPERTY(QString backgroundImagePath MEMBER backgroundImagePath NOTIFY umbraSettingsChanged)
    Q_PROPERTY(bool directConnectDesktop MEMBER directConnectDesktop NOTIFY umbraSettingsChanged)
    Q_PROPERTY(bool streamAllScreens MEMBER streamAllScreens NOTIFY umbraSettingsChanged)

    // Whether the host should stop drawing its own pointer into the video while we're
    // connected, leaving this client to draw one. The single thing the session acts on;
    // see the note in reload().
    Q_PROPERTY(bool hideHostCursor MEMBER hideHostCursor NOTIFY umbraSettingsChanged)
    Q_PROPERTY(bool autoGameMouse MEMBER autoGameMouse NOTIFY umbraSettingsChanged)
    Q_PROPERTY(bool middleDragRelative MEMBER middleDragRelative NOTIFY umbraSettingsChanged)

    // Where the user dragged the in-session button to, as a fraction of the stream
    // window: 0,0 is the top-left corner, 1,1 the bottom-right. Stored this way so it
    // stays put across a different window size or a different monitor.
    Q_PROPERTY(qreal overlayButtonFracX MEMBER overlayButtonFracX NOTIFY umbraSettingsChanged)
    Q_PROPERTY(qreal overlayButtonFracY MEMBER overlayButtonFracY NOTIFY umbraSettingsChanged)
    Q_PROPERTY(bool clientSideCursor MEMBER clientSideCursor NOTIFY umbraSettingsChanged)
    Q_PROPERTY(int preferredHostDisplay MEMBER preferredHostDisplay NOTIFY umbraSettingsChanged)
    Q_PROPERTY(int clientScreenIndex MEMBER clientScreenIndex NOTIFY umbraSettingsChanged)
    Q_PROPERTY(Language language MEMBER language NOTIFY languageChanged)
    Q_PROPERTY(int customScreenMode MEMBER customScreenMode NOTIFY customScreenModeChanged)
    Q_PROPERTY(int customVddScreenMode MEMBER customVddScreenMode NOTIFY customVddScreenModeChanged)
    Q_PROPERTY(bool enableMicrophone MEMBER enableMicrophone NOTIFY enableMicrophoneChanged)
    Q_PROPERTY(OverlayMenuPosition overlayMenuPosition MEMBER overlayMenuPosition NOTIFY overlayMenuPositionChanged)
    Q_PROPERTY(bool autoUpdateCheck MEMBER autoUpdateCheck NOTIFY autoUpdateCheckChanged)

    Q_INVOKABLE bool retranslate();

    // Directly accessible members for preferences
    int width;
    int height;
    int fps;
    int bitrateKbps;
    bool autoAdjustBitrate;
    bool enableSunshineAbr;
    bool adaptiveBitrate;
    bool ignoreAspectRatio;
    bool enableVsync;
    bool gameOptimizations;
    bool playAudioOnHost;
    bool multiController;
    bool enableMdns;
    bool quitAppAfter;
    bool absoluteMouseMode;
    bool showLocalCursor;
    bool absoluteTouchMode;
    bool enableNativeTouchpad;
    bool framePacing;
    bool videoEnhancement;
    bool streamResolutionScale;
    int streamResolutionScaleRatio;
    bool remoteResolution;
    int remoteResolutionWidth;
    int remoteResolutionHeight;
    bool remoteFps;
    int remoteFpsRate;
    bool connectionWarnings;
    bool configurationWarnings;
    bool richPresence;
    bool gamepadMouse;
    bool detectNetworkBlocking;
    bool showPerformanceOverlay;
    bool swapMouseButtons;
    // False: one clipboard for both machines; what is copied on either is there to
    // paste on the other, and this machine's wins when both have something new.
    // True: the clipboard only crosses on Ctrl+Shift+C and Ctrl+Shift+V.
    bool clipboardShortcuts;
    bool swapWinAltKeys;
    bool muteOnFocusLoss;
    bool backgroundGamepad;
    GamepadQuitCombo gamepadQuitCombo;
    bool reverseScrollDirection;
    bool swapFaceButtons;
    bool keepAwake;
    int packetSize;
    AudioConfig audioConfig;
    VideoCodecConfig videoCodecConfig;
    bool enableHdr;
    HdrMode hdrMode;
    HdrBrightnessMode hdrBrightnessMode;
    double hdrMaxBrightness;
    double hdrMinBrightness;
    double hdrMaxAverageBrightness;
    bool enableYUV444;
    VideoDecoderSelection videoDecoderSelection;
    WindowMode windowMode;
    WindowMode recommendedFullScreenMode;
    UIDisplayMode uiDisplayMode;
    Language language;
    CaptureSysKeysMode captureSysKeysMode;
    BackgroundMode backgroundMode;
    // Absolute path, not a URL. Empty unless backgroundMode is BG_CUSTOM.
    QString backgroundImagePath;
    bool directConnectDesktop;
    bool streamAllScreens;
    bool hideHostCursor;
    // With the mouse optimized for remote desktop: switch to game (relative) input
    // while the host's pointer is hidden, which is what a game does with it.
    bool autoGameMouse;
    // With the mouse optimized for remote desktop: send movement, not positions, while
    // the middle button is held, for apps that orbit on a middle-button drag.
    bool middleDragRelative;
    qreal overlayButtonFracX;
    qreal overlayButtonFracY;
    // Draw the cursor locally rather than letting the host composite it into video.
    bool clientSideCursor;
    // 0 means leave the host on whatever display it is already capturing.
    int preferredHostDisplay;
    // Which of this PC's screens to put the stream on. -1 follows the Umbra window.
    int clientScreenIndex;
    // Set (never saved) in the extra windows of a stream across all screens: the
    // lifeline of the window that started them, and the host display each shows.
    // See SpanScreens.
    QString spanGroup;
    int spanHostDisplay = -1;
    QString spanHostDisplayName;
    int customScreenMode;
    int customVddScreenMode;
    bool enableMicrophone;
    OverlayMenuPosition overlayMenuPosition;
    bool autoUpdateCheck;
    RendererSelection rendererSelection;

signals:
    void displayModeChanged();
    void bitrateChanged();
    void autoAdjustBitrateChanged();
    void enableSunshineAbrChanged();
    void adaptiveBitrateChanged();
    void ignoreAspectRatioChanged();
    void enableVsyncChanged();
    void gameOptimizationsChanged();
    void playAudioOnHostChanged();
    void multiControllerChanged();
    void unsupportedFpsChanged();
    void enableMdnsChanged();
    void quitAppAfterChanged();
    void absoluteMouseModeChanged();
    void showLocalCursorChanged();
    void absoluteTouchModeChanged();
    void enableNativeTouchpadChanged();
    void audioConfigChanged();
    void videoCodecConfigChanged();
    void enableHdrChanged();
    void hdrModeChanged();
    void hdrBrightnessModeChanged();
    void hdrBrightnessValuesChanged();
    void enableYUV444Changed();
    void videoDecoderSelectionChanged();
    void uiDisplayModeChanged();
    void windowModeChanged();
    void framePacingChanged();
    void videoEnhancementChanged();
    void streamResolutionScaleChanged();
    void streamResolutionScaleRatioChanged();
    void remoteResolutionChanged();
    void remoteResolutionWidthChanged();
    void remoteResolutionHeightChanged();
    void remoteFpsChanged();
    void remoteFpsRateChanged();
    void connectionWarningsChanged();
    void configurationWarningsChanged();
    void richPresenceChanged();
    void gamepadMouseChanged();
    void detectNetworkBlockingChanged();
    void showPerformanceOverlayChanged();
    void mouseButtonsChanged();
    void swapWinAltKeysChanged();
    void muteOnFocusLossChanged();
    void backgroundGamepadChanged();
    void gamepadQuitComboChanged();
    void reverseScrollDirectionChanged();
    void swapFaceButtonsChanged();
    void captureSysKeysModeChanged();
    void clipboardShortcutsChanged();
    void umbraSettingsChanged();
    void keepAwakeChanged();
    void languageChanged();
    void customScreenModeChanged();
    void customVddScreenModeChanged();
    void enableMicrophoneChanged();
    void overlayMenuPositionChanged();
    void autoUpdateCheckChanged();
    void rendererSelectionChanged();

private:
    explicit StreamingPreferences(QQmlEngine *qmlEngine);

    QString getSuffixFromLanguage(Language lang);

    QQmlEngine* m_QmlEngine;
};


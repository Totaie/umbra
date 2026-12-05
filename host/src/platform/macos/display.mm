/**
 * @file src/platform/macos/display.mm
 * @brief Definitions for display capture on macOS.
 *
 * ScreenCaptureKit first (upstream Sunshine's capture, d48326113 with b12662e56), which works in
 * the login window's session from macOS 14.4 and never waits forever for a frame, so a display
 * that sleeps or a session that goes away can't hang the stream. AVFoundation is the fallback.
 */

// standard includes
#include <algorithm>
#include <charconv>
#include <chrono>
#include <cstdint>
#include <cstring>
#include <optional>
#include <string_view>
#include <thread>
#include <vector>

// platform includes
#include <IOKit/pwr_mgt/IOPMLib.h>

// local includes
#include "src/config.h"
#include "src/logging.h"
#include "src/platform/common.h"
#include "src/platform/macos/av_img_t.h"
#include "src/platform/macos/av_video.h"
#include "src/platform/macos/display_helpers.h"
#include "src/platform/macos/misc.h"
#include "src/platform/macos/nv12_zero_device.h"
#import "src/platform/macos/sc_capture.h"
#include "src/platform/macos/sc_capture_loop.h"
#include "src/utility.h"
#include "src/video_colorspace.h"

// Avoid conflict between AVFoundation and libavutil both defining AVMediaType
#define AVMediaType AVMediaType_FFmpeg
#include "src/video.h"
#undef AVMediaType

// CoreGraphics' virtual displays are private API (as used by Chromium's tests and DeskPad). The
// classes are looked up at run time, so a macOS without them fails softly instead of at link.
@interface CGVirtualDisplayDescriptor: NSObject
@property (nonatomic) unsigned int vendorID;
@property (nonatomic) unsigned int productID;
@property (nonatomic) unsigned int serialNum;
@property (nonatomic) unsigned int maxPixelsWide;
@property (nonatomic) unsigned int maxPixelsHigh;
@property (nonatomic, strong) NSString *name;
@property (nonatomic) CGSize sizeInMillimeters;
@property (nonatomic, strong) id queue;
@property (nonatomic, copy) id terminationHandler;
@end

@interface CGVirtualDisplayMode: NSObject
- (instancetype)initWithWidth:(unsigned int)width height:(unsigned int)height refreshRate:(double)refreshRate;
@end

@interface CGVirtualDisplaySettings: NSObject
@property (nonatomic, strong) NSArray *modes;
@property (nonatomic) unsigned int hiDPI;
@end

@interface CGVirtualDisplay: NSObject
- (instancetype)initWithDescriptor:(CGVirtualDisplayDescriptor *)descriptor;
- (BOOL)applySettings:(CGVirtualDisplaySettings *)settings;
@property (nonatomic, readonly) unsigned int displayID;
@end

namespace platf {
  using namespace std::literals;

  /**
   * @brief Keeps the display from sleeping while it's captured. A sleeping display gives capture
   * nothing, and a Mac streamed from elsewhere sees no local activity to keep it lit.
   */
  class display_power_guard_t {
  public:
    display_power_guard_t() {
      if (IOPMAssertionCreateWithName(kIOPMAssertPreventUserIdleDisplaySleep, kIOPMAssertionLevelOn, CFSTR("Umbra Host display capture"), &assertion) != kIOReturnSuccess) {
        assertion = kIOPMNullAssertionID;
        BOOST_LOG(warning) << "Couldn't keep the display awake for capture"sv;
      }
    }

    ~display_power_guard_t() {
      if (assertion != kIOPMNullAssertionID) {
        IOPMAssertionRelease(assertion);
      }
    }

    display_power_guard_t(const display_power_guard_t &) = delete;
    display_power_guard_t &operator=(const display_power_guard_t &) = delete;

  private:
    IOPMAssertionID assertion = kIOPMNullAssertionID;
  };

  namespace {
    std::optional<CGDirectDisplayID> parse_display_id(std::string_view display_name) {
      if (display_name.empty()) {
        return std::nullopt;
      }

      CGDirectDisplayID display_id {};
      const auto *const begin {display_name.data()};
      const auto *const end {display_name.data() + display_name.size()};
      const auto [ptr, ec] {std::from_chars(begin, end, display_id)};
      if (ec != std::errc {} || ptr != end) {
        return std::nullopt;
      }

      return display_id;
    }

    /**
     * @brief Make ScreenCaptureKit deliver what the encoder will say the stream is: the client's
     * range and matrix, converted from the display's colour space (Display P3 on most Macs) to
     * the one the client shows it in.
     */
    API_AVAILABLE(macos(14.0))
    void apply_capture_colorspace(SCCapture *capture, const video::config_t &config) {
      const auto colorspace {video::colorspace_from_client_config(config, false)};
      capture.fullRange = colorspace.full_range;
      switch (colorspace.colorspace) {
        case video::colorspace_e::rec601:
          capture.colorMatrix = kCVImageBufferYCbCrMatrix_ITU_R_601_4;
          capture.colorSpaceName = kCGColorSpaceSRGB;
          break;
        case video::colorspace_e::rec709:
          capture.colorMatrix = kCVImageBufferYCbCrMatrix_ITU_R_709_2;
          capture.colorSpaceName = kCGColorSpaceSRGB;
          break;
        case video::colorspace_e::bt2020sdr:
          capture.colorMatrix = kCVImageBufferYCbCrMatrix_ITU_R_2020;
          capture.colorSpaceName = kCGColorSpaceITUR_2020;
          break;
        case video::colorspace_e::bt2020:
          capture.colorMatrix = kCVImageBufferYCbCrMatrix_ITU_R_2020;
          capture.colorSpaceName = kCGColorSpaceITUR_2100_PQ;
          break;
      }
      BOOST_LOG(info) << "SCCapture colour: matrix "sv << CFStringGetCStringPtr(capture.colorMatrix, kCFStringEncodingUTF8)
                      << (colorspace.full_range ? ", full range"sv : ", video range"sv);
    }

    OSType videotoolbox_pixel_format(const video::config_t &config) {
      const auto colorspace {video::colorspace_from_client_config(config, false)};
      return colorspace.bit_depth == 10 ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
    }

    /**
     * @brief Derive a steady_clock capture timestamp from a sample buffer's presentation timestamp.
     *
     * The PTS is on the mach host clock, so back-dating steady_clock::now() by the frame's age on
     * that clock includes AVFoundation's internal queueing delay in the reported frame latency.
     * @param sample_buffer Sample buffer received from AVFoundation.
     * @return Capture timestamp for the frame.
     */
    std::chrono::steady_clock::time_point frame_timestamp_from_pts(CMSampleBufferRef sample_buffer) {
      auto timestamp = std::chrono::steady_clock::now();
      const CMTime pts = CMSampleBufferGetPresentationTimeStamp(sample_buffer);
      if (CMTIME_IS_NUMERIC(pts)) {
        const CMTime frame_age = CMTimeSubtract(CMClockGetTime(CMClockGetHostTimeClock()), pts);
        const double frame_age_s = CMTimeGetSeconds(frame_age);
        if (frame_age_s > 0) {
          timestamp -= std::chrono::duration_cast<std::chrono::steady_clock::duration>(std::chrono::duration<double>(frame_age_s));
        }
      }
      return timestamp;
    }

    // Upper bound on how long the ScreenCaptureKit capture loop waits for a frame
    // before reporting a timeout and checking for interrupt requests again.
    constexpr auto SCKIT_FRAME_POLL_INTERVAL = std::chrono::nanoseconds {std::chrono::seconds {1}} / 60;

    /**
     * @brief Wrap a captured sample buffer into a Sunshine image.
     *
     * @param sample_buffer Sample buffer received from the capture backend.
     * @param img Image object to populate.
     * @return `true` when the sample buffer contained a usable pixel buffer.
     */
    bool process_frame(CMSampleBufferRef sample_buffer, img_t *img) {
      auto pixel_buffer = CMSampleBufferGetImageBuffer(sample_buffer);
      if (!pixel_buffer) {
        return false;
      }

      auto new_sample_buffer = std::make_shared<av_sample_buf_t>(sample_buffer);
      auto new_pixel_buffer = std::make_shared<av_pixel_buf_t>(new_sample_buffer->buf);

      auto av_img = (av_img_t *) img;

      auto old_data_retainer = std::make_shared<temp_retain_av_img_t>(
        av_img->sample_buffer,
        av_img->pixel_buffer,
        img->data
      );

      av_img->sample_buffer = new_sample_buffer;
      av_img->pixel_buffer = new_pixel_buffer;
      img->data = new_pixel_buffer->data();

      img->width = (int) CVPixelBufferGetWidth(new_pixel_buffer->buf);
      img->height = (int) CVPixelBufferGetHeight(new_pixel_buffer->buf);
      img->row_pitch = CVPixelBufferIsPlanar(new_pixel_buffer->buf) ?
                         (int) CVPixelBufferGetBytesPerRowOfPlane(new_pixel_buffer->buf, 0) :
                         (int) CVPixelBufferGetBytesPerRow(new_pixel_buffer->buf);
      img->pixel_pitch = img->row_pitch / img->width;
      img->frame_timestamp = frame_timestamp_from_pts(sample_buffer);

      old_data_retainer = nullptr;
      return true;
    }

    /**
     * @brief Synthesize a blank frame for capture backends that only deliver frames on screen changes.
     *
     * @param img Image object to populate.
     * @param width Frame width in pixels.
     * @param height Frame height in pixels.
     * @param pixel_format Pixel format of the synthesized frame.
     * @param backend_name Capture backend name used in log messages.
     * @return 0 on success; nonzero on failure.
     */
    int make_dummy_img(img_t *img, int width, int height, OSType pixel_format, std::string_view backend_name) {
      CVPixelBufferRef pixel_buffer = nullptr;
      NSDictionary *attrs = @{
        (NSString *) kCVPixelBufferIOSurfacePropertiesKey: @ {},
      };

      auto status = CVPixelBufferCreate(
        kCFAllocatorDefault,
        width,
        height,
        pixel_format,
        (__bridge CFDictionaryRef) attrs,
        &pixel_buffer
      );

      if (status != kCVReturnSuccess || !pixel_buffer) {
        BOOST_LOG(error) << backend_name << " dummy_img: failed to create pixel buffer"sv;
        return 1;
      }

      display_helpers::fill_black(pixel_buffer);

      CMVideoFormatDescriptionRef format_desc = nullptr;
      status = CMVideoFormatDescriptionCreateForImageBuffer(kCFAllocatorDefault, pixel_buffer, &format_desc);
      if (status != noErr || !format_desc) {
        CVPixelBufferRelease(pixel_buffer);
        BOOST_LOG(error) << backend_name << " dummy_img: failed to create format description"sv;
        return 1;
      }

      CMSampleTimingInfo timing = {kCMTimeInvalid, kCMTimeInvalid, kCMTimeInvalid};
      CMSampleBufferRef sample_buffer = nullptr;
      status = CMSampleBufferCreateForImageBuffer(kCFAllocatorDefault, pixel_buffer, YES, nullptr, nullptr, format_desc, &timing, &sample_buffer);
      CFRelease(format_desc);

      if (status != noErr || !sample_buffer) {
        CVPixelBufferRelease(pixel_buffer);
        BOOST_LOG(error) << backend_name << " dummy_img: failed to create sample buffer"sv;
        return 1;
      }

      auto ret = process_frame(sample_buffer, img) ? 0 : 1;
      CFRelease(sample_buffer);
      CVPixelBufferRelease(pixel_buffer);

      return ret;
    }

    /**
     * @brief Frame source adapter exposing an SCCapture controller to the capture loop.
     */
    class sc_frame_source_t: public sckit::frame_source_t {
    public:
      /**
       * @brief Wrap a capture controller.
       *
       * @param capture Controller owned by the display; it must outlive the adapter.
       */
      explicit sc_frame_source_t(SCCapture *capture):
          capture(capture) {
      }

      ~sc_frame_source_t() override {
        release_frame_signal();
      }

      bool start() override {
        if (![capture captureVideo]) {
          BOOST_LOG(error) << "SCCapture failed to start the capture stream"sv;
          return false;
        }

        frame_signal = capture.frameSignal;
        if (!frame_signal) {
          BOOST_LOG(error) << "SCCapture failed to create frame signal"sv;
          [capture stopCapture];
          return false;
        }
        dispatch_retain(frame_signal);
        return true;
      }

      void wait_frame(std::chrono::nanoseconds timeout) override {
        dispatch_semaphore_wait(frame_signal, dispatch_time(DISPATCH_TIME_NOW, timeout.count()));
      }

      [[nodiscard]] bool stopped() const override {
        return capture.streamFailed;
      }

      CMSampleBufferRef copy_latest_sample_buffer() override {
        return [capture copyLatestSampleBuffer];
      }

      void stop() override {
        [capture stopCapture];
        release_frame_signal();
      }

    private:
      /**
       * @brief Drop the retained frame semaphore, if any.
       */
      void release_frame_signal() {
        if (frame_signal) {
          dispatch_release(frame_signal);
          frame_signal = nullptr;
        }
      }

      SCCapture *capture;  ///< Borrowed capture controller.
      dispatch_semaphore_t frame_signal {};  ///< Frame-arrival semaphore, retained while the stream runs.
    };
  }  // namespace

  struct av_display_t: public display_t {
    AVVideo *av_capture {};
    CGDirectDisplayID display_id {};
    std::unique_ptr<display_power_guard_t> display_power_guard;  ///< Keeps the display lit while capturing.

    ~av_display_t() override {
      [av_capture release];
    }

    capture_e capture(const push_captured_image_cb_t &push_captured_image_cb, const pull_free_image_cb_t &pull_free_image_cb, bool *cursor) override {
      auto signal = [av_capture capture:^(CMSampleBufferRef sampleBuffer) {
        auto new_sample_buffer = std::make_shared<av_sample_buf_t>(sampleBuffer);
        auto new_pixel_buffer = std::make_shared<av_pixel_buf_t>(new_sample_buffer->buf);

        std::shared_ptr<img_t> img_out;
        if (!pull_free_image_cb(img_out)) {
          // got interrupt signal
          // returning false here stops capture backend
          return false;
        }
        auto av_img = std::static_pointer_cast<av_img_t>(img_out);

        auto old_data_retainer = std::make_shared<temp_retain_av_img_t>(
          av_img->sample_buffer,
          av_img->pixel_buffer,
          img_out->data
        );

        av_img->sample_buffer = new_sample_buffer;
        av_img->pixel_buffer = new_pixel_buffer;
        img_out->data = new_pixel_buffer->data();

        img_out->width = (int) CVPixelBufferGetWidth(new_pixel_buffer->buf);
        img_out->height = (int) CVPixelBufferGetHeight(new_pixel_buffer->buf);
        img_out->row_pitch = (int) CVPixelBufferGetBytesPerRow(new_pixel_buffer->buf);
        img_out->pixel_pitch = img_out->row_pitch / img_out->width;

        old_data_retainer = nullptr;

        if (!push_captured_image_cb(std::move(img_out), true)) {
          // got interrupt signal
          // returning false here stops capture backend
          return false;
        }

        return true;
      }];

      // FIXME: We should time out if an image isn't returned for a while
      dispatch_semaphore_wait(signal, DISPATCH_TIME_FOREVER);

      return capture_e::ok;
    }

    std::shared_ptr<img_t> alloc_img() override {
      return std::make_shared<av_img_t>();
    }

    std::unique_ptr<avcodec_encode_device_t> make_avcodec_encode_device(pix_fmt_e pix_fmt) override {
      if (pix_fmt == pix_fmt_e::yuv420p) {
        av_capture.pixelFormat = kCVPixelFormatType_32BGRA;

        return std::make_unique<avcodec_encode_device_t>();
      } else if (pix_fmt == pix_fmt_e::nv12 || pix_fmt == pix_fmt_e::p010) {
        auto device = std::make_unique<nv12_zero_device>();

        device->init(static_cast<void *>(av_capture), pix_fmt, setResolution, setPixelFormat);

        return device;
      } else {
        BOOST_LOG(error) << "Unsupported Pixel Format."sv;
        return nullptr;
      }
    }

    int dummy_img(img_t *img) override {
      if (!platf::is_screen_capture_allowed()) {
        // If we don't have the screen capture permission, this function will hang
        // indefinitely without doing anything useful. Exit instead to avoid this.
        // A non-zero return value indicates failure to the calling function.
        return 1;
      }

      auto signal = [av_capture capture:^(CMSampleBufferRef sampleBuffer) {
        auto new_sample_buffer = std::make_shared<av_sample_buf_t>(sampleBuffer);
        auto new_pixel_buffer = std::make_shared<av_pixel_buf_t>(new_sample_buffer->buf);

        auto av_img = (av_img_t *) img;

        auto old_data_retainer = std::make_shared<temp_retain_av_img_t>(
          av_img->sample_buffer,
          av_img->pixel_buffer,
          img->data
        );

        av_img->sample_buffer = new_sample_buffer;
        av_img->pixel_buffer = new_pixel_buffer;
        img->data = new_pixel_buffer->data();

        img->width = (int) CVPixelBufferGetWidth(new_pixel_buffer->buf);
        img->height = (int) CVPixelBufferGetHeight(new_pixel_buffer->buf);
        img->row_pitch = (int) CVPixelBufferGetBytesPerRow(new_pixel_buffer->buf);
        img->pixel_pitch = img->row_pitch / img->width;

        old_data_retainer = nullptr;

        // returning false here stops capture backend
        return false;
      }];

      dispatch_semaphore_wait(signal, DISPATCH_TIME_FOREVER);

      return 0;
    }

    /**
     * A bridge from the pure C++ code of the hwdevice_t class to the pure Objective C code.
     *
     * display --> an opaque pointer to an object of this class
     * width --> the intended capture width
     * height --> the intended capture height
     */
    static void setResolution(void *display, int width, int height) {
      [static_cast<AVVideo *>(display) setFrameWidth:width frameHeight:height];
    }

    static void setPixelFormat(void *display, OSType pixelFormat) {
      static_cast<AVVideo *>(display).pixelFormat = pixelFormat;
    }
  };

  /**
   * @brief ScreenCaptureKit-based macOS display capture source.
   */
  struct sc_display_t: public display_t {
    SCCapture *sc_capture {};  ///< ScreenCaptureKit capture controller.
    CGDirectDisplayID display_id {};  ///< Display ID.
    std::unique_ptr<display_power_guard_t> display_power_guard;  ///< Keeps the display lit while capturing.

    ~sc_display_t() override {
      [sc_capture stopCapture];
      [sc_capture release];
    }

    capture_e capture(const push_captured_image_cb_t &push_captured_image_cb, const pull_free_image_cb_t &pull_free_image_cb, bool *cursor) override {
      sc_frame_source_t source {sc_capture};
      auto &policy = sckit::backend_policy();

      const auto status = sckit::run_capture_loop(source, policy, push_captured_image_cb, pull_free_image_cb, process_frame, SCKIT_FRAME_POLL_INTERVAL);
      if (status == capture_e::reinit) {
        if (policy.stream_start_failed()) {
          BOOST_LOG(warning) << "SCCapture stream could not be started; reinitializing capture on AVFoundation"sv;
        } else {
          BOOST_LOG(warning) << "SCCapture stream stopped unexpectedly; reinitializing capture"sv;
        }
      }
      return status;
    }

    static void setResolution(void *display, int width, int height) {
      [static_cast<SCCapture *>(display) setFrameWidth:width frameHeight:height];
    }

    static void setPixelFormat(void *display, OSType pixelFormat) {
      static_cast<SCCapture *>(display).pixelFormat = pixelFormat;
    }

    /**
     * @brief Allocate an image buffer compatible with this display backend.
     *
     * @return Allocated img object, or null when unavailable.
     */
    std::shared_ptr<img_t> alloc_img() override {
      return std::make_shared<av_img_t>();
    }

    /**
     * @brief Create AVCodec encode device.
     *
     * @param pix_fmt Sunshine pixel format to convert or allocate for.
     * @return Constructed AVCodec encode device object.
     */
    std::unique_ptr<avcodec_encode_device_t> make_avcodec_encode_device(pix_fmt_e pix_fmt) override {
      if (pix_fmt == pix_fmt_e::yuv420p) {
        sc_capture.pixelFormat = kCVPixelFormatType_32BGRA;

        return std::make_unique<avcodec_encode_device_t>();
      } else if (pix_fmt == pix_fmt_e::nv12 || pix_fmt == pix_fmt_e::p010) {
        auto device = std::make_unique<nv12_zero_device>();

        device->init(static_cast<void *>(sc_capture), pix_fmt, setResolution, setPixelFormat);

        return device;
      } else {
        BOOST_LOG(error) << "Unsupported Pixel Format."sv;
        return nullptr;
      }
    }

    /**
     * @brief Populate a fallback image when real capture data is unavailable.
     *
     * @param img Image or frame object to read from or populate.
     * @return Capture status reported to the streaming pipeline.
     */
    int dummy_img(img_t *img) override {
      if (!platf::is_screen_capture_allowed()) {
        // A non-zero return value indicates failure to the calling function.
        return 1;
      }

      // ScreenCaptureKit only delivers frames on screen updates, so synthesize a blank frame
      // instead of waiting for one.
      return make_dummy_img(img, sc_capture.frameWidth, sc_capture.frameHeight, sc_capture.pixelFormat, "SCCapture"sv);
    }
  };


  namespace {
    /// The virtual display made for a Mac with no screen; it lasts as long as this process.
    id headless_display = nil;

    uint32_t active_display_count() {
      uint32_t count = 0;
      if (CGGetActiveDisplayList(0, nullptr, &count) != kCGErrorSuccess) {
        return 0;
      }
      return count;
    }

    /// Displays attached at all, asleep or not.
    uint32_t online_display_count() {
      uint32_t count = 0;
      if (CGGetOnlineDisplayList(0, nullptr, &count) != kCGErrorSuccess) {
        return 0;
      }
      return count;
    }

    /**
     * @brief Gives a Mac with no active display one to stream: a virtual display at the client's
     * resolution. A Mac Studio with its monitor unplugged or switched off has nothing to capture.
     * Set UMBRA_NO_VIRTUAL_DISPLAY=1 to turn this off.
     * @return The virtual display's id, if one exists.
     */
    std::optional<CGDirectDisplayID> ensure_headless_display(const video::config_t &config) {
      if (headless_display != nil) {
        return [(CGVirtualDisplay *) headless_display displayID];
      }
      if (const char *off = getenv("UMBRA_NO_VIRTUAL_DISPLAY"); off && *off && *off != '0') {
        return std::nullopt;
      }

      Class descriptor_class = NSClassFromString(@"CGVirtualDisplayDescriptor");
      Class mode_class = NSClassFromString(@"CGVirtualDisplayMode");
      Class settings_class = NSClassFromString(@"CGVirtualDisplaySettings");
      Class display_class = NSClassFromString(@"CGVirtualDisplay");
      if (!descriptor_class || !mode_class || !settings_class || !display_class) {
        BOOST_LOG(warning) << "This macOS has no virtual displays; with no screen attached there is nothing to stream"sv;
        return std::nullopt;
      }

      const unsigned width = config.width > 0 ? static_cast<unsigned>(config.width) : 1920;
      const unsigned height = config.height > 0 ? static_cast<unsigned>(config.height) : 1080;
      const double refresh = config.framerate > 0 ? config.framerate : 60;

      @try {
        CGVirtualDisplayDescriptor *descriptor = [[descriptor_class alloc] init];
        descriptor.queue = dispatch_queue_create("dev.totaie.umbra.virtual-display", DISPATCH_QUEUE_SERIAL);
        descriptor.name = @"Umbra Virtual Display";
        descriptor.vendorID = 0x1209;  // pid.codes, a non-zero vendor macOS 14 requires
        descriptor.productID = 0x5542;
        descriptor.serialNum = 1;
        descriptor.maxPixelsWide = width;
        descriptor.maxPixelsHigh = height;
        // macOS 27 wants a panel at least ~120 mm on its short side; this is a 27" 16:9 screen.
        descriptor.sizeInMillimeters = CGSizeMake(597, 336);

        CGVirtualDisplay *display = [[display_class alloc] initWithDescriptor:descriptor];
        [descriptor release];
        if (!display) {
          BOOST_LOG(error) << "macOS refused to create a virtual display"sv;
          return std::nullopt;
        }

        CGVirtualDisplaySettings *settings = [[settings_class alloc] init];
        CGVirtualDisplayMode *mode = [[mode_class alloc] initWithWidth:width height:height refreshRate:refresh];
        settings.hiDPI = 0;
        settings.modes = @[mode];
        [mode release];
        BOOL applied = [display applySettings:settings];
        [settings release];
        if (!applied) {
          BOOST_LOG(error) << "macOS refused the virtual display's mode "sv << width << 'x' << height << '@' << refresh;
          [display release];
          return std::nullopt;
        }

        headless_display = display;
        const CGDirectDisplayID virtual_id = display.displayID;
        for (int i = 0; i < 60 && active_display_count() == 0; ++i) {
          std::this_thread::sleep_for(50ms);
        }
        BOOST_LOG(info) << "No display was active, so streaming a virtual one: "sv << width << 'x' << height << '@' << refresh << " (id "sv << virtual_id << ')';
        return virtual_id;
      } @catch (NSException *exception) {
        BOOST_LOG(error) << "Creating a virtual display failed: "sv << exception.reason.UTF8String;
        return std::nullopt;
      }
    }
  }  // namespace

  std::shared_ptr<display_t> display(
    platf::mem_type_e hwdevice_type,
    const std::string &display_name,
    const video::config_t &config,
    const std::optional<adapter_id_t> &required_adapter
  ) {
    (void) required_adapter;
    if (hwdevice_type != platf::mem_type_e::system && hwdevice_type != platf::mem_type_e::videotoolbox) {
      BOOST_LOG(error) << "Could not initialize display with the given hw device type."sv;
      return nullptr;
    }

    // Light a sleeping display first: until it's on, it isn't in the active list and
    // ScreenCaptureKit can't see it.
    wake_display();
    if (online_display_count() > 0) {
      // A monitor can take a few seconds to come out of sleep.
      for (int i = 0; i < 100 && active_display_count() == 0; ++i) {
        std::this_thread::sleep_for(50ms);
      }
    }
    auto display_power_guard = std::make_unique<display_power_guard_t>();

    // Default to main display
    CGDirectDisplayID display_id = CGMainDisplayID();

    std::optional<CGDirectDisplayID> virtual_display;
    if (online_display_count() == 0 || headless_display != nil) {
      virtual_display = ensure_headless_display(config);
    }

    if (virtual_display) {
      display_id = *virtual_display;
    } else if (const auto configured_display_id {parse_display_id(display_name)}) {
      display_id = *configured_display_id;
    } else if (!display_name.empty()) {
      BOOST_LOG(warning) << "Configured display ["sv << display_name
                         << "] is not a valid macOS capture display id. Falling back to main display ["sv
                         << display_id << "]."sv;
    }

    BOOST_LOG(info) << "Detecting displays"sv;
    for (NSDictionary *item in [AVVideo displayNames]) {
      NSNumber *number = item[@"id"];
      NSString *name = item[@"displayName"];
      BOOST_LOG(info) << "Detected display: "sv << (name ? name.UTF8String : "(unnamed)") << " (id: "sv << number.unsignedIntValue << ")"sv;
    }

    BOOST_LOG(info) << "Configuring selected display ("sv << display_id << ") to stream"sv;

    // Prefer ScreenCaptureKit: it works at the login window from macOS 14.4, and it composites the
    // cursor itself, which avoids an AVCaptureScreenInput bug where a hidden cursor never comes back.
    if (@available(macOS 14.0, *)) {
      // A stream start failure steers only this rebuild to AVFoundation; the next display tries
      // ScreenCaptureKit again.
      if (sckit::backend_policy().take_stream_start_failure()) {
        BOOST_LOG(info) << "SCCapture stream failed to start; using AVFoundation for this display"sv;
      } else if ([SCCapture isAvailable]) {
        auto display = std::make_shared<sc_display_t>();
        display->display_id = display_id;
        display->display_power_guard = std::move(display_power_guard);
        display->sc_capture = [[SCCapture alloc] initWithDisplay:display_id frameRate:config.framerate];

        if (display->sc_capture) {
          display->width = display->sc_capture.frameWidth;
          display->height = display->sc_capture.frameHeight;
          apply_capture_colorspace(display->sc_capture, config);
          display_helpers::init_display_geometry(*display, display_id);

          if (hwdevice_type == platf::mem_type_e::videotoolbox) {
            const auto pixel_format {videotoolbox_pixel_format(config)};
            [display->sc_capture setFrameWidth:config.width frameHeight:config.height];
            display->sc_capture.pixelFormat = pixel_format;
          }

          BOOST_LOG(info) << "Capturing with ScreenCaptureKit"sv;
          return display;
        }

        display_power_guard = std::move(display->display_power_guard);
        BOOST_LOG(error) << "SCCapture setup failed, trying AVFoundation..."sv;
      }
    }

    auto display = std::make_shared<av_display_t>();
    display->display_id = display_id;
    display->display_power_guard = std::move(display_power_guard);

    display->av_capture = [[AVVideo alloc] initWithDisplay:display->display_id frameRate:config.framerate];

    if (!display->av_capture) {
      BOOST_LOG(error) << "Video setup failed."sv;
      return nullptr;
    }

    display->width = display->av_capture.frameWidth;
    display->height = display->av_capture.frameHeight;
    display->av_capture.fullRange = video::colorspace_from_client_config(config, false).full_range;
    display_helpers::init_display_geometry(*display, display->display_id);

    BOOST_LOG(info) << "Capturing with AVFoundation"sv;
    return display;
  }

  std::vector<std::string> display_names(mem_type_e hwdevice_type) {
    std::vector<std::string> display_names;
    if (hwdevice_type != platf::mem_type_e::system && hwdevice_type != platf::mem_type_e::videotoolbox) {
      return display_names;
    }

    for (NSDictionary *item in [AVVideo displayNames]) {
      NSString *name = item[@"name"];
      display_names.emplace_back(name.UTF8String);
    }

    // No screen at all: display() makes a virtual one, so there is still something to offer.
    if (display_names.empty() && getenv("UMBRA_NO_VIRTUAL_DISPLAY") == nullptr) {
      display_names.emplace_back("virtual");
    }

    return display_names;
  }

  /**
   * @brief Returns if GPUs/drivers have changed since the last call to this function.
   * @return `true` if a change has occurred or if it is unknown whether a change occurred.
   */
  bool needs_encoder_reenumeration() {
    return true;
  }
}  // namespace platf

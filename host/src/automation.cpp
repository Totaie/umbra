/**
 * @file src/automation.cpp
 * @brief Screenshots and input for automation; see automation.h.
 */
// header include
#include "automation.h"

// standard includes
#include <algorithm>
#include <array>
#include <chrono>
#include <cmath>
#include <cstring>
#include <map>
#include <mutex>
#include <thread>
#include <vector>

// lib includes
#include <moonlight-common-c/src/Input.h>
#include <moonlight-common-c/src/Limelight.h>
#ifdef SUNSHINE_HAS_ZLIB
  #include <zlib.h>
#endif

// local includes
#include "crypto.h"
#include "globals.h"
#include "input.h"
#include "logging.h"
#include "platform/common.h"
#include "utility.h"
#include "video.h"

using namespace std::literals;

namespace automation {
  namespace {
    constexpr int default_max_dim = 1568;
    constexpr int wheel_delta = 120;  ///< One notch, as Windows (and the protocol) count it

    /// One screenshot or input at a time: captures are created per request, and input
    /// must arrive in the order it was asked for.
    std::mutex request_mutex;

    /// Where a display's screenshots map onto it, for input aimed at them.
    struct geometry_t {
      std::string name;
      int width = 0;  ///< Image size the coordinates are in
      int height = 0;
      input::touch_port_t port {};
    };

    std::map<std::pair<int, int>, geometry_t> geometry_cache;  ///< By (display, max_dim)

    safe::mail_t input_mail;
    std::shared_ptr<input::input_t> input_context;

    video::config_t capture_config() {
      video::config_t config {};
      config.width = 1920;
      config.height = 1080;
      config.framerate = 30;
      config.bitrate = 5000;
      config.slicesPerFrame = 1;
      config.numRefFrames = 1;
      return config;
    }

    std::vector<std::string> display_names() {
      return platf::display_names(platf::mem_type_e::system);
    }

    /// The display's logical size (what the desktop calls its size), fitted into max_dim.
    std::pair<int, int> image_size(const platf::display_t &display, int max_dim) {
      int w = display.logical_width > 0 ? display.logical_width : display.width;
      int h = display.logical_height > 0 ? display.logical_height : display.height;
      if (max_dim > 0 && std::max(w, h) > max_dim) {
        const double scale = (double) max_dim / std::max(w, h);
        w = std::max(1, (int) std::lround(w * scale));
        h = std::max(1, (int) std::lround(h * scale));
      }
      return {w, h};
    }

    /// As video::make_port does for a stream, with the screenshot standing in for the
    /// client's video: a point in the image lands on that point of the display.
    input::touch_port_t make_port(const platf::display_t &display, int width, int height) {
      const float wd = display.width;
      const float hd = display.height;
      const float scalar = std::fminf((float) width / wd, (float) height / hd);

      float scalar_tpcoords = 1.0f;
      int env_logical_width = 0;
      int env_logical_height = 0;
      if (display.logical_width > 0 && display.logical_height > 0 &&
          display.env_logical_width > 0 && display.env_logical_height > 0) {
        scalar_tpcoords = std::fminf(wd / display.logical_width, hd / display.logical_height);
        env_logical_width = display.env_logical_width;
        env_logical_height = display.env_logical_height;
      }

      const float offset_x = (width - scalar * wd) * 0.5f;
      const float offset_y = (height - scalar * hd) * 0.5f;

      input::touch_port_t port {};
      port.offset_x = display.offset_x;
      port.offset_y = display.offset_y;
      port.width = width;
      port.height = height;
      port.env_width = display.env_width;
      port.env_height = display.env_height;
      port.client_offsetX = offset_x;
      port.client_offsetY = offset_y;
      port.scalar_inv = 1.0f / scalar;
      port.scalar_tpcoords = scalar_tpcoords;
      port.env_logical_width = env_logical_width;
      port.env_logical_height = env_logical_height;
      return port;
    }

    std::shared_ptr<platf::display_t> open_display(int index, std::string &name, std::string &error) {
      const auto names = display_names();
      if (names.empty()) {
        error = "no display to capture (is anyone signed in on the host?)";
        return nullptr;
      }
      if (index < 0 || index >= (int) names.size()) {
        error = "display " + std::to_string(index) + " doesn't exist; there are " + std::to_string(names.size());
        return nullptr;
      }
      name = names[index];
      auto display = platf::display(platf::mem_type_e::system, name, capture_config());
      if (!display) {
        error = "couldn't open display " + std::to_string(index) + " for capture";
      }
      return display;
    }

    // --- PNG ---------------------------------------------------------------------------

    std::uint32_t crc32_of(const std::uint8_t *data, std::size_t size, std::uint32_t crc = 0) {
#ifdef SUNSHINE_HAS_ZLIB
      return (std::uint32_t) ::crc32(crc, data, (uInt) size);
#else
      static const auto table = [] {
        std::array<std::uint32_t, 256> t {};
        for (std::uint32_t n = 0; n < 256; ++n) {
          std::uint32_t c = n;
          for (int k = 0; k < 8; ++k) {
            c = (c & 1) ? 0xEDB88320u ^ (c >> 1) : c >> 1;
          }
          t[n] = c;
        }
        return t;
      }();
      crc = ~crc;
      for (std::size_t i = 0; i < size; ++i) {
        crc = table[(crc ^ data[i]) & 0xFF] ^ (crc >> 8);
      }
      return ~crc;
#endif
    }

    void put_u32(std::string &out, std::uint32_t v) {
      out.push_back((char) (v >> 24));
      out.push_back((char) (v >> 16));
      out.push_back((char) (v >> 8));
      out.push_back((char) v);
    }

    void put_chunk(std::string &out, const char *type, const std::string &data) {
      put_u32(out, (std::uint32_t) data.size());
      std::string body(type, 4);
      body += data;
      out += body;
      put_u32(out, crc32_of(reinterpret_cast<const std::uint8_t *>(body.data()), body.size()));
    }

    /// zlib data: compressed when zlib is available, stored blocks otherwise.
    std::string zlib_stream(const std::string &raw) {
#ifdef SUNSHINE_HAS_ZLIB
      uLongf size = compressBound((uLong) raw.size());
      std::string compressed(size, '\0');
      if (compress2(reinterpret_cast<Bytef *>(compressed.data()), &size, reinterpret_cast<const Bytef *>(raw.data()), (uLong) raw.size(), 6) == Z_OK) {
        compressed.resize(size);
        return compressed;
      }
#endif
      std::string out = "\x78\x01"s;
      std::size_t pos = 0;
      do {
        const std::size_t n = std::min<std::size_t>(65535, raw.size() - pos);
        const bool last = pos + n >= raw.size();
        out.push_back(last ? 1 : 0);
        out.push_back((char) (n & 0xFF));
        out.push_back((char) (n >> 8));
        out.push_back((char) (~n & 0xFF));
        out.push_back((char) ((~n >> 8) & 0xFF));
        out.append(raw, pos, n);
        pos += n;
      } while (pos < raw.size());
      std::uint32_t a = 1, b = 0;
      for (unsigned char c : raw) {
        a = (a + c) % 65521;
        b = (b + a) % 65521;
      }
      put_u32(out, (b << 16) | a);
      return out;
    }

    /// 8-bit RGB, no interlace; each row filtered with Sub, which suits screen content.
    std::string encode_png(const std::vector<std::uint8_t> &rgb, int width, int height) {
      std::string raw;
      raw.reserve((std::size_t) height * (width * 3 + 1));
      for (int y = 0; y < height; ++y) {
        raw.push_back(1);  // Sub
        const auto *row = rgb.data() + (std::size_t) y * width * 3;
        for (int x = 0; x < width * 3; ++x) {
          raw.push_back((char) (row[x] - (x >= 3 ? row[x - 3] : 0)));
        }
      }

      std::string png = "\x89PNG\r\n\x1a\n"s;
      std::string ihdr;
      put_u32(ihdr, (std::uint32_t) width);
      put_u32(ihdr, (std::uint32_t) height);
      ihdr += "\x08\x02\x00\x00\x00"s;  // 8 bits, RGB, deflate, adaptive filters, no interlace
      put_chunk(png, "IHDR", ihdr);
      put_chunk(png, "IDAT", zlib_stream(raw));
      put_chunk(png, "IEND", {});
      return png;
    }

    /// BGRA (or BGRx) to RGB, box-averaged down to width x height.
    std::vector<std::uint8_t> scale_to_rgb(const std::uint8_t *src, int src_w, int src_h, int stride, int width, int height) {
      std::vector<std::uint8_t> out((std::size_t) width * height * 3);
      for (int y = 0; y < height; ++y) {
        const int y0 = (int) ((std::int64_t) y * src_h / height);
        const int y1 = std::max(y0 + 1, (int) ((std::int64_t) (y + 1) * src_h / height));
        for (int x = 0; x < width; ++x) {
          const int x0 = (int) ((std::int64_t) x * src_w / width);
          const int x1 = std::max(x0 + 1, (int) ((std::int64_t) (x + 1) * src_w / width));
          std::uint32_t r = 0, g = 0, b = 0, n = 0;
          for (int sy = y0; sy < y1; ++sy) {
            const auto *p = src + (std::size_t) sy * stride + (std::size_t) x0 * 4;
            for (int sx = x0; sx < x1; ++sx, p += 4) {
              b += p[0];
              g += p[1];
              r += p[2];
              ++n;
            }
          }
          auto *d = out.data() + ((std::size_t) y * width + x) * 3;
          d[0] = (std::uint8_t) (r / n);
          d[1] = (std::uint8_t) (g / n);
          d[2] = (std::uint8_t) (b / n);
        }
      }
      return out;
    }

    // --- Input ---------------------------------------------------------------------------

    template<class T>
    std::vector<std::uint8_t> packet_bytes(T &packet, std::size_t size = sizeof(T)) {
      packet.header.size = util::endian::big<std::uint32_t>((std::uint32_t) (size - sizeof(std::uint32_t)));
      std::vector<std::uint8_t> bytes(size);
      std::memcpy(bytes.data(), &packet, size);
      return bytes;
    }

    void send(std::vector<std::uint8_t> &&bytes) {
      input::passthrough(input_context, std::move(bytes), crypto::PERM::_all);
    }

    void pause(std::chrono::milliseconds ms = 25ms) {
      std::this_thread::sleep_for(ms);
    }

    void move_to(const geometry_t &geometry, int x, int y) {
      NV_ABS_MOUSE_MOVE_PACKET p {};
      p.header.magic = util::endian::little<std::uint32_t>(MOUSE_MOVE_ABS_MAGIC);
      p.x = util::endian::big<std::int16_t>((std::int16_t) std::clamp(x, 0, geometry.width - 1));
      p.y = util::endian::big<std::int16_t>((std::int16_t) std::clamp(y, 0, geometry.height - 1));
      p.width = util::endian::big<std::int16_t>((std::int16_t) geometry.width);
      p.height = util::endian::big<std::int16_t>((std::int16_t) geometry.height);
      send(packet_bytes(p));
    }

    void button(int which, bool down) {
      NV_MOUSE_BUTTON_PACKET p {};
      p.header.magic = util::endian::little<std::uint32_t>(down ? MOUSE_BUTTON_DOWN_EVENT_MAGIC_GEN5 : MOUSE_BUTTON_UP_EVENT_MAGIC_GEN5);
      p.button = (std::uint8_t) which;
      send(packet_bytes(p));
    }

    void scroll(int dy, int dx) {
      if (dy) {
        NV_SCROLL_PACKET p {};
        p.header.magic = util::endian::little<std::uint32_t>(SCROLL_MAGIC_GEN5);
        // Positive dy scrolls down, as a page does; the protocol counts up as positive.
        const auto amount = util::endian::big<std::int16_t>((std::int16_t) std::clamp(-dy * wheel_delta, -32000, 32000));
        p.scrollAmt1 = amount;
        p.scrollAmt2 = amount;
        send(packet_bytes(p));
      }
      if (dx) {
        SS_HSCROLL_PACKET p {};
        p.header.magic = util::endian::little<std::uint32_t>(SS_HSCROLL_MAGIC);
        p.scrollAmount = util::endian::big<std::int16_t>((std::int16_t) std::clamp(dx * wheel_delta, -32000, 32000));
        send(packet_bytes(p));
      }
    }

    void key(std::uint8_t vk, std::uint8_t modifiers, bool down) {
      NV_KEYBOARD_PACKET p {};
      p.header.magic = util::endian::little<std::uint32_t>(down ? KEY_DOWN_EVENT_MAGIC : KEY_UP_EVENT_MAGIC);
      p.keyCode = (short) util::endian::little<std::uint16_t>((std::uint16_t) (0x8000 | vk));
      p.modifiers = (char) modifiers;
      send(packet_bytes(p));
    }

    /// A character as a key on a US layout: virtual key, and whether Shift goes with it.
    std::optional<std::pair<std::uint8_t, bool>> ascii_key(char c) {
      if (c >= 'a' && c <= 'z') {
        return std::make_pair((std::uint8_t) ('A' + (c - 'a')), false);
      }
      if (c >= 'A' && c <= 'Z') {
        return std::make_pair((std::uint8_t) c, true);
      }
      if (c >= '0' && c <= '9') {
        return std::make_pair((std::uint8_t) c, false);
      }
      static const std::map<char, std::pair<std::uint8_t, bool>> keys {
        {' ', {0x20, false}}, {'\n', {0x0D, false}}, {'\t', {0x09, false}},
        {'-', {0xBD, false}}, {'_', {0xBD, true}}, {'=', {0xBB, false}}, {'+', {0xBB, true}},
        {'[', {0xDB, false}}, {'{', {0xDB, true}}, {']', {0xDD, false}}, {'}', {0xDD, true}},
        {'\\', {0xDC, false}}, {'|', {0xDC, true}}, {';', {0xBA, false}}, {':', {0xBA, true}},
        {'\'', {0xDE, false}}, {'"', {0xDE, true}}, {',', {0xBC, false}}, {'<', {0xBC, true}},
        {'.', {0xBE, false}}, {'>', {0xBE, true}}, {'/', {0xBF, false}}, {'?', {0xBF, true}},
        {'`', {0xC0, false}}, {'~', {0xC0, true}}, {'!', {'1', true}}, {'@', {'2', true}},
        {'#', {'3', true}}, {'$', {'4', true}}, {'%', {'5', true}}, {'^', {'6', true}},
        {'&', {'7', true}}, {'*', {'8', true}}, {'(', {'9', true}}, {')', {'0', true}},
      };
      if (auto it = keys.find(c); it != keys.end()) {
        return it->second;
      }
      return std::nullopt;
    }

    void type_unicode(const std::string &text);

    /**
     * Text as key presses where a key will do, Unicode text events for the rest.
     *
     * On Linux the Unicode path is Ctrl+Shift+U and the code point, which GTK and IBus
     * understand and KDE applications don't, so plain characters go as keys there.
     * Elsewhere the platform's own Unicode input is reliable and layout-independent.
     */
    void type_text(const std::string &text) {
#ifdef __linux__
      std::string pending;
      for (char c : text) {
        if (auto k = ascii_key(c)) {
          if (!pending.empty()) {
            type_unicode(pending);
            pending.clear();
          }
          if (k->second) {
            key(0xA0, 0, true);
          }
          key(k->first, k->second ? MODIFIER_SHIFT : 0, true);
          key(k->first, k->second ? MODIFIER_SHIFT : 0, false);
          if (k->second) {
            key(0xA0, 0, false);
          }
          pause(8ms);
        } else {
          pending.push_back(c);
        }
      }
      if (!pending.empty()) {
        type_unicode(pending);
      }
#else
      type_unicode(text);
#endif
    }

    void type_unicode(const std::string &text) {
      std::size_t pos = 0;
      while (pos < text.size()) {
        // Up to the packet's 32 bytes, never splitting a UTF-8 sequence.
        std::size_t n = std::min<std::size_t>(UTF8_TEXT_EVENT_MAX_COUNT, text.size() - pos);
        while (n > 0 && pos + n < text.size() && ((unsigned char) text[pos + n] & 0xC0) == 0x80) {
          --n;
        }
        if (n == 0) {
          break;
        }
        NV_UNICODE_PACKET p {};
        p.header.magic = util::endian::little<std::uint32_t>(UTF8_TEXT_EVENT_MAGIC);
        std::memcpy(p.text, text.data() + pos, n);
        send(packet_bytes(p, sizeof(NV_INPUT_HEADER) + n));
        pos += n;
        pause(10ms);
      }
    }

    struct key_t {
      std::uint8_t vk;
      std::uint8_t modifier;  ///< MODIFIER_* when the key is one
    };

    std::optional<key_t> key_named(std::string name) {
      std::transform(name.begin(), name.end(), name.begin(), [](unsigned char c) {
        return (char) std::tolower(c);
      });
      static const std::map<std::string, key_t> named {
        {"ctrl", {0xA2, MODIFIER_CTRL}},
        {"control", {0xA2, MODIFIER_CTRL}},
        {"shift", {0xA0, MODIFIER_SHIFT}},
        {"alt", {0xA4, MODIFIER_ALT}},
        {"option", {0xA4, MODIFIER_ALT}},
        {"meta", {0x5B, MODIFIER_META}},
        {"super", {0x5B, MODIFIER_META}},
        {"win", {0x5B, MODIFIER_META}},
        {"cmd", {0x5B, MODIFIER_META}},
        {"command", {0x5B, MODIFIER_META}},
        {"enter", {0x0D, 0}},
        {"return", {0x0D, 0}},
        {"tab", {0x09, 0}},
        {"escape", {0x1B, 0}},
        {"esc", {0x1B, 0}},
        {"backspace", {0x08, 0}},
        {"delete", {0x2E, 0}},
        {"del", {0x2E, 0}},
        {"insert", {0x2D, 0}},
        {"space", {0x20, 0}},
        {"left", {0x25, 0}},
        {"up", {0x26, 0}},
        {"right", {0x27, 0}},
        {"down", {0x28, 0}},
        {"home", {0x24, 0}},
        {"end", {0x23, 0}},
        {"pageup", {0x21, 0}},
        {"pagedown", {0x22, 0}},
        {"capslock", {0x14, 0}},
        {"printscreen", {0x2C, 0}},
        {"minus", {0xBD, 0}},
        {"-", {0xBD, 0}},
        {"equal", {0xBB, 0}},
        {"=", {0xBB, 0}},
        {"comma", {0xBC, 0}},
        {",", {0xBC, 0}},
        {"period", {0xBE, 0}},
        {".", {0xBE, 0}},
        {"slash", {0xBF, 0}},
        {"/", {0xBF, 0}},
        {"semicolon", {0xBA, 0}},
        {";", {0xBA, 0}},
        {"quote", {0xDE, 0}},
        {"'", {0xDE, 0}},
        {"backquote", {0xC0, 0}},
        {"`", {0xC0, 0}},
        {"bracketleft", {0xDB, 0}},
        {"[", {0xDB, 0}},
        {"bracketright", {0xDD, 0}},
        {"]", {0xDD, 0}},
        {"backslash", {0xDC, 0}},
        {"\\", {0xDC, 0}},
      };
      if (auto it = named.find(name); it != named.end()) {
        return it->second;
      }
      if (name.size() == 1 && name[0] >= 'a' && name[0] <= 'z') {
        return key_t {(std::uint8_t) ('A' + (name[0] - 'a')), 0};
      }
      if (name.size() == 1 && name[0] >= '0' && name[0] <= '9') {
        return key_t {(std::uint8_t) name[0], 0};
      }
      if (name.size() >= 2 && name[0] == 'f') {
        try {
          const int n = std::stoi(name.substr(1));
          if (n >= 1 && n <= 24) {
            return key_t {(std::uint8_t) (0x70 + n - 1), 0};
          }
        } catch (...) {
        }
      }
      return std::nullopt;
    }

    /// "ctrl+shift+t": modifiers down in order, the key pressed, everything back up.
    bool press_keys(const std::string &combo, std::string &error) {
      std::vector<key_t> keys;
      std::size_t start = 0;
      while (start <= combo.size()) {
        auto end = combo.find('+', start + 1);  // "+" itself would be the first character
        if (end == std::string::npos) {
          end = combo.size();
        }
        const auto part = combo.substr(start, end - start);
        auto k = key_named(part == "+" ? "equal" : part);
        if (!k) {
          error = "unknown key '" + part + "'";
          return false;
        }
        keys.push_back(*k);
        start = end + 1;
      }
      if (keys.empty()) {
        error = "no keys given";
        return false;
      }

      std::uint8_t modifiers = 0;
      for (const auto &k : keys) {
        key(k.vk, modifiers | k.modifier, true);
        modifiers |= k.modifier;
        pause(15ms);
      }
      for (auto it = keys.rbegin(); it != keys.rend(); ++it) {
        modifiers &= ~it->modifier;
        key(it->vk, modifiers, false);
        pause(15ms);
      }
      return true;
    }

    std::optional<geometry_t> geometry_for(int display, int max_dim, std::string &error) {
      if (auto it = geometry_cache.find({display, max_dim}); it != geometry_cache.end()) {
        return it->second;
      }
      std::string name;
      auto disp = open_display(display, name, error);
      if (!disp) {
        return std::nullopt;
      }
      geometry_t geometry;
      geometry.name = name;
      std::tie(geometry.width, geometry.height) = image_size(*disp, max_dim);
      geometry.port = make_port(*disp, geometry.width, geometry.height);
      geometry_cache[{display, max_dim}] = geometry;
      return geometry;
    }

    int button_named(const std::string &name) {
      if (name == "right") {
        return BUTTON_RIGHT;
      }
      if (name == "middle") {
        return BUTTON_MIDDLE;
      }
      return BUTTON_LEFT;
    }
  }  // namespace

  std::optional<screenshot_t> screenshot(int display, int max_dim, std::string &error) {
    std::lock_guard lock(request_mutex);
    if (max_dim < 0) {
      max_dim = default_max_dim;
    }

    std::string name;
    auto disp = open_display(display, name, error);
    if (!disp) {
      return std::nullopt;
    }
    // On macOS this is what asks the capture for BGRA instead of NV12; elsewhere it is
    // the plain system-memory device the software encoder uses.
    disp->make_avcodec_encode_device(platf::pix_fmt_e::yuv420p);

    std::vector<std::uint8_t> pixels;
    int width = 0, height = 0, stride = 0;
    bool got = false;
    const auto deadline = std::chrono::steady_clock::now() + 5s;
    std::vector<std::shared_ptr<platf::img_t>> pool {disp->alloc_img(), disp->alloc_img(), disp->alloc_img()};

    auto pull = [&](std::shared_ptr<platf::img_t> &out) -> bool {
      for (auto &img : pool) {
        if (img.use_count() == 1) {
          out = img;
          return true;
        }
      }
      out = disp->alloc_img();
      return true;
    };
    auto push = [&](std::shared_ptr<platf::img_t> &&img, bool captured) -> bool {
      if (captured && img && img->data && img->pixel_pitch == 4 && img->row_pitch > 0) {
        width = img->width > 0 ? img->width : disp->width;
        height = img->height > 0 ? img->height : disp->height;
        stride = img->row_pitch;
        pixels.assign(img->data, img->data + (std::size_t) stride * height);
        got = true;
      }
      return !got && std::chrono::steady_clock::now() < deadline;
    };

    bool cursor = true;
    disp->capture(push, pull, &cursor);

    if (!got) {
      error = "the display didn't produce a frame within 5 seconds";
      return std::nullopt;
    }

    screenshot_t shot;
    shot.display = display;
    shot.display_name = name;
    std::tie(shot.width, shot.height) = image_size(*disp, max_dim);
    shot.png = encode_png(scale_to_rgb(pixels.data(), width, height, stride, shot.width, shot.height), shot.width, shot.height);

    geometry_t geometry;
    geometry.name = name;
    geometry.width = shot.width;
    geometry.height = shot.height;
    geometry.port = make_port(*disp, shot.width, shot.height);
    geometry_cache[{display, max_dim}] = geometry;

    BOOST_LOG(info) << "Automation: screenshot of display "sv << display << " ("sv << name << ") at "sv
                    << shot.width << 'x' << shot.height << ", "sv << shot.png.size() / 1024 << " KiB"sv;
    return shot;
  }

  bool input(const nlohmann::json &request, std::string &error) {
    std::lock_guard lock(request_mutex);

    const auto action = request.value("action", ""s);
    const int display = request.value("display", 0);
    const int max_dim = request.value("max_dim", default_max_dim);

    if (!input_context) {
      input_mail = std::make_shared<safe::mail_raw_t>();
      input_context = input::alloc(input_mail);
    }

    auto at = [&](const char *xk, const char *yk) -> std::optional<std::pair<geometry_t, std::pair<int, int>>> {
      if (!request.contains(xk) || !request.contains(yk)) {
        error = std::string("'") + xk + "' and '" + yk + "' are needed";
        return std::nullopt;
      }
      auto geometry = geometry_for(display, max_dim, error);
      if (!geometry) {
        return std::nullopt;
      }
      // Every move carries the mapping, so input for another display or size can't
      // land with the previous one's.
      input_mail->event<input::touch_port_t>(mail::touch_port)->raise(geometry->port);
      return std::make_pair(*geometry, std::make_pair(request.at(xk).get<int>(), request.at(yk).get<int>()));
    };

    const int which = button_named(request.value("button", "left"s));

    if (action == "move" || action == "click" || action == "down" || action == "up") {
      if (request.contains("x")) {
        auto target = at("x", "y");
        if (!target) {
          return false;
        }
        move_to(target->first, target->second.first, target->second.second);
        pause(40ms);
      }
      if (action == "click") {
        const int count = std::clamp(request.value("count", 1), 1, 3);
        for (int i = 0; i < count; ++i) {
          button(which, true);
          pause(30ms);
          button(which, false);
          pause(60ms);
        }
      } else if (action == "down") {
        button(which, true);
      } else if (action == "up") {
        button(which, false);
      }
      return true;
    }

    if (action == "drag") {
      auto from = at("x", "y");
      if (!from) {
        return false;
      }
      if (!request.contains("to_x") || !request.contains("to_y")) {
        error = "'to_x' and 'to_y' are needed";
        return false;
      }
      const auto [x0, y0] = from->second;
      const int x1 = request.at("to_x").get<int>();
      const int y1 = request.at("to_y").get<int>();
      move_to(from->first, x0, y0);
      pause(40ms);
      button(which, true);
      pause(60ms);
      // In steps, so whatever is dragged sees the pointer travel rather than jump.
      constexpr int steps = 12;
      for (int i = 1; i <= steps; ++i) {
        move_to(from->first, x0 + (x1 - x0) * i / steps, y0 + (y1 - y0) * i / steps);
        pause(20ms);
      }
      pause(60ms);
      button(which, false);
      return true;
    }

    if (action == "scroll") {
      if (request.contains("x")) {
        auto target = at("x", "y");
        if (!target) {
          return false;
        }
        move_to(target->first, target->second.first, target->second.second);
        pause(40ms);
      }
      scroll(request.value("dy", 0), request.value("dx", 0));
      return true;
    }

    if (action == "key") {
      return press_keys(request.value("keys", ""s), error);
    }

    if (action == "type") {
      type_text(request.value("text", ""s));
      return true;
    }

    error = "unknown action '" + action + "' (move, click, down, up, drag, scroll, key, type)";
    return false;
  }

  nlohmann::json displays() {
    std::lock_guard lock(request_mutex);
    nlohmann::json out = nlohmann::json::array();
    const auto names = display_names();
    for (std::size_t i = 0; i < names.size(); ++i) {
      nlohmann::json entry {{"index", (int) i}, {"name", names[i]}};
      if (auto it = geometry_cache.find({(int) i, default_max_dim}); it != geometry_cache.end()) {
        entry["screenshot_width"] = it->second.width;
        entry["screenshot_height"] = it->second.height;
      }
      out.push_back(std::move(entry));
    }
    return out;
  }
}  // namespace automation

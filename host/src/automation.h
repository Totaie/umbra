/**
 * @file src/automation.h
 * @brief Screenshots and input for automation (AI assistants), over the host's HTTPS API.
 *
 * Software that works this machine for someone needs to see the screen and use the
 * mouse and keyboard without decoding a video stream. These are the host-side halves:
 * a still of a display as PNG, and input sent through the same path a streaming
 * client's goes (input::passthrough), so it behaves exactly like one on every OS.
 * nvhttp exposes them to paired clients under actions/automation.
 */
#pragma once

// standard includes
#include <optional>
#include <string>

// lib includes
#include <nlohmann/json.hpp>

namespace automation {
  struct screenshot_t {
    std::string png;
    int width = 0;  ///< Of the image, which is also the coordinate space input uses
    int height = 0;
    int display = 0;  ///< Index into the display list
    std::string display_name;
  };

  /**
   * @brief A still of a display, scaled to its logical size and then to fit max_dim.
   * @param display Index of the display.
   * @param max_dim Longest side of the image, 0 for no limit beyond the logical size.
   */
  std::optional<screenshot_t> screenshot(int display, int max_dim, std::string &error);

  /**
   * @brief Act on the mouse or keyboard.
   *
   * {"action": "move" | "click" | "down" | "up" | "drag" | "scroll" | "key" | "type",
   *  "display": n, "x": px, "y": px, "to_x": px, "to_y": px, "button": "left" | "right" | "middle",
   *  "count": n, "dx": notches, "dy": notches, "keys": "ctrl+shift+t", "text": "...",
   *  "max_dim": px}
   *
   * x and y are pixels of that display's screenshot taken with the same max_dim
   * (default 1568).
   */
  bool input(const nlohmann::json &request, std::string &error);

  /// The displays that can be chosen, with their sizes.
  nlohmann::json displays();
}  // namespace automation

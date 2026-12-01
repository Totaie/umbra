/**
 * @file src/platform/linux/kwin_desktops.h
 * @brief Plasma's virtual desktops, as somewhere a client can switch the stream to.
 */
#pragma once

// standard includes
#include <optional>
#include <string>
#include <vector>

namespace platf::kwin_desktops {
  struct desktops_t {
    std::vector<std::string> names;  ///< In KWin's order
    int current = 0;  ///< Index into names
  };

  /**
   * @brief The virtual desktops KWin has, or nothing when there is no KWin on the
   * session bus or only one desktop (then there is nothing to switch between).
   */
  std::optional<desktops_t> list();

  /**
   * @brief Make the desktop at this index (as list() reported it) the current one.
   *
   * KWin plays its own transition (the Slide effect, by default) exactly as it does
   * for a keyboard shortcut at the machine, and the capture never stops: the same
   * monitor is still being streamed, only what is on it changes.
   */
  bool activate(int index);
}  // namespace platf::kwin_desktops

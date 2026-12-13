/**
 * @file src/platform/linux/input/inputtino_mouse.cpp
 * @brief Definitions for inputtino mouse input handling.
 */
// lib includes
#include <boost/locale.hpp>
#include <inputtino/input.hpp>
#include <libevdev/libevdev.h>

// local includes
#include "inputtino_common.h"
#include "inputtino_mouse.h"
#include "src/config.h"
#include "src/logging.h"
#include "src/platform/common.h"
#include "src/utility.h"

using namespace std::literals;

namespace platf::mouse {

  /**
   * @brief Send the following button events to the absolute or the relative device.
   * @details Repeats the device's last position (or moves it by nothing), which selects it in
   * inputtino while the kernel drops the event as unchanged, so the pointer stays where it is.
   */
  static void select_device(input_raw_t *raw, bool absolute) {
    auto &state = raw->mouse_buttons;
    if (state.absolute == absolute) {
      return;
    }
    if (!absolute) {
      (*raw->mouse).move(0, 0);
    } else if (state.last_abs) {
      (*raw->mouse).move_abs(state.last_abs->x, state.last_abs->y, state.last_abs->width, state.last_abs->height);
    } else {
      return;
    }
    state.absolute = absolute;
  }

  void move(input_raw_t *raw, int deltaX, int deltaY) {
    if (raw->mouse) {
      (*raw->mouse).move(deltaX, deltaY);
      raw->mouse_buttons.absolute = false;
    }
  }

  void move_abs(input_raw_t *raw, const touch_port_t &touch_port, float x, float y) {
    if (raw->mouse) {
      (*raw->mouse).move_abs(x, y, touch_port.width, touch_port.height);
      raw->mouse_buttons.absolute = true;
      raw->mouse_buttons.last_abs = {x, y, touch_port.width, touch_port.height};
    }
  }

  void button(input_raw_t *raw, int button, bool release) {
    if (raw->mouse) {
      inputtino::Mouse::MOUSE_BUTTON btn_type;
      switch (button) {
        case BUTTON_LEFT:
          btn_type = inputtino::Mouse::LEFT;
          break;
        case BUTTON_MIDDLE:
          btn_type = inputtino::Mouse::MIDDLE;
          break;
        case BUTTON_RIGHT:
          btn_type = inputtino::Mouse::RIGHT;
          break;
        case BUTTON_X1:
          btn_type = inputtino::Mouse::SIDE;
          break;
        case BUTTON_X2:
          btn_type = inputtino::Mouse::EXTRA;
          break;
        default:
          BOOST_LOG(warning) << "Unknown mouse button: " << button;
          return;
      }
      // A held button stays with the device it was pressed on, even if the mouse mode changes meanwhile.
      auto &state = raw->mouse_buttons;
      const bool current = state.absolute;
      const bool device = state.pressed.try_emplace(button, current).first->second;
      select_device(raw, device);
      if (release) {
        (*raw->mouse).release(btn_type);
        state.pressed.erase(button);
      } else {
        (*raw->mouse).press(btn_type);
      }
      select_device(raw, current);
    }
  }

  void scroll(input_raw_t *raw, int high_res_distance) {
    if (raw->mouse) {
      (*raw->mouse).vertical_scroll(high_res_distance);
    }
  }

  void hscroll(input_raw_t *raw, int high_res_distance) {
    if (raw->mouse) {
      (*raw->mouse).horizontal_scroll(high_res_distance);
    }
  }

  util::point_t get_location(input_raw_t *raw) {
    if (raw->mouse) {
      // TODO: decide what to do after https://github.com/games-on-whales/inputtino/issues/6 is resolved.
      // TODO: auto x = (*raw->mouse).get_absolute_x();
      // TODO: auto y = (*raw->mouse).get_absolute_y();
      return {0, 0};
    }
    return {0, 0};
  }
}  // namespace platf::mouse

/**
 * @file src/platform/linux/kwin_desktops.cpp
 * @brief Plasma's virtual desktops over KWin's D-Bus interface.
 */
// header include
#include "kwin_desktops.h"

// standard includes
#include <algorithm>

// lib includes
#include <gio/gio.h>

// local includes
#include "src/logging.h"

using namespace std::literals;

namespace platf::kwin_desktops {
  namespace {
    constexpr const char *KWIN_SERVICE = "org.kde.KWin";
    constexpr const char *MANAGER_PATH = "/VirtualDesktopManager";
    constexpr const char *MANAGER_IFACE = "org.kde.KWin.VirtualDesktopManager";
    constexpr const char *PROPERTIES_IFACE = "org.freedesktop.DBus.Properties";
    // A stuck compositor shouldn't hold up a display listing or the input thread.
    constexpr int CALL_TIMEOUT_MS = 500;

    struct desktop_t {
      std::string id;
      std::string name;
    };

    GDBusConnection *session_bus() {
      // Cached: g_bus_get_sync hands back the same shared connection anyway, and
      // this is asked for on every display listing.
      static GDBusConnection *bus = g_bus_get_sync(G_BUS_TYPE_SESSION, nullptr, nullptr);
      return bus;
    }

    GVariant *get_property(const char *property) {
      auto *bus = session_bus();
      if (!bus) {
        return nullptr;
      }

      GError *error = nullptr;
      GVariant *reply = g_dbus_connection_call_sync(
        bus,
        KWIN_SERVICE,
        MANAGER_PATH,
        PROPERTIES_IFACE,
        "Get",
        g_variant_new("(ss)", MANAGER_IFACE, property),
        G_VARIANT_TYPE("(v)"),
        G_DBUS_CALL_FLAGS_NO_AUTO_START,
        CALL_TIMEOUT_MS,
        nullptr,
        &error
      );
      if (!reply) {
        // Not Plasma, or KWin isn't up yet: no desktops to offer, nothing to report.
        BOOST_LOG(verbose) << "[kwin] Virtual desktops unavailable: "sv << (error ? error->message : "no reply");
        g_clear_error(&error);
        return nullptr;
      }

      GVariant *value = nullptr;
      g_variant_get(reply, "(v)", &value);
      g_variant_unref(reply);
      return value;
    }

    std::optional<std::vector<desktop_t>> desktops(std::string &current_id) {
      GVariant *all = get_property("desktops");
      if (!all) {
        return std::nullopt;
      }

      std::vector<desktop_t> out;
      // a(uss): position, id, name. Sorted by position below rather than trusting
      // the order on the wire.
      std::vector<std::pair<guint32, desktop_t>> positioned;
      if (g_variant_is_of_type(all, G_VARIANT_TYPE("a(uss)"))) {
        GVariantIter iter;
        g_variant_iter_init(&iter, all);
        guint32 position;
        const gchar *id;
        const gchar *name;
        while (g_variant_iter_next(&iter, "(u&s&s)", &position, &id, &name)) {
          positioned.push_back({position, desktop_t {id, name}});
        }
      }
      g_variant_unref(all);

      std::sort(positioned.begin(), positioned.end(), [](const auto &a, const auto &b) {
        return a.first < b.first;
      });
      for (auto &entry : positioned) {
        out.push_back(std::move(entry.second));
      }

      GVariant *current = get_property("current");
      if (current) {
        if (g_variant_is_of_type(current, G_VARIANT_TYPE_STRING)) {
          current_id = g_variant_get_string(current, nullptr);
        }
        g_variant_unref(current);
      }

      return out;
    }
  }  // namespace

  std::optional<desktops_t> list() {
    std::string current_id;
    auto all = desktops(current_id);
    if (!all || all->size() < 2) {
      return std::nullopt;
    }

    desktops_t out;
    for (std::size_t i = 0; i < all->size(); ++i) {
      const auto &desktop = (*all)[i];
      out.names.push_back(desktop.name.empty() ? "Desktop " + std::to_string(i + 1) : desktop.name);
      if (desktop.id == current_id) {
        out.current = (int) i;
      }
    }
    return out;
  }

  bool activate(int index) {
    std::string current_id;
    auto all = desktops(current_id);
    if (!all || index < 0 || index >= (int) all->size()) {
      return false;
    }

    const auto &target = (*all)[index];
    if (target.id == current_id) {
      return true;
    }

    GError *error = nullptr;
    GVariant *reply = g_dbus_connection_call_sync(
      session_bus(),
      KWIN_SERVICE,
      MANAGER_PATH,
      PROPERTIES_IFACE,
      "Set",
      g_variant_new("(ssv)", MANAGER_IFACE, "current", g_variant_new_string(target.id.c_str())),
      nullptr,
      G_DBUS_CALL_FLAGS_NO_AUTO_START,
      CALL_TIMEOUT_MS,
      nullptr,
      &error
    );
    if (!reply) {
      BOOST_LOG(warning) << "[kwin] Couldn't switch to desktop '"sv << target.name << "': "sv << (error ? error->message : "no reply");
      g_clear_error(&error);
      return false;
    }
    g_variant_unref(reply);

    BOOST_LOG(info) << "[kwin] Switched to desktop '"sv << target.name << '\'';
    return true;
  }
}  // namespace platf::kwin_desktops

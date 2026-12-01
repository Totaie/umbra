/**
 * @file src/platform/macos/session_supervisor.h
 * @brief The macOS LaunchDaemon that keeps one host running in whichever session is on the screen.
 */
#pragma once

namespace platf::macos {
  /// The argument that starts the supervisor instead of the host.
  inline constexpr const char *supervisor_flag = "--macos-session-supervisor";

  /// The environment variable a supervised worker is started with, naming its session.
  inline constexpr const char *worker_session_env = "UMBRA_HOST_SESSION";

  /**
   * Runs the session supervisor until SIGTERM. Must run as root, from launchd.
   *
   * macOS draws each login session's screen, and takes its input, only for processes inside that
   * session. A daemon can do neither, so the supervisor starts the host itself inside whichever
   * session is on the console (the login window, or a user's desktop) and moves it whenever that
   * changes: at login, logout and fast user switching. The worker runs as root inside the session,
   * so pairing state stays in one root-only place whoever is logged in.
   */
  int run_session_supervisor(int argc, char *argv[]);
}  // namespace platf::macos

/**
 * @file src/platform/macos/session_supervisor.h
 * @brief The macOS LaunchDaemon that keeps one host running in whichever session is on the screen.
 */
#pragma once

namespace platf::macos {
  /// The argument that starts the supervisor instead of the host.
  inline constexpr const char *supervisor_flag = "--macos-session-supervisor";

  /// The argument that starts the login window's own supervisor: the LaunchAgent that macOS
  /// starts inside each login window session (LimitLoadToSessionType LoginWindow).
  inline constexpr const char *loginwindow_agent_flag = "--macos-loginwindow-agent";

  /// The argument that runs one input probe (see run_input_probe) instead of the host.
  inline constexpr const char *input_probe_flag = "--macos-input-probe";

  /**
   * Tries one way of making input events: argv[2] is the variant (0 to 3). The host runs each
   * in a child process before it makes any input events itself, because at the login window
   * on macOS 27 making an event hung the host for good, deep in SkyLight, before it was reachable.
   * Exits 0 when the variant made and posted an event.
   */
  int run_input_probe(int argc, char *argv[]);

  /// The environment variable a supervised worker is started with, naming its session.
  inline constexpr const char *worker_session_env = "UMBRA_HOST_SESSION";

  /**
   * Runs the session supervisor until SIGTERM. Must run as root, from launchd.
   *
   * macOS draws each login session's screen, and takes its input, only for processes inside that
   * session. A daemon can do neither, so the supervisor starts the host itself inside the user's
   * session on the console and moves it whenever that changes: at login, logout and fast user
   * switching. The login window is run_loginwindow_agent's. The worker runs as root inside the session,
   * so pairing state stays in one root-only place whoever is logged in.
   */
  int run_session_supervisor(int argc, char *argv[]);

  /**
   * Runs the login window's supervisor, from the LaunchAgent macOS starts in each login window
   * session. It keeps a host running there while that login window is on the console, started
   * directly so it shares the agent's session and with it the window server. A process the
   * daemon puts there with `launchctl bsexec` gets no window server session on macOS 27: it can
   * neither capture nor send input, and hangs setting up input.
   */
  int run_loginwindow_agent(int argc, char *argv[]);
}  // namespace platf::macos

/**
 * @file src/platform/macos/session_supervisor.mm
 * @brief The macOS LaunchDaemon that keeps one host running in whichever session is on the screen.
 *
 * launchd starts this as root at boot (see packaging/macos-host). It never captures or injects
 * anything itself. It watches the console (SCDynamicStore's console user key, and a two-second
 * check besides), and keeps exactly one worker, this same executable without the supervisor flag,
 * running inside the session on the console:
 *
 *  - on a user's desktop, through `launchctl asuser <uid>`;
 *  - at the login window, not at all: the same code runs there as a LaunchAgent macOS starts in
 *    the login window's session (run_loginwindow_agent), and starts the host directly. A worker
 *    put there with `launchctl bsexec` had no window server session on macOS 27, so it could
 *    neither capture nor send input and hung setting up input.
 *
 * Neither changes the worker's user, so it stays root and its pairing state stays in one
 * root-only place whoever is logged in. When the console changes hands (login, logout, fast user
 * switching) the old worker is stopped before the new one starts, so the ports are free; a client
 * that was streaming reconnects to the new session. Using the same executable for both keeps
 * macOS's privacy permissions (Screen Recording, Accessibility) to one entry: the supervisor is the
 * worker's responsible process.
 */
#include "session_supervisor.h"

// platform includes
#include <CoreFoundation/CoreFoundation.h>
#include <CoreGraphics/CoreGraphics.h>
#include <IOKit/pwr_mgt/IOPMLib.h>
#include <SystemConfiguration/SystemConfiguration.h>
#include <dispatch/dispatch.h>
#include <fcntl.h>
#include <libproc.h>
#include <mach-o/dyld.h>
#include <signal.h>
#include <spawn.h>
#include <sys/proc.h>
#include <sys/proc_info.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <sys/wait.h>
#include <unistd.h>

// standard includes
#include <algorithm>
#include <cerrno>
#include <chrono>
#include <climits>
#include <cstdarg>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <ctime>
#include <optional>
#include <string>
#include <vector>

extern char **environ;

namespace platf::macos {
  namespace {
    using clock = std::chrono::steady_clock;
    using namespace std::chrono_literals;

    constexpr const char *log_directory = "/Library/Logs/Umbra Host";
    constexpr const char *worker_output = "/Library/Logs/Umbra Host/host-output.log";

    /// How long the console must stay with one session before a worker starts there. Logging in
    /// changes the console user before the new desktop has finished starting.
    constexpr auto settle_time = 2s;

    /// How often the console is checked even without a notification.
    constexpr double check_interval_seconds = 2.0;

    /// A worker that lives at least this long is considered to have started properly.
    constexpr auto healthy_uptime = 30s;

    const char *g_log_role = "supervisor";

    void log(const char *format, ...) __attribute__((format(printf, 1, 2)));

    void log(const char *format, ...) {
      char stamp[32];
      std::time_t now = std::time(nullptr);
      std::tm local {};
      localtime_r(&now, &local);
      std::strftime(stamp, sizeof stamp, "%Y-%m-%d %H:%M:%S", &local);

      std::fprintf(stderr, "[%s] %s: ", stamp, g_log_role);
      va_list args;
      va_start(args, format);
      std::vfprintf(stderr, format, args);
      va_end(args);
      std::fputc('\n', stderr);
      std::fflush(stderr);
    }

    /// A login session that can be on the console.
    struct session_t {
      bool login_window = true;
      uid_t uid = 0;
      std::string user;

      bool operator==(const session_t &other) const {
        return login_window == other.login_window && uid == other.uid;
      }

      std::string describe() const {
        return login_window ? std::string {"the login window"} : "the desktop of " + user + " (uid " + std::to_string(uid) + ")";
      }

      std::string env_value() const {
        return login_window ? std::string {"loginwindow"} : "user:" + user;
      }
    };

    /// The session on the console now. Nobody logged in, or the login window shown during fast
    /// user switching, is the login window.
    session_t console_session() {
      session_t session;
      uid_t uid = 0;
      gid_t gid = 0;
      CFStringRef name = SCDynamicStoreCopyConsoleUser(nullptr, &uid, &gid);
      if (name == nullptr) {
        return session;
      }

      char buffer[256] = {};
      CFStringGetCString(name, buffer, sizeof buffer, kCFStringEncodingUTF8);
      CFRelease(name);

      std::string user {buffer};
      if (user.empty() || user == "loginwindow" || uid == 0) {
        return session;
      }

      session.login_window = false;
      session.uid = uid;
      session.user = std::move(user);
      return session;
    }

    std::vector<pid_t> all_pids() {
      int count = proc_listallpids(nullptr, 0);
      if (count <= 0) {
        return {};
      }
      std::vector<pid_t> pids(static_cast<size_t>(count) + 64);
      count = proc_listallpids(pids.data(), static_cast<int>(pids.size() * sizeof(pid_t)));
      pids.resize(static_cast<size_t>(std::max(count, 0)));
      return pids;
    }

    /// The newest loginwindow process running as this user. Each login session has its own, and the
    /// one showing the login window runs as root.
    std::optional<pid_t> loginwindow_for(uid_t uid) {
      std::optional<pid_t> best;
      std::uint64_t best_start = 0;
      for (pid_t pid : all_pids()) {
        proc_bsdinfo info {};
        if (proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, sizeof info) != static_cast<int>(sizeof info)) {
          continue;
        }
        if (std::strncmp(info.pbi_comm, "loginwindow", sizeof info.pbi_comm) != 0 || info.pbi_uid != uid) {
          continue;
        }
        std::uint64_t start = info.pbi_start_tvsec * 1000000ull + info.pbi_start_tvusec;
        if (!best || start > best_start) {
          best = pid;
          best_start = start;
        }
      }
      return best;
    }

    std::string executable_path() {
      std::uint32_t size = 0;
      _NSGetExecutablePath(nullptr, &size);
      std::string raw(size, '\0');
      if (_NSGetExecutablePath(raw.data(), &size) != 0) {
        return {};
      }
      char resolved[PATH_MAX] = {};
      if (realpath(raw.c_str(), resolved) == nullptr) {
        return std::string {raw.c_str()};
      }
      return resolved;
    }

    bool process_alive(pid_t pid) {
      return pid > 0 && (kill(pid, 0) == 0 || errno == EPERM);
    }

    /// Whether a process was started with this argument (read through KERN_PROCARGS2; root can
    /// read any process's).
    bool has_argument(pid_t pid, const char *wanted) {
      int mib[3] = {CTL_KERN, KERN_PROCARGS2, pid};
      size_t size = 0;
      if (sysctl(mib, 3, nullptr, &size, nullptr, 0) != 0 || size < sizeof(int)) {
        return false;
      }
      std::vector<char> buffer(size);
      if (sysctl(mib, 3, buffer.data(), &size, nullptr, 0) != 0 || size < sizeof(int)) {
        return false;
      }
      int argc = 0;
      std::memcpy(&argc, buffer.data(), sizeof argc);
      const char *p = buffer.data() + sizeof argc;
      const char *end = buffer.data() + size;
      // The executable path, then padding, then argc arguments.
      p += strnlen(p, end - p);
      while (p < end && *p == '\0') {
        ++p;
      }
      for (int i = 0; i < argc && p < end; ++i) {
        const auto length = strnlen(p, end - p);
        if (std::strncmp(p, wanted, length) == 0 && wanted[length] == '\0') {
          return true;
        }
        p += length + 1;
      }
      return false;
    }

    /// The login window's agent, or the host it started: the daemon leaves both alone.
    bool belongs_to_loginwindow_agent(pid_t pid) {
      if (has_argument(pid, loginwindow_agent_flag)) {
        return true;
      }
      proc_bsdinfo info {};
      return proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, sizeof info) == static_cast<int>(sizeof info) &&
             info.pbi_ppid > 1 && has_argument(static_cast<pid_t>(info.pbi_ppid), loginwindow_agent_flag);
    }

    /// Whether the session this process is in is the one on the console.
    bool own_session_on_console() {
      CFDictionaryRef session = CGSessionCopyCurrentDictionary();
      if (session == nullptr) {
        return false;
      }
      auto value = (CFBooleanRef) CFDictionaryGetValue(session, kCGSessionOnConsoleKey);
      const bool on_console = value != nullptr && CFBooleanGetValue(value);
      CFRelease(session);
      return on_console;
    }

    /// Ends every other process running this executable: a worker left behind by a supervisor that
    /// crashed, or a copy someone started by hand. Either would hold the host's ports. The login
    /// window agent's own processes aren't strays.
    void stop_strays(const std::string &exe) {
      std::vector<pid_t> strays;
      for (pid_t pid : all_pids()) {
        if (pid == getpid() || pid <= 1 || belongs_to_loginwindow_agent(pid)) {
          continue;
        }
        char path[PROC_PIDPATHINFO_MAXSIZE] = {};
        if (proc_pidpath(pid, path, sizeof path) <= 0) {
          continue;
        }
        char resolved[PATH_MAX] = {};
        const char *compare = realpath(path, resolved) ? resolved : path;
        if (exe == compare) {
          strays.push_back(pid);
        }
      }
      if (strays.empty()) {
        return;
      }

      for (pid_t pid : strays) {
        log("stopping a stray host process %d", pid);
        kill(pid, SIGTERM);
      }
      auto deadline = clock::now() + 5s;
      while (clock::now() < deadline &&
             std::any_of(strays.begin(), strays.end(), process_alive)) {
        usleep(100 * 1000);
        while (waitpid(-1, nullptr, WNOHANG) > 0) {}
      }
      for (pid_t pid : strays) {
        if (process_alive(pid)) {
          log("stray host process %d did not stop; killing it", pid);
          kill(pid, SIGKILL);
        }
      }
      while (waitpid(-1, nullptr, WNOHANG) > 0) {}
    }

    struct supervisor_t {
      std::string exe;
      std::vector<std::string> worker_args;
      /// The LaunchAgent in a login window session, rather than the LaunchDaemon: it runs the host
      /// only while the login window is on the console, and starts it directly, in its own session.
      bool loginwindow_agent = false;
      /// Join a user's session the way the login window's is joined (bsexec on its loginwindow)
      /// instead of with launchctl asuser.
      bool user_spawn_bsexec = false;

      pid_t worker = -1;
      session_t worker_session;
      clock::time_point worker_started;
      int quick_failures = 0;
      clock::time_point next_attempt;

      bool have_console = false;
      session_t console;
      clock::time_point console_since;

      IOPMAssertionID sleep_assertion = kIOPMNullAssertionID;
      bool stopping = false;
      std::string last_note;

      /// Logs a waiting message once, not every two seconds while it stays true.
      void log_once(const std::string &note) {
        if (note != last_note) {
          log("%s", note.c_str());
          last_note = note;
        }
      }

      std::vector<std::string> worker_environment(const session_t &session) const {
        std::vector<std::string> env;
        const std::string prefix = std::string {worker_session_env} + "=";
        for (char **entry = environ; entry && *entry; ++entry) {
          if (std::strncmp(*entry, prefix.c_str(), prefix.size()) != 0) {
            env.emplace_back(*entry);
          }
        }
        env.push_back(prefix + session.env_value());
        return env;
      }

      /// Starts a worker in this session. False if the session isn't ready for one yet.
      bool spawn(const session_t &session) {
        std::vector<std::string> args;
        if (loginwindow_agent) {
          args = {exe};
        } else if (session.login_window) {
          log_once("the login window is on the console; its LaunchAgent runs the host there");
          return false;
        } else if (user_spawn_bsexec) {
          // bsexec joins the session of a process in it: that session's loginwindow, which runs as
          // root at the login window and as the user on their desktop.
          auto loginwindow = loginwindow_for(session.uid);
          if (!loginwindow) {
            log_once("no loginwindow process for " + session.describe() + " yet; waiting");
            return false;
          }
          args = {"/bin/launchctl", "bsexec", std::to_string(*loginwindow), exe};
        } else {
          args = {"/bin/launchctl", "asuser", std::to_string(session.uid), exe};
        }
        args.insert(args.end(), worker_args.begin(), worker_args.end());

        auto env = worker_environment(session);

        std::vector<char *> argv;
        for (auto &arg : args) {
          argv.push_back(arg.data());
        }
        argv.push_back(nullptr);
        std::vector<char *> envp;
        for (auto &entry : env) {
          envp.push_back(entry.data());
        }
        envp.push_back(nullptr);

        posix_spawn_file_actions_t actions;
        posix_spawn_file_actions_init(&actions);
        posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0);
        posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, worker_output, O_WRONLY | O_CREAT | O_APPEND, 0640);
        posix_spawn_file_actions_adddup2(&actions, STDOUT_FILENO, STDERR_FILENO);

        posix_spawnattr_t attributes;
        posix_spawnattr_init(&attributes);
        // Its own process group, so stopping it reaches launchctl and the host alike, and the
        // signal handling this process set up doesn't leak into it.
        sigset_t none, all;
        sigemptyset(&none);
        sigfillset(&all);
        posix_spawnattr_setsigmask(&attributes, &none);
        posix_spawnattr_setsigdefault(&attributes, &all);
        posix_spawnattr_setpgroup(&attributes, 0);
        posix_spawnattr_setflags(&attributes, POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF);

        pid_t pid = -1;
        int rc = posix_spawn(&pid, argv[0], &actions, &attributes, argv.data(), envp.data());
        posix_spawn_file_actions_destroy(&actions);
        posix_spawnattr_destroy(&attributes);

        if (rc != 0) {
          log("couldn't start the host in %s: %s", session.describe().c_str(), std::strerror(rc));
          return false;
        }

        last_note.clear();
        worker = pid;
        worker_session = session;
        worker_started = clock::now();
        log("started the host in %s (pid %d, via %s)", session.describe().c_str(), pid, loginwindow_agent ? "the login window's agent" : args[1].c_str());
        return true;
      }

      /// Whether anything is left in the worker's process group. launchctl may exec the host in
      /// place or start it as a child, so the group, not the pid, is the worker.
      bool group_alive() const {
        if (worker <= 0) {
          return false;
        }
        for (pid_t pid : all_pids()) {
          proc_bsdinfo info {};
          if (proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, sizeof info) == static_cast<int>(sizeof info) &&
              static_cast<pid_t>(info.pbi_pgid) == worker && !(info.pbi_status == SZOMB)) {
            return true;
          }
        }
        return false;
      }

      /// Collects exited children, and notes a worker whose group has gone. True if it had.
      bool reap() {
        int status = 0;
        pid_t rc;
        while ((rc = waitpid(-1, &status, WNOHANG)) > 0) {
          if (rc == worker) {
            if (WIFSIGNALED(status)) {
              log("process %d of the host was ended by signal %d", rc, WTERMSIG(status));
            } else {
              log("process %d of the host exited with status %d", rc, WEXITSTATUS(status));
            }
          }
        }
        if (worker <= 0 || group_alive()) {
          return false;
        }

        auto uptime = clock::now() - worker_started;
        log("the host in %s has stopped after %lld s", worker_session.describe().c_str(),
            static_cast<long long>(std::chrono::duration_cast<std::chrono::seconds>(uptime).count()));
        worker = -1;

        if (uptime < healthy_uptime) {
          ++quick_failures;
        } else {
          quick_failures = 0;
        }
        auto backoff = std::chrono::seconds {1 << std::min(quick_failures, 6)};
        next_attempt = clock::now() + backoff;
        if (quick_failures > 0) {
          log("starting it again in %lld s", static_cast<long long>(backoff.count()));
        }
        return true;
      }

      void stop_worker(const char *why) {
        if (worker <= 0) {
          return;
        }
        log("stopping the host (process group %d): %s", worker, why);
        killpg(worker, SIGTERM);
        auto deadline = clock::now() + 10s;
        while (clock::now() < deadline) {
          while (waitpid(-1, nullptr, WNOHANG) > 0) {}
          if (!group_alive()) {
            break;
          }
          usleep(100 * 1000);
        }
        if (group_alive()) {
          log("the host didn't stop within 10 s; killing it");
          killpg(worker, SIGKILL);
          usleep(200 * 1000);
          while (waitpid(-1, nullptr, WNOHANG) > 0) {}
        }
        worker = -1;
        if (!loginwindow_agent) {
          stop_strays(exe);
        }
      }

      void reconcile() {
        if (stopping) {
          return;
        }
        reap();

        auto now = clock::now();
        auto current = console_session();
        if (!have_console || !(current == console)) {
          log("on the console: %s", current.describe().c_str());
          console = current;
          console_since = now;
          have_console = true;
        }

        // The daemon serves users' desktops; the login window's agent, the login window, and only
        // its own: an earlier login window session can outlive fast user switching.
        const bool ours = loginwindow_agent ? console.login_window && own_session_on_console() : !console.login_window;
        if (worker > 0 && !(worker_session == console && ours)) {
          stop_worker(("the console moved to " + console.describe()).c_str());
          quick_failures = 0;
          next_attempt = now;
        }

        if (ours && worker <= 0 && now >= next_attempt && now - console_since >= settle_time) {
          if (!spawn(console)) {
            next_attempt = now + 2s;
          }
        }
      }

      void hold_awake(bool allow_sleep) {
        if (allow_sleep) {
          log("letting the Mac sleep when idle (--allow-sleep)");
          return;
        }
        IOReturn rc = IOPMAssertionCreateWithName(
          kIOPMAssertPreventUserIdleSystemSleep,
          kIOPMAssertionLevelOn,
          CFSTR("Umbra Host is waiting for remote connections"),
          &sleep_assertion
        );
        if (rc != kIOReturnSuccess) {
          log("couldn't keep the Mac from sleeping (IOReturn 0x%x)", rc);
        }
      }

      void release_awake() {
        if (sleep_assertion != kIOPMNullAssertionID) {
          IOPMAssertionRelease(sleep_assertion);
          sleep_assertion = kIOPMNullAssertionID;
        }
      }
    };

    supervisor_t *g_supervisor = nullptr;

    void console_changed(SCDynamicStoreRef, CFArrayRef, void *) {
      if (g_supervisor) {
        g_supervisor->reconcile();
      }
    }

    void timer_fired(CFRunLoopTimerRef, void *) {
      if (g_supervisor) {
        g_supervisor->reconcile();
      }
    }
  }  // namespace

  namespace {
    int run_supervisor(int argc, char *argv[], bool loginwindow_agent);
  }

  int run_session_supervisor(int argc, char *argv[]) {
    return run_supervisor(argc, argv, false);
  }

  int run_loginwindow_agent(int argc, char *argv[]) {
    return run_supervisor(argc, argv, true);
  }

  namespace {
  int run_supervisor(int argc, char *argv[], bool loginwindow_agent) {
    if (geteuid() != 0) {
      std::fprintf(stderr, "The session supervisor runs as root, from launchd (see packaging/macos-host).\n");
      return 1;
    }
    if (loginwindow_agent) {
      g_log_role = "login window agent";
    }

    mkdir(log_directory, 0755);
    umask(022);

    supervisor_t supervisor;
    supervisor.loginwindow_agent = loginwindow_agent;
    supervisor.exe = executable_path();
    if (supervisor.exe.empty()) {
      log("couldn't find this executable's path");
      return 1;
    }

    bool allow_sleep = false;
    for (int i = 1; i < argc; ++i) {
      std::string arg {argv[i]};
      if (arg == supervisor_flag || arg == loginwindow_agent_flag) {
        continue;
      }
      if (arg == "--allow-sleep") {
        allow_sleep = true;
        continue;
      }
      if (arg == "--user-session-via-bsexec") {
        supervisor.user_spawn_bsexec = true;
        continue;
      }
      // Anything else goes to the host, e.g. a config file path.
      supervisor.worker_args.push_back(std::move(arg));
    }

    log("starting (%s)", supervisor.exe.c_str());
    g_supervisor = &supervisor;
    if (!loginwindow_agent) {
      // The daemon keeps the Mac awake and clears up; the agent only lives while a login window does.
      supervisor.hold_awake(allow_sleep);
      stop_strays(supervisor.exe);
    }

    // Signals arrive as run loop events, so stopping never races a reconcile. Blocks copy what
    // they capture, so they hold a pointer to the supervisor rather than a const copy of it.
    supervisor_t *const sup = &supervisor;
    std::vector<dispatch_source_t> signal_sources;
    for (int sig : {SIGTERM, SIGINT, SIGHUP}) {
      signal(sig, SIG_IGN);
      auto source = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, sig, 0, dispatch_get_main_queue());
      dispatch_source_set_event_handler(source, ^{
        log("asked to stop (signal %d)", sig);
        sup->stopping = true;
        sup->stop_worker("the supervisor is stopping");
        sup->release_awake();
        std::exit(0);
      });
      dispatch_resume(source);
      signal_sources.push_back(source);
    }
    {
      auto source = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGCHLD, 0, dispatch_get_main_queue());
      dispatch_source_set_event_handler(source, ^{
        sup->reconcile();
      });
      dispatch_resume(source);
      signal_sources.push_back(source);
    }

    SCDynamicStoreContext context {};
    SCDynamicStoreRef store = SCDynamicStoreCreate(nullptr, CFSTR("Umbra Host supervisor"), console_changed, &context);
    if (store) {
      CFStringRef key = SCDynamicStoreKeyCreateConsoleUser(nullptr);
      CFArrayRef keys = CFArrayCreate(nullptr, (const void **) &key, 1, &kCFTypeArrayCallBacks);
      SCDynamicStoreSetNotificationKeys(store, keys, nullptr);
      CFRelease(keys);
      CFRelease(key);
      CFRunLoopSourceRef source = SCDynamicStoreCreateRunLoopSource(nullptr, store, 0);
      CFRunLoopAddSource(CFRunLoopGetMain(), source, kCFRunLoopDefaultMode);
      CFRelease(source);
    } else {
      log("couldn't watch the console user; checking every %.0f s instead", check_interval_seconds);
    }

    CFRunLoopTimerRef timer = CFRunLoopTimerCreate(nullptr, CFAbsoluteTimeGetCurrent(), check_interval_seconds, 0, 0, timer_fired, nullptr);
    CFRunLoopAddTimer(CFRunLoopGetMain(), timer, kCFRunLoopDefaultMode);

    CFRunLoopRun();
    return 0;
  }
  }  // namespace
}  // namespace platf::macos

#!/usr/bin/env bash
# linux-host-update.sh [check|update|auto|status] - keep Umbra Host on Linux current.
#
# Umbra Host on Linux runs as a user service (umbra-host.service) from
# ~/.local/opt/umbra-host, built from this checkout. It needs no root: it captures
# through KWin's own screencast, so neither CAP_SYS_ADMIN nor a package manager is
# involved, and that is what lets it update itself without anyone typing a password.
#
#   check    is there anything to do? (git fetch, no build) One line of JSON,
#            {"list": [...]}, the shape omni-updates reads
#   update   pull the branch (fast-forward only), build, install, and restart the host
#            if nobody is streaming from it; otherwise the restart waits for auto
#   auto     what the timer runs: update, quietly, and finish a restart left waiting
#   health   what umbra-host-health.timer runs: restart a host that is up but broken
#   status   the installed build and whether the running host is that build
#
# A new build has to prove itself: after the restart onto it, the host must answer and
# have a working encoder within a minute, or the previous build is put back and that
# commit is skipped until another one lands.
#
# Each build is installed into a directory of its own under
# ~/.local/opt/umbra-host-builds and ~/.local/opt/umbra-host is a symlink to the
# current one, switched in one rename. The running host's files are never written
# over, so a build can be installed mid-stream and only a restart picks it up.
set -u

SRC=${UMBRA_SRC:-$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)}
# Next to the checkout, so two checkouts never share (and fight over) one build.
BUILD=${UMBRA_HOST_BUILD:-$SRC-host-build}
PREFIX=$HOME/.local/opt/umbra-host
BUILDS=$HOME/.local/opt/umbra-host-builds
STATE=$HOME/.local/state/umbra-host
LOG=$HOME/.cache/umbra-host-build.log
UNIT=umbra-host.service
KEEP=3
mkdir -p "$STATE" "$BUILDS" "$(dirname "$LOG")"

say() { [ "${QUIET:-0}" = 1 ] || echo "$@"; }

head_commit() { git -C "$SRC" rev-parse HEAD 2>/dev/null; }
installed_commit() { cat "$STATE/commit" 2>/dev/null; }
behind() { git -C "$SRC" rev-list --count 'HEAD..@{u}' 2>/dev/null || echo 0; }
version() { tr -d '[:space:]' < "$SRC/app/version.txt"; }

# The build the service is running right now, as the directory it was started from.
running_build() {
  local pid exe started switched
  pid=$(systemctl --user show -p MainPID --value "$UNIT" 2>/dev/null)
  [ -n "$pid" ] && [ "$pid" != 0 ] || return 1
  exe=$(readlink -f "/proc/$pid/exe" 2>/dev/null)
  if [ -n "$exe" ]; then
    echo "${exe%/bin/*}"
    return 0
  fi
  # The host has file capabilities, which makes it undumpable, and its /proc/<pid>/exe
  # can't be read. Started after the symlink last switched, it runs the current build;
  # before, the one the switch replaced.
  started=$(date -d "$(systemctl --user show -p ExecMainStartTimestamp --value "$UNIT")" +%s 2>/dev/null) || return 1
  switched=$(stat -c %Y "$PREFIX" 2>/dev/null) || return 1
  if [ "$started" -ge "$switched" ]; then
    readlink -f "$PREFIX"
  else
    cat "$STATE/previous-build" 2>/dev/null || echo "(an earlier build)"
  fi
}

# Nobody streaming: the host opens the stream's UDP ports for a session and closes them after.
# Not from /serverinfo: over plain HTTP it says SUNSHINE_SERVER_FREE even mid-stream, and an
# update once restarted the host under someone because of it.
#
# Who holds the ports can't be asked: the host has file capabilities, so the kernel hides its
# sockets' owner from ss, and a check for its PID found nobody streaming every time. Open is
# enough: a stray child holding them is the health check's to fix.
host_idle() {
  ! ss -uanH 2>/dev/null | grep -qE ':(47998|47999|48000)[[:space:]]'
}

serverinfo() { curl -s -m 3 http://127.0.0.1:47989/serverinfo 2>/dev/null; }

# Is there a desktop for the host to capture? The same test the unit waits on.
desktop_up() {
  local env wd
  env=$(systemctl --user show-environment 2>/dev/null)
  wd=$(sed -n 's/^WAYLAND_DISPLAY=//p' <<<"$env")
  if [ -n "$wd" ]; then
    [ -S "${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/$wd" ] || return 1
  else
    grep -q '^DISPLAY=' <<<"$env" || return 1
  fi
  case "$(sed -n 's/^XDG_CURRENT_DESKTOP=//p' <<<"$env")" in
    *KDE*) busctl --user status org.kde.KWin >/dev/null 2>&1 ;;
  esac
}

# What is wrong with the running host, if anything; nothing printed means healthy.
# Each problem here once left the host refusing every connection until restarted.
problems() {
  local info
  systemctl --user is-active --quiet "$UNIT" || return 0   # stopped or still waiting for the desktop
  info=$(serverinfo) || { echo "not answering"; return; }
  grep -q '<state>' <<<"$info" || { echo "not answering"; return; }
  if desktop_up && grep -q '<MaxLumaPixelsHEVC>0<' <<<"$info" &&
     journalctl --user -u "$UNIT" --since "-5min" -o cat 2>/dev/null | grep -q 'Unable to find display or encoder'; then
    echo "no working capture or encoder although the desktop is up"
  fi
  # The stream's ports, held by a process other than the host: a child that inherited them
  # (wl-copy did), and no new session can bind them ("Couldn't bind Control server").
  # Whether anyone is streaming can't be read from /serverinfo: over plain HTTP it always
  # says SUNSHINE_SERVER_FREE, which once had this check restart the host mid-stream.
  local main holders
  main=$(systemctl --user show -p MainPID --value "$UNIT")
  holders=$(ss -uanpH 2>/dev/null | grep -E ':(47998|47999|48000)[[:space:]]' | grep -oE 'pid=[0-9]+' | sort -u)
  if [ -n "$holders" ] && [ -n "$main" ] && [ "$main" != 0 ] && grep -qv "^pid=$main\$" <<<"$holders"; then
    echo "stream ports held by another process ($(tr '\n' ' ' <<<"$holders"))"
  fi
}

# Wait for a freshly started host to come up healthy: answering, and, when there is a
# desktop to capture, not failing to find a display or encoder. ($1: when it was started,
# for the journal.) A GPU without HEVC reports none either, so the host's own error is
# what counts, not the missing codec.
came_up_healthy() {
  local since=$1 i info answered=0
  for i in $(seq 1 30); do
    sleep 2
    systemctl --user is-active --quiet "$UNIT" || continue
    info=$(serverinfo) || continue
    grep -q '<state>' <<<"$info" || continue
    answered=1
    desktop_up || return 0
    grep -q '<MaxLumaPixelsHEVC>0<' <<<"$info" || return 0
    if [ "$i" -ge 10 ] && journalctl --user -u "$UNIT" --since "$since" -o cat 2>/dev/null | grep -q 'Unable to find display or encoder'; then
      return 1
    fi
  done
  [ "$answered" = 1 ]
}

health() {
  local found strikes last now
  found=$(problems)
  if [ -z "$found" ]; then
    rm -f "$STATE/health-strikes"
    return 0
  fi
  # Twice in a row (the timer runs every two minutes), so a session that is just starting
  # or ending, or a host mid-restart, is never taken for a broken one.
  strikes=$(( $(cat "$STATE/health-strikes" 2>/dev/null || echo 0) + 1 ))
  echo "$strikes" > "$STATE/health-strikes"
  [ "$strikes" -ge 2 ] || return 0
  # At most one repair every ten minutes: if restarting doesn't fix it, a loop won't.
  now=$(date +%s); last=$(cat "$STATE/health-restarted" 2>/dev/null || echo 0)
  [ $((now - last)) -ge 600 ] || return 0
  echo "Umbra Host is unhealthy ($found); restarting it." >&2
  echo "$now" > "$STATE/health-restarted"
  rm -f "$STATE/health-strikes"
  systemctl --user restart "$UNIT"
}

reasons() {
  local n; n=$(behind)
  [ "${n:-0}" -gt 0 ] && echo "$n new commit$([ "$n" = 1 ] || echo s)"
  [ "$(installed_commit)" != "$(head_commit)" ] && echo "installed build is older than the checkout"
  local running current
  running=$(running_build) && current=$(readlink -f "$PREFIX") && [ "$running" != "$current" ] && echo "restart pending"
}

check() {
  timeout 30 git -C "$SRC" fetch --quiet 2>/dev/null
  local list
  list=$(reasons | paste -sd';' | sed 's/;/; /g')
  [ -n "$list" ] && list="umbra-host $(version) ($list)"
  LIST=$list python3 -c 'import json, os
l = os.environ.get("LIST", "")
print(json.dumps({"list": [l] if l else []}))'
}

# glad's generator wants jinja2, which Arch's system Python doesn't have and won't let
# pip install into. A venv of our own, made the first time it's needed.
PYVENV=$HOME/.local/share/umbra-host-pyvenv
python_for_build() {
  if [ ! -x "$PYVENV/bin/python" ] || ! "$PYVENV/bin/python" -c 'import jinja2' 2>/dev/null; then
    python3 -m venv "$PYVENV" >>"$LOG" 2>&1 && "$PYVENV/bin/pip" -q install jinja2 setuptools >>"$LOG" 2>&1 || return 1
  fi
  echo "$PYVENV/bin/python"
}

configure() {
  # Version and commit go in through the environment; host/cmake/prep/build_version.cmake
  # reads them, and without them the host calls itself 0.0.0.
  local env=(BRANCH="$(git -C "$SRC" rev-parse --abbrev-ref HEAD)" BUILD_VERSION="$(version)"
             COMMIT="$(head_commit)" CLONE_URL="https://github.com/Totaie/umbra.git")
  if [ -f "$BUILD/CMakeCache.txt" ]; then
    env "${env[@]}" cmake -S "$SRC/host" -B "$BUILD" >>"$LOG" 2>&1
  else
    env "${env[@]}" cmake -S "$SRC/host" -B "$BUILD" -G Ninja \
      -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX="$PREFIX" -DGLAD_SKIP_PIP_INSTALL=ON -DPython_EXECUTABLE="$(python_for_build)" \
      -DBUILD_DOCS=OFF -DBUILD_TESTS=OFF -DSUNSHINE_ENABLE_CUDA=OFF -DSUNSHINE_ENABLE_WEBRTC=OFF \
      -DSUNSHINE_ENABLE_KWIN=ON -DSUNSHINE_ENABLE_PORTAL=ON -DSUNSHINE_ENABLE_VULKAN=ON \
      -DSUNSHINE_SYSTEM_VULKAN_HEADERS=ON -DSUNSHINE_ASSETS_DIR=share/sunshine \
      -DSUNSHINE_EXECUTABLE_PATH="$PREFIX/bin/sunshine" \
      -DSUNSHINE_REPO_OWNER=Totaie -DSUNSHINE_REPO_NAME=umbra \
      -DSUNSHINE_PUBLISHER_NAME="Umbra Project" >>"$LOG" 2>&1
  fi
}

# One-time: a host installed straight into ~/.local/opt/umbra-host becomes the first build.
migrate() {
  if [ -d "$PREFIX" ] && [ ! -L "$PREFIX" ]; then
    mv "$PREFIX" "$BUILDS/manual-$(date +%Y%m%d%H%M%S)" && ln -s "$(ls -td "$BUILDS"/manual-* | head -1)" "$PREFIX"
  fi
}

install_build() {
  local commit dest stage
  commit=$(head_commit)
  dest="$BUILDS/$(version)-${commit:0:10}"
  stage=$(mktemp -d "$BUILDS/.stage-XXXXXX")
  if ! DESTDIR="$stage" cmake --install "$BUILD" >>"$LOG" 2>&1; then
    rm -rf "$stage"; return 1
  fi
  rm -rf "$dest"
  mv "$stage$PREFIX" "$dest" && rm -rf "$stage"
  migrate
  ln -sfn "$dest" "$PREFIX.new" && mv -T "$PREFIX.new" "$PREFIX"
  echo "$commit" > "$STATE/commit"
}

prune() {
  local keep_running keep_current
  keep_running=$(running_build 2>/dev/null)
  keep_current=$(readlink -f "$PREFIX")
  ls -td "$BUILDS"/*/ 2>/dev/null | sed 's|/$||' | tail -n +$((KEEP + 1)) | while read -r old; do
    [ "$old" = "$keep_running" ] || [ "$old" = "$keep_current" ] || rm -rf "$old"
  done
}

restart_if_idle() {
  local running current
  current=$(readlink -f "$PREFIX")
  running=$(running_build) || { systemctl --user start "$UNIT"; return 0; }
  [ "$running" = "$current" ] && return 0
  if host_idle; then
    say "Restarting Umbra Host on the new build."
    local started
    started=$(date '+%Y-%m-%d %H:%M:%S')
    systemctl --user restart "$UNIT"
    if ! came_up_healthy "$started"; then
      local previous
      previous=$(cat "$STATE/previous-build" 2>/dev/null)
      head_commit > "$STATE/bad-commit"
      journalctl --user -u "$UNIT" --since "$started" -o cat 2>/dev/null | grep -E 'Error|Fatal' | tail -5 >&2
      if [ -z "$previous" ] || [ ! -x "$previous/bin/sunshine" ] || [ "$previous" = "$current" ]; then
        say "The new build didn't come up working, and there is no earlier build to go back to."
        return 1
      fi
      say "The new build didn't come up working; going back to $(basename "$previous")."
      ln -sfn "$previous" "$PREFIX.new" && mv -T "$PREFIX.new" "$PREFIX"
      cat "$STATE/running-commit" 2>/dev/null > "$STATE/commit"
      systemctl --user restart "$UNIT"
      return 1
    fi
    head_commit > "$STATE/running-commit"
  else
    say "Someone is streaming from this host; it restarts on the new build once they are done."
    return 2
  fi
}

update() {
  timeout 60 git -C "$SRC" fetch --quiet || say "Could not reach GitHub; using the checkout as it is."
  if [ "$(behind)" -gt 0 ]; then
    if ! git -C "$SRC" merge --ff-only --quiet '@{u}' 2>/dev/null; then
      say "The checkout in $SRC has its own changes or commits, so it was not updated; building it as it is."
    fi
  fi

  if [ "$(cat "$STATE/bad-commit" 2>/dev/null)" = "$(head_commit)" ]; then
    say "$(git -C "$SRC" rev-parse --short HEAD) didn't work when it was last installed; waiting for a newer commit."
  elif [ "$(installed_commit)" != "$(head_commit)" ]; then
    say "Building Umbra Host $(version) ($(git -C "$SRC" rev-parse --short HEAD))..."
    : > "$LOG"
    # One compile job per ~2.5 GB of free memory: at a job per core, the bigger files
    # ran the compiler out of memory and the build was killed.
    local jobs
    jobs=$(awk '/MemAvailable/ {j = int($2 / 2600000); print (j < 1 ? 1 : j)}' /proc/meminfo)
    [ "$jobs" -gt "$(nproc)" ] && jobs=$(nproc)
    if ! configure || ! ninja -C "$BUILD" -j "$jobs" >>"$LOG" 2>&1; then
      say "The build failed; the host that is installed keeps running. Log: $LOG"
      grep -m5 -E 'error|FAILED' "$LOG" >&2
      return 1
    fi
    readlink -f "$PREFIX" > "$STATE/previous-build"
    install_build || { say "Installing the build failed. Log: $LOG"; return 1; }
    prune
  fi

  restart_if_idle
  local rc=$?
  [ $rc = 0 ] && say "Umbra Host $(version) ($(git -C "$SRC" rev-parse --short HEAD)) is installed and running."
  return $rc
}

status() {
  echo "installed: $(readlink -f "$PREFIX") ($(installed_commit | cut -c1-10))"
  echo "running:   $(running_build || echo 'not running')"
}

case "${1:-status}" in
  check)  check ;;
  update) update ;;
  auto)   QUIET=1 update; exit 0 ;;   # a busy host isn't a failure; the next run restarts it
  health) health ;;
  status) status ;;
  *)      sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'; exit 2 ;;
esac

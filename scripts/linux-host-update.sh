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
#   status   the installed build and whether the running host is that build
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
  local pid
  pid=$(systemctl --user show -p MainPID --value "$UNIT" 2>/dev/null)
  [ -n "$pid" ] && [ "$pid" != 0 ] || return 1
  readlink -f "/proc/$pid/exe" 2>/dev/null | sed 's|/bin/[^/]*$||'
}

# Nobody streaming: the host says SUNSHINE_SERVER_FREE on its own HTTP port.
host_idle() {
  local info
  info=$(curl -s -m 3 http://127.0.0.1:47989/serverinfo 2>/dev/null) || return 0   # not answering: restarting can only help
  ! grep -q 'SUNSHINE_SERVER_BUSY' <<<"$info"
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
    systemctl --user restart "$UNIT"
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

  if [ "$(installed_commit)" != "$(head_commit)" ]; then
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
  status) status ;;
  *)      sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'; exit 2 ;;
esac

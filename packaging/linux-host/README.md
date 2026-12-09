# Umbra Host on Linux

The host runs as a user service from `~/.local/opt/umbra-host`, built from this
checkout. It captures through KWin's own screencast on Plasma, so it needs no root
and no permission dialog on the host's screen.

Set up once, from the checkout:

    git submodule update --init --recursive host   # or scripts/fetch-host-submodules
    scripts/linux-host-update.sh update             # build, install, start
    cp packaging/linux-host/*.service packaging/linux-host/*.timer ~/.config/systemd/user/
    systemctl --user daemon-reload
    systemctl --user enable --now umbra-host.service umbra-host-update.timer umbra-host-health.timer

The update service runs the script from `~/src/umbra-linux`, a checkout (or `git
worktree`) kept on the branch the host should follow; edit `umbra-host-update.service`
if yours is elsewhere. Don't point it at a checkout you switch branches in: it builds
whatever is checked out.

After that it keeps itself current: every hour the timer fetches the branch, and when
there is something new builds and installs it, then restarts the host the next time
nobody is streaming from it. A new build has a minute to come up answering and able
to capture; if it doesn't, the previous build goes back in and that commit is skipped.
`scripts/linux-host-update.sh status` says what is installed and what is running.

**It also repairs itself.** Every two minutes `umbra-host-health.timer` checks the
running host, and restarts it (at most once in ten minutes) when, twice in a row, it:

- doesn't answer;
- can't find a display or encoder although the desktop is up (it started before the
  desktop did, or the desktop restarted under it);
- keeps the stream's ports (UDP 47998-48000) open with nobody streaming, which stops
  every new session from starting.

`journalctl --user -u umbra-host-health` shows each repair and why.

**On a machine that runs short of memory** (a local model, say), keep the desktop's own
input and capture path out of swap and ahead of everything else for the CPU, or clicks
wait for pages to come back from disk. The unit does it for the host; once, for KWin
and PipeWire:

    systemctl --user set-property plasma-kwin_wayland.service MemorySwapMax=0 CPUWeight=1000
    systemctl --user set-property pipewire.service MemorySwapMax=0 CPUWeight=500

The host waits for the desktop before starting: until systemd's environment names a
display whose socket exists and, on Plasma, KWin is running. Started any earlier, it
would find nothing to capture.

The host starts with the graphical session, so the machine has to log in by itself
for the host to be reachable after a reboot (Plasma's login screen can't be streamed).

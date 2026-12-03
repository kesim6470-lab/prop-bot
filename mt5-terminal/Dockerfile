# PropBot MT5 terminal — headless MetaTrader 5 under Wine, for Railway.
#
# Build context = THIS folder (set the Railway service Root Directory to
# "mt5-terminal"). The PropBot EA source is vendored next to this file as
# PropBot.mq5 (a copy of ../ea/PropBot.mq5 — keep them in sync).
#
# What the build does:
#   1. Ubuntu 22.04 + Wine (winehq-stable, the same Wine the official
#      MetaQuotes "mt5linux" script installs) + Xvfb for a virtual display.
#   2. Creates a Wine prefix at /opt/mt5/wineprefix.
#   3. Downloads MetaQuotes' official MT5 installer (mt5setup.exe, the same
#      payload the mt5linux script fetches) and installs the terminal into
#      the prefix at build time.
#   4. Copies PropBot.mq5 into MQL5/Experts and tries to compile it to
#      PropBot.ex5 with MetaEditor (best effort — see README if it fails).
#
# At runtime the entrypoint copies this prefix onto the /data volume on
# first boot and runs everything from there, so the MT5 login, settings
# (incl. the WebRequest whitelist) and the EA survive redeploys/restarts.

FROM ubuntu:22.04

ENV DEBIAN_FRONTEND=noninteractive \
    WINEARCH=win64 \
    WINEDEBUG=-all \
    WINEPREFIX=/opt/mt5/wineprefix \
    DISPLAY=:99

# --- Wine (winehq stable) + virtual display + helpers ---------------------
RUN dpkg --add-architecture i386 \
 && apt-get update \
 && apt-get install -y --no-install-recommends \
      ca-certificates wget gnupg xvfb x11vnc cabextract unzip fonts-liberation curl jq file \
 && mkdir -pm755 /etc/apt/keyrings \
 && wget -O /etc/apt/keyrings/winehq-archive.key https://dl.winehq.org/wine-builds/winehq.key \
 && wget -NP /etc/apt/sources.list.d/ https://dl.winehq.org/wine-builds/ubuntu/dists/jammy/winehq-jammy.sources \
 && apt-get update \
 && apt-get install -y --install-recommends winehq-stable \
 && rm -rf /var/lib/apt/lists/*

WORKDIR /opt/mt5

# --- Create the Wine prefix ------------------------------------------------
# wineboot can leave background Wine services running, so never WAIT on
# wineserver (-w) at build time — it can hang forever (Railway build
# 2026-12-03 stalled 19m here). Init under a timeout, then kill.
RUN Xvfb :99 -screen 0 1280x800x24 >/dev/null 2>&1 & \
    sleep 2; \
    timeout 240 wineboot --init || true; \
    sleep 5; \
    wineserver -k || true; \
    pkill Xvfb || true

# --- Install MetaTrader 5 (official MetaQuotes installer) ------------------
# The installer is GUI-driven; under Xvfb it installs largely unattended.
# We poll for terminal64.exe instead of trusting the installer's exit code.
# The download is its OWN step: in the first combined version, shell
# precedence backgrounded `wget && Xvfb` together, so wine could start
# before mt5setup.exe had finished downloading (Railway builds
# 2026-12-03: installer step waited the full 10m, terminal64.exe never
# appeared, installer output was discarded so nothing explained why).
RUN wget -q -O /opt/mt5/mt5setup.exe \
      https://download.mql5.com/cdn/web/metaquotes.ltd/mt5/mt5setup.exe \
 && ls -la /opt/mt5/mt5setup.exe \
  && file /opt/mt5/mt5setup.exe \
   && wine --version
# Installer run, round 2 (Railway build 2026-12-03 07:09): the download
# raced no longer, but the installer log held a single line —
# "error: XDG_RUNTIME_DIR not set in the environment" — and terminal64.exe
# never appeared in 12.5 min of polling. So: set XDG_RUNTIME_DIR (and
# create it), and run the installer in the FOREGROUND under a timeout,
# the way MetaQuotes' own mt5linux script does, instead of backgrounding
# it and polling.
RUN mkdir -p /tmp/runtime-root && chmod 700 /tmp/runtime-root
ENV XDG_RUNTIME_DIR=/tmp/runtime-root
# Round 3 (build 2026-12-03 07:38): with XDG set, wine exited in ~5s with
# a COMPLETELY EMPTY log — because the image sets WINEDEBUG=-all, which
# suppresses every Wine diagnostic. This run overrides WINEDEBUG for the
# installer only (err,seh) so the build log finally shows why it dies.
# Round 4 (build 2026-12-03 08:01): diagnostics spoke — Wine could not
# open the display: "nodrv_CreateWindow ... Make sure that your display
# server is running". The step started Xvfb but never checked it was up,
# and X clients can also fail on access control in build sandboxes.
# Round 5: start Xvfb with -ac, WAIT for its socket, show its log.
RUN Xvfb :99 -screen 0 1280x800x24 -ac >/tmp/xvfb.log 2>&1 & \
    for i in $(seq 1 30); do [ -e /tmp/.X11-unix/X99 ] && break; sleep 1; done; \
    ls -la /tmp/.X11-unix/ || true; \
    echo "---- xvfb log ----"; cat /tmp/xvfb.log || true; \
    WINEDEBUG=err,seh timeout 900 wine /opt/mt5/mt5setup.exe >/tmp/mt5-install.log 2>&1 || true; \
    sleep 5; \
    wineserver -k || true; pkill Xvfb || true; \
    echo "---- mt5setup output ----"; cat /tmp/mt5-install.log || true; \
    test -f "$WINEPREFIX/drive_c/Program Files/MetaTrader 5/terminal64.exe"

# --- PropBot EA: copy source in, compile best-effort -----------------------
COPY PropBot.mq5 "/tmp/PropBot.mq5"
RUN MT5DIR="$WINEPREFIX/drive_c/Program Files/MetaTrader 5"; \
    mkdir -p "$MT5DIR/MQL5/Experts" "$MT5DIR/MQL5/Presets"; \
    cp /tmp/PropBot.mq5 "$MT5DIR/MQL5/Experts/PropBot.mq5"; \
    Xvfb :99 -screen 0 1280x800x24 >/dev/null 2>&1 & \
    sleep 2; \
    wine "$MT5DIR/metaeditor64.exe" \
      /compile:"C:\\Program Files\\MetaTrader 5\\MQL5\\Experts\\PropBot.mq5" \
      /log:"C:\\compile.log" >/dev/null 2>&1 || true; \
    wineserver -k || true; pkill Xvfb || true; \
    if [ -f "$MT5DIR/MQL5/Experts/PropBot.ex5" ]; then \
      echo "PropBot.ex5 compiled OK"; \
    else \
      echo "WARNING: PropBot.ex5 not produced at build time - entrypoint retries, or compile once via MetaEditor over VNC (see README)"; \
    fi

COPY entrypoint.sh /opt/mt5/entrypoint.sh
COPY startup.ini.template /opt/mt5/startup.ini.template
RUN chmod +x /opt/mt5/entrypoint.sh

# NOTE: no Dockerfile VOLUME instruction — Railway rejects it; the /data
# persistence comes from the Railway Volume attached to the service.

ENTRYPOINT ["/opt/mt5/entrypoint.sh"]

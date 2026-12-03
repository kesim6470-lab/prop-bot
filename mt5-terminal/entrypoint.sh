#!/usr/bin/env bash
# PropBot MT5 terminal entrypoint.
#
#   1. Persists the Wine prefix (incl. the whole MT5 install) on /data.
#   2. Starts a virtual display (Xvfb :99) + optional VNC for one-time
#      manual steps (first login check, WebRequest whitelist).
#   2b. FIRST BOOT ONLY: installs MT5 into the /data prefix — the image
#      ships Wine only. Recipe from the projects that actually work
#      (gmag11 et al.): wineboot, Windows-version=win10 registry, Wine
#      Mono MSI, then `wine mt5setup.exe /auto`; success is judged by
#      terminal64.exe existing, never by the installer's exit code.
#      A first terminal launch then unpacks the MQL5 stdlib so the EA
#      can be compiled.
#   3. Generates the EA preset (MQL5/Presets/PropBot.set) from
#      BACKEND_URL / BOT_API_KEY.
#   4. Supervises the terminal: polls the backend's /api/terminal/config
#      (EA-key auth) for the owner's MT5 connection — entered by the owner
#      on the dashboard's in-page MT5 login form (login ID + password +
#      broker server, stored encrypted on the backend). When a connection
#      exists, generates startup.ini from it and runs terminal64.exe in
#      /portable mode; when it changes, restarts the terminal with the new
#      one; when it is removed (Disconnect), stops the terminal.
#
# NOTE: every Wine call uses wine64, never wine. In the Wine 8 packages
# the plain `wine` loader is a 32-bit binary that the Railway builder
# cannot execute at all ("Exec format error"); wine64 is native 64-bit
# and this prefix is win64 anyway.
#
# No credentials are baked into the image or this script. The MT5 password
# exists only in the backend's encrypted store, in this process's memory,
# and in the generated startup.ini on the /data volume (chmod 600).

set -u

log() { echo "[entrypoint $(date -u +%H:%M:%S)] $*"; }

# ---------------------------------------------------------------- config --
export WINEPREFIX="${WINEPREFIX:-/data/wineprefix}"
export WINEARCH=win64
export WINEDEBUG=-all
export DISPLAY=:99

BACKEND_URL="${BACKEND_URL:-https://prop-bot-production-16a20bde.up.railway.app}"
BACKEND_URL="${BACKEND_URL%/}"          # EA wants no trailing slash
BOT_API_KEY="${BOT_API_KEY:-}"
MT5_SYMBOL="${MT5_SYMBOL:-XAUUSD}"
MT5_PERIOD="${MT5_PERIOD:-M15}"

TERMINAL_DIR="$WINEPREFIX/drive_c/Program Files/MetaTrader 5"
TERMINAL_EXE="$TERMINAL_DIR/terminal64.exe"
WIN_TERMINAL_DIR='C:\Program Files\MetaTrader 5'

[ -n "$BOT_API_KEY" ] || log "WARNING: BOT_API_KEY is empty - the EA will be rejected by the backend (401) until it is set."

# ------------------------------------------------------- persistent volume --
mkdir -p /data "$WINEPREFIX"

# -------------------------------------------------------------- display -----
# Clear any stale X lock/socket first: build steps may have committed them
# into the image layer, and a stale lock whose PID is alive again makes
# Xvfb refuse the display ("Server is already active"). Gate readiness on
# a real X query (xdpyinfo), not on the socket file, which can be stale.
rm -f /tmp/.X99-lock /tmp/.X11-unix/X99
mkdir -p /tmp/.X11-unix && chmod 1777 /tmp/.X11-unix
Xvfb :99 -screen 0 1280x800x24 -ac -nolisten tcp >/var/log/xvfb.log 2>&1 &
for i in $(seq 1 30); do xdpyinfo -display :99 >/dev/null 2>&1 && break; sleep 1; done
if xdpyinfo -display :99 >/dev/null 2>&1; then
  log "Xvfb up on :99"
else
  log "WARNING: Xvfb did not come up - see /var/log/xvfb.log"
  cat /var/log/xvfb.log || true
fi

# Optional VNC (one-time GUI steps: check login, set the WebRequest
# whitelist). Only starts when VNC_PASSWORD is set. On Railway you would
# need a TCP proxy on port 5900 to reach it; locally it just works.
if [ -n "${VNC_PASSWORD:-}" ]; then
  mkdir -p /data/.vnc
  x11vnc -storepasswd "$VNC_PASSWORD" /data/.vnc/passwd >/dev/null 2>&1
  x11vnc -display :99 -rfbauth /data/.vnc/passwd -forever -shared -bg \
    -o /var/log/x11vnc.log || log "WARNING: x11vnc failed to start (see /var/log/x11vnc.log)"
  log "x11vnc listening on 5900"
fi

# ------------------------------------------------- first-boot MT5 install --
# Runs only while terminal64.exe is missing from the volume prefix.
# The prefix is healthy only when kernel32.dll exists inside it. A
# wineboot killed mid-init (e.g. hanging on the first-run Mono/Gecko
# prompt) leaves a half-built prefix where EVERY wine call fails with
# "could not load kernel32.dll, status c0000135" — seen on the first
# runtime boot (2026-12-03 08:27). So: check, wipe, re-init with the
# Mono prompt disabled (WINEDLLOVERRIDES=mscoree=d, the gmag11 trick),
# and verify — never proceed on a broken prefix.
ensure_prefix() {
  local k32="$WINEPREFIX/drive_c/windows/system32/kernel32.dll"
  local stamp="$WINEPREFIX/.wine-version" cur_ver
  cur_ver="$(wine64 --version 2>/dev/null || echo unknown)"
  if [ -f "$k32" ] && [ -f "$stamp" ] && [ "$(cat "$stamp" 2>/dev/null)" = "$cur_ver" ]; then return 0; fi
  log "Wine prefix missing/broken - (re)creating it..."
  local try
  for try in 1 2; do
    wineserver -k >/dev/null 2>&1 || true
    rm -rf "$WINEPREFIX"
    mkdir -p "$WINEPREFIX"
    WINEDLLOVERRIDES=mscoree=d WINEDEBUG=err timeout 240 wine64 wineboot --init || true
    sleep 3; wineserver -k >/dev/null 2>&1 || true; sleep 2
    if [ -f "$k32" ]; then echo "$cur_ver" > "$stamp"; log "Wine prefix OK ($cur_ver)."; return 0; fi
    log "Prefix still broken after init attempt $try."
  done
  return 1
}

install_mt5() {
  log "Installing MT5 into the /data prefix (one-time)..."
  ensure_prefix || return 1
  wine64 reg add "HKCU\\Software\\Wine" /v Version /t REG_SZ /d win10 /f || true
  wine64 reg add "HKCU\\Software\\Wine\\Drivers" /v Graphics /d x11 /f || true
  wine64 reg delete "HKLM\\Software\\Microsoft\\Windows NT\\CurrentVersion\\AeDebug" /f || true
  wineserver -k || true; sleep 2
  if [ ! -d "$WINEPREFIX/drive_c/windows/mono" ]; then
    log "Installing Wine Mono 8.0.0 (paired with Wine 8)..."
    if wget -q -O /tmp/wine-mono.msi https://dl.winehq.org/wine/wine-mono/8.0.0/wine-mono-8.0.0-x86.msi; then
      WINEDLLOVERRIDES=mscoree=d timeout 600 wine64 msiexec /i /tmp/wine-mono.msi /qn || true
    else
      log "WARNING: Wine Mono download failed - continuing without it."
    fi
    wineserver -k || true; sleep 2
  fi
  log "Downloading mt5setup.exe..."
  wget -q -O /tmp/mt5setup.exe https://download.mql5.com/cdn/web/metaquotes.software.corp/mt5/mt5setup.exe || return 1
  ls -la /tmp/mt5setup.exe
  # Give Wine a real desktop session first (explorer + window manager),
  # like the working MT5 images have - a bare Xvfb leaves GUI dialogs
  # with nowhere to go.
  log "Starting Wine desktop session..."
  ( wine64 explorer /desktop=PropBot,1280x800 >/dev/null 2>&1 & )
  sleep 5
  log "Running the MT5 installer unattended (/auto)..."
  ( WINEDEBUG=err,+msgbox wine64 /tmp/mt5setup.exe /auto >/tmp/mt5-install.log 2>&1 & )
  # Poll with telemetry. Attempts 1-2 (2026-12-03) hung the full 900s:
  # the installer's ONLY output was an NtRaiseHardError stub line - it
  # raises a Windows hard-error dialog and waits on it forever. So:
  # watch the prefix size; if nothing is written for 4 minutes, take a
  # screenshot of the display (base64 in the log) so the dialog becomes
  # visible, dump the log, and fail the attempt fast.
  local waited=0 base_size last_size stall=0
  base_size=$(du -sm "$WINEPREFIX/drive_c" 2>/dev/null | cut -f1); last_size=$base_size
  while [ ! -f "$TERMINAL_EXE" ] && [ "$waited" -lt 900 ]; do
    sleep 15; waited=$((waited + 15))
    local now_size
    now_size=$(du -sm "$WINEPREFIX/drive_c" 2>/dev/null | cut -f1)
    if [ "$now_size" = "$last_size" ]; then stall=$((stall + 15)); else stall=0; last_size=$now_size; fi
    if [ $((waited % 60)) -eq 0 ]; then
      log "install poll: ${waited}s, prefix ${now_size}MB (start ${base_size}MB), stall ${stall}s"
    fi
    if [ "$stall" -ge 240 ]; then
      log "Installer stalled (no files written for 240s) - capturing the display:"
      if command -v import >/dev/null 2>&1; then
        import -window root png:/tmp/shot.png >/dev/null 2>&1 || true
        if [ -f /tmp/shot.png ]; then
          echo "SHOT_B64_BEGIN"
          base64 -w 76 /tmp/shot.png | sed 's/^/SHOT:/'
          echo "SHOT_B64_END"
        fi
      fi
      break
    fi
    if ! pgrep -f mt5setup >/dev/null 2>&1 && ! pgrep -x wineserver >/dev/null 2>&1; then
      log "Installer process died and terminal64.exe never appeared - failing this attempt fast."
      break
    fi
  done
  sleep 10
  wineserver -k || true
  echo "---- mt5setup output ----"; cat /tmp/mt5-install.log || true
  [ -f "$TERMINAL_EXE" ]
}

if [ ! -f "$TERMINAL_EXE" ]; then
  attempt=1
  until install_mt5; do
    log "MT5 install attempt $attempt did not produce terminal64.exe."
    attempt=$((attempt + 1))
    if [ "$attempt" -gt 5 ]; then sleep 600; else sleep 60; fi
  done
  log "MT5 installed: $TERMINAL_EXE"
fi

# EA source into the terminal + first launch unpacks the MQL5 stdlib
# (the installer alone does not unpack it; MetaEditor needs it).
mkdir -p "$TERMINAL_DIR/MQL5/Experts"
cp /opt/mt5/PropBot.mq5 "$TERMINAL_DIR/MQL5/Experts/PropBot.mq5"
if [ ! -f "$TERMINAL_DIR/MQL5/Include/Trade/Trade.mqh" ]; then
  log "First terminal launch to unpack MQL5 libraries..."
  wine64 "$TERMINAL_EXE" /portable >/tmp/mt5-first-launch.log 2>&1 &
  for i in $(seq 1 60); do [ -f "$TERMINAL_DIR/MQL5/Include/Trade/Trade.mqh" ] && break; sleep 5; done
  wineserver -k || true; sleep 3
  if [ -f "$TERMINAL_DIR/MQL5/Include/Trade/Trade.mqh" ]; then
    log "MQL5 libraries unpacked OK."
  else
    log "WARNING: MQL5 libraries still not unpacked after first launch."
  fi
  echo "---- first-launch output ----"; cat /tmp/mt5-first-launch.log || true
fi

# ------------------------------------------------- EA preset (.set file) ----
# Input names are the EA's real ones (ea/PropBot.mq5):
#   InpBackendURL, InpApiKey, InpTelemetrySeconds
mkdir -p "$TERMINAL_DIR/MQL5/Presets"
cat > "$TERMINAL_DIR/MQL5/Presets/PropBot.set" <<EOF
InpBackendURL=$BACKEND_URL
InpApiKey=$BOT_API_KEY
InpTelemetrySeconds=60
EOF
log "Wrote EA preset: InpBackendURL=$BACKEND_URL (key hidden), poll 60s"

# ------------------------------------------------- terminal connection ----
# The connection comes from the backend (owner's in-page MT5 login).
# fetch_cfg prints the JSON body of /api/terminal/config.
fetch_cfg() {
  curl -s -m 15 -H "X-API-Key: $BOT_API_KEY" "$BACKEND_URL/api/terminal/config"
}

# write_ini LOGIN PASSWORD SERVER — regenerates startup.ini on the volume.
write_ini() {
  local login="$1" password="$2" server="$3"
  local tmp_ini esc_pw
  tmp_ini="$(mktemp)"
  sed -e "s|__MT5_LOGIN__|$login|g" \
      -e "s|__MT5_SERVER__|$server|g" \
      -e "s|__MT5_SYMBOL__|$MT5_SYMBOL|g" \
      -e "s|__MT5_PERIOD__|$MT5_PERIOD|g" \
      /opt/mt5/startup.ini.template > "$tmp_ini"
  esc_pw="$(printf '%s' "$password" | sed 's/[&|\\]/\\&/g')"
  sed -i "s|__MT5_PASSWORD__|$esc_pw|g" "$tmp_ini"
  # MT5 config files are UTF-16LE; convert so the terminal reliably reads it.
  if command -v iconv >/dev/null 2>&1; then
    iconv -f UTF-8 -t UTF-16LE "$tmp_ini" > "$TERMINAL_DIR/startup.ini"
  else
    cp "$tmp_ini" "$TERMINAL_DIR/startup.ini"
  fi
  chmod 600 "$TERMINAL_DIR/startup.ini"
  rm -f "$tmp_ini"
  log "Wrote startup.ini (login=$login, server=$server, symbol=$MT5_SYMBOL, period=$MT5_PERIOD)"
}

# ------------------------------------------------------- compile fallback ---
METAEDITOR_EXE=""
for cand in "$TERMINAL_DIR/MetaEditor64.exe" "$TERMINAL_DIR/metaeditor64.exe"; do
  [ -f "$cand" ] && METAEDITOR_EXE="$cand" && break
done
if [ ! -f "$TERMINAL_DIR/MQL5/Experts/PropBot.ex5" ] && [ -n "$METAEDITOR_EXE" ]; then
  log "PropBot.ex5 missing - trying MetaEditor compile ($METAEDITOR_EXE)..."
  wine64 "$METAEDITOR_EXE" \
    /compile:"$WIN_TERMINAL_DIR\\MQL5\\Experts\\PropBot.mq5" \
    /log:"C:\\compile.log" >/dev/null 2>&1 || true
  wineserver -k || true
  if [ -f "$TERMINAL_DIR/MQL5/Experts/PropBot.ex5" ]; then
    log "Compile OK: PropBot.ex5"
  else
    log "WARNING: still no PropBot.ex5 - attach/compile once via MetaEditor over VNC (see README)."
  fi
fi

# ------------------------------------------------------------- supervisor ---
cleanup() { log "Stopping..."; wineserver -k || true; }
trap cleanup TERM INT

cd "$TERMINAL_DIR"
TERM_PID=""
LAST_SIG=""
log "Install inventory: terminal=$([ -f "$TERMINAL_EXE" ] && echo yes || echo NO), metaeditor=$([ -n "$METAEDITOR_EXE" ] && echo yes || echo NO), PropBot.ex5=$([ -f "$TERMINAL_DIR/MQL5/Experts/PropBot.ex5" ] && echo yes || echo NO), stdlib=$([ -f "$TERMINAL_DIR/MQL5/Include/Trade/Trade.mqh" ] && echo yes || echo NO)"
log "Supervisor up: polling $BACKEND_URL/api/terminal/config every 30s for the owner's MT5 connection (dashboard in-page login)."

start_terminal() {
  log "Starting MT5 terminal (portable, startup.ini)..."
  wine64 "$TERMINAL_EXE" /portable /config:"$WIN_TERMINAL_DIR\\startup.ini" &
  TERM_PID=$!
}

stop_terminal() {
  if [ -n "$TERM_PID" ] && kill -0 "$TERM_PID" 2>/dev/null; then
    log "Stopping MT5 terminal..."
    kill "$TERM_PID" 2>/dev/null || true
    sleep 3
  fi
  wineserver -k >/dev/null 2>&1 || true
  TERM_PID=""
}

while true; do
  CFG="$(fetch_cfg || true)"
  CONFIGURED="$(printf '%s' "$CFG" | jq -r '.configured // false' 2>/dev/null || echo false)"
  if [ "$CONFIGURED" = "true" ]; then
    SIG="$(printf '%s' "$CFG" | sha256sum | cut -d' ' -f1)"
    if [ "$SIG" != "$LAST_SIG" ]; then
      LOGIN="$(printf '%s' "$CFG" | jq -r '.login')"
      PASSWORD="$(printf '%s' "$CFG" | jq -r '.password')"
      SERVER="$(printf '%s' "$CFG" | jq -r '.server')"
      stop_terminal
      write_ini "$LOGIN" "$PASSWORD" "$SERVER"
      LAST_SIG="$SIG"
      start_terminal
    elif [ -z "$TERM_PID" ] || ! kill -0 "$TERM_PID" 2>/dev/null; then
      log "Terminal not running - (re)starting it."
      start_terminal
    fi
  else
    if [ -n "$TERM_PID" ]; then
      log "No MT5 connection configured (dashboard Disconnect or not set yet) - terminal stopped."
      stop_terminal
      LAST_SIG=""
    fi
  fi
  # Show the EA's own journal lines (init result, WebRequest errors)
  # in the deploy log - this is the only window into the terminal.
  LATEST_LOG="$(ls -t "$TERMINAL_DIR/MQL5/Logs/"*.log 2>/dev/null | head -1)"
  if [ -n "$LATEST_LOG" ] && command -v iconv >/dev/null 2>&1; then
    iconv -f UTF-16LE -t UTF-8 "$LATEST_LOG" 2>/dev/null | tail -n 6 | sed 's/^/EA-LOG: /' || true
  fi
  sleep 30
done

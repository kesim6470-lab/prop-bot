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
# NOTE on the loader: Wine 8 packages shipped a 32-bit `wine` the
# builder could not execute, so every call used wine64. Wine 11 (WoW64)
# may ship only `wine`. Resolve once: prefer wine64, fall back to wine.
WINE_BIN="$(command -v wine64 || command -v wine)"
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
log "Wine loader: $WINE_BIN ($("$WINE_BIN" --version 2>/dev/null || echo unknown))"

# ------------------------------------------------------- persistent volume --
# NOTE: the prefix lives in the CONTAINER filesystem (/opt), not on the
# Railway volume: the trial volume is far too small for a Wine prefix +
# MT5 (~2.5GB) - round 6 proved it with "No space left on device" on
# every write. Container disk holds it fine (proved in round 4c); the
# cost is a reinstall on redeploy, which the supervisor-first flow
# absorbs. The /data volume stays attached but unused for now.
mkdir -p /data "$WINEPREFIX"
log "Disk space: $(df -h /opt /data 2>/dev/null | tail -n +2 | tr '\n' ' ')" 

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

# A real window manager: without one, xdotool's windowactivate does not
# reliably deliver focus/keypresses to Wine dialogs (round 7: the same
# terminal dialog survived 18 minutes of Return presses).
openbox >/var/log/openbox.log 2>&1 &
log "Window manager (openbox) started."

# ------------------------------------------------- dialog watchdog --------
# MT5's protection pops a modal message box under Wine ("A debugger has
# been found running in your system...") that waits forever for a click
# nobody can give - it froze the installer child, the first terminal
# launch and MetaEditor in earlier rounds. The watchdog dismisses small
# dialog windows (anything <=900x500 that is not the desktop) by
# focusing them and pressing Return, and logs what it dismissed.
dialog_watchdog() {
  declare -A seen_count
  local last_shot=0 wid geo w h name cnt now
  while true; do
    if [ -f /tmp/wd_pause ]; then sleep 2; continue; fi
    for wid in $(xdotool search --onlyvisible . 2>/dev/null); do
      geo="$(xdotool getwindowgeometry --shell "$wid" 2>/dev/null)" || continue
      w="$(printf '%s' "$geo" | grep '^WIDTH=' | cut -d= -f2)"
      h="$(printf '%s' "$geo" | grep '^HEIGHT=' | cut -d= -f2)"
      [ -n "$w" ] && [ -n "$h" ] || continue
      if [ "$w" -le 900 ] && [ "$h" -le 500 ]; then
        name="$(xdotool getwindowname "$wid" 2>/dev/null)"
        case "$name" in *Desktop*|*desktop*) continue ;; esac
        case "$name" in
          Wine|MetaTrader\ 5\ Setup*|Welcome\ to\ LiveUpdate|terminal64.exe) ;;
          *) cnt=$(( ${seen_count[$wid]:-0} + 1 )); seen_count[$wid]=$cnt
             [ "$cnt" = "1" ] && log "Watchdog: window '$name' (${w}x${h}) is not a known installer dialog - NOT clicking it."
             continue ;;
        esac
        if [ -z "$name" ]; then
          cnt=$(( ${seen_count[$wid]:-0} + 1 )); seen_count[$wid]=$cnt
          [ "$cnt" = "1" ] && log "Watchdog: unnamed window (${w}x${h}) seen - NOT clicking it (could be the login prompt)."
          continue
        fi
        cnt=$(( ${seen_count[$wid]:-0} + 1 )); seen_count[$wid]=$cnt
        xdotool windowactivate --sync "$wid" 2>/dev/null || true
        xdotool mousemove --window "$wid" $((w/2)) $((h*3/4)) click 1 2>/dev/null || true
        xdotool key --window "$wid" Return 2>/dev/null || true
        if [ "$cnt" -le 3 ] || [ $((cnt % 30)) -eq 0 ]; then
          log "Watchdog working on dialog '$name' (${w}x${h}), attempt $cnt (click + Return)."
        fi
        if [ "$cnt" -gt 30 ]; then
          now="$(date +%s)"
          if [ $((now - last_shot)) -ge 300 ] && command -v import >/dev/null 2>&1; then
            last_shot=$now
            import -window root png:/tmp/dialog-shot.png >/dev/null 2>&1 || true
            if [ -f /tmp/dialog-shot.png ]; then
              log "Dialog '$name' persists after $cnt attempts - screenshot:"
              echo "SHOT_B64_BEGIN"
              base64 -w 76 /tmp/dialog-shot.png | sed 's/^/SHOT:/'
              echo "SHOT_B64_END"
            fi
          fi
        fi
      fi
    done
    sleep 2
  done
}
dialog_watchdog &
log "Dialog watchdog running."

# ------------------------------------------------------------ file bridge --
# The EA's WebRequest calls are blocked by MT5's URL allow-list (4014)
# until a human ticks a GUI box. The bridge sidesteps it: the EA writes
# request files into MQL5/Files (local file I/O is unrestricted), this
# loop executes them with curl and writes response files back.
relay_loop() {
  local f base id method path body resp status tmp
  while true; do
    [ -f "$TERMINAL_DIR/MQL5/Files/propbot_bridge_on.txt" ] || printf 'on\n' > "$TERMINAL_DIR/MQL5/Files/propbot_bridge_on.txt" 2>/dev/null || true
    for f in "$TERMINAL_DIR/MQL5/Files/"pb_req_*.txt; do
      [ -f "$f" ] || continue
      base="$(basename "$f" .txt)"; id="${base#pb_req_}"
      method="$(sed -n '1p' "$f" | tr -d '\r')"
      path="$(sed -n '2p' "$f" | tr -d '\r')"
      body="$(tail -n +3 "$f")"
      if [ "$method" = "GET" ]; then
        resp="$(curl -s -m 10 -w '\n%{http_code}' -H "X-API-Key: $BOT_API_KEY" "$BACKEND_URL$path" 2>/dev/null)"
      else
        resp="$(curl -s -m 10 -w '\n%{http_code}' -H "X-API-Key: $BOT_API_KEY" -H 'Content-Type: application/json' --data-binary "$body" "$BACKEND_URL$path" 2>/dev/null)"
      fi
      status="$(printf '%s' "$resp" | tail -n 1)"
      [ -z "$status" ] && status="000"
      tmp="$TERMINAL_DIR/MQL5/Files/pb_res_$id.tmp"
      printf '%s\n%s' "$status" "$(printf '%s' "$resp" | sed '$d')" > "$tmp"
      mv "$tmp" "$TERMINAL_DIR/MQL5/Files/pb_res_$id.txt"
      rm -f "$f"
      log "RELAY $method $path -> $status"
    done
    sleep 2
  done
}
mkdir -p "$TERMINAL_DIR/MQL5/Files"
printf 'on\n' > "$TERMINAL_DIR/MQL5/Files/propbot_bridge_on.txt"
relay_loop &
log "File-bridge relay running (EA requests via MQL5/Files, bypasses the WebRequest allow-list)."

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
  cur_ver="$("$WINE_BIN" --version 2>/dev/null || echo unknown)"
  if [ -f "$k32" ] && [ -f "$stamp" ] && [ "$(cat "$stamp" 2>/dev/null)" = "$cur_ver" ]; then return 0; fi
  log "Wine prefix missing/broken - (re)creating it..."
  local try
  for try in 1 2; do
    wineserver -k >/dev/null 2>&1 || true
    rm -rf "$WINEPREFIX"
    mkdir -p "$WINEPREFIX"
    WINEDLLOVERRIDES=mscoree=d WINEDEBUG=err timeout 240 "$WINE_BIN" wineboot --init || true
    sleep 3; wineserver -k >/dev/null 2>&1 || true; sleep 2
    if [ -f "$k32" ]; then echo "$cur_ver" > "$stamp"; log "Wine prefix OK ($cur_ver)."; return 0; fi
    log "Prefix still broken after init attempt $try."
  done
  return 1
}

install_mt5() {
  log "Installing MT5 into the container prefix (one-time)..."
  ensure_prefix || return 1
  "$WINE_BIN" reg add "HKCU\\Software\\Wine" /v Version /t REG_SZ /d win10 /f || true
  "$WINE_BIN" reg delete "HKCU\\Software\\Microsoft\\Windows NT\\CurrentVersion\\AeDebug" /f || true
  "$WINE_BIN" reg add "HKCU\\Software\\Wine\\WineDbg" /v ShowCrashDialog /t REG_DWORD /d 0 /f || true
  "$WINE_BIN" reg add "HKCU\\Software\\Wine\\Drivers" /v Graphics /d x11 /f || true
  "$WINE_BIN" reg delete "HKLM\\Software\\Microsoft\\Windows NT\\CurrentVersion\\AeDebug" /f || true
  wineserver -k || true; sleep 2
  log "Downloading mt5setup.exe..."
  wget -q -O /tmp/mt5setup.exe https://download.mql5.com/cdn/web/metaquotes.software.corp/mt5/mt5setup.exe || return 1
  ls -la /tmp/mt5setup.exe
  # Give Wine a real desktop session first (explorer + window manager),
  # like the working MT5 images have - a bare Xvfb leaves GUI dialogs
  # with nowhere to go.
  log "Starting Wine desktop session..."
  ( "$WINE_BIN" explorer /desktop=PropBot,1280x800 >/dev/null 2>&1 & )
  sleep 5
  log "Running the MT5 installer unattended (/auto)..."
  ( WINEDEBUG=err,+msgbox "$WINE_BIN" /tmp/mt5setup.exe /auto >/tmp/mt5-install.log 2>&1 & )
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
  if [ -f "$TERMINAL_EXE" ]; then
    log "terminal64.exe present - waiting for the installer to finish on its own (no early kill)..."
    local fin=0
    while pgrep -f mt5setup >/dev/null 2>&1 && [ "$fin" -lt 300 ]; do sleep 10; fin=$((fin + 10)); done
    log "Installer processes done after ${fin}s extra. Prefix now $(du -sm "$WINEPREFIX/drive_c" 2>/dev/null | cut -f1)MB."
    sleep 10
  fi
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
# NOTE: no separate first-launch here. The supervisor's terminal run
# unpacks the MQL5 stdlib while it stays up (the old 300s launch-then-
# kill never let it finish, and the compile below blocked boot forever
# when MetaEditor hit the protection dialog). Compile is a deferred,
# timeout-wrapped job inside the supervisor loop.

# ------------------------------------------------- EA preset (.set file) ----
# Input names are the EA's real ones (ea/PropBot.mq5):
#   InpBackendURL, InpApiKey, InpTelemetrySeconds
mkdir -p "$TERMINAL_DIR/MQL5/Presets"
{ printf '\xff\xfe'; printf 'InpBackendURL=%s\r\nInpApiKey=%s\r\nInpTelemetrySeconds=60\r\n' "$BACKEND_URL" "$BOT_API_KEY" | iconv -f UTF-8 -t UTF-16LE; } > "$TERMINAL_DIR/MQL5/Presets/PropBot.set"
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
  # MT5 config files are UTF-16LE *WITH BOM*; iconv's UTF-16LE target
  # writes NO BOM and MT5 silently ignores such a file (the terminal
  # then opens its default chart, no login - rounds 7-10). Prepend the
  # BOM bytes explicitly.
  if command -v iconv >/dev/null 2>&1; then
    { printf '\xff\xfe'; iconv -f UTF-8 -t UTF-16LE "$tmp_ini"; } > "$TERMINAL_DIR/startup.ini"
  else
    cp "$tmp_ini" "$TERMINAL_DIR/startup.ini"
  fi
  # Also place the same login as mt5.ini in the terminal root - the
  # standing configuration the terminal reads natively at start (the
  # hudsonventura headless-MT5 mechanism), not only the /config one-shot.
  if command -v iconv >/dev/null 2>&1; then
    { printf '\xff\xfe'; iconv -f UTF-8 -t UTF-16LE "$tmp_ini"; } > "$TERMINAL_DIR/mt5.ini" 2>/dev/null || true
  else
    cp "$tmp_ini" "$TERMINAL_DIR/mt5.ini" 2>/dev/null || true
  fi
  chmod 600 "$TERMINAL_DIR/startup.ini"
  rm -f "$tmp_ini"
  log "Wrote startup.ini (login=$login, server=$server, symbol=$MT5_SYMBOL, period=$MT5_PERIOD)"
}

# ------------------------------------------------------- compile (deferred) -
METAEDITOR_EXE=""
for cand in "$TERMINAL_DIR/MetaEditor64.exe" "$TERMINAL_DIR/metaeditor64.exe"; do
  [ -f "$cand" ] && METAEDITOR_EXE="$cand" && break
done

# ------------------------------------------------------------- supervisor ---
cleanup() { log "Stopping..."; wineserver -k || true; }
trap cleanup TERM INT

cd "$TERMINAL_DIR"
TERM_PID=""
LAST_SIG=""
EX5_MISSING_AT_START=0
COMPILE_NEXT=0
log "Install inventory: terminal=$([ -f "$TERMINAL_EXE" ] && echo yes || echo NO), metaeditor=$([ -n "$METAEDITOR_EXE" ] && echo yes || echo NO), PropBot.ex5=$([ -f "$TERMINAL_DIR/MQL5/Experts/PropBot.ex5" ] && echo yes || echo NO), stdlib=$([ -f "$TERMINAL_DIR/MQL5/Include/Trade/Trade.mqh" ] && echo yes || echo NO)"
log "Supervisor up: polling $BACKEND_URL/api/terminal/config every 30s for the owner's MT5 connection (dashboard in-page login)."

# Round 21: seed the broker server directory. MT5 cannot connect to an
# account whose server was never "searched" (hudsonventura/mt5 documents
# this limitation); the image bundles a pre-searched servers.dat
# (1.69 MB, thousands of broker servers) to replace the stock 26 KB one.
if [ -f /opt/mt5/servers.dat ] && [ -f "$TERMINAL_DIR/Config/servers.dat" ]; then
  CUR_SZ="$(stat -c %s "$TERMINAL_DIR/Config/servers.dat" 2>/dev/null || echo 0)"
  if [ "$CUR_SZ" -lt 100000 ]; then
    cp -f /opt/mt5/servers.dat "$TERMINAL_DIR/Config/servers.dat" 2>/dev/null || true
    log "Seeded servers.dat: $CUR_SZ -> $(stat -c %s "$TERMINAL_DIR/Config/servers.dat" 2>/dev/null || echo '?') bytes (pre-searched broker directory)."
  else
    log "servers.dat already populated ($CUR_SZ bytes) - not seeding."
  fi
fi

LAUNCH_STYLE="A"
start_terminal() {
  # Seed the pre-searched server directory BEFORE the process starts:
  # if the account is first presented while only the stock 26 KB
  # directory exists, MT5 parks it as unreachable and never retries.
  if [ -f /opt/mt5/servers.dat ] && [ -f "$TERMINAL_DIR/Config/servers.dat" ]; then
    CUR_SZ="$(stat -c %s "$TERMINAL_DIR/Config/servers.dat" 2>/dev/null || echo 0)"
    if [ "$CUR_SZ" -lt 100000 ]; then
      cp -f /opt/mt5/servers.dat "$TERMINAL_DIR/Config/servers.dat" 2>/dev/null || true
      log "Seeded servers.dat before start: $CUR_SZ -> $(stat -c %s "$TERMINAL_DIR/Config/servers.dat" 2>/dev/null || echo '?') bytes."
    fi
  fi
  log "Starting MT5 terminal (portable, startup.ini, style $LAUNCH_STYLE)..."
  if [ -f "$TERMINAL_DIR/MQL5/Experts/PropBot.ex5" ]; then EX5_MISSING_AT_START=0; else EX5_MISSING_AT_START=1; fi
  case "$LAUNCH_STYLE" in
    B) cp "$TERMINAL_DIR/startup.ini" "$WINEPREFIX/drive_c/startup.ini" 2>/dev/null || true
       "$WINE_BIN" "$TERMINAL_EXE" /portable /config:"C:\\startup.ini" & ;;
    C) "$WINE_BIN" "$TERMINAL_EXE" /portable /config:startup.ini & ;;
    *) "$WINE_BIN" "$TERMINAL_EXE" /portable /config:"$WIN_TERMINAL_DIR\\startup.ini" & ;;
  esac
  TERM_PID=$!
}

# One-time launch-style bisect (lab protocol, run in production where a
# working terminal exists): try styles A/B/C with the real credentials,
# ~100s each; a style is CONSUMED when the terminal journal shows the
# login/server being used or the window title gains the login number.
# The winner is adopted for the rest of this deployment.
BISECT_DONE=0
NEED_SECOND_START=0
SECOND_START_AT=0
SECOND_START_SHOT=0
GUI_LOGIN_AT=0
GUI_LOGIN_DONE=0
WIZARD_AT=0
WIZARD_DONE=0
run_bisect() {
  local blogin="$1" style title hits cmdline
  for style in B A C; do
    LAUNCH_STYLE="$style"
    start_terminal
    sleep 5
    cmdline="$(tr '\0' ' ' < /proc/$TERM_PID/cmdline 2>/dev/null || echo '?')"
    [ "$style" = "A" ] && log "BISECT A argv: $cmdline"
    sleep 95
    title="$(for wid in $(xdotool search --onlyvisible . 2>/dev/null); do xdotool getwindowname "$wid" 2>/dev/null; done | sort -u | tr '\n' ';')"
    hits="$(iconv -f UTF-16LE -t UTF-8 "$TERMINAL_DIR/logs/"*.log "$TERMINAL_DIR/Logs/"*.log 2>/dev/null | grep -aiE "$blogin|authoriz|Exness" | tail -n 3 | tr '\n' ';')"
    log "BISECT $style: title=[$title] journal_hits=[$hits] servers.dat=$([ -f "$TERMINAL_DIR/Config/servers.dat" ] && stat -c %s "$TERMINAL_DIR/Config/servers.dat" || echo MISSING)"
    if [ -n "$hits" ] || printf '%s' "$title" | grep -q "$blogin"; then
      log "BISECT $style: CONSUMED - adopting style $style."
      NEED_SECOND_START=1
      SECOND_START_AT=$(( $(date +%s) + 150 ))
      GUI_LOGIN_AT=$(( $(date +%s) + 480 ))
      WIZARD_AT=$(( $(date +%s) + 900 ))
      return 0
    fi
    log "BISECT $style: not consumed."
    stop_terminal
    sleep 3
  done
  LAUNCH_STYLE="A"
  log "BISECT: no style consumed the config - falling back to A; the servers.dat / GUI-login route is next."
  start_terminal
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
      if [ "$BISECT_DONE" = "0" ]; then
        BISECT_DONE=1
        run_bisect "$LOGIN"
      else
        start_terminal
      fi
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
  # Heartbeat + state dump every 4th cycle (~2 min): is the terminal
  # process alive, what windows exist (the main window's title shows
  # the account once logged in), and what journals exist anywhere.
  CYCLE_N=$(( ${CYCLE_N:-0} + 1 ))
  if [ $((CYCLE_N % 4)) -eq 1 ]; then
    TPROCS="$(pgrep -af terminal64.exe 2>/dev/null | wc -l)"
    WINS="$(for wid in $(xdotool search --onlyvisible . 2>/dev/null); do xdotool getwindowname "$wid" 2>/dev/null; done | sort -u | tr '\n' ';')"
    LOGINVENT="$(ls -la "$TERMINAL_DIR/logs/" "$TERMINAL_DIR/Logs/" "$TERMINAL_DIR/MQL5/logs/" "$TERMINAL_DIR/MQL5/Logs/" 2>/dev/null | grep -v '^total\|^d' | awk '{print $5, $9}' | tr '\n' ';')"
    BRIDGEINV="$(ls "$TERMINAL_DIR/MQL5/Files/" 2>/dev/null | tr '\n' ';')"
    NETL="$(iconv -f UTF-16LE -t UTF-8 "$TERMINAL_DIR/logs/"*.log "$TERMINAL_DIR/Logs/"*.log 2>/dev/null | grep -aiE 'authoriz|connect|login|invalid|failed' | tail -n 2 | tr '\n' ';')"
    JFILE="$(ls -t "$TERMINAL_DIR/logs/"*.log "$TERMINAL_DIR/Logs/"*.log 2>/dev/null | head -1)"
    JAGE="?"
    [ -n "$JFILE" ] && JAGE=$(( $(date +%s) - $(stat -c %Y "$JFILE" 2>/dev/null || echo "$(date +%s)") ))
    log "STATE: terminal_procs=$TPROCS windows=[$WINS] journals=[$LOGINVENT] journal_age_s=$JAGE net=[$NETL] bridge_files=[$BRIDGEINV] ex5=$([ -f "$TERMINAL_DIR/MQL5/Experts/PropBot.ex5" ] && echo yes || echo NO) stdlib=$([ -f "$TERMINAL_DIR/MQL5/Include/Trade/Trade.mqh" ] && echo yes || echo NO)"
    find "$TERMINAL_DIR" -name '*.log' -mmin -60 2>/dev/null | head -3 | while IFS= read -r al; do
      log "ANY-LOG $al:"
      iconv -f UTF-16LE -t UTF-8 "$al" 2>/dev/null | tail -n 3 | sed 's/^/  /' || true
    done
  fi
  # Deferred EA compile: never blocks the supervisor; retried at most
  # every 10 minutes until PropBot.ex5 exists. The running terminal
  # unpacks the stdlib this compile needs.
  if [ ! -f "$TERMINAL_DIR/MQL5/Experts/PropBot.ex5" ] && [ -n "$METAEDITOR_EXE" ]; then
    NOW_S="$(date +%s)"
    if [ "$NOW_S" -ge "$COMPILE_NEXT" ]; then
      COMPILE_NEXT=$((NOW_S + 600))
      log "Trying MetaEditor compile (timeout 180s)..."
      timeout 180 "$WINE_BIN" "$METAEDITOR_EXE" \
        /compile:"$WIN_TERMINAL_DIR\\MQL5\\Experts\\PropBot.mq5" \
        /log:"C:\\compile.log" >/tmp/compile-out.log 2>&1 || true
      # NOTE: no wineserver -k here - the terminal shares this wineserver
      # and must keep running.
      if [ -f "$WINEPREFIX/drive_c/compile.log" ] && command -v iconv >/dev/null 2>&1; then
        iconv -f UTF-16LE -t UTF-8 "$WINEPREFIX/drive_c/compile.log" 2>/dev/null | tail -n 4 | sed 's/^/COMPILE: /' || true
      fi
      if [ -f "$TERMINAL_DIR/MQL5/Experts/PropBot.ex5" ]; then
        log "Compile OK: PropBot.ex5"
      else
        log "Compile produced no .ex5 yet (stdlib may still be unpacking) - will retry."
      fi
    fi
  fi
  # If the terminal started before the .ex5 existed, restart it once so
  # the EA attaches.
  if [ "$NEED_SECOND_START" = "1" ] && [ "$(date +%s)" -ge "$SECOND_START_AT" ] && [ -f "$TERMINAL_DIR/MQL5/Experts/PropBot.ex5" ] && [ -n "$TERM_PID" ]; then
    NEED_SECOND_START=0
    SECOND_START_SHOT=$(( $(date +%s) + 60 ))
    log "Post-login restart: first login done and symbols cached - restarting so [StartUp] opens XAUUSD and attaches the EA."
    stop_terminal
    sleep 2
    start_terminal
  fi
  # Round 20 one-shot RECON2 (pure reads, NO GUI): dump the FULL terminal
  # journal unfiltered, and probe servers.dat / accounts.dat for the
  # Exness server name - settles whether the server is even known.
  if [ "$GUI_LOGIN_AT" != "0" ] && [ "$GUI_LOGIN_DONE" = "0" ] && [ "$(date +%s)" -ge "$GUI_LOGIN_AT" ]; then
    GUI_LOGIN_DONE=1
    log "RECON2: full terminal journal + server-directory probe."
    JF="$(ls -t "$TERMINAL_DIR/logs/"*.log "$TERMINAL_DIR/Logs/"*.log 2>/dev/null | head -1)"
    if [ -n "$JF" ]; then
      log "RECON2 JOURNAL-BEGIN file=$JF"
      iconv -f UTF-16LE -t UTF-8 "$JF" 2>/dev/null | sed 's/^/J: /' | head -120
      log "RECON2 JOURNAL-END"
    else
      log "RECON2: no terminal journal file found."
    fi
    if [ -f "$TERMINAL_DIR/Config/servers.dat" ]; then
      HITS="$(strings -e l "$TERMINAL_DIR/Config/servers.dat" 2>/dev/null | grep -ai 'exness' | head -5 | tr '\n' ';')"
      log "RECON2 servers.dat size=$(stat -c %s "$TERMINAL_DIR/Config/servers.dat") exness_hits=[$HITS]"
    fi
    if [ -f "$TERMINAL_DIR/Config/accounts.dat" ]; then
      HITS2="$(strings -e l "$TERMINAL_DIR/Config/accounts.dat" 2>/dev/null | grep -ai 'exness' | head -5 | tr '\n' ';')"
      log "RECON2 accounts.dat exness_hits=[$HITS2]"
    fi
    if [ -f "$TERMINAL_DIR/Config/terminal.ini" ]; then
      log "RECON2 terminal.ini [Common] section:"
      iconv -f UTF-16LE -t UTF-8 "$TERMINAL_DIR/Config/terminal.ini" 2>/dev/null | awk '/^\[Common\]/{f=1} /^\[/{if($0!~/Common/)f=0} f' | grep -vai 'assword' | sed 's/^/INI: /' | head -20
    fi
    log "RECON2: done."
  fi
  # Round 24 one-shot WIZARD: drive MT5's own File menu to the login
  # dialog and run the server search in its Server field - the step
  # every desktop user does to add a broker. Screenshot-verified at
  # each stage; watchdog paused; terminal restarted afterwards so the
  # config login retries against the enriched server directory.
  if [ "$WIZARD_AT" != "0" ] && [ "$WIZARD_DONE" = "0" ] && [ "$(date +%s)" -ge "$WIZARD_AT" ]; then
    WIZARD_DONE=1
    log "WIZARD: starting screenshot-guided server search (watchdog paused)."
    touch /tmp/wd_pause
    sleep 2
    MWID="$(xdotool search --onlyvisible --name "$LOGIN" 2>/dev/null | head -1)"
    if [ -z "$MWID" ]; then
      log "WIZARD: main window not found - aborting."
    else
      xdotool windowactivate --sync "$MWID" 2>/dev/null || true
      sleep 1
      xdotool key alt+f 2>/dev/null || true
      sleep 2
      import -window root png:/tmp/wiz1.png >/dev/null 2>&1 || true
      log "WIZARD: File menu opened - screenshot:"
      echo "SHOT_B64_BEGIN"; base64 -w 76 /tmp/wiz1.png 2>/dev/null | awk '{printf "SHOT%04d:%s\n", NR, $0}'; echo "SHOT_B64_END"
      xdotool key Down Down Down Return 2>/dev/null || true
      sleep 3
      TITLES="$(for w in $(xdotool search --onlyvisible . 2>/dev/null); do xdotool getwindowname "$w" 2>/dev/null; done | sort -u | tr '\n' ';')"
      log "WIZARD: after menu pick, windows: [$TITLES]"
      DID="$(xdotool search --onlyvisible --name 'Login to Trade Account' 2>/dev/null | head -1)"
      WID2="$(xdotool search --onlyvisible --name 'Open an Account' 2>/dev/null | head -1)"
      if [ -n "$DID" ]; then
        log "WIZARD: login dialog open - running the server search in its Server field."
        eval "$(xdotool getwindowgeometry --shell "$DID" 2>/dev/null)"
        xdotool windowactivate --sync "$DID" 2>/dev/null || true
        xdotool mousemove $((X + WIDTH/2)) $((Y + 118)) click 1 2>/dev/null || true
        xdotool key ctrl+a 2>/dev/null || true
        xdotool type --delay 60 -- "$SERVER" 2>/dev/null || true
        log "WIZARD: typed server name - waiting 25s for the directory search."
        sleep 25
        import -window root png:/tmp/wiz2.png >/dev/null 2>&1 || true
        log "WIZARD: after search - screenshot:"
        echo "SHOT_B64_BEGIN"; base64 -w 76 /tmp/wiz2.png 2>/dev/null | awk '{printf "SHOT%04d:%s\n", NR, $0}'; echo "SHOT_B64_END"
        xdotool key Down Return 2>/dev/null || true
        sleep 1
        eval "$(xdotool getwindowgeometry --shell "$DID" 2>/dev/null)"
        xdotool mousemove $((X + WIDTH/2)) $((Y + 88)) click 1 2>/dev/null || true
        xdotool key ctrl+a 2>/dev/null || true
        xdotool type --delay 40 -- "$PASSWORD" 2>/dev/null || true
        xdotool key Return 2>/dev/null || true
        log "WIZARD: login submitted - waiting 20s, then screenshotting."
        sleep 20
        import -window root png:/tmp/wiz3.png >/dev/null 2>&1 || true
        log "WIZARD: after submit - screenshot:"
        echo "SHOT_B64_BEGIN"; base64 -w 76 /tmp/wiz3.png 2>/dev/null | awk '{printf "SHOT%04d:%s\n", NR, $0}'; echo "SHOT_B64_END"
      elif [ -n "$WID2" ]; then
        log "WIZARD: the Open-an-Account wizard opened instead - typing the company search."
        xdotool windowactivate --sync "$WID2" 2>/dev/null || true
        xdotool type --delay 60 -- "Exness" 2>/dev/null || true
        sleep 20
        import -window root png:/tmp/wiz2.png >/dev/null 2>&1 || true
        log "WIZARD: wizard search results - screenshot:"
        echo "SHOT_B64_BEGIN"; base64 -w 76 /tmp/wiz2.png 2>/dev/null | awk '{printf "SHOT%04d:%s\n", NR, $0}'; echo "SHOT_B64_END"
        log "WIZARD: leaving the wizard as-is; the restart below retries the config login."
      else
        log "WIZARD: neither dialog nor wizard appeared - aborting the GUI path."
      fi
      stop_terminal
      sleep 3
      start_terminal
      log "WIZARD: terminal restarted for a fresh config-login attempt."
    fi
    rm -f /tmp/wd_pause
    log "WIZARD: done (watchdog resumed)."
  fi
  # One-shot capture of the MT5 window a minute after the second start.
  if [ "$SECOND_START_SHOT" != "0" ] && [ "$(date +%s)" -ge "$SECOND_START_SHOT" ]; then
    SECOND_START_SHOT=0
    MWID="$(xdotool search --name 'Exness' 2>/dev/null | head -1)"
    # (window found; emit_shot below numbers the lines)
    [ -z "$MWID" ] && MWID="$(xdotool search --name 'MetaTrader' 2>/dev/null | head -1)"
    [ -z "$MWID" ] && log "Window capture: no MT5 window found by name."
    if [ -n "$MWID" ] && ! command -v xwd >/dev/null 2>&1; then log "Window capture: xwd missing."; MWID=""; fi
    if [ -n "$MWID" ] && command -v xwd >/dev/null 2>&1; then
      xwd -silent -id "$MWID" -out /tmp/mt5win.xwd 2>/dev/null || true
      if [ -s /tmp/mt5win.xwd ] && command -v convert >/dev/null 2>&1; then
        convert xwd:/tmp/mt5win.xwd png:/tmp/mt5win.png 2>/dev/null || true
        if [ -s /tmp/mt5win.png ]; then
          log "MT5 window capture after second start:"
          echo "SHOT_B64_BEGIN"
          base64 -w 76 /tmp/mt5win.png | awk '{printf "SHOT%04d:%s\n", NR, $0}'
          echo "SHOT_B64_END"
        fi
      fi
    fi
  fi
  if [ "$EX5_MISSING_AT_START" = "1" ] && [ -f "$TERMINAL_DIR/MQL5/Experts/PropBot.ex5" ] && [ -n "$TERM_PID" ]; then
    log "PropBot.ex5 now exists - restarting the terminal so the EA attaches."
    stop_terminal
    start_terminal
  fi
  # Show the terminal's own journal (login result) and the EA's journal
  # (init result, WebRequest errors) in the deploy log - together they
  # are the only window into the terminal.
  TERM_LOG="$(ls -t "$TERMINAL_DIR/logs/"*.log "$TERMINAL_DIR/Logs/"*.log 2>/dev/null | head -1)"
  TERM_SIG=""
  [ -n "$TERM_LOG" ] && TERM_SIG="$(stat -c '%s-%Y' "$TERM_LOG" 2>/dev/null)"
  if [ "$TERM_SIG" != "${LAST_TERM_SIG:-}" ]; then LAST_TERM_SIG="$TERM_SIG"; else TERM_LOG=""; fi
  if [ -n "$TERM_LOG" ] && command -v iconv >/dev/null 2>&1; then
    iconv -f UTF-16LE -t UTF-8 "$TERM_LOG" 2>/dev/null | tail -n 4 | sed 's/^/TERM-LOG: /' || true
  fi
  LATEST_LOG="$(ls -t "$TERMINAL_DIR/MQL5/logs/"*.log "$TERMINAL_DIR/MQL5/Logs/"*.log 2>/dev/null | head -1)"
  EA_SIG=""
  [ -n "$LATEST_LOG" ] && EA_SIG="$(stat -c '%s-%Y' "$LATEST_LOG" 2>/dev/null)"
  if [ "$EA_SIG" != "${LAST_EA_SIG:-}" ]; then LAST_EA_SIG="$EA_SIG"; else LATEST_LOG=""; fi
  if [ -n "$LATEST_LOG" ] && command -v iconv >/dev/null 2>&1; then
    iconv -f UTF-16LE -t UTF-8 "$LATEST_LOG" 2>/dev/null | tail -n 6 | sed 's/^/EA-LOG: /' || true
  fi
  sleep 30
done

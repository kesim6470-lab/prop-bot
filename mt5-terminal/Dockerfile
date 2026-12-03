# PropBot MT5 terminal — headless MetaTrader 5 under Wine, for Railway.
#
# Build context = THIS folder (Railway service Root Directory =
# "mt5-terminal"). The PropBot EA source is vendored next to this file as
# PropBot.mq5 (a copy of ../ea/PropBot.mq5 — keep them in sync).
#
# DESIGN (changed 2026-12-03 after 5 failed builds + multi-agent
# research): the image contains ONLY Ubuntu + Wine + tools. MT5 itself
# is installed by the entrypoint on FIRST CONTAINER BOOT into the
# persistent /data volume. Every maintained MT5-in-Docker project
# (gmag11, hudsonventura, marlonsc, tradia) installs at runtime, not at
# build time: BuildKit steps have no long-lived display, no real user
# session and step timeouts, which broke the GUI installer five
# different ways (VOLUME rejection, wineboot -w hang, download race,
# XDG red herring, stale X locks, nodrv_CreateWindow). At runtime the
# entrypoint supervises Xvfb itself, installs Wine Mono, runs
# `wine mt5setup.exe /auto`, and only then starts the supervisor loop.

FROM ubuntu:22.04

ENV DEBIAN_FRONTEND=noninteractive \
    WINEARCH=win64 \
    WINEDEBUG=-all \
    WINEPREFIX=/opt/mt5/wineprefix \
    DISPLAY=:99 \
    XDG_RUNTIME_DIR=/tmp/runtime-root

# --- Wine (STAGING, latest) + virtual display + helpers ------------------
# Wine branch/generation is THE critical variable for MT5: current MT5
# builds (6266+) strengthened their Themida-class anti-debug check, and
# it false-triggers on OLD Wine (8.x, 10.x - even 11.0 stable) with the
# dialog "A debugger has been found running in your system..." - after
# which the program exits by design. Every verified working setup runs
# Wine 11.x STAGING: MetaQuotes' own official Linux script installs
# winehq-staging, hudsonventura's image runs wine-11.2 (Staging), and
# A/B reports show the current installer blocked on stable but opening
# normally on staging. (Rounds 4-8 here had it backwards: 8.0.2 stable
# let the INSTALLER finish but the TERMINAL died on the dialog.)
RUN dpkg --add-architecture i386 \
 && apt-get update \
 && apt-get install -y --no-install-recommends \
      ca-certificates wget gnupg xvfb x11vnc cabextract unzip fonts-liberation \
      curl jq file x11-utils x11-apps xdotool openbox xfonts-base libvulkan1 procps imagemagick \
 && mkdir -pm755 /etc/apt/keyrings \
 && wget -O /etc/apt/keyrings/winehq-archive.key https://dl.winehq.org/wine-builds/winehq.key \
 && wget -NP /etc/apt/sources.list.d/ https://dl.winehq.org/wine-builds/ubuntu/dists/jammy/winehq-jammy.sources \
 && apt-get update \
 && apt-get install -y --install-recommends winehq-staging wine-staging wine-staging-amd64 wine-staging-i386 \
 && (wine64 --version || wine --version) \
 && rm -rf /var/lib/apt/lists/*

WORKDIR /opt/mt5

# --- App files --------------------------------------------------------------
# No Wine prefix is created here and MT5 is NOT installed here — the
# entrypoint does both on first boot, into the /data volume.
COPY entrypoint.sh /opt/mt5/entrypoint.sh
COPY startup.ini.template /opt/mt5/startup.ini.template
COPY PropBot.mq5 /opt/mt5/PropBot.mq5
COPY servers.dat /opt/mt5/servers.dat
RUN chmod +x /opt/mt5/entrypoint.sh \
 && mkdir -p /tmp/runtime-root && chmod 700 /tmp/runtime-root

# NOTE: no Dockerfile VOLUME instruction — Railway rejects it; the /data
# persistence comes from the Railway Volume attached to the service.

ENTRYPOINT ["/opt/mt5/entrypoint.sh"]

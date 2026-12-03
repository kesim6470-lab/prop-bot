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

# --- Wine (PINNED 8.0.2) + virtual display + helpers -----------------------
# Wine is pinned to 8.0.2, the generation every working MT5 image
# effectively runs: under Wine 11 the MT5 installer trips its own
# anti-debug protection and blocks forever on a hidden dialog -
# "A debugger has been found running in your system. Please, unload it
# from memory and restart the program." (captured via +msgbox tracing,
# 2026-12-03). Do not unpin without re-testing the installer.
RUN dpkg --add-architecture i386 \
 && apt-get update \
 && apt-get install -y --no-install-recommends \
      ca-certificates wget gnupg xvfb x11vnc cabextract unzip fonts-liberation \
      curl jq file x11-utils xdotool openbox xfonts-base libvulkan1 procps imagemagick \
 && mkdir -pm755 /etc/apt/keyrings \
 && wget -O /etc/apt/keyrings/winehq-archive.key https://dl.winehq.org/wine-builds/winehq.key \
 && wget -NP /etc/apt/sources.list.d/ https://dl.winehq.org/wine-builds/ubuntu/dists/jammy/winehq-jammy.sources \
 && apt-get update \
 && apt-get install -y --install-recommends winehq-stable=8.0.2~jammy-1 wine-stable=8.0.2~jammy-1 wine-stable-amd64=8.0.2~jammy-1 wine-stable-i386=8.0.2~jammy-1 \
 && wine64 --version \
 && rm -rf /var/lib/apt/lists/*

WORKDIR /opt/mt5

# --- App files --------------------------------------------------------------
# No Wine prefix is created here and MT5 is NOT installed here — the
# entrypoint does both on first boot, into the /data volume.
COPY entrypoint.sh /opt/mt5/entrypoint.sh
COPY startup.ini.template /opt/mt5/startup.ini.template
COPY PropBot.mq5 /opt/mt5/PropBot.mq5
RUN chmod +x /opt/mt5/entrypoint.sh \
 && mkdir -p /tmp/runtime-root && chmod 700 /tmp/runtime-root

# NOTE: no Dockerfile VOLUME instruction — Railway rejects it; the /data
# persistence comes from the Railway Volume attached to the service.

ENTRYPOINT ["/opt/mt5/entrypoint.sh"]

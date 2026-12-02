# PropBot — MT5 terminal service (headless MT5 on Railway via Wine)

Runs the real MetaTrader 5 Windows terminal inside a Linux container using
Wine + a virtual display (Xvfb), so the PropBot EA can trade 24/7 next to
the backend. Prepared files only so far — **not yet deployed**, and the
unverified points below are honest: they can only be proven on a first
real build/deploy.

```
MT5 terminal (this service, Wine) ──HTTPS──▶ PropBot backend (Railway)
        │  EA: PropBot.mq5                    https://prop-bot-production-16a20bde.up.railway.app
        └─ trades the MT5 account logged in on this terminal
```

## Files

| File | What it is |
|---|---|
| `Dockerfile` | Ubuntu 22.04 + winehq-stable + Xvfb; installs MT5 from MetaQuotes' official `mt5setup.exe` (the same installer their official Linux script `mt5linux.sh` downloads) into a Wine prefix at build time; copies + tries to compile the EA. |
| `PropBot.mq5` | Vendored copy of `../ea/PropBot.mq5`. **Keep in sync** with the original — the Docker build context is this folder, so the build cannot reach `../ea/`. |
| `entrypoint.sh` | Container start: persist prefix on `/data`, start Xvfb (+ optional VNC), generate EA preset + `startup.ini` from env vars, run the terminal in `/portable` mode in a restart loop. |
| `startup.ini.template` | `[Common]` auto-login + `[StartUp]` chart/EA template with `__PLACEHOLDERS__`. Contains **no credentials**. |

## How the EA is wired

From `ea/PropBot.mq5` (real input names):

- `InpBackendURL` — backend base URL, no trailing slash
- `InpApiKey` — sent as the `X-API-Key` header (must equal the backend's `BOT_API_KEY`)
- `InpTelemetrySeconds` — 60

`entrypoint.sh` writes these into `MQL5/Presets/PropBot.set`, and
`startup.ini` attaches `Experts\PropBot` with that preset to a
`XAUUSD` / `M15` chart at terminal start. The EA calls
`POST {InpBackendURL}/api/telemetry` and `/api/trades`, and polls its
remote config from the backend.

## Deploy on Railway

1. In the existing project **splendid-embrace**, add a **new service**
   from the GitHub repo `kesim6470-lab/prop-bot`.
2. Service settings → **Root Directory: `mt5-terminal`** (it builds the
   Dockerfile there). No build/start command needed — Docker handles it.
3. Add a **Volume** mounted at **`/data`** (2–5 GB is plenty). This is
   what makes it work: on first boot the entrypoint copies the whole Wine
   prefix + MT5 install onto `/data` and runs from there, so the account
   login, terminal settings (incl. the WebRequest whitelist), charts and
   the compiled EA all survive redeploys and restarts.
4. Set the environment variables (below) and deploy.
5. Watch the deploy logs for `PropBot.ex5 compiled OK` (or the compile
   warning) and the service logs for `Starting MT5 terminal`.

### Environment variables

| Variable | Required | Notes |
|---|---|---|
| _(MT5 connection)_ | — | **Not env vars.** The owner enters the real MT5 login ID + password + broker server on the dashboard's in-page MT5 login form. The backend stores the password Fernet-encrypted; this service polls `GET /api/terminal/config` (EA-key auth) every 30s and (re)starts the terminal with whatever connection is saved there. Disconnect on the dashboard = terminal stops on its next poll. |
| `BACKEND_URL` | optional | Defaults to the live backend `https://prop-bot-production-16a20bde.up.railway.app`. |
| `BOT_API_KEY` | yes | Must match the `BOT_API_KEY` set on the backend `prop-bot` service. Without it the EA gets 401s and no telemetry lands. |
| `MT5_SYMBOL` | optional | Default `XAUUSD`. Broker symbol names differ (`XAUUSDm`, `GOLD`, …) — set the broker's exact XAUUSD symbol or the chart/EA will sit idle. |
| `MT5_PERIOD` | optional | Default `M15`. |
| `VNC_PASSWORD` | optional | If set, starts x11vnc on port 5900 for one-time GUI steps (see below). On Railway you'd also need a TCP proxy/domain for port 5900 to reach it. |

## One-time manual step: WebRequest whitelist (important)

The EA's backend calls are blocked by MT5 (error **4014**) until the
backend URL is whitelisted — this is a terminal setting, not something an
EA or startup config can set for itself:

1. Connect to the terminal GUI once (VNC — set `VNC_PASSWORD` and expose
   port 5900, or run the same image locally with `docker run -p 5900:5900`).
2. In MT5: **Tools → Options → Expert Advisors** → tick
   **"Allow WebRequest for listed URL"** → add exactly:
   `https://prop-bot-production-16a20bde.up.railway.app` (no trailing slash)
   → also make sure **"Allow algorithmic trading"** is on and the
   toolbar's **Algo Trading** button is enabled.
3. Close/restart the terminal cleanly once so MT5 flushes its settings.
   Because the terminal runs `/portable` and its whole data folder lives
   on the `/data` volume, the whitelist and login persist from then on.

How you know it worked: the EA's Experts/Journal log stops showing 4014,
telemetry appears in the backend, and the account flips to **LIVE** on
the dashboard (https://prop-bot-beryl.vercel.app).

If `PropBot.ex5` failed to compile during the build (see the build log),
compile it in that same VNC session: open MetaEditor, open
`MQL5/Experts/PropBot.mq5`, press **F7**. The `.ex5` lands on the volume
and persists. The entrypoint also retries the compile on every boot while
the `.ex5` is missing.

## Known limits — read before trusting it with a real account

- **Money/credit:** this service runs 24/7 and MT5+Wine is heavy
  (~1–2 GB RAM). On the current Railway **trial** (~$4.50 credit,
  ~21 days from Dec 3) it will burn the remaining credit much faster, and
  **everything stops when the credit ends (~Dec 23)** unless the plan is
  upgraded. A always-on MT5 really wants a paid plan or a small Windows
  VPS / MQL5 VPS.
- **Demo first.** Boss's standing rule: validate the whole chain on the
  Exness **demo** account (login → EA LIVE on dashboard → a test trade →
  kill switch from the dashboard) before any prop-firm account.
- **Restarts:** Railway can restart/redeploy the service at any time.
  State survives (volume), and the entrypoint relaunches the terminal in
  a loop, but while the terminal is down the EA is not trading and the
  dashboard shows the account OFFLINE after ~4 minutes. MT5's own
  reconnect handles brief network drops.
- **Performance:** Wine MT5 on a small shared CPU is slower than native
  Windows; fine for an M15 EA polling every 60 s, not for tick scalping.
- **Symbol naming:** `XAUUSD` vs `XAUUSDm` etc. differs per broker — the
  EA's spread filter was tuned for XAUUSDm-style points. Wrong symbol =
  silent no-trade.

## Not verified yet (needs the first real build/deploy)

Prepared and checked locally: file layout, EA input names read from the
source, `bash -n` syntax on `entrypoint.sh`. **Not** verifiable without
building/deploying, so treat the first deploy as a supervised test:

- Whether `mt5setup.exe` completes fully unattended under Xvfb at image
  build time (the Dockerfile polls for `terminal64.exe` for up to
  10 minutes and fails the build if it never appears).
- Whether MetaEditor compiles the EA headlessly (build + entrypoint both
  treat it as best-effort with the VNC fallback above).
- Whether MT5 reads the generated UTF-16LE `startup.ini` + `.set` preset
  exactly as expected (auto-login + EA auto-attach on the right chart).
- The exact on-disk persistence of the WebRequest whitelist after the
  one-time GUI step (expected to persist with the portable data folder on
  `/data`; confirm the EA stays unblocked across one manual redeploy).

## Local smoke test (optional, before deploying)

```bash
cd mt5-terminal
docker build -t propbot-mt5 .
docker run --rm -p 5900:5900 \
  -e MT5_LOGIN=... -e MT5_PASSWORD=... -e MT5_SERVER=Exness-MT5Trial9 \
  -e BOT_API_KEY=... -e VNC_PASSWORD=... \
  -v propbot-mt5-data:/data propbot-mt5
```

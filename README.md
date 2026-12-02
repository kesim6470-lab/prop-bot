# PropBot — Prop-Firm Trading Bot

An autonomous XAUUSD trading system built for **prop-firm challenge accounts**
(the free promo accounts new firms hand out at launch). Boss hands over a new
account once; the bot logs in, trades, and protects the account by itself.

## Architecture

```
MT5 terminal + PropBot EA  ⇄  Python backend (Render)  ⇄  React dashboard (Vercel)
   executes trades,             brain / records:             monitoring + remote
   enforces ALL firm            telemetry, trades,           control: status,
   rules locally                account config, kill switch  limits, kill switch
```

| Part      | Folder      | Language / stack                       |
| --------- | ----------- | -------------------------------------- |
| Executor  | `ea/`       | MQL5 (native MT5 language, no DLLs)    |
| Backend   | `backend/`  | Python 3 + FastAPI + SQLAlchemy      |
| Dashboard | `frontend/` | TypeScript (strict) + React + Vite   |

## Strategy (EA)

**Selective — A-grade setups only.** Every gate must pass; if any one fails,
the signal is skipped. Quality over quantity: some days have zero trades, and
that is correct behaviour.

1. **Trend alignment** — fast EMA above slow EMA (long) or below (short) on
   the entry timeframe (default M15).
2. **Pullback-and-resume confirmation** — price pulls back to/through the fast
   EMA, then a candle closes back in the trend direction.
3. **ADX strength** — ADX ≥ `InpAdxMin` (default 21) on the entry timeframe:
   no trading in directionless chop.
4. **ATR range** — ATR must sit inside [`InpAtrMinPoints`, `InpAtrMaxPoints`]:
   below = dead/choppy market, above = explosive/news-blown conditions.
5. **Spread + hours** — spread ≤ `InpMaxSpreadPoints`, inside the configured
   trading window (default 08:00–21:00 server time).

**No hesitation:** when all gates pass on the confirmation candle's close,
the order is sent on that same first tick of the new bar — no extra waiting
bars, no second confirmation.

**Precise calculation before every order:**

- Lot size from risk % of balance and the exact SL distance, using the
  symbol's `SYMBOL_TRADE_TICK_VALUE` / `SYMBOL_TRADE_TICK_SIZE`.
- Rounded **down** to the symbol's volume step (never risks more than the
  configured %); if even the minimum lot would exceed the risk budget, the
  trade is skipped. Clamped to the symbol's max volume.
- Required margin verified with `OrderCalcMargin` before sending; the order
  is skipped if free margin is insufficient.
- SL distance widened to the broker's `SYMBOL_TRADE_STOPS_LEVEL` when needed
  so SL/TP placement is always valid.
- SL = ATR × `InpAtrSlMult` (default 1.5), TP = SL × `InpRewardRisk`
  (default 1.5). One position per symbol at a time, max trades/day cap.

## Firm-rule protection (risk engine — local, always on)

These limits live **inside the EA** and are enforced on every tick, even if
the backend is asleep or unreachable:

- **Daily loss** (`InpDailyLossPct`, default 5% of day-start balance): on
  breach, all bot positions are closed and trading locks until the next day.
- **Max drawdown** (`InpMaxDrawdownPct`, default 10% from the equity peak):
  on breach, all bot positions are closed and trading locks until manually
  reset (set terminal Global Variable `PB_<login>_<symbol>_resetDD` to 1).
- Day-start balance, equity peak, trades-today and lock state are persisted
  in MT5 Global Variables, so a terminal restart never resets the counters.
- The backend can override risk %, daily loss % and max DD % remotely, and
  can stop one account (`enabled = off`) or trigger the **kill switch**
  (close everything + stop) from the dashboard.

## Setup

### 1. Backend (Render)

1. Push this repo to GitHub (handled by the parent agent / Boss).
2. On Render: **New → Web Service**, connect the repo, root directory
   `backend/` (or use `backend/render.yaml` as a Blueprint).
   - Build: `pip install -r requirements.txt`
   - Start: `uvicorn app:app --host 0.0.0.0 --port $PORT`
3. Create the Postgres database **propbot-db** (Render dashboard) and set
   environment variables on the web service:
   - `DATABASE_URL` — the **Internal Database URL** of propbot-db
   - `BOT_API_KEY` — a secret you invent; must match the EA's `InpApiKey`
   - `DASHBOARD_TOKEN` — a secret you invent; must match the dashboard config
4. Check `https://<your-service>.onrender.com/health` → `{"ok": true}`.

Local development: without `DATABASE_URL` the backend uses a SQLite file.
Run the end-to-end smoke test with `python backend/test_smoke.py`.

> Render free tier sleeps when idle. That is safe by design: the EA keeps
> trading and enforcing limits locally; telemetry simply resumes when the
> backend wakes (the EA polls every 60 s by default).

### 2. Dashboard (Vercel)

1. Import the repo on Vercel, set **Root Directory = `frontend/`**
   (framework preset: Vite).
2. Edit `frontend/public/config.js` (before or after deploy — it is a
   static file):
   - `BACKEND_URL` — the Render service URL
   - `DASHBOARD_TOKEN` — same value as the backend env var
3. Open the Vercel URL: account cards, positions, trades, settings and the
   kill switch. It refreshes every 10 seconds.

### 3. MT5 terminal + EA

1. Log the terminal into the prop-firm account (login + **master** password
   + server). Tick **"Save password"** — the terminal then re-logs-in by
   itself after any restart, and the EA trades fully autonomously.
2. **Tools → Options → Expert Advisors** → tick
   *"Allow WebRequest for listed URL"* and add the backend URL
   (e.g. `https://prop-bot-backend.onrender.com`). Without this step the EA
   prints error **4014** in the Journal and cannot reach the backend.
3. Compile `ea/PropBot.mq5` in MetaEditor (F7) — compilation happens there;
   it cannot be compiled outside MT5. Copy the `.ex5` (or the `.mq5`) into
   `MQL5/Experts/`.
4. Open the **XAUUSD** chart (the firm's symbol, e.g. `XAUUSDm`), attach
   PropBot, set inputs:
   - `InpBackendURL` — the Render URL (no trailing slash)
   - `InpApiKey` — same as the backend's `BOT_API_KEY`
   - Risk inputs to match the firm's rules (defaults: 0.5% risk, 5% daily,
     10% max DD).
5. Enable **Algo Trading**. The account appears on the dashboard within a
   minute (first telemetry).

**MQL5 Virtual Hosting note:** the EA uses no DLLs, so it can be migrated
to MT5's built-in VPS (right-click the account in Navigator → *Migrate to
Virtual Hosting*) — the standard way to keep the terminal running 24/7.

### Handing over a new prop account (Boss's flow)

1. Register the free promo account at the new firm; get the MT5 **login,
   master password and server name**.
2. Enter them once in the terminal (step 3.1 above) — or send them to be
   entered. That is the only manual step.
3. From there the bot logs in by itself, trades by itself, and stops by
   itself at the firm's limits. Watch it on the dashboard.

## API contract (shared by EA, backend, dashboard)

| Endpoint                        | Who       | Auth                    |
| ------------------------------- | --------- | ----------------------- |
| `POST /api/telemetry`           | EA        | `X-API-Key`             |
| `POST /api/trades`              | EA        | `X-API-Key`             |
| `GET /api/accounts/{login}/config` | EA     | `X-API-Key`             |
| `POST /api/accounts`            | Dashboard | `Bearer DASHBOARD_TOKEN` |
| `POST /api/accounts/{login}/kill` | Dashboard | `Bearer DASHBOARD_TOKEN` |
| `GET /api/dashboard`            | Dashboard | `Bearer DASHBOARD_TOKEN` |
| `GET /health`                   | anyone    | —                       |

## Safety notes

- No real credentials are stored in this repo — API keys are placeholders
  and live only in Render env vars, the EA inputs and `config.js`.
- The EA only ever manages **its own** positions (magic number
  `InpMagic`, default 770077) on the chart symbol.
- A bot does not guarantee passing a challenge: most automated strategies
  fail drawdown rules over time. The risk engine's job is to make the
  account die slowly or not at all — size risk accordingly.

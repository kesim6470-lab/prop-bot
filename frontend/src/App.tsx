/**
 * PropBot dashboard — monitoring + remote control for the prop-firm EAs.
 *
 * Polls GET /api/dashboard every 5 seconds. Shows a live connection bar,
 * one card per account (stat tiles, equity chart, challenge progress bars
 * for the profit target / daily loss / drawdown limits, status), all open
 * positions, recent closed trades, per-account parameter editing and a
 * two-step kill switch. On a transient fetch error the last good data
 * stays on screen.
 */

import { useCallback, useEffect, useState } from "react";
import {
  clearSession,
  disconnectTerminal,
  fetchAuthStatus,
  fetchDashboard,
  fetchTerminalStatus,
  getSessionToken,
  getSessionUser,
  killAccount,
  login,
  saveAccount,
  saveTerminalCredentials,
  setupLogin,
} from "./api";
import type { TerminalStatus } from "./api";
import type {
  Account,
  DashboardData,
  HistoryPoint,
  Position,
  Trade,
} from "./types";

const POLL_MS = 5_000;
const LIVE_AFTER_SECONDS = 150; // telemetry fresher than this = LIVE dot
const DEFAULT_DAILY_LIMIT = 5; // matches the EA defaults when no override is set
const DEFAULT_DD_LIMIT = 10;
const DEFAULT_TARGET = 10;

function money(v: number): string {
  return v.toLocaleString("en-US", {
    minimumFractionDigits: 2,
    maximumFractionDigits: 2,
  });
}

function pct(v: number): string {
  return `${v >= 0 ? "+" : ""}${v.toFixed(2)}%`;
}

function timeAgo(ageSeconds: number): string {
  if (ageSeconds < 90) return "just now";
  if (ageSeconds < 3600) return `${Math.floor(ageSeconds / 60)} min ago`;
  return `${Math.floor(ageSeconds / 3600)} h ago`;
}

/** "12s ago" / "3 min ago" for the connection bar. */
function agoText(ageSeconds: number): string {
  if (ageSeconds < 60) return `${Math.max(0, Math.floor(ageSeconds))}s ago`;
  return timeAgo(ageSeconds);
}

function clampPct(v: number): number {
  return Math.max(0, Math.min(v, 100));
}

/**
 * Challenge-style progress bar.
 * tone "risk":   fill is the share of a loss limit used — green, turning
 *                amber at 70% and red at 90%.
 * tone "target": fill is progress toward the profit target — gold, green
 *                once complete.
 */
function ProgressBar({
  label,
  valueText,
  usedPct,
  tone,
}: {
  label: string;
  valueText: string;
  usedPct: number;
  tone: "risk" | "target";
}) {
  const color =
    tone === "target"
      ? usedPct >= 100
        ? "var(--green)"
        : "var(--gold)"
      : usedPct >= 90
        ? "var(--red)"
        : usedPct >= 70
          ? "var(--gold)"
          : "var(--green)";
  return (
    <div className="limit-row">
      <div className="limit-head">
        <span>{label}</span>
        <span className="limit-val">{valueText}</span>
      </div>
      <div className="limit-track">
        <div
          className="limit-fill"
          style={{ width: `${clampPct(usedPct)}%`, background: color }}
        />
      </div>
    </div>
  );
}

/**
 * Hand-rolled SVG equity/balance chart — no chart library, so the bundle
 * stays light. Renders a placeholder until at least two points exist.
 */
function EquityChart({ history }: { history: HistoryPoint[] }) {
  if (history.length < 2) {
    return (
      <div className="chart-placeholder">
        Waiting for data — the chart draws itself once the terminal has
        reported a few times.
      </div>
    );
  }
  const W = 640;
  const H = 190;
  const PAD_X = 6;
  const PAD_TOP = 10;
  const PAD_BOTTOM = 8;
  let min = Infinity;
  let max = -Infinity;
  for (const p of history) {
    min = Math.min(min, p.balance, p.equity);
    max = Math.max(max, p.balance, p.equity);
  }
  if (max - min < 1e-9) {
    max += 0.5;
    min -= 0.5;
  }
  const labelMin = min;
  const labelMax = max;
  const pad = (max - min) * 0.08;
  max += pad;
  min -= pad;
  const x = (i: number): number =>
    PAD_X + (i / (history.length - 1)) * (W - PAD_X * 2);
  const y = (v: number): number =>
    PAD_TOP + (1 - (v - min) / (max - min)) * (H - PAD_TOP - PAD_BOTTOM);
  const line = (key: "balance" | "equity"): string =>
    history.map((p, i) => `${x(i).toFixed(1)},${y(p[key]).toFixed(1)}`).join(" ");
  const area =
    `${PAD_X},${(H - PAD_BOTTOM).toFixed(1)} ` +
    line("equity") +
    ` ${(W - PAD_X).toFixed(1)},${(H - PAD_BOTTOM).toFixed(1)}`;
  const last = history[history.length - 1];
  return (
    <div className="chart-wrap">
      <svg
        className="chart"
        viewBox={`0 0 ${W} ${H}`}
        preserveAspectRatio="none"
        role="img"
        aria-label="Balance and equity history"
      >
        <polygon points={area} className="chart-area" />
        <polyline
          points={line("balance")}
          className="chart-line-balance"
          vectorEffect="non-scaling-stroke"
        />
        <polyline
          points={line("equity")}
          className="chart-line-equity"
          vectorEffect="non-scaling-stroke"
        />
      </svg>
      <div className="chart-legend">
        <span>
          <i className="swatch swatch-equity" /> Equity {money(last.equity)}
        </span>
        <span>
          <i className="swatch swatch-balance" /> Balance {money(last.balance)}
        </span>
        <span className="chart-range">
          {money(labelMin)} – {money(labelMax)}
        </span>
      </div>
    </div>
  );
}

/**
 * Header connection bar: the stored MT5 connection (from
 * /api/terminal/status) merged with the live telemetry state.
 */
function ConnectionBar({
  term,
  accounts,
}: {
  term: TerminalStatus | null;
  accounts: Account[];
}) {
  const telemetries = accounts
    .map((a) => a.telemetry)
    .filter((t): t is NonNullable<typeof t> => t !== null);
  const freshest = telemetries.length
    ? Math.min(...telemetries.map((t) => t.age_seconds))
    : null;
  const anyLocked = accounts.some((a) => a.status === "LOCKED");
  const live = freshest !== null && freshest < LIVE_AFTER_SECONDS && !anyLocked;
  const state = anyLocked ? "locked" : live ? "live" : "offline";
  const stateText = anyLocked
    ? "LOCKED"
    : live
      ? "LIVE"
      : term?.configured
        ? "WAITING"
        : "OFFLINE";
  return (
    <div className="connbar">
      <span className={`dot dot-${state}`} />
      {term?.configured ? (
        <span className="connbar-main">
          MT5 <strong>{term.login}</strong> · {term.server}
        </span>
      ) : (
        <span className="connbar-main">MT5 terminal not connected</span>
      )}
      <span className={`connbar-state connbar-state-${state}`}>{stateText}</span>
      <span className="connbar-age">
        {freshest !== null
          ? `Last update ${agoText(freshest)}`
          : term?.configured
            ? "No report received yet"
            : ""}
      </span>
    </div>
  );
}

function SettingsForm({ account }: { account: Account }) {
  const [risk, setRisk] = useState<string>(account.risk_pct?.toString() ?? "");
  const [daily, setDaily] = useState<string>(account.daily_loss_pct?.toString() ?? "");
  const [maxDd, setMaxDd] = useState<string>(account.max_dd_pct?.toString() ?? "");
  const [target, setTarget] = useState<string>(
    account.profit_target_pct?.toString() ?? "",
  );
  const [enabled, setEnabled] = useState<boolean>(account.enabled);
  const [state, setState] = useState<"idle" | "saving" | "saved" | "error">("idle");

  const parse = (s: string): number | null => {
    const n = parseFloat(s);
    return Number.isFinite(n) ? n : null;
  };

  const onSave = async (): Promise<void> => {
    setState("saving");
    try {
      await saveAccount({
        login: account.login,
        server: account.server,
        firm: account.firm,
        label: account.label,
        enabled,
        kill_switch: account.kill_switch,
        risk_pct: parse(risk),
        daily_loss_pct: parse(daily),
        max_dd_pct: parse(maxDd),
        profit_target_pct: parse(target),
      });
      setState("saved");
      window.setTimeout(() => setState("idle"), 2500);
    } catch {
      setState("error");
    }
  };

  return (
    <div className="settings">
      <div className="settings-grid">
        <label>
          Risk % / trade
          <input
            type="number"
            step="0.1"
            min="0"
            value={risk}
            placeholder="EA default"
            onChange={(e) => setRisk(e.target.value)}
          />
        </label>
        <label>
          Daily loss %
          <input
            type="number"
            step="0.1"
            min="0"
            value={daily}
            placeholder="EA default"
            onChange={(e) => setDaily(e.target.value)}
          />
        </label>
        <label>
          Max drawdown %
          <input
            type="number"
            step="0.1"
            min="0"
            value={maxDd}
            placeholder="EA default"
            onChange={(e) => setMaxDd(e.target.value)}
          />
        </label>
        <label>
          Profit target %
          <input
            type="number"
            step="0.5"
            min="0"
            value={target}
            placeholder={String(DEFAULT_TARGET)}
            onChange={(e) => setTarget(e.target.value)}
          />
        </label>
        <label className="checkbox-label">
          <input
            type="checkbox"
            checked={enabled}
            onChange={(e) => setEnabled(e.target.checked)}
          />
          Enabled
        </label>
      </div>
      <button className="btn" onClick={() => void onSave()} disabled={state === "saving"}>
        {state === "saving"
          ? "Saving…"
          : state === "saved"
            ? "Saved ✓"
            : state === "error"
              ? "Save failed — retry"
              : "Save settings"}
      </button>
      <span className="hint">Empty = EA uses its local inputs.</span>
    </div>
  );
}

function Mt5ConnectForm({ onSaved }: { onSaved: () => void }) {
  const [loginId, setLoginId] = useState("");
  const [password, setPassword] = useState("");
  const [server, setServer] = useState("");
  const [firm, setFirm] = useState("");
  const [status, setStatus] = useState<{
    configured: boolean;
    login?: number;
    server?: string;
  } | null>(null);
  const [state, setState] = useState<"idle" | "saving" | "saved" | "error">("idle");

  const refreshStatus = useCallback(async (): Promise<void> => {
    try {
      setStatus(await fetchTerminalStatus());
    } catch {
      setStatus({ configured: false });
    }
  }, []);

  useEffect(() => {
    void refreshStatus();
  }, [refreshStatus]);

  const onSave = async (): Promise<void> => {
    const loginNum = parseInt(loginId, 10);
    if (!Number.isFinite(loginNum) || !password || !server.trim()) {
      setState("error");
      return;
    }
    setState("saving");
    try {
      await saveTerminalCredentials(loginNum, password, server.trim(), firm.trim());
      setPassword("");
      setState("saved");
      await refreshStatus();
      onSaved();
      window.setTimeout(() => setState("idle"), 2500);
    } catch {
      setState("error");
    }
  };

  const onDisconnect = async (): Promise<void> => {
    setState("saving");
    try {
      await disconnectTerminal();
      await refreshStatus();
      onSaved();
    } finally {
      setState("idle");
    }
  };

  return (
    <section className="panel connect-panel">
      <h2>Connect MT5 account — auto trading</h2>
      <p className="muted">
        Log in with your real MT5 account, the same as the MT5 app: login ID,
        password and broker server. The terminal on the server connects with
        these and the EA trades. Your password is stored encrypted on your
        own backend — only the terminal can read it, never the page.
      </p>
      {status?.configured && (
        <p className="connect-status">
          ✅ Connected account: <strong>{status.login}</strong> · {status.server}
          <span className="hint">
            The terminal logs in with this automatically. Enter new details
            below only to change the connection.
          </span>
        </p>
      )}
      <div className="connect-grid">
        <label>
          MT5 login ID
          <input
            type="number"
            value={loginId}
            placeholder={status?.configured ? String(status.login ?? "") : "e.g. 12345678"}
            onChange={(e) => setLoginId(e.target.value)}
          />
        </label>
        <label>
          MT5 password
          <input
            type="password"
            value={password}
            autoComplete="off"
            placeholder="Your MT5 account password"
            onChange={(e) => setPassword(e.target.value)}
          />
        </label>
        <label>
          Broker server
          <input
            type="text"
            value={server}
            placeholder={status?.configured ? status.server : "e.g. FTMO-Server, Exness-MT5Real"}
            onChange={(e) => setServer(e.target.value)}
          />
        </label>
        <label>
          Broker / firm <span className="hint">(optional)</span>
          <input
            type="text"
            value={firm}
            placeholder="e.g. FTMO, Exness"
            onChange={(e) => setFirm(e.target.value)}
          />
        </label>
      </div>
      <div className="connect-actions">
        <button
          className="btn"
          onClick={() => void onSave()}
          disabled={state === "saving" || !loginId || !password || !server}
        >
          {state === "saving"
            ? "Connecting…"
            : state === "saved"
              ? "Connected ✓"
              : state === "error"
                ? "Failed — check all three fields and retry"
                : status?.configured
                  ? "Update connection"
                  : "Connect account"}
        </button>
        {status?.configured && (
          <button
            className="btn btn-danger"
            onClick={() => void onDisconnect()}
            disabled={state === "saving"}
          >
            Disconnect
          </button>
        )}
      </div>
    </section>
  );
}

function AccountCard({
  account,
  waiting,
}: {
  account: Account;
  waiting: boolean;
}) {
  const [confirmKill, setConfirmKill] = useState(false);
  const [killBusy, setKillBusy] = useState(false);
  const t = account.telemetry;

  const onKill = async (): Promise<void> => {
    if (!confirmKill) {
      setConfirmKill(true);
      window.setTimeout(() => setConfirmKill(false), 4000);
      return;
    }
    setKillBusy(true);
    try {
      await killAccount(account.login);
      setConfirmKill(false);
    } finally {
      setKillBusy(false);
    }
  };

  const onReleaseKill = async (): Promise<void> => {
    setKillBusy(true);
    try {
      await saveAccount({
        login: account.login,
        server: account.server,
        firm: account.firm,
        label: account.label,
        enabled: account.enabled,
        kill_switch: false,
        risk_pct: account.risk_pct,
        daily_loss_pct: account.daily_loss_pct,
        max_dd_pct: account.max_dd_pct,
        profit_target_pct: account.profit_target_pct,
      });
    } finally {
      setKillBusy(false);
    }
  };

  return (
    <section className="card">
      <header className="card-head">
        <div>
          <div className="card-title">
            {account.label || `Account ${account.login}`}
          </div>
          <div className="card-sub">
            {account.login} · {account.firm || "—"} · {account.server || "—"}
          </div>
        </div>
        <span className={`badge badge-${account.status.toLowerCase()}`}>
          {account.status}
        </span>
      </header>

      {t ? (
        <>
          <div className="stats">
            <div>
              <span>Balance</span>
              <strong>{money(t.balance)}</strong>
            </div>
            <div>
              <span>Equity</span>
              <strong>{money(t.equity)}</strong>
            </div>
            <div>
              <span>Floating</span>
              <strong className={t.floating >= 0 ? "pos" : "neg"}>
                {money(t.floating)}
              </strong>
            </div>
            <div>
              <span>Daily P/L</span>
              <strong className={t.daily_pnl_pct >= 0 ? "pos" : "neg"}>
                {pct(t.daily_pnl_pct)}
              </strong>
            </div>
            <div>
              <span>Drawdown</span>
              <strong className={t.dd_pct >= 5 ? "neg" : ""}>
                {t.dd_pct.toFixed(2)}%
              </strong>
            </div>
          </div>
          <EquityChart history={account.history} />
          {(() => {
            const target = account.profit_target_pct ?? DEFAULT_TARGET;
            const startBalance =
              account.history.length > 0 ? account.history[0].balance : t.balance;
            const growthPct =
              startBalance > 0 ? ((t.equity - startBalance) / startBalance) * 100 : 0;
            const dailyLimit = account.daily_loss_pct ?? DEFAULT_DAILY_LIMIT;
            const dailyUsed =
              (Math.abs(Math.min(t.daily_pnl_pct, 0)) / Math.max(dailyLimit, 0.01)) *
              100;
            const ddLimit = account.max_dd_pct ?? DEFAULT_DD_LIMIT;
            const ddUsed = (t.dd_pct / Math.max(ddLimit, 0.01)) * 100;
            return (
              <div className="progress-block">
                <ProgressBar
                  label="Profit target"
                  valueText={`${pct(growthPct)} / ${target.toFixed(1)}%`}
                  usedPct={(growthPct / Math.max(target, 0.01)) * 100}
                  tone="target"
                />
                <ProgressBar
                  label="Daily loss used"
                  valueText={`${Math.abs(Math.min(t.daily_pnl_pct, 0)).toFixed(2)}% / ${dailyLimit.toFixed(1)}%`}
                  usedPct={dailyUsed}
                  tone="risk"
                />
                <ProgressBar
                  label="Drawdown used"
                  valueText={`${t.dd_pct.toFixed(2)}% / ${ddLimit.toFixed(1)}%`}
                  usedPct={ddUsed}
                  tone="risk"
                />
              </div>
            );
          })()}
          <div className="card-meta">
            {t.locked ? (
              <span className="neg">Locked: {t.lock_reason || "risk limit"}</span>
            ) : (
              <span>Running</span>
            )}
            <span>Updated {timeAgo(t.age_seconds)}</span>
          </div>
        </>
      ) : waiting ? (
        <div className="waiting-panel">
          <p>
            ✅ Connected — waiting for the terminal's first report…
          </p>
          <p className="muted">
            The terminal logs in with your saved MT5 connection
            automatically. Balance, equity and the chart appear here as soon
            as the first report lands — usually within a minute or two.
          </p>
        </div>
      ) : (
        <p className="muted">No telemetry yet — the EA has not reported in.</p>
      )}

      <div className="card-actions">
        {account.kill_switch ? (
          <button className="btn" onClick={() => void onReleaseKill()} disabled={killBusy}>
            {killBusy ? "Releasing…" : "⛔ Kill switch ON — tap to release"}
          </button>
        ) : (
          <button
            className={confirmKill ? "btn btn-danger-confirm" : "btn btn-danger"}
            onClick={() => void onKill()}
            disabled={killBusy}
          >
            {killBusy ? "Sending…" : confirmKill ? "Tap again to confirm KILL" : "Kill switch"}
          </button>
        )}
      </div>

      <SettingsForm account={account} />
    </section>
  );
}

function PositionsTable({ accounts }: { accounts: Account[] }) {
  const rows: { login: number; pos: Position }[] = [];
  for (const a of accounts) {
    for (const pos of a.positions) rows.push({ login: a.login, pos });
  }
  return (
    <section className="panel">
      <h2>Open positions ({rows.length})</h2>
      {rows.length === 0 ? (
        <p className="muted">No open positions.</p>
      ) : (
        <table>
          <thead>
            <tr>
              <th>Account</th>
              <th>Ticket</th>
              <th>Symbol</th>
              <th>Type</th>
              <th>Volume</th>
              <th>Open</th>
              <th>SL</th>
              <th>TP</th>
              <th>Profit</th>
            </tr>
          </thead>
          <tbody>
            {rows.map(({ login, pos }) => (
              <tr key={`${login}-${pos.ticket}`}>
                <td>{login}</td>
                <td>{pos.ticket}</td>
                <td>{pos.symbol}</td>
                <td className={pos.type === "buy" ? "pos" : "neg"}>{pos.type}</td>
                <td>{pos.volume.toFixed(2)}</td>
                <td>{pos.open_price.toFixed(2)}</td>
                <td>{pos.sl.toFixed(2)}</td>
                <td>{pos.tp.toFixed(2)}</td>
                <td className={pos.profit >= 0 ? "pos" : "neg"}>{money(pos.profit)}</td>
              </tr>
            ))}
          </tbody>
        </table>
      )}
    </section>
  );
}

function TradesTable({ trades }: { trades: Trade[] }) {
  return (
    <section className="panel">
      <h2>Recent closed trades ({trades.length})</h2>
      {trades.length === 0 ? (
        <p className="muted">No closed trades yet.</p>
      ) : (
        <table>
          <thead>
            <tr>
              <th>Account</th>
              <th>Ticket</th>
              <th>Symbol</th>
              <th>Type</th>
              <th>Volume</th>
              <th>Open</th>
              <th>Close</th>
              <th>Profit</th>
              <th>Closed</th>
            </tr>
          </thead>
          <tbody>
            {trades.map((t) => (
              <tr key={`${t.login}-${t.ticket}`}>
                <td>{t.login}</td>
                <td>{t.ticket}</td>
                <td>{t.symbol}</td>
                <td className={t.type === "buy" ? "pos" : "neg"}>{t.type}</td>
                <td>{t.volume.toFixed(2)}</td>
                <td>{t.open_price.toFixed(2)}</td>
                <td>{t.close_price.toFixed(2)}</td>
                <td className={t.profit >= 0 ? "pos" : "neg"}>{money(t.profit)}</td>
                <td>{t.close_ts ? new Date(t.close_ts).toLocaleString() : "—"}</td>
              </tr>
            ))}
          </tbody>
        </table>
      )}
    </section>
  );
}

function LoginPage({ onDone }: { onDone: () => void }) {
  const [configured, setConfigured] = useState<boolean | null>(null);
  const [userId, setUserId] = useState("");
  const [password, setPassword] = useState("");
  const [broker, setBroker] = useState("");
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);

  useEffect(() => {
    fetchAuthStatus()
      .then(setConfigured)
      .catch(() => setConfigured(true));
  }, []);

  const onSubmit = async (): Promise<void> => {
    setBusy(true);
    setError(null);
    try {
      if (configured) {
        await login(userId.trim(), password, broker.trim());
      } else {
        await setupLogin(userId.trim(), password, broker.trim());
      }
      onDone();
    } catch (e) {
      setError(e instanceof Error ? e.message : "Login failed — try again");
    } finally {
      setBusy(false);
    }
  };

  return (
    <div className="app">
      <header className="topbar">
        <div className="brand">
          Prop<span>Bot</span>
        </div>
      </header>
      <div className="login-wrap">
        <section className="card login-card">
          <h2 className="login-title">
            {configured === null
              ? "Loading…"
              : configured
                ? "Log in"
                : "Create your login"}
          </h2>
          <p className="muted">
            {configured
              ? "Enter your ID and password to open the dashboard."
              : "First time here: choose the ID and password you will use for this dashboard."}
          </p>
          <div className="login-form">
            <label>
              ID
              <input
                type="text"
                value={userId}
                autoComplete="username"
                placeholder="e.g. kesim"
                onChange={(e) => setUserId(e.target.value)}
              />
            </label>
            <label>
              Password
              <input
                type="password"
                value={password}
                autoComplete={configured ? "current-password" : "new-password"}
                placeholder={configured ? "Your password" : "At least 6 characters"}
                onChange={(e) => setPassword(e.target.value)}
                onKeyDown={(e) => {
                  if (e.key === "Enter" && userId && password) void onSubmit();
                }}
              />
            </label>
            <label>
              Broker / firm <span className="hint">(optional)</span>
              <input
                type="text"
                value={broker}
                placeholder="e.g. FTMO, Exness…"
                onChange={(e) => setBroker(e.target.value)}
              />
            </label>
            {error && <p className="neg">{error}</p>}
            <button
              className="btn login-btn"
              onClick={() => void onSubmit()}
              disabled={busy || !userId || !password || configured === null}
            >
              {busy ? "Please wait…" : configured ? "Log in" : "Create login & enter"}
            </button>
          </div>
        </section>
      </div>
    </div>
  );
}

export default function App() {
  const [authed, setAuthed] = useState<boolean>(() => getSessionToken() !== "");
  const [data, setData] = useState<DashboardData | null>(null);
  const [term, setTerm] = useState<TerminalStatus | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [updatedAt, setUpdatedAt] = useState<Date | null>(null);

  const load = useCallback(async (): Promise<void> => {
    // Terminal status is best-effort: a failure there must not blank the
    // dashboard, and a failed dashboard fetch keeps the last good data.
    try {
      setTerm(await fetchTerminalStatus());
    } catch {
      /* keep the previous connection state */
    }
    try {
      const d = await fetchDashboard();
      setData(d);
      setError(null);
      setUpdatedAt(new Date());
    } catch (e) {
      const msg = e instanceof Error ? e.message : "Failed to reach the backend";
      if (msg.startsWith("Backend 401")) {
        clearSession();
        setAuthed(false);
        return;
      }
      setError(msg);
    }
  }, []);

  useEffect(() => {
    if (!authed) return;
    void load();
    const id = window.setInterval(() => void load(), POLL_MS);
    return () => window.clearInterval(id);
  }, [authed, load]);

  if (!authed) {
    return <LoginPage onDone={() => setAuthed(true)} />;
  }

  const session = getSessionUser();
  const onLogout = (): void => {
    clearSession();
    setData(null);
    setTerm(null);
    setAuthed(false);
  };

  return (
    <div className="app">
      <header className="topbar">
        <div className="brand">
          Prop<span>Bot</span>
        </div>
        <div className="topbar-meta">
          {error ? (
            <span className="neg">⚠ {error}</span>
          ) : updatedAt ? (
            <span>Updated {updatedAt.toLocaleTimeString()} · refreshes every 5s</span>
          ) : (
            <span>Loading…</span>
          )}
          <span className="session-label">
            {session.userId}
            {session.broker ? ` · ${session.broker}` : ""}
          </span>
          <button className="btn btn-small" onClick={onLogout}>
            Log out
          </button>
        </div>
      </header>

      {data === null && !error && <p className="muted center">Loading dashboard…</p>}
      {data === null && error && (
        <p className="muted center">
          Could not load the dashboard. The backend may be waking up — it
          retries automatically every 5 seconds.
        </p>
      )}

      {data && (
        <>
          <ConnectionBar term={term} accounts={data.accounts} />
          <Mt5ConnectForm onSaved={() => void load()} />
          {data.accounts.length === 0 ? (
            <p className="muted center">
              No accounts connected yet. Connect one above — it appears here
              automatically, and turns LIVE when its EA starts reporting.
            </p>
          ) : (
            <div className="grid">
              {data.accounts.map((a) => (
                <AccountCard
                  key={a.login}
                  account={a}
                  waiting={Boolean(
                    term?.configured &&
                      term.login === a.login &&
                      a.telemetry === null,
                  )}
                />
              ))}
            </div>
          )}
          <PositionsTable accounts={data.accounts} />
          <TradesTable trades={data.recent_trades} />
        </>
      )}
    </div>
  );
}

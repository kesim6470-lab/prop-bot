/**
 * PropBot dashboard — monitoring + remote control for the prop-firm EAs.
 *
 * Polls GET /api/dashboard every 10 seconds. Shows one card per account
 * (balance, equity, daily P/L vs its limit, drawdown vs its max, status),
 * all open positions, recent closed trades, per-account parameter editing
 * and a two-step kill switch.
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
import type { Account, DashboardData, Position, Trade } from "./types";

const POLL_MS = 10_000;
const DEFAULT_DAILY_LIMIT = 5; // matches the EA defaults when no override is set
const DEFAULT_DD_LIMIT = 10;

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

/** Horizontal usage bar: value consumed out of a limit, colour-coded. */
function LimitBar({
  label,
  valuePct,
  limitPct,
  invert,
}: {
  label: string;
  valuePct: number;
  limitPct: number;
  invert?: boolean;
}) {
  const used = Math.min(Math.abs(valuePct) / Math.max(limitPct, 0.01), 1) * 100;
  const danger = used >= 80;
  const warn = used >= 50;
  const barColor = invert
    ? valuePct >= 0
      ? "var(--green)"
      : danger
        ? "var(--red)"
        : warn
          ? "var(--gold)"
          : "var(--green)"
    : danger
      ? "var(--red)"
      : warn
        ? "var(--gold)"
        : "var(--blue)";
  return (
    <div className="limit-row">
      <div className="limit-head">
        <span>{label}</span>
        <span className="limit-val">
          {pct(valuePct)} / {limitPct.toFixed(1)}%
        </span>
      </div>
      <div className="limit-track">
        <div className="limit-fill" style={{ width: `${used}%`, background: barColor }} />
      </div>
    </div>
  );
}

function SettingsForm({ account }: { account: Account }) {
  const [risk, setRisk] = useState<string>(account.risk_pct?.toString() ?? "");
  const [daily, setDaily] = useState<string>(account.daily_loss_pct?.toString() ?? "");
  const [maxDd, setMaxDd] = useState<string>(account.max_dd_pct?.toString() ?? "");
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

function AccountCard({ account }: { account: Account }) {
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
          </div>
          <LimitBar
            label="Daily P/L"
            valuePct={t.daily_pnl_pct}
            limitPct={account.daily_loss_pct ?? DEFAULT_DAILY_LIMIT}
            invert
          />
          <LimitBar
            label="Drawdown"
            valuePct={-t.dd_pct}
            limitPct={account.max_dd_pct ?? DEFAULT_DD_LIMIT}
          />
          <div className="card-meta">
            {t.locked ? (
              <span className="neg">Locked: {t.lock_reason || "risk limit"}</span>
            ) : (
              <span>Running</span>
            )}
            <span>Updated {timeAgo(t.age_seconds)}</span>
          </div>
        </>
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
  const [error, setError] = useState<string | null>(null);
  const [updatedAt, setUpdatedAt] = useState<Date | null>(null);

  const load = useCallback(async (): Promise<void> => {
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
            <span>Updated {updatedAt.toLocaleTimeString()} · refreshes every 10s</span>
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
          retries automatically every 10 seconds.
        </p>
      )}

      {data && (
        <>
          <Mt5ConnectForm onSaved={() => void load()} />
          {data.accounts.length === 0 ? (
            <p className="muted center">
              No accounts connected yet. Connect one above — it appears here
              automatically, and turns LIVE when its EA starts reporting.
            </p>
          ) : (
            <div className="grid">
              {data.accounts.map((a) => (
                <AccountCard key={a.login} account={a} />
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

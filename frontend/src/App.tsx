/**
 * PropBot dashboard — monitoring + remote control for the prop-firm EAs.
 *
 * Polls GET /api/dashboard every 10 seconds. Shows one card per account
 * (balance, equity, daily P/L vs its limit, drawdown vs its max, status),
 * all open positions, recent closed trades, per-account parameter editing
 * and a two-step kill switch.
 */

import { useCallback, useEffect, useState } from "react";
import { fetchDashboard, killAccount, saveAccount } from "./api";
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

export default function App() {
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
      setError(e instanceof Error ? e.message : "Failed to reach the backend");
    }
  }, []);

  useEffect(() => {
    void load();
    const id = window.setInterval(() => void load(), POLL_MS);
    return () => window.clearInterval(id);
  }, [load]);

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
        </div>
      </header>

      {data === null && !error && <p className="muted center">Loading dashboard…</p>}
      {data === null && error && (
        <p className="muted center">
          Could not load the dashboard. Check BACKEND_URL and DASHBOARD_TOKEN in
          config.js — the backend may also be waking up (Render free tier).
        </p>
      )}

      {data && (
        <>
          {data.accounts.length === 0 ? (
            <p className="muted center">
              No accounts yet. An account appears here automatically the first
              time its EA sends telemetry.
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

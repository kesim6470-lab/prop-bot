/** Shared types for the PropBot dashboard — mirrors the backend contract. */

export interface AppConfig {
  BACKEND_URL: string;
  DASHBOARD_TOKEN?: string; // legacy — no longer used; login page instead
}

declare global {
  interface Window {
    APP_CONFIG: AppConfig;
  }
}

export interface Position {
  ticket: number;
  symbol: string;
  type: string; // "buy" | "sell"
  volume: number;
  open_price: number;
  sl: number;
  tp: number;
  profit: number;
}

export interface Telemetry {
  ts: string | null;
  age_seconds: number;
  balance: number;
  equity: number;
  floating: number;
  daily_pnl_pct: number;
  dd_pct: number;
  locked: boolean;
  lock_reason: string;
}

export type AccountStatus = "LIVE" | "LOCKED" | "OFFLINE";

/** One point of the balance/equity history series (oldest first). */
export interface HistoryPoint {
  ts: string | null;
  balance: number;
  equity: number;
}

export interface Account {
  login: number;
  server: string;
  firm: string;
  label: string;
  enabled: boolean;
  kill_switch: boolean;
  risk_pct: number | null;
  daily_loss_pct: number | null;
  max_dd_pct: number | null;
  profit_target_pct: number | null;
  status: AccountStatus;
  telemetry: Telemetry | null;
  positions: Position[];
  history: HistoryPoint[];
}

export interface Trade {
  login: number;
  ticket: string;
  symbol: string;
  type: string;
  volume: number;
  open_price: number;
  close_price: number;
  profit: number;
  open_ts: string | null;
  close_ts: string | null;
}

export interface DashboardData {
  accounts: Account[];
  recent_trades: Trade[];
}

/** Payload for POST /api/accounts (register / update parameters). */
export interface AccountSettings {
  login: number;
  server: string;
  firm: string;
  label: string;
  enabled: boolean;
  kill_switch: boolean;
  risk_pct: number | null;
  daily_loss_pct: number | null;
  max_dd_pct: number | null;
  profit_target_pct: number | null;
}

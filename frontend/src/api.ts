/**
 * Backend API client.
 *
 * Runtime config comes from public/config.js (window.APP_CONFIG) — only the
 * BACKEND_URL lives there now. The dashboard access token is NOT in any
 * file: the owner logs in with ID + password (see the login page), the
 * backend returns the token, and it is kept in sessionStorage only for the
 * browser tab's session.
 */

import type { AccountSettings, DashboardData } from "./types";

const TOKEN_KEY = "propbot-token";
const USER_KEY = "propbot-user";
const BROKER_KEY = "propbot-broker";

function backendUrl(): string {
  const url = window.APP_CONFIG?.BACKEND_URL ?? "http://localhost:8000";
  return url.replace(/\/$/, "");
}

export function getSessionToken(): string {
  return sessionStorage.getItem(TOKEN_KEY) ?? "";
}

export function getSessionUser(): { userId: string; broker: string } {
  return {
    userId: sessionStorage.getItem(USER_KEY) ?? "",
    broker: sessionStorage.getItem(BROKER_KEY) ?? "",
  };
}

function storeSession(token: string, userId: string, broker: string): void {
  sessionStorage.setItem(TOKEN_KEY, token);
  sessionStorage.setItem(USER_KEY, userId);
  sessionStorage.setItem(BROKER_KEY, broker);
}

export function clearSession(): void {
  sessionStorage.removeItem(TOKEN_KEY);
  sessionStorage.removeItem(USER_KEY);
  sessionStorage.removeItem(BROKER_KEY);
}

function authHeaders(): Record<string, string> {
  return {
    "Content-Type": "application/json",
    Authorization: `Bearer ${getSessionToken()}`,
  };
}

async function request<T>(path: string, init?: RequestInit): Promise<T> {
  const res = await fetch(`${backendUrl()}${path}`, {
    ...init,
    headers: { ...authHeaders(), ...(init?.headers ?? {}) },
  });
  if (!res.ok) {
    throw new Error(`Backend ${res.status}: ${await res.text()}`);
  }
  return (await res.json()) as T;
}

/** Unauthenticated helper for the login endpoints. */
async function authRequest<T>(path: string, init?: RequestInit): Promise<T> {
  const res = await fetch(`${backendUrl()}${path}`, {
    ...init,
    headers: { "Content-Type": "application/json", ...(init?.headers ?? {}) },
  });
  if (!res.ok) {
    let detail = `Backend ${res.status}`;
    try {
      const body = (await res.json()) as { detail?: string };
      if (body.detail) detail = body.detail;
    } catch {
      /* keep the status-based message */
    }
    throw new Error(detail);
  }
  return (await res.json()) as T;
}

export interface AuthResult {
  ok: boolean;
  token: string;
  user_id: string;
  broker: string;
}

export async function fetchAuthStatus(): Promise<boolean> {
  const r = await authRequest<{ configured: boolean }>("/api/auth/status");
  return r.configured;
}

export async function setupLogin(
  userId: string,
  password: string,
  broker: string,
): Promise<AuthResult> {
  const r = await authRequest<AuthResult>("/api/auth/setup", {
    method: "POST",
    body: JSON.stringify({ user_id: userId, password, broker }),
  });
  storeSession(r.token, r.user_id, r.broker);
  return r;
}

export async function login(
  userId: string,
  password: string,
  broker: string,
): Promise<AuthResult> {
  const r = await authRequest<AuthResult>("/api/auth/login", {
    method: "POST",
    body: JSON.stringify({ user_id: userId, password, broker }),
  });
  storeSession(r.token, r.user_id, r.broker || broker);
  return r;
}

export function fetchDashboard(): Promise<DashboardData> {
  return request<DashboardData>("/api/dashboard");
}

export interface TerminalStatus {
  configured: boolean;
  login?: number;
  server?: string;
  updated_at?: string | null;
}

export function fetchTerminalStatus(): Promise<TerminalStatus> {
  return request<TerminalStatus>("/api/terminal/status");
}

export function saveTerminalCredentials(
  login: number,
  password: string,
  server: string,
  firm: string,
  ): Promise<unknown> {
  return request("/api/terminal/credentials", {
    method: "POST",
    body: JSON.stringify({ login, password, server, firm }),
  });
}

export function disconnectTerminal(): Promise<unknown> {
  return request("/api/terminal/credentials", { method: "DELETE" });
}

export function saveAccount(settings: AccountSettings): Promise<unknown> {
  return request("/api/accounts", {
    method: "POST",
    body: JSON.stringify(settings),
  });
}

export function killAccount(login: number): Promise<unknown> {
  return request(`/api/accounts/${login}/kill`, { method: "POST" });
}

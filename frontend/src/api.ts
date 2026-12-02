/**
 * Backend API client.
 *
 * Runtime config comes from public/config.js (window.APP_CONFIG), the same
 * pattern as Boss's other apps — values can be changed after deployment
 * without a rebuild.
 */

import type { AccountSettings, DashboardData } from "./types";

function backendUrl(): string {
  const url = window.APP_CONFIG?.BACKEND_URL ?? "http://localhost:8000";
  return url.replace(/\/$/, "");
}

function authHeaders(): Record<string, string> {
  return {
    "Content-Type": "application/json",
    Authorization: `Bearer ${window.APP_CONFIG?.DASHBOARD_TOKEN ?? ""}`,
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

export function fetchDashboard(): Promise<DashboardData> {
  return request<DashboardData>("/api/dashboard");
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

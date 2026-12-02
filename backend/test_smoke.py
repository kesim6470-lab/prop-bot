"""
Smoke test for the PropBot backend.

Boots the real FastAPI app against a throwaway SQLite database and
exercises the whole flow end to end:

    register account -> EA telemetry -> EA config -> trade report
    -> dashboard view -> kill switch -> config reflects the kill

Run:  python test_smoke.py     (exit code 0 = all passed)
"""

from __future__ import annotations

import os
import sys
import tempfile

# Configure the environment BEFORE importing the app: throwaway SQLite DB
# and known test credentials.
_tmp = tempfile.mkdtemp(prefix="propbot-test-")
os.environ["DATABASE_URL"] = f"sqlite:///{_tmp}/test.db"
os.environ["BOT_API_KEY"] = "test-bot-key"
os.environ["DASHBOARD_TOKEN"] = "test-dash-token"

from fastapi.testclient import TestClient  # noqa: E402

import app as backend  # noqa: E402

client = TestClient(backend.app)

EA_HEADERS = {"X-API-Key": "test-bot-key"}
DASH_HEADERS = {"Authorization": "Bearer test-dash-token"}
LOGIN = 88001234

failures: list[str] = []


def check(name: str, condition: bool, detail: str = "") -> None:
    mark = "PASS" if condition else "FAIL"
    print(f"[{mark}] {name}" + (f" — {detail}" if detail and not condition else ""))
    if not condition:
        failures.append(name)


# 1. Health -----------------------------------------------------------------
r = client.get("/health")
check("health ok", r.status_code == 200 and r.json().get("ok") is True)

# 2. Auth is enforced ---------------------------------------------------------
r = client.post("/api/telemetry", json={}, headers={"X-API-Key": "wrong"})
check("telemetry rejects bad API key", r.status_code == 401)
r = client.get("/api/dashboard")
check("dashboard rejects missing token", r.status_code == 401)

# 3. Register the account (dashboard) ----------------------------------------
r = client.post(
    "/api/accounts",
    headers=DASH_HEADERS,
    json={
        "login": LOGIN,
        "server": "FTMO-Server",
        "firm": "FTMO",
        "label": "Free promo 10k",
        "enabled": True,
        "kill_switch": False,
        "risk_pct": 0.5,
        "daily_loss_pct": 5.0,
        "max_dd_pct": 10.0,
    },
)
check("register account", r.status_code == 200, r.text)

# 4. EA posts telemetry --------------------------------------------------------
r = client.post(
    "/api/telemetry",
    headers=EA_HEADERS,
    json={
        "login": LOGIN,
        "server": "FTMO-Server",
        "symbol": "XAUUSDm",
        "balance": 10000.0,
        "equity": 10042.5,
        "floating": 42.5,
        "daily_pnl_pct": 0.425,
        "dd_pct": 0.1,
        "locked": False,
        "lock_reason": "",
        "trades_today": 1,
        "positions": [
            {
                "ticket": 555001,
                "symbol": "XAUUSDm",
                "type": "buy",
                "volume": 0.05,
                "open_price": 2310.25,
                "sl": 2302.0,
                "tp": 2322.6,
                "profit": 42.5,
            }
        ],
    },
)
check("post telemetry", r.status_code == 201, r.text)

# 5. EA fetches its config ------------------------------------------------------
r = client.get(f"/api/accounts/{LOGIN}/config", headers=EA_HEADERS)
body = r.json() if r.status_code == 200 else {}
check("get config", r.status_code == 200, r.text)
check("config risk override", body.get("risk_pct") == 0.5)
check("config daily override", body.get("daily_loss_pct") == 5.0)
check("config kill off", body.get("kill_switch") is False)

# 5b. Unknown account gets safe defaults ---------------------------------------
r = client.get("/api/accounts/999999/config", headers=EA_HEADERS)
body = r.json() if r.status_code == 200 else {}
check(
    "unknown account defaults",
    r.status_code == 200 and body.get("enabled") is True and body.get("risk_pct") == -1,
    r.text,
)

# 6. EA reports a closed trade ---------------------------------------------------
r = client.post(
    "/api/trades",
    headers=EA_HEADERS,
    json={
        "login": LOGIN,
        "ticket": 555001,
        "symbol": "XAUUSDm",
        "type": "sell",
        "volume": 0.05,
        "open_price": 2310.25,
        "close_price": 2322.6,
        "profit": 61.75,
        "open_ts": 1796000000,
        "close_ts": 1796003600,
    },
)
check("post closed trade", r.status_code == 201, r.text)

# Re-posting the same ticket must not duplicate (idempotent upsert).
r = client.post(
    "/api/trades",
    headers=EA_HEADERS,
    json={
        "login": LOGIN,
        "ticket": 555001,
        "symbol": "XAUUSDm",
        "type": "sell",
        "volume": 0.05,
        "open_price": 2310.25,
        "close_price": 2322.6,
        "profit": 61.75,
        "open_ts": 1796000000,
        "close_ts": 1796003600,
    },
)
check("re-post trade idempotent", r.status_code == 201, r.text)

# 7. Dashboard view ----------------------------------------------------------------
r = client.get("/api/dashboard", headers=DASH_HEADERS)
body = r.json() if r.status_code == 200 else {}
accounts = body.get("accounts", [])
acct = next((a for a in accounts if a["login"] == LOGIN), None)
check("dashboard has account", acct is not None)
if acct:
    check("dashboard status LIVE", acct["status"] == "LIVE", str(acct["status"]))
    check(
        "dashboard telemetry balance",
        acct["telemetry"] is not None and acct["telemetry"]["balance"] == 10000.0,
    )
    check("dashboard open positions", len(acct["positions"]) == 1)
trades = body.get("recent_trades", [])
check(
    "dashboard recent trades (deduped)",
    len([t for t in trades if t["ticket"] == "555001"]) == 1,
    str(trades),
)

# 8. Kill switch ---------------------------------------------------------------------
r = client.post(f"/api/accounts/{LOGIN}/kill", headers=DASH_HEADERS)
check("kill switch set", r.status_code == 200 and r.json().get("kill_switch") is True, r.text)

r = client.get(f"/api/accounts/{LOGIN}/config", headers=EA_HEADERS)
check("config reflects kill", r.json().get("kill_switch") is True)

r = client.post("/api/accounts/424242/kill", headers=DASH_HEADERS)
check("kill unknown account 404", r.status_code == 404)

# --------------------------------------------------------------------------------------
print()
if failures:
    print(f"SMOKE TEST FAILED: {len(failures)} check(s): {failures}")
    sys.exit(1)
print("SMOKE TEST PASSED: all checks green")

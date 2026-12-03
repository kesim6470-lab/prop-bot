"""
PropBot backend — the "brain / records" service.

Architecture:
    MT5 EA (PropBot.mq5)  ⇄  this FastAPI service (Render)  ⇄  React dashboard (Vercel)

Responsibilities:
  * Receive telemetry snapshots from every running EA (balance, equity,
    open positions, daily P/L, drawdown, lock state).
  * Receive closed-trade reports from the EA (OnTradeTransaction hook).
  * Serve each EA its remote config: enable/disable, kill switch and
    risk overrides. The EA polls this on its telemetry timer.
  * Serve the dashboard a single aggregated view and accept dashboard
    writes (account registration, parameter changes, kill switch).

Safety model: the backend is an override + monitoring layer only. The EA
enforces every firm rule locally, so if this service sleeps (Render free
tier) or is unreachable, trading protection is unaffected.

Auth:
  * EA endpoints        -> header  X-API-Key: <BOT_API_KEY>
  * Dashboard endpoints -> header  Authorization: Bearer <DASHBOARD_TOKEN>

Storage:
  * DATABASE_URL set   -> Postgres (Render) via SQLAlchemy.
  * DATABASE_URL unset -> local SQLite file (development fallback).
"""

from __future__ import annotations

import hashlib
import hmac
import json
import os
import secrets
from datetime import datetime, timezone
from typing import Any, Optional

from fastapi import Depends, FastAPI, Header, HTTPException, status
from fastapi.middleware.cors import CORSMiddleware
from pydantic import BaseModel, Field
from sqlalchemy import (
    Boolean,
    Column,
    DateTime,
    Float,
    Integer,
    String,
    Text,
    UniqueConstraint,
    create_engine,
    desc,
)
from sqlalchemy.orm import Session, declarative_base, sessionmaker

# --------------------------------------------------------------------------
# Configuration
# --------------------------------------------------------------------------

DATABASE_URL = os.environ.get("DATABASE_URL", "").strip()
if DATABASE_URL.startswith("postgres://"):  # Render/Heroku-style URL fix
    DATABASE_URL = DATABASE_URL.replace("postgres://", "postgresql+psycopg2://", 1)
elif DATABASE_URL.startswith("postgresql://"):
    DATABASE_URL = DATABASE_URL.replace("postgresql://", "postgresql+psycopg2://", 1)

if not DATABASE_URL:
    DATABASE_URL = "sqlite:///./propbot.db"

BOT_API_KEY = os.environ.get("BOT_API_KEY", "dev-bot-key")
DASHBOARD_TOKEN = os.environ.get("DASHBOARD_TOKEN", "dev-dashboard-token")

# An account is shown OFFLINE on the dashboard when its newest telemetry
# is older than this many seconds (EA default telemetry period is 60 s).
OFFLINE_AFTER_SECONDS = 240

engine = create_engine(
    DATABASE_URL,
    connect_args={"check_same_thread": False} if DATABASE_URL.startswith("sqlite") else {},
    pool_pre_ping=True,
)
SessionLocal = sessionmaker(bind=engine, autoflush=False, expire_on_commit=False)
Base = declarative_base()


def utcnow() -> datetime:
    return datetime.now(timezone.utc)


def as_utc(value: Optional[datetime]) -> Optional[datetime]:
    """Normalize a stored timestamp to aware UTC.

    Postgres preserves timezone info; SQLite returns naive datetimes.
    Everything stored is UTC, so a naive value is safely labelled UTC.
    """
    if value is not None and value.tzinfo is None:
        return value.replace(tzinfo=timezone.utc)
    return value


# --------------------------------------------------------------------------
# Database models
# --------------------------------------------------------------------------

class Account(Base):
    """One prop-firm MT5 account plus its remote-control parameters."""

    __tablename__ = "accounts"

    login = Column(String, primary_key=True)
    server = Column(String, default="")
    firm = Column(String, default="")
    label = Column(String, default="")
    enabled = Column(Boolean, default=True)
    kill_switch = Column(Boolean, default=False)
    # Remote risk overrides; NULL means "EA uses its local inputs".
    risk_pct = Column(Float, nullable=True)
    daily_loss_pct = Column(Float, nullable=True)
    max_dd_pct = Column(Float, nullable=True)
    profit_target_pct = Column(Float, default=10.0)
    created_at = Column(DateTime(timezone=True), default=utcnow)


class Telemetry(Base):
    """One telemetry snapshot posted by an EA."""

    __tablename__ = "telemetry"

    id = Column(Integer, primary_key=True, autoincrement=True)
    login = Column(String, index=True, nullable=False)
    ts = Column(DateTime(timezone=True), default=utcnow, index=True)
    balance = Column(Float, default=0.0)
    equity = Column(Float, default=0.0)
    floating = Column(Float, default=0.0)
    daily_pnl_pct = Column(Float, default=0.0)
    dd_pct = Column(Float, default=0.0)
    locked = Column(Boolean, default=False)
    lock_reason = Column(String, default="")
    positions = Column(Text, default="[]")  # JSON array snapshot


class Trade(Base):
    """One closed trade, reported by the EA when the deal closes."""

    __tablename__ = "trades"
    __table_args__ = (UniqueConstraint("login", "ticket", name="uq_login_ticket"),)

    id = Column(Integer, primary_key=True, autoincrement=True)
    login = Column(String, index=True, nullable=False)
    ticket = Column(String, index=True, nullable=False)  # MT5 position id
    symbol = Column(String, default="")
    type = Column(String, default="")  # "buy" | "sell"
    volume = Column(Float, default=0.0)
    open_price = Column(Float, default=0.0)
    close_price = Column(Float, default=0.0)
    profit = Column(Float, default=0.0)
    open_ts = Column(DateTime(timezone=True), nullable=True)
    close_ts = Column(DateTime(timezone=True), nullable=True)


class DashboardUser(Base):
    """The dashboard login (single owner). Created from the dashboard's
    own first-run setup page — the password is stored only as a salted
    PBKDF2 hash, never in code, config files or chat."""

    __tablename__ = "dashboard_user"

    id = Column(Integer, primary_key=True, autoincrement=True)
    user_id = Column(String, unique=True, nullable=False)
    password_hash = Column(String, nullable=False)
    broker = Column(String, default="")
    created_at = Column(DateTime(timezone=True), default=utcnow)


class TerminalCredential(Base):
    """The owner's REAL MT5 connection, entered on the dashboard's
    in-page MT5 login form (login ID + password + broker server — the
    same three things the MT5 app asks for). The password is stored
    Fernet-encrypted and is only ever handed to the MT5 terminal service
    (EA-key authenticated) so the terminal can log in like the app.
    It is never returned to the dashboard."""

    __tablename__ = "terminal_credential"

    id = Column(Integer, primary_key=True, autoincrement=True)
    login = Column(String, nullable=False)
    server = Column(String, default="")
    password_enc = Column(Text, nullable=False)
    updated_at = Column(DateTime(timezone=True), default=utcnow, onupdate=utcnow)


Base.metadata.create_all(bind=engine)


def _run_startup_migrations() -> None:
    """Idempotent additive migrations for tables created before a column
    existed (create_all never alters existing tables). Safe on SQLite and
    Postgres; never crashes startup — a failure is logged and the app
    keeps running with the model default."""
    try:
        from sqlalchemy import inspect as _inspect
        from sqlalchemy import text as _text

        columns = {c["name"] for c in _inspect(engine).get_columns("accounts")}
        if "profit_target_pct" not in columns:
            with engine.begin() as conn:
                conn.execute(
                    _text(
                        "ALTER TABLE accounts "
                        "ADD COLUMN profit_target_pct FLOAT DEFAULT 10.0"
                    )
                )
    except Exception as exc:  # pragma: no cover - defensive startup guard
        print(f"startup migration skipped: {exc}")


_run_startup_migrations()


# --------------------------------------------------------------------------
# Request/response schemas
# --------------------------------------------------------------------------

class PositionIn(BaseModel):
    ticket: int
    symbol: str = ""
    type: str = ""
    volume: float = 0.0
    open_price: float = 0.0
    sl: float = 0.0
    tp: float = 0.0
    profit: float = 0.0


class TradeIn(BaseModel):
    login: int
    ticket: int  # MT5 position id
    symbol: str = ""
    type: str = ""
    volume: float = 0.0
    open_price: float = 0.0
    close_price: float = 0.0
    profit: float = 0.0
    open_ts: Optional[int] = None   # unix epoch (broker server time)
    close_ts: Optional[int] = None  # unix epoch (broker server time)


class TelemetryIn(BaseModel):
    login: int
    server: str = ""
    symbol: str = ""
    balance: float
    equity: float
    floating: float = 0.0
    daily_pnl_pct: float = 0.0
    dd_pct: float = 0.0
    locked: bool = False
    lock_reason: str = ""
    trades_today: int = 0
    positions: list[PositionIn] = Field(default_factory=list)
    # Optional: closed deals bundled into a telemetry payload. The EA's
    # primary path is POST /api/trades; this is accepted for completeness
    # and stored through the same idempotent upsert.
    closed: list[TradeIn] = Field(default_factory=list)


class AccountIn(BaseModel):
    login: int
    server: str = ""
    firm: str = ""
    label: str = ""
    enabled: bool = True
    kill_switch: bool = False
    risk_pct: Optional[float] = None
    daily_loss_pct: Optional[float] = None
    max_dd_pct: Optional[float] = None
    profit_target_pct: Optional[float] = None


class AuthIn(BaseModel):
    user_id: str
    password: str
    broker: str = ""  # optional label, e.g. the broker / firm name


class TerminalCredIn(BaseModel):
    login: int
    password: str
    server: str
    firm: str = ""


# --------------------------------------------------------------------------
# Auth dependencies
# --------------------------------------------------------------------------

def require_ea(x_api_key: str = Header(default="")) -> None:
    if x_api_key != BOT_API_KEY:
        raise HTTPException(status.HTTP_401_UNAUTHORIZED, "invalid API key")


def require_dashboard(authorization: str = Header(default="")) -> None:
    expected = f"Bearer {DASHBOARD_TOKEN}"
    if authorization != expected:
        raise HTTPException(status.HTTP_401_UNAUTHORIZED, "invalid dashboard token")


def get_db() -> Session:
    db = SessionLocal()
    try:
        yield db  # type: ignore[misc]
    finally:
        db.close()


# --------------------------------------------------------------------------
# Helpers
# --------------------------------------------------------------------------

def epoch_to_dt(value: Optional[int]) -> Optional[datetime]:
    if not value:
        return None
    return datetime.fromtimestamp(value, tz=timezone.utc)


def upsert_trade(db: Session, item: TradeIn) -> None:
    """Insert a closed trade, or update it if (login, ticket) exists."""
    login = str(item.login)
    ticket = str(item.ticket)
    row = (
        db.query(Trade)
        .filter(Trade.login == login, Trade.ticket == ticket)
        .one_or_none()
    )
    if row is None:
        row = Trade(login=login, ticket=ticket)
        db.add(row)
    row.symbol = item.symbol
    row.type = item.type
    row.volume = item.volume
    row.open_price = item.open_price
    row.close_price = item.close_price
    row.profit = item.profit
    row.open_ts = epoch_to_dt(item.open_ts)
    row.close_ts = epoch_to_dt(item.close_ts)


def get_or_create_account(db: Session, login: str, server: str = "") -> Account:
    account = db.get(Account, login)
    if account is None:
        account = Account(login=login, server=server)
        db.add(account)
        db.flush()
    elif server and not account.server:
        account.server = server
    return account


def account_config(account: Account) -> dict[str, Any]:
    """The JSON contract the EA polls (flat keys — the EA parses naively)."""
    return {
        "login": int(account.login),
        "enabled": bool(account.enabled),
        "kill_switch": bool(account.kill_switch),
        "risk_pct": account.risk_pct if account.risk_pct is not None else -1,
        "daily_loss_pct": account.daily_loss_pct if account.daily_loss_pct is not None else -1,
        "max_dd_pct": account.max_dd_pct if account.max_dd_pct is not None else -1,
        "profit_target_pct": account.profit_target_pct
        if account.profit_target_pct is not None
        else 10.0,
    }


def default_config(login: str) -> dict[str, Any]:
    """Config for an EA whose account is not registered yet: run on local inputs."""
    return {
        "login": int(login),
        "enabled": True,
        "kill_switch": False,
        "risk_pct": -1,
        "daily_loss_pct": -1,
        "max_dd_pct": -1,
        "profit_target_pct": 10.0,
    }


# --------------------------------------------------------------------------
# App
# --------------------------------------------------------------------------

app = FastAPI(title="PropBot Backend", version="1.0.0")

# The dashboard is served from a different origin (Vercel).
app.add_middleware(
    CORSMiddleware,
    allow_origins=["*"],
    allow_methods=["*"],
    allow_headers=["*"],
)


@app.get("/health")
def health() -> dict[str, Any]:
    return {"ok": True, "ts": utcnow().isoformat()}


# ---------------------- Dashboard login (owner) ---------------------------

_PBKDF2_ROUNDS = 200_000


def _hash_password(password: str) -> str:
    salt = secrets.token_bytes(16)
    digest = hashlib.pbkdf2_hmac("sha256", password.encode(), salt, _PBKDF2_ROUNDS)
    return f"{salt.hex()}${digest.hex()}"


def _verify_password(password: str, stored: str) -> bool:
    try:
        salt_hex, digest_hex = stored.split("$", 1)
        digest = hashlib.pbkdf2_hmac(
            "sha256", password.encode(), bytes.fromhex(salt_hex), _PBKDF2_ROUNDS
        )
    except (ValueError, TypeError):
        return False
    return hmac.compare_digest(digest.hex(), digest_hex)


@app.get("/api/auth/status")
def auth_status(db: Session = Depends(get_db)) -> dict[str, Any]:
    """Whether the owner login exists yet (drives setup vs login page)."""
    return {"configured": db.query(DashboardUser).first() is not None}


@app.post("/api/auth/setup", status_code=201)
def auth_setup(payload: AuthIn, db: Session = Depends(get_db)) -> dict[str, Any]:
    """First-run only: create the owner login from the login page itself."""
    if db.query(DashboardUser).first() is not None:
        raise HTTPException(status.HTTP_403_FORBIDDEN, "login already created")
    user_id = payload.user_id.strip()
    if len(user_id) < 3 or len(payload.password) < 6:
        raise HTTPException(
            status.HTTP_422_UNPROCESSABLE_ENTITY,
            "ID must be at least 3 characters, password at least 6",
        )
    user = DashboardUser(
        user_id=user_id,
        password_hash=_hash_password(payload.password),
        broker=payload.broker.strip(),
    )
    db.add(user)
    db.commit()
    return {
        "ok": True,
        "token": DASHBOARD_TOKEN,
        "user_id": user.user_id,
        "broker": user.broker,
    }


@app.post("/api/auth/login")
def auth_login(payload: AuthIn, db: Session = Depends(get_db)) -> dict[str, Any]:
    user = (
        db.query(DashboardUser)
        .filter(DashboardUser.user_id == payload.user_id.strip())
        .one_or_none()
    )
    if user is None or not _verify_password(payload.password, user.password_hash):
        raise HTTPException(status.HTTP_401_UNAUTHORIZED, "invalid ID or password")
    return {
        "ok": True,
        "token": DASHBOARD_TOKEN,
        "user_id": user.user_id,
        "broker": user.broker,
    }


# ------------------- MT5 connection (in-page login) -----------------------
#
# The owner enters the real MT5 credentials on the dashboard page, exactly
# like the MT5 app (login ID + password + broker server). They are stored
# encrypted here; the terminal service polls /api/terminal/config with the
# EA key and logs the real terminal in with them.

def _fernet():
    """Fernet cipher for the stored MT5 password. Key: CREDENTIAL_KEY env
    when set, otherwise derived from the EA key (both live only on the
    backend service, so derivation never exposes anything new)."""
    import base64
    import hashlib as _hl

    from cryptography.fernet import Fernet

    raw = os.environ.get("CREDENTIAL_KEY", "").strip()
    if raw:
        return Fernet(raw.encode())
    derived = _hl.sha256(f"{BOT_API_KEY}|propbot-terminal".encode()).digest()
    return Fernet(base64.urlsafe_b64encode(derived))


@app.post("/api/terminal/credentials", dependencies=[Depends(require_dashboard)])
def save_terminal_credentials(
    payload: TerminalCredIn, db: Session = Depends(get_db)
) -> dict[str, Any]:
    """Save (or replace) the MT5 connection from the dashboard page."""
    if not payload.password or not payload.server.strip():
        raise HTTPException(
            status.HTTP_422_UNPROCESSABLE_ENTITY, "password and server are required"
        )
    enc = _fernet().encrypt(payload.password.encode()).decode()
    row = db.query(TerminalCredential).first()
    if row is None:
        row = TerminalCredential(login=str(payload.login))
        db.add(row)
    row.login = str(payload.login)
    row.server = payload.server.strip()
    row.password_enc = enc
    # Register the account too, so its card is ready on the dashboard.
    account = get_or_create_account(db, str(payload.login), payload.server.strip())
    if payload.firm:
        account.firm = payload.firm
    db.commit()
    return {"ok": True, "login": payload.login, "server": row.server}


@app.get("/api/terminal/status", dependencies=[Depends(require_dashboard)])
def terminal_status(db: Session = Depends(get_db)) -> dict[str, Any]:
    """What the dashboard shows — never includes the password."""
    row = db.query(TerminalCredential).first()
    if row is None:
        return {"configured": False}
    return {
        "configured": True,
        "login": int(row.login),
        "server": row.server,
        "updated_at": as_utc(row.updated_at).isoformat() if row.updated_at else None,
    }


@app.delete("/api/terminal/credentials", dependencies=[Depends(require_dashboard)])
def delete_terminal_credentials(db: Session = Depends(get_db)) -> dict[str, Any]:
    """Disconnect: remove the stored MT5 connection. The terminal service
    sees 'not configured' on its next poll and stops the terminal."""
    db.query(TerminalCredential).delete()
    db.commit()
    return {"ok": True}


@app.get("/api/terminal/config", dependencies=[Depends(require_ea)])
def terminal_config(db: Session = Depends(get_db)) -> dict[str, Any]:
    """The terminal service's connection feed (EA-key only). This is the
    one place the decrypted password leaves the backend — to the owner's
    own terminal, over HTTPS, authenticated by the EA key."""
    row = db.query(TerminalCredential).first()
    if row is None:
        return {"configured": False}
    try:
        password = _fernet().decrypt(row.password_enc.encode()).decode()
    except Exception:
        raise HTTPException(
            status.HTTP_500_INTERNAL_SERVER_ERROR, "credential decrypt failed"
        )
    return {
        "configured": True,
        "login": int(row.login),
        "password": password,
        "server": row.server,
    }


# ------------------------- EA endpoints ----------------------------------

@app.post("/api/telemetry", dependencies=[Depends(require_ea)], status_code=201)
def post_telemetry(payload: TelemetryIn, db: Session = Depends(get_db)) -> dict[str, Any]:
    login = str(payload.login)
    get_or_create_account(db, login, payload.server)

    row = Telemetry(
        login=login,
        balance=payload.balance,
        equity=payload.equity,
        floating=payload.floating,
        daily_pnl_pct=payload.daily_pnl_pct,
        dd_pct=payload.dd_pct,
        locked=payload.locked,
        lock_reason=payload.lock_reason,
        positions=json.dumps([p.model_dump() for p in payload.positions]),
    )
    db.add(row)

    for closed_trade in payload.closed:
        upsert_trade(db, closed_trade)

    db.commit()
    return {"ok": True}


@app.post("/api/trades", dependencies=[Depends(require_ea)], status_code=201)
def post_trade(payload: TradeIn, db: Session = Depends(get_db)) -> dict[str, Any]:
    get_or_create_account(db, str(payload.login))
    upsert_trade(db, payload)
    db.commit()
    return {"ok": True}


@app.get("/api/accounts/{login}/config", dependencies=[Depends(require_ea)])
def get_config(login: str, db: Session = Depends(get_db)) -> dict[str, Any]:
    account = db.get(Account, login)
    if account is None:
        return default_config(login)
    return account_config(account)


# ---------------------- Dashboard endpoints -------------------------------

@app.post("/api/accounts", dependencies=[Depends(require_dashboard)])
def register_account(payload: AccountIn, db: Session = Depends(get_db)) -> dict[str, Any]:
    """Register a new account or update an existing account's parameters."""
    account = get_or_create_account(db, str(payload.login), payload.server)
    account.server = payload.server or account.server
    account.firm = payload.firm
    account.label = payload.label
    account.enabled = payload.enabled
    account.kill_switch = payload.kill_switch
    account.risk_pct = payload.risk_pct
    account.daily_loss_pct = payload.daily_loss_pct
    account.max_dd_pct = payload.max_dd_pct
    if payload.profit_target_pct is not None:
        account.profit_target_pct = payload.profit_target_pct
    elif account.profit_target_pct is None:
        account.profit_target_pct = 10.0
    db.commit()
    return account_config(account) | {
        "server": account.server,
        "firm": account.firm,
        "label": account.label,
    }


@app.post("/api/accounts/{login}/kill", dependencies=[Depends(require_dashboard)])
def kill_account(login: str, db: Session = Depends(get_db)) -> dict[str, Any]:
    """Set the kill switch. The EA picks this up on its next config poll,
    closes all its positions and stops opening new ones."""
    account = db.get(Account, login)
    if account is None:
        raise HTTPException(status.HTTP_404_NOT_FOUND, "account not registered")
    account.kill_switch = True
    db.commit()
    return {"ok": True, "login": int(login), "kill_switch": True}


@app.get("/api/dashboard", dependencies=[Depends(require_dashboard)])
def dashboard(db: Session = Depends(get_db)) -> dict[str, Any]:
    """Aggregated view for the dashboard UI: every account with its latest
    telemetry, open positions and the most recent closed trades."""
    now = utcnow()
    accounts_out: list[dict[str, Any]] = []

    for account in db.query(Account).order_by(Account.created_at).all():
        latest = (
            db.query(Telemetry)
            .filter(Telemetry.login == account.login)
            .order_by(desc(Telemetry.ts))
            .first()
        )
        entry: dict[str, Any] = {
            "login": int(account.login),
            "server": account.server,
            "firm": account.firm,
            "label": account.label,
            "enabled": bool(account.enabled),
            "kill_switch": bool(account.kill_switch),
            "risk_pct": account.risk_pct,
            "daily_loss_pct": account.daily_loss_pct,
            "max_dd_pct": account.max_dd_pct,
            "profit_target_pct": account.profit_target_pct
            if account.profit_target_pct is not None
            else 10.0,
            "status": "OFFLINE",
            "telemetry": None,
            "positions": [],
            "history": [],
        }
        if latest is not None:
            latest_ts = as_utc(latest.ts)
            age = (now - latest_ts).total_seconds() if latest_ts else 1e18
            if latest.locked:
                entry["status"] = "LOCKED"
            elif age <= OFFLINE_AFTER_SECONDS:
                entry["status"] = "LIVE"
            entry["telemetry"] = {
                "ts": latest_ts.isoformat() if latest_ts else None,
                "age_seconds": int(age),
                "balance": latest.balance,
                "equity": latest.equity,
                "floating": latest.floating,
                "daily_pnl_pct": latest.daily_pnl_pct,
                "dd_pct": latest.dd_pct,
                "locked": bool(latest.locked),
                "lock_reason": latest.lock_reason,
            }
            try:
                entry["positions"] = json.loads(latest.positions or "[]")
            except json.JSONDecodeError:
                entry["positions"] = []
            # Equity/balance history for the chart: most recent 300
            # points, returned oldest-first.
            history_rows = (
                db.query(Telemetry)
                .filter(Telemetry.login == account.login)
                .order_by(desc(Telemetry.ts))
                .limit(300)
                .all()
            )
            entry["history"] = [
                {
                    "ts": as_utc(row.ts).isoformat() if row.ts else None,
                    "balance": row.balance,
                    "equity": row.equity,
                }
                for row in reversed(history_rows)
            ]
        accounts_out.append(entry)

    trades = (
        db.query(Trade).order_by(desc(Trade.close_ts)).limit(50).all()
    )
    trades_out = [
        {
            "login": int(t.login),
            "ticket": t.ticket,
            "symbol": t.symbol,
            "type": t.type,
            "volume": t.volume,
            "open_price": t.open_price,
            "close_price": t.close_price,
            "profit": t.profit,
            "open_ts": t.open_ts.isoformat() if t.open_ts else None,
            "close_ts": t.close_ts.isoformat() if t.close_ts else None,
        }
        for t in trades
    ]

    return {"accounts": accounts_out, "recent_trades": trades_out}

#!/bin/bash
set -e

if [ "$EUID" -ne 0 ]; then
  echo "❌ Please run as root (sudo bash install.sh)"
  exit 1
fi

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
CYAN='\033[0;36m'
NC='\033[0m'

clear
echo -e "${CYAN}"
echo "██╗  ██╗    ██████╗ ██████╗  ██████╗ ██╗  ██╗██╗   ██╗"
echo "╚██╗██╔╝    ██╔══██╗██╔══██╗██╔═══██╗╚██╗██╔╝╚██╗ ██╔╝"
echo " ╚███╔╝     ██████╔╝██████╔╝██║   ██║ ╚███╔╝  ╚████╔╝ "
echo " ██╔██╗     ██╔═══╝ ██╔══██╗██║   ██║ ██╔██╗   ╚██╔╝  "
echo "██╔╝ ██╗    ██║     ██║  ██║╚██████╔╝██╔╝ ██╗   ██║   "
echo "╚═╝  ╚═╝    ╚═╝     ╚═╝  ╚═╝ ╚═════╝ ╚═╝  ╚═╝   ╚═╝   "
echo "  X-UI Proxy Manager (Secured + Sanaei 3x-ui v3 Ready) "
echo -e "${NC}"

echo -e "${CYAN}Please enter configuration details:${NC}"
read -p "🔑 Telegram Bot Token: " INPUT_BOT_TOKEN
read -p "🌐 Desired port for Web Panel (default 8080): " INPUT_PANEL_PORT
INPUT_PANEL_PORT=${INPUT_PANEL_PORT:-8080}
read -p "👤 Admin Username for Panel login (default admin): " INPUT_ADMIN_USER
INPUT_ADMIN_USER=${INPUT_ADMIN_USER:-admin}
read -s -p "🔒 Admin Password for Panel login: " INPUT_ADMIN_PASS
echo ""
if [ -z "$INPUT_ADMIN_PASS" ]; then
  echo -e "${RED}❌ Admin password cannot be empty!${NC}"
  exit 1
fi

echo -e "\n${GREEN}[1/5] Installing prerequisites & Xray core...${NC}"
apt update -q
apt install -y python3-venv python3-pip curl wget sqlite3 net-tools -q
bash -c "$(curl -L https://github.com/XTLS/Xray-install/raw/main/install-release.sh)" @ install

echo -e "\n${GREEN}[2/5] Creating project in /root/Proxy-Manager...${NC}"
mkdir -p /root/Proxy-Manager
cd /root/Proxy-Manager
python3 -m venv panel_env
/root/Proxy-Manager/panel_env/bin/pip install --upgrade fastapi uvicorn pydantic aiogram aiohttp python-multipart aiohttp-socks -q

INPUT_ADMIN_USER="$INPUT_ADMIN_USER" INPUT_ADMIN_PASS="$INPUT_ADMIN_PASS" INPUT_BOT_TOKEN="$INPUT_BOT_TOKEN" INPUT_PANEL_PORT="$INPUT_PANEL_PORT" /root/Proxy-Manager/panel_env/bin/python - << 'PYEOF'
import hashlib, json, os, secrets

salt = secrets.token_bytes(16)
dk = hashlib.pbkdf2_hmac("sha256", os.environ["INPUT_ADMIN_PASS"].encode("utf-8"), salt, 200000)
auth_data = {
    "username": os.environ["INPUT_ADMIN_USER"].strip(),
    "password_hash": f"pbkdf2_sha256${salt.hex()}${dk.hex()}",
    "secret_key": secrets.token_hex(32),
    "session_epoch": 1,
}
with open("/root/Proxy-Manager/admin_auth.json", "w", encoding="utf-8") as f:
    json.dump(auth_data, f, indent=2)
os.chmod("/root/Proxy-Manager/admin_auth.json", 0o600)

bot_cfg = {
    "bot_token": os.environ["INPUT_BOT_TOKEN"].strip(),
    "panel_port": int(os.environ["INPUT_PANEL_PORT"].strip() or "8080"),
}
with open("/root/Proxy-Manager/bot_config.json", "w", encoding="utf-8") as f:
    json.dump(bot_cfg, f, indent=2)
os.chmod("/root/Proxy-Manager/bot_config.json", 0o600)
PYEOF

echo -e "\n${GREEN}[3/5] Writing core files (main.py, bot.py, panel.html)...${NC}"

cat << 'PROXY_MANAGER_EOF' > /root/Proxy-Manager/main.py
from __future__ import annotations

import base64
import datetime
import hashlib
import hmac
import json
import os
import re
import secrets
import shutil
import sqlite3
import subprocess
import tempfile
import time
from collections import defaultdict
from contextlib import contextmanager
from typing import Any, List, Optional, Union

import uvicorn
from fastapi import Depends, FastAPI, File, HTTPException, Request, Response, UploadFile
from fastapi.responses import FileResponse, HTMLResponse, JSONResponse
from pydantic import BaseModel, field_validator

BASE_DIR = os.path.dirname(os.path.abspath(__file__))
DB_PATH = os.path.join(BASE_DIR, "panel_database.db")
AUTH_PATH = os.path.join(BASE_DIR, "admin_auth.json")
BOT_CONFIG_PATH = os.path.join(BASE_DIR, "bot_config.json")
PANEL_HTML_PATH = os.path.join(BASE_DIR, "panel.html")

SESSION_COOKIE_NAME = "panel_session"
SESSION_TTL_SECONDS = 86400 * 7  # 7 days
PBKDF2_ITERATIONS = 200_000
DEFAULT_PANEL_PORT = 8080

# Simple in-memory login rate limiter: ip -> list of failed timestamps
_login_failures: dict[str, list[float]] = defaultdict(list)
LOGIN_MAX_ATTEMPTS = 5
LOGIN_WINDOW_SECONDS = 300

app = FastAPI(
    title="X-UI Proxy Panel Manager",
    docs_url=None,
    redoc_url=None,
    openapi_url=None,
)


@app.middleware("http")
async def security_headers_middleware(request: Request, call_next):
    response = await call_next(request)
    response.headers["X-Content-Type-Options"] = "nosniff"
    response.headers["X-Frame-Options"] = "DENY"
    response.headers["Referrer-Policy"] = "no-referrer"
    if request.url.path.startswith("/api/"):
        response.headers["Cache-Control"] = "no-store, no-cache, must-revalidate"
    return response


# ==========================================
# Password Hashing & Auth Helpers
# ==========================================
def _chmod_private(path: str) -> None:
    try:
        if os.name != "nt":
            os.chmod(path, 0o600)
    except OSError:
        pass


def hash_password(password: str, salt_hex: Optional[str] = None) -> str:
    salt = bytes.fromhex(salt_hex) if salt_hex else secrets.token_bytes(16)
    dk = hashlib.pbkdf2_hmac("sha256", password.encode("utf-8"), salt, PBKDF2_ITERATIONS)
    return f"pbkdf2_sha256${salt.hex()}${dk.hex()}"


def verify_password(password: str, stored_hash: str) -> bool:
    try:
        algo, salt_hex, expected_hex = stored_hash.split("$", 2)
        if algo != "pbkdf2_sha256":
            return False
        candidate = hash_password(password, salt_hex)
        return hmac.compare_digest(candidate, stored_hash)
    except Exception:
        return False


def _save_auth_data(data: dict) -> None:
    tmp_path = AUTH_PATH + ".tmp"
    with open(tmp_path, "w", encoding="utf-8") as f:
        json.dump(data, f, ensure_ascii=False, indent=2)
    os.replace(tmp_path, AUTH_PATH)
    _chmod_private(AUTH_PATH)


def load_auth_data() -> dict:
    changed = False
    data: dict = {}
    if os.path.exists(AUTH_PATH):
        try:
            with open(AUTH_PATH, "r", encoding="utf-8") as f:
                data = json.load(f)
        except Exception:
            data = {}

    if not data.get("username"):
        data["username"] = "admin"
        changed = True

    # Auto-migrate legacy plaintext password -> PBKDF2 hash
    if "password" in data and not data.get("password_hash"):
        data["password_hash"] = hash_password(str(data["password"]))
        data.pop("password", None)
        changed = True
    elif "password" in data:
        data.pop("password", None)
        changed = True

    if not data.get("password_hash"):
        # Fallback only if admin_auth.json never existed
        data["password_hash"] = hash_password("admin12345")
        changed = True

    if not data.get("secret_key"):
        data["secret_key"] = secrets.token_hex(32)
        changed = True

    if not isinstance(data.get("session_epoch"), int):
        data["session_epoch"] = 1
        changed = True

    if changed:
        _save_auth_data(data)

    return data


def _b64url_encode(raw: bytes) -> str:
    return base64.urlsafe_b64encode(raw).rstrip(b"=").decode("ascii")


def _b64url_decode(s: str) -> bytes:
    pad = "=" * (-len(s) % 4)
    return base64.urlsafe_b64decode(s + pad)


def create_session_token(auth_data: dict) -> str:
    payload = {
        "u": auth_data["username"],
        "e": auth_data["session_epoch"],
        "exp": int(time.time()) + SESSION_TTL_SECONDS,
    }
    payload_b64 = _b64url_encode(json.dumps(payload, separators=(",", ":")).encode("utf-8"))
    sig = hmac.new(
        auth_data["secret_key"].encode("utf-8"),
        payload_b64.encode("ascii"),
        hashlib.sha256,
    ).hexdigest()
    return f"{payload_b64}.{sig}"


def verify_session_token(token: str) -> Optional[dict]:
    if not token or "." not in token:
        return None
    try:
        payload_b64, sig = token.rsplit(".", 1)
        auth_data = load_auth_data()
        expected_sig = hmac.new(
            auth_data["secret_key"].encode("utf-8"),
            payload_b64.encode("ascii"),
            hashlib.sha256,
        ).hexdigest()
        if not hmac.compare_digest(sig, expected_sig):
            return None
        payload = json.loads(_b64url_decode(payload_b64).decode("utf-8"))
        if payload.get("exp", 0) < int(time.time()):
            return None
        if payload.get("u") != auth_data["username"]:
            return None
        if payload.get("e") != auth_data["session_epoch"]:
            return None
        return payload
    except Exception:
        return None


def _is_https_request(request: Request) -> bool:
    if request.url.scheme == "https":
        return True
    proto = request.headers.get("x-forwarded-proto", "").lower()
    return proto == "https"


def _set_session_cookie(response: Response, request: Request, token: str) -> None:
    response.set_cookie(
        key=SESSION_COOKIE_NAME,
        value=token,
        max_age=SESSION_TTL_SECONDS,
        httponly=True,
        samesite="lax",
        secure=_is_https_request(request),
        path="/",
    )


def require_admin(request: Request) -> dict:
    token = request.cookies.get(SESSION_COOKIE_NAME)
    if not token:
        auth_header = request.headers.get("authorization", "")
        if auth_header.startswith("Bearer "):
            token = auth_header[7:].strip()
    payload = verify_session_token(token or "")
    if not payload:
        raise HTTPException(status_code=401, detail="احراز هویت انجام نشده است. لطفاً دوباره وارد شوید.")
    return payload


def _client_ip(request: Request) -> str:
    return request.client.host if request.client else "unknown"


def _check_rate_limit(ip: str) -> None:
    now = time.time()
    recent = [ts for ts in _login_failures[ip] if now - ts < LOGIN_WINDOW_SECONDS]
    _login_failures[ip] = recent
    if len(recent) >= LOGIN_MAX_ATTEMPTS:
        wait = int(LOGIN_WINDOW_SECONDS - (now - recent[0]))
        raise HTTPException(
            status_code=429,
            detail=f"تلاش‌های ناموفق بیش از حد مجاز است. لطفاً {max(wait, 1)} ثانیه دیگر تلاش کنید.",
        )


# ==========================================
# Bot Config Helpers
# ==========================================
def load_bot_config() -> dict:
    if os.path.exists(BOT_CONFIG_PATH):
        try:
            with open(BOT_CONFIG_PATH, "r", encoding="utf-8") as f:
                data = json.load(f)
                if isinstance(data, dict):
                    return data
        except Exception:
            pass
    return {}


def save_bot_config(cfg: dict) -> None:
    tmp_path = BOT_CONFIG_PATH + ".tmp"
    with open(tmp_path, "w", encoding="utf-8") as f:
        json.dump(cfg, f, ensure_ascii=False, indent=2)
    os.replace(tmp_path, BOT_CONFIG_PATH)
    _chmod_private(BOT_CONFIG_PATH)


def mask_token(token: str) -> str:
    token = (token or "").strip()
    if not token:
        return ""
    if len(token) <= 12:
        return "***"
    return f"{token[:8]}...{token[-6:]}"


def get_bot_service_status() -> str:
    if os.name == "nt":
        return "local-windows"
    try:
        res = subprocess.run(
            ["systemctl", "is-active", "proxy-bot"],
            capture_output=True,
            text=True,
            timeout=5,
        )
        return (res.stdout or res.stderr or "unknown").strip()
    except Exception:
        return "unknown"


def get_bot_service_logs(lines: int = 20) -> str:
    if os.name == "nt":
        return "محیط تست ویندوز"
    try:
        res = subprocess.run(
            ["journalctl", "-u", "proxy-bot", "-n", str(lines), "--no-pager", "-o", "short-iso"],
            capture_output=True,
            text=True,
            timeout=5,
        )
        out = (res.stdout or res.stderr or "").strip()
        return out[-2500:] if len(out) > 2500 else out
    except Exception as e:
        return f"خطا در خواندن لاگ: {e}"


def restart_bot_service() -> tuple[bool, str]:
    if os.name == "nt":
        return True, "تنظیمات ذخیره شد (در محیط ویندوز سرویس systemd وجود ندارد)."
    try:
        res = subprocess.run(
            ["systemctl", "restart", "proxy-bot"],
            capture_output=True,
            text=True,
            timeout=15,
        )
        if res.returncode == 0:
            return True, "سرویس ربات با موفقیت ری‌استارت شد."
        return False, (res.stderr or res.stdout or "خطا در ری‌استارت سرویس ربات").strip()
    except Exception as e:
        return False, str(e)


# ==========================================
# Database Setup (WAL + Busy Timeout)
# ==========================================
def get_db() -> sqlite3.Connection:
    conn = sqlite3.connect(DB_PATH, timeout=20.0)
    conn.row_factory = sqlite3.Row
    conn.execute("PRAGMA journal_mode=WAL")
    conn.execute("PRAGMA busy_timeout=15000")
    return conn


@contextmanager
def db_conn():
    conn = get_db()
    try:
        yield conn
        conn.commit()
    except Exception:
        conn.rollback()
        raise
    finally:
        conn.close()


def _column_exists(cursor: sqlite3.Cursor, table: str, column: str) -> bool:
    cursor.execute(f"PRAGMA table_info({table})")
    return any(row["name"] == column for row in cursor.fetchall())


def setup_database() -> None:
    with db_conn() as conn:
        cursor = conn.cursor()
        cursor.execute(
            """CREATE TABLE IF NOT EXISTS stores (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                name TEXT NOT NULL,
                panel_id INTEGER DEFAULT 0,
                inbound_port INTEGER DEFAULT 0,
                prefix TEXT DEFAULT '',
                counter INTEGER DEFAULT 1
            )"""
        )
        cursor.execute(
            """CREATE TABLE IF NOT EXISTS packages (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                store_id INTEGER NOT NULL,
                name TEXT NOT NULL,
                volume REAL DEFAULT 0,
                days INTEGER DEFAULT 0,
                suffix TEXT DEFAULT '',
                counter INTEGER DEFAULT 1
            )"""
        )
        cursor.execute(
            """CREATE TABLE IF NOT EXISTS users (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                chat_id TEXT NOT NULL,
                owner_name TEXT DEFAULT '',
                allowed_stores TEXT DEFAULT '',
                is_admin INTEGER DEFAULT 0
            )"""
        )
        cursor.execute(
            """CREATE TABLE IF NOT EXISTS configs_log (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                store_id INTEGER,
                package_name TEXT,
                volume REAL DEFAULT 0,
                created_at DATETIME DEFAULT CURRENT_TIMESTAMP,
                user_chat_id TEXT DEFAULT ''
            )"""
        )
        cursor.execute(
            """CREATE TABLE IF NOT EXISTS settings (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                vpn_config TEXT DEFAULT ''
            )"""
        )
        cursor.execute(
            """CREATE TABLE IF NOT EXISTS panels (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                name TEXT NOT NULL,
                xui_url TEXT NOT NULL,
                xui_user TEXT DEFAULT '',
                xui_pass TEXT DEFAULT '',
                vpn_config TEXT DEFAULT '',
                sub_url TEXT DEFAULT '',
                api_token TEXT DEFAULT ''
            )"""
        )

        # Safe additive migrations for existing databases
        if not _column_exists(cursor, "stores", "panel_id"):
            cursor.execute("ALTER TABLE stores ADD COLUMN panel_id INTEGER DEFAULT 0")
        if not _column_exists(cursor, "stores", "counter"):
            cursor.execute("ALTER TABLE stores ADD COLUMN counter INTEGER DEFAULT 1")
        if not _column_exists(cursor, "panels", "vpn_config"):
            cursor.execute("ALTER TABLE panels ADD COLUMN vpn_config TEXT DEFAULT ''")
        if not _column_exists(cursor, "panels", "sub_url"):
            cursor.execute("ALTER TABLE panels ADD COLUMN sub_url TEXT DEFAULT ''")
        if not _column_exists(cursor, "panels", "api_token"):
            cursor.execute("ALTER TABLE panels ADD COLUMN api_token TEXT DEFAULT ''")
        if not _column_exists(cursor, "packages", "counter"):
            cursor.execute("ALTER TABLE packages ADD COLUMN counter INTEGER DEFAULT 1")
            try:
                cursor.execute(
                    "UPDATE packages SET counter = COALESCE((SELECT counter FROM stores WHERE stores.id = packages.store_id), 1)"
                )
            except Exception:
                pass
        if not _column_exists(cursor, "users", "is_admin"):
            cursor.execute("ALTER TABLE users ADD COLUMN is_admin INTEGER DEFAULT 0")
        if not _column_exists(cursor, "configs_log", "user_chat_id"):
            cursor.execute("ALTER TABLE configs_log ADD COLUMN user_chat_id TEXT DEFAULT ''")

        cursor.execute("UPDATE stores SET counter = 1 WHERE counter IS NULL")
        cursor.execute("UPDATE packages SET counter = 1 WHERE counter IS NULL")
        cursor.execute("UPDATE panels SET api_token = '' WHERE api_token IS NULL")
        cursor.execute("UPDATE panels SET vpn_config = '' WHERE vpn_config IS NULL")
        cursor.execute("UPDATE panels SET sub_url = '' WHERE sub_url IS NULL")


setup_database()
load_auth_data()


# ==========================================
# Pydantic Models with Clean Validation
# ==========================================
class LoginRequest(BaseModel):
    username: str
    password: str


class AdminUpdateRequest(BaseModel):
    current_password: str
    new_username: Optional[str] = ""
    new_password: Optional[str] = ""


class BotTokenUpdateRequest(BaseModel):
    bot_token: str

    @field_validator("bot_token")
    @classmethod
    def validate_bot_token(cls, v: str) -> str:
        v = v.strip()
        if not re.match(r"^\d+:[A-Za-z0-9_-]{20,}$", v):
            raise ValueError("فرمت توکن ربات تلگرام نامعتبر است (مثال: 123456789:AAH...).")
        return v


class PanelCreate(BaseModel):
    name: str
    xui_url: str
    xui_user: Optional[str] = ""
    xui_pass: Optional[str] = ""
    vpn_config: Optional[str] = ""
    sub_url: Optional[str] = ""
    api_token: Optional[str] = ""

    @field_validator("name")
    @classmethod
    def clean_name(cls, v: str) -> str:
        v = v.strip()
        if not v:
            raise ValueError("نام سرور الزامی است.")
        return v

    @field_validator("xui_url")
    @classmethod
    def clean_url(cls, v: str) -> str:
        v = v.strip().rstrip("/")
        if not (v.startswith("http://") or v.startswith("https://")):
            raise ValueError("آدرس سرور باید با http:// یا https:// شروع شود.")
        return v

    @field_validator("xui_user", "xui_pass", "vpn_config", "sub_url", "api_token", mode="before")
    @classmethod
    def clean_optional_str(cls, v: Any) -> str:
        return "" if v is None else str(v).strip()


class StoreCreate(BaseModel):
    name: str
    panel_id: int
    inbound_port: int
    prefix: Optional[str] = ""

    @field_validator("name")
    @classmethod
    def clean_name(cls, v: str) -> str:
        v = v.strip()
        if not v:
            raise ValueError("نام فروشگاه الزامی است.")
        return v

    @field_validator("panel_id", mode="before")
    @classmethod
    def parse_panel_id(cls, v: Any) -> int:
        if v in ("", None):
            raise ValueError("انتخاب سرور الزامی است.")
        iv = int(v)
        if iv <= 0:
            raise ValueError("سرور انتخاب‌شده نامعتبر است.")
        return iv

    @field_validator("inbound_port", mode="before")
    @classmethod
    def parse_port(cls, v: Any) -> int:
        if v in ("", None):
            raise ValueError("شماره پورت Inbound الزامی است.")
        iv = int(v)
        if not (1 <= iv <= 65535):
            raise ValueError("پورت باید عددی بین ۱ تا ۶۵۵۳۵ باشد.")
        return iv

    @field_validator("prefix", mode="before")
    @classmethod
    def clean_prefix(cls, v: Any) -> str:
        return "" if v is None else str(v).strip()


class PackageCreate(BaseModel):
    store_id: int
    name: str
    volume: float = 0
    days: int = 0
    suffix: Optional[str] = ""
    counter: int = 1

    @field_validator("store_id", mode="before")
    @classmethod
    def parse_store_id(cls, v: Any) -> int:
        if v in ("", None):
            raise ValueError("انتخاب فروشگاه الزامی است.")
        iv = int(v)
        if iv <= 0:
            raise ValueError("فروشگاه انتخاب‌شده نامعتبر است.")
        return iv

    @field_validator("name")
    @classmethod
    def clean_name(cls, v: str) -> str:
        v = v.strip()
        if not v:
            raise ValueError("نام پکیج الزامی است.")
        return v

    @field_validator("volume", mode="before")
    @classmethod
    def parse_volume(cls, v: Any) -> float:
        if v in ("", None):
            return 0.0
        fv = float(v)
        if fv < 0:
            raise ValueError("حجم نمی‌تواند منفی باشد.")
        return fv

    @field_validator("days", mode="before")
    @classmethod
    def parse_days(cls, v: Any) -> int:
        if v in ("", None):
            return 0
        iv = int(float(v))
        if iv < 0:
            raise ValueError("تعداد روز نمی‌تواند منفی باشد.")
        return iv

    @field_validator("counter", mode="before")
    @classmethod
    def parse_counter(cls, v: Any) -> int:
        if v in ("", None):
            return 1
        iv = int(float(v))
        return max(iv, 1)

    @field_validator("suffix", mode="before")
    @classmethod
    def clean_suffix(cls, v: Any) -> str:
        return "" if v is None else str(v).strip()


class UserCreate(BaseModel):
    chat_id: str
    owner_name: Optional[str] = ""
    allowed_stores: List[Union[int, str]] = []
    is_admin: bool = False

    @field_validator("chat_id", mode="before")
    @classmethod
    def clean_chat_id(cls, v: Any) -> str:
        s = "" if v is None else str(v).strip()
        if not re.match(r"^-?\d+$", s):
            raise ValueError("Chat ID باید عدد صحیح باشد.")
        return s

    @field_validator("owner_name", mode="before")
    @classmethod
    def clean_owner_name(cls, v: Any) -> str:
        return "" if v is None else str(v).strip()

    @field_validator("allowed_stores", mode="before")
    @classmethod
    def clean_allowed_stores(cls, v: Any) -> List[int]:
        if not v:
            return []
        if isinstance(v, str):
            v = [x for x in v.split(",") if x.strip()]
        result = []
        for item in v:
            s = str(item).strip()
            if s.isdigit():
                result.append(int(s))
        return sorted(set(result))


# ==========================================
# Auth Routes
# ==========================================
@app.post("/api/login")
def api_login(body: LoginRequest, request: Request, response: Response):
    ip = _client_ip(request)
    _check_rate_limit(ip)
    auth_data = load_auth_data()
    user_ok = hmac.compare_digest(body.username.strip(), auth_data["username"])
    pass_ok = verify_password(body.password, auth_data["password_hash"])
    if not (user_ok and pass_ok):
        _login_failures[ip].append(time.time())
        raise HTTPException(status_code=401, detail="نام کاربری یا رمز عبور اشتباه است.")
    _login_failures.pop(ip, None)
    token = create_session_token(auth_data)
    _set_session_cookie(response, request, token)
    return {"status": "success", "username": auth_data["username"]}


@app.post("/api/logout")
def api_logout(response: Response):
    response.delete_cookie(key=SESSION_COOKIE_NAME, path="/")
    return {"status": "success"}


@app.get("/api/me")
def api_me(admin: dict = Depends(require_admin)):
    return {"authenticated": True, "username": admin["u"]}


# ==========================================
# Protected Settings Routes (Bot Token & Admin Credentials)
# ==========================================
@app.get("/api/settings/bot")
def get_bot_settings(admin: dict = Depends(require_admin)):
    cfg = load_bot_config()
    token = cfg.get("bot_token", "")
    return {
        "configured": bool(token),
        "token_masked": mask_token(token),
        "service_status": get_bot_service_status(),
        "logs": get_bot_service_logs(20),
    }


@app.post("/api/settings/bot")
def update_bot_settings(body: BotTokenUpdateRequest, admin: dict = Depends(require_admin)):
    cfg = load_bot_config()
    cfg["bot_token"] = body.bot_token
    save_bot_config(cfg)
    ok, msg = restart_bot_service()
    return {
        "status": "success" if ok else "warning",
        "token_masked": mask_token(body.bot_token),
        "service_status": get_bot_service_status(),
        "logs": get_bot_service_logs(20),
        "message": msg,
    }


@app.post("/api/settings/bot/restart")
def restart_bot_endpoint(admin: dict = Depends(require_admin)):
    ok, msg = restart_bot_service()
    if not ok:
        raise HTTPException(status_code=500, detail=msg)
    return {
        "status": "success",
        "service_status": get_bot_service_status(),
        "logs": get_bot_service_logs(20),
        "message": msg,
    }


@app.post("/api/settings/admin")
def update_admin_credentials(
    body: AdminUpdateRequest,
    request: Request,
    response: Response,
    admin: dict = Depends(require_admin),
):
    auth_data = load_auth_data()
    if not verify_password(body.current_password, auth_data["password_hash"]):
        raise HTTPException(status_code=400, detail="رمز عبور فعلی اشتباه است.")

    new_user = (body.new_username or "").strip()
    new_pass = body.new_password or ""
    if not new_user and not new_pass:
        raise HTTPException(status_code=400, detail="حداقل نام کاربری جدید یا رمز عبور جدید را وارد کنید.")
    if new_pass and len(new_pass) < 6:
        raise HTTPException(status_code=400, detail="رمز عبور جدید باید حداقل ۶ کاراکتر باشد.")

    if new_user:
        auth_data["username"] = new_user
    if new_pass:
        auth_data["password_hash"] = hash_password(new_pass)
    auth_data["session_epoch"] = int(auth_data.get("session_epoch", 1)) + 1
    _save_auth_data(auth_data)

    # Refresh session cookie for the current admin; all other sessions are invalidated
    token = create_session_token(auth_data)
    _set_session_cookie(response, request, token)
    return {"status": "success", "username": auth_data["username"]}


# ==========================================
# Protected Backup & Restore
# ==========================================
@app.get("/api/backup")
def download_backup(admin: dict = Depends(require_admin)):
    if not os.path.exists(DB_PATH):
        raise HTTPException(status_code=404, detail="فایل دیتابیس یافت نشد.")
    # Checkpoint WAL so downloaded DB file has all latest committed writes
    try:
        with db_conn() as conn:
            conn.execute("PRAGMA wal_checkpoint(TRUNCATE)")
    except Exception:
        pass
    file_name = f"panel_backup_{datetime.datetime.now().strftime('%Y%m%d_%H%M')}.db"
    return FileResponse(DB_PATH, media_type="application/octet-stream", filename=file_name)


@app.post("/api/restore")
async def restore_backup(file: UploadFile = File(...), admin: dict = Depends(require_admin)):
    content = await file.read()
    if len(content) < 100 or not content.startswith(b"SQLite format 3\x00"):
        raise HTTPException(status_code=400, detail="فایل آپلودشده یک دیتابیس SQLite معتبر نیست.")

    fd, tmp_path = tempfile.mkstemp(prefix="restore_", suffix=".db", dir=BASE_DIR)
    try:
        with os.fdopen(fd, "wb") as f:
            f.write(content)
        # Integrity check before overwriting live DB
        test_conn = sqlite3.connect(tmp_path)
        try:
            res = test_conn.execute("PRAGMA integrity_check").fetchone()
            if not res or res[0] != "ok":
                raise HTTPException(status_code=400, detail="فایل دیتابیس خراب است.")
        finally:
            test_conn.close()

        if os.path.exists(DB_PATH):
            shutil.copy2(DB_PATH, DB_PATH + ".bak")
        for suffix in ("-wal", "-shm"):
            p = DB_PATH + suffix
            if os.path.exists(p):
                try:
                    os.remove(p)
                except OSError:
                    pass
        os.replace(tmp_path, DB_PATH)
        setup_database()
        restart_bot_service()
        return {"status": "success"}
    except HTTPException:
        if os.path.exists(tmp_path):
            os.remove(tmp_path)
        raise
    except Exception as e:
        if os.path.exists(tmp_path):
            os.remove(tmp_path)
        raise HTTPException(status_code=500, detail=f"خطا در بازگردانی دیتابیس: {e}")


# ==========================================
# Protected Stats & Reports
# ==========================================
@app.get("/api/stats")
def get_stats(admin: dict = Depends(require_admin)):
    with db_conn() as conn:
        cursor = conn.cursor()
        stores_count = cursor.execute("SELECT COUNT(*) FROM stores").fetchone()[0]
        total_configs = cursor.execute("SELECT COUNT(*) FROM configs_log").fetchone()[0]
        total_volume = cursor.execute("SELECT COALESCE(SUM(volume), 0) FROM configs_log").fetchone()[0]
        store_stats = [
            dict(row)
            for row in cursor.execute(
                """SELECT stores.id, stores.name,
                          COUNT(configs_log.id) AS config_count,
                          COALESCE(SUM(configs_log.volume), 0) AS total_volume
                   FROM stores
                   LEFT JOIN configs_log ON stores.id = configs_log.store_id
                   GROUP BY stores.id
                   ORDER BY stores.id DESC"""
            ).fetchall()
        ]
    server_time = datetime.datetime.now().strftime("%Y-%m-%d %H:%M:%S")
    return {
        "total_configs": total_configs,
        "total_volume": round(float(total_volume), 2),
        "active_stores": stores_count,
        "store_stats": store_stats,
        "server_time": server_time,
    }


@app.get("/api/reports")
def get_reports(
    store_id: int,
    start_date: str,
    end_date: str,
    admin: dict = Depends(require_admin),
):
    with db_conn() as conn:
        cursor = conn.cursor()
        if store_id == 0:
            rows = cursor.execute(
                """SELECT package_name, COUNT(*) AS count, COALESCE(SUM(volume), 0) AS total_volume
                   FROM configs_log
                   WHERE created_at >= ? AND created_at <= ?
                   GROUP BY package_name""",
                (start_date, end_date),
            ).fetchall()
        else:
            rows = cursor.execute(
                """SELECT package_name, COUNT(*) AS count, COALESCE(SUM(volume), 0) AS total_volume
                   FROM configs_log
                   WHERE store_id = ? AND created_at >= ? AND created_at <= ?
                   GROUP BY package_name""",
                (store_id, start_date, end_date),
            ).fetchall()
    return [dict(row) for row in rows]


# ==========================================
# Protected Panels CRUD + Connection Test
# ==========================================
@app.get("/api/panels")
def get_panels(admin: dict = Depends(require_admin)):
    with db_conn() as conn:
        rows = conn.execute("SELECT * FROM panels ORDER BY id DESC").fetchall()
    return [dict(row) for row in rows]


@app.post("/api/panels")
def create_panel(panel: PanelCreate, admin: dict = Depends(require_admin)):
    if not panel.api_token and (not panel.xui_user or not panel.xui_pass):
        raise HTTPException(
            status_code=400,
            detail="باید یا «یوزرنیم و پسورد X-UI» را وارد کنید یا «API Token سنایی v3».",
        )
    with db_conn() as conn:
        cur = conn.execute(
            """INSERT INTO panels (name, xui_url, xui_user, xui_pass, vpn_config, sub_url, api_token)
               VALUES (?, ?, ?, ?, ?, ?, ?)""",
            (
                panel.name,
                panel.xui_url,
                panel.xui_user,
                panel.xui_pass,
                panel.vpn_config,
                panel.sub_url,
                panel.api_token,
            ),
        )
        new_id = cur.lastrowid
    return {"status": "success", "id": new_id}


@app.put("/api/panels/{item_id}")
def update_panel(item_id: int, panel: PanelCreate, admin: dict = Depends(require_admin)):
    with db_conn() as conn:
        existing = conn.execute("SELECT * FROM panels WHERE id = ?", (item_id,)).fetchone()
        if not existing:
            raise HTTPException(status_code=404, detail="سرور مورد نظر یافت نشد.")
        final_pass = panel.xui_pass if panel.xui_pass else existing["xui_pass"]
        final_token = panel.api_token if panel.api_token is not None else existing["api_token"]
        conn.execute(
            """UPDATE panels
               SET name=?, xui_url=?, xui_user=?, xui_pass=?, vpn_config=?, sub_url=?, api_token=?
               WHERE id=?""",
            (
                panel.name,
                panel.xui_url,
                panel.xui_user,
                final_pass,
                panel.vpn_config,
                panel.sub_url,
                final_token,
                item_id,
            ),
        )
    return {"status": "success"}


@app.delete("/api/panels/{item_id}")
def delete_panel(item_id: int, admin: dict = Depends(require_admin)):
    with db_conn() as conn:
        conn.execute("DELETE FROM panels WHERE id = ?", (item_id,))
    return {"status": "success"}


@app.post("/api/panels/test")
async def test_panel_connection(panel: PanelCreate, admin: dict = Depends(require_admin)):
    try:
        from bot import test_xui_connection
    except Exception as e:
        raise HTTPException(status_code=500, detail=f"ماژول اتصال در دسترس نیست: {e}")
    ok, msg = await test_xui_connection(
        url=panel.xui_url,
        user=panel.xui_user or "",
        pwd=panel.xui_pass or "",
        vpn_config=panel.vpn_config or "",
        api_token=panel.api_token or "",
    )
    return {"success": ok, "message": msg}


# ==========================================
# Protected Stores CRUD
# ==========================================
@app.get("/api/stores")
def get_stores(admin: dict = Depends(require_admin)):
    with db_conn() as conn:
        rows = conn.execute(
            """SELECT stores.*, panels.name AS panel_name
               FROM stores
               LEFT JOIN panels ON stores.panel_id = panels.id
               ORDER BY stores.id DESC"""
        ).fetchall()
    return [dict(row) for row in rows]


@app.post("/api/stores")
def create_store(store: StoreCreate, admin: dict = Depends(require_admin)):
    with db_conn() as conn:
        cur = conn.execute(
            "INSERT INTO stores (name, panel_id, inbound_port, prefix, counter) VALUES (?, ?, ?, ?, 1)",
            (store.name, store.panel_id, store.inbound_port, store.prefix),
        )
        new_id = cur.lastrowid
    return {"status": "success", "id": new_id}


@app.put("/api/stores/{item_id}")
def update_store(item_id: int, store: StoreCreate, admin: dict = Depends(require_admin)):
    with db_conn() as conn:
        cur = conn.execute(
            "UPDATE stores SET name=?, panel_id=?, inbound_port=?, prefix=? WHERE id=?",
            (store.name, store.panel_id, store.inbound_port, store.prefix, item_id),
        )
        if cur.rowcount == 0:
            raise HTTPException(status_code=404, detail="فروشگاه یافت نشد.")
    return {"status": "success"}


@app.delete("/api/stores/{item_id}")
def delete_store(item_id: int, admin: dict = Depends(require_admin)):
    with db_conn() as conn:
        conn.execute("DELETE FROM packages WHERE store_id = ?", (item_id,))
        conn.execute("DELETE FROM stores WHERE id = ?", (item_id,))
    return {"status": "success"}


# ==========================================
# Protected Packages CRUD
# ==========================================
@app.get("/api/packages")
def get_packages(admin: dict = Depends(require_admin)):
    with db_conn() as conn:
        rows = conn.execute(
            """SELECT packages.*, stores.name AS store_name
               FROM packages
               LEFT JOIN stores ON packages.store_id = stores.id
               ORDER BY packages.id DESC"""
        ).fetchall()
    return [dict(row) for row in rows]


@app.post("/api/packages")
def create_package(pkg: PackageCreate, admin: dict = Depends(require_admin)):
    with db_conn() as conn:
        cur = conn.execute(
            """INSERT INTO packages (store_id, name, volume, days, suffix, counter)
               VALUES (?, ?, ?, ?, ?, ?)""",
            (pkg.store_id, pkg.name, pkg.volume, pkg.days, pkg.suffix, pkg.counter),
        )
        new_id = cur.lastrowid
    return {"status": "success", "id": new_id}


@app.put("/api/packages/{item_id}")
def update_package(item_id: int, pkg: PackageCreate, admin: dict = Depends(require_admin)):
    with db_conn() as conn:
        cur = conn.execute(
            """UPDATE packages
               SET store_id=?, name=?, volume=?, days=?, suffix=?, counter=?
               WHERE id=?""",
            (pkg.store_id, pkg.name, pkg.volume, pkg.days, pkg.suffix, pkg.counter, item_id),
        )
        if cur.rowcount == 0:
            raise HTTPException(status_code=404, detail="پکیج یافت نشد.")
    return {"status": "success"}


@app.delete("/api/packages/{item_id}")
def delete_package(item_id: int, admin: dict = Depends(require_admin)):
    with db_conn() as conn:
        conn.execute("DELETE FROM packages WHERE id = ?", (item_id,))
    return {"status": "success"}


# ==========================================
# Protected Users CRUD (With Edit & Duplicate Prevention)
# ==========================================
@app.get("/api/users")
def get_users(admin: dict = Depends(require_admin)):
    with db_conn() as conn:
        rows = conn.execute("SELECT * FROM users ORDER BY id DESC").fetchall()
    result = []
    for row in rows:
        item = dict(row)
        item["is_admin"] = bool(item.get("is_admin", 0))
        result.append(item)
    return result


@app.post("/api/users")
def create_user(user: UserCreate, admin: dict = Depends(require_admin)):
    stores_str = ",".join(map(str, user.allowed_stores))
    with db_conn() as conn:
        dup = conn.execute("SELECT id FROM users WHERE chat_id = ?", (user.chat_id,)).fetchone()
        if dup:
            raise HTTPException(
                status_code=400,
                detail="این Chat ID قبلاً ثبت شده است. برای تغییر دسترسی از دکمه ویرایش استفاده کنید.",
            )
        cur = conn.execute(
            "INSERT INTO users (chat_id, owner_name, allowed_stores, is_admin) VALUES (?, ?, ?, ?)",
            (user.chat_id, user.owner_name, stores_str, 1 if user.is_admin else 0),
        )
        new_id = cur.lastrowid
    return {"status": "success", "id": new_id}


@app.put("/api/users/{item_id}")
def update_user(item_id: int, user: UserCreate, admin: dict = Depends(require_admin)):
    stores_str = ",".join(map(str, user.allowed_stores))
    with db_conn() as conn:
        dup = conn.execute(
            "SELECT id FROM users WHERE chat_id = ? AND id != ?", (user.chat_id, item_id)
        ).fetchone()
        if dup:
            raise HTTPException(status_code=400, detail="این Chat ID برای نماینده دیگری ثبت شده است.")
        cur = conn.execute(
            "UPDATE users SET chat_id=?, owner_name=?, allowed_stores=?, is_admin=? WHERE id=?",
            (user.chat_id, user.owner_name, stores_str, 1 if user.is_admin else 0, item_id),
        )
        if cur.rowcount == 0:
            raise HTTPException(status_code=404, detail="نماینده یافت نشد.")
    return {"status": "success"}


@app.delete("/api/users/{item_id}")
def delete_user(item_id: int, admin: dict = Depends(require_admin)):
    with db_conn() as conn:
        conn.execute("DELETE FROM users WHERE id = ?", (item_id,))
    return {"status": "success"}


# ==========================================
# Serve Panel UI
# ==========================================
@app.get("/", response_class=HTMLResponse)
async def serve_panel():
    with open(PANEL_HTML_PATH, "r", encoding="utf-8") as f:
        return f.read()


def resolve_panel_port() -> int:
    env_port = os.environ.get("PANEL_PORT", "").strip()
    if env_port.isdigit():
        return int(env_port)
    cfg = load_bot_config()
    cfg_port = cfg.get("panel_port")
    if isinstance(cfg_port, int) and 1 <= cfg_port <= 65535:
        return cfg_port
    if isinstance(cfg_port, str) and cfg_port.isdigit():
        return int(cfg_port)
    return DEFAULT_PANEL_PORT


if __name__ == "__main__":
    uvicorn.run(app, host="0.0.0.0", port=resolve_panel_port())

PROXY_MANAGER_EOF

cat << 'PROXY_MANAGER_EOF' > /root/Proxy-Manager/bot.py
from __future__ import annotations

import asyncio
import base64
import datetime
import html
import json
import logging
import os
import re
import secrets
import shutil
import socket
import sqlite3
import urllib.parse
import uuid
from contextlib import asynccontextmanager, contextmanager
from urllib.parse import parse_qs, urlparse

import aiohttp
from aiohttp_socks import ProxyConnector
from aiogram import Bot, Dispatcher, F, types
from aiogram.filters import Command, CommandStart
from aiogram.fsm.context import FSMContext
from aiogram.fsm.state import State, StatesGroup
from aiogram.types import KeyboardButton, ReplyKeyboardMarkup
from aiogram.utils.keyboard import InlineKeyboardBuilder

BASE_DIR = os.path.dirname(os.path.abspath(__file__))
DB_PATH = os.path.join(BASE_DIR, "panel_database.db")
BOT_CONFIG_PATH = os.path.join(BASE_DIR, "bot_config.json")


def load_bot_token() -> str:
    env_tok = os.environ.get("BOT_TOKEN", "").strip()
    if env_tok:
        return env_tok
    if os.path.exists(BOT_CONFIG_PATH):
        try:
            with open(BOT_CONFIG_PATH, "r", encoding="utf-8") as f:
                data = json.load(f)
                return str(data.get("bot_token", "")).strip()
        except Exception:
            pass
    return ""


def get_db() -> sqlite3.Connection:
    conn = sqlite3.connect(DB_PATH, timeout=20.0)
    conn.row_factory = sqlite3.Row
    conn.execute("PRAGMA journal_mode=WAL")
    conn.execute("PRAGMA busy_timeout=15000")
    return conn


@contextmanager
def db_conn():
    conn = get_db()
    try:
        yield conn
        conn.commit()
    except Exception:
        conn.rollback()
        raise
    finally:
        conn.close()


def get_free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


# ==========================================
# Xray Tunnel Support (for panel-to-panel routing)
# ==========================================
def build_xray_outbound(link: str):
    if not link:
        return None
    link = link.strip()
    if "://" not in link:
        return None
    proto = link.split("://", 1)[0].lower()

    if proto == "vmess":
        try:
            b64_data = link.split("://", 1)[1].strip()
            pad = "=" * (-len(b64_data) % 4)
            v_data = json.loads(base64.b64decode(b64_data + pad).decode("utf-8"))
            net = v_data.get("net", "tcp")
            outbound = {
                "protocol": "vmess",
                "settings": {
                    "vnext": [
                        {
                            "address": v_data.get("add"),
                            "port": int(v_data.get("port", 443)),
                            "users": [
                                {
                                    "id": v_data.get("id"),
                                    "alterId": int(v_data.get("aid", 0)),
                                    "security": v_data.get("scy", "auto") or "auto",
                                }
                            ],
                        }
                    ]
                },
                "streamSettings": {
                    "network": net,
                    "security": "tls" if str(v_data.get("tls", "")).lower() in ("tls", "1", "true") else "none",
                },
            }
            if outbound["streamSettings"]["security"] == "tls":
                outbound["streamSettings"]["tlsSettings"] = {
                    "serverName": v_data.get("sni") or v_data.get("host") or v_data.get("add"),
                    "allowInsecure": True,
                }
            if net == "ws":
                outbound["streamSettings"]["wsSettings"] = {
                    "path": v_data.get("path", "/"),
                    "headers": {"Host": v_data.get("host", "")},
                }
            elif net == "grpc":
                outbound["streamSettings"]["grpcSettings"] = {"serviceName": v_data.get("path", "")}
            elif net == "httpupgrade":
                outbound["streamSettings"]["httpupgradeSettings"] = {
                    "path": v_data.get("path", "/"),
                    "host": v_data.get("host", ""),
                }
            elif net in ("xhttp", "splithttp"):
                outbound["streamSettings"]["xhttpSettings"] = {
                    "path": v_data.get("path", "/"),
                    "host": v_data.get("host", ""),
                }
            return outbound
        except Exception:
            return None

    if proto == "vless":
        try:
            parsed = urlparse(link)
            qs = parse_qs(parsed.query, keep_blank_values=True)

            def get_qs(key: str, default: str = "") -> str:
                return (qs.get(key, [""])[0] or default).strip()

            flow_val = get_qs("flow", "")
            sec_val = get_qs("security", "none")
            net_val = get_qs("type", "tcp")
            if net_val == "raw":
                net_val = "tcp"
            enc_val = get_qs("encryption", "none")

            user_obj = {"id": parsed.username, "encryption": enc_val}
            if flow_val:
                user_obj["flow"] = flow_val

            outbound = {
                "protocol": "vless",
                "settings": {
                    "vnext": [
                        {
                            "address": parsed.hostname,
                            "port": int(parsed.port or 443),
                            "users": [user_obj],
                        }
                    ]
                },
                "streamSettings": {"network": net_val, "security": sec_val},
            }

            if sec_val == "tls":
                outbound["streamSettings"]["tlsSettings"] = {
                    "serverName": get_qs("sni", parsed.hostname or ""),
                    "fingerprint": get_qs("fp", "chrome"),
                    "allowInsecure": True,
                }
            elif sec_val == "reality":
                outbound["streamSettings"]["realitySettings"] = {
                    "serverName": get_qs("sni", parsed.hostname or ""),
                    "fingerprint": get_qs("fp", "chrome"),
                    "publicKey": get_qs("pbk", ""),
                    "shortId": get_qs("sid", ""),
                    "spiderX": get_qs("spx", "/"),
                }

            if net_val == "ws":
                outbound["streamSettings"]["wsSettings"] = {
                    "path": get_qs("path", "/"),
                    "headers": {"Host": get_qs("host", "")},
                }
            elif net_val == "grpc":
                outbound["streamSettings"]["grpcSettings"] = {"serviceName": get_qs("serviceName", "")}
            elif net_val == "httpupgrade":
                outbound["streamSettings"]["httpupgradeSettings"] = {
                    "path": get_qs("path", "/"),
                    "host": get_qs("host", ""),
                }
            elif net_val in ("xhttp", "splithttp"):
                xhttp_cfg = {"path": get_qs("path", "/"), "host": get_qs("host", "")}
                mode_val = get_qs("mode", "")
                if mode_val:
                    xhttp_cfg["mode"] = mode_val
                outbound["streamSettings"]["xhttpSettings"] = xhttp_cfg
            return outbound
        except Exception:
            return None

    return None


@asynccontextmanager
async def xray_proxy_context(vpn_config: str):
    if not vpn_config or not vpn_config.strip():
        yield None
        return

    outbound = build_xray_outbound(vpn_config)
    if not outbound:
        yield "error:xray_crashed"
        return

    local_port = get_free_port()
    config = {
        "log": {"loglevel": "warning"},
        "inbounds": [
            {
                "port": local_port,
                "listen": "127.0.0.1",
                "protocol": "socks",
                "settings": {"udp": True},
            }
        ],
        "outbounds": [outbound],
    }

    config_path = f"/tmp/xray_tunnel_{local_port}_{secrets.token_hex(4)}.json"
    with open(config_path, "w", encoding="utf-8") as f:
        json.dump(config, f, indent=2)

    xray_bin = shutil.which("xray") or "/usr/local/bin/xray"
    if not os.path.exists(xray_bin):
        yield "error:xray_crashed:فایل اجرایی xray روی سرور یافت نشد"
        return

    process = None
    try:
        process = await asyncio.create_subprocess_exec(
            xray_bin,
            "run",
            "-c",
            config_path,
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.PIPE,
        )

        connected = False
        for _ in range(30):
            if process.returncode is not None:
                break
            try:
                with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
                    s.settimeout(0.1)
                    if s.connect_ex(("127.0.0.1", local_port)) == 0:
                        connected = True
                        break
            except Exception:
                pass
            await asyncio.sleep(0.1)

        if not connected or process.returncode is not None:
            err_snippet = ""
            try:
                if process.returncode is None:
                    process.terminate()
                out_b, err_b = await asyncio.wait_for(process.communicate(), timeout=2)
                raw_err = (err_b or out_b or b"").decode("utf-8", errors="ignore").strip()
                if raw_err:
                    err_snippet = raw_err.splitlines()[-1][:220]
            except Exception:
                pass
            yield f"error:xray_crashed:{err_snippet}"
            return

        yield f"socks5://127.0.0.1:{local_port}"
    finally:
        if process:
            try:
                process.terminate()
                await process.wait()
            except Exception:
                pass
        if os.path.exists(config_path):
            try:
                os.remove(config_path)
            except Exception:
                pass


# ==========================================
# Fallback Link Builder (3x-ui v2 & v3 compatible)
# ==========================================
def build_vless_link(
    client_uuid: str,
    default_ip: str,
    inbound_port: int,
    stream_settings: dict,
    remark: str,
    flow: str = "",
    encryption: str = "none",
) -> str:
    net = stream_settings.get("network", "tcp")
    sec = stream_settings.get("security", "none")
    ext_proxies = stream_settings.get("externalProxy", [])
    server_ip = default_ip
    port = inbound_port
    if ext_proxies and isinstance(ext_proxies, list) and len(ext_proxies) > 0:
        first_ext = ext_proxies[0]
        if isinstance(first_ext, dict):
            server_ip = first_ext.get("dest") or default_ip
            port = first_ext.get("port") or inbound_port
            if first_ext.get("forceTls") in ("tls", "none"):
                sec = first_ext["forceTls"]

    params = {"type": net, "security": sec}
    if encryption and encryption != "none":
        params["encryption"] = encryption

    if sec == "tls":
        tls = stream_settings.get("tlsSettings", {}) or {}
        tls_inner = tls.get("settings", {}) or {}
        sni = tls.get("serverName") or tls_inner.get("serverName")
        fp = tls.get("fingerprint") or tls_inner.get("fingerprint")
        alpn = tls.get("alpn")
        if sni:
            params["sni"] = sni
        if fp:
            params["fp"] = fp
        if alpn:
            params["alpn"] = ",".join(alpn) if isinstance(alpn, list) else str(alpn)
    elif sec == "reality":
        rs = stream_settings.get("realitySettings", {}) or {}
        rs_inner = rs.get("settings", {}) or {}
        sni = rs.get("serverName")
        if not sni:
            snames = rs.get("serverNames")
            if isinstance(snames, list) and snames:
                sni = snames[0]
        fp = rs.get("fingerprint") or rs_inner.get("fingerprint") or "chrome"
        pbk = rs.get("publicKey") or rs_inner.get("publicKey")
        sid = rs.get("shortId")
        if not sid:
            sids = rs.get("shortIds")
            if isinstance(sids, list) and sids:
                sid = sids[0]
        spx = rs.get("spiderX") or rs_inner.get("spiderX")
        if pbk:
            params["pbk"] = pbk
        if fp:
            params["fp"] = fp
        if sni:
            params["sni"] = sni
        if sid:
            params["sid"] = sid
        if spx:
            params["spx"] = spx

    if flow:
        params["flow"] = flow

    if net == "ws":
        ws = stream_settings.get("wsSettings", {}) or {}
        if ws.get("path"):
            params["path"] = ws["path"]
        host = (ws.get("headers") or {}).get("Host") or ws.get("host")
        if host:
            params["host"] = host
    elif net == "grpc":
        grpc = stream_settings.get("grpcSettings", {}) or {}
        if grpc.get("serviceName"):
            params["serviceName"] = grpc["serviceName"]
        if grpc.get("authority"):
            params["authority"] = grpc["authority"]
        if grpc.get("multiMode"):
            params["mode"] = "multi"
    elif net == "httpupgrade":
        hu = stream_settings.get("httpupgradeSettings", {}) or {}
        if hu.get("path"):
            params["path"] = hu["path"]
        host = hu.get("host") or (hu.get("headers") or {}).get("Host")
        if host:
            params["host"] = host
    elif net in ("xhttp", "splithttp"):
        xh = stream_settings.get("xhttpSettings") or stream_settings.get("splithttpSettings") or {}
        if xh.get("path"):
            params["path"] = xh["path"]
        if xh.get("host"):
            params["host"] = xh["host"]
        if xh.get("mode"):
            params["mode"] = xh["mode"]
    elif net in ("tcp", "raw"):
        tcp = stream_settings.get("tcpSettings") or stream_settings.get("rawSettings") or {}
        header = tcp.get("header", {}) or {}
        if header.get("type") and header.get("type") != "none":
            params["headerType"] = header["type"]
        if header.get("type") == "http":
            req = header.get("request", {}) or {}
            if req.get("path"):
                params["path"] = ",".join(req["path"]) if isinstance(req["path"], list) else req["path"]
            hosts = (req.get("headers") or {}).get("Host")
            if hosts:
                params["host"] = ",".join(hosts) if isinstance(hosts, list) else hosts

    query = urllib.parse.urlencode(params, safe="=,/")
    encoded_remark = urllib.parse.quote(remark)
    return f"vless://{client_uuid}@{server_ip}:{port}?{query}#{encoded_remark}"


def build_trojan_link(
    password: str,
    default_ip: str,
    inbound_port: int,
    stream_settings: dict,
    remark: str,
) -> str:
    vless_like = build_vless_link(password, default_ip, inbound_port, stream_settings, remark)
    return "trojan://" + vless_like[len("vless://") :]


# ==========================================
# X-UI / 3x-ui (v2 & v3.x Sanaei) Session Helper
# ==========================================
async def _fetch_csrf_token(session: aiohttp.ClientSession, base_url: str) -> str:
    # 1. 3x-ui v3.x dedicated CSRF endpoint: GET /csrf-token
    try:
        async with session.get(f"{base_url}/csrf-token", ssl=False) as resp:
            if resp.status == 200:
                data = await resp.json(content_type=None)
                if isinstance(data, dict) and data.get("success") and data.get("obj"):
                    token = str(data["obj"]).strip()
                    if token:
                        session.headers["X-CSRF-Token"] = token
                        return token
    except Exception:
        pass

    # 2. Fallback: HTML meta tag on login page (older builds / custom forks)
    try:
        async with session.get(f"{base_url}/", ssl=False) as resp:
            if resp.status == 200:
                text = await resp.text()
                match = re.search(r'name=["\']csrf-token["\']\s+content=["\']([^"\']+)["\']', text, re.IGNORECASE)
                if match:
                    token = match.group(1).strip()
                    session.headers["X-CSRF-Token"] = token
                    return token
    except Exception:
        pass

    return ""


async def _authenticate_xui(
    session: aiohttp.ClientSession,
    base_url: str,
    user: str,
    pwd: str,
    api_token: str = "",
) -> tuple[bool, str]:
    parsed_url = urlparse(base_url)
    origin = f"{parsed_url.scheme}://{parsed_url.netloc}"

    session.headers.update(
        {
            "User-Agent": "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/128.0.0.0 Safari/537.36",
            "Accept": "application/json, text/plain, */*",
            "X-Requested-With": "XMLHttpRequest",
            "Origin": origin,
            "Referer": f"{base_url}/",
        }
    )

    # Mode 1: 3x-ui v3.x Bearer API Token (bypasses login, 2FA & CSRF!)
    if api_token and api_token.strip():
        session.headers["Authorization"] = f"Bearer {api_token.strip()}"
        return True, "api_token"

    if not user or not pwd:
        return False, "❌ نام کاربری یا رمز عبور سرور (یا API Token) تنظیم نشده است."

    # Mode 2: Session Cookie + CSRF (supports 3x-ui v3.x, v2.x, classic x-ui)
    await _fetch_csrf_token(session, base_url)

    login_payload = {"username": user, "password": pwd}
    login_resp = await session.post(f"{base_url}/login", data=login_payload, ssl=False)
    login_status = login_resp.status
    login_text = await login_resp.text()

    # If form-urlencoded returned 403/415/400, try refreshing CSRF once or JSON body
    if login_status == 403:
        await _fetch_csrf_token(session, base_url)
        login_resp = await session.post(f"{base_url}/login", data=login_payload, ssl=False)
        login_status = login_resp.status
        login_text = await login_resp.text()

    try:
        login_json = json.loads(login_text)
    except Exception:
        return False, f"❌ پاسخ نامعتبر از آدرس پنل (کد {login_status}). آدرس Base Path سرور را بررسی کنید."

    if not login_json.get("success"):
        server_msg = login_json.get("msg", "")
        if "two" in server_msg.lower() or "2fa" in server_msg.lower():
            return False, "❌ پنل دارای ورود دومرحله‌ای (2FA) است! لطفاً در تنظیمات این سرور از API Token سنایی استفاده کنید."
        return False, f"❌ لاگین ناموفق به سرور: {server_msg or 'نام کاربری یا رمز اشتباه است'}"

    # CRITICAL FOR 3X-UI v3.x:
    # SetLoginUser() clears the anonymous session and invalidates the pre-login CSRF token.
    # We MUST fetch a fresh authenticated CSRF token after login!
    await _fetch_csrf_token(session, base_url)
    return True, "session"


async def _fetch_inbounds_list(session: aiohttp.ClientSession, base_url: str) -> tuple[bool, list, str]:
    for path in ("/panel/api/inbounds/list", "/panel/inbound/list"):
        try:
            async with session.get(f"{base_url}{path}", ssl=False) as resp:
                if resp.status == 200:
                    data = await resp.json(content_type=None)
                    if isinstance(data, dict) and data.get("success"):
                        return True, data.get("obj") or [], path
        except Exception:
            continue
    return False, [], ""


async def _fetch_panel_settings(session: aiohttp.ClientSession, base_url: str) -> dict:
    # 3x-ui v3.x uses /panel/api/setting/all; v2.x uses /panel/setting/all
    for method, path in (
        ("POST", "/panel/api/setting/all"),
        ("POST", "/panel/setting/all"),
        ("GET", "/panel/setting/all"),
    ):
        try:
            req = session.post if method == "POST" else session.get
            async with req(f"{base_url}{path}", ssl=False) as resp:
                if resp.status == 200:
                    data = await resp.json(content_type=None)
                    if isinstance(data, dict) and isinstance(data.get("obj"), dict):
                        return data["obj"]
        except Exception:
            continue
    return {}


async def _fetch_existing_emails(session: aiohttp.ClientSession, base_url: str, inbounds: list) -> set[str]:
    emails: set[str] = set()
    for inbound in inbounds:
        try:
            settings_raw = inbound.get("settings", "{}")
            settings_obj = json.loads(settings_raw) if isinstance(settings_raw, str) else (settings_raw or {})
            for client in settings_obj.get("clients", []) or []:
                em = client.get("email")
                if em:
                    emails.add(str(em))
        except Exception:
            pass
        for st in inbound.get("clientStats") or []:
            em = st.get("email")
            if em:
                emails.add(str(em))

    # In 3x-ui v3.x, also fetch global client list to guarantee unique email across all nodes/inbounds
    try:
        async with session.get(f"{base_url}/panel/api/clients/list", ssl=False) as resp:
            if resp.status == 200:
                data = await resp.json(content_type=None)
                if isinstance(data, dict) and isinstance(data.get("obj"), list):
                    for item in data["obj"]:
                        em = item.get("email")
                        if em:
                            emails.add(str(em))
    except Exception:
        pass

    return emails


def _detect_default_flow(target_inbound: dict) -> str:
    try:
        settings_raw = target_inbound.get("settings", "{}")
        settings_obj = json.loads(settings_raw) if isinstance(settings_raw, str) else (settings_raw or {})
        for c in settings_obj.get("clients", []) or []:
            fl = (c.get("flow") or "").strip()
            if fl:
                return fl
    except Exception:
        pass
    return ""


async def test_xui_connection(
    url: str,
    user: str,
    pwd: str,
    vpn_config: str = "",
    api_token: str = "",
) -> tuple[bool, str]:
    base_url = url.strip().rstrip("/")
    async with xray_proxy_context(vpn_config) as proxy_url:
        if isinstance(proxy_url, str) and proxy_url.startswith("error:xray_crashed"):
            detail = proxy_url.split("error:xray_crashed:", 1)[1].strip() if "error:xray_crashed:" in proxy_url else ""
            suffix = f"\nجزئیات Xray: {detail}" if detail else ""
            return False, f"❌ هسته Xray کرش کرد! ساختار کانفیگ تانل اشتباه است.{suffix}"

        connector = ProxyConnector.from_url(proxy_url) if proxy_url else None
        cookie_jar = aiohttp.CookieJar(unsafe=True)
        try:
            async with aiohttp.ClientSession(
                connector=connector,
                cookie_jar=cookie_jar,
                timeout=aiohttp.ClientTimeout(total=25),
            ) as session:
                ok, info = await _authenticate_xui(session, base_url, user, pwd, api_token)
                if not ok:
                    return False, info

                inb_ok, inbounds, _ = await _fetch_inbounds_list(session, base_url)
                if not inb_ok:
                    return False, "❌ اتصال برقرار شد اما دریافت لیست Inboundها ناموفق بود (دسترسی/توکن را بررسی کنید)."

                # Detect 3x-ui v3 vs v2
                panel_ver = "3x-ui v2 / X-UI"
                try:
                    async with session.get(f"{base_url}/panel/api/clients/list", ssl=False) as r_v3:
                        if r_v3.status == 200:
                            panel_ver = "3x-ui v3 (نسخه جدید سنایی)"
                except Exception:
                    pass

                ports = [str(ib.get("port")) for ib in inbounds if ib.get("port")]
                ports_preview = ", ".join(ports[:8]) + ("..." if len(ports) > 8 else "")
                return True, f"✅ اتصال موفق ({panel_ver}) | تعداد Inbound: {len(inbounds)} | پورت‌ها: {ports_preview or '-'}"
        except Exception as e:
            mode = "با تانل Xray" if vpn_config else "مستقیم"
            return False, f"❌ خطای اتصال ({mode}): {type(e).__name__}: {e}"


async def create_xui_client(
    url: str,
    user: str,
    pwd: str,
    port: int,
    prefix: str,
    suffix: str,
    volume_gb: float,
    days: int,
    start_counter: int,
    vpn_config: str = "",
    sub_base_url: str = "",
    api_token: str = "",
):
    base_url = url.strip().rstrip("/")
    parsed_url = urlparse(base_url)
    server_ip_or_domain = parsed_url.hostname or ""

    async with xray_proxy_context(vpn_config) as proxy_url:
        if isinstance(proxy_url, str) and proxy_url.startswith("error:xray_crashed"):
            detail = proxy_url.split("error:xray_crashed:", 1)[1].strip() if "error:xray_crashed:" in proxy_url else ""
            suffix = f"\nجزئیات Xray: {detail}" if detail else ""
            return False, f"❌ هسته Xray کرش کرد! ساختار کانفیگ مسیریاب اشتباه است.{suffix}"

        connector = ProxyConnector.from_url(proxy_url) if proxy_url else None
        cookie_jar = aiohttp.CookieJar(unsafe=True)

        try:
            async with aiohttp.ClientSession(
                connector=connector,
                cookie_jar=cookie_jar,
                timeout=aiohttp.ClientTimeout(total=40),
            ) as session:
                auth_ok, auth_info = await _authenticate_xui(session, base_url, user, pwd, api_token)
                if not auth_ok:
                    return False, auth_info

                sub_settings = await _fetch_panel_settings(session, base_url)
                inb_ok, inbounds_list, _ = await _fetch_inbounds_list(session, base_url)
                if not inb_ok:
                    return False, "❌ خطا در دریافت لیست پورت‌ها (Inbounds) از سرور"

                target_inbound = None
                for inbound in inbounds_list:
                    if str(inbound.get("port")) == str(port):
                        target_inbound = inbound
                        break

                if not target_inbound:
                    return False, f"❌ پورت {port} در سرور پیدا نشد!"

                all_existing_remarks = await _fetch_existing_emails(session, base_url, inbounds_list)

                current_counter = max(int(start_counter or 1), 1)
                while True:
                    remark = f"{prefix}{suffix}{current_counter}"
                    if remark not in all_existing_remarks:
                        break
                    current_counter += 1

                protocol = str(target_inbound.get("protocol", "vless")).lower()
                detected_flow = _detect_default_flow(target_inbound) if protocol == "vless" else ""

                client_uuid = str(uuid.uuid4())
                sub_id = secrets.token_hex(8)
                total_bytes = int(round(float(volume_gb) * 1073741824)) if float(volume_gb or 0) > 0 else 0
                expiry_time = -(int(days) * 86400 * 1000) if int(days or 0) > 0 else 0

                # Build client payloads for both v3.x (tgId is int64) and v2.x (tgId can be "")
                v3_client = {
                    "id": client_uuid,
                    "flow": detected_flow,
                    "email": remark,
                    "limitIp": 0,
                    "totalGB": total_bytes,
                    "expiryTime": expiry_time,
                    "enable": True,
                    "tgId": 0,
                    "subId": sub_id,
                    "comment": "",
                    "reset": 0,
                }
                if protocol == "vmess":
                    v3_client["security"] = "auto"
                elif protocol == "trojan":
                    v3_client["password"] = client_uuid

                v2_client = {
                    "id": client_uuid,
                    "alterId": 0,
                    "flow": detected_flow,
                    "email": remark,
                    "limitIp": 0,
                    "totalGB": total_bytes,
                    "expiryTime": expiry_time,
                    "enable": True,
                    "tgId": "",
                    "subId": sub_id,
                    "comment": "",
                    "reset": 0,
                }
                if protocol == "trojan":
                    v2_client["password"] = client_uuid

                success_added = False
                is_v3 = False
                last_error = ""

                # 1) Try 3x-ui v3.x API: POST /panel/api/clients/add
                v3_payload = {"client": v3_client, "inboundIds": [target_inbound["id"]]}
                async with session.post(f"{base_url}/panel/api/clients/add", json=v3_payload, ssl=False) as add_v3:
                    if add_v3.status == 200:
                        try:
                            j3 = await add_v3.json(content_type=None)
                            if isinstance(j3, dict) and j3.get("success"):
                                success_added = True
                                is_v3 = True
                            elif isinstance(j3, dict):
                                last_error = str(j3.get("msg", ""))
                        except Exception:
                            pass
                    elif add_v3.status == 403:
                        # Refresh CSRF once and retry v3
                        await _fetch_csrf_token(session, base_url)
                        async with session.post(f"{base_url}/panel/api/clients/add", json=v3_payload, ssl=False) as add_v3_retry:
                            if add_v3_retry.status == 200:
                                try:
                                    j3 = await add_v3_retry.json(content_type=None)
                                    if isinstance(j3, dict) and j3.get("success"):
                                        success_added = True
                                        is_v3 = True
                                    elif isinstance(j3, dict):
                                        last_error = str(j3.get("msg", ""))
                                except Exception:
                                    pass

                # 2) Fallback: 3x-ui v2.x API: POST /panel/api/inbounds/addClient
                if not success_added:
                    v2_payload = {
                        "id": target_inbound["id"],
                        "settings": json.dumps({"clients": [v2_client]}),
                    }
                    for add_path in ("/panel/api/inbounds/addClient", "/panel/inbound/addClient"):
                        async with session.post(f"{base_url}{add_path}", json=v2_payload, ssl=False) as add_v2:
                            if add_v2.status == 200:
                                try:
                                    j2 = await add_v2.json(content_type=None)
                                    if isinstance(j2, dict) and j2.get("success"):
                                        success_added = True
                                        break
                                    elif isinstance(j2, dict) and j2.get("msg"):
                                        last_error = str(j2.get("msg"))
                                except Exception:
                                    pass

                # 3) Legacy fallback: update inbound directly (only for old x-ui panels)
                if not success_added and not is_v3:
                    try:
                        old_settings = json.loads(target_inbound.get("settings", "{}"))
                        clients_list = old_settings.get("clients", [])
                        clients_list.append(v2_client)

                        target_inbound_copy = target_inbound.copy()
                        target_inbound_copy.pop("clientStats", None)
                        target_inbound_copy["settings"] = json.dumps({"clients": clients_list})
                        for k in ("streamSettings", "sniffing", "allocate"):
                            if k in target_inbound_copy and isinstance(target_inbound_copy[k], dict):
                                target_inbound_copy[k] = json.dumps(target_inbound_copy[k])
                        target_inbound_copy["enable"] = bool(target_inbound_copy.get("enable", True))

                        async with session.post(
                            f"{base_url}/panel/api/inbounds/update/{target_inbound['id']}",
                            json=target_inbound_copy,
                            ssl=False,
                        ) as upd_resp:
                            if upd_resp.status == 200:
                                try:
                                    ju = await upd_resp.json(content_type=None)
                                    if isinstance(ju, dict) and ju.get("success"):
                                        success_added = True
                                except Exception:
                                    pass
                    except Exception:
                        pass

                if not success_added:
                    err_detail = f"\nجزئیات سرور: {last_error}" if last_error else ""
                    return False, f"❌ خطا در ساخت کلاینت روی سرور{err_detail}"

                # Build Subscription Link
                sub_link = ""
                if sub_base_url:
                    sb = sub_base_url.strip()
                    if not sb.endswith("/"):
                        sb += "/"
                    sub_link = f"{sb}{sub_id}"
                elif sub_settings.get("subURI"):
                    su = str(sub_settings["subURI"]).strip()
                    if not su.endswith("/"):
                        su += "/"
                    sub_link = f"{su}{sub_id}"
                else:
                    sub_domain = sub_settings.get("subDomain", "") or server_ip_or_domain
                    sub_port = sub_settings.get("subPort", "")
                    sub_path = sub_settings.get("subPath", "/sub/")
                    has_tls = bool(sub_settings.get("subCertFile") and sub_settings.get("subKeyFile")) or str(sub_port) == "443"
                    proto_str = "https" if has_tls else "http"
                    port_str = "" if str(sub_port) in ("80", "443", "") else f":{sub_port}"
                    if not sub_path.startswith("/"):
                        sub_path = "/" + sub_path
                    if not sub_path.endswith("/"):
                        sub_path = sub_path + "/"
                    sub_link = f"{proto_str}://{sub_domain}{port_str}{sub_path}{sub_id}"

                # Extract exact config links
                actual_configs: list[str] = []

                # A) In 3x-ui v3.x, ask the panel directly for its own generated client links (100% accurate!)
                if is_v3:
                    try:
                        encoded_email = urllib.parse.quote(remark, safe="")
                        async with session.get(f"{base_url}/panel/api/clients/links/{encoded_email}", ssl=False) as r_links:
                            if r_links.status == 200:
                                jl = await r_links.json(content_type=None)
                                if isinstance(jl, dict) and jl.get("success") and isinstance(jl.get("obj"), list):
                                    for lnk in jl["obj"]:
                                        if isinstance(lnk, str) and "://" in lnk.strip():
                                            actual_configs.append(lnk.strip())
                    except Exception:
                        pass

                # B) If sub_base_url is set and we don't have links yet, fetch from subscription URL
                if not actual_configs and sub_base_url:
                    sb = sub_base_url.strip()
                    if not sb.endswith("/"):
                        sb += "/"
                    final_sub_url = f"{sb}{sub_id}"
                    for _ in range(4):
                        try:
                            async with session.get(final_sub_url, ssl=False) as r_sub:
                                if r_sub.status == 200:
                                    text = (await r_sub.text()).strip()
                                    try:
                                        pad = "=" * (-len(text) % 4)
                                        decoded = base64.b64decode(text + pad).decode("utf-8")
                                        lines = decoded.splitlines()
                                    except Exception:
                                        lines = text.splitlines()
                                    for line in lines:
                                        if "://" in line.strip():
                                            actual_configs.append(line.strip())
                                    if actual_configs:
                                        break
                        except Exception:
                            pass
                        await asyncio.sleep(0.3)

                # C) Fallback: construct link locally from inbound streamSettings
                if not actual_configs:
                    try:
                        raw_ss = target_inbound.get("streamSettings", "{}")
                        stream_settings = json.loads(raw_ss) if isinstance(raw_ss, str) else (raw_ss or {})
                    except Exception:
                        stream_settings = {}
                    try:
                        raw_set = target_inbound.get("settings", "{}")
                        inb_settings = json.loads(raw_set) if isinstance(raw_set, str) else (raw_set or {})
                    except Exception:
                        inb_settings = {}
                    encryption = inb_settings.get("decryption", "none") or "none"

                    if protocol == "trojan":
                        actual_configs = [build_trojan_link(client_uuid, server_ip_or_domain, port, stream_settings, remark)]
                    else:
                        actual_configs = [
                            build_vless_link(
                                client_uuid,
                                server_ip_or_domain,
                                port,
                                stream_settings,
                                remark,
                                flow=detected_flow,
                                encryption=encryption,
                            )
                        ]

                return True, {
                    "sub_link": sub_link,
                    "actual_configs": actual_configs,
                    "new_counter": current_counter,
                    "remark": remark,
                }
        except Exception as e:
            mode = "تونل اختصاصی فعال" if vpn_config else "ارتباط مستقیم"
            return False, f"❌ خطا در اتصال ({mode}):\nنوع خطا: {type(e).__name__}\nدلیل: {e}"


# ==========================================
# Telegram Bot Handlers
# ==========================================
dp = Dispatcher()

main_keyboard = ReplyKeyboardMarkup(
    keyboard=[
        [KeyboardButton(text="🛒 سفارش جدید")],
        [KeyboardButton(text="📊 گزارش کارکرد"), KeyboardButton(text="🔄 راه‌اندازی مجدد")],
    ],
    resize_keyboard=True,
)


class SubState(StatesGroup):
    panel_id = State()
    link = State()


def _get_authorized_user(chat_id: str):
    with db_conn() as conn:
        row = conn.execute("SELECT * FROM users WHERE chat_id = ?", (str(chat_id),)).fetchone()
        return dict(row) if row else None


def _user_allowed_store_ids(user: dict) -> set[int]:
    raw = str(user.get("allowed_stores") or "")
    return {int(x.strip()) for x in raw.split(",") if x.strip().isdigit()}


@dp.message(Command("set_sub"))
async def cmd_set_sub(message: types.Message):
    user = _get_authorized_user(str(message.chat.id))
    if not user:
        return
    if not user.get("is_admin"):
        await message.answer("⛔️ فقط ادمین‌های مجاز می‌توانند لینک ساب سرورها را تغییر دهند.")
        return

    with db_conn() as conn:
        panels = [dict(r) for r in conn.execute("SELECT * FROM panels ORDER BY id DESC").fetchall()]

    if not panels:
        await message.answer("❌ هیچ سروری ثبت نشده است.")
        return

    builder = InlineKeyboardBuilder()
    for p in panels:
        builder.button(text=f"🌐 {p['name']}", callback_data=f"setsub_{p['id']}")
    builder.adjust(1)
    await message.answer("سرور مورد نظر را برای تنظیم لینک ساب انتخاب کنید:", reply_markup=builder.as_markup())


@dp.callback_query(F.data.startswith("setsub_"))
async def process_setsub_panel(callback: types.CallbackQuery, state: FSMContext):
    user = _get_authorized_user(str(callback.from_user.id))
    if not user or not user.get("is_admin"):
        await callback.answer("⛔️ دسترسی ندارید.", show_alert=True)
        return
    panel_id = callback.data.split("_", 1)[1]
    await state.update_data(panel_id=panel_id)
    await state.set_state(SubState.link)
    await callback.message.edit_text(
        "🔗 <b>آدرس پایه سابسکریپشن این سرور را وارد کنید:</b>\n\n"
        "مثال: <code>https://domain:2096/sub/</code>\n\n"
        "برای لغو کلمه <code>لغو</code> را بفرستید.",
        parse_mode="HTML",
    )


@dp.message(SubState.link)
async def process_setsub_link(message: types.Message, state: FSMContext):
    user = _get_authorized_user(str(message.chat.id))
    if not user or not user.get("is_admin"):
        await state.clear()
        return
    txt = (message.text or "").strip()
    if txt in ("لغو", "/start", "🔄 راه‌اندازی مجدد"):
        await state.clear()
        await message.answer("❌ عملیات لغو شد.", reply_markup=main_keyboard)
        return
    if not (txt.startswith("http://") or txt.startswith("https://")):
        await message.answer("❌ آدرس نامعتبر است. حتماً باید با http:// یا https:// شروع شود.")
        return
    data = await state.get_data()
    panel_id = data["panel_id"]
    with db_conn() as conn:
        conn.execute("UPDATE panels SET sub_url = ? WHERE id = ?", (txt, panel_id))
    await state.clear()
    await message.answer(
        "✅ <b>لینک ساب برای سرور مورد نظر ثبت شد!</b>",
        parse_mode="HTML",
        reply_markup=main_keyboard,
    )


def _unauthorized_msg(chat_id: str) -> str:
    return (
        "⛔️ شما دسترسی لازم را ندارید.\n\n"
        f"🆔 Chat ID شما: <code>{html.escape(str(chat_id))}</code>\n"
        "لطفاً این عدد را در پنل وب ← بخش «نمایندگان» ثبت کنید و فروشگاه مجاز را انتخاب نمایید."
    )


@dp.message(CommandStart())
@dp.message(F.text.contains("راه‌اندازی") | F.text.contains("راه اندازی"))
async def cmd_start(message: types.Message, state: FSMContext):
    await state.clear()
    user = _get_authorized_user(str(message.chat.id))
    if not user:
        await message.answer(_unauthorized_msg(str(message.chat.id)), parse_mode="HTML", reply_markup=types.ReplyKeyboardRemove())
        return
    name = html.escape(user.get("owner_name") or "کاربر")
    await message.answer(f"سلام <b>{name}</b> عزیز!\nاز منوی پایین انتخاب کنید 👇", parse_mode="HTML", reply_markup=main_keyboard)


@dp.message(F.text.contains("گزارش کارکرد"))
async def show_usage_report(message: types.Message):
    user = _get_authorized_user(str(message.chat.id))
    if not user:
        await message.answer(_unauthorized_msg(str(message.chat.id)), parse_mode="HTML", reply_markup=types.ReplyKeyboardRemove())
        return
    allowed = _user_allowed_store_ids(user)
    if not allowed:
        await message.answer("ℹ️ هیچ فروشگاهی به شما تخصیص داده نشده است.")
        return

    today_start = datetime.datetime.now().strftime("%Y-%m-%d 00:00:00")
    week_start = (datetime.datetime.now() - datetime.timedelta(days=7)).strftime("%Y-%m-%d 00:00:00")

    lines = ["📊 <b>گزارش کارکرد فروشگاه‌های شما:</b>\n"]
    with db_conn() as conn:
        for sid in sorted(allowed):
            store = conn.execute("SELECT name FROM stores WHERE id = ?", (sid,)).fetchone()
            if not store:
                continue
            today_cnt = conn.execute(
                "SELECT COUNT(*) FROM configs_log WHERE store_id = ? AND created_at >= ?",
                (sid, today_start),
            ).fetchone()[0]
            week_cnt = conn.execute(
                "SELECT COUNT(*) FROM configs_log WHERE store_id = ? AND created_at >= ?",
                (sid, week_start),
            ).fetchone()[0]
            total_row = conn.execute(
                "SELECT COUNT(*) AS cnt, COALESCE(SUM(volume), 0) AS vol FROM configs_log WHERE store_id = ?",
                (sid,),
            ).fetchone()
            lines.append(
                f"🏪 <b>{html.escape(store['name'])}</b>\n"
                f"   • امروز: <b>{today_cnt}</b> عدد\n"
                f"   • ۷ روز اخیر: <b>{week_cnt}</b> عدد\n"
                f"   • کل: <b>{total_row['cnt']}</b> عدد ({round(float(total_row['vol']), 1)} GB)\n"
            )

    await message.answer("\n".join(lines), parse_mode="HTML")


@dp.message(F.text.contains("سفارش جدید"))
async def new_order(message: types.Message):
    user = _get_authorized_user(str(message.chat.id))
    if not user:
        await message.answer(_unauthorized_msg(str(message.chat.id)), parse_mode="HTML", reply_markup=types.ReplyKeyboardRemove())
        return
    allowed = _user_allowed_store_ids(user)
    if not allowed:
        await message.answer("❌ هیچ فروشگاهی برای شما تعریف نشده است.")
        return

    builder = InlineKeyboardBuilder()
    count = 0
    with db_conn() as conn:
        for sid in sorted(allowed):
            store = conn.execute("SELECT id, name FROM stores WHERE id = ?", (sid,)).fetchone()
            if store:
                builder.button(text=f"🏪 {store['name']}", callback_data=f"store_{store['id']}")
                count += 1
    if count == 0:
        await message.answer("❌ هیچ فروشگاه فعالی یافت نشد.")
        return
    builder.adjust(1)
    await message.answer("لطفاً فروشگاه را انتخاب کنید:", reply_markup=builder.as_markup())


@dp.callback_query(F.data.startswith("store_"))
async def show_packages(callback: types.CallbackQuery):
    user = _get_authorized_user(str(callback.from_user.id))
    if not user:
        await callback.answer("⛔️ دسترسی ندارید.", show_alert=True)
        return
    store_id_str = callback.data.split("_", 1)[1]
    if not store_id_str.isdigit() or int(store_id_str) not in _user_allowed_store_ids(user):
        await callback.answer("⛔️ شما به این فروشگاه دسترسی ندارید.", show_alert=True)
        return

    store_id = int(store_id_str)
    with db_conn() as conn:
        store = conn.execute("SELECT * FROM stores WHERE id = ?", (store_id,)).fetchone()
        packages = [dict(r) for r in conn.execute("SELECT * FROM packages WHERE store_id = ?", (store_id,)).fetchall()]

    if not store:
        await callback.answer("❌ فروشگاه یافت نشد.", show_alert=True)
        return
    if not packages:
        await callback.message.edit_text(f"فروشگاه: {store['name']}\n❌ هیچ پکیجی تعریف نشده است.")
        return

    builder = InlineKeyboardBuilder()
    for pkg in packages:
        vol_txt = f"{pkg['volume']:g}GB" if float(pkg["volume"] or 0) > 0 else "نامحدود"
        builder.button(text=f"📦 {pkg['name']} ({vol_txt})", callback_data=f"pkg_{pkg['id']}")
    builder.adjust(1)
    await callback.message.edit_text(f"فروشگاه: {store['name']}\nلطفاً پکیج را انتخاب کنید:", reply_markup=builder.as_markup())


@dp.callback_query(F.data.startswith("pkg_"))
async def ask_quantity(callback: types.CallbackQuery):
    user = _get_authorized_user(str(callback.from_user.id))
    if not user:
        await callback.answer("⛔️ دسترسی ندارید.", show_alert=True)
        return
    pkg_id_str = callback.data.split("_", 1)[1]
    if not pkg_id_str.isdigit():
        return
    with db_conn() as conn:
        pkg = conn.execute("SELECT * FROM packages WHERE id = ?", (int(pkg_id_str),)).fetchone()
    if not pkg or int(pkg["store_id"]) not in _user_allowed_store_ids(user):
        await callback.answer("⛔️ شما به این پکیج دسترسی ندارید.", show_alert=True)
        return

    builder = InlineKeyboardBuilder()
    builder.button(text="۱ عدد", callback_data=f"qty_{pkg_id_str}_1")
    builder.button(text="۵ عدد", callback_data=f"qty_{pkg_id_str}_5")
    builder.button(text="۱۰ عدد", callback_data=f"qty_{pkg_id_str}_10")
    builder.button(text="۵۰ عدد", callback_data=f"qty_{pkg_id_str}_50")
    builder.adjust(2)
    await callback.message.edit_text("تعداد کانفیگ مورد نیاز را انتخاب کنید:", reply_markup=builder.as_markup())


@dp.callback_query(F.data.startswith("qty_"))
async def generate_configs(callback: types.CallbackQuery):
    user = _get_authorized_user(str(callback.from_user.id))
    if not user:
        await callback.answer("⛔️ دسترسی ندارید.", show_alert=True)
        return

    parts = callback.data.split("_")
    if len(parts) != 3 or not parts[1].isdigit() or not parts[2].isdigit():
        return
    pkg_id = int(parts[1])
    qty = min(max(int(parts[2]), 1), 50)

    # Read metadata quickly and close DB before network calls (prevents SQLite lock!)
    with db_conn() as conn:
        pkg_row = conn.execute("SELECT * FROM packages WHERE id = ?", (pkg_id,)).fetchone()
        if not pkg_row:
            await callback.message.edit_text("❌ پکیج مورد نظر یافت نشد.")
            return
        pkg = dict(pkg_row)
        if int(pkg["store_id"]) not in _user_allowed_store_ids(user):
            await callback.answer("⛔️ شما به این فروشگاه دسترسی ندارید.", show_alert=True)
            return
        store_row = conn.execute("SELECT * FROM stores WHERE id = ?", (pkg["store_id"],)).fetchone()
        if not store_row:
            await callback.message.edit_text("❌ فروشگاه یافت نشد.")
            return
        store = dict(store_row)
        panel_row = conn.execute("SELECT * FROM panels WHERE id = ?", (store["panel_id"],)).fetchone()
        if not panel_row:
            panel_row = conn.execute("SELECT * FROM panels LIMIT 1").fetchone()
        if not panel_row:
            await callback.message.edit_text("❌ هیچ سروری در پنل مدیریت تعریف نشده است!")
            return
        panel = dict(panel_row)

    await callback.message.edit_text(
        f"⏳ در حال تولید {qty} کانفیگ از سرور {panel['name']}...\nلطفاً صبور باشید."
    )

    current_counter = max(int(pkg.get("counter") or 1), 1)
    prefix = store.get("prefix") or ""
    suffix = pkg.get("suffix") or ""

    for _ in range(qty):
        success, result = await create_xui_client(
            url=panel["xui_url"],
            user=panel.get("xui_user") or "",
            pwd=panel.get("xui_pass") or "",
            port=int(store["inbound_port"]),
            prefix=prefix,
            suffix=suffix,
            volume_gb=float(pkg.get("volume") or 0),
            days=int(pkg.get("days") or 0),
            start_counter=current_counter,
            vpn_config=panel.get("vpn_config") or "",
            sub_base_url=panel.get("sub_url") or "",
            api_token=panel.get("api_token") or "",
        )

        if success:
            smart_counter = int(result["new_counter"])
            next_counter = smart_counter + 1
            now = datetime.datetime.now().strftime("%Y-%m-%d %H:%M:%S")
            # Short atomic write per config -> zero DB lock during network I/O
            with db_conn() as conn:
                conn.execute(
                    "INSERT INTO configs_log (store_id, package_name, volume, created_at, user_chat_id) VALUES (?, ?, ?, ?, ?)",
                    (store["id"], pkg["name"], pkg["volume"], now, str(callback.from_user.id)),
                )
                conn.execute("UPDATE packages SET counter = ? WHERE id = ?", (next_counter, pkg["id"]))

            configs_html = "\n\n".join(f"<code>{html.escape(c)}</code>" for c in result["actual_configs"])
            sub_html = html.escape(result["sub_link"])
            msg = (
                f"✅ <b>کانفیگ شما ساخته شد:</b>\n\n"
                f"{configs_html}\n\n"
                f"🔗 <b>لینک سابسکریپشن:</b>\n{sub_html}\n\n"
                f"🔢 کد اختصاصی: <b>{smart_counter}</b>"
            )
            await callback.message.answer(msg, parse_mode="HTML")
            current_counter = next_counter
        else:
            await callback.message.answer(f"⚠️ {html.escape(str(result))}", parse_mode="HTML")

    try:
        await callback.message.delete()
    except Exception:
        pass


async def main():
    logging.basicConfig(level=logging.INFO, format="%(asctime)s [%(levelname)s] %(message)s")
    token = load_bot_token()
    if not token:
        logging.warning("توکن ربات در bot_config.json تنظیم نشده است. در انتظار تنظیم از پنل وب...")
        while not token:
            await asyncio.sleep(5)
            token = load_bot_token()

    bot = Bot(token=token)
    try:
        await bot.delete_webhook(drop_pending_updates=False)
        me = await bot.get_me()
        logging.info("ربات @%s (id=%s) با موفقیت به تلگرام متصل شد!", me.username, me.id)
    except Exception as e:
        logging.error("خطا در اتصال ربات به تلگرام: %s: %s", type(e).__name__, e)
        raise

    await dp.start_polling(bot)


if __name__ == "__main__":
    asyncio.run(main())

PROXY_MANAGER_EOF

cat << 'PROXY_MANAGER_EOF' > /root/Proxy-Manager/panel.html
<!DOCTYPE html>
<html lang="fa" dir="rtl">
<head>
    <meta charset="UTF-8">
    <meta name="viewport" content="width=device-width, initial-scale=1.0, maximum-scale=1.0, user-scalable=no">
    <title>پنل مدیریت جامع کانفیگ</title>
    <script src="https://cdn.tailwindcss.com"></script>
    <script defer src="https://cdn.jsdelivr.net/npm/alpinejs@3.13.3/dist/cdn.min.js"></script>
    <link href="https://v1.fontapi.ir/css/Vazir" rel="stylesheet">
    <link rel="stylesheet" href="https://cdnjs.cloudflare.com/ajax/libs/font-awesome/6.4.0/css/all.min.css">
    <script>
        tailwind.config = {
            theme: {
                extend: {
                    fontFamily: { sans: ['Vazir', 'sans-serif'] },
                    colors: {
                        dark: { 900: '#121212', 800: '#1e1e1e', 700: '#2c2c2c', 600: '#3d3d3d' },
                        pistachio: { 400: '#b4e650', 500: '#9cd33b', 600: '#85b927' }
                    }
                }
            }
        }
    </script>
    <style>
        body { font-family: 'Vazir', sans-serif; background-color: #121212; color: #ffffff; -webkit-tap-highlight-color: transparent; }
        [x-cloak] { display: none !important; }
        ::-webkit-scrollbar { width: 4px; background: transparent; }
        ::-webkit-scrollbar-thumb { background: #333; border-radius: 99px; }
        .glow-pistachio { box-shadow: 0 0 15px rgba(156, 211, 59, 0.25); }
    </style>
</head>
<body x-data="panelApp()" x-init="initData()" class="antialiased w-full h-screen overflow-hidden flex flex-col bg-dark-900 text-white">

    <!-- Toast Notification -->
    <div x-show="toast.show" x-cloak x-transition
         class="fixed top-4 left-1/2 -translate-x-1/2 z-[100] w-[92%] max-w-md px-4 py-3 rounded-2xl border shadow-2xl text-sm font-bold flex items-center gap-3"
         :class="toast.type === 'error' ? 'bg-red-950/95 border-red-500/60 text-red-200' : (toast.type === 'warning' ? 'bg-amber-950/95 border-amber-500/60 text-amber-200' : 'bg-emerald-950/95 border-pistachio-500/60 text-pistachio-400')">
        <i class="fa-solid text-lg" :class="toast.type === 'error' ? 'fa-circle-xmark' : (toast.type === 'warning' ? 'fa-triangle-exclamation' : 'fa-circle-check')"></i>
        <span class="flex-1 leading-relaxed" x-text="toast.message"></span>
        <button @click="toast.show = false" class="opacity-70 hover:opacity-100"><i class="fa-solid fa-xmark"></i></button>
    </div>

    <!-- Loading Auth Splash -->
    <div x-show="authChecking" class="z-50 absolute inset-0 flex items-center justify-center bg-dark-900">
        <div class="text-center space-y-3">
            <i class="fa-solid fa-circle-notch fa-spin text-pistachio-500 text-3xl"></i>
            <p class="text-xs text-gray-400">در حال بررسی نشست امنیتی...</p>
        </div>
    </div>

    <!-- لاگین -->
    <div x-show="!authChecking && !loggedIn" x-cloak class="z-50 absolute inset-0 flex items-center justify-center p-6 bg-dark-900" x-transition>
        <form @submit.prevent="doLogin()" class="w-full max-w-sm bg-dark-800 rounded-3xl p-8 border border-dark-700 shadow-2xl relative overflow-hidden">
            <div class="absolute top-0 left-1/2 -translate-x-1/2 w-32 h-32 bg-pistachio-500 rounded-full blur-[70px] opacity-20"></div>
            <div class="text-center mb-8 relative z-10">
                <div class="w-20 h-20 bg-dark-700 rounded-full flex items-center justify-center mx-auto mb-4 border border-pistachio-500/30">
                    <i class="fa-solid fa-shield-halved text-pistachio-500 text-4xl"></i>
                </div>
                <h2 class="text-2xl font-black text-white">پورتال مدیریت پروکسی</h2>
                <p class="text-xs text-gray-400 mt-1">ورود امن به پنل مدیریت</p>
            </div>
            <div class="space-y-4 relative z-10">
                <input x-model="loginUser" type="text" autocomplete="username" placeholder="نام کاربری" class="w-full bg-dark-700 border border-dark-600 focus:border-pistachio-500 text-white rounded-2xl p-3.5 outline-none" dir="ltr">
                <input x-model="loginPass" type="password" autocomplete="current-password" placeholder="رمز عبور" class="w-full bg-dark-700 border border-dark-600 focus:border-pistachio-500 text-white rounded-2xl p-3.5 outline-none" dir="ltr">
                <button type="submit" :disabled="loggingIn" class="w-full bg-pistachio-500 hover:bg-pistachio-400 disabled:opacity-50 text-dark-900 font-extrabold rounded-2xl py-3.5 mt-2 glow-pistachio transition-colors">
                    <span x-show="!loggingIn">ورود به پنل</span>
                    <span x-show="loggingIn"><i class="fa-solid fa-spinner fa-spin ml-1"></i> در حال بررسی...</span>
                </button>
            </div>
        </form>
    </div>

    <!-- اپلیکیشن اصلی -->
    <div x-show="!authChecking && loggedIn" class="w-full h-full relative" x-cloak>

        <!-- نوار بالا -->
        <header class="fixed top-0 left-0 w-full bg-dark-800 px-5 py-3.5 flex justify-between items-center border-b border-dark-700 z-30">
            <div>
                <h1 class="text-base font-bold text-white">
                    <span x-show="activeTab === 'dashboard'">داشبورد</span>
                    <span x-show="activeTab === 'stores'">مدیریت فروشگاه‌ها</span>
                    <span x-show="activeTab === 'packages'">پکیج‌های حجمی</span>
                    <span x-show="activeTab === 'reports'">گزارشات و مالی</span>
                    <span x-show="activeTab === 'users'">نمایندگان</span>
                    <span x-show="activeTab === 'settings'">تنظیمات سیستم و سرورها</span>
                </h1>
                <p class="text-[10px] text-pistachio-500 flex items-center gap-1 mt-0.5">
                    <span class="w-1.5 h-1.5 rounded-full bg-pistachio-400 animate-pulse"></span>
                    <span x-text="currentUsername ? ('ادمین: ' + currentUsername) : 'متصل'"></span>
                </p>
            </div>
            <div class="flex items-center gap-2">
                <div class="text-left bg-dark-900 px-3 py-1.5 rounded-xl border border-dark-600">
                    <div class="text-pistachio-500 font-mono text-xs font-bold" x-text="serverClock.split(' ')[1] || '00:00:00'"></div>
                    <div class="text-gray-400 font-mono text-[10px]" x-text="serverClock.split(' ')[0] || 'YYYY-MM-DD'"></div>
                </div>
                <button @click="doLogout()" title="خروج از پنل" class="bg-dark-900 hover:bg-red-500/20 text-red-400 border border-dark-600 hover:border-red-500/50 rounded-xl px-3 py-2.5 text-xs transition-colors">
                    <i class="fa-solid fa-right-from-bracket"></i>
                </button>
            </div>
        </header>

        <!-- محتوای وسط -->
        <main x-ref="mainScroll" class="w-full h-full overflow-y-auto p-5 pt-[82px] pb-[92px] relative z-10 max-w-3xl mx-auto">

            <!-- 1. داشبورد -->
            <div x-show="activeTab === 'dashboard'" class="space-y-4">
                <div class="grid grid-cols-2 gap-3">
                    <div class="bg-dark-800 p-5 rounded-3xl border border-dark-700 flex items-center justify-between">
                        <div>
                            <p class="text-xs text-gray-400 mb-1">کل کانفیگ‌ها</p>
                            <p class="text-2xl font-black text-white" x-text="stats.total_configs"></p>
                        </div>
                        <div class="w-11 h-11 rounded-2xl bg-dark-700 text-pistachio-500 flex items-center justify-center text-lg"><i class="fa-solid fa-bolt"></i></div>
                    </div>
                    <div class="bg-dark-800 p-5 rounded-3xl border border-dark-700 flex items-center justify-between">
                        <div>
                            <p class="text-xs text-gray-400 mb-1">حجم کل فروش</p>
                            <p class="text-2xl font-black text-pistachio-400" x-text="(stats.total_volume || 0) + ' GB'"></p>
                        </div>
                        <div class="w-11 h-11 rounded-2xl bg-dark-700 text-pistachio-500 flex items-center justify-center text-lg"><i class="fa-solid fa-hard-drive"></i></div>
                    </div>
                </div>
                <div class="bg-dark-800 p-5 rounded-3xl border border-dark-700">
                    <h4 class="text-pistachio-500 font-bold mb-4 border-b border-dark-700 pb-2"><i class="fa-solid fa-chart-pie ml-1"></i> آمار به تفکیک فروشگاه</h4>
                    <div class="space-y-3">
                        <template x-for="stat in stats.store_stats" :key="stat.id || stat.name">
                            <div class="flex justify-between items-center bg-dark-900 p-3 rounded-xl border border-dark-600">
                                <span class="text-sm font-bold text-white" x-text="stat.name"></span>
                                <div class="flex items-center gap-2">
                                    <span class="text-xs text-gray-400" x-text="(stat.total_volume || 0) + ' GB'"></span>
                                    <span class="text-pistachio-500 font-bold text-xs bg-dark-800 px-3 py-1 rounded-lg" x-text="stat.config_count + ' کانفیگ'"></span>
                                </div>
                            </div>
                        </template>
                        <p x-show="stats.store_stats.length === 0" class="text-xs text-gray-500 text-center py-4">هنوز فروشگاهی ثبت نشده است.</p>
                    </div>
                </div>
            </div>

            <!-- 2. فروشگاه‌ها -->
            <div x-show="activeTab === 'stores'" class="space-y-5">
                <h3 class="text-pistachio-500 font-bold mb-2 pr-2 border-r-2 border-pistachio-500">
                    <i class="fa-solid ml-1" :class="editStoreId ? 'fa-pen' : 'fa-plus-circle'"></i>
                    <span x-text="editStoreId ? 'ویرایش فروشگاه' : 'افزودن فروشگاه جدید'"></span>
                </h3>
                <div class="bg-dark-800 p-5 rounded-3xl border border-dark-700 space-y-4">
                    <div>
                        <label class="block text-xs text-gray-400 mb-1">نام نمایشی فروشگاه *</label>
                        <input x-model="newStore.name" type="text" placeholder="مثلاً فروشگاه اصلی" class="w-full bg-dark-900 border border-dark-600 rounded-xl p-3 text-white outline-none">
                    </div>
                    <div>
                        <label class="block text-xs text-pistachio-500 font-bold mb-1">اتصال به کدام سرور؟ *</label>
                        <select x-model="newStore.panel_id" class="w-full bg-dark-900 border border-pistachio-500/50 rounded-xl p-3 text-white outline-none">
                            <option value="">-- انتخاب سرور --</option>
                            <template x-for="p in panelsList" :key="p.id">
                                <option :value="String(p.id)" x-text="p.name"></option>
                            </template>
                        </select>
                    </div>
                    <div class="grid grid-cols-2 gap-3">
                        <div>
                            <label class="block text-xs text-gray-400 mb-1">پورت Inbound در X-UI *</label>
                            <input x-model="newStore.inbound_port" type="number" min="1" max="65535" placeholder="443" class="w-full bg-dark-900 border border-dark-600 rounded-xl p-3 text-white outline-none" dir="ltr">
                        </div>
                        <div>
                            <label class="block text-xs text-gray-400 mb-1">پیشوند ریمارک (انگلیسی)</label>
                            <input x-model="newStore.prefix" type="text" placeholder="shop_" class="w-full bg-dark-900 border border-dark-600 rounded-xl p-3 text-white outline-none" dir="ltr">
                        </div>
                    </div>
                    <div class="flex gap-2 mt-2">
                        <button @click="saveStore()" :disabled="busy" class="flex-1 bg-pistachio-500 hover:bg-pistachio-400 disabled:opacity-50 text-dark-900 font-bold py-3.5 rounded-xl glow-pistachio" x-text="editStoreId ? 'ثبت تغییرات' : 'ذخیره فروشگاه'"></button>
                        <button x-show="editStoreId" @click="cancelEditStore()" class="w-1/3 bg-dark-700 text-gray-300 border border-dark-600 font-bold py-3.5 rounded-xl">لغو</button>
                    </div>
                </div>

                <div class="bg-dark-800 p-5 rounded-3xl border border-dark-700">
                    <h4 class="text-pistachio-500 font-bold mb-4 border-b border-dark-700 pb-2">لیست فروشگاه‌ها</h4>
                    <div class="space-y-3">
                        <template x-for="store in storesList" :key="store.id">
                            <div class="flex justify-between items-center bg-dark-900 p-3 rounded-xl border border-dark-600">
                                <div>
                                    <p class="text-sm font-bold text-white" x-text="store.name"></p>
                                    <p class="text-[11px] text-gray-400 mt-1">
                                        سرور: <span class="text-pistachio-500" x-text="store.panel_name || 'نامشخص'"></span>
                                        | پورت: <span class="text-pistachio-500" x-text="store.inbound_port"></span>
                                        <span x-show="store.prefix"> | پیشوند: <span class="text-gray-300" x-text="store.prefix"></span></span>
                                    </p>
                                </div>
                                <div class="flex gap-2">
                                    <button @click="startEditStore(store)" class="text-blue-400 hover:bg-blue-500/20 p-2.5 rounded-xl transition-colors bg-dark-800"><i class="fa-solid fa-pen"></i></button>
                                    <button @click="deleteStore(store.id)" class="text-red-500 hover:bg-red-500/20 p-2.5 rounded-xl transition-colors bg-dark-800"><i class="fa-solid fa-trash"></i></button>
                                </div>
                            </div>
                        </template>
                        <p x-show="storesList.length === 0" class="text-xs text-gray-500 text-center py-4">هنوز فروشگاهی ثبت نشده است.</p>
                    </div>
                </div>
            </div>

            <!-- 3. پکیج‌ها -->
            <div x-show="activeTab === 'packages'" class="space-y-5">
                <h3 class="text-pistachio-500 font-bold mb-2 pr-2 border-r-2 border-pistachio-500">
                    <i class="fa-solid ml-1" :class="editPackageId ? 'fa-pen' : 'fa-box'"></i>
                    <span x-text="editPackageId ? 'ویرایش پکیج' : 'تعریف پکیج جدید'"></span>
                </h3>
                <div class="bg-dark-800 p-5 rounded-3xl border border-dark-700 space-y-4">
                    <div>
                        <label class="block text-xs text-gray-400 mb-1">انتخاب فروشگاه *</label>
                        <select x-model="newPackage.store_id" class="w-full bg-dark-900 border border-dark-600 rounded-xl p-3 text-white outline-none">
                            <option value="">-- انتخاب کنید --</option>
                            <template x-for="store in storesList" :key="store.id">
                                <option :value="String(store.id)" x-text="store.name"></option>
                            </template>
                        </select>
                    </div>
                    <div>
                        <label class="block text-xs text-gray-400 mb-1">نام دکمه نمایشی *</label>
                        <input x-model="newPackage.name" type="text" placeholder="مثلاً ۵۰ گیگ یک‌ماهه" class="w-full bg-dark-900 border border-dark-600 rounded-xl p-3 text-white outline-none">
                    </div>
                    <div class="grid grid-cols-2 gap-3">
                        <div>
                            <label class="block text-xs text-gray-400 mb-1">حجم (GB - صفر = نامحدود)</label>
                            <input x-model="newPackage.volume" type="number" step="0.5" min="0" placeholder="50" class="w-full bg-dark-900 border border-dark-600 rounded-xl p-3 text-white outline-none" dir="ltr">
                        </div>
                        <div>
                            <label class="block text-xs text-gray-400 mb-1">زمان (روز - صفر = نامحدود)</label>
                            <input x-model="newPackage.days" type="number" min="0" placeholder="30" class="w-full bg-dark-900 border border-dark-600 rounded-xl p-3 text-white outline-none" dir="ltr">
                        </div>
                    </div>
                    <div class="grid grid-cols-2 gap-3">
                        <div>
                            <label class="block text-xs text-gray-400 mb-1">پسوند اختصاصی</label>
                            <input x-model="newPackage.suffix" type="text" placeholder="50g_" class="w-full bg-dark-900 border border-dark-600 rounded-xl p-3 text-white outline-none" dir="ltr">
                        </div>
                        <div>
                            <label class="block text-xs text-gray-400 mb-1">شروع کانتر</label>
                            <input x-model="newPackage.counter" type="number" min="1" placeholder="1" class="w-full bg-dark-900 border border-dark-600 rounded-xl p-3 text-white outline-none" dir="ltr">
                        </div>
                    </div>
                    <div class="flex gap-2 mt-2">
                        <button @click="savePackage()" :disabled="busy" class="flex-1 bg-pistachio-500 hover:bg-pistachio-400 disabled:opacity-50 text-dark-900 font-bold py-3.5 rounded-xl glow-pistachio" x-text="editPackageId ? 'ثبت تغییرات' : 'افزودن پکیج'"></button>
                        <button x-show="editPackageId" @click="cancelEditPackage()" class="w-1/3 bg-dark-700 text-gray-300 border border-dark-600 font-bold py-3.5 rounded-xl">لغو</button>
                    </div>
                </div>

                <div class="bg-dark-800 p-5 rounded-3xl border border-dark-700">
                    <h4 class="text-pistachio-500 font-bold mb-4 border-b border-dark-700 pb-2">پکیج‌ها به تفکیک فروشگاه</h4>
                    <div class="space-y-3">
                        <template x-for="store in storesList" :key="store.id">
                            <div x-data="{ open: true }" class="bg-dark-900 rounded-xl border border-dark-600 overflow-hidden">
                                <button @click="open = !open" class="w-full flex justify-between items-center p-4 bg-dark-800/50 hover:bg-dark-700 transition-colors">
                                    <span class="font-bold text-white text-sm" x-text="'📦 پکیج‌های ' + store.name + ' (' + packagesList.filter(p => Number(p.store_id) === Number(store.id)).length + ')'"></span>
                                    <i class="fa-solid fa-chevron-down transition-transform text-pistachio-500" :class="open ? 'rotate-180' : ''"></i>
                                </button>
                                <div x-show="open" class="p-3 space-y-2 border-t border-dark-600">
                                    <template x-for="pkg in packagesList.filter(p => Number(p.store_id) === Number(store.id))" :key="pkg.id">
                                        <div class="flex justify-between items-center bg-dark-800 p-3 rounded-xl border border-dark-700">
                                            <div>
                                                <p class="text-sm font-bold text-white" x-text="pkg.name"></p>
                                                <p class="text-[11px] text-gray-400 mt-1">
                                                    <span x-text="pkg.volume > 0 ? (pkg.volume + ' گیگ') : 'نامحدود'"></span> |
                                                    <span x-text="pkg.days > 0 ? (pkg.days + ' روز') : 'بدون انقضا'"></span> |
                                                    <span class="text-pistachio-500">کانتر: <span x-text="pkg.counter || 1"></span></span>
                                                </p>
                                            </div>
                                            <div class="flex gap-2">
                                                <button @click="startEditPackage(pkg)" class="text-blue-400 hover:bg-blue-500/20 p-2 rounded-lg transition-colors bg-dark-900"><i class="fa-solid fa-pen"></i></button>
                                                <button @click="deletePackage(pkg.id)" class="text-red-500 hover:bg-red-500/20 p-2 rounded-lg transition-colors bg-dark-900"><i class="fa-solid fa-trash"></i></button>
                                            </div>
                                        </div>
                                    </template>
                                    <p x-show="packagesList.filter(p => Number(p.store_id) === Number(store.id)).length === 0" class="text-xs text-gray-500 text-center py-2">پکیجی تعریف نشده است.</p>
                                </div>
                            </div>
                        </template>
                    </div>
                </div>
            </div>

            <!-- 4. گزارشات -->
            <div x-show="activeTab === 'reports'" class="space-y-5">
                <h3 class="text-pistachio-500 font-bold mb-2 pr-2 border-r-2 border-pistachio-500"><i class="fa-solid fa-chart-bar ml-1"></i> گزارش‌گیری</h3>
                <div class="bg-dark-800 p-5 rounded-3xl border border-dark-700 space-y-4">
                    <div>
                        <label class="block text-xs text-gray-400 mb-1">انتخاب فروشگاه</label>
                        <select x-model="reportParams.store_id" class="w-full bg-dark-900 border border-dark-600 rounded-xl p-3 text-white outline-none">
                            <option value="0">همه فروشگاه‌ها</option>
                            <template x-for="store in storesList" :key="store.id">
                                <option :value="String(store.id)" x-text="store.name"></option>
                            </template>
                        </select>
                    </div>
                    <div class="grid grid-cols-2 gap-3">
                        <div>
                            <label class="block text-xs text-gray-400 mb-1">از تاریخ و ساعت</label>
                            <input x-model="reportParams.start_date" type="datetime-local" class="w-full bg-dark-900 border border-dark-600 rounded-xl p-3 text-white outline-none text-[11px]" dir="ltr">
                        </div>
                        <div>
                            <label class="block text-xs text-gray-400 mb-1">تا تاریخ و ساعت</label>
                            <input x-model="reportParams.end_date" type="datetime-local" class="w-full bg-dark-900 border border-dark-600 rounded-xl p-3 text-white outline-none text-[11px]" dir="ltr">
                        </div>
                    </div>
                    <button @click="fetchReport()" class="w-full mt-2 bg-pistachio-500 hover:bg-pistachio-400 text-dark-900 font-bold py-3.5 rounded-xl glow-pistachio">دریافت گزارش</button>
                </div>
                <div class="bg-dark-800 p-5 rounded-3xl border border-dark-700" x-show="reportResults !== null">
                    <h4 class="text-pistachio-500 font-bold mb-4 border-b border-dark-700 pb-2">نتیجه جستجو</h4>
                    <div class="space-y-3">
                        <template x-for="res in reportResults" :key="res.package_name">
                            <div class="flex justify-between items-center bg-dark-900 p-3 rounded-xl border border-dark-600">
                                <span class="text-sm font-bold text-white" x-text="res.package_name"></span>
                                <div class="flex items-center gap-2">
                                    <span class="text-xs text-gray-400" x-text="(res.total_volume || 0) + ' GB'"></span>
                                    <span class="text-pistachio-500 font-bold text-xs bg-dark-800 px-3 py-1 rounded-lg" x-text="res.count + ' عدد'"></span>
                                </div>
                            </div>
                        </template>
                        <p x-show="reportResults && reportResults.length === 0" class="text-xs text-gray-500 text-center py-3">در این بازه زمانی کانفیگی ثبت نشده است.</p>
                    </div>
                </div>
            </div>

            <!-- 5. نمایندگان -->
            <div x-show="activeTab === 'users'" class="space-y-5">
                <h3 class="text-pistachio-500 font-bold mb-2 pr-2 border-r-2 border-pistachio-500">
                    <i class="fa-solid ml-1" :class="editUserId ? 'fa-user-pen' : 'fa-users'"></i>
                    <span x-text="editUserId ? 'ویرایش دسترسی نماینده' : 'تخصیص دسترسی بات'"></span>
                </h3>
                <div class="bg-dark-800 p-5 rounded-3xl border border-dark-700 space-y-4">
                    <div>
                        <label class="block text-xs text-gray-400 mb-1">Chat ID تلگرام *</label>
                        <input x-model="newUser.chat_id" type="text" placeholder="مثلاً 123456789" class="w-full bg-dark-900 border border-dark-600 rounded-xl p-3 text-pistachio-400 tracking-wider outline-none" dir="ltr">
                    </div>
                    <div>
                        <label class="block text-xs text-gray-400 mb-1">نام نماینده</label>
                        <input x-model="newUser.owner_name" type="text" placeholder="نام و نام خانوادگی" class="w-full bg-dark-900 border border-dark-600 rounded-xl p-3 text-white outline-none">
                    </div>
                    <label class="flex items-center gap-3 bg-dark-900 p-3 rounded-xl border border-dark-600 cursor-pointer">
                        <input type="checkbox" x-model="newUser.is_admin" class="w-5 h-5 rounded accent-pistachio-500">
                        <div>
                            <span class="text-sm font-bold text-white block">ادمین ربات</span>
                            <span class="text-[11px] text-gray-400">اجازه اجرای دستور /set_sub برای تغییر لینک ساب سرورها</span>
                        </div>
                    </label>
                    <div class="bg-dark-900 p-4 rounded-xl border border-dark-600">
                        <p class="text-xs text-gray-400 mb-3 border-b border-dark-700 pb-2">فروشگاه‌های مجاز برای این فرد</p>
                        <div class="space-y-2">
                            <template x-for="store in storesList" :key="store.id">
                                <label class="flex items-center gap-3 w-full p-2 rounded-lg hover:bg-dark-800 cursor-pointer">
                                    <input type="checkbox" :value="String(store.id)" x-model="newUser.allowed_stores" class="w-5 h-5 rounded accent-pistachio-500">
                                    <span class="text-sm" x-text="store.name"></span>
                                </label>
                            </template>
                            <p x-show="storesList.length === 0" class="text-xs text-gray-500">ابتدا از تب «فروشگاه‌ها» یک فروشگاه بسازید.</p>
                        </div>
                    </div>
                    <div class="flex gap-2">
                        <button @click="saveUser()" :disabled="busy" class="flex-1 bg-pistachio-500 hover:bg-pistachio-400 disabled:opacity-50 text-dark-900 font-bold py-3.5 rounded-xl glow-pistachio" x-text="editUserId ? 'ذخیره تغییرات نماینده' : 'ثبت نماینده'"></button>
                        <button x-show="editUserId" @click="cancelEditUser()" class="w-1/3 bg-dark-700 text-gray-300 border border-dark-600 font-bold py-3.5 rounded-xl">لغو</button>
                    </div>
                </div>

                <div class="bg-dark-800 p-5 rounded-3xl border border-dark-700">
                    <h4 class="text-pistachio-500 font-bold mb-4 border-b border-dark-700 pb-2">لیست نمایندگان مجاز</h4>
                    <div class="space-y-3">
                        <template x-for="user in usersList" :key="user.id">
                            <div class="flex justify-between items-center bg-dark-900 p-3 rounded-xl border border-dark-600">
                                <div>
                                    <p class="text-sm font-bold text-white flex items-center gap-2">
                                        <span x-text="user.owner_name || 'بدون نام'"></span>
                                        <span x-show="user.is_admin" class="text-[10px] bg-pistachio-500/20 text-pistachio-400 border border-pistachio-500/30 px-2 py-0.5 rounded-md">ادمین</span>
                                    </p>
                                    <p class="text-[11px] text-gray-400 mt-1" dir="ltr" x-text="user.chat_id"></p>
                                </div>
                                <div class="flex gap-2">
                                    <button @click="startEditUser(user)" class="text-blue-400 hover:bg-blue-500/20 p-2.5 rounded-xl transition-colors bg-dark-800"><i class="fa-solid fa-pen"></i></button>
                                    <button @click="deleteUser(user.id)" class="text-red-500 hover:bg-red-500/20 p-2.5 rounded-xl transition-colors bg-dark-800"><i class="fa-solid fa-trash"></i></button>
                                </div>
                            </div>
                        </template>
                        <p x-show="usersList.length === 0" class="text-xs text-gray-500 text-center py-4">هنوز نماینده‌ای ثبت نشده است.</p>
                    </div>
                </div>
            </div>

            <!-- 6. تنظیمات (ابتدا بکاپ دیتابیس، سپس ربات، سرورها و امنیت) -->
            <div x-show="activeTab === 'settings'" class="space-y-6">

                <!-- 1) بخش بکاپ و ریستور دیتابیس (اول از همه) -->
                <div class="bg-dark-800 p-5 rounded-3xl border border-dark-700 shadow-lg relative overflow-hidden">
                    <h4 class="text-pistachio-500 font-bold mb-4 border-b border-dark-700 pb-2 flex justify-between">
                        <span>محافظت از اطلاعات (دانلود و بازگردانی دیتابیس)</span>
                        <i class="fa-solid fa-database"></i>
                    </h4>
                    <div class="grid grid-cols-2 gap-4">
                        <button @click="downloadBackup()" class="flex flex-col items-center justify-center bg-dark-900 border border-dark-600 hover:border-pistachio-500 rounded-2xl p-4 transition-colors">
                            <i class="fa-solid fa-download text-3xl text-pistachio-500 mb-2"></i>
                            <span class="text-xs font-bold text-white">دریافت فایل بکاپ</span>
                        </button>
                        <div class="relative flex flex-col items-center justify-center bg-dark-900 border border-dark-600 hover:border-blue-500 rounded-2xl p-4 transition-colors cursor-pointer">
                            <input type="file" @change="uploadBackup" class="absolute inset-0 w-full h-full opacity-0 cursor-pointer" accept=".db">
                            <i class="fa-solid fa-upload text-3xl text-blue-500 mb-2"></i>
                            <span class="text-xs font-bold text-white">بازگردانی دیتابیس</span>
                        </div>
                    </div>
                </div>

                <!-- 2) بخش تنظیمات ربات تلگرام (تغییر توکن + وضعیت و لاگ خطا) -->
                <div class="bg-dark-800 p-5 rounded-3xl border border-dark-700 shadow-lg space-y-4">
                    <h4 class="text-pistachio-500 font-bold border-b border-dark-700 pb-2 flex justify-between items-center">
                        <span>تنظیمات ربات تلگرام (Bot Token)</span>
                        <span class="text-[11px] px-2.5 py-0.5 rounded-lg font-mono"
                              :class="botInfo.service_status === 'active' ? 'bg-emerald-500/20 text-emerald-400 border border-emerald-500/30' : 'bg-red-500/20 text-red-300 border border-red-500/30'"
                              x-text="botInfo.service_status || 'unknown'"></span>
                    </h4>
                    <div class="bg-dark-900 p-3 rounded-xl border border-dark-600 flex justify-between items-center text-xs">
                        <span class="text-gray-400">توکن فعلی:</span>
                        <span class="font-mono text-pistachio-400" dir="ltr" x-text="botInfo.configured ? botInfo.token_masked : 'تنظیم نشده'"></span>
                    </div>
                    <div>
                        <label class="block text-xs text-gray-400 mb-1">توکن جدید ربات تلگرام (از BotFather)</label>
                        <input x-model="newBotToken" type="text" placeholder="123456789:AAHxxxxxxxxxxxxxxxxxxxxxxxxxxxx" dir="ltr" class="w-full bg-dark-900 border border-dark-600 rounded-xl p-3 text-white font-mono text-xs outline-none">
                    </div>
                    <div class="flex gap-2">
                        <button @click="saveBotToken()" :disabled="busy" class="flex-1 bg-pistachio-500 hover:bg-pistachio-400 disabled:opacity-50 text-dark-900 font-bold py-3 rounded-xl glow-pistachio text-sm">
                            <i class="fa-solid fa-robot ml-1"></i> ذخیره توکن و ری‌استارت ربات
                        </button>
                        <button @click="restartBotOnly()" :disabled="busy" class="bg-dark-700 hover:bg-dark-600 text-white border border-dark-600 font-bold px-4 py-3 rounded-xl text-sm" title="ری‌استارت سرویس ربات">
                            <i class="fa-solid fa-rotate"></i>
                        </button>
                        <button @click="fetchBotInfo()" class="bg-dark-700 hover:bg-dark-600 text-pistachio-400 border border-dark-600 font-bold px-4 py-3 rounded-xl text-sm" title="به‌روزرسانی وضعیت و لاگ">
                            <i class="fa-solid fa-terminal"></i>
                        </button>
                    </div>
                    <div x-show="botInfo.logs" class="bg-black/60 border border-dark-600 rounded-xl p-3">
                        <p class="text-[10px] text-gray-400 mb-1.5 font-bold">آخرین لاگ سرویس ربات (proxy-bot):</p>
                        <pre class="text-[10px] text-gray-300 font-mono whitespace-pre-wrap break-all max-h-36 overflow-y-auto leading-relaxed" dir="ltr" x-text="botInfo.logs"></pre>
                    </div>
                </div>

                <!-- بخش مدیریت سرورهای X-UI / سنایی -->
                <div class="bg-dark-800 p-5 rounded-3xl border border-dark-700 shadow-lg">
                    <h4 class="text-pistachio-500 font-bold mb-4 border-b border-dark-700 pb-2 flex justify-between">
                        <span>مدیریت سرورهای X-UI و سنایی (v2 &amp; v3)</span>
                        <i class="fa-solid fa-server"></i>
                    </h4>

                    <div class="space-y-3 mb-6 bg-dark-900 p-4 rounded-2xl border border-dark-600">
                        <h5 class="text-xs text-white font-bold mb-1">
                            <i class="fa-solid ml-1" :class="editPanelId ? 'fa-pen' : 'fa-plus'"></i>
                            <span x-text="editPanelId ? 'ویرایش سرور' : 'افزودن سرور جدید'"></span>
                        </h5>
                        <div>
                            <label class="block text-[11px] text-gray-400 mb-1">نام نمایشی سرور *</label>
                            <input x-model="newPanel.name" type="text" placeholder="مثلاً سرور آلمان سنایی v3" class="w-full bg-dark-800 border border-dark-700 rounded-xl p-3 text-white outline-none text-sm">
                        </div>
                        <div>
                            <label class="block text-[11px] text-gray-400 mb-1">آدرس کامل پنل (همراه با Web Base Path) *</label>
                            <input x-model="newPanel.xui_url" type="text" placeholder="https://ip:2053/secretpath" dir="ltr" class="w-full bg-dark-800 border border-dark-700 rounded-xl p-3 text-white outline-none text-sm">
                        </div>
                        <div class="grid grid-cols-2 gap-3">
                            <div>
                                <label class="block text-[11px] text-gray-400 mb-1">یوزرنیم X-UI</label>
                                <input x-model="newPanel.xui_user" type="text" placeholder="admin" dir="ltr" class="w-full bg-dark-800 border border-dark-700 rounded-xl p-3 text-white outline-none text-sm">
                            </div>
                            <div>
                                <label class="block text-[11px] text-gray-400 mb-1">پسورد X-UI</label>
                                <input x-model="newPanel.xui_pass" type="password" :placeholder="editPanelId ? 'خالی = بدون تغییر' : 'پسورد پنل'" dir="ltr" class="w-full bg-dark-800 border border-dark-700 rounded-xl p-3 text-white outline-none text-sm">
                            </div>
                        </div>
                        <div>
                            <label class="block text-[11px] text-pistachio-400 mb-1">API Token سنایی v3 (اختیاری - عالی برای 2FA و نسخه‌های جدید)</label>
                            <input x-model="newPanel.api_token" type="text" placeholder="در پنل 3x-ui v3 > Settings > API Tokens (با دسترسی admin)" dir="ltr" class="w-full bg-dark-800 border border-dark-700 rounded-xl p-3 text-white font-mono text-xs outline-none">
                        </div>
                        <div>
                            <label class="block text-[11px] text-gray-400 mb-1">لینک پایه سابسکریپشن (اختیاری)</label>
                            <input x-model="newPanel.sub_url" type="text" placeholder="https://sub.domain.com:2096/sub/" dir="ltr" class="w-full bg-dark-800 border border-dark-700 rounded-xl p-3 text-white outline-none text-sm">
                        </div>
                        <div>
                            <label class="block text-[11px] text-gray-400 mb-1">کانفیگ تانل Xray برای دسترسی به سرور (اختیاری)</label>
                            <textarea x-model="newPanel.vpn_config" rows="2" placeholder="vless:// یا vmess://" dir="ltr" class="w-full bg-dark-800 border border-dark-700 rounded-xl p-3 text-white outline-none resize-none text-xs font-mono"></textarea>
                        </div>
                        <div class="flex gap-2 mt-2">
                            <button @click="testPanel()" :disabled="testingPanel" class="bg-blue-600/20 hover:bg-blue-600/30 text-blue-300 border border-blue-500/40 font-bold px-4 py-3 rounded-xl text-xs whitespace-nowrap">
                                <i class="fa-solid" :class="testingPanel ? 'fa-spinner fa-spin' : 'fa-plug'"></i> تست اتصال
                            </button>
                            <button @click="savePanel()" :disabled="busy" class="flex-1 bg-pistachio-500 hover:bg-pistachio-400 disabled:opacity-50 text-dark-900 font-bold py-3 rounded-xl glow-pistachio text-sm" x-text="editPanelId ? 'ذخیره تغییرات سرور' : 'ثبت سرور'"></button>
                            <button x-show="editPanelId" @click="cancelEditPanel()" class="bg-dark-700 text-gray-300 font-bold px-4 py-3 rounded-xl border border-dark-600 text-sm">لغو</button>
                        </div>
                    </div>

                    <div class="space-y-3">
                        <template x-for="p in panelsList" :key="p.id">
                            <div class="flex justify-between items-center bg-dark-900 p-3 rounded-xl border border-dark-600">
                                <div class="min-w-0 pl-2">
                                    <p class="text-sm font-bold text-white flex items-center gap-2">
                                        <span class="truncate" x-text="p.name"></span>
                                        <span x-show="p.api_token" class="text-[10px] bg-blue-500/20 text-blue-300 border border-blue-500/30 px-1.5 py-0.5 rounded">API Token</span>
                                        <i x-show="p.vpn_config" class="fa-solid fa-shield text-pistachio-500 text-xs" title="دارای تانل"></i>
                                    </p>
                                    <p class="text-[10px] text-gray-400 mt-1 truncate" dir="ltr" x-text="p.xui_url"></p>
                                </div>
                                <div class="flex gap-2 shrink-0">
                                    <button @click="startEditPanel(p)" class="text-blue-400 hover:bg-blue-500/20 p-2 bg-dark-800 rounded-lg"><i class="fa-solid fa-pen"></i></button>
                                    <button @click="deletePanel(p.id)" class="text-red-500 hover:bg-red-500/20 p-2 bg-dark-800 rounded-lg"><i class="fa-solid fa-trash"></i></button>
                                </div>
                            </div>
                        </template>
                        <p x-show="panelsList.length === 0" class="text-xs text-gray-500 text-center py-4">هنوز سروری ثبت نشده است.</p>
                    </div>
                </div>

                <!-- بخش تغییر رمز عبور و نام کاربری ادمین پنل -->
                <div class="bg-dark-800 p-5 rounded-3xl border border-dark-700 shadow-lg space-y-3">
                    <h4 class="text-pistachio-500 font-bold border-b border-dark-700 pb-2 flex justify-between">
                        <span>امنیت ورود به پنل (تغییر نام کاربری / رمز عبور)</span>
                        <i class="fa-solid fa-key"></i>
                    </h4>
                    <input x-model="adminForm.current_password" type="password" placeholder="رمز عبور فعلی *" dir="ltr" class="w-full bg-dark-900 border border-dark-600 rounded-xl p-3 text-white outline-none text-sm">
                    <div class="grid grid-cols-2 gap-3">
                        <input x-model="adminForm.new_username" type="text" placeholder="نام کاربری جدید (اختیاری)" dir="ltr" class="w-full bg-dark-900 border border-dark-600 rounded-xl p-3 text-white outline-none text-sm">
                        <input x-model="adminForm.new_password" type="password" placeholder="رمز عبور جدید (حداقل ۶ کاراکتر)" dir="ltr" class="w-full bg-dark-900 border border-dark-600 rounded-xl p-3 text-white outline-none text-sm">
                    </div>
                    <button @click="saveAdminCredentials()" :disabled="busy" class="w-full bg-dark-700 hover:bg-dark-600 text-pistachio-400 border border-pistachio-500/40 font-bold py-3 rounded-xl text-sm">
                        به‌روزرسانی اطلاعات ورود ادمین
                    </button>
                </div>
            </div>
        </main>

        <!-- نوار پایین -->
        <nav class="fixed bottom-0 left-0 w-full bg-dark-800/95 backdrop-blur-md border-t border-dark-700 pb-2 pt-2 px-1 z-30">
            <div class="flex justify-between items-center h-14 max-w-3xl mx-auto">
                <button @click="activeTab = 'dashboard'" class="flex flex-col items-center justify-center w-full h-full transition-colors" :class="activeTab === 'dashboard' ? 'text-pistachio-500' : 'text-gray-500'"><i class="fa-solid fa-chart-pie text-lg mb-1"></i><span class="text-[9px] font-bold">داشبورد</span></button>
                <button @click="activeTab = 'stores'" class="flex flex-col items-center justify-center w-full h-full transition-colors" :class="activeTab === 'stores' ? 'text-pistachio-500' : 'text-gray-500'"><i class="fa-solid fa-store text-lg mb-1"></i><span class="text-[9px] font-bold">فروشگاه‌ها</span></button>
                <button @click="activeTab = 'packages'" class="flex flex-col items-center justify-center w-full h-full transition-colors" :class="activeTab === 'packages' ? 'text-pistachio-500' : 'text-gray-500'"><i class="fa-solid fa-box-open text-lg mb-1"></i><span class="text-[9px] font-bold">پکیج‌ها</span></button>
                <button @click="activeTab = 'reports'" class="flex flex-col items-center justify-center w-full h-full transition-colors" :class="activeTab === 'reports' ? 'text-pistachio-500' : 'text-gray-500'"><i class="fa-solid fa-chart-bar text-lg mb-1"></i><span class="text-[9px] font-bold">گزارشات</span></button>
                <button @click="activeTab = 'users'" class="flex flex-col items-center justify-center w-full h-full transition-colors" :class="activeTab === 'users' ? 'text-pistachio-500' : 'text-gray-500'"><i class="fa-solid fa-users text-lg mb-1"></i><span class="text-[9px] font-bold">نمایندگان</span></button>
                <button @click="activeTab = 'settings'" class="flex flex-col items-center justify-center w-full h-full transition-colors" :class="activeTab === 'settings' ? 'text-pistachio-500' : 'text-gray-500'"><i class="fa-solid fa-gear text-lg mb-1"></i><span class="text-[9px] font-bold">تنظیمات</span></button>
            </div>
        </nav>
    </div>

    <script>
        function panelApp() {
            return {
                authChecking: true,
                loggedIn: false,
                loggingIn: false,
                busy: false,
                testingPanel: false,
                activeTab: 'dashboard',
                currentUsername: '',
                loginUser: '',
                loginPass: '',

                toast: { show: false, message: '', type: 'success', timer: null },

                panelsList: [],
                storesList: [],
                packagesList: [],
                usersList: [],
                stats: { total_configs: 0, total_volume: 0, active_stores: 0, store_stats: [] },
                botInfo: { configured: false, token_masked: '', service_status: '', logs: '' },
                newBotToken: '',
                adminForm: { current_password: '', new_username: '', new_password: '' },

                serverClock: '',
                clockInterval: null,

                editStoreId: null,
                editPackageId: null,
                editPanelId: null,
                editUserId: null,

                newPanel: { name: '', xui_url: '', xui_user: '', xui_pass: '', vpn_config: '', sub_url: '', api_token: '' },
                newStore: { name: '', panel_id: '', inbound_port: '', prefix: '' },
                newPackage: { store_id: '', name: '', volume: '', days: '', suffix: '', counter: 1 },
                newUser: { chat_id: '', owner_name: '', allowed_stores: [], is_admin: false },

                reportParams: { store_id: '0', start_date: '', end_date: '' },
                reportResults: null,

                showToast(message, type = 'success') {
                    if (this.toast.timer) clearTimeout(this.toast.timer);
                    this.toast.message = message;
                    this.toast.type = type;
                    this.toast.show = true;
                    this.toast.timer = setTimeout(() => { this.toast.show = false; }, 4500);
                },

                scrollMainTop() {
                    this.$nextTick(() => {
                        if (this.$refs.mainScroll) {
                            this.$refs.mainScroll.scrollTo({ top: 0, behavior: 'smooth' });
                        }
                    });
                },

                extractError(data, fallback = 'خطای ناشناخته در ارتباط با سرور') {
                    if (!data) return fallback;
                    if (typeof data.detail === 'string') return data.detail;
                    if (Array.isArray(data.detail) && data.detail.length > 0) {
                        return data.detail.map(e => e.msg || JSON.stringify(e)).join(' | ');
                    }
                    if (typeof data.message === 'string') return data.message;
                    return fallback;
                },

                async apiFetch(url, options = {}) {
                    const opts = { credentials: 'same-origin', ...options };
                    const res = await fetch(url, opts);
                    if (res.status === 401) {
                        this.loggedIn = false;
                        this.currentUsername = '';
                        throw new Error('نشست شما منقضی شده است. لطفاً دوباره وارد شوید.');
                    }
                    let data = null;
                    const ct = res.headers.get('content-type') || '';
                    if (ct.includes('application/json')) {
                        data = await res.json();
                    }
                    if (!res.ok) {
                        throw new Error(this.extractError(data, `خطای سرور (${res.status})`));
                    }
                    return data;
                },

                async initData() {
                    this.authChecking = true;
                    try {
                        const res = await fetch('/api/me', { credentials: 'same-origin' });
                        if (res.ok) {
                            const me = await res.json();
                            this.loggedIn = true;
                            this.currentUsername = me.username || '';
                            await this.loadAllData();
                        } else {
                            this.loggedIn = false;
                        }
                    } catch (e) {
                        this.loggedIn = false;
                    } finally {
                        this.authChecking = false;
                    }
                },

                async loadAllData() {
                    await Promise.all([
                        this.fetchStats(),
                        this.fetchPanels(),
                        this.fetchStores(),
                        this.fetchPackages(),
                        this.fetchUsers(),
                        this.fetchBotInfo()
                    ]);
                },

                async doLogin() {
                    if (!this.loginUser.trim() || !this.loginPass) {
                        return this.showToast('نام کاربری و رمز عبور را وارد کنید.', 'error');
                    }
                    this.loggingIn = true;
                    try {
                        const res = await fetch('/api/login', {
                            method: 'POST',
                            credentials: 'same-origin',
                            headers: { 'Content-Type': 'application/json' },
                            body: JSON.stringify({ username: this.loginUser, password: this.loginPass })
                        });
                        const data = await res.json().catch(() => ({}));
                        if (!res.ok) {
                            return this.showToast(this.extractError(data, 'ورود ناموفق بود'), 'error');
                        }
                        this.loggedIn = true;
                        this.currentUsername = data.username || this.loginUser;
                        this.loginPass = '';
                        this.showToast('با موفقیت وارد شدید.');
                        await this.loadAllData();
                    } catch (e) {
                        this.showToast('خطا در برقراری ارتباط با سرور', 'error');
                    } finally {
                        this.loggingIn = false;
                    }
                },

                async doLogout() {
                    try {
                        await fetch('/api/logout', { method: 'POST', credentials: 'same-origin' });
                    } catch (e) {}
                    this.loggedIn = false;
                    this.currentUsername = '';
                    this.panelsList = [];
                    this.storesList = [];
                    this.packagesList = [];
                    this.usersList = [];
                    this.showToast('از پنل خارج شدید.');
                },

                startClock(initialTime) {
                    if (!initialTime) return;
                    if (this.clockInterval) clearInterval(this.clockInterval);
                    let t = new Date(initialTime.replace(' ', 'T'));
                    this.serverClock = initialTime;
                    this.clockInterval = setInterval(() => {
                        t.setSeconds(t.getSeconds() + 1);
                        const pad = n => String(n).padStart(2, '0');
                        this.serverClock = `${t.getFullYear()}-${pad(t.getMonth()+1)}-${pad(t.getDate())} ${pad(t.getHours())}:${pad(t.getMinutes())}:${pad(t.getSeconds())}`;
                    }, 1000);
                },

                async fetchStats() {
                    try {
                        this.stats = await this.apiFetch('/api/stats');
                        this.startClock(this.stats.server_time);
                    } catch (e) { this.showToast(e.message, 'error'); }
                },

                // ---- Bot Settings ----
                async fetchBotInfo() {
                    try {
                        this.botInfo = await this.apiFetch('/api/settings/bot');
                    } catch (e) {}
                },

                async saveBotToken() {
                    if (!this.newBotToken.trim()) return this.showToast('توکن جدید را وارد کنید.', 'error');
                    this.busy = true;
                    try {
                        const res = await this.apiFetch('/api/settings/bot', {
                            method: 'POST',
                            headers: { 'Content-Type': 'application/json' },
                            body: JSON.stringify({ bot_token: this.newBotToken.trim() })
                        });
                        this.newBotToken = '';
                        await this.fetchBotInfo();
                        this.showToast(res.message || 'توکن ربات ذخیره و ری‌استارت شد.', res.status === 'warning' ? 'warning' : 'success');
                    } catch (e) {
                        this.showToast(e.message, 'error');
                    } finally { this.busy = false; }
                },

                async restartBotOnly() {
                    this.busy = true;
                    try {
                        const res = await this.apiFetch('/api/settings/bot/restart', { method: 'POST' });
                        await this.fetchBotInfo();
                        this.showToast(res.message || 'ربات ری‌استارت شد.');
                    } catch (e) {
                        this.showToast(e.message, 'error');
                    } finally { this.busy = false; }
                },

                async saveAdminCredentials() {
                    if (!this.adminForm.current_password) return this.showToast('رمز عبور فعلی الزامی است.', 'error');
                    this.busy = true;
                    try {
                        const res = await this.apiFetch('/api/settings/admin', {
                            method: 'POST',
                            headers: { 'Content-Type': 'application/json' },
                            body: JSON.stringify(this.adminForm)
                        });
                        this.currentUsername = res.username || this.currentUsername;
                        this.adminForm = { current_password: '', new_username: '', new_password: '' };
                        this.showToast('اطلاعات ورود ادمین با موفقیت به‌روزرسانی شد.');
                    } catch (e) {
                        this.showToast(e.message, 'error');
                    } finally { this.busy = false; }
                },

                // ---- Backup & Restore ----
                downloadBackup() { window.location.href = '/api/backup'; },
                async uploadBackup(event) {
                    const file = event.target.files[0];
                    event.target.value = '';
                    if (!file) return;
                    if (!confirm('⚠️ بازگردانی بکاپ، تمام اطلاعات فعلی را پاک و جایگزین می‌کند. مطمئن هستید؟')) return;
                    const formData = new FormData();
                    formData.append('file', file);
                    try {
                        await this.apiFetch('/api/restore', { method: 'POST', body: formData });
                        this.showToast('بکاپ با موفقیت بازگردانی شد.');
                        await this.loadAllData();
                    } catch (e) {
                        this.showToast(e.message, 'error');
                    }
                },

                // ---- Panels ----
                async fetchPanels() {
                    try { this.panelsList = await this.apiFetch('/api/panels'); }
                    catch (e) { this.showToast(e.message, 'error'); }
                },
                startEditPanel(p) {
                    this.editPanelId = p.id;
                    this.newPanel = {
                        name: p.name || '',
                        xui_url: p.xui_url || '',
                        xui_user: p.xui_user || '',
                        xui_pass: p.xui_pass || '',
                        vpn_config: p.vpn_config || '',
                        sub_url: p.sub_url || '',
                        api_token: p.api_token || ''
                    };
                    this.scrollMainTop();
                },
                cancelEditPanel() {
                    this.editPanelId = null;
                    this.newPanel = { name: '', xui_url: '', xui_user: '', xui_pass: '', vpn_config: '', sub_url: '', api_token: '' };
                },
                async testPanel() {
                    if (!this.newPanel.xui_url.trim()) return this.showToast('ابتدا آدرس سرور را وارد کنید.', 'error');
                    this.testingPanel = true;
                    try {
                        const res = await this.apiFetch('/api/panels/test', {
                            method: 'POST',
                            headers: { 'Content-Type': 'application/json' },
                            body: JSON.stringify({ ...this.newPanel, name: this.newPanel.name || 'Test' })
                        });
                        this.showToast(res.message, res.success ? 'success' : 'error');
                    } catch (e) {
                        this.showToast(e.message, 'error');
                    } finally { this.testingPanel = false; }
                },
                async savePanel() {
                    if (!this.newPanel.name.trim() || !this.newPanel.xui_url.trim()) {
                        return this.showToast('نام و آدرس سرور الزامی است.', 'error');
                    }
                    this.busy = true;
                    try {
                        if (this.editPanelId) {
                            await this.apiFetch('/api/panels/' + this.editPanelId, {
                                method: 'PUT',
                                headers: { 'Content-Type': 'application/json' },
                                body: JSON.stringify(this.newPanel)
                            });
                            this.cancelEditPanel();
                            this.showToast('تغییرات سرور ذخیره شد.');
                        } else {
                            await this.apiFetch('/api/panels', {
                                method: 'POST',
                                headers: { 'Content-Type': 'application/json' },
                                body: JSON.stringify(this.newPanel)
                            });
                            this.cancelEditPanel();
                            this.showToast('سرور جدید با موفقیت ثبت شد.');
                        }
                        await this.fetchPanels();
                        await this.fetchStores();
                    } catch (e) {
                        this.showToast(e.message, 'error');
                    } finally { this.busy = false; }
                },
                async deletePanel(id) {
                    if (!confirm('آیا از حذف این سرور مطمئن هستید؟')) return;
                    try {
                        await this.apiFetch('/api/panels/' + id, { method: 'DELETE' });
                        this.showToast('سرور حذف شد.');
                        await this.fetchPanels();
                    } catch (e) { this.showToast(e.message, 'error'); }
                },

                // ---- Stores ----
                async fetchStores() {
                    try {
                        this.storesList = await this.apiFetch('/api/stores');
                        await this.fetchStats();
                    } catch (e) { this.showToast(e.message, 'error'); }
                },
                startEditStore(store) {
                    this.editStoreId = store.id;
                    this.newStore = {
                        name: store.name || '',
                        panel_id: store.panel_id ? String(store.panel_id) : '',
                        inbound_port: store.inbound_port ?? '',
                        prefix: store.prefix || ''
                    };
                    this.scrollMainTop();
                },
                cancelEditStore() {
                    this.editStoreId = null;
                    this.newStore = { name: '', panel_id: '', inbound_port: '', prefix: '' };
                },
                async saveStore() {
                    if (!this.newStore.name.trim()) return this.showToast('نام فروشگاه را وارد کنید.', 'error');
                    if (!this.newStore.panel_id) return this.showToast('سرور متصل به فروشگاه را انتخاب کنید.', 'error');
                    if (!this.newStore.inbound_port) return this.showToast('شماره پورت Inbound را وارد کنید.', 'error');
                    this.busy = true;
                    try {
                        const payload = {
                            name: this.newStore.name.trim(),
                            panel_id: Number(this.newStore.panel_id),
                            inbound_port: Number(this.newStore.inbound_port),
                            prefix: (this.newStore.prefix || '').trim()
                        };
                        if (this.editStoreId) {
                            await this.apiFetch('/api/stores/' + this.editStoreId, {
                                method: 'PUT',
                                headers: { 'Content-Type': 'application/json' },
                                body: JSON.stringify(payload)
                            });
                            this.cancelEditStore();
                            this.showToast('تغییرات فروشگاه ذخیره شد.');
                        } else {
                            await this.apiFetch('/api/stores', {
                                method: 'POST',
                                headers: { 'Content-Type': 'application/json' },
                                body: JSON.stringify(payload)
                            });
                            this.cancelEditStore();
                            this.showToast('فروشگاه جدید با موفقیت ذخیره شد.');
                        }
                        await this.fetchStores();
                    } catch (e) {
                        this.showToast(e.message, 'error');
                    } finally { this.busy = false; }
                },
                async deleteStore(id) {
                    if (!confirm('با حذف فروشگاه، پکیج‌های آن نیز حذف می‌شوند. مطمئن هستید؟')) return;
                    try {
                        await this.apiFetch('/api/stores/' + id, { method: 'DELETE' });
                        this.showToast('فروشگاه حذف شد.');
                        await this.fetchStores();
                        await this.fetchPackages();
                    } catch (e) { this.showToast(e.message, 'error'); }
                },

                // ---- Packages ----
                async fetchPackages() {
                    try { this.packagesList = await this.apiFetch('/api/packages'); }
                    catch (e) { this.showToast(e.message, 'error'); }
                },
                async startEditPackage(pkg) {
                    try {
                        const latestPackages = await this.apiFetch('/api/packages');
                        this.packagesList = latestPackages;
                        const latest = latestPackages.find(p => p.id === pkg.id) || pkg;
                        this.editPackageId = latest.id;
                        this.newPackage = {
                            store_id: String(latest.store_id),
                            name: latest.name || '',
                            volume: latest.volume ?? 0,
                            days: latest.days ?? 0,
                            suffix: latest.suffix || '',
                            counter: latest.counter || 1
                        };
                    } catch (e) {
                        this.editPackageId = pkg.id;
                        this.newPackage = {
                            store_id: String(pkg.store_id),
                            name: pkg.name || '',
                            volume: pkg.volume ?? 0,
                            days: pkg.days ?? 0,
                            suffix: pkg.suffix || '',
                            counter: pkg.counter || 1
                        };
                    }
                    this.scrollMainTop();
                },
                cancelEditPackage() {
                    this.editPackageId = null;
                    this.newPackage = { store_id: '', name: '', volume: '', days: '', suffix: '', counter: 1 };
                },
                async savePackage() {
                    if (!this.newPackage.store_id) return this.showToast('ابتدا فروشگاه را انتخاب کنید.', 'error');
                    if (!this.newPackage.name.trim()) return this.showToast('نام دکمه نمایشی پکیج را وارد کنید.', 'error');
                    this.busy = true;
                    try {
                        const payload = {
                            store_id: Number(this.newPackage.store_id),
                            name: this.newPackage.name.trim(),
                            volume: this.newPackage.volume === '' ? 0 : Number(this.newPackage.volume),
                            days: this.newPackage.days === '' ? 0 : Number(this.newPackage.days),
                            suffix: (this.newPackage.suffix || '').trim(),
                            counter: this.newPackage.counter === '' ? 1 : Math.max(1, Number(this.newPackage.counter))
                        };
                        if (this.editPackageId) {
                            await this.apiFetch('/api/packages/' + this.editPackageId, {
                                method: 'PUT',
                                headers: { 'Content-Type': 'application/json' },
                                body: JSON.stringify(payload)
                            });
                            this.cancelEditPackage();
                            this.showToast('تغییرات پکیج ذخیره شد.');
                        } else {
                            await this.apiFetch('/api/packages', {
                                method: 'POST',
                                headers: { 'Content-Type': 'application/json' },
                                body: JSON.stringify(payload)
                            });
                            this.cancelEditPackage();
                            this.showToast('پکیج جدید با موفقیت ذخیره شد.');
                        }
                        await this.fetchPackages();
                    } catch (e) {
                        this.showToast(e.message, 'error');
                    } finally { this.busy = false; }
                },
                async deletePackage(id) {
                    if (!confirm('آیا از حذف این پکیج مطمئن هستید؟')) return;
                    try {
                        await this.apiFetch('/api/packages/' + id, { method: 'DELETE' });
                        this.showToast('پکیج حذف شد.');
                        await this.fetchPackages();
                    } catch (e) { this.showToast(e.message, 'error'); }
                },

                // ---- Users ----
                async fetchUsers() {
                    try { this.usersList = await this.apiFetch('/api/users'); }
                    catch (e) { this.showToast(e.message, 'error'); }
                },
                startEditUser(user) {
                    this.editUserId = user.id;
                    const storesArr = (user.allowed_stores || '').split(',').map(s => s.trim()).filter(Boolean);
                    this.newUser = {
                        chat_id: String(user.chat_id || ''),
                        owner_name: user.owner_name || '',
                        allowed_stores: storesArr,
                        is_admin: Boolean(user.is_admin)
                    };
                    this.scrollMainTop();
                },
                cancelEditUser() {
                    this.editUserId = null;
                    this.newUser = { chat_id: '', owner_name: '', allowed_stores: [], is_admin: false };
                },
                async saveUser() {
                    if (!String(this.newUser.chat_id || '').trim()) return this.showToast('Chat ID الزامی است.', 'error');
                    this.busy = true;
                    try {
                        const payload = {
                            chat_id: String(this.newUser.chat_id).trim(),
                            owner_name: (this.newUser.owner_name || '').trim(),
                            allowed_stores: this.newUser.allowed_stores.map(x => Number(x)).filter(n => !isNaN(n) && n > 0),
                            is_admin: Boolean(this.newUser.is_admin)
                        };
                        if (this.editUserId) {
                            await this.apiFetch('/api/users/' + this.editUserId, {
                                method: 'PUT',
                                headers: { 'Content-Type': 'application/json' },
                                body: JSON.stringify(payload)
                            });
                            this.cancelEditUser();
                            this.showToast('اطلاعات نماینده به‌روزرسانی شد.');
                        } else {
                            await this.apiFetch('/api/users', {
                                method: 'POST',
                                headers: { 'Content-Type': 'application/json' },
                                body: JSON.stringify(payload)
                            });
                            this.cancelEditUser();
                            this.showToast('نماینده با موفقیت ثبت شد.');
                        }
                        await this.fetchUsers();
                    } catch (e) {
                        this.showToast(e.message, 'error');
                    } finally { this.busy = false; }
                },
                async deleteUser(id) {
                    if (!confirm('آیا از حذف این نماینده مطمئن هستید؟')) return;
                    try {
                        await this.apiFetch('/api/users/' + id, { method: 'DELETE' });
                        this.showToast('نماینده حذف شد.');
                        await this.fetchUsers();
                    } catch (e) { this.showToast(e.message, 'error'); }
                },

                // ---- Reports ----
                async fetchReport() {
                    if (!this.reportParams.start_date || !this.reportParams.end_date) {
                        return this.showToast('بازه زمانی شروع و پایان را انتخاب کنید.', 'error');
                    }
                    const s_date = this.reportParams.start_date.replace('T', ' ') + ':00';
                    const e_date = this.reportParams.end_date.replace('T', ' ') + ':59';
                    try {
                        this.reportResults = await this.apiFetch(
                            `/api/reports?store_id=${encodeURIComponent(this.reportParams.store_id || '0')}&start_date=${encodeURIComponent(s_date)}&end_date=${encodeURIComponent(e_date)}`
                        );
                    } catch (e) {
                        this.showToast(e.message, 'error');
                    }
                }
            }
        }
    </script>
</body>
</html>

PROXY_MANAGER_EOF

cat << 'PROXY_MANAGER_EOF' > /root/Proxy-Manager/uninstall.sh
#!/bin/bash
set -e

if [ "$EUID" -ne 0 ]; then
  echo "❌ Please run as root (sudo bash uninstall.sh)"
  exit 1
fi

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
CYAN='\033[0;36m'
NC='\033[0m'

FORCE=0
if [[ "$1" == "-y" || "$1" == "--yes" || "$1" == "--force" ]]; then
  FORCE=1
fi

clear
echo -e "${RED}=====================================================${NC}"
echo -e "${RED}     🗑️  Proxy-Manager Complete Uninstaller  🗑️     ${NC}"
echo -e "${RED}=====================================================${NC}"
echo -e "${YELLOW}This will stop and remove:${NC}"
echo "  • systemd services: proxy-panel, proxy-bot"
echo "  • Project directory: /root/Proxy-Manager"
echo "  • CLI tool: /usr/local/bin/manager"
echo "  • Temporary tunnel files: /tmp/xray_tunnel_*.json"
echo ""

if [ "$FORCE" -eq 0 ]; then
  read -p "⚠️  Are you sure you want to uninstall Proxy-Manager? (y/N): " confirm
  if [[ ! "$confirm" =~ ^[Yy]$ ]]; then
    echo -e "${CYAN}❎ Uninstall cancelled.${NC}"
    exit 0
  fi

  if [ -f "/root/Proxy-Manager/panel_database.db" ]; then
    read -p "💾 Save a backup of panel_database.db to /root/ before deleting? (y/N): " keep_db
    if [[ "$keep_db" =~ ^[Yy]$ ]]; then
      DB_BAK="/root/proxy_manager_db_backup_$(date +%Y%m%d_%H%M%S).db"
      cp -f "/root/Proxy-Manager/panel_database.db" "$DB_BAK"
      chmod 600 "$DB_BAK"
      echo -e "${GREEN}✅ Database backup saved at: ${DB_BAK}${NC}"
    fi
  fi
fi

echo -e "\n${GREEN}[1/4] Stopping and disabling systemd services...${NC}"
systemctl stop proxy-panel proxy-bot 2>/dev/null || true
systemctl disable proxy-panel proxy-bot 2>/dev/null || true
pkill -f "/root/Proxy-Manager/panel_env/bin/python" 2>/dev/null || true

echo -e "${GREEN}[2/4] Removing systemd unit files...${NC}"
rm -f /etc/systemd/system/proxy-panel.service
rm -f /etc/systemd/system/proxy-bot.service
systemctl daemon-reload
systemctl reset-failed 2>/dev/null || true

echo -e "${GREEN}[3/4] Removing application files and CLI manager...${NC}"
rm -rf /root/Proxy-Manager
rm -f /usr/local/bin/manager
rm -f /tmp/xray_tunnel_*.json

echo -e "${GREEN}[4/4] Checking optional cleanups...${NC}"
if [ "$FORCE" -eq 0 ]; then
  if ls -d /root/Proxy-Manager-backup-* >/dev/null 2>&1; then
    read -p "🗂️  Also remove old patch backup folders (/root/Proxy-Manager-backup-*)? (y/N): " del_bak
    if [[ "$del_bak" =~ ^[Yy]$ ]]; then
      rm -rf /root/Proxy-Manager-backup-*
      echo -e "${GREEN}✅ Old backup folders removed.${NC}"
    fi
  fi

  if [ -f "/usr/local/bin/xray" ]; then
    echo -e "${YELLOW}Note: Only remove Xray if 3x-ui / another panel is NOT installed on this same server.${NC}"
    read -p "🌐 Also uninstall Xray core (/usr/local/bin/xray)? (y/N): " del_xray
    if [[ "$del_xray" =~ ^[Yy]$ ]]; then
      bash -c "$(curl -L https://github.com/XTLS/Xray-install/raw/main/install-release.sh)" @ remove --purge || true
      echo -e "${GREEN}✅ Xray core removed.${NC}"
    fi
  fi
fi

echo -e "\n${CYAN}=====================================================${NC}"
echo -e "${GREEN}✅ Proxy-Manager has been completely uninstalled!${NC}"
echo -e "${CYAN}=====================================================${NC}"

PROXY_MANAGER_EOF
chmod +x /root/Proxy-Manager/uninstall.sh

echo -e "\n${GREEN}[4/5] Building CLI management tool (manager)...${NC}"
cat << 'PROXY_MANAGER_EOF' > /usr/local/bin/manager
#!/bin/bash
RED='\033[0;31m'
GREEN='\033[0;32m'
CYAN='\033[0;36m'
YELLOW='\033[0;33m'
NC='\033[0m'

PY="/root/Proxy-Manager/panel_env/bin/python"

clear
echo -e "${CYAN}==========================================="
echo -e "       ⚙️  Proxy Server Management Menu  ⚙️"
echo -e "===========================================${NC}"
echo "1) 🤖 Change Telegram Bot Token"
echo "2) 🌐 Change Web Panel Port"
echo "3) 🔑 Change Panel Admin Username/Password"
echo "4) 🔄 Restart Services (Panel & Bot)"
echo "5) 📋 Show Services Status"
echo "6) 🔴 Uninstall & Completely Clean Server"
echo "0) ❌ Exit"
echo -e "${CYAN}===========================================${NC}"
read -p "Your choice: " choice

case $choice in
    1)
        read -p "Enter new Bot Token: " new_token
        NEW_TOKEN="$new_token" "$PY" - << 'PYEOF'
import json, os
p = "/root/Proxy-Manager/bot_config.json"
cfg = {}
if os.path.exists(p):
    with open(p, "r", encoding="utf-8") as f:
        cfg = json.load(f)
cfg["bot_token"] = os.environ["NEW_TOKEN"].strip()
with open(p, "w", encoding="utf-8") as f:
    json.dump(cfg, f, indent=2)
os.chmod(p, 0o600)
PYEOF
        systemctl restart proxy-bot
        echo -e "${GREEN}✅ Token updated safely and Bot restarted.${NC}"
        ;;
    2)
        read -p "Enter new port (1-65535): " new_port
        NEW_PORT="$new_port" "$PY" - << 'PYEOF'
import json, os, sys
port = int(os.environ["NEW_PORT"].strip())
if not (1 <= port <= 65535):
    sys.exit("Invalid port")
p = "/root/Proxy-Manager/bot_config.json"
cfg = {}
if os.path.exists(p):
    with open(p, "r", encoding="utf-8") as f:
        cfg = json.load(f)
cfg["panel_port"] = port
with open(p, "w", encoding="utf-8") as f:
    json.dump(cfg, f, indent=2)
os.chmod(p, 0o600)
PYEOF
        systemctl restart proxy-panel
        echo -e "${GREEN}✅ Port changed to $new_port and Panel restarted.${NC}"
        ;;
    3)
        read -p "New Admin Username: " new_u
        read -s -p "New Admin Password: " new_p
        echo ""
        NEW_U="$new_u" NEW_P="$new_p" "$PY" - << 'PYEOF'
import hashlib, json, os, secrets
p = "/root/Proxy-Manager/admin_auth.json"
data = {}
if os.path.exists(p):
    with open(p, "r", encoding="utf-8") as f:
        data = json.load(f)
salt = secrets.token_bytes(16)
dk = hashlib.pbkdf2_hmac("sha256", os.environ["NEW_P"].encode("utf-8"), salt, 200000)
data["username"] = os.environ["NEW_U"].strip()
data["password_hash"] = f"pbkdf2_sha256${salt.hex()}${dk.hex()}"
data.pop("password", None)
data["secret_key"] = data.get("secret_key") or secrets.token_hex(32)
data["session_epoch"] = int(data.get("session_epoch", 1)) + 1
with open(p, "w", encoding="utf-8") as f:
    json.dump(data, f, indent=2)
os.chmod(p, 0o600)
PYEOF
        echo -e "${GREEN}✅ Admin credentials updated (PBKDF2 hashed, old sessions invalidated).${NC}"
        ;;
    4)
        systemctl restart proxy-panel proxy-bot
        echo -e "${GREEN}✅ Services restarted.${NC}"
        ;;
    5)
        systemctl --no-pager status proxy-panel proxy-bot
        ;;
    6)
        if [ -x "/root/Proxy-Manager/uninstall.sh" ]; then
            bash /root/Proxy-Manager/uninstall.sh
        else
            read -p "Are you sure you want to uninstall completely? (y/N): " confirm
            if [[ "$confirm" =~ ^[Yy]$ ]]; then
                systemctl stop proxy-panel proxy-bot 2>/dev/null || true
                systemctl disable proxy-panel proxy-bot 2>/dev/null || true
                rm -f /etc/systemd/system/proxy-panel.service /etc/systemd/system/proxy-bot.service
                rm -rf /root/Proxy-Manager /usr/local/bin/manager /tmp/xray_tunnel_*.json
                systemctl daemon-reload
                echo -e "${GREEN}✅ Completely removed from server.${NC}"
            fi
        fi
        ;;
    0)
        exit 0
        ;;
    *)
        echo "Invalid choice!"
        ;;
esac

PROXY_MANAGER_EOF
chmod +x /usr/local/bin/manager

echo -e "\n${GREEN}[5/5] Configuring systemd services...${NC}"
cat << 'PROXY_MANAGER_EOF' > /etc/systemd/system/proxy-panel.service
[Unit]
Description=Proxy Manager Web Panel
After=network.target

[Service]
User=root
WorkingDirectory=/root/Proxy-Manager
ExecStart=/root/Proxy-Manager/panel_env/bin/python main.py
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
PROXY_MANAGER_EOF

cat << 'PROXY_MANAGER_EOF' > /etc/systemd/system/proxy-bot.service
[Unit]
Description=Proxy Manager Telegram Bot
After=network.target

[Service]
User=root
WorkingDirectory=/root/Proxy-Manager
ExecStart=/root/Proxy-Manager/panel_env/bin/python bot.py
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
PROXY_MANAGER_EOF

systemctl daemon-reload
systemctl enable proxy-panel proxy-bot -q
systemctl restart proxy-panel proxy-bot

SERVER_IP=$(curl -4 -s --max-time 5 ifconfig.me || hostname -I | awk '{print $1}')

echo -e "\n${CYAN}=====================================================${NC}"
echo -e "${GREEN}✅ Installation Completed Successfully!${NC}"
echo -e "🌐 Web Panel URL: http://${SERVER_IP}:${INPUT_PANEL_PORT}"
echo -e "🔑 Username: ${INPUT_ADMIN_USER}"
echo -e "💡 For CLI management, type: ${YELLOW}manager${NC}"
echo -e "${CYAN}=====================================================${NC}"

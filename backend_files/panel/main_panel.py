"""Stores control panel (vendor only). Runs beside the cloud database.

First time:  python main_panel.py --setup
Every time:  python main_panel.py
"""
import argparse
import getpass
import hashlib
import hmac
import json
import logging
import mimetypes
import secrets
import sys
import threading
import time
from contextlib import closing
from datetime import date, datetime, timedelta, timezone
from pathlib import Path
from typing import Literal, Optional

import psycopg2
from fastapi import Depends, FastAPI, HTTPException, Request, Response
from fastapi.responses import HTMLResponse, RedirectResponse
from fastapi.staticfiles import StaticFiles
from psycopg2 import extras
from pydantic import BaseModel, Field

logging.basicConfig(level=logging.INFO)
logger = logging.getLogger("panel")

HERE = Path(__file__).resolve().parent
FLUTTER_BUILD = HERE / "web"  # The build of panel_app, served at /app/.
CONFIG_PATH = HERE / "panel_config.json"
PORT = 9603
JORDAN = timezone(timedelta(hours=3))
OPEN_ENDED = 111  # The apps read this value as a subscription without an end.
HASH_ROUNDS = 600_000

SESSION_HOURS = 12
MAX_FAILURES = 5
LOCK_SECONDS = 15 * 60

OFFLINE_AFTER = timedelta(minutes=15)
LATE_AFTER = timedelta(minutes=10)

app = FastAPI(title="Magic POS control panel", docs_url=None, redoc_url=None, openapi_url=None)


# ------------------- Configuration -------------------

def load_config():
    return json.loads(CONFIG_PATH.read_text(encoding="utf-8"))


def hash_password(password, salt):
    return hashlib.pbkdf2_hmac("sha256", password.encode(), bytes.fromhex(salt), HASH_ROUNDS).hex()


def setup():
    config = load_config() if CONFIG_PATH.exists() else {}
    password = getpass.getpass("New panel password (12 characters or more): ")
    if len(password) < 12:
        sys.exit("The password is too short. Nothing was saved.")
    if getpass.getpass("Repeat it: ") != password:
        sys.exit("The two passwords are different. Nothing was saved.")
    db_password = getpass.getpass("PostgreSQL password (Enter keeps the saved one): ")
    db = {"dbname": "erp_system", "user": "postgres", "host": "localhost", "port": "5432",
          **config.get("db", {})}
    if db_password:
        db["password"] = db_password
    salt = secrets.token_hex(16)
    config.update(db=db, password_salt=salt, password_hash=hash_password(password, salt))
    CONFIG_PATH.write_text(json.dumps(config, indent=2), encoding="utf-8")
    print(f"Saved in {CONFIG_PATH}")


def connect():
    return psycopg2.connect(**load_config()["db"], connect_timeout=10)


# ------------------- Login -------------------

_sessions = {}
_failures = {}
_lock = threading.Lock()


class LoginRequest(BaseModel):
    password: str = Field(max_length=200)


def require_panel_request(request: Request):
    # Other sites cannot add this header, so they cannot act with the cookie.
    if request.headers.get("x-panel") != "1":
        raise HTTPException(status_code=403, detail="طلب غير مسموح")


def require_login(request: Request):
    require_panel_request(request)
    token = request.cookies.get("panel_session", "")
    with _lock:
        expires = _sessions.get(token)
        if expires is None or expires < time.time():
            _sessions.pop(token, None)
            raise HTTPException(status_code=401, detail="سجّل الدخول أولاً")


@app.post("/api/login", dependencies=[Depends(require_panel_request)])
def login(body: LoginRequest, request: Request, response: Response):
    address = request.client.host if request.client else ""
    now = time.time()
    with _lock:
        for key in [k for k, (_, at) in _failures.items() if now - at > LOCK_SECONDS]:
            del _failures[key]
        count = _failures.get(address, (0, 0))[0]
        if count >= MAX_FAILURES:
            raise HTTPException(status_code=429, detail="محاولات كثيرة خاطئة. جرّب بعد ربع ساعة.")
        # Counted before the check so parallel guesses cannot pass the limit.
        _failures[address] = (count + 1, now)
    config = load_config()
    if not hmac.compare_digest(hash_password(body.password, config["password_salt"]),
                               config["password_hash"]):
        logger.warning("Failed panel login from %s", address)
        raise HTTPException(status_code=401, detail="كلمة المرور غير صحيحة")
    token = secrets.token_urlsafe(32)
    with _lock:
        _failures.pop(address, None)
        for key in [k for k, expires in _sessions.items() if expires < now]:
            del _sessions[key]
        _sessions[token] = now + SESSION_HOURS * 3600
    response.set_cookie("panel_session", token, max_age=SESSION_HOURS * 3600, httponly=True,
                        samesite="strict", secure=request.url.scheme == "https")
    return {"ok": True}


@app.post("/api/logout", dependencies=[Depends(require_panel_request)])
def logout(request: Request, response: Response):
    with _lock:
        _sessions.pop(request.cookies.get("panel_session", ""), None)
    response.delete_cookie("panel_session")
    return {"ok": True}


# ------------------- Stores and sync status -------------------

BRANCHES_SQL = """
    SELECT b.id,
           coalesce(nullif(b.data->>'posAdminManagerId', ''), b.data->>'m_id') AS manager_id,
           coalesce(nullif(b.data->>'ar_name', ''), b.data->>'en_name', '') AS name,
           b.data->>'type' AS type,
           s.last_seen, s.report, s.reported_at,
           invoice.last_date AS last_invoice, today.count AS invoices_today,
           waiting.count AS waiting_download, waiting.first_id AS waiting_since
    FROM "PointOfSales" b
    LEFT JOIN panel_branch_status s ON s.branch_id = b.id
    LEFT JOIN LATERAL (
        SELECT i.data->>'date' AS last_date FROM "CashInvoices" i
        WHERE i.data->>'posId' = b.id AND i.data->>'date' IS NOT NULL
        ORDER BY i.data->>'date' DESC LIMIT 1
    ) invoice ON true
    LEFT JOIN LATERAL (
        SELECT count(*) FROM "CashInvoices" i
        WHERE i.data->>'posId' = b.id AND i.data->>'date' >= %(today)s
    ) today ON true
    LEFT JOIN LATERAL (
        SELECT count(*), min(q.id) AS first_id FROM (
            SELECT id FROM task_queue
            WHERE p_id = b.id AND m_id = s.manager_id AND id > s.download_cursor
            ORDER BY id LIMIT 5000
        ) q
    ) waiting ON true
    WHERE coalesce(b.data->>'deleted', '0') <> '1'
    ORDER BY b.id
"""


def to_ms(value):
    """Milliseconds from the several shapes the apps store, or None."""
    if isinstance(value, datetime):
        return int(value.timestamp() * 1000)
    try:
        return int(float(value)) or None
    except (TypeError, ValueError, OverflowError):
        return None


def branch_status(row, now):
    """The branch's state and, for a problem, the details worth showing."""
    seen, reported = row["last_seen"], row["reported_at"]
    report = row["report"] or {}
    # A device that went back to an older version keeps polling without reporting.
    if reported and seen and seen - reported > OFFLINE_AFTER:
        report = {}
    problems = [{"at": to_ms(stall.get("id")), "text": stall.get("reason", "")}
                for stall in report.get("stalls") or []]
    if report.get("stopped_since"):
        problems.insert(0, {"at": to_ms(report["stopped_since"]),
                            "text": report.get("stopped_reason") or "المزامنة متوقفة"})
    waiting_since = to_ms(row["waiting_since"])
    if problems:
        state = "problem"
    elif seen is None:
        state = "unknown"
    elif now - seen > OFFLINE_AFTER:
        state = "offline"
    elif waiting_since and now.timestamp() * 1000 - waiting_since > LATE_AFTER.total_seconds() * 1000:
        state = "late"
    else:
        state = "ok"
    return state, problems, report


def subscription_state(active, valid_to, now_ms):
    if not active:
        return "suspended"
    if valid_to is not None and valid_to != OPEN_ENDED and valid_to < now_ms:
        return "expired"
    return "active"


@app.get("/api/stores", dependencies=[Depends(require_login)])
def stores():
    now = datetime.now(timezone.utc)
    now_ms = to_ms(now)
    today = datetime.now(JORDAN).replace(hour=0, minute=0, second=0, microsecond=0)
    with closing(connect()) as conn, conn, conn.cursor(cursor_factory=extras.RealDictCursor) as cur:
        cur.execute("SET LOCAL statement_timeout = '30s'")
        cur.execute("""
            SELECT id, data->>'name' AS name, data->>'phone' AS phone, data->>'email' AS email,
                   data->>'active' AS active, data->>'validToDate' AS valid_to,
                   data->>'subscriptionUpdatedAt' AS updated_at, data->>'registerDate' AS created
            FROM "Users" WHERE coalesce(data->>'deleted', '0') <> '1'
        """)
        managers = cur.fetchall()
        cur.execute(BRANCHES_SQL, {"today": str(to_ms(today))})
        rows = cur.fetchall()

    branches = {}
    for row in rows:
        state, problems, report = branch_status(row, now)
        device = None
        if "valid_to" in report:
            device = {"state": subscription_state(report.get("active") is not False,
                                                  to_ms(report["valid_to"]), now_ms),
                      "valid_to": to_ms(report["valid_to"]),
                      "applied_at": to_ms(report.get("subscription_updated_at"))}
        branches.setdefault(row["manager_id"], []).append({
            "id": row["id"], "name": row["name"], "type": row["type"],
            "state": state, "problems": problems,
            "waiting_upload": report.get("waiting") or 0,
            "waiting_download": row["waiting_download"],
            "last_seen": to_ms(row["last_seen"]),
            "last_invoice": to_ms(row["last_invoice"]),
            "invoices_today": row["invoices_today"],
            "device": device,
        })

    result = []
    for manager in managers:
        valid_to = to_ms(manager["valid_to"])
        result.append({
            "id": manager["id"], "name": manager["name"] or "", "phone": manager["phone"] or "",
            "email": manager["email"] or "", "created": to_ms(manager["created"]),
            "valid_to": valid_to,
            "subscription": subscription_state(manager["active"] != "false", valid_to, now_ms),
            # Until the panel sets it, the store's own copy decides, not this one.
            "set_at": to_ms(manager["updated_at"]),
            "branches": branches.get(manager["id"], []),
        })
    result.sort(key=lambda store: store["name"])
    return {"now": now_ms, "stores": result}


@app.get("/api/actions", dependencies=[Depends(require_login)])
def actions():
    with closing(connect()) as conn, conn, conn.cursor(cursor_factory=extras.RealDictCursor) as cur:
        cur.execute("""
            SELECT a.created_at, a.action, a.details, u.data->>'name' AS store
            FROM panel_actions a LEFT JOIN "Users" u ON u.id = a.manager_id
            ORDER BY a.id DESC LIMIT 100
        """)
        return [{**row, "created_at": to_ms(row["created_at"])} for row in cur.fetchall()]


# ------------------- Store details and repairs -------------------

BRANCH_OWNER = """coalesce(nullif(b.data->>'posAdminManagerId', ''), b.data->>'m_id')"""


def branch_checks(cur, manager_id, branch_id, employees):
    """Known faults the panel can repair, with the wording shown for each."""
    found = []
    cur.execute('SELECT data FROM "POS_settings" WHERE id = %s', (branch_id,))
    row = cur.fetchone()
    if row is None:
        found.append({"repair": "settings", "text": "إعدادات الفرع وعدّاداته مش موجودة على الكلاود"})
    else:
        last = last_bill_no(cur, branch_id)
        count = to_ms(row["data"].get("invoiceCount")) or 0
        if last and count <= last:
            found.append({"repair": "invoice_counter",
                          "text": f"عدّاد الفواتير {count} وآخر فاتورة رقمها {last}، فممكن يتكرر رقم فاتورة"})
    missing = [employee["name"] or employee["username"] for employee in employees
               if employee["branch_id"] == branch_id and not employee["has_permissions"]]
    if missing:
        found.append({"repair": "permissions",
                      "text": "موظفين بدون صلاحيات وما بيقدروا يدخلوا: " + "، ".join(missing)})
    return found


def last_bill_no(cur, branch_id):
    cur.execute("""
        SELECT max((data->>'billNo')::numeric)::bigint AS last FROM "CashInvoices"
        WHERE data->>'posId' = %s AND data->>'billNo' ~ '^[0-9]{1,15}$'
    """, (branch_id,))
    return cur.fetchone()["last"]


EMPLOYEES_SQL = """
    SELECT e.id, e.data->>'name' AS name, e.data->>'username' AS username, e.data->>'mobile' AS mobile,
           e.data->>'pointOfSaleId' AS branch_id, p.id IS NOT NULL AS has_permissions,
           coalesce(p.data->>'admin', 'false') = 'true' AS admin
    FROM "PosEmps" e LEFT JOIN "UsersPermissions" p ON p.id = e.id
    WHERE e.data->>'posManagerId' = %s ORDER BY e.data->>'name'
"""


@app.get("/api/stores/{manager_id}", dependencies=[Depends(require_login)])
def store_details(manager_id: str):
    today = datetime.now(JORDAN).replace(hour=0, minute=0, second=0, microsecond=0)
    week = [today - timedelta(days=days) for days in range(6, -1, -1)]
    with closing(connect()) as conn, conn, conn.cursor(cursor_factory=extras.RealDictCursor) as cur:
        cur.execute("SET LOCAL statement_timeout = '30s'")
        cur.execute(EMPLOYEES_SQL, (manager_id,))
        employees = cur.fetchall()
        cur.execute(f"""
            SELECT b.id, b.data->>'ar_name' AS name, b.data->>'phone' AS phone, b.data->>'type' AS type
            FROM "PointOfSales" b WHERE {BRANCH_OWNER} = %s AND coalesce(b.data->>'deleted', '0') <> '1'
            ORDER BY b.id
        """, (manager_id,))
        branches = cur.fetchall()
        for branch in branches:
            cur.execute("""
                SELECT data->>'billNo' AS bill_no, data->>'date' AS at, data->>'userName' AS employee,
                       data->>'paymentAmount' AS amount, data->>'type' AS type
                FROM "CashInvoices" WHERE data->>'posId' = %s AND data->>'date' IS NOT NULL
                ORDER BY data->>'date' DESC LIMIT 10
            """, (branch["id"],))
            branch["invoices"] = [{**row, "at": to_ms(row["at"])} for row in cur.fetchall()]
            cur.execute("""
                SELECT to_char(to_timestamp((data->>'date')::numeric / 1000) AT TIME ZONE 'Asia/Amman',
                               'YYYY-MM-DD') AS day, count(*) AS count
                FROM "CashInvoices" WHERE data->>'posId' = %s AND data->>'date' >= %s
                  AND data->>'date' ~ '^[0-9]{13}$' GROUP BY 1
            """, (branch["id"], str(to_ms(week[0]))))
            counts = {row["day"]: row["count"] for row in cur.fetchall()}
            branch["days"] = [{"day": day.strftime("%Y-%m-%d"),
                               "count": counts.get(day.strftime("%Y-%m-%d"), 0)} for day in week]
            cur.execute("""
                SELECT data->>'userName' AS employee, data->>'dateStart' AS since FROM "Sessions"
                WHERE data->>'posId' = %s AND data->>'active' = 'true'
                  AND coalesce(data->>'dateEnd', '0') = '0' ORDER BY data->>'dateStart' DESC LIMIT 20
            """, (branch["id"],))
            branch["sessions"] = [{**row, "since": to_ms(row["since"])} for row in cur.fetchall()]
            branch["checks"] = branch_checks(cur, manager_id, branch["id"], employees)
    return {"branches": branches, "employees": employees}


def owned_branch(cur, manager_id, branch_id):
    cur.execute(f'SELECT data FROM "PointOfSales" b WHERE id = %s AND {BRANCH_OWNER} = %s FOR UPDATE',
                (branch_id, manager_id))
    row = cur.fetchone()
    if row is None:
        raise HTTPException(status_code=404, detail="الفرع غير موجود")
    return row["data"]


def send_to_branch(cur, manager_id, branch_id, collection, document_id, data, before=None):
    """Queues a cloud document so the branch's main device downloads it."""
    cur.execute("""
        INSERT INTO task_queue (id, actiontype, collection, doc_id, data, old_data, createdat,
                                issynced, m_id, p_id)
        VALUES (warehouse_next_queue_id((extract(epoch FROM clock_timestamp()) * 1000)::bigint),
                'update', %s, %s, %s, %s, now(), false, %s, %s)
    """, (collection, document_id, extras.Json(data),
          extras.Json(before) if before is not None else None, manager_id, branch_id))


def save(cur, table, document_id, data):
    cur.execute(f"""INSERT INTO "{table}" (id, data) VALUES (%s, %s)
                    ON CONFLICT (id) DO UPDATE SET data = EXCLUDED.data, updated_at = CURRENT_TIMESTAMP""",
                (document_id, extras.Json(data)))


class BranchEdit(BaseModel):
    name: str = Field(min_length=1, max_length=120)
    phone: str = Field(default="", max_length=40)
    type: Literal["1", "2", "apparel"]


@app.post("/api/stores/{manager_id}/branches/{branch_id}", dependencies=[Depends(require_login)])
def edit_branch(manager_id: str, branch_id: str, body: BranchEdit):
    if not body.name.strip():
        raise HTTPException(status_code=422, detail="اكتب اسم الفرع")
    with closing(connect()) as conn, conn, conn.cursor(cursor_factory=extras.RealDictCursor) as cur:
        before = owned_branch(cur, manager_id, branch_id)
        change = {"ar_name": body.name.strip(), "phone": body.phone.strip(), "type": body.type}
        save(cur, "PointOfSales", branch_id, {**before, **change})
        # The device replaces the whole record, so it needs all of it.
        send_to_branch(cur, manager_id, branch_id, "PointOfSales", branch_id, {**before, **change}, before)
        log_action(cur, "branch", manager_id, {"branch": change["ar_name"]})
    return {"ok": True}


class NewPassword(BaseModel):
    password: str = Field(min_length=6, max_length=60)


@app.post("/api/stores/{manager_id}/employees/{employee_id}/password", dependencies=[Depends(require_login)])
def set_password(manager_id: str, employee_id: str, body: NewPassword):
    with closing(connect()) as conn, conn, conn.cursor(cursor_factory=extras.RealDictCursor) as cur:
        cur.execute("""SELECT data FROM "PosEmps" WHERE id = %s AND data->>'posManagerId' = %s FOR UPDATE""",
                    (employee_id, manager_id))
        row = cur.fetchone()
        if row is None:
            raise HTTPException(status_code=404, detail="الموظف غير موجود")
        employee = row["data"]
        save(cur, "PosEmps", employee_id, {**employee, "password": body.password})
        send_to_branch(cur, manager_id, employee.get("pointOfSaleId"), "PosEmps", employee_id,
                       {"id": employee_id, "password": body.password})
        log_action(cur, "password", manager_id, {"employee": employee.get("name", "")})
    return {"ok": True}


# A device's own login and cash state must survive a resend.
DEVICE_EMPLOYEE_FIELDS = {"sessionId", "laseLoginDate"}


class Repair(BaseModel):
    repair: Literal["settings", "invoice_counter", "permissions", "resend"]


@app.post("/api/stores/{manager_id}/branches/{branch_id}/repair", dependencies=[Depends(require_login)])
def repair_branch(manager_id: str, branch_id: str, body: Repair):
    with closing(connect()) as conn, conn, conn.cursor(cursor_factory=extras.RealDictCursor) as cur:
        cur.execute("SET LOCAL statement_timeout = '30s'")
        branch = owned_branch(cur, manager_id, branch_id)
        if body.repair == "settings":
            cur.execute("SELECT magic_repair_branch_settings(%s, %s)", (branch_id, manager_id))
        cur.execute('SELECT data FROM "POS_settings" WHERE id = %s FOR UPDATE', (branch_id,))
        row = cur.fetchone()
        settings = row["data"] if row else None
        cur.execute(EMPLOYEES_SQL, (manager_id,))
        employees = [employee for employee in cur.fetchall() if employee["branch_id"] == branch_id]

        if body.repair == "invoice_counter" and settings:
            last = last_bill_no(cur, branch_id) or 0
            if (to_ms(settings.get("invoiceCount")) or 0) <= last:
                fixed = {**settings, "invoiceCount": last + 1}
                save(cur, "POS_settings", branch_id, fixed)
                send_to_branch(cur, manager_id, branch_id, "POS_settings", branch_id, fixed, settings)
        elif body.repair == "permissions":
            for employee in employees:
                if not employee["has_permissions"]:
                    data = {"id": employee["id"], "m_id": manager_id, "p_id": branch_id,
                            "isSync": False, "expensePermissions": {}, "cashierTap": True}
                    save(cur, "UsersPermissions", employee["id"], data)
                    send_to_branch(cur, manager_id, branch_id, "UsersPermissions", employee["id"], data)
        elif body.repair in ("settings", "resend"):
            if settings:
                send_to_branch(cur, manager_id, branch_id, "POS_settings", branch_id, settings)
            if body.repair == "resend":
                send_to_branch(cur, manager_id, branch_id, "PointOfSales", branch_id, branch)
                for employee in employees:
                    for table in ("PosEmps", "UsersPermissions"):
                        cur.execute(f'SELECT data FROM "{table}" WHERE id = %s', (employee["id"],))
                        found = cur.fetchone()
                        if found:
                            data = {key: value for key, value in found["data"].items()
                                    if table != "PosEmps" or key not in DEVICE_EMPLOYEE_FIELDS}
                            send_to_branch(cur, manager_id, branch_id, table, employee["id"], data)
        log_action(cur, "repair", manager_id,
                   {"repair": body.repair, "branch": branch.get("ar_name", "")})
    return {"ok": True}


# ------------------- Control -------------------

class Subscription(BaseModel):
    active: bool = True
    valid_to: Optional[date] = None  # None is open-ended.


def valid_to_ms(value):
    if value is None:
        return OPEN_ENDED
    end = datetime(value.year, value.month, value.day, 23, 59, 59, tzinfo=JORDAN)
    if end < datetime.now(timezone.utc):
        raise HTTPException(status_code=422, detail="تاريخ انتهاء الاشتراك صار بالماضي")
    return to_ms(end)


def log_action(cur, action, manager_id, details):
    cur.execute("INSERT INTO panel_actions (action, manager_id, details) VALUES (%s, %s, %s)",
                (action, manager_id, extras.Json(details)))


@app.post("/api/stores/{manager_id}/subscription", dependencies=[Depends(require_login)])
def set_subscription(manager_id: str, body: Subscription):
    with closing(connect()) as conn, conn, conn.cursor() as cur:
        cur.execute('SELECT data FROM "Users" WHERE id = %s FOR UPDATE', (manager_id,))
        row = cur.fetchone()
        if row is None:
            raise HTTPException(status_code=404, detail="المتجر غير موجود")
        before = row[0]
        # A suspended store may keep an end date that has already passed.
        valid_to = (to_ms(before.get("validToDate")) or OPEN_ENDED
                    if not body.active and body.valid_to is None else valid_to_ms(body.valid_to))
        # Devices apply a value only when it is newer than the one they hold.
        updated_at = max(int(time.time() * 1000), (to_ms(before.get("subscriptionUpdatedAt")) or 0) + 1)
        change = {"active": body.active, "validToDate": valid_to, "subscriptionUpdatedAt": updated_at}
        cur.execute('UPDATE "Users" SET data = data || %s, updated_at = CURRENT_TIMESTAMP WHERE id = %s',
                    (extras.Json(change), manager_id))
        log_action(cur, "subscription", manager_id, {
            "active": body.active, "valid_to": valid_to,
            "before": {"active": before.get("active"), "valid_to": before.get("validToDate")}})
    return {"ok": True}


# The permissions the activation screen gives the first employee (setAllTrue).
FIRST_EMPLOYEE_PERMISSIONS = """
    cashierTap salesTap stocksTap expensesTap purchasesTap customersTap incomeOutgoingTap count items
    addMainItems addSubItems updateItems updateItemsPrice cashTools addPayment halls cashBox delivery
    talabat careem pendingInvoices pendingTakeAwayInvoices tawasiInvoices addExpenses resetCount
    invoices canceledInvoices currentSessionsItemsReport requestAdvance disburseAdvance
    showAttendanceQr cashDrawer settings hr deliveryDrivers reciveMoney coverNote itemsStock returnInv
    returnWithoutInvoice editItemPrice addDiscount showDiscount showSessionInfo editUnpaidOrders
    cancelUnpaidOrders closeOwnCashSession closeEmployeeCashSessions previewCashCloseReport
    printCashCloseReport updateCashInvoice payOrder printBill bookTable moveTable mergeTable
    cancelOrder updateOrder viewTable viewTableHistory viewTableDeletedItems addTableDiscount
    editCustomer deleteCustomer editSupplier deleteSupplier deletePurchaseInvoices
""".split()


class NewStore(BaseModel):
    name: str = Field(min_length=1, max_length=120)
    branch: str = Field(min_length=1, max_length=120)
    type: Literal["1", "2", "apparel"]
    phone: str = Field(default="", max_length=40)
    email: str = Field(default="", max_length=120)
    username: str = Field(min_length=1, max_length=60)
    password: str = Field(min_length=6, max_length=60)
    admin: bool = False
    valid_to: Optional[date] = None


@app.post("/api/stores", dependencies=[Depends(require_login)])
def create_store(body: NewStore):
    name, branch, username = body.name.strip(), body.branch.strip(), body.username.strip()
    email = body.email.strip()
    if not name or not branch or not username:
        raise HTTPException(status_code=422, detail="عبّي اسم المتجر والفرع والمستخدم")
    valid_to = valid_to_ms(body.valid_to)
    with closing(connect()) as conn, conn, conn.cursor() as cur:
        cur.execute("SELECT pg_advisory_xact_lock(hashtextextended('magic.panel.create.store', 0))")
        if email:
            cur.execute("""SELECT 1 FROM "Users" WHERE lower(data->>'email') = lower(%s) OR id = %s""",
                        (email, email))
            if cur.fetchone():
                raise HTTPException(status_code=409, detail="المعرّف أو الإيميل مستخدم لمتجر ثاني")
        now = int(time.time() * 1000)
        while True:
            manager_id, branch_id, employee_id = str(now), str(now + 1), str(now + 2)
            ids = [manager_id, branch_id, employee_id]
            cur.execute("""
                SELECT 1 FROM "Users" WHERE id = ANY(%(ids)s)
                UNION ALL SELECT 1 FROM "PointOfSales" WHERE id = ANY(%(ids)s)
                UNION ALL SELECT 1 FROM "PosEmps" WHERE id = ANY(%(ids)s) LIMIT 1
            """, {"ids": ids})
            if cur.fetchone() is None:
                break
            now += 3
        scope = {"m_id": manager_id, "p_id": branch_id}
        documents = [
            ("Users", manager_id, {
                "active": True, "agentId": "", "deleted": "0", "email": email or manager_id,
                "id": manager_id, "image": "", "name": name, "password": "",
                "phone": body.phone.strip(), "registerDate": manager_id, "token": "", "type": "2",
                "uid": "", "validToDate": valid_to, "subscriptionUpdatedAt": now, "isSync": False}),
            ("PointOfSales", branch_id, {
                **scope, "ar_name": branch, "en_name": "", "id": branch_id, "image": "",
                "phone": body.phone.strip(), "posAdminManagerId": manager_id, "agentId": manager_id,
                "type": body.type, "viewType": "1", "createdDate": now + 1, "active": True,
                "invFooter": "اهلا وسهلا", "alwaysOpen": False, "mainScreenAlarms": False,
                "openTime": "23:59", "closeTime": "00:01", "offlineMode": False,
                "percentTableService": False, "lat": 0, "lng": 0, "tableServiceAmount": 0,
                "deleted": "0", "isSync": False}),
            ("PosEmps", employee_id, {
                **scope, "name": username, "mobile": body.phone.strip(), "id": employee_id,
                "sessionId": "", "image": "", "username": username, "password": body.password,
                "hallPassword": "", "registerDate": now + 2, "laseLoginDate": 0,
                "posManagerId": manager_id, "pointOfSaleId": branch_id, "isSync": False,
                "updatedAt": ""}),
            ("UsersPermissions", employee_id, {
                **scope, "id": employee_id, "isSync": False, "captainOrder": False,
                "admin": body.admin, "expensePermissions": {},
                **{permission: True for permission in FIRST_EMPLOYEE_PERMISSIONS}}),
        ]
        for table, document_id, data in documents:
            cur.execute(f'INSERT INTO "{table}" (id, data) VALUES (%s, %s)',
                        (document_id, extras.Json(data)))
        # Fills the branch counters; the database also does this when a branch is added.
        cur.execute("SELECT magic_repair_branch_settings(%s, %s)", (branch_id, manager_id))
        log_action(cur, "create", manager_id,
                   {"name": name, "branch": branch, "type": body.type, "valid_to": valid_to})
    return {"id": manager_id, "login": email or manager_id, "username": username}


# ------------------- Page -------------------

@app.middleware("http")
async def security_headers(request: Request, call_next):
    response = await call_next(request)
    response.headers["Cache-Control"] = "no-store"
    response.headers["X-Content-Type-Options"] = "nosniff"
    response.headers["Referrer-Policy"] = "no-referrer"
    return response


@app.get("/", response_class=HTMLResponse)
def page():
    nonce = secrets.token_urlsafe(16)
    html = (HERE / "index.html").read_text(encoding="utf-8")
    if "__NONCE__" not in html:
        # The Flutter build was unpacked over this page's file.
        return HTMLResponse('<!DOCTYPE html><html lang="ar" dir="rtl"><meta charset="utf-8">'
                            '<p>ملف index.html اللي جنب main_panel.py مش ملف اللوحة. '
                            'انسخ ملف اللوحة مكانه.</p></html>', status_code=503)
    html = html.replace("__NONCE__", nonce)
    return HTMLResponse(html, headers={"Content-Security-Policy":
        f"default-src 'none'; connect-src 'self'; style-src 'nonce-{nonce}'; "
        f"script-src 'nonce-{nonce}'; frame-ancestors 'none'; base-uri 'none'; form-action 'none'"})


# Windows may register .js as plain text, which browsers refuse to run.
mimetypes.add_type("text/javascript", ".js")
mimetypes.add_type("application/wasm", ".wasm")


class FlutterFiles(StaticFiles):
    async def get_response(self, path, scope):
        response = await super().get_response(path, scope)
        response.headers["Content-Security-Policy"] = (
            "default-src 'self'; script-src 'self' 'wasm-unsafe-eval'; style-src 'self' 'unsafe-inline'; "
            "img-src 'self' data: blob:; worker-src 'self' blob:; object-src 'none'; "
            "frame-ancestors 'none'; base-uri 'self'; form-action 'none'")
        return response


if (FLUTTER_BUILD / "main.dart.js").is_file():
    @app.get("/app")
    def flutter_app():
        return RedirectResponse("/app/")

    app.mount("/app", FlutterFiles(directory=FLUTTER_BUILD, html=True))
else:
    # The project's own web folder has no compiled files and would open a blank page.
    @app.get("/app")
    @app.get("/app/")
    def flutter_missing():
        return HTMLResponse('<!DOCTYPE html><html lang="ar" dir="rtl"><meta charset="utf-8">'
                            '<p>نسخة Flutter المبنية مش موجودة. فك panel-web.zip جنب main_panel.py '
                            'بحيث يكون الملف web/main.dart.js موجود، وأعد تشغيل اللوحة.</p></html>',
                            status_code=503)


@app.exception_handler(psycopg2.errors.UndefinedTable)
@app.exception_handler(psycopg2.errors.UndefinedFunction)
def missing_sql(_request, error):
    logger.error("Database is missing an update: %s", error)
    return Response(json.dumps({"detail": "شغّل ملف panel_update.sql على قاعدة بيانات الكلاود أولاً"}),
                    status_code=503, media_type="application/json")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--setup", action="store_true", help="choose the panel password")
    if parser.parse_args().setup:
        setup()
        sys.exit()
    if not CONFIG_PATH.exists():
        sys.exit("Run this first: python main_panel.py --setup")
    import uvicorn

    settings = load_config()
    uvicorn.run(app, host=settings.get("host", "0.0.0.0"), port=settings.get("port", PORT),
                ssl_certfile=settings.get("ssl_certfile"), ssl_keyfile=settings.get("ssl_keyfile"))

import asyncio
import json
import logging
import base64
import io
import uuid
from datetime import datetime, timedelta
from typing import Any, Dict, List, Union, Optional
import re

from fastapi import BackgroundTasks, FastAPI, HTTPException, WebSocket, WebSocketDisconnect, Depends, Query
from fastapi.middleware.cors import CORSMiddleware
from pydantic import BaseModel
import psycopg2
from psycopg2 import sql, extras
from psycopg2.extras import Json
from pydantic import BaseModel, Field
from typing import List, Optional, Any

from jose import jwt, JWTError
from fastapi.security import HTTPBearer, HTTPAuthorizationCredentials


logging.basicConfig(level=logging.INFO)
logger = logging.getLogger(__name__)

app = FastAPI(title="HiveFire PostgreSQL Backend")

@app.middleware("http")
async def ensure_utf8(request, call_next):
    response = await call_next(request)
    content_type = response.headers.get("Content-Type", "")
    if "application/json" in content_type:
        response.headers["Content-Type"] = "application/json; charset=utf-8"
    return response

# CORS middleware
app.add_middleware(
    CORSMiddleware,
    allow_origins=["*"],
    allow_credentials=True,
    allow_methods=["*"],
    allow_headers=["*"],
)

DB_CONFIG = {
    "dbname": "erp_system",
    "user": "postgres",
    "password": "maz",
    "host": "localhost",
    "port": "5432"
}

# ==================== JWT CONFIG ====================
SECRET_KEY = "8f3a2b9c1d4e5f6a7b8c9d0e1f2a3b4c5d6e7f8a9b0c1d2e3f4a5b6c7d8e9f0a"
# ===== REFRESH TOKEN ===== مفتاح منفصل للـ refresh
REFRESH_SECRET_KEY = "a1b2c3d4e5f6a7b8c9d0e1f2a3b4c5d6e7f8a9b0c1d2e3f4a5b6c7d8e9f0a1b2"
ALGORITHM = "HS256"
# ===== REFRESH TOKEN ===== access صار قصير + refresh طويل
ACCESS_TOKEN_EXPIRE_MINUTES = 30
REFRESH_TOKEN_EXPIRE_DAYS = 30
# ====================================================

websocket_connections: Dict[str, List[WebSocket]] = {}

class JSONEncoder(json.JSONEncoder):
    def default(self, obj):
        if isinstance(obj, datetime):
            return obj.isoformat()
        return super().default(obj)

def get_connection():
    conn = psycopg2.connect(**DB_CONFIG)
    conn.autocommit = True
    return conn

def ensure_table(cursor, table_name: str):
    """إنشاء الجدول تلقائياً إذا لم يكن موجوداً"""
    create_query = sql.SQL("""
        CREATE TABLE IF NOT EXISTS {} (
            id TEXT PRIMARY KEY,
            data JSONB,
            updated_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP
        )
    """).format(sql.Identifier(table_name))
    cursor.execute(create_query)

# ==================== AUTH HELPERS ====================
security = HTTPBearer(auto_error=False)

# ===== REFRESH TOKEN ===== دوال التوكنات
def create_access_token(payload: dict) -> str:
    to_encode = payload.copy()
    expire = datetime.utcnow() + timedelta(minutes=ACCESS_TOKEN_EXPIRE_MINUTES)
    to_encode.update({
        "exp": expire,
        "iat": datetime.utcnow(),
        "type": "access",
    })
    return jwt.encode(to_encode, SECRET_KEY, algorithm=ALGORITHM)


def create_refresh_token(payload: dict) -> str:
    to_encode = payload.copy()
    expire = datetime.utcnow() + timedelta(days=REFRESH_TOKEN_EXPIRE_DAYS)
    to_encode.update({
        "exp": expire,
        "iat": datetime.utcnow(),
        "type": "refresh",
        "jti": str(uuid.uuid4()),   # معرّف فريد للتوكن
    })
    return jwt.encode(to_encode, REFRESH_SECRET_KEY, algorithm=ALGORITHM)


def decode_token(token: str, token_type: str = "access") -> Optional[dict]:
    """token_type: 'access' أو 'refresh'"""
    secret = REFRESH_SECRET_KEY if token_type == "refresh" else SECRET_KEY
    try:
        payload = jwt.decode(token, secret, algorithms=[ALGORITHM])
        # تأكد أن النوع مطابق
        if payload.get("type") != token_type:
            return None
        return payload
    except JWTError:
        return None


def authenticate_user(username: str, password: str, pos_manager_id: str) -> Optional[dict]:
    try:
        with get_connection() as conn:
            with conn.cursor(cursor_factory=extras.RealDictCursor) as cur:
                cur.execute("""
                    SELECT data FROM "PosEmps"
                    WHERE data->>'username' = %s
                    AND data->>'posManagerId' = %s
                    LIMIT 1
                """, (username,pos_manager_id))
                row = cur.fetchone()
                if not row:
                    return None
                user = row["data"]
                if user.get("password") != password:
                    return None
                return user
    except Exception as e:
        logger.error(f"authenticate_user error: {e}")
        return None

async def get_current_user(
    credentials: HTTPAuthorizationCredentials = Depends(security)
) -> dict:
    if credentials is None or not credentials.credentials:
        raise HTTPException(status_code=401, detail="Missing token")
    # ===== REFRESH TOKEN ===== حدد النوع access
    payload = decode_token(credentials.credentials, token_type="access")
    if not payload:
        raise HTTPException(status_code=401, detail="Invalid or expired token")
    return payload

# ==================== AUTH MODELS ====================
class LoginRequest(BaseModel):
    username: str
    password: str
    pos_manager_id: str

# ===== REFRESH TOKEN ===== أضفنا refresh_token و expires_in
class TokenResponse(BaseModel):
    access_token: str
    refresh_token: str
    token_type: str = "bearer"
    expires_in: int
    user: dict

class RefreshRequest(BaseModel):
    refresh_token: str

class RefreshResponse(BaseModel):
    access_token: str
    token_type: str = "bearer"
    expires_in: int
# ====================================================

# ------------------- Endpoints -------------------

@app.post("/api/auth/login", response_model=TokenResponse)
async def login(request: LoginRequest):
    user = authenticate_user(request.username, request.password, request.pos_manager_id)
    if not user:
        raise HTTPException(status_code=401, detail="Invalid username or password")

    # ===== REFRESH TOKEN ===== payload موحد للتوكينين
    token_payload = {
        "sub": str(user.get("id", "")),
        "username": user.get("username", ""),
        "p_id": user.get("p_id", ""),
        "m_id": user.get("m_id", ""),
        "name": user.get("name", ""),
    }

    access_token = create_access_token(token_payload)
    refresh_token = create_refresh_token(token_payload)

    safe_user = {k: v for k, v in user.items() if k != "password"}

    return {
        "access_token": access_token,
        "refresh_token": refresh_token,
        "token_type": "bearer",
        "expires_in": ACCESS_TOKEN_EXPIRE_MINUTES * 60,
        "user": safe_user,
    }

# ===== REFRESH TOKEN ===== endpoint التجديد
@app.post("/api/auth/refresh", response_model=RefreshResponse)
async def refresh_token_endpoint(request: RefreshRequest):
    payload = decode_token(request.refresh_token, token_type="refresh")
    if not payload:
        raise HTTPException(status_code=401, detail="Invalid or expired refresh token")

    # ابني payload نظيف (بدون exp/iat/type/jti)
    new_payload = {
        "sub": payload.get("sub", ""),
        "username": payload.get("username", ""),
        "p_id": payload.get("p_id", ""),
        "m_id": payload.get("m_id", ""),
        "name": payload.get("name", ""),
    }

    new_access = create_access_token(new_payload)

    return {
        "access_token": new_access,
        "token_type": "bearer",
        "expires_in": ACCESS_TOKEN_EXPIRE_MINUTES * 60,
    }
# ====================================================

@app.post("/{collection_path}/openBox")
async def open_box(collection_path: str, data: dict = None, _user: dict = Depends(get_current_user)):
    try:
        with get_connection() as conn:
            with conn.cursor() as cur:
                ensure_table(cur, collection_path)
        return {"status": "success", "message": f"Table {collection_path} is ready"}
    except Exception as e:
        logger.error(f"Error opening table {collection_path}: {e}")
        raise HTTPException(status_code=500, detail=str(e))

@app.post("/{collection_path}/set")
async def set_document(collection_path: str, payload: dict, _user: dict = Depends(get_current_user)):
    try:
        doc_id = str(payload.get("id"))
        doc_data = payload.get("data", {})
        merge = payload.get("merge", False)
        from_sync = payload.get("from_sync", False)
        with closing(get_connection()) as conn:
            conn.autocommit = False
            with conn, conn.cursor() as cur:
                ensure_table(cur, collection_path)
                
                if merge:
                    cur.execute(
                        sql.SQL("SELECT data FROM {} WHERE id = %s FOR UPDATE").format(sql.Identifier(collection_path)),
                        (doc_id,)
                    )
                    existing = cur.fetchone()
                    
                    if existing and existing[0]:
                        existing_data = existing[0]
                        merged_data = {**existing_data, **doc_data}
                        query = sql.SQL("""
                            UPDATE {} SET data = %s, updated_at = CURRENT_TIMESTAMP 
                            WHERE id = %s
                        """).format(sql.Identifier(collection_path))
                        cur.execute(query, (Json(merged_data), doc_id))
                    else:
                        query = sql.SQL("""
                            INSERT INTO {} (id, data) VALUES (%s, %s)
                        """).format(sql.Identifier(collection_path))
                        cur.execute(query, (doc_id, Json(doc_data)))
                else:
                    query = sql.SQL("""
                        INSERT INTO {} (id, data) VALUES (%s, %s)
                        ON CONFLICT (id) DO UPDATE SET data = EXCLUDED.data, updated_at = CURRENT_TIMESTAMP
                    """).format(sql.Identifier(collection_path))
                    cur.execute(query, (doc_id, Json(doc_data)))
        
                if not from_sync:
                    add_to_queue(conn, collection_path, doc_id, "set",
                                 merged_data if merge and existing and existing[0] else doc_data)
        await notify_websockets(collection_path, "update", {"docId": doc_id, "type": "set", "data": doc_data})
        return {"status": "success", "id": doc_id}
    except Exception as e:
        raise HTTPException(status_code=500, detail=str(e))

@app.post("/{collection_path}/update")
async def update_document(collection_path: str, payload: dict, _user: dict = Depends(get_current_user)):
    try:
        doc_id = str(payload.get("id"))
        update_data = payload.get("data", {})
        from_sync = payload.get("from_sync", False)
        with closing(get_connection()) as conn:
            conn.autocommit = False
            with conn, conn.cursor() as cur:
                ensure_table(cur, collection_path)
                
                cur.execute(
                    sql.SQL("SELECT data FROM {} WHERE id = %s FOR UPDATE").format(sql.Identifier(collection_path)),
                    (doc_id,)
                )
                existing = cur.fetchone()
                
                if existing and existing[0]:
                    existing_data = existing[0]
                else:
                    existing_data = {}
                
                if not from_sync and collection_path == "StockVouchers":
                    kind = existing_data.get("voucherType")
                    if (kind == "5" and (
                        existing_data.get("approved") is True
                        or existing_data.get("transferMovementStarted") is True
                        or update_data.get("approved") is True
                        or update_data.get("transferMovementStarted") is True
                    )) or (kind != "5" and existing_data.get("transferId")):
                        raise HTTPException(status_code=409, detail="سند التحويل غير متاح للتعديل.")
                old_data_copy = existing_data.copy() if existing_data else {}
                result_data = existing_data.copy()
                
                for key, value in update_data.items():
                    if isinstance(value, dict) and 'type' in value and 'value' in value:
                        field_type = value.get('type')
                        field_value = value.get('value')
                        
                        if field_type == 'increment':
                            current_val = existing_data.get(key, 0)
                            try:
                                result_data[key] = float(current_val) + float(field_value)
                            except:
                                result_data[key] = 0
                        elif field_type == 'arrayUnion':
                            current_array = existing_data.get(key, [])
                            if not isinstance(current_array, list):
                                current_array = []
                            if isinstance(field_value, list):
                                for item in field_value:
                                    if item not in current_array:
                                        current_array.append(item)
                            elif field_value not in current_array:
                                current_array.append(field_value)
                            result_data[key] = current_array
                        elif field_type == 'arrayRemove':
                            current_array = existing_data.get(key, [])
                            if not isinstance(current_array, list):
                                current_array = []
                            if isinstance(field_value, list):
                                result_data[key] = [item for item in current_array if item not in field_value]
                            else:
                                result_data[key] = [item for item in current_array if item != field_value]
                        elif field_type == 'delete':
                            result_data.pop(key, None)
                        elif field_type == 'serverTimestamp':
                            result_data[key] = datetime.now().isoformat()
                    else:
                        result_data[key] = value
                
                query = sql.SQL("""
                    INSERT INTO {} (id, data) VALUES (%s, %s)
                    ON CONFLICT (id) DO UPDATE SET data = EXCLUDED.data, updated_at = CURRENT_TIMESTAMP
                """).format(sql.Identifier(collection_path))
                cur.execute(query, (doc_id, Json(result_data)))
        
                if not from_sync:
                    add_to_queue(conn, collection_path, doc_id, "update", result_data if collection_path == "Categories" or collection_path in SHARED_SYNC_COLLECTIONS else update_data, old_data_copy)
        await notify_websockets(collection_path, "update", {"docId": doc_id, "type": "update", "data": update_data})
        return {"status": "success", "modified_count": 1}
        
    except HTTPException:
        raise
    except Exception as e:
        logger.error(f"Error updating document: {e}")
        raise HTTPException(status_code=500, detail=str(e))

@app.post("/{collection_path}/get")
async def get_document(collection_path: str, payload: dict, _user: dict = Depends(get_current_user)):
    try:
        doc_id = str(payload.get("id"))
        with get_connection() as conn:
            with conn.cursor(cursor_factory=extras.RealDictCursor) as cur:
                ensure_table(cur, collection_path)
                query = sql.SQL("SELECT data FROM {} WHERE id = %s").format(sql.Identifier(collection_path))
                cur.execute(query, (doc_id,))
                result = cur.fetchone()
                return result["data"] if result else None
    except Exception as e:
        raise HTTPException(status_code=500, detail=str(e))

@app.post("/{collection_path}/delete")
async def delete_document(collection_path: str, payload: dict, _user: dict = Depends(get_current_user)):
    try:
        doc_id = str(payload.get("id"))
        from_sync = payload.get("from_sync", False)
        result = None
        with closing(get_connection()) as conn:
            conn.autocommit = False
            with conn, conn.cursor(cursor_factory=extras.RealDictCursor) as cur:
                ensure_table(cur, collection_path)
                table = sql.Identifier(collection_path)
                cur.execute(sql.SQL("SELECT data FROM {} WHERE id = %s FOR UPDATE").format(table), (doc_id,))
                result = cur.fetchone()
                if not from_sync and result:
                    saved = result["data"] or {}
                    kind = saved.get("voucherType")
                    if collection_path == "Stocks" and saved.get("isMainWarehouse") is True:
                        raise HTTPException(status_code=409, detail="عيّن مستودعاً رئيسياً آخر قبل الحذف.")
                    if collection_path == "StockVouchers" and (
                        (kind != "5" and saved.get("transferId")) or
                        (kind == "5" and (saved.get("approved") is True or
                                          saved.get("transferMovementStarted") is True))
                    ):
                        raise HTTPException(status_code=409, detail="سند التحويل غير متاح للحذف.")
                cur.execute(sql.SQL("DELETE FROM {} WHERE id = %s").format(table), (doc_id,))
                if not from_sync:
                    add_to_queue(conn, collection_path, doc_id, "delete", result["data"] if result else None)
        await notify_websockets(collection_path, "update", {"docId": doc_id, "type": "delete"})
        return {"status": "success", "deleted_count": 1}
    except HTTPException:
        raise
    except Exception as e:
        raise HTTPException(status_code=500, detail=str(e))

@app.post("/{collection_path}/query")
async def query_collection(collection_path: str, data: dict, _user: dict = Depends(get_current_user)):
    """Query collection with conditions - متوافق مع MongoDB تماماً"""
    try:
        conditions = data.get('conditions', [])
        order_by = data.get('orderBy')
        descending = data.get('descending', False)
        limit = data.get('limit')
        offset = data.get('offset', 0)
        
        with get_connection() as conn:
            with conn.cursor(cursor_factory=extras.RealDictCursor) as cur:
                ensure_table(cur, collection_path)
                
                query: Dict[str, Any] = {}
                
                for condition in conditions:
                    field = condition.get('field')
                    
                    if condition.get('isNull') is not None:
                        if condition['isNull']:
                            query[field] = None
                        else:
                            query[field] = {"$ne": None}
                        continue
                    
                    if field not in query or not isinstance(query[field], dict):
                        if field in query and not isinstance(query[field], dict):
                            existing = query.pop(field)
                            query[field] = {"$eq": existing}
                        else:
                            query[field] = {}
                    
                    field_ops = query[field] if isinstance(query[field], dict) else {}
                    
                    if condition.get('isEqualTo') is not None:
                        val = condition['isEqualTo']
                        if field_ops:
                            field_ops["$eq"] = val
                            query[field] = field_ops
                        else:
                            query[field] = val
                        continue
                    
                    if condition.get('isNotEqualTo') is not None:
                        val = condition['isNotEqualTo']
                        if not isinstance(query.get(field), dict):
                            query[field] = {"$ne": val}
                        else:
                            query[field]["$ne"] = val
                    
                    if condition.get('isLessThan') is not None:
                        query.setdefault(field, {})
                        if not isinstance(query[field], dict):
                            query[field] = {"$lt": condition['isLessThan']}
                        else:
                            query[field]["$lt"] = condition['isLessThan']
                    
                    if condition.get('isLessThanOrEqualTo') is not None:
                        query.setdefault(field, {})
                        if not isinstance(query[field], dict):
                            query[field] = {"$lte": condition['isLessThanOrEqualTo']}
                        else:
                            query[field]["$lte"] = condition['isLessThanOrEqualTo']
                    
                    if condition.get('isGreaterThan') is not None:
                        query.setdefault(field, {})
                        if not isinstance(query[field], dict):
                            query[field] = {"$gt": condition['isGreaterThan']}
                        else:
                            query[field]["$gt"] = condition['isGreaterThan']
                    
                    if condition.get('isGreaterThanOrEqualTo') is not None:
                        query.setdefault(field, {})
                        if not isinstance(query[field], dict):
                            query[field] = {"$gte": condition['isGreaterThanOrEqualTo']}
                        else:
                            query[field]["$gte"] = condition['isGreaterThanOrEqualTo']
                    
                    if condition.get('arrayContains') is not None:
                        val = condition['arrayContains']
                        query.setdefault(field, {})
                        if not isinstance(query[field], dict):
                            existing_val = query.pop(field)
                            query[field] = {"$eq": existing_val}
                        
                        if "$in" in query[field]:
                            if isinstance(query[field]["$in"], list):
                                query[field]["$in"].append(val)
                            else:
                                query[field]["$in"] = [query[field]["$in"], val]
                        else:
                            query[field]["$in"] = [val]
                    
                    if condition.get('arrayContainsAny') is not None:
                        vals = condition['arrayContainsAny']
                        query.setdefault(field, {})
                        if not isinstance(query[field], dict):
                            existing_val = query.pop(field)
                            query[field] = {"$eq": existing_val}
                        
                        if "$in" in query[field] and isinstance(query[field]["$in"], list):
                            query[field]["$in"].extend(vals)
                        else:
                            query[field]["$in"] = list(vals)
                    
                    if condition.get('whereIn') is not None:
                        vals = condition['whereIn']
                        query.setdefault(field, {})
                        if not isinstance(query[field], dict):
                            existing_val = query.pop(field)
                            query[field] = {"$eq": existing_val}
                        query[field]["$in"] = list(vals)
                    
                    if condition.get('whereNotIn') is not None:
                        vals = condition['whereNotIn']
                        query.setdefault(field, {})
                        if not isinstance(query[field], dict):
                            existing_val = query.pop(field)
                            query[field] = {"$eq": existing_val}
                        query[field]["$nin"] = list(vals)
                
                for f in list(query.keys()):
                    if isinstance(query[f], dict) and set(query[f].keys()) == {"$eq"}:
                        query[f] = query[f]["$eq"]
                
                sql_query = "SELECT data FROM \"{}\"".format(collection_path.replace('"', '""'))
                where_parts = []
                params = []
                
                for field, condition in query.items():
                    if condition is None:
                        where_parts.append(f"(data->>'{field}' IS NULL OR data->'{field}' IS NULL)")
                    elif isinstance(condition, dict):
                        for op, value in condition.items():
                            if op == "$eq":
                                if isinstance(value, bool):
                                    if value:
                                        where_parts.append(f"data->'{field}' = %s::jsonb")
                                        params.append(Json(True))
                                    else:
                                        where_parts.append(f"data->'{field}' = %s::jsonb")
                                        params.append(Json(False))
                                elif value is None:
                                    where_parts.append(f"(data->>'{field}' IS NULL OR data->'{field}' IS NULL)")
                                else:
                                    where_parts.append(f"data->>'{field}' = %s")
                                    params.append(str(value))
                            elif op == "$ne":
                                if value is None:
                                    where_parts.append(f"(data->>'{field}' IS NOT NULL)")
                                elif isinstance(value, bool):
                                    if value:
                                        where_parts.append(f"data->'{field}' != %s::jsonb")
                                        params.append(Json(True))
                                    else:
                                        where_parts.append(f"data->'{field}' != %s::jsonb")
                                        params.append(Json(False))
                                else:
                                    where_parts.append(f"data->>'{field}' != %s")
                                    params.append(str(value))
                            elif op == "$lt":
                                if isinstance(value, bool):
                                    continue
                                where_parts.append(f"(data->>'{field}')::numeric < %s")
                                params.append(value)
                            elif op == "$lte":
                                if isinstance(value, bool):
                                    continue
                                where_parts.append(f"(data->>'{field}')::numeric <= %s")
                                params.append(value)
                            elif op == "$gt":
                                if isinstance(value, bool):
                                    continue
                                where_parts.append(f"(data->>'{field}')::numeric > %s")
                                params.append(value)
                            elif op == "$gte":
                                if isinstance(value, bool):
                                    continue
                                where_parts.append(f"(data->>'{field}')::numeric >= %s")
                                params.append(value)
                            elif op == "$in":
                                if value and len(value) > 0:
                                    if all(isinstance(v, bool) for v in value):
                                        bool_conditions = []
                                        for v in value:
                                            if v:
                                                bool_conditions.append(f"data->'{field}' = %s::jsonb")
                                                params.append(Json(True))
                                            else:
                                                bool_conditions.append(f"data->'{field}' = %s::jsonb")
                                                params.append(Json(False))
                                        where_parts.append(f"({' OR '.join(bool_conditions)})")
                                    else:
                                        placeholders = ', '.join(['%s'] * len(value))
                                        where_parts.append(f"data->>'{field}' IN ({placeholders})")
                                        params.extend([str(v) for v in value])
                            elif op == "$nin":
                                if value and len(value) > 0:
                                    if all(isinstance(v, bool) for v in value):
                                        bool_conditions = []
                                        for v in value:
                                            if v:
                                                bool_conditions.append(f"data->'{field}' = %s::jsonb")
                                                params.append(Json(True))
                                            else:
                                                bool_conditions.append(f"data->'{field}' = %s::jsonb")
                                                params.append(Json(False))
                                        where_parts.append(f"({' AND '.join([f'NOT ({c})' for c in bool_conditions])})")
                                    else:
                                        placeholders = ', '.join(['%s'] * len(value))
                                        where_parts.append(f"data->>'{field}' NOT IN ({placeholders})")
                                        params.extend([str(v) for v in value])
                    else:
                        if isinstance(condition, bool):
                            if condition:
                                where_parts.append(f"data->'{field}' = %s::jsonb")
                                params.append(Json(True))
                            else:
                                where_parts.append(f"data->'{field}' = %s::jsonb")
                                params.append(Json(False))
                        elif condition is None:
                            where_parts.append(f"(data->>'{field}' IS NULL OR data->'{field}' IS NULL)")
                        else:
                            where_parts.append(f"data->>'{field}' = %s")
                            params.append(str(condition))
                
                if where_parts:
                    sql_query += " WHERE " + " AND ".join(where_parts)
                
                if order_by:
                    order_dir = "DESC" if descending else "ASC"
                    sql_query += f"""
                    ORDER BY 
                    CASE 
                        WHEN data->>'{order_by}' ~ '^[0-9]+(\\.[0-9]+)?$' 
                        THEN (data->>'{order_by}')::numeric 
                        ELSE NULL 
                    END {order_dir} NULLS LAST,
                    CASE 
                        WHEN data->'{order_by}' = 'true'::jsonb OR data->'{order_by}' = 'false'::jsonb
                        THEN (data->'{order_by}'::text)::boolean::int
                        ELSE NULL 
                    END {order_dir} NULLS LAST,
                    data->>'{order_by}' {order_dir}
                    """
                
                if limit:
                    sql_query += " LIMIT %s"
                    params.append(int(limit))

                if 'offset' in data and data['offset'] is not None and data['offset'] > 0:
                    sql_query += " OFFSET %s"
                    params.append(int(data['offset']))
                
                logger.info(f"Query SQL: {sql_query}")
                logger.info(f"Query params: {params}")
                
                cur.execute(sql_query, params)
                rows = cur.fetchall()
                results = [row["data"] for row in rows]
                
                return results
    except Exception as e:
        logger.error(f"Error querying collection {collection_path}: {e}")
        import traceback
        traceback.print_exc()
        raise HTTPException(status_code=500, detail=str(e))

@app.post("/{collection_path}/apply_sync")
async def apply_sync(collection_path: str, payload: dict, _user: dict = Depends(get_current_user)):
    """تنفيذ الحركات القادمة من الطرف الآخر (لوكال أو أونلاين)"""
    try:
        doc_id = payload.get('doc_id')
        action = payload.get('actionType')
        data = payload.get('data')
        
        with get_connection() as conn:
            with conn.cursor() as cur:
                ensure_table(cur, collection_path)
                
                if action == "set":
                    query = sql.SQL("""
                        INSERT INTO {} (id, data) VALUES (%s, %s)
                        ON CONFLICT (id) DO UPDATE SET data = EXCLUDED.data
                    """).format(sql.Identifier(collection_path))
                    cur.execute(query, (doc_id, Json(data)))
                elif action == "update":
                    cur.execute(
                        sql.SQL("SELECT data FROM {} WHERE id = %s").format(sql.Identifier(collection_path)),
                        (doc_id,)
                    )
                    existing = cur.fetchone()
                    
                    if existing and existing[0]:
                        existing_data = existing[0]
                        merged_data = {**existing_data, **data}
                        query = sql.SQL("UPDATE {} SET data = %s WHERE id = %s").format(sql.Identifier(collection_path))
                        cur.execute(query, (Json(merged_data), doc_id))
                    else:
                        query = sql.SQL("INSERT INTO {} (id, data) VALUES (%s, %s)").format(sql.Identifier(collection_path))
                        cur.execute(query, (doc_id, Json(data)))
                elif action == "delete":
                    query = sql.SQL("DELETE FROM {} WHERE id = %s").format(sql.Identifier(collection_path))
                    cur.execute(query, (doc_id,))
                
        if collection_path == "IncomingCalls" and action in ("set", "update", "delete"):
            await notify_websockets(
                collection_path, "update", {"docId": str(doc_id), "type": action}
            )
        return {"status": "applied"}
    except Exception as e:
        raise HTTPException(status_code=500, detail=str(e))

# ------------------- WebSockets -------------------

@app.websocket("/{collection_path}")
async def websocket_collection(websocket: WebSocket, collection_path: str, token: str = Query(None)):
    # ===== REFRESH TOKEN ===== حدد النوع access
    payload = decode_token(token, token_type="access") if token else None
    if not payload:
        await websocket.close(code=1008)
        return

    await websocket.accept()
    websocket_connections.setdefault(collection_path, []).append(websocket)

    try:
        while True:
            data = await websocket.receive_text()
    except WebSocketDisconnect:
        websocket_connections[collection_path].remove(websocket)
        if not websocket_connections[collection_path]:
            del websocket_connections[collection_path]

@app.websocket("/{collection_path}/{document_id}")
async def websocket_document(websocket: WebSocket, collection_path: str, document_id: str, token: str = Query(None)):
    # ===== REFRESH TOKEN ===== حدد النوع access
    payload = decode_token(token, token_type="access") if token else None
    if not payload:
        await websocket.close(code=1008)
        return

    await websocket.accept()
    connection_key = f"{collection_path}/{document_id}"
    websocket_connections.setdefault(connection_key, []).append(websocket)

    try:
        while True:
            await websocket.receive_text()
    except WebSocketDisconnect:
        websocket_connections[connection_key].remove(websocket)
        if not websocket_connections[connection_key]:
            del websocket_connections[connection_key]

async def notify_websockets(collection_path: str, message_type: str, data: dict):
    """Notify all WebSocket connections about changes"""
    message = {**data, "type": message_type}
    if "type" in data:
        message["action"] = data["type"]
    message_json = json.dumps(message, cls=JSONEncoder)
    
    if collection_path in websocket_connections:
        disconnected = []
        for websocket in websocket_connections[collection_path]:
            try:
                await websocket.send_text(message_json)
            except Exception as e:
                logger.error(f"Error sending to collection WS: {e}")
                disconnected.append(websocket)
        
        for websocket in disconnected:
            websocket_connections[collection_path].remove(websocket)
        
        if not websocket_connections[collection_path]:
            del websocket_connections[collection_path]
    
    doc_id = data.get('docId', '')
    if doc_id:
        doc_connection_key = f"{collection_path}/{doc_id}"
        if doc_connection_key in websocket_connections:
            disconnected = []
            for websocket in websocket_connections[doc_connection_key]:
                try:
                    await websocket.send_text(message_json)
                except Exception as e:
                    logger.error(f"Error sending to document WS: {e}")
                    disconnected.append(websocket)
            
            for websocket in disconnected:
                websocket_connections[doc_connection_key].remove(websocket)
            
            if not websocket_connections[doc_connection_key]:
                del websocket_connections[doc_connection_key]

_task_queue_ready = False


def _ensure_task_queue():
    """Create task_queue once per process, outside the caller's transaction.

    CREATE INDEX IF NOT EXISTS takes a SHARE lock even when the index exists. Run
    inside a write transaction before the queue lock, two writers deadlock.
    """
    global _task_queue_ready
    if _task_queue_ready:
        return
    from contextlib import closing
    with closing(psycopg2.connect(**DB_CONFIG)) as ddl:
        ddl.autocommit = True
        with ddl.cursor() as cur:
            cur.execute("""
                CREATE TABLE IF NOT EXISTS task_queue (
                    id BIGINT PRIMARY KEY,
                    actiontype TEXT NOT NULL,
                    collection TEXT NOT NULL,
                    doc_id TEXT NOT NULL,
                    data JSONB,
                    old_data JSONB,
                    createdat TIMESTAMP NOT NULL,
                    issynced BOOLEAN DEFAULT FALSE,
                    m_id TEXT,
                    p_id TEXT,
                    user_id TEXT,
                    ip_address INET
                );
            """)
            cur.execute("""
                CREATE INDEX IF NOT EXISTS idx_task_queue_old_data
                ON task_queue USING GIN (old_data);
            """)
            cur.execute("""
                CREATE INDEX IF NOT EXISTS idx_task_queue_branch_cursor
                ON task_queue (m_id, p_id, id);
            """)
    _task_queue_ready = True


def add_to_queue(conn,
    collection_path: str,
    doc_id: str,
    action_type: str,
    data: Any = None,
    old_data: Any = None,
    user_id: str = None,
    ip_address: str = None
):
    if collection_path == "task_queue" or collection_path == "deletes":
        return

    scope = {**(old_data if isinstance(old_data, dict) else {}),
             **(data if isinstance(data, dict) else {})}
    manager_id = scope.get("m_id") or scope.get("posManagerId") or scope.get("posAdminManagerId")
    branch_id = scope.get("p_id") or scope.get("posId")
    if collection_path == "POS_settings":
        branch_id = branch_id or doc_id
    if not manager_id or not branch_id:
        # sync_queue serves rows by m_id and p_id, so this change reaches no branch.
        logger.warning("task_queue row without scope: %s/%s %s (m_id=%r, p_id=%r)",
                       collection_path, doc_id, action_type, manager_id, branch_id)

    _ensure_task_queue()

    with conn.cursor() as cur:
        task_id = next_queue_id(cur, int(datetime.now().timestamp() * 1000))

        cur.execute(
            """
            INSERT INTO task_queue (
                id, actiontype, collection, doc_id, data, old_data,
                createdat, issynced, m_id, p_id, user_id, ip_address
            )
            VALUES (%s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s)
            """,
            (
                task_id,
                action_type,
                collection_path,
                doc_id,
                json.dumps(data) if data is not None else None,
                json.dumps(old_data) if old_data is not None else None,
                datetime.now(),
                False,
                manager_id,
                branch_id,
                user_id,
                ip_address
            )
        )



class SyncQueueRequest(BaseModel):
    p_id: str
    m_id: str
    id: int | None = None
    limit: int | None = None

@app.post("/api/sync_queue")
async def sync_queue(request: SyncQueueRequest, _user: dict = Depends(get_current_user)):
    if request.limit is not None and not 1 <= request.limit <= 500:
        raise HTTPException(status_code=422, detail="limit must be between 1 and 500")
    if not _user.get("m_id") or request.m_id != _user["m_id"]:
        raise HTTPException(status_code=403, detail="Sync queue scope mismatch")
    try:
        with get_connection() as conn:
            with conn.cursor(cursor_factory=extras.RealDictCursor) as cur:

                # جلب المهام
                query = """
                    SELECT
                        id,
                        actiontype,
                        collection,
                        doc_id,
                        data,
                        old_data,
                        m_id,
                        p_id,
                        user_id,
                        ip_address,
                        createdat
                    FROM task_queue
                    WHERE p_id = %s
                    AND m_id = %s
                """

                params = [request.p_id, request.m_id]

                if request.id is not None:
                    query += " AND id > %s"
                    params.append(request.id)

                query += " ORDER BY id ASC"

                if request.limit is not None:
                    query += " LIMIT %s"
                    params.append(request.limit + 1)

                cur.execute(query, params)
                rows = cur.fetchall()
                has_more = request.limit is not None and len(rows) > request.limit
                if has_more:
                    rows = rows[:request.limit]

                # ✅ إرجاع آخر ID مع البيانات
                return {
                    "success": True,
                    "count": len(rows),
                    "data": rows,
                    "last_id": rows[-1]["id"] if rows else (request.id or 0),
                    "has_more": has_more
                }

    except Exception as e:
        logger.error(f"sync_queue error: {e}")
        raise HTTPException(status_code=500, detail=str(e))
    
# ------------------- Models -------------------

from typing import List, Optional, Any
from dataclasses import dataclass, field

class CartItemModel(BaseModel):
    uid: str = ""
    uname: str = ""
    udate: int = 0
    id: str = ""
    mainItemId: str = ""
    subItemId: str = ""
    mainItemArName: str = ""
    mainItemEnName: str = ""
    subItemArName: str = ""
    subItemEnName: str = ""
    categoryArName: str = ""
    categoryEnName: str = ""
    categoryId: str = ""
    posId: str = ""
    posManagerId: str = ""
    stockId: str = ""
    stockName: str = ""
    userId: str = ""
    userName: str = ""
    printerId: str = ""
    barcode: str = ""
    note: str = ""
    billNo: str = ""
    quantityType: str = ""
    quantity: float = 0
    oldQuantity: float = 0
    price: float = 0
    purchasePrice: float = 0
    tax: float = 0
    taxAmount: float = 0
    discountPercent: float = 0
    discountAmount: float = 0
    totalPrice: float = 0
    baseTotal: float = 0
    unitDiscount: float = 0
    modelCode: str = ""
    colorName: str = ""
    sizeName: str = ""
    originalInvoiceId: str = ""
    originalLineId: str = ""
    isPackage: bool = False
    selected: bool = False
    selectedCount: float = 0
    isPrinted: bool = False
    cartItems: List[Any] = field(default_factory=list)

class InvoiceDataModel(BaseModel):
    posId: str = ""
    posManagerId: str = ""
    id: str = ""
    billNo: int = 0
    orderNo: int = 0
    sessionId: str = ""
    userName: str = ""
    lastUpdateByUserName: str = ""
    userId: str = ""
    lastUpdateByUserId: str = ""
    note: str = ""
    type: str = ""
    paymentType: str = ""
    customerPayment: float = 0.0
    customerName: str | None = ""
    customerId: str | None = ""
    customerPhone: str | None = ""
    customerAddress: str | None = ""
    paymentAmount: float = 0.0
    tableServiceAmount: float = 0.0
    date: int = 0
    lastUpdateDate: int = 0
    hallId: str = ""
    hallName: str = ""
    tableId: str = ""
    tableName: str = ""
    talabatCareemCode: str = ""
    loyaltyRedeem: Optional[int] = None
    loyaltyRewards: Optional[List[dict]] = None
    deliveryMethodName: str = ""
    deliveryMethodId: str = ""
    bookedByEmpName: str = ""
    bookedByEmpId: str = ""
    bookCount: int = 0
    takeawayNote: str | None = ""
    exchangeTransactionNo: str | None = ""
    discountAmount: float = 0.0
    deliveryAmount: float = 0.0
    deliveryMethodAmount: float = 0.0
    deliveryMethodIsPercent: bool = False
    isDisPercent: bool = False
    isSync: bool | None = False
    fawtara_success: bool | None = False
    fawtara_qrBase64: str | None = ""
    fawtara_rawResponse: str | None = ""
    fawtara_error: str | None = ""
    uid: str = ""
    uname: str = ""
    udate: int = 0
    cartItems: List[Any] = field(default_factory=list)
    allDeletedInvItems: List[Any] = field(default_factory=list)

class UserInfoModel(BaseModel):
    p_id: str = ""
    m_id: str = ""
    name: str = ""
    mobile: str = ""
    id: str = ""
    sessionId: str = ""
    image: str = ""
    username: str = ""
    password: str = ""
    hallPassword: str = ""
    registerDate: int = 0
    laseLoginDate: int = 0
    posManagerId: str = ""
    pointOfSaleId: str = ""
    isSync: bool = False
    
    @property
    def posId(self) -> str:
        return self.p_id
    
    @property
    def userId(self) -> str:
        return self.id
    
    @property
    def userName(self) -> str:
        return self.name

class CreateInvoiceRequest(BaseModel):
    invoice_data: InvoiceDataModel
    items_data: List[CartItemModel]
    user_info: UserInfoModel
    update_bill_no: bool = True
    manage_inventory: bool = True
    from_sync: bool = False
    uid: str = ""
    uname: str = ""
    udate: int = 0

class MovementReportFilter(BaseModel):
    start_at: datetime
    end_at: datetime
    collection: str | None = None
    action: str | None = None
    employee_id: str | None = None
    search: str | None = None
    before_at: datetime | None = None
    before_id: int | None = None
    limit: int = 101

class HallTableModel(BaseModel):
    id: str = ""
    name: str = ""
    posId: str = ""
    posManagerId: str = ""
    hallId: str = ""
    hallName: str = ""
    available: bool = True
    printedBill: bool = False
    isSync: bool = False
    bookedByUserId: str = ""
    bookedByUserName: str = ""
    note: str = ""
    bookFrom: int = 0
    bookTo: int = 0
    billNo: int = 0
    bookCount: int = 0
    discount: float = 0
    discountPercent: bool = False
    invItems: List[CartItemModel] = Field(default_factory=list)
    deletedInvItems: List[CartItemModel] = Field(default_factory=list)
    allDeletedInvItems: List[CartItemModel] = Field(default_factory=list)
    p_id: Optional[str] = None
    m_id: Optional[str] = None
    uid: str = ""
    uname: str = ""
    udate: int = 0

class MoveTableRequest(BaseModel):
    source_table_id: str
    target_table_id: str
    hall_id: str
    user_info: UserInfoModel
    uid: str = ""
    uname: str = ""
    udate: int = 0

class MergeTableRequest(BaseModel):
    source_table_id: str
    target_table_id: str
    hall_id: str
    user_info: UserInfoModel
    uid: str = ""
    uname: str = ""
    udate: int = 0

class CancelReservationRequest(BaseModel):
    table_id: str
    hall_id: str
    user_info: UserInfoModel
    uid: str = ""
    uname: str = ""
    udate: int = 0

class UpdateReservationRequest(BaseModel):
    expected_table: dict | None = None
    table_data: dict
    user_info: dict

class HallModel(BaseModel):
    name: str
    id: str = ""
    posId: str
    posManagerId: str
    isSync: bool = False

class MaterialMovementRequest(BaseModel):
    session_id: str
    category_id: Optional[str] = None
    main_item_id: Optional[str] = None
    sub_item_id: Optional[str] = None
    from_date: Optional[int] = None
    to_date: Optional[int] = None

# ------------------- API Endpoints -------------------

def _redact_movement_data(value):
    if isinstance(value, dict):
        return {
            key: _redact_movement_data(item)
            for key, item in value.items()
            if not any(part in key.lower() for part in
                       ("password", "token", "secret", "apikey", "api_key"))
        }
    if isinstance(value, list):
        return [_redact_movement_data(item) for item in value]
    return value


@app.post("/api/reports/movements")
def report_movements(request: MovementReportFilter, user: dict = Depends(get_current_user)):
    manager, branch, employee = user.get("m_id"), user.get("p_id"), user.get("sub")
    if not all((manager, branch, employee)):
        raise HTTPException(status_code=403, detail="Missing branch scope")
    if (request.start_at.utcoffset() is None or request.end_at.utcoffset() is None
            or request.start_at >= request.end_at
            or (request.before_at is None) != (request.before_id is None)
            or (request.before_at is not None and request.before_at.utcoffset() is None)
            or not 1 <= request.limit <= 101
            or request.action not in (None, "set", "update", "delete")
            or any(len(value) > 160 for value in
                   (request.collection, request.employee_id, request.search) if value)):
        raise HTTPException(status_code=422, detail="Invalid movement filters")

    conditions = ["m_id = %s", "p_id = %s", "createdat >= %s", "createdat < %s"]
    params = [manager, branch, request.start_at, request.end_at]
    for predicate, value in (
        ("collection = %s", request.collection),
        ("actiontype = %s", request.action),
        ("COALESCE(NULLIF(user_id, ''), data->>'uid') = %s", request.employee_id),
    ):
        if value:
            conditions.append(predicate)
            params.append(value)

    if request.search:
        conditions.append(
            """strpos(lower(concat_ws(' ', id::text, doc_id, collection, user_id,
                   data->>'uid', data->>'uname', data->>'billNo', old_data->>'billNo',
                   data->>'bookCount', old_data->>'bookCount')), lower(%s)) > 0"""
        )
        params.append(request.search)
    if request.before_at is not None:
        conditions.append("(createdat, id) < (%s, %s)")
        params.extend((request.before_at, request.before_id))

    with closing(get_connection()) as conn:
        with conn.cursor(cursor_factory=extras.RealDictCursor) as cur:
            cur.execute(
                '''SELECT 1
                   FROM "PosEmps" AS employee
                   JOIN "UsersPermissions" AS permission ON permission.id = employee.id
                   WHERE employee.id = %s AND employee.data->>'posManagerId' = %s
                     AND employee.data->>'pointOfSaleId' = %s
                     AND permission.data->'admin' = 'true'::jsonb''',
                (employee, manager, branch),
            )
            if not cur.fetchone():
                raise HTTPException(status_code=403, detail="Branch administrator required")
            cur.execute(
                """SELECT id::text AS id, collection, actiontype, doc_id,
                          data, old_data, createdat, user_id
                   FROM public.task_queue WHERE """
                + " AND ".join(conditions)
                + " ORDER BY createdat DESC, task_queue.id DESC LIMIT %s",
                [*params, request.limit],
            )
            rows = cur.fetchall()

    return {"data": [
        {**row, "data": _redact_movement_data(row["data"]),
         "old_data": _redact_movement_data(row["old_data"])}
        for row in rows
    ]}


class SyncedInvoiceChange(BaseModel):
    task_id: int
    manager_id: str
    branch_id: str
    document_id: str
    action: str
    before: dict
    after: Optional[dict] = None


@app.post("/api/sync/invoice_change")
def import_synced_invoice_change(change: SyncedInvoiceChange, _user: dict = Depends(get_current_user)):
    from contextlib import closing

    if not _user.get("m_id") or change.manager_id != _user["m_id"]:
        raise HTTPException(status_code=403, detail="Invoice sync scope mismatch")

    with closing(psycopg2.connect(**DB_CONFIG)) as conn:
        with conn, conn.cursor() as cur:
            cur.execute("SELECT set_config('magic_pos.warehouse_import', 'on', true)")
            cur.execute(
                "SELECT sync_change_cash_invoice(%s, %s, %s, %s, %s, %s::jsonb, %s::jsonb)",
                (change.task_id, change.manager_id, change.branch_id,
                 change.document_id, change.action, json.dumps(change.before),
                 json.dumps(change.after) if change.after is not None else None),
            )
            result = cur.fetchone()[0]
    if not result.get("success"):
        raise HTTPException(status_code=409, detail=result["message"])
    return result


SHARED_SYNC_COLLECTIONS = {
    "InstallmentPlans", "InstallmentItems", "AttendanceEvents", "Leaves",
    "DeliveryMethodsPrices", "MainItemsOptions", "ExpensesNames",
    "POS_settings", "IncomingCalls", "TableServiceHistory",
}


class SharedSyncDocument(BaseModel):
    task_id: int
    collection: str
    document_id: str
    manager_id: str
    branch_id: str
    action: str
    data: Optional[dict] = None
    before: Optional[dict] = None


@app.post("/api/sync/document")
def import_shared_document(change: SharedSyncDocument, background_tasks: BackgroundTasks, _user: dict = Depends(get_current_user)):
    from contextlib import closing

    if not _user.get("m_id") or change.manager_id != _user["m_id"]:
        raise HTTPException(status_code=403, detail="Sync scope mismatch")
    warehouse_doc = (change.collection in {
        "Categories", "StockVouchers", "CategoryTransAction", "Stocks", "WarehouseStockCounts", "WarehouseProductions",
    } and change.action != "delete" and (
        (change.data or {}).get("warehouseSync") is True or (
            change.collection == "StockVouchers" and (
                (change.data or {}).get("transferId") or (
                    change.document_id.startswith("excel-")
                    and (change.data or {}).get("note") == "استيراد من اكسل"
                )
            )
        )
    ))
    if ((change.collection not in SHARED_SYNC_COLLECTIONS and not warehouse_doc) or
            change.task_id <= 0 or not all((change.document_id, change.manager_id, change.branch_id)) or
            change.action not in {"set", "update", "delete"} or
            (change.action != "delete" and change.data is None)):
        raise HTTPException(status_code=422, detail="Invalid sync document")

    with closing(psycopg2.connect(**DB_CONFIG)) as conn:
        with conn, conn.cursor() as cur:
            cur.execute(
                "SELECT apply_shared_sync_document(%s::jsonb)",
                (json.dumps(change.dict()),),
            )
            result = cur.fetchone()[0]
    if result["status"] != "applied":
        raise HTTPException(status_code=409, detail=result["detail"])
    if change.collection == "IncomingCalls" or warehouse_doc:
        background_tasks.add_task(notify_websockets, change.collection, "update",
                                  {"docId": change.document_id, "type": change.action})
    return result


@app.post("/api/sync/invoice_create")
def import_synced_invoice(invoice: dict, _user: dict = Depends(get_current_user)):
    from contextlib import closing

    if not _user.get("m_id") or invoice.get("posManagerId") != _user["m_id"]:
        raise HTTPException(status_code=403, detail="Invoice sync scope mismatch")

    with closing(psycopg2.connect(**DB_CONFIG)) as conn:
        with conn, conn.cursor() as cur:
            cur.execute("SELECT set_config('magic_pos.warehouse_import', 'on', true)")
            cur.execute("SELECT sync_create_cash_invoice(%s::jsonb)", (json.dumps(invoice),))
            result = cur.fetchone()[0]
    if not result.get("success"):
        raise HTTPException(status_code=409, detail=result["message"])
    return result


@app.post("/api/create_invoice")
async def create_invoice(request: CreateInvoiceRequest, _user: dict = Depends(get_current_user)):
    from contextlib import closing

    try:
        invoice_json = json.dumps(request.invoice_data.dict(), ensure_ascii=False)
        items_json = json.dumps([item.dict() for item in request.items_data], ensure_ascii=False)
        user_json = json.dumps(request.user_info.dict(), ensure_ascii=False)
        
        logger.info(f"Invoice data: {invoice_json}")
        logger.info(f"Items count: {len(request.items_data)}")
        
        with closing(get_connection()) as conn:
            conn.autocommit = False
            with conn, conn.cursor() as cur:
                if not request.from_sync:
                    cur.execute("SELECT set_config('magic_pos.warehouse_capture', 'on', true)")
                    refusal = _loyalty_refusal(cur, request.invoice_data.dict(), request.items_data,
                                               request.user_info)
                    if refusal:
                        return {"success": False, "message": refusal}
                cur.execute("""
                    SELECT create_invoice(
                        %s::jsonb,
                        %s::jsonb,
                        %s::jsonb,
                        %s,
                        %s,
                        %s
                    )
                """, (invoice_json, items_json, user_json, request.update_bill_no, request.manage_inventory,request.from_sync))
                
                result = cur.fetchone()[0]
                
                if isinstance(result, dict):
                    return result
                else:
                    return json.loads(result)
                
    except Exception as e:
        logger.error(f"Error creating invoice: {e}")
        raise HTTPException(status_code=500, detail=str(e))

class SplitInvoicePayment(BaseModel):
    type: str
    amount_mills: int


class SplitInvoiceRequest(CreateInvoiceRequest):
    operation_id: str
    payments: List[SplitInvoicePayment]
    total_mills: int
    table_before: Optional[dict] = None
    table_after: Optional[dict] = None
    single_payment: bool = False


@app.post("/api/create_split_invoice")
def create_split_invoice(request: SplitInvoiceRequest, background_tasks: BackgroundTasks,
                         _user: dict = Depends(get_current_user)):
    from contextlib import closing
    from uuid import UUID
    from hashlib import sha256

    try:
        operation_id = UUID(request.operation_id).hex
    except ValueError:
        raise HTTPException(status_code=422, detail="معرّف عملية الدفع غير صالح.")
    before, after = request.table_before, request.table_after
    if (before is None) != (after is None) or (request.single_payment and before is None):
        raise HTTPException(status_code=422, detail="بيانات الطاولة غير مكتملة.")
    types = {payment.type for payment in request.payments}
    allowed = {"1", "4", "8", "9"} if request.single_payment else {"1", "8", "9"}
    if (not types or not types <= allowed or (request.single_payment and len(types) != 1) or
            len(types) != len(request.payments) or
            any(payment.amount_mills < 0 or (payment.amount_mills == 0 and not request.single_payment)
                for payment in request.payments) or
            sum(payment.amount_mills for payment in request.payments) != request.total_mills):
        raise HTTPException(status_code=422, detail="مبالغ الدفع غير صالحة.")

    user = request.user_info.dict()
    branch = user.get("pointOfSaleId")
    if not branch or not user.get("id") or not user.get("sessionId"):
        raise HTTPException(status_code=422, detail="يجب فتح جلسة كاش لهذا الفرع.")

    if (user["id"] != _user.get("sub") or
            not _user.get("m_id") or user.get("posManagerId") != _user["m_id"] or
            not _user.get("p_id") or branch != _user["p_id"]):
        raise HTTPException(status_code=403, detail="عملية الدفع تخص مستخدماً أو فرعاً آخر.")

    key = f"{branch}:{operation_id}"
    fingerprint_data = request.dict()
    for field in ("loyaltyRedeem", "loyaltyRewards"):
        if fingerprint_data["invoice_data"][field] is None:
            fingerprint_data["invoice_data"].pop(field)
    if before is None:
        for field in ("table_before", "table_after", "single_payment"):
            fingerprint_data.pop(field)
    fingerprint = sha256(json.dumps(fingerprint_data, sort_keys=True).encode()).hexdigest()
    items = json.dumps([item.dict() for item in request.items_data], ensure_ascii=False)
    with closing(psycopg2.connect(**DB_CONFIG)) as conn:
        with conn, conn.cursor() as cur:
            cur.execute("SELECT pg_advisory_xact_lock(hashtext(%s))", (key,))
            ensure_table(cur, "SplitInvoiceOperations")
            cur.execute('SELECT data FROM "SplitInvoiceOperations" WHERE id = %s', (key,))
            previous = cur.fetchone()
            if previous:
                if previous[0]["fingerprint"] != fingerprint:
                    logger.warning("Split invoice %s: retry payload differs", operation_id)
                    raise HTTPException(status_code=409, detail="بيانات إعادة المحاولة تختلف عن عملية الدفع المحفوظة.")
                return previous[0]["result"]

            ensure_table(cur, "POS_settings")
            cur.execute('SELECT id FROM "POS_settings" WHERE id = %s FOR UPDATE', (branch,))
            if cur.fetchone() is None:
                logger.warning("Split invoice %s: missing POS_settings for branch %s", operation_id, branch)
                raise HTTPException(status_code=409, detail="إعدادات نقطة البيع غير موجودة.")
            if before is not None:
                table_id = before.get("id")
                cur.execute('SELECT data FROM "HallsTables" WHERE id = %s FOR UPDATE', (table_id,))
                row = cur.fetchone()
                current = row[0] if row else {}
                def lines(table):
                    return [(item.get("id"), item.get("categoryId"), item.get("quantity"),
                             item.get("price"), 0 if item.get("discountAmount") is None else item["discountAmount"])
                            for item in table.get("invItems", [])]
                if (not table_id or table_id != after.get("id") or
                        table_id != request.invoice_data.tableId or
                        current.get("posId") != branch or
                        current.get("posManagerId") != user.get("posManagerId") or
                        current.get("available") not in (False, "false") or
                        current.get("bookFrom") != before.get("bookFrom") or
                        current.get("discount", 0) != before.get("discount", 0) or
                        current.get("discountPercent", False) != before.get("discountPercent", False) or
                        lines(current) != lines(before)):
                    raise HTTPException(status_code=409, detail="تغيّر حجز الطاولة. حدّث الطلب قبل المحاسبة.")
            invoice_ids = []
            bill_no = None
            for index, payment in enumerate(request.payments):
                first = index == 0
                invoice = request.invoice_data.dict()
                invoice.update(id=f"split-{operation_id}-{payment.type}", type=payment.type,
                               paymentAmount=payment.amount_mills / 1000)
                if request.single_payment:
                    invoice["paymentAmount"] = request.invoice_data.paymentAmount
                    if request.invoice_data.id:
                        invoice["id"] = request.invoice_data.id
                if not first:
                    invoice["billNo"] = bill_no
                cur.execute("SELECT set_config('magic_pos.warehouse_capture', %s, true)",
                            ('on' if first and not request.from_sync else 'off',))
                cur.execute("SELECT set_config('magic_pos.warehouse_tender_copy', %s, true)",
                            ('off' if first else 'on',))
                if first and not request.from_sync:
                    refusal = _loyalty_refusal(cur, invoice, request.items_data, request.user_info)
                    if refusal:
                        raise HTTPException(status_code=409, detail=refusal)
                if request.single_payment and request.invoice_data.id:
                    cur.execute(
                        "SELECT update_invoice(%s::jsonb, %s::jsonb, %s::jsonb, %s, %s)",
                        (json.dumps(invoice, ensure_ascii=False), items, json.dumps(user, ensure_ascii=False),
                         invoice.get("paymentType") != "6", False),
                    )
                else:
                    cur.execute(
                        "SELECT create_invoice(%s::jsonb, %s::jsonb, %s::jsonb, %s, %s, %s)",
                        (json.dumps(invoice, ensure_ascii=False), items, json.dumps(user, ensure_ascii=False),
                         first, first, False),
                    )
                saved = cur.fetchone()[0]
                if not saved.get("success"):
                    logger.error("Split invoice %s: create_invoice rejected payment type %s: %r",
                                 operation_id, payment.type, saved.get("error") or saved.get("message"))
                    raise HTTPException(status_code=409, detail=saved.get("message") or "تعذر حفظ الدفع.")
                invoice_ids.append(saved["invoice_id"])
                if first:
                    cur.execute('SELECT data->>\'billNo\' FROM "CashInvoices" WHERE id = %s',
                                (saved["invoice_id"],))
                    bill_no = int(cur.fetchone()[0])
            if before is not None:
                table_data = json.dumps({**current, **after}, ensure_ascii=False)
                cur.execute('UPDATE "HallsTables" SET data = %s::jsonb, updated_at = NOW() WHERE id = %s',
                            (table_data, table_id))
                cur.execute("SELECT public.warehouse_next_queue_id((EXTRACT(EPOCH FROM clock_timestamp()) * 1000)::bigint)")
                queue_id = cur.fetchone()[0]
                while True:
                    cur.execute(
                        """INSERT INTO task_queue (id, actiontype, collection, doc_id, data,
                                  old_data, createdat, issynced, m_id, p_id)
                           VALUES (%s, 'update', 'HallsTables', %s, %s::jsonb, %s::jsonb,
                                   NOW(), FALSE, %s, %s) ON CONFLICT (id) DO NOTHING""",
                        (queue_id, table_id, table_data, json.dumps(current),
                         user.get("posManagerId"), branch),
                    )
                    if cur.rowcount:
                        break
                    queue_id += 1
            result = {"success": True, "bill_no": bill_no, "invoice_ids": invoice_ids}
            cur.execute('INSERT INTO "SplitInvoiceOperations" (id, data) VALUES (%s, %s::jsonb)',
                        (key, json.dumps({"fingerprint": fingerprint, "result": result})))
            if before is not None:
                background_tasks.add_task(
                    notify_websockets, "HallsTables", "update",
                    {"docId": table_id, "type": "update", "data": after},
                )
            return result


@app.post("/api/create_hall_checkout")
def create_hall_checkout(request: SplitInvoiceRequest, background_tasks: BackgroundTasks,
                         _user: dict = Depends(get_current_user)):
    if request.table_before is None or request.table_after is None:
        raise HTTPException(status_code=422, detail="بيانات الطاولة غير مكتملة.")
    return create_split_invoice(request, background_tasks, _user)


@app.post("/api/update_invoice")
async def update_invoice(request: CreateInvoiceRequest, _user: dict = Depends(get_current_user)):
    print("mohammed")
    from contextlib import closing

    try:
        invoice_json = json.dumps(request.invoice_data.dict(), ensure_ascii=False)
        items_json = json.dumps([item.dict() for item in request.items_data], ensure_ascii=False)
        user_json = json.dumps(request.user_info.dict(), ensure_ascii=False)
        print(f"Received update_invoice request: {invoice_json}")

        logger.info(f"Creating invoice for pos: {request.user_info.posId}")
        logger.info(f"Invoice data: {invoice_json}")
        logger.info(f"Items count: {len(request.items_data)}")
        
        with closing(get_connection()) as conn:
            conn.autocommit = False
            with conn, conn.cursor() as cur:
                if not request.from_sync:
                    cur.execute("SELECT set_config('magic_pos.warehouse_capture', 'on', true)")
                    refusal = _loyalty_refusal(cur, request.invoice_data.dict(), request.items_data,
                                               request.user_info)
                    if refusal:
                        return {"success": False, "message": refusal}
                cur.execute("""
                    SELECT update_invoice(
                        %s::jsonb,
                        %s::jsonb,
                        %s::jsonb,
                        %s,
                        %s
                    )
                """, (invoice_json, items_json, user_json, request.update_bill_no, request.from_sync))
                
                result = cur.fetchone()[0]
                
                if isinstance(result, dict):
                    return result
                else:
                    return json.loads(result)
                
    except Exception as e:
        logger.error(f"Error creating invoice: {e}")
        raise HTTPException(status_code=500, detail=str(e))

@app.post("/api/halls/book_table")
async def book_table(request: dict, _user: dict = Depends(get_current_user)):
    try:
        table_data = request.get('table_data', {})
        hall_id = request.get('hall_id', '')
        user_info = request.get('user_info', {})
        update_counts = request.get('update_counts', True)
        
        user_info_mapped = {
            'posId': user_info.get('p_id', user_info.get('posId', '')),
            'posManagerId': user_info.get('m_id', user_info.get('posManagerId', '')),
            'userId': user_info.get('id', user_info.get('userId', '')),
            'userName': user_info.get('name', user_info.get('userName', '')),
            'sessionId': user_info.get('sessionId', '')
        }
        
        if 'invItems' not in table_data or table_data['invItems'] is None:
            table_data['invItems'] = []
        
        table_json = json.dumps(table_data, ensure_ascii=False, default=str)
        user_json = json.dumps(user_info_mapped, ensure_ascii=False)
        
        logger.info(f"Table JSON: {table_json}")
        logger.info(f"User JSON: {user_json}")
        logger.info(f"Hall ID: {hall_id}")
        
        with get_connection() as conn:
            with conn.cursor() as cur:
                cur.execute("""
                    SELECT book_table(
                        %s::jsonb,
                        %s::text,
                        %s::jsonb,
                        %s
                    )
                """, (table_json, hall_id, user_json, update_counts))
                
                result = cur.fetchone()[0]
                
                if isinstance(result, dict):
                    if not result.get('success', False):
                        logger.error(f"Function error: {result.get('error')}")
                    return result
                else:
                    return json.loads(result)
                
    except Exception as e:
        logger.error(f"Error booking table: {e}")
        raise HTTPException(status_code=500, detail=str(e))

@app.post("/api/halls/move_table")
async def move_table(request: MoveTableRequest, _user: dict = Depends(get_current_user)):
    try:
        user_dict = request.user_info.dict()
        user_json = json.dumps(user_dict, ensure_ascii=False)
        
        logger.info(f"Moving table {request.source_table_id} to {request.target_table_id}")
        logger.info(f"User JSON: {user_json}")
        
        with get_connection() as conn:
            with conn.cursor() as cur:
                cur.execute("""
                    SELECT move_table(
                        %s::text,
                        %s::text,
                        %s::text,
                        %s::jsonb
                    )
                """, (request.source_table_id, request.target_table_id, request.hall_id, user_json))
                
                result = cur.fetchone()[0]
                
                if isinstance(result, dict):
                    return result
                elif isinstance(result, str):
                    return json.loads(result)
                else:
                    return result
                
    except Exception as e:
        logger.error(f"Error moving table: {e}")
        raise HTTPException(status_code=500, detail=str(e))

@app.post("/api/halls/merge_table")
async def merge_table(request: MergeTableRequest, _user: dict = Depends(get_current_user)):
    try:
        user_json = json.dumps(request.user_info.dict(), ensure_ascii=False)
        
        logger.info(f"Merging table {request.source_table_id} with {request.target_table_id}")
        
        with get_connection() as conn:
            with conn.cursor() as cur:
                cur.execute("""
                    SELECT merge_table(
                        %s::text,
                        %s::text,
                        %s::text,
                        %s::jsonb
                    )
                """, (request.source_table_id, request.target_table_id, request.hall_id, user_json))
                
                result = cur.fetchone()[0]
                
                if isinstance(result, dict):
                    return result
                else:
                    return json.loads(result)
                
    except Exception as e:
        logger.error(f"Error merging tables: {e}")
        raise HTTPException(status_code=500, detail=str(e))

@app.post("/api/halls/cancel_reservation")
async def cancel_reservation(request: CancelReservationRequest, _user: dict = Depends(get_current_user)):
    try:
        user_json = json.dumps(request.user_info.dict(), ensure_ascii=False)
        
        logger.info(f"Cancelling reservation for table {request.table_id}")
        
        with get_connection() as conn:
            with conn.cursor() as cur:
                cur.execute("""
                    SELECT cancel_reservation(
                        %s::text,
                        %s::text,
                        %s::jsonb
                    )
                """, (request.table_id, request.hall_id, user_json))
                
                result = cur.fetchone()[0]
                
                if isinstance(result, dict):
                    return result
                else:
                    return json.loads(result)
                
    except Exception as e:
        logger.error(f"Error cancelling reservation: {e}")
        raise HTTPException(status_code=500, detail=str(e))

class TableServiceDeliveryRequest(BaseModel):
    table_id: str
    reservation_number: int
    started_at: int
    batch: int
    pos_id: str
    expected_table: dict


@app.post("/api/halls/deliver_service_batch")
def deliver_service_batch(request: TableServiceDeliveryRequest, _user: dict = Depends(get_current_user)):
    from contextlib import closing

    with closing(psycopg2.connect(**DB_CONFIG)) as conn:
        with conn, conn.cursor() as cur:
            cur.execute("""
                UPDATE "HallsTables" AS t
                SET data = t.data || jsonb_build_object('serviceDeliveryBatch', %s::integer),
                    updated_at = CURRENT_TIMESTAMP
                WHERE t.id = %s AND t.data = %s::jsonb AND t.data->>'posId' = %s
                  AND t.data->>'available' = 'false'
                  AND t.data->>'bookCount' = %s
                  AND t.data->'serviceTiming'->>'startedAt' = %s
                  AND (t.data->>'posId' = %s OR t.data->>'posManagerId' = %s)
                  AND EXISTS (
                      SELECT 1 FROM "PointOfSales"
                      WHERE id = %s AND data->>'trackTableService' = 'true'
                  )
                  AND EXISTS (
                      SELECT 1 FROM jsonb_array_elements(t.data->'serviceTiming'->'batches') AS batch
                      WHERE batch->>'number' = %s AND NOT (batch ? 'deliveredAt')
                  )
                RETURNING t.data
            """, (request.batch, request.table_id, json.dumps(request.expected_table), request.pos_id,
                  str(request.reservation_number), str(request.started_at),
                  _user.get("p_id"), _user.get("m_id"), request.pos_id, str(request.batch)))
            row = cur.fetchone()
            if not row or 'serviceDeliveryBatch' in row[0]:
                raise HTTPException(status_code=409, detail="تعذر تأكيد التسليم. حدّث بيانات الطاولة.")
            return {"success": True, "saved_table": row[0]}


@app.post("/api/halls/update_reservation")
async def update_reservation(request: UpdateReservationRequest, _user: dict = Depends(get_current_user)):
    try:
        table_data = request.table_data
        user_info = request.user_info
        
        user_info_mapped = {
            'posId': user_info.get('p_id', user_info.get('posId', '')),
            'posManagerId': user_info.get('m_id', user_info.get('posManagerId', '')),
            'userId': user_info.get('id', user_info.get('userId', '')),
            'userName': user_info.get('name', user_info.get('userName', '')),
            'sessionId': user_info.get('sessionId', '')
        }
        
        if 'invItems' not in table_data or table_data['invItems'] is None:
            table_data['invItems'] = []
        if 'deletedInvItems' not in table_data or table_data['deletedInvItems'] is None:
            table_data['deletedInvItems'] = []
        if 'allDeletedInvItems' not in table_data or table_data['allDeletedInvItems'] is None:
            table_data['allDeletedInvItems'] = []
        
        table_json = json.dumps(table_data, ensure_ascii=False, default=str)
        user_json = json.dumps(user_info_mapped, ensure_ascii=False)
        
        logger.info(f"Updating reservation for table {table_data.get('id')}")
        
        from contextlib import closing

        if request.expected_table is None:
            raise HTTPException(
                status_code=409, detail="حدّث التطبيق والصالة وأعد فتح الحجز قبل الحفظ."
            )
        expected_json = json.dumps(request.expected_table, ensure_ascii=False)
        table_id = table_data.get('id')
        with closing(psycopg2.connect(**DB_CONFIG)) as conn:
            with conn, conn.cursor() as cur:
                cur.execute("""
                    SELECT data = %s::jsonb
                    FROM "HallsTables"
                    WHERE id = %s
                    FOR UPDATE
                """, (expected_json, table_id))
                row = cur.fetchone()
                if not row or row[0] is not True:
                    raise HTTPException(
                        status_code=409,
                        detail="تغيّر حجز الطاولة. حدّث الصالة وافتح الحجز مجدداً قبل الحفظ."
                    )

                cur.execute(
                    "SELECT update_reservation(%s::jsonb, %s::jsonb)",
                    (table_json, user_json),
                )
                result = cur.fetchone()[0]
                if not isinstance(result, dict):
                    result = json.loads(result)
                if result.get("success"):
                    cur.execute('SELECT data FROM "HallsTables" WHERE id = %s', (table_id,))
                    result["saved_table"] = cur.fetchone()[0]
                return result

    except HTTPException:
        raise
    except Exception as e:
        logger.error(f"Error updating reservation: {e}")
        raise HTTPException(status_code=500, detail=str(e))

@app.get("/halls")
async def get_halls(pos_id: str, _user: dict = Depends(get_current_user)):
    try:
        with get_connection() as conn:
            with conn.cursor() as cur:
                cur.execute("""
                    SELECT data
                    FROM "Halls"
                    WHERE data->>'posId' = %s
                    ORDER BY (data->>'name')
                """, (pos_id,))
                
                rows = cur.fetchall()
                results = [row[0] for row in rows]
                
                return {
                    "success": True,
                    "data": results,
                    "count": len(results)
                }
                
    except Exception as e:
        logger.error(f"Error getting halls: {e}")
        raise HTTPException(status_code=500, detail=str(e))

@app.get("/tables")
async def get_tables(hall_id: str, pos_id: str, _user: dict = Depends(get_current_user)):
    try:
        with get_connection() as conn:
            with conn.cursor() as cur:
                cur.execute("""
                    SELECT data
                    FROM "HallsTables"
                    WHERE data->>'hallId' = %s
                      AND data->>'posId' = %s
                    ORDER BY (data->>'name')::int
                """, (hall_id, pos_id))
                
                rows = cur.fetchall()
                results = [row[0] for row in rows]
                
                return {
                    "success": True,
                    "data": results,
                    "count": len(results)
                }
                
    except Exception as e:
        logger.error(f"Error getting tables: {e}")
        raise HTTPException(status_code=500, detail=str(e))

@app.get("/table/{table_id}")
async def get_table(table_id: str, _user: dict = Depends(get_current_user)):
    try:
        with get_connection() as conn:
            with conn.cursor() as cur:
                cur.execute("""
                    SELECT data
                    FROM "HallsTables"
                    WHERE id = %s
                """, (table_id,))
                
                row = cur.fetchone()
                
                if row:
                    return {
                        "success": True,
                        "data": row[0]
                    }
                else:
                    return {
                        "success": False,
                        "error": "Table not found",
                        "message": "الطاولة غير موجودة"
                    }
                
    except Exception as e:
        logger.error(f"Error getting table: {e}")
        raise HTTPException(status_code=500, detail=str(e))

@app.get("/table_logs/{table_id}")
async def get_table_logs(table_id: str, limit: int = 50, _user: dict = Depends(get_current_user)):
    try:
        with get_connection() as conn:
            with conn.cursor() as cur:
                cur.execute("""
                    SELECT data
                    FROM "TableLog"
                    WHERE data->>'tableId' = %s
                    ORDER BY (data->>'date')::BIGINT DESC
                    LIMIT %s
                """, (table_id, limit))
                
                rows = cur.fetchall()
                results = [row[0] for row in rows]
                
                return {
                    "success": True,
                    "data": results,
                    "count": len(results)
                }
                
    except Exception as e:
        logger.error(f"Error getting table logs: {e}")
        raise HTTPException(status_code=500, detail=str(e))

@app.put("/table/{table_id}")
async def update_table(table_id: str, table_data: HallTableModel, _user: dict = Depends(get_current_user)):
    try:
        table_json = json.dumps(table_data.dict(), ensure_ascii=False, default=str)
        
        with get_connection() as conn:
            with conn.cursor() as cur:
                cur.execute("""
                    INSERT INTO "HallsTables" (id, data)
                    VALUES (%s, %s::jsonb)
                    ON CONFLICT (id) DO UPDATE
                    SET data = EXCLUDED.data,
                        updated_at = NOW()
                """, (table_id, table_json))
                
                conn.commit()
                
                return {
                    "success": True,
                    "message": "تم تحديث الطاولة بنجاح"
                }
                
    except Exception as e:
        logger.error(f"Error updating table: {e}")
        raise HTTPException(status_code=500, detail=str(e))

@app.post("/hall")
async def create_hall(hall_data: HallModel, _user: dict = Depends(get_current_user)):
    try:
        import time
        hall_id = hall_data.id if hall_data.id else str(int(time.time() * 1000))
        
        hall_json = json.dumps({
            "id": hall_id,
            "name": hall_data.name,
            "posId": hall_data.posId,
            "posManagerId": hall_data.posManagerId,
            "isSync": hall_data.isSync
        }, ensure_ascii=False)
        
        with get_connection() as conn:
            with conn.cursor() as cur:
                cur.execute("""
                    INSERT INTO "Halls" (id, data)
                    VALUES (%s, %s::jsonb)
                    ON CONFLICT (id) DO UPDATE
                    SET data = EXCLUDED.data,
                        updated_at = NOW()
                """, (hall_id, hall_json))
                
                conn.commit()
                
                return {
                    "success": True,
                    "id": hall_id,
                    "message": "تم إنشاء القاعة بنجاح"
                }
                
    except Exception as e:
        logger.error(f"Error creating hall: {e}")
        raise HTTPException(status_code=500, detail=str(e))

@app.post("/api/reports/material_movement")
async def get_material_movement_report(request: MaterialMovementRequest, _user: dict = Depends(get_current_user)):
    try:
        with get_connection() as conn:
            with conn.cursor(cursor_factory=extras.RealDictCursor) as cur:
                
                cur.execute("""
                    SELECT 
                        category_id,
                        category_name,
                        opening_balance,
                        add_from_voucher,
                        add_from_return_invoice,
                        add_from_cancel,
                        out_from_sale,
                        out_from_voucher,
                        out_from_supplier_return,
                        out_from_detective,
                        closing_balance
                    FROM get_material_movement_report(
                        %s::text,
                        %s::text,
                        %s::text,
                        %s::text
                    )
                """, (
                    request.session_id,
                    request.category_id,
                    request.main_item_id,
                    request.sub_item_id
                ))
                
                results = cur.fetchall()
                
                return {
                    "success": True,
                    "data": results,
                    "count": len(results)
                }
                
    except Exception as e:
        logger.error(f"Error getting material movement report: {e}")
        raise HTTPException(status_code=500, detail=str(e))

@app.post("/api/reports/material_movement_by_date")
async def get_material_movement_by_date(request: MaterialMovementRequest, _user: dict = Depends(get_current_user)):
    try:
        with get_connection() as conn:
            with conn.cursor(cursor_factory=extras.RealDictCursor) as cur:
                
                cur.execute("""
                    WITH movement_summary AS (
                        SELECT 
                            ct.data->>'categoryId' as category_id,
                            MAX(c.data->>'ar_name') as category_name,
                            
                            SUM(CASE 
                                WHEN (ct.data->>'transType') = '1' AND (ct.data->>'transFrom') = '1' 
                                THEN (ct.data->>'quantityAfter')::numeric - (ct.data->>'quantityBefore')::numeric
                                ELSE 0 
                            END) as add_from_voucher,
                            
                            SUM(CASE 
                                WHEN (ct.data->>'transType') = '1' AND (ct.data->>'transFrom') = '2' 
                                THEN (ct.data->>'quantityAfter')::numeric - (ct.data->>'quantityBefore')::numeric
                                ELSE 0 
                            END) as add_from_return_invoice,
                            
                            SUM(CASE 
                                WHEN (ct.data->>'transType') = '1' AND (ct.data->>'transFrom') = '3' 
                                THEN (ct.data->>'quantityAfter')::numeric - (ct.data->>'quantityBefore')::numeric
                                ELSE 0 
                            END) as add_from_cancel,
                            
                            SUM(CASE 
                                WHEN (ct.data->>'transType') = '2' AND (ct.data->>'transFrom') = '4' 
                                THEN (ct.data->>'quantityBefore')::numeric - (ct.data->>'quantityAfter')::numeric
                                ELSE 0 
                            END) as out_from_sale,
                            
                            SUM(CASE 
                                WHEN (ct.data->>'transType') = '2' AND (ct.data->>'transFrom') = '5' 
                                THEN (ct.data->>'quantityBefore')::numeric - (ct.data->>'quantityAfter')::numeric
                                ELSE 0 
                            END) as out_from_voucher,
                            
                            SUM(CASE 
                                WHEN (ct.data->>'transType') = '2' AND (ct.data->>'transFrom') = '6' 
                                THEN (ct.data->>'quantityBefore')::numeric - (ct.data->>'quantityAfter')::numeric
                                ELSE 0 
                            END) as out_from_supplier_return,
                            
                            SUM(CASE 
                                WHEN (ct.data->>'transType') = '2' AND (ct.data->>'transFrom') = '7' 
                                THEN (ct.data->>'quantityBefore')::numeric - (ct.data->>'quantityAfter')::numeric
                                ELSE 0 
                            END) as out_from_detective
                            
                        FROM "CategoryTransAction" ct
                        LEFT JOIN "Categories" c ON c.id = ct.data->>'categoryId'
                        WHERE 1=1
                            AND (request.from_date IS NULL OR (ct.data->>'date')::bigint >= request.from_date)
                            AND (request.to_date IS NULL OR (ct.data->>'date')::bigint <= request.to_date)
                            AND (request.category_id IS NULL OR (ct.data->>'categoryId') = request.category_id)
                            AND (request.main_item_id IS NULL OR (ct.data->>'mainItemId') = request.main_item_id)
                            AND (request.sub_item_id IS NULL OR (ct.data->>'subItemId') = request.sub_item_id)
                        GROUP BY (ct.data->>'categoryId')
                    )
                    SELECT 
                        category_id,
                        category_name,
                        COALESCE(add_from_voucher, 0) as add_from_voucher,
                        COALESCE(add_from_return_invoice, 0) as add_from_return_invoice,
                        COALESCE(add_from_cancel, 0) as add_from_cancel,
                        COALESCE(out_from_sale, 0) as out_from_sale,
                        COALESCE(out_from_voucher, 0) as out_from_voucher,
                        COALESCE(out_from_supplier_return, 0) as out_from_supplier_return,
                        COALESCE(out_from_detective, 0) as out_from_detective,
                        COALESCE(add_from_voucher, 0) + 
                        COALESCE(add_from_return_invoice, 0) + 
                        COALESCE(add_from_cancel, 0) -
                        (COALESCE(out_from_sale, 0) + 
                         COALESCE(out_from_voucher, 0) + 
                         COALESCE(out_from_supplier_return, 0) + 
                         COALESCE(out_from_detective, 0)) as net_movement
                    FROM movement_summary
                    ORDER BY category_name
                """, {
                    "from_date": request.from_date,
                    "to_date": request.to_date,
                    "category_id": request.category_id,
                    "main_item_id": request.main_item_id,
                    "sub_item_id": request.sub_item_id
                })
                
                results = cur.fetchall()
                
                return {
                    "success": True,
                    "data": results,
                    "count": len(results)
                }
                
    except Exception as e:
        logger.error(f"Error getting material movement by date: {e}")
        raise HTTPException(status_code=500, detail=str(e))

@app.post("/api/customers/with_balance")
async def get_customers_with_balance(request: dict, _user: dict = Depends(get_current_user)):
    try:
        pos_id = request.get('posId')
        search_term = request.get('searchTerm')
        limit = request.get('limit', 200000)
        offset = request.get('offset', 0)
        
        with get_connection() as conn:
            with conn.cursor() as cur:
                cur.execute("""
                    SELECT get_all_customers_with_balance(%s, %s, %s, %s)
                """, (pos_id, search_term, limit, offset))
                
                result = cur.fetchone()[0]
                
                if isinstance(result, dict):
                    return result
                else:
                    return json.loads(result)
                
    except Exception as e:
        logger.error(f"Error getting customers with balance: {e}")
        raise HTTPException(status_code=500, detail=str(e))



@app.get("/api/sales_report")
async def get_sales_report(
    pos_manager_id: Optional[str] = None,
    pos_id: Optional[str] = None,
    user_id: Optional[str] = None,
    date_from: Optional[int] = None,
    date_to: Optional[int] = None,
    _user: dict = Depends(get_current_user),
):
    conn = get_connection()
    cur = conn.cursor()

    cur.execute(
        """
        SELECT *
        FROM public.get_sales_report(
            %s,
            %s,
            %s,
            %s,
            %s
        );
        """,
        (
            pos_manager_id,
            pos_id,
            user_id,
            date_from,
            date_to,
        ),
    )

    columns = [desc[0] for desc in cur.description]
    rows = cur.fetchall()

    result = [dict(zip(columns, row)) for row in rows]

    cur.close()
    conn.close()

    return result

@app.get("/api/users")
async def get_users( ):
    conn = get_connection()
    cur = conn.cursor()

    cur.execute(
        """
        SELECT data->>'id' as id,
               data->>'name' as name
        FROM "Users"
        """
    )

    columns = [desc[0] for desc in cur.description]
    rows = cur.fetchall()

    result = [dict(zip(columns, row)) for row in rows]

    cur.close()
    conn.close()

    return result

@app.get("/time_at_milliseconds")
async def get_customers_time_at_milliseconds():
    return {
        "time_at_milliseconds": int(datetime.now().timestamp()*1000 ),
        "time" : datetime.now().strftime("%Y-%m-%d %H:%M:%S")
        }
@app.get("/")
async def root():
    return {"message": "HiveFire PostgreSQL Backend is running"}

from contextlib import closing
"""Atomic approval for stock transfers stored in the local POS database."""
from copy import deepcopy
from decimal import Decimal
from math import isfinite
from time import time_ns

from fastapi import BackgroundTasks, Depends, HTTPException
from psycopg2 import errors, sql
from psycopg2.extras import Json
from pydantic import BaseModel


class TransferApproval(BaseModel):
    voucher_id: str
    manager_id: str
    branch_id: str
    user_id: str
    user_name: str
    session_id: str


def _conflict(message):
    raise HTTPException(status_code=409, detail=message)


def _number(value, *, positive=False):
    try:
        number = float(value)
    except (TypeError, ValueError, OverflowError):
        _conflict("قيمة رقمية غير صالحة في سند التحويل أو المخزون.")
    if not isfinite(number) or (positive and number <= 0):
        _conflict("قيمة رقمية غير صالحة في سند التحويل أو المخزون.")
    return number


def _balance(entries):
    return _number(sum(_number(entry["count"]) for entry in entries))


def _deduct(entries, quantity):
    while len(entries) > 1 and quantity >= _number(entries[0]["count"]):
        quantity -= _number(entries.pop(0)["count"])
        if quantity == 0:
            return
    if not entries:
        entries.append({"count": 0})
    entries[0]["count"] = _number(_number(entries[0]["count"]) - quantity)


def _transfer_cost(category, quantity):
    fallback = _number(category.get("purchasePrice") or 0)
    remaining = quantity
    cost = 0
    for lot in category.get("entryVouchers") or []:
        taken = min(remaining, max(0, _number(lot.get("count", 0))))
        if taken:
            price = _number(lot.get("price") or 0)
            cost += taken * (price if price > 0 else fallback)
            remaining -= taken
        if remaining <= 0:
            break
    return cost + remaining * fallback


def _refresh_transfer_recipe_costs(cur, changes, manager_id, received):
    if not received:
        return
    cur.execute(
        """SELECT id, data FROM "Categories" c
           WHERE c.data->>'posManagerId' = %s AND c.data->>'categoryType' = '5'
             AND EXISTS (
                 SELECT 1 FROM jsonb_array_elements(
                    CASE WHEN jsonb_typeof(c.data->'productionEquation') = 'array'
                         THEN c.data->'productionEquation' ELSE '[]'::jsonb END
                 ) ingredient WHERE ingredient->>'categoryId' = ANY(%s)
             )
           ORDER BY id FOR UPDATE""",
        (manager_id, sorted(received)),
    )
    for category_id, recipe in cur.fetchall():
        updated = deepcopy(recipe)
        matching = [
            (ingredient, received[ingredient["categoryId"]])
            for ingredient in updated["productionEquation"]
            if ingredient.get("categoryId") in received
            and received[ingredient["categoryId"]]["posId"] == recipe.get("posId")
        ]
        if not matching:
            continue
        for ingredient, material in matching:
            ingredient["purchasePrice"] = material.get("purchasePrice", 0)
        updated["purchasePrice"] = sum(
            _number(ingredient.get("purchasePrice") or 0) *
            _number(ingredient.get("count") or 0)
            for ingredient in updated["productionEquation"]
        )
        if updated != recipe:
            _store(cur, changes, "Categories", category_id, updated, recipe)


def _voucher_item(line, category_id, name, quantity, is_package):
    return {
        "categoryId": category_id,
        "categoryName": name,
        "count": quantity,
        "price": _number(line.get("price", 0)),
        "discount": _number(line.get("discount", 0)),
        "expireDate": line.get("expireDate", 0),
        "productionDate": line.get("productionDate", 0),
        "isPackage": is_package,
    }


def _lock(cur, collection, document_id):
    cur.execute(
        sql.SQL("SELECT data FROM {} WHERE id = %s FOR UPDATE").format(
            sql.Identifier(collection)
        ),
        (document_id,),
    )
    row = cur.fetchone()
    return row[0] if row else None


def _store(cur, changes, collection, document_id, data, old=None):
    cur.execute(
        sql.SQL(
            "INSERT INTO {} (id, data) VALUES (%s, %s) "
            "ON CONFLICT (id) DO UPDATE SET data = EXCLUDED.data, "
            "updated_at = CURRENT_TIMESTAMP"
        ).format(sql.Identifier(collection)),
        (document_id, Json(data)),
    )
    changes.append((collection, document_id, data, old))


def next_queue_id(cur, now):
    # Both the ordinary producer and the transfer must allocate under this lock.
    cur.execute("SELECT to_regprocedure('public.warehouse_next_queue_id(bigint)')")
    if cur.fetchone()[0] is not None:
        cur.execute("SELECT public.warehouse_next_queue_id(%s)", (now,))
        return cur.fetchone()[0]

    # Preserve queueing on installations that have yet to apply the SQL update.
    cur.execute("LOCK TABLE task_queue IN SHARE ROW EXCLUSIVE MODE")
    cur.execute("SELECT COALESCE(MAX(id), 0) FROM task_queue")
    return max(now, cur.fetchone()[0] + 1)


def _queue(cur, changes, request, now, *, warehouse_sync=True):
    first = next_queue_id(cur, now)
    cur.executemany(
        """INSERT INTO task_queue
           (id, actiontype, collection, doc_id, data, old_data, createdat,
            issynced, m_id, p_id, user_id)
           VALUES (%s, %s, %s, %s, %s, %s, CURRENT_TIMESTAMP, FALSE, %s, %s, %s)""",
        [
            (first + offset, "update" if old is not None else "set",
             collection, document_id, Json({**data, "warehouseSync": True} if warehouse_sync else data),
             Json(old) if old is not None else None,
             request.manager_id, data.get("posId", request.branch_id), request.user_id)
            for offset, (collection, document_id, data, old) in enumerate(changes)
        ],
    )


def _approve(cur, request):
    voucher_id = request.voucher_id
    voucher = _lock(cur, "StockVouchers", voucher_id)
    if not voucher or voucher.get("voucherType") != "5" or (
        voucher.get("posManagerId"), voucher.get("posId")
    ) != (request.manager_id, request.branch_id):
        raise HTTPException(status_code=404, detail="سند التحويل غير موجود.")
    if voucher.get("approved") is True:
        return []
    if voucher.get("transferMovementStarted") is True:
        _conflict("يوجد اعتماد سابق غير مكتمل. راجع حركات السند أولاً.")

    lines = voucher.get("transferItems") or []
    source_id, target_id = voucher.get("stockId"), voucher.get("toStockId")
    if not lines or not source_id or not target_id or source_id == target_id:
        _conflict("حدد مستودعين مختلفين وبنوداً للتحويل.")
    stocks = {}
    for stock_id in sorted((source_id, target_id)):
        stock = _lock(cur, "Stocks", stock_id)
        name = voucher.get("stockName" if stock_id == source_id else "toStockName") or stock_id
        if not stock:
            _conflict(f"مستودع «{name}» لم يصل لهذا السيرفر بعد. انتظر المزامنة ثم أعد اعتماد السند.")
        if stock.get("posManagerId") != request.manager_id or not stock.get("posId"):
            _conflict(f"مستودع «{name}» غير مرتبط بأحد فروع هذا المتجر.")
        stocks[stock_id] = stock

    # Lock the referenced categories plus recipe ingredients before reading balances.
    expected_stocks = {}
    item_labels = {}
    for line in lines:
        for role, stock_id in (("source", source_id), ("target", target_id)):
            category_id = line.get(f"{role}CategoryId")
            if not category_id or expected_stocks.setdefault(category_id, stock_id) != stock_id:
                _conflict("توزيع المواد على المستودعات غير صالح.")
            name = line.get(f"{role}CategoryName") or category_id
            label = "مادة المصدر" if role == "source" else "مادة الهدف"
            item_labels[category_id] = f"{label} «{name}»"

    cur.execute(
        'SELECT id, data FROM "Categories" WHERE id = ANY(%s) ORDER BY id',
        (sorted(expected_stocks),),
    )
    initial = dict(cur.fetchall())
    for category_id, category in initial.items():
        if (category.get("stockId"), category.get("categoryType"), category.get("posManagerId")) == (
            source_id, "5", request.manager_id
        ):
            recipe_name = category.get("ar_name") or category_id
            for component in category.get("productionEquation") or []:
                component_id = component.get("categoryId")
                component_name = component.get("categoryName") or component_id or "بدون معرّف"
                label = f"مكوّن «{component_name}» في وصفة «{recipe_name}»"
                if not component_id or expected_stocks.setdefault(component_id, source_id) != source_id:
                    _conflict(f"{label} غير مرتبط بمستودع المصدر.")
                item_labels.setdefault(component_id, label)
    categories = {}
    for category_id, stock_id in sorted(expected_stocks.items()):
        category = _lock(cur, "Categories", category_id)
        stock = stocks[stock_id]
        label = item_labels[category_id]
        warehouse = stock.get("name") or stock_id
        if not category or category.get("posManagerId") != request.manager_id:
            _conflict(f"{label} غير موجود في بيانات هذا المتجر.")
        if category.get("stockId") != stock_id:
            _conflict(f"{label} مرتبط بمستودع مختلف عن «{warehouse}».")
        if category.get("posId") != stock["posId"]:
            _conflict(f"{label} مرتبط بفرع مختلف عن فرع مستودع «{warehouse}».")
        if category_id in initial and category.get("productionEquation") != initial[category_id].get("productionEquation"):
            _conflict("تغيرت وصفة إنتاج أثناء الاعتماد. أعد المحاولة.")
        categories[category_id] = category

    now = time_ns() // 1_000_000
    owner = {
        "posManagerId": request.manager_id, "m_id": request.manager_id,
        "posId": request.branch_id, "p_id": request.branch_id,
        "userId": request.user_id, "uid": request.user_id,
        "userName": request.user_name, "uname": request.user_name,
        "sessionId": request.session_id, "udate": now,
    }
    originals = deepcopy(categories)
    movements = []
    outgoing, incoming = [], []
    received = {}

    def move(category_id, quantity, name, entries_in=None, reason="5", preserve_cost=False):
        category = categories[category_id]
        entries = category.setdefault("entryVouchers", [])
        before = _balance(entries)
        consumed = []
        if entries_in is None and preserve_cost:
            consumed = _consume_production_lots(category, Decimal(str(quantity)))
        elif entries_in is None:
            _deduct(entries, quantity)
        elif preserve_cost:
            if any(_number(lot.get("count")) < 0 for lot in entries):
                _conflict("سوّ الرصيد السالب في المستودع الهدف قبل تحويل دفعة إنتاج.")
            entries.extend(entries_in)
            category["tracksProductionLots"] = True
        else:
            entry = entries_in[0]
            if before < 0:
                entries.clear()
                entry = {**entry, "count": _number(before + quantity)}
            if entry["count"] != 0:
                entries.append(entry)
        after = _balance(category["entryVouchers"])
        if preserve_cost or entries_in is not None:
            _update_production_purchase_price(category)
        if entries_in is not None:
            received[category_id] = category
        movement_id = f"{voucher_id}-transfer-{len(movements)}"
        movements.append({
            **owner, "id": movement_id, "date": now,
            "posId": category["posId"], "p_id": category["posId"],
            "categoryId": category_id, "categoryName": name,
            "stockId": category["stockId"], "transferId": voucher_id,
            "mainItemId": category.get("mainItemId", ""),
            "subItemId": category.get("subItemId", ""),
            "quantityBefore": before, "quantityAfter": after,
            "quantity": abs(after - before),
            "transType": "1" if entries_in is not None else "2",
            "transFrom": reason,
        })
        if preserve_cost:
            movements[-1]["transferLots"] = consumed if entries_in is None else entries_in
        return consumed

    for line in lines:
        source, target = line["sourceCategoryId"], line["targetCategoryId"]
        count = _number(line.get("quantity"), positive=True)
        is_package = line.get("isPackage") is True
        units = count
        if is_package:
            units = _number(count * _number(categories[source].get("packageItemsQuantity", 1), positive=True), positive=True)
        source_name, target_name = line.get("sourceCategoryName", ""), line.get("targetCategoryName", "")
        outgoing.append(_voucher_item(line, source, source_name, count, is_package))
        incoming.append(_voucher_item(line, target, target_name, units, False))
        if categories[source].get("categoryType") == "5":
            components = categories[source].get("productionEquation") or []
            if not components:
                _conflict("وصفة إنتاج المادة المحوّلة فارغة.")
            cost = 0
            for component in components:
                component_id = component["categoryId"]
                amount = _number(units * _number(component.get("count", 1), positive=True), positive=True)
                name = categories[component_id].get("ar_name", "")
                cost += _transfer_cost(categories[component_id], amount)
                move(component_id, amount, name, reason="4")
        else:
            original = originals[source]
            preserve_cost = original.get("tracksProductionLots") is True or any(
                lot.get("productionId") for lot in original.get("entryVouchers") or []
            )
            if preserve_cost:
                taken = move(source, units, source_name, preserve_cost=True)
                transfer_lots = [
                    {**lot, "categoryId": target, "categoryName": target_name,
                     "isPackage": False, "transferId": voucher_id}
                    for lot in taken
                ]
                cost = sum(lot["count"] * lot["price"] for lot in taken)
                outgoing[-1].update(price=cost / count, transferLots=taken)
                incoming[-1].update(price=cost / units, transferLots=transfer_lots)
                move(target, units, target_name, entries_in=transfer_lots,
                     reason="1", preserve_cost=True)
                continue
            cost = _transfer_cost(categories[source], units)
            move(source, units, source_name)
        outgoing[-1]["price"] = cost / count
        incoming[-1]["price"] = cost / units
        move(target, units, target_name, entries_in=[incoming[-1]], reason="1")

    changes = []
    for category_id, category in categories.items():
        if category != originals[category_id]:
            _store(cur, changes, "Categories", category_id, category, originals[category_id])
    _refresh_transfer_recipe_costs(cur, changes, request.manager_id, received)
    for movement in movements:
        _store(cur, changes, "CategoryTransAction", movement["id"], movement)

    branch_ids = {stock["posId"] for stock in stocks.values()}
    settings = {branch_id: _lock(cur, "POS_settings", branch_id)
                for branch_id in sorted(branch_ids)}
    # A branch whose settings have not arrived is numbered from its saved
    # vouchers. Its own settings are never invented here.
    next_settings = {branch_id: dict(value or {}) for branch_id, value in settings.items()}

    for kind, stock_id, items, note in (
        ("2", source_id, outgoing, f"تحويل إلى {stocks[target_id].get('name', '')}"),
        ("1", target_id, incoming, f"تحويل من {stocks[source_id].get('name', '')}"),
    ):
        child_id = f"{voucher_id}-{kind}"
        if _lock(cur, "StockVouchers", child_id):
            _conflict("يوجد سند مرتبط من محاولة سابقة. راجع حركات التحويل.")
        branch_id = stocks[stock_id]["posId"]
        counter = "entryVoucherCount" if kind == "1" else "releaseVoucherCount"
        number = max(1, int(_number(next_settings[branch_id].get(counter, 1))))
        if settings[branch_id] is None:
            cur.execute(
                """SELECT COALESCE(MAX((data->>'billNo')::bigint), 0) + 1 FROM "StockVouchers"
                   WHERE data->>'posId' = %s AND data->>'posManagerId' = %s
                     AND data->>'voucherType' = %s AND data->>'billNo' ~ '^[0-9]{1,15}$'""",
                (branch_id, request.manager_id, kind),
            )
            number = cur.fetchone()[0]
        next_settings[branch_id][counter] = number + 1
        _store(cur, changes, "StockVouchers", child_id, {
            **owner, "id": child_id, "transferId": voucher_id, "voucherType": kind,
            "stockId": stock_id, "stockName": stocks[stock_id].get("name", ""),
            "posId": stocks[stock_id]["posId"], "p_id": stocks[stock_id]["posId"],
            "approved": True, "quantitiesAddedToStock": True, "invoiceItems": items,
            "date": now, "lastUpdateDate": now, "note": note, "billNo": str(number),
            "createdByUserId": request.user_id, "createdByUserName": request.user_name,
            "lastUpdateByUserId": request.user_id, "lastUpdateByUserName": request.user_name,
        })
    for branch_id, updated in next_settings.items():
        if settings[branch_id] is None:
            continue
        _store(cur, changes, "POS_settings", branch_id,
               {**updated, "posId": branch_id, "p_id": branch_id}, settings[branch_id])

    approved = {
        **voucher, "approved": True, "transferMovementStarted": False,
        "lastUpdateDate": now, "udate": now,
        "lastUpdateByUserId": request.user_id, "lastUpdateByUserName": request.user_name,
    }
    _store(cur, changes, "StockVouchers", voucher_id, approved, voucher)
    _queue(cur, changes, request, now)
    return changes


class StockCountPreview(BaseModel):
    category_id: str
    manager_id: str
    branch_id: str
    user_id: str


class StockCountApproval(StockCountPreview):
    count_id: str
    version: str
    counted: float
    note: str
    session_id: str
    user_name: str = ""


def _is_store_admin(cur, request, permissions):
    """An admin works in every branch of their own store, not only the home one."""
    if (not permissions or permissions.get("admin") is not True
            or not request.manager_id or permissions.get("m_id") != request.manager_id):
        return False
    if permissions.get("p_id") == request.branch_id:
        return True
    cur.execute(
        'SELECT 1 FROM "PointOfSales" WHERE id = %s AND data->>\'posAdminManagerId\' = %s',
        (request.branch_id, request.manager_id),
    )
    return cur.fetchone() is not None


def _require_branch_admin(cur, request):
    permissions = _lock(cur, "UsersPermissions", request.user_id)
    if not _is_store_admin(cur, request, permissions):
        raise HTTPException(status_code=403, detail="هذه العملية متاحة لمدير الفرع.")


def _count_category(cur, request, lock=False):
    _require_branch_admin(cur, request)
    query = (
        'SELECT data, md5(data::text) FROM "Categories" '
        "WHERE id = %s AND data->>'posManagerId' = %s AND data->>'posId' = %s"
    )
    cur.execute(query + (" FOR UPDATE" if lock else ""),
                (request.category_id, request.manager_id, request.branch_id))
    row = cur.fetchone()
    if not row:
        raise HTTPException(status_code=404, detail="المادة غير موجودة في هذا الفرع.")
    category, version = row
    if category.get("categoryType") in ("0", "1", "5"):
        _conflict("الجرد متاح للمواد ذات الرصيد المباشر في المستودع.")
    return category, version


def _approve_stock_count(cur, request):
    from uuid import UUID

    try:
        count_id = str(UUID(request.count_id))
    except (ValueError, AttributeError):
        _conflict("معرف الجرد غير صالح.")
    counted = _number(request.counted)
    note = request.note.strip()
    if counted < 0 or counted != round(counted, 3) or not note or len(note) > 250:
        _conflict("أدخل كمية غير سالبة بثلاث منازل عشرية كحد أقصى وسبب التسوية.")
    category, version = _count_category(cur, request, lock=True)
    previous = _lock(cur, "WarehouseStockCounts", count_id)
    if previous:
        if all(previous.get(key) == value for key, value in {
            "categoryId": request.category_id, "posManagerId": request.manager_id,
            "posId": request.branch_id, "userId": request.user_id,
            "quantityAfter": counted, "note": note,
        }.items()):
            return previous, []
        _conflict("معرف الجرد مستخدم في تسوية أخرى.")
    if request.version != version:
        _conflict("تغيّر سجل المادة بعد فتح الجرد. حدّث الرصيد وراجع الكمية قبل الاعتماد.")

    before = _balance(category.get("entryVouchers") or [])
    difference = _number(counted - before)
    now = time_ns() // 1_000_000
    record = {
        "id": count_id, "date": now, "udate": now,
        "categoryId": request.category_id, "categoryName": category.get("ar_name", ""),
        "mainItemId": category.get("mainItemId", ""), "subItemId": category.get("subItemId", ""),
        "stockId": category.get("stockId", ""), "note": note,
        "quantityBefore": before, "quantityAfter": counted,
        "quantity": abs(difference),
        "posId": request.branch_id, "posManagerId": request.manager_id,
        "p_id": request.branch_id, "m_id": request.manager_id,
        "userId": request.user_id, "uid": request.user_id,
        "userName": request.user_name, "uname": request.user_name,
        "sessionId": request.session_id,
    }
    changes = []
    # Insert without upsert so a duplicate ID from a second category rolls back.
    cur.execute('INSERT INTO "WarehouseStockCounts" (id, data) VALUES (%s, %s) ON CONFLICT DO NOTHING',
                (count_id, Json(record)))
    if not cur.rowcount:
        _conflict("معرف الجرد مستخدم في تسوية أخرى.")
    changes.append(("WarehouseStockCounts", count_id, record, None))
    if difference:
        original = deepcopy(category)
        entries = category.get("entryVouchers") or []
        if difference < 0:
            _deduct(entries, -difference)
        else:
            if before < 0:
                entries.clear()
            added = counted if before < 0 else difference
            if added:
                entries.append({"count": added, "price": _number(category.get("purchasePrice", 0)),
                                "categoryId": request.category_id,
                                "categoryName": record["categoryName"], "isPackage": False})
        category["entryVouchers"] = entries
        _store(cur, changes, "Categories", request.category_id, category, original)
        _store(cur, changes, "CategoryTransAction", count_id, {
            **record, "transFrom": "8", "transType": "1" if difference > 0 else "2",
        })
    _queue(cur, changes, request, now)
    return record, changes


def _consume_production_lots(category, quantity):
    entries = category.get("entryVouchers") or []
    if any(_number(lot.get("count")) < 0 for lot in entries):
        _conflict("سوّ الرصيد السالب للمادة قبل اعتماد الإنتاج.")
    pending = quantity
    consumed, remaining = [], []
    for lot in entries:
        available = Decimal(str(lot["count"]))
        taken = min(pending, available)
        if taken:
            price = Decimal(str(_number(lot.get("price"), positive=True)))
            consumed.append({**lot, "count": float(taken), "price": float(price)})
            pending -= taken
        if available > taken:
            remaining.append({**lot, "count": float(available - taken)})
    if pending:
        _conflict(f"كمية غير كافية للإنتاج: {category.get('ar_name', '')}")
    category["entryVouchers"] = remaining
    return consumed


def _update_production_purchase_price(category):
    remaining = [lot for lot in category["entryVouchers"] if _number(lot["count"]) > 0]
    balance = _balance(remaining)
    if balance and all(lot.get("price") is not None for lot in remaining):
        category["purchasePrice"] = sum(
            _number(lot.get("price", 0)) * _number(lot["count"]) for lot in remaining
        ) / balance
    return balance


class RecipeRelease(TransferApproval):
    voucher: dict


def _approve_recipe_release(cur, request):
    voucher = request.voucher
    stock_id = voucher.get("stockId")
    lines = voucher.get("invoiceItems") or []
    if not request.voucher_id or not stock_id or not lines:
        _conflict("حدد مستودع الإخراج والمواد.")
    cur.execute("SELECT pg_advisory_xact_lock(hashtextextended(%s, 0))",
                ("warehouse-release:" + request.voucher_id,))
    previous = _lock(cur, "StockVouchers", request.voucher_id)
    if previous:
        if (previous.get("posManagerId"), previous.get("posId"), previous.get("voucherType")) != (
            request.manager_id, request.branch_id, "2"
        ):
            _conflict("سند الإخراج خارج نطاق الفرع.")
        if previous.get("approved") is True:
            if previous.get("recipeIssues") is not None:
                return previous, []
            _conflict("سند الإخراج معتمد مسبقًا.")
    stock = _lock(cur, "Stocks", stock_id)
    if not stock or (stock.get("posManagerId"), stock.get("posId")) != (
        request.manager_id, request.branch_id
    ):
        _conflict("مستودع الإخراج غير موجود في هذا الفرع.")

    cur.execute(
        """SELECT id, data FROM "Categories"
           WHERE data->>'posManagerId'=%s AND data->>'posId'=%s AND data->>'stockId'=%s""",
        (request.manager_id, request.branch_id, stock_id),
    )
    originals = dict(cur.fetchall())
    forms, used_ids = [], set()

    def expand(category_id, quantity, parents):
        if category_id in parents or len(parents) >= 20:
            _conflict("معادلة الإنتاج مترابطة بشكل دائري أو تتجاوز الحد المسموح.")
        used_ids.add(category_id)
        category = originals.get(category_id)
        if not category:
            _conflict("إحدى مواد السند أو مكوّناته غير موجودة في مستودع الإخراج.")
        if category.get("categoryType") != "5":
            return [(category_id, quantity)]
        components = category.get("productionEquation") or []
        if not components:
            _conflict("معادلة الإنتاج فارغة.")
        return [
            part
            for component in components
            for part in expand(
                component.get("categoryId"),
                quantity * Decimal(str(_number(component.get("count"), positive=True))),
                parents + (category_id,),
            )
        ]

    for line in lines:
        category_id = line.get("categoryId")
        category = originals.get(category_id)
        if not category:
            _conflict("إحدى مواد السند غير موجودة في مستودع الإخراج.")
        quantity = Decimal(str(_number(line.get("count"), positive=True)))
        recipe = category.get("categoryType") == "5"
        if line.get("isPackage") and not recipe:
            quantity *= Decimal(str(_number(category.get("packageItemsQuantity"), positive=True)))
        forms.append((category_id, recipe, expand(category_id, quantity, ())))
    if not any(recipe for _, recipe, _ in forms):
        _conflict("السند لا يحتوي على معادلة إنتاج.")

    # Validate the definitions observed during expansion under row locks.
    categories = {}
    for category_id in sorted(used_ids):
        current = _lock(cur, "Categories", category_id)
        if current != originals[category_id]:
            _conflict("تغيّر المخزون أو الوصفة أثناء الاعتماد. أعد فتح السند.")
        categories[category_id] = current

    settings = _lock(cur, "POS_settings", request.branch_id)
    if settings is None:
        _conflict("إعدادات الفرع غير موجودة.")
    now = time_ns() // 1_000_000
    changes, issues = [], []
    for index, (recipe_id, recipe, parts) in enumerate(forms):
        for category_id, quantity in parts:
            category = categories[category_id]
            entries = category.get("entryVouchers") or []
            before = _balance(entries)
            if recipe:
                lots = _consume_production_lots(category, quantity)
                _update_production_purchase_price(category)
                issues.append({
                    "line": index, "recipeId": recipe_id, "categoryId": category_id,
                    "quantity": float(quantity), "lots": lots,
                    "cost": sum(lot["count"] * lot["price"] for lot in lots),
                })
            else:
                _deduct(entries, float(quantity))
                category["entryVouchers"] = entries
            movement_id = f"{request.voucher_id}-release-{len(changes)}"
            _store(cur, changes, "CategoryTransAction", movement_id, {
                "id": movement_id, "date": now, "releaseVoucherId": request.voucher_id,
                "recipeId": recipe_id if recipe else None,
                "posId": request.branch_id, "posManagerId": request.manager_id,
                "categoryId": category_id, "categoryName": category.get("ar_name", ""),
                "stockId": stock_id, "quantityBefore": before,
                "quantityAfter": _balance(category["entryVouchers"]), "quantity": float(quantity),
                "transType": "2", "transFrom": "5",
            })
    for category_id, category in categories.items():
        if category != originals[category_id]:
            _store(cur, changes, "Categories", category_id, category, originals[category_id])

    number = previous.get("billNo") if previous else None
    if not number:
        number = str(max(1, int(_number(settings.get("releaseVoucherCount", 1)))))
        updated_settings = {**settings, "releaseVoucherCount": int(number) + 1}
        _store(cur, changes, "POS_settings", request.branch_id, updated_settings, settings)
    record = {
        **voucher, "id": request.voucher_id, "posId": request.branch_id, "p_id": request.branch_id,
        "posManagerId": request.manager_id, "m_id": request.manager_id,
        "voucherType": "2", "approved": True, "quantitiesAddedToStock": True,
        "billNo": number, "lastUpdateDate": now, "recipeIssues": issues,
        "recipeCost": sum(issue["cost"] for issue in issues),
    }
    _store(cur, changes, "StockVouchers", request.voucher_id, record, previous)
    _queue(cur, changes, request, now)
    return record, changes


class VoucherApproval(TransferApproval):
    voucher: dict
    purchase_invoice_id: str = ""


# النوع: عدّاد الترقيم، نوع الحركة، مصدر الحركة
_VOUCHER_RULES = {
    "1": ("entryVoucherCount", "1", "1"),
    "2": ("releaseVoucherCount", "2", "5"),
    "3": ("defectiveVoucherCount", "2", "7"),
    "4": ("changeVoucherCount", None, None),
}


def _units(value):
    # Keep piece totals exact: 3 boxes of 0.1 must not become 0.30000000000000004.
    return _number(round(value, 6))


def _add_lot(category, quantity, lot):
    """Add units after settling any negative balance."""
    entries = category.get("entryVouchers") or []
    before = _balance(entries)
    if before < 0:
        entries = []
        quantity = _units(before + quantity)
    if quantity:
        entries.append({**lot, "count": quantity})
    category["entryVouchers"] = entries


def _take_lots(category, quantity, voucher_id=None):
    """FIFO deduction that may go negative; returns the priced lots it consumed."""
    entries = category.get("entryVouchers") or []
    fallback = _number(category.get("purchasePrice") or 0)
    pending, consumed = quantity, []
    # When reversing a voucher, its own remaining units leave first.
    ordered = sorted(
        range(len(entries)),
        key=lambda index: voucher_id is None or entries[index].get("voucherId") != voucher_id,
    )
    for index in ordered:
        taken = min(pending, max(0, _number(entries[index].get("count", 0))))
        if taken <= 0:
            continue
        price = entries[index].get("price")
        consumed.append({**entries[index], "count": taken,
                         "price": fallback if price is None else _number(price)})
        entries[index]["count"] = _units(_number(entries[index]["count"]) - taken)
        pending = _units(pending - taken)
        if pending <= 0:
            break
    remaining = [lot for lot in entries if _number(lot.get("count", 0)) != 0]
    if pending > 0:
        short = {"count": pending, "price": fallback, "isPackage": False,
                 "categoryId": category.get("id", ""), "categoryName": category.get("ar_name", "")}
        consumed.append(short)
        remaining = [{**short, "count": _units(_balance(remaining) - pending)}]
    category["entryVouchers"] = remaining
    return consumed


def _update_average_price(category):
    lots = [lot for lot in category.get("entryVouchers") or [] if _number(lot.get("count", 0)) > 0]
    balance = _balance(lots)
    if balance:
        fallback = _number(category.get("purchasePrice") or 0)
        category["purchasePrice"] = round(sum(
            (fallback if lot.get("price") is None else _number(lot["price"])) * _number(lot["count"])
            for lot in lots
        ) / balance, 6)


def _purchase_invoice(cur, request, invoice_id, kind):
    invoice = _lock(cur, "PurchaseInvoices", invoice_id)
    if not invoice or (invoice.get("posManagerId"), invoice.get("posId")) != (
        request.manager_id, request.branch_id
    ):
        _conflict("فاتورة الشراء غير موجودة في هذا الفرع.")
    if str(invoice.get("paymentType")) != {"1": "0", "2": "1"}.get(kind):
        _conflict("نوع الفاتورة لا يطابق نوع السند.")
    if invoice.get("quantitiesAddedToStock") is True:
        _conflict("تم ترحيل كميات هذه الفاتورة إلى المستودع مسبقًا.")
    return invoice


def _queue_all(cur, changes, request, now):
    # PurchaseInvoices synchronise through the ordinary document channel.
    _queue(cur, [change for change in changes if change[0] != "PurchaseInvoices"], request, now)
    invoices = [change for change in changes if change[0] == "PurchaseInvoices"]
    if invoices:
        _queue(cur, invoices, request, now, warehouse_sync=False)


def _approve_voucher(cur, request):
    """Approve an entry, release, defective or change voucher in one transaction."""
    voucher = request.voucher
    kind = str(voucher.get("voucherType") or "")
    if not request.voucher_id or kind not in _VOUCHER_RULES:
        _conflict("نوع السند غير صالح.")
    counter, trans_type, trans_from = _VOUCHER_RULES[kind]
    cur.execute("SELECT pg_advisory_xact_lock(hashtextextended(%s, 0))",
                ("warehouse-release:" + request.voucher_id,))
    previous = _lock(cur, "StockVouchers", request.voucher_id)
    if previous:
        if (previous.get("posManagerId"), previous.get("posId"), previous.get("voucherType")) != (
            request.manager_id, request.branch_id, kind
        ):
            _conflict("السند خارج نطاق الفرع.")
        if previous.get("approved") is True:
            # A retry after a lost reply must not move stock again.
            return previous, []

    lines = voucher.get("invoiceItems") or []
    stock_id = voucher.get("stockId")
    if not lines:
        _conflict("أضف مادة واحدة على الأقل.")
    category_ids = [line.get("categoryId") for line in lines]
    if not all(category_ids):
        _conflict("بيانات إحدى مواد السند غير مكتملة.")
    if kind == "4" and not stock_id:
        # A quick count from the items report does not ask for a warehouse.
        cur.execute("""SELECT DISTINCT data->>'stockId' FROM "Categories" WHERE id = ANY(%s)""",
                    (category_ids,))
        homes = [row[0] for row in cur.fetchall()]
        stock_id = homes[0] if len(homes) == 1 else ""
    stock = _lock(cur, "Stocks", stock_id) if stock_id else None
    if kind == "4" and not stock_id:
        stock = {}
    elif not stock or (stock.get("posManagerId"), stock.get("posId")) != (
        request.manager_id, request.branch_id
    ):
        _conflict("اختر مستودعًا موجودًا في هذا الفرع.")
    stock_name = stock.get("name") or stock_id
    if kind == "4" and len(set(category_ids)) != len(category_ids):
        _conflict("المادة مكررة في سند التغيير. اترك سطرًا واحدًا لكل مادة.")
    categories, originals = {}, {}
    for category_id in sorted(set(category_ids)):
        category = _lock(cur, "Categories", category_id)
        name = next((line.get("categoryName") for line in lines
                     if line.get("categoryId") == category_id), "") or category_id
        if not category or category.get("posManagerId") != request.manager_id or (
            category.get("posId") != request.branch_id
        ):
            _conflict(f"المادة «{name}» غير موجودة في هذا الفرع.")
        name = category.get("ar_name") or name
        if stock_id and category.get("stockId") and category["stockId"] != stock_id:
            _conflict(f"المادة «{name}» تابعة لمستودع «{category.get('stockName') or 'آخر'}» "
                      f"وليس «{stock_name}».")
        if category.get("categoryType") == "5" and kind == "1":
            _conflict("مواد معادلة الإنتاج تُصرف بسند إخراج.")
        originals[category_id] = category
        categories[category_id] = deepcopy(category)

    invoice_id = request.purchase_invoice_id
    if not invoice_id and voucher.get("purchaseInvoiceId") not in (None, "", "0"):
        invoice_id = voucher["purchaseInvoiceId"]
    invoice = _purchase_invoice(cur, request, invoice_id, kind) if invoice_id else None

    if kind == "2" and any(item.get("categoryType") == "5" for item in categories.values()):
        if invoice:
            _conflict("مواد معادلة الإنتاج لا تُرجع للمورد.")
        return _approve_recipe_release(cur, request)

    now = time_ns() // 1_000_000
    owner = {
        "posManagerId": request.manager_id, "m_id": request.manager_id,
        "posId": request.branch_id, "p_id": request.branch_id,
        "userId": request.user_id, "uid": request.user_id,
        "userName": request.user_name, "uname": request.user_name,
        "sessionId": request.session_id, "udate": now,
    }
    effects, movements, received = [], [], {}
    for index, line in enumerate(lines):
        category = categories[line["categoryId"]]
        name = category.get("ar_name") or line.get("categoryName", "")
        count = _number(line.get("count"), positive=kind != "4")
        price = _number(line.get("price") or 0)
        discount = _number(line.get("discount") or 0)
        if count < 0 or price < 0 or not 0 <= discount <= 100:
            _conflict(f"كمية أو سعر المادة «{name}» غير صالح.")
        size = 1
        if line.get("isPackage") is True:
            size = _number(category.get("packageItemsQuantity"), positive=True)
        units = _units(count * size)
        unit_price = price * (1 - discount / 100) / size
        lot = {
            **{key: line[key] for key in ("productionDate", "expireDate") if line.get(key)},
            "categoryId": line["categoryId"], "categoryName": name, "count": units,
            "price": unit_price, "discount": 0, "isPackage": False,
            "voucherId": request.voucher_id,
        }
        before = _balance(category.get("entryVouchers") or [])
        lots = []
        if kind == "1":
            _add_lot(category, units, lot)
            if any(_number(entry["count"]) > 0 for entry in category["entryVouchers"]):
                _update_average_price(category)
            else:
                category["purchasePrice"] = round(unit_price, 6)
            received[line["categoryId"]] = category
        elif kind == "4":
            if not line.get("price"):
                lot["price"] = _number(category.get("purchasePrice") or 0)
            category["entryVouchers"] = [lot] if units else []
        else:
            lots = _take_lots(category, units)
        after = _balance(category["entryVouchers"])
        effects.append({"categoryId": line["categoryId"], "quantity": _units(after - before),
                        **({"lots": lots} if lots else {})})
        increase = after >= before
        movements.append({
            **owner, "id": f"{request.voucher_id}-{index}", "date": now,
            "voucherId": request.voucher_id,
            "categoryId": line["categoryId"], "categoryName": name,
            "stockId": category.get("stockId") or stock_id or "",
            "mainItemId": category.get("mainItemId", ""), "subItemId": category.get("subItemId", ""),
            "quantityBefore": before, "quantityAfter": after,
            "quantity": abs(_units(after - before)),
            "transType": trans_type or ("1" if increase else "2"),
            "transFrom": trans_from or ("11" if increase else "12"),
            **({"firstEntry": True} if kind == "1" and voucher.get("startQuantity") is True else {}),
        })

    changes = []
    for category_id, category in categories.items():
        if category != originals[category_id]:
            category["udate"] = now
            _store(cur, changes, "Categories", category_id, category, originals[category_id])
    _refresh_transfer_recipe_costs(cur, changes, request.manager_id, received)
    for movement in movements:
        _store(cur, changes, "CategoryTransAction", movement["id"], movement)

    # New vouchers are numbered here; a draft keeps the number it was given.
    number = str((previous or {}).get("billNo") or "")
    if not number or number == "0":
        settings = _lock(cur, "POS_settings", request.branch_id)
        if settings is None:
            _conflict("إعدادات الفرع غير موجودة لترقيم السند.")
        number = str(max(1, int(_number(settings.get(counter) or 1))))
        _store(cur, changes, "POS_settings", request.branch_id, {
            **settings, "posId": request.branch_id, "p_id": request.branch_id,
            counter: int(number) + 1,
        }, settings)

    record = {
        **(previous or {}), **voucher, **owner, "id": request.voucher_id,
        "voucherType": kind, "stockId": stock_id or "", "stockName": stock.get("name", ""), "billNo": number,
        "approved": True, "quantitiesAddedToStock": True, "stockEffects": effects,
        "createdByUserId": voucher.get("createdByUserId") or request.user_id,
        "createdByUserName": voucher.get("createdByUserName") or request.user_name,
        "lastUpdateDate": now, "lastUpdateByUserId": request.user_id,
        "lastUpdateByUserName": request.user_name,
    }
    if invoice:
        record.update(
            purchaseInvoiceId=invoice_id, purchaseInvoiceNo=str(invoice.get("billNo", "")),
            supplierId=invoice.get("supplierId", ""), supplierName=invoice.get("supplierName", ""),
            supplierInvoiceNo=str(invoice.get("supplierInvoiceNo") or "0"),
        )
        _store(cur, changes, "PurchaseInvoices", invoice_id, {
            **invoice, "quantitiesAddedToStock": True, "udate": now,
        }, invoice)
    _store(cur, changes, "StockVouchers", request.voucher_id, record, previous)
    _queue_all(cur, changes, request, now)
    return record, changes


def _voucher_effects(cur, voucher, kind):
    """Stock effects of a voucher, reconstructed for vouchers approved by older versions."""
    if isinstance(voucher.get("stockEffects"), list):
        return voucher["stockEffects"]
    effects = []
    if voucher.get("recipeIssues") is not None:
        cur.execute(
            """SELECT data FROM "CategoryTransAction"
               WHERE data->>'releaseVoucherId' = %s AND data->>'recipeId' IS NULL""",
            (voucher["id"],),
        )
        effects = [{"categoryId": row[0]["categoryId"], "quantity": -_number(row[0]["quantity"])}
                   for row in cur.fetchall()]
        return effects + [{"categoryId": issue["categoryId"], "quantity": -_number(issue["quantity"]),
                           "lots": issue.get("lots") or []}
                          for issue in voucher["recipeIssues"]]
    if kind == "4":
        cur.execute("""SELECT data FROM "CategoryTransAction" WHERE data->>'voucherId' = %s""",
                    (voucher["id"],))
        rows = [row[0] for row in cur.fetchall()]
        if not rows:
            _conflict("هذا سند تغيير قديم ولم تُحفظ الكمية السابقة فيه، فلا يمكن إرجاعها. "
                      "صحّح الكمية بسند تغيير جديد.")
        return [{"categoryId": row["categoryId"],
                 "quantity": _units(_number(row["quantityAfter"]) - _number(row["quantityBefore"]))}
                for row in rows]
    for line in voucher.get("invoiceItems") or []:
        effects.append({"categoryId": line.get("categoryId"), "line": line})
    return effects


def _delete_voucher(cur, request):
    """Delete a voucher and give back whatever its approval did to the stock."""
    cur.execute("SELECT pg_advisory_xact_lock(hashtextextended(%s, 0))",
                ("warehouse-release:" + request.voucher_id,))
    voucher = _lock(cur, "StockVouchers", request.voucher_id)
    if not voucher:
        return [], None
    if (voucher.get("posManagerId"), voucher.get("posId")) != (request.manager_id, request.branch_id):
        _conflict("السند خارج نطاق الفرع.")
    kind = str(voucher.get("voucherType") or "")
    approved = voucher.get("approved") is True
    if kind == "5":
        if approved or voucher.get("transferMovementStarted") is True:
            _conflict("سند التحويل معتمد. لإرجاع الكميات أنشئ تحويلًا معاكسًا.")
    elif voucher.get("transferId"):
        _conflict("السند ناتج عن تحويل معتمد ولا يُحذف وحده.")
    elif kind not in _VOUCHER_RULES:
        _conflict("نوع السند غير صالح.")

    now = time_ns() // 1_000_000
    changes = []
    if approved and kind != "5":
        effects = _voucher_effects(cur, voucher, kind)
        categories, originals = {}, {}
        for category_id in sorted({effect["categoryId"] for effect in effects if effect.get("categoryId")}):
            category = _lock(cur, "Categories", category_id)
            # A material deleted since then has no balance to restore.
            if category and (category.get("posManagerId"), category.get("posId")) == (
                request.manager_id, request.branch_id
            ):
                originals[category_id], categories[category_id] = category, deepcopy(category)
        repriced = {}
        for index, effect in enumerate(effects):
            category = categories.get(effect.get("categoryId"))
            if category is None:
                continue
            line = effect.get("line")
            if line is None:
                quantity = _number(effect["quantity"])
            else:
                size = _number(category.get("packageItemsQuantity"), positive=True) \
                    if line.get("isPackage") is True else 1
                quantity = _units(_number(line.get("count")) * size) * (1 if kind == "1" else -1)
            if not quantity:
                continue
            before = _balance(category.get("entryVouchers") or [])
            if quantity > 0:
                _take_lots(category, quantity, request.voucher_id)
            else:
                lots = effect.get("lots") or [{
                    "categoryId": effect["categoryId"],
                    "categoryName": category.get("ar_name", ""), "isPackage": False,
                    "count": -quantity, "price": _number(category.get("purchasePrice") or 0),
                }]
                # Returned units are the oldest ones, so they are sold first again.
                current = category.get("entryVouchers") or []
                if before < 0:
                    for lot in lots:
                        _add_lot(category, _number(lot["count"]), lot)
                else:
                    category["entryVouchers"] = [dict(lot) for lot in lots] + current
            if kind == "1":
                _update_average_price(category)
                repriced[effect["categoryId"]] = category
            after = _balance(category["entryVouchers"])
            movement_id = f"{request.voucher_id}-delete-{index}"
            _store(cur, changes, "CategoryTransAction", movement_id, {
                "id": movement_id, "date": now, "udate": now,
                "posManagerId": request.manager_id, "m_id": request.manager_id,
                "posId": request.branch_id, "p_id": request.branch_id,
                "userId": request.user_id, "uid": request.user_id,
                "userName": request.user_name, "uname": request.user_name,
                "sessionId": request.session_id,
                "categoryId": effect["categoryId"], "categoryName": category.get("ar_name", ""),
                "stockId": category.get("stockId", ""),
                "mainItemId": category.get("mainItemId", ""), "subItemId": category.get("subItemId", ""),
                "quantityBefore": before, "quantityAfter": after,
                "quantity": abs(_units(after - before)),
                "transType": "2" if quantity > 0 else "1", "transFrom": "8",
                "deletedVoucherId": request.voucher_id,
                "note": f"حذف سند رقم {voucher.get('billNo', '')}",
            })
        for category_id, category in categories.items():
            if category != originals[category_id]:
                category["udate"] = now
                _store(cur, changes, "Categories", category_id, category, originals[category_id])
        _refresh_transfer_recipe_costs(cur, changes, request.manager_id, repriced)
        invoice_id = voucher.get("purchaseInvoiceId")
        if invoice_id not in (None, "", "0"):
            invoice = _lock(cur, "PurchaseInvoices", invoice_id)
            if invoice and invoice.get("posId") == request.branch_id and \
                    invoice.get("quantitiesAddedToStock") is True:
                _store(cur, changes, "PurchaseInvoices", invoice_id, {
                    **invoice, "quantitiesAddedToStock": False, "udate": now,
                }, invoice)

    cur.execute('DELETE FROM "StockVouchers" WHERE id = %s', (request.voucher_id,))
    if changes:
        _queue_all(cur, changes, request, now)
    cur.execute(
        """INSERT INTO task_queue
           (id, actiontype, collection, doc_id, data, createdat, issynced, m_id, p_id, user_id)
           VALUES (%s, 'delete', 'StockVouchers', %s, %s, CURRENT_TIMESTAMP, FALSE, %s, %s, %s)""",
        (next_queue_id(cur, now), request.voucher_id, Json(voucher),
         request.manager_id, request.branch_id, request.user_id),
    )
    return changes, voucher


class MainWarehouseSelection(BaseModel):
    stock_id: str
    manager_id: str
    branch_id: str
    user_id: str


def _select_main_warehouse(cur, request):
    _require_branch_admin(cur, request)
    cur.execute("SELECT pg_advisory_xact_lock(721548, hashtext(%s))", (request.manager_id,))
    cur.execute(
        """SELECT id, data FROM "Stocks"
           WHERE data->>'posManagerId' = %s
             AND (data->>'isMainWarehouse' = 'true' OR id = %s)
           ORDER BY id FOR UPDATE""",
        (request.manager_id, request.stock_id),
    )
    stocks = dict(cur.fetchall())
    selected = stocks.get(request.stock_id)
    if not selected or selected.get("posId") != request.branch_id:
        raise HTTPException(status_code=404, detail="المستودع غير موجود في فرعك.")
    changes = []
    for stock_id, stock in stocks.items():
        if stock_id != request.stock_id and stock.get("isMainWarehouse") is True:
            _store(cur, changes, "Stocks", stock_id, {**stock, "isMainWarehouse": False}, stock)
    if selected.get("isMainWarehouse") is not True:
        _store(cur, changes, "Stocks", request.stock_id, {**selected, "isMainWarehouse": True}, selected)
    if changes:
        _queue(cur, changes, request, time_ns() // 1_000_000)
    return changes


class WarehouseFinancialReport(BaseModel):
    manager_id: str
    branch_id: str
    user_id: str
    start: int
    end: int


def _inventory_values(cur, request):
    cur.execute(
        """SELECT COALESCE(stock.data->>'name', 'مستودع غير محدد'),
                  category.data->>'ar_name', lots.quantity, lots.inventory_value
           FROM "Categories" category
           CROSS JOIN LATERAL public.warehouse_lots(category.data) lots
           LEFT JOIN "Stocks" stock ON stock.id = category.data->>'stockId'
                AND stock.data->>'posManagerId' = %s
           WHERE category.data->>'posManagerId' = %s AND category.data->>'posId' = %s
             AND category.data->>'categoryType' IN ('3', '5')
             AND (lots.quantity IS DISTINCT FROM 0 OR lots.inventory_value IS NULL)
           ORDER BY category.updated_at DESC NULLS LAST, category.id DESC""",
        (request.manager_id, request.manager_id, request.branch_id),
    )
    return [{"stock": stock, "item": item, "quantity": quantity, "value": value}
            for stock, item, quantity, value in cur.fetchall()]


def _profit_rows(cur, request, *, dashboard=False):
    branch = request.selected_branch if dashboard else request.branch_id
    # Canonical invoice IDs prevent counting each tender as a separate sale.
    cur.execute(
        """WITH split_ids AS (
               SELECT children.id, children.ordinal
               FROM "SplitInvoiceOperations" op
               CROSS JOIN LATERAL jsonb_array_elements_text(op.data#>'{result,invoice_ids}')
                   WITH ORDINALITY children(id, ordinal)
           ), invoices AS (
               SELECT invoice.id, invoice.data,
                      invoice.data->>'type' = '11' AS is_return
               FROM "CashInvoices" invoice
               WHERE invoice.data->>'posManagerId' = %s
                 AND (%s::text IS NULL OR invoice.data->>'posId' = %s)
                 AND public.warehouse_decimal(invoice.data->>'date') >= %s
                 AND public.warehouse_decimal(invoice.data->>'date') < %s
                 AND invoice.data->>'type' IN ('1', '4', '6', '7', '8', '9', '11')
                 AND NOT EXISTS (SELECT 1 FROM split_ids s WHERE s.id = invoice.id AND s.ordinal > 1)
                 AND COALESCE(invoice.data->>'warehouseTenderCopy', '') <> 'true'
                 AND (invoice.id NOT LIKE 'split-%%' OR invoice.data ? 'warehouseCosts' OR EXISTS (
                      SELECT 1 FROM split_ids s WHERE s.id = invoice.id AND s.ordinal = 1))
           ), lines AS (
               SELECT i.*, item.data AS line,
                      item.ordinal,
                      public.warehouse_decimal(item.data->>'totalPrice') AS line_sales,
                      public.warehouse_decimal(i.data->'warehouseCosts'->(item.ordinal::int - 1)->>'cost') AS cost
               FROM invoices i
               CROSS JOIN LATERAL jsonb_array_elements(CASE WHEN jsonb_typeof(i.data->'cartItems') = 'array'
                   THEN i.data->'cartItems' ELSE '[]'::jsonb END) WITH ORDINALITY item(data, ordinal)
           ), totals AS (
               SELECT *, sum(line_sales) OVER (PARTITION BY id) AS invoice_sales
               FROM lines
           ), amounts AS (
               SELECT line->>'categoryId' AS category_id,
                      public.warehouse_decimal(data->>'date') AS sale_date,
                      COALESCE(NULLIF(line->>'categoryArName', ''), line->>'categoryEnName', line->>'categoryId') AS name,
                      (CASE WHEN is_return THEN -1 ELSE 1 END) *
                      (line_sales - CASE WHEN data->>'isDisPercent' = 'true'
                           THEN line_sales * COALESCE(public.warehouse_decimal(data->>'discountAmount'), 0) / 100
                           WHEN invoice_sales <> 0 THEN line_sales / invoice_sales *
                               COALESCE(public.warehouse_decimal(data->>'discountAmount'), 0)
                           ELSE 0 END) AS net,
                      CASE WHEN NOT is_return THEN cost END AS cogs
               FROM totals
               WHERE NOT %s OR COALESCE(NULLIF(data->'warehouseCosts'->(ordinal::int - 1)->>'stockId', ''),
                                        NULLIF(line->>'stockId', '')) IS NOT NULL
           )
           SELECT category_id, max(name), sum(net),
                  sum(net) FILTER (WHERE cogs IS NOT NULL),
                  sum(cogs) FILTER (WHERE net IS NOT NULL),
                  count(*) FILTER (WHERE cogs IS NULL OR net IS NULL)
           FROM amounts GROUP BY category_id ORDER BY max(sale_date) DESC, 2, 1""",
        (request.manager_id, branch, branch, request.start, request.end, dashboard),
    )
    return [{
        "item": name, "net": net, "knownNet": known_net, "cost": cost, "unknown": unknown,
    } for _, name, net, known_net, cost, unknown in cur.fetchall()]


class WarehouseDashboardReport(WarehouseFinancialReport):
    selected_branch: str | None = None


def _warehouse_dashboard(cur, request):
    if request.selected_branch:
        cur.execute(
            'SELECT 1 FROM "PointOfSales" WHERE id = %s AND data->>\'posAdminManagerId\' = %s',
            (request.selected_branch, request.manager_id),
        )
        if not cur.fetchone():
            raise HTTPException(status_code=404, detail="الفرع غير موجود.")
    branch = request.selected_branch
    cur.execute(
        """WITH inventory AS (
               SELECT lots.quantity, lots.inventory_value AS cost,
                      public.warehouse_decimal(category.data->>'itemPrice') AS price,
                      public.warehouse_decimal(category.data->>'purchasePrice') AS purchase_price
               FROM "Categories" category
               CROSS JOIN LATERAL public.warehouse_lots(category.data) lots
               WHERE category.data->>'posManagerId' = %s
                 AND (%s::text IS NULL OR category.data->>'posId' = %s)
                 AND category.data->>'categoryType' = '3'
           ), eligible AS (
               SELECT *, quantity > 0 AND price > 0 AND purchase_price > 0 AS qualifies
               FROM inventory
           )
           SELECT SUM(cost), COUNT(*) FILTER (WHERE cost IS NULL),
                  COALESCE(SUM(quantity * (price - purchase_price)) FILTER (WHERE qualifies), 0),
                  COUNT(*) FILTER (WHERE qualifies IS NOT TRUE)
           FROM eligible""",
        (request.manager_id, branch, branch),
    )
    capital, unknown_cost, expected, unknown_expected = cur.fetchone()
    cur.execute(
        """WITH movements AS (
               SELECT data->>'categoryId' AS material,
                      NULLIF(data->>'categoryName', '') AS name,
                      public.warehouse_decimal(data->>'quantityBefore') -
                      public.warehouse_decimal(data->>'quantityAfter') AS withdrawn
               FROM "CategoryTransAction"
               WHERE data->>'posManagerId' = %s
                 AND (%s::text IS NULL OR data->>'posId' = %s)
                 AND data->>'transFrom' IN ('4','5','6','7','8','12')
                 AND public.warehouse_decimal(data->>'date') >= %s
                 AND public.warehouse_decimal(data->>'date') < %s
           )
           SELECT COALESCE(MAX(name), material), SUM(withdrawn)
           FROM movements WHERE withdrawn > 0 AND NULLIF(material, '') IS NOT NULL
           GROUP BY material ORDER BY 2 DESC, 1, material LIMIT 5""",
        (request.manager_id, branch, branch, request.start, request.end),
    )
    top = [{"name": name, "quantity": quantity} for name, quantity in cur.fetchall()]
    profit = _profit_rows(cur, request, dashboard=True)
    known = [row["knownNet"] - row["cost"] for row in profit
             if row["knownNet"] is not None and row["cost"] is not None]
    return {
        "capital": capital if capital is not None or unknown_cost else 0,
        "unknownCost": unknown_cost,
        "expected": expected,
        "unknownExpected": unknown_expected,
        "profit": sum(known) if known or not profit else None,
        "unknownProfit": sum(row["unknown"] for row in profit),
        "top": top,
    }


class ExcelMaterialUpdate(BaseModel):
    category_id: str
    manager_id: str
    branch_id: str
    user_id: str
    user_name: str
    session_id: str
    barcode: str
    parent_id: str
    name: str
    purchase_price: float
    sale_price: float
    quantity: float | None = None
    package_price: float | None = None
    package_quantity: float | None = None
    package_barcode: str | None = None


def _update_excel_material(cur, request):
    cur.execute("SELECT pg_advisory_xact_lock(721549, hashtext(%s))",
                (request.manager_id + ":" + request.branch_id,))
    original = _lock(cur, "Categories", request.category_id)
    scope = request.manager_id, request.branch_id
    if not original or (original.get("posManagerId"), original.get("posId")) != scope or (
        original.get("serialNo") != request.barcode
    ):
        _conflict("تغيّر الباركود أو المادة بعد التحليل. حلّل الملف مجدداً.")
    parent = _lock(cur, "MainItems", request.parent_id)
    if not parent or (parent.get("posManagerId"), parent.get("posId")) != scope:
        _conflict("الصنف الرئيسي غير موجود في الفرع الحالي.")

    codes = {request.barcode, request.package_barcode or original.get("packageSerialNo", "")}
    codes.discard("")
    cur.execute(
        """SELECT id FROM "Categories" WHERE id <> %s
           AND data->>'posManagerId' = %s AND data->>'posId' = %s
           AND (data->>'serialNo' = ANY(%s) OR data->>'packageSerialNo' = ANY(%s)
             OR (data->'otherSerials') ?| %s OR (data->'otherPackageSerials') ?| %s)
           LIMIT 1""",
        (request.category_id, *scope, *([sorted(codes)] * 4)),
    )
    if cur.fetchone():
        _conflict("أحد الباركودات مرتبط بمادة أخرى في الفرع.")
    if request.package_barcode and (
        request.package_barcode == request.barcode
        or request.package_barcode in (original.get("otherSerials") or [])
    ):
        _conflict("باركود الجملة يتعارض مع باركود الإفرادي.")

    now = time_ns() // 1_000_000
    item = deepcopy(original)
    item.update(ar_name=request.name.strip(), itemPrice=_number(request.sale_price),
                purchasePrice=_number(request.purchase_price), udate=now,
                uid=request.user_id, uname=request.user_name, lastUpdateDate=now)
    if not item["ar_name"] or min(item["itemPrice"], item["purchasePrice"]) < 0:
        _conflict("اسم المادة أو سعرها غير صالح.")
    if item.get("mainItemId") != request.parent_id:
        item.update(mainItemId=request.parent_id, subItemId="", subItemName="")
    item.update(mainItemName=parent.get("ar_name", ""), rawMaterials=parent.get("rawMaterials") is True)
    if request.package_quantity is not None:
        item["packageItemsQuantity"] = _number(request.package_quantity, positive=True)
    if request.package_price is not None:
        item["packagePrice"] = _number(request.package_price)
        if item["packagePrice"] < 0:
            _conflict("سعر الجملة غير صالح.")
    if request.package_barcode:
        item["packageSerialNo"] = request.package_barcode

    changes = []
    if request.quantity is not None:
        entries = item.get("entryVouchers") or []
        before = _balance(entries)
        target = _number(request.quantity)
        difference = target - before
        if abs(difference) > 0.000000001:
            if target < 0 or item.get("categoryType") != "3" or not item.get("stockId"):
                _conflict("لا يمكن تسوية كمية مادة بلا رصيد مباشر أو مستودع.")
            invoice_line = {
                "categoryId": request.category_id, "categoryName": item["ar_name"],
                "count": target, "price": item["purchasePrice"], "isPackage": False,
            }
            if difference < 0:
                _deduct(entries, -difference)
            else:
                if before < 0:
                    entries.clear()
                addition = target if before < 0 else difference
                if addition:
                    entries.append({**invoice_line, "count": addition})
            item["entryVouchers"] = entries
            settings = _lock(cur, "POS_settings", request.branch_id)
            if settings is None:
                _conflict("إعدادات الفرع غير موجودة لترقيم سند التعديل.")
            number = max(1, int(_number(settings.get("changeVoucherCount", 1))))
            voucher_id = f"excel-{request.category_id}-{time_ns()}"
            owner = {
                "posId": request.branch_id, "p_id": request.branch_id,
                "posManagerId": request.manager_id, "m_id": request.manager_id,
                "userId": request.user_id, "uid": request.user_id,
                "userName": request.user_name, "uname": request.user_name,
                "sessionId": request.session_id, "udate": now, "date": now,
                "stockId": item["stockId"], "note": "استيراد من اكسل",
            }
            _store(cur, changes, "StockVouchers", voucher_id, {
                **owner, "id": voucher_id, "billNo": str(number), "voucherType": "4",
                "stockName": item.get("stockName", ""), "approved": True,
                "quantitiesAddedToStock": True, "invoiceItems": [invoice_line],
                "lastUpdateDate": now, "createdByUserId": request.user_id,
                "createdByUserName": request.user_name,
            })
            _store(cur, changes, "CategoryTransAction", voucher_id, {
                **owner, "id": voucher_id, "voucherId": voucher_id,
                "categoryId": request.category_id, "categoryName": item["ar_name"],
                "mainItemId": request.parent_id, "subItemId": item.get("subItemId", ""),
                "quantityBefore": before, "quantityAfter": _balance(entries),
                "quantity": abs(difference),
                "transType": "1" if difference > 0 else "2",
                "transFrom": "11" if difference > 0 else "12",
            })
            _store(cur, changes, "POS_settings", request.branch_id, {
                **settings, "posId": request.branch_id, "p_id": request.branch_id,
                "changeVoucherCount": number + 1,
            }, settings)
    _store(cur, changes, "Categories", request.category_id, item, original)
    _queue(cur, changes, request, now)
    return changes


class ExchangeRequest(BaseModel):
    exchange_id: str
    manager_id: str
    branch_id: str
    user_id: str
    user_name: str
    session_id: str
    exchange: dict
    payment_type: str | None = None


def _exchange_mills(invoice):
    from decimal import ROUND_HALF_UP

    def amount(value):
        return Decimal(str(_number(value or 0)))

    subtotal = Decimal(0)
    for line in invoice.get("cartItems") or []:
        if not line.get("categoryId") or _number(line.get("quantity"), positive=True) <= 0:
            _conflict("بيانات مواد التبديل غير مكتملة.")
        subtotal += amount(line.get("totalPrice"))
    discount = amount(invoice.get("discountAmount"))
    if invoice.get("isDisPercent") is True:
        discount = subtotal.quantize(Decimal(".001"), rounding=ROUND_HALF_UP) * discount / 100
    net = subtotal - discount.quantize(Decimal(".001"), rounding=ROUND_HALF_UP)
    net += amount(invoice.get("tableServiceAmount"))
    delivery = amount(invoice.get("deliveryMethodAmount"))
    net += net * delivery / 100 if invoice.get("deliveryMethodIsPercent") is True else delivery
    if net < 0:
        _conflict("إجمالي فاتورة التبديل غير صالح.")
    return int((net * 1000).quantize(Decimal(1), rounding=ROUND_HALF_UP))


def _save_or_complete_exchange(cur, request):
    key = request.exchange_id
    submitted = request.exchange
    if not key or len(key) > 80 or not request.session_id or not request.user_id:
        _conflict("بيانات التبديل أو جلسة الصندوق غير مكتملة.")
    cur.execute("SELECT pg_advisory_xact_lock(hashtextextended(%s, 0))", ("exchange:" + key,))
    permissions = _user_permissions(cur, request)
    if not (permissions.get("returnInv") is True or permissions.get("admin") is True):
        raise HTTPException(status_code=403, detail="المستخدم لا يملك صلاحية التبديل.")
    old = _lock(cur, "Exchanges", key)
    scope = (request.manager_id, request.branch_id)
    if old and (old.get("posManagerId"), old.get("posId")) != scope:
        raise HTTPException(status_code=404, detail="حركة التبديل غير موجودة في هذا الفرع.")
    if old and old.get("complete") is True:
        if "invoiceIds" not in old:
            _conflict("حركة التبديل معتمدة مسبقًا.")
        if request.payment_type and old.get("paymentType") != request.payment_type:
            _conflict("الحركة معتمدة بالفعل بطريقة دفع مختلفة.")
        return old, [], True
    session = _lock(cur, "Sessions", request.session_id)
    if not session or (
        session.get("posManagerId"), session.get("posId"), session.get("userId")
    ) != (*scope, request.user_id) or str(session.get("dateEnd")) != "0":
        _conflict("افتح جلسة صندوق للمتابعة.")
    barcode = submitted.get("transactionNo")
    if not isinstance(barcode, str) or not barcode.startswith("cg") or len(barcode) > 80:
        _conflict("باركود حركة التبديل غير صالح.")
    if old and old.get("transactionNo") != barcode:
        _conflict("باركود الحركة لا يطابق الحركة المحفوظة.")
    returned = (old or submitted).get("lastInv") or {}
    replacement = submitted.get("newInv") or {}
    if not returned.get("cartItems"):
        _conflict("حدد المواد المرتجعة أولًا.")
    returned = _check_exchange_return(cur, request, permissions, returned, approved=bool(old))
    returned_mills = _exchange_mills(returned)
    replacement_mills = _exchange_mills(replacement)
    now = time_ns() // 1_000_000
    record = {
        **(old or {}), "id": key, "transactionNo": barcode,
        "posId": request.branch_id, "p_id": request.branch_id,
        "posManagerId": request.manager_id, "m_id": request.manager_id,
        "sessionId": (old or {}).get("sessionId", request.session_id),
        "uid": request.user_id, "uname": request.user_name, "udate": now,
        "date": (old or {}).get("date", now), "complete": False,
        "lastInv": returned, "newInv": replacement,
    }
    changes = []
    if request.payment_type:
        if not old or not replacement.get("cartItems"):
            _conflict("احفظ الفيشة وحدد المواد البديلة قبل الاعتماد.")
        if request.payment_type not in ("1", "8", "9"):
            _conflict("طريقة دفع التبديل غير صالحة.")
        if _lock(cur, "POS_settings", request.branch_id) is None:
            _conflict("إعدادات نقطة البيع غير موجودة.")
        user = {
            "pointOfSaleId": request.branch_id, "posManagerId": request.manager_id,
            "id": request.user_id, "name": request.user_name, "sessionId": request.session_id,
        }

        def save_invoice(invoice, kind, paid_mills, suffix, *, first=True, bill_no=0):
            invoice_id = f"exchange-{key}-{suffix}"
            if _lock(cur, "CashInvoices", invoice_id):
                _conflict("توجد فاتورة مرتبطة بالحركة. راجع الحركة قبل إعادة الاعتماد.")
            data = {
                **invoice, "id": invoice_id, "type": kind, "paymentType": "0",
                "exchangeTransactionNo": barcode, "sessionId": request.session_id,
                "paymentAmount": paid_mills / 1000, "billNo": bill_no,
                "uid": request.user_id, "uname": request.user_name, "udate": now,
            }
            cur.execute("SELECT set_config('magic_pos.warehouse_capture', %s, true), "
                        "set_config('magic_pos.warehouse_tender_copy', %s, true)",
                        ("on" if first and kind != "11" else "off", "off" if first else "on"))
            cur.execute("SELECT create_invoice(%s::jsonb,%s::jsonb,%s::jsonb,%s,%s,false)",
                        (Json(data), Json(data["cartItems"]), Json(user), first, first))
            result = cur.fetchone()[0]
            if not result.get("success"):
                _conflict(result.get("message") or "تعذّر اعتماد التبديل.")
            return _lock(cur, "CashInvoices", result["invoice_id"])

        refund = save_invoice({**returned, "note": "تبديل"}, "11", 0, "return")
        difference = max(0, replacement_mills - returned_mills)
        tenders = [("1", replacement_mills)]
        if request.payment_type != "1" and difference:
            cash_share = replacement_mills - difference
            tenders = ([("1", cash_share)] if cash_share else []) + [(request.payment_type, difference)]
        invoices = [refund]
        bill_no = 0
        for index, (kind, amount) in enumerate(tenders):
            invoice = save_invoice(replacement, kind, amount, f"sale-{kind}",
                                   first=index == 0, bill_no=bill_no)
            bill_no = invoice["billNo"]
            invoices.append(invoice)
        record.update(complete=True, invoiceIds=[invoice["id"] for invoice in invoices],
                      completedBy=request.user_id, completedAt=now,
                      completionSessionId=request.session_id, paymentType=request.payment_type,
                      returnBillNo=refund["billNo"], saleBillNo=bill_no)
    _store(cur, changes, "Exchanges", key, record, old)
    _queue(cur, changes, request, now, warehouse_sync=False)
    return record, changes, False


# ---------------------------------------------------------------------------
# Clothing and shoes: a model is a parent material and every colour and size is
# a stock material of its own under it (subItemId).
# ---------------------------------------------------------------------------

class ApparelModelRequest(BaseModel):
    operation_id: str
    manager_id: str
    branch_id: str
    user_id: str
    user_name: str
    session_id: str = ""
    model: dict
    variants: list[dict]
    auto_barcode: bool = True


def _user_permissions(cur, request):
    """Permissions of a user of this branch, or an empty dict."""
    permissions = _lock(cur, "UsersPermissions", request.user_id) or {}
    scope = request.manager_id, request.branch_id
    if (permissions.get("m_id"), permissions.get("p_id")) == scope:
        return permissions
    # Permission documents may carry the scope of the user who saved them.
    employee = _lock(cur, "PosEmps", request.user_id) or {}
    if (employee.get("posManagerId"), employee.get("pointOfSaleId")) == scope:
        return permissions
    return permissions if _is_store_admin(cur, request, permissions) else {}


def _text(value, limit, title):
    text = " ".join(str(value or "").split())
    if len(text) > limit:
        _conflict(f"{title} أطول من {limit} حرف.")
    return text


def _price(value, title):
    price = round(_number(value or 0), 3)
    if price < 0:
        _conflict(f"{title} غير صالح.")
    return price


def _used_barcodes(cur, scope, codes, own_ids=()):
    """The given barcodes which another material of the branch already answers to."""
    cur.execute(
        """SELECT data->>'serialNo', data->>'packageSerialNo',
                  data->'otherSerials', data->'otherPackageSerials', data->>'ar_name'
           FROM "Categories"
           WHERE data->>'posManagerId' = %s AND data->>'posId' = %s AND id <> ALL(%s)
             AND (data->>'serialNo' = ANY(%s) OR data->>'packageSerialNo' = ANY(%s)
               OR (data->'otherSerials') ?| %s OR (data->'otherPackageSerials') ?| %s)""",
        (*scope, list(own_ids), *([list(codes)] * 4)),
    )
    wanted, used = set(codes), {}
    for serial, package, others, package_others, name in cur.fetchall():
        for code in {serial, package, *(others or []), *(package_others or [])} & wanted:
            used[code] = name or ""
    return used


def _next_barcodes(cur, scope, count, settings, taken):
    """Continue the branch's automatic barcode sequence, skipping used numbers."""
    number = max(1, int(_number(settings.get("autoBarcode") or 1000000001)))
    barcodes = []
    while len(barcodes) < count:
        size = max(50, count)
        block = [str(number + offset) for offset in range(size)]
        used = _used_barcodes(cur, scope, block)
        for code in block:
            number += 1
            if code not in used and code not in taken:
                barcodes.append(code)
                if len(barcodes) == count:
                    break
    return barcodes, number


def _save_apparel_model(cur, request):
    scope = request.manager_id, request.branch_id
    if not request.operation_id or len(request.operation_id) > 60:
        _conflict("معرّف العملية غير صالح.")
    cur.execute("SELECT pg_advisory_xact_lock(721549, hashtext(%s))", (":".join(scope),))
    permissions = _user_permissions(cur, request)
    if not any(permissions.get(key) is True for key in ("admin", "addSubItems", "updateItems")):
        raise HTTPException(status_code=403, detail="المستخدم لا يملك صلاحية تعريف المواد.")

    submitted = request.model
    model_id = str(submitted.get("id") or "")
    if not model_id or len(model_id) > 60:
        _conflict("معرّف الموديل غير صالح.")
    previous = _lock(cur, "Categories", model_id)
    if previous and ((previous.get("posManagerId"), previous.get("posId")) != scope
                     or previous.get("categoryType") != "0"):
        raise HTTPException(status_code=404, detail="الموديل غير موجود في هذا الفرع.")

    name = _text(submitted.get("ar_name"), 120, "اسم الموديل")
    code = _text(submitted.get("modelCode"), 48, "رقم الموديل")
    if not name or not code:
        _conflict("أدخل اسم الموديل ورقمه.")
    cur.execute(
        """SELECT data->>'ar_name' FROM "Categories"
           WHERE id <> %s AND data->>'posManagerId' = %s AND data->>'posId' = %s
             AND data->>'categoryType' = '0' AND lower(data->>'modelCode') = lower(%s) LIMIT 1""",
        (model_id, *scope, code),
    )
    duplicate = cur.fetchone()
    if duplicate:
        _conflict(f"رقم الموديل {code} مستخدم في «{duplicate[0]}».")

    section = _lock(cur, "MainItems", str(submitted.get("mainItemId") or ""))
    if not section or (section.get("posManagerId"), section.get("posId")) != scope:
        _conflict("اختر الصنف الرئيسي للموديل.")
    stock_id = (previous or {}).get("stockId") or str(submitted.get("stockId") or "")
    stock = _lock(cur, "Stocks", stock_id)
    if not stock or (stock.get("posManagerId"), stock.get("posId")) != scope:
        _conflict("اختر مستودعًا موجودًا في هذا الفرع.")

    now = time_ns() // 1_000_000
    price = _price(submitted.get("itemPrice"), "سعر البيع")
    cost = _price(submitted.get("purchasePrice"), "سعر التكلفة")
    if not price:
        _conflict("سعر البيع يجب أن يكون أكبر من صفر.")
    discount = _price(submitted.get("discount"), "الخصم")
    percent = submitted.get("percentDiscount") is not False
    if discount > (100 if percent else price):
        _conflict("الخصم أكبر من سعر البيع.")
    shared = {
        "mainItemId": submitted["mainItemId"], "mainItemName": section.get("ar_name", ""),
        "stockId": stock_id, "stockName": stock.get("name", ""),
        "printerId": section.get("printerId") or "", "printerName": section.get("printerName") or "",
        "modelCode": code, "brand": _text(submitted.get("brand"), 60, "الماركة"),
        "season": _text(submitted.get("season"), 60, "الموسم"),
        "gender": _text(submitted.get("gender"), 30, "الفئة"),
        "taxPercent": _price(submitted.get("taxPercent"), "الضريبة"),
        "discount": discount, "percentDiscount": percent,
        "lastUpdateDate": now, "udate": now, "uid": request.user_id, "uname": request.user_name,
    }
    owner = {
        "posManagerId": request.manager_id, "m_id": request.manager_id,
        "posId": request.branch_id, "p_id": request.branch_id,
    }
    blank = {
        **owner, "ar_description": "", "en_description": "", "printerIP": "", "image": "",
        "color": "", "priority": 0, "serialNo": "", "packageSerialNo": "",
        "availableSaleQuantity": 0, "quantity": 0, "alarmAt": 0, "quantityType": "قطعة",
        "enableAlarm": False, "enableQuantityCalculator": False, "packagePrice": 0,
        "packageQuantity": 0, "packageItemsQuantity": 1, "packageQuantityType": "",
        "lastInvoiceNo": "", "supplierId": "", "isSync": False, "isSale": False, "archiveNo": "",
        "entryVouchers": [], "productionEquation": [], "pricesList": [], "isWeightItem": False,
        "rawMaterials": False, "otherSerials": [], "otherPackageSerials": [], "active": True,
    }
    en_name = _text(submitted.get("en_name"), 120, "الاسم الإنجليزي") or name
    model = {
        **(previous or {**blank, "id": model_id, "categoryType": "0", "subItemId": ""}), **shared,
        "ar_name": name, "en_name": en_name, "itemPrice": price, "purchasePrice": cost,
        "sizeGroup": _text(submitted.get("sizeGroup"), 60, "نظام المقاسات"),
        "active": submitted.get("active") is not False,
    }
    if isinstance(submitted.get("image"), str):
        model["image"] = submitted["image"]

    cur.execute(
        """SELECT id, data FROM "Categories" WHERE data->>'posManagerId' = %s
           AND data->>'posId' = %s AND data->>'subItemId' = %s ORDER BY id FOR UPDATE""",
        (*scope, model_id),
    )
    existing = dict(cur.fetchall())

    def cell(color, size):
        return color.casefold(), size.casefold()

    by_cell = {cell(item.get("colorName") or "", item.get("sizeName") or ""): item_id
               for item_id, item in existing.items()}
    if not request.variants or len(request.variants) > 400:
        _conflict("عدد الألوان والمقاسات يجب أن يكون بين 1 و400.")
    seen, saved, barcodes, entry_lines = set(), [], {}, []
    for index, line in enumerate(request.variants):
        color = _text(line.get("colorName"), 40, "اللون")
        size = _text(line.get("sizeName"), 24, "المقاس")
        title = " ".join(part for part in (color, size) if part) or name
        if cell(color, size) in seen:
            _conflict(f"اللون والمقاس «{title}» مكرر.")
        seen.add(cell(color, size))
        # A repeated save after a lost reply finds the same colour and size again.
        variant_id = by_cell.get(cell(color, size)) or str(line.get("id") or "")
        old = existing.get(variant_id)
        if line.get("id") and not old:
            _conflict(f"«{title}» لم يعد موجودًا. أعد فتح الموديل.")
        if not old:
            variant_id = f"{model_id}-{time_ns() // 1000}-{index}"
        custom = line.get("itemPrice") not in (None, "")
        barcode = str(line.get("serialNo") or (old or {}).get("serialNo") or "").strip()
        if len(barcode) > 64 or barcode.lower().startswith("cg"):
            _conflict(f"باركود «{title}» غير صالح.")
        if barcode in barcodes:
            _conflict(f"الباركود {barcode} مكرر في الموديل.")
        if barcode:
            barcodes[barcode] = variant_id
        variant = {
            **(old or {**blank, "id": variant_id, "categoryType": "3", "subItemId": model_id,
                       "purchasePrice": cost}),
            **shared,
            "ar_name": " ".join(part for part in (name, color, size) if part),
            "en_name": " ".join(part for part in (en_name, color, size) if part),
            "subItemName": name, "colorName": color, "sizeName": size,
            "colorOrder": int(_number(line.get("colorOrder") or 0)),
            "sizeOrder": int(_number(line.get("sizeOrder") or 0)),
            "serialNo": barcode, "customPrice": custom,
            "itemPrice": _price(line["itemPrice"], f"سعر «{title}»") if custom else price,
            "active": model["active"] and line.get("active") is not False,
        }
        if not variant["itemPrice"]:
            _conflict(f"سعر «{title}» يجب أن يكون أكبر من صفر.")
        saved.append((variant_id, variant, old))
        count = _number(line.get("count") or 0)
        if count < 0 or count != int(count):
            _conflict(f"كمية «{title}» يجب أن تكون عددًا صحيحًا.")
        if count:
            entry_lines.append({"categoryId": variant_id, "categoryName": variant["ar_name"],
                                "count": count, "price": cost, "discount": 0, "isPackage": False})

    changed = {code: item_id for code, item_id in barcodes.items()
               if (existing.get(item_id) or {}).get("serialNo") != code}
    if changed:
        used = _used_barcodes(cur, scope, changed, own_ids=list(existing))
        if used:
            taken, item_name = next(iter(used.items()))
            _conflict(f"الباركود {taken} مستخدم مسبقًا في «{item_name}».")
        for item_id, item in existing.items():
            others = {*(item.get("otherSerials") or []), *(item.get("otherPackageSerials") or []),
                      item.get("packageSerialNo") or ""} - {""}
            kept = item.get("serialNo") if item_id not in {row[0] for row in saved} else None
            for barcode, target in changed.items():
                if target != item_id and (barcode in others or barcode == kept):
                    _conflict(f"الباركود {barcode} مستخدم مسبقًا في «{item.get('ar_name', '')}».")

    changes = []
    missing = [variant for _, variant, _ in saved if not variant["serialNo"]]
    if missing:
        if not request.auto_barcode:
            _conflict("أدخل باركود لكل مقاس أو فعّل تسلسل الباركود التلقائي.")
        settings = _lock(cur, "POS_settings", request.branch_id)
        if settings is None:
            _conflict("إعدادات الفرع غير موجودة لترقيم الباركود.")
        generated, following = _next_barcodes(cur, scope, len(missing), settings, barcodes)
        for variant, barcode in zip(missing, generated):
            variant["serialNo"] = barcode
        _store(cur, changes, "POS_settings", request.branch_id, {
            **settings, "posId": request.branch_id, "p_id": request.branch_id, "autoBarcode": following,
        }, settings)
    _store(cur, changes, "Categories", model_id, model, previous)
    for variant_id, variant, old in saved:
        _store(cur, changes, "Categories", variant_id, variant, old)
    submitted_ids = {row[0] for row in saved}
    for variant_id, old in existing.items():
        if variant_id not in submitted_ids and old.get("active") is not False:
            # Sales and stock history still point at a removed size: hide it, never delete it.
            _store(cur, changes, "Categories", variant_id, {**old, "active": False, "udate": now}, old)
    _queue_all(cur, changes, request, now)

    if entry_lines:
        _, moved = _approve_voucher(cur, VoucherApproval(
            voucher_id=f"apparel-{request.operation_id}", manager_id=request.manager_id,
            branch_id=request.branch_id, user_id=request.user_id, user_name=request.user_name,
            session_id=request.session_id,
            voucher={"voucherType": "1", "stockId": stock_id, "invoiceItems": entry_lines,
                     "date": now, "startQuantity": previous is None, "note": f"كميات الموديل {code}"},
        ))
        changes += moved
    cur.execute('SELECT id, data FROM "Categories" WHERE id = ANY(%s)', ([row[0] for row in saved],))
    current = dict(cur.fetchall())
    return {"model": model, "variants": [current[row[0]] for row in saved]}, changes


# ---------------------------------------------------------------------------
# Returns and exchanges against the original invoice.
# ---------------------------------------------------------------------------

class ReturnLookup(BaseModel):
    manager_id: str
    branch_id: str
    user_id: str
    bill_no: str = ""
    invoice_id: str = ""


class LoyaltyLookup(BaseModel):
    manager_id: str
    branch_id: str
    user_id: str
    customer_id: str
    # The cloud's answer about the other branches, for a branch server to keep.
    shared: Optional[dict] = None


class LoyaltyShared(BaseModel):
    manager_id: str
    branch_id: str
    user_id: str
    # Empty asks for the store's rules alone.
    member: str = ""


class LoyaltyAdjustment(BaseModel):
    operation_id: str
    manager_id: str
    branch_id: str
    user_id: str
    user_name: str = ""
    customer_id: str
    customer_name: str = ""
    member: str
    points: int
    reason: str


class LoyaltyReport(BaseModel):
    manager_id: str
    branch_id: str
    user_id: str


# The cloud database holds every branch of a store. A branch database does not, and
# spends points of other branches only after asking the cloud.
LOYALTY_ALL_BRANCHES = True


def _loyalty_refusal(cur, invoice, items, user):
    """Hand the points spent on an invoice to its trigger. Returns why they are refused."""
    points = invoice.get("loyaltyRedeem")
    if points is None:
        cur.execute("SELECT set_config('magic_pos.loyalty_spend', '', true)")
        return None
    invoice = {**invoice, "cartItems": [item.dict() for item in items]}
    cur.execute(
        "SELECT public.loyalty_refusal(%s, %s, %s::jsonb, %s, %s::jsonb, %s)",
        (user.posManagerId, user.pointOfSaleId, Json(invoice), points,
         Json(invoice.get("loyaltyRewards") or []), LOYALTY_ALL_BRANCHES),
    )
    return cur.fetchone()[0]


def _loyalty_customer(cur, request):
    """Rules of the store, and the customer's points in all its branches."""
    cur.execute("SELECT public.loyalty_member(%s)", (request.customer_id,))
    member = cur.fetchone()[0] if request.customer_id else ""
    if request.shared and not LOYALTY_ALL_BRANCHES:
        cur.execute("SELECT public.loyalty_import(%s, %s, %s::jsonb)",
                    (request.manager_id, member, Json(request.shared)))
    cur.execute("SELECT public.loyalty_settings(%s, %s)", (request.manager_id, request.branch_id))
    settings = cur.fetchone()[0]
    scope = (request.manager_id, request.branch_id, member)
    cur.execute("SELECT balance, spendable, fresh FROM public.loyalty_balance(%s, %s, %s, %s)",
                (*scope, LOYALTY_ALL_BRANCHES))
    balance, spendable, fresh = cur.fetchone()
    cur.execute(
        """SELECT branch, invoice_id, bill_no, at, kind, earned, redeemed, note, balance
           FROM public.loyalty_history(%s, %s, %s)""", scope)
    columns = ("branch", "invoiceId", "billNo", "date", "kind", "earned", "redeemed", "note", "balance")
    history = [
        {name: int(value) if isinstance(value, Decimal) else value for name, value in zip(columns, row)}
        for row in cur.fetchall()
    ]
    return {"settings": settings, "member": member, "balance": int(balance), "spendable": int(spendable),
            "fresh": fresh, "allBranches": LOYALTY_ALL_BRANCHES, "history": history[-100:][::-1]}


def _loyalty_adjust(cur, request):
    """Add or take points by hand. Kept forever with who did it and why."""
    _require_branch_admin(cur, request)
    reason = request.reason.strip()
    if (not LOYALTY_ALL_BRANCHES or not request.operation_id or not request.customer_id
            or not request.member.strip("#") or request.points == 0 or abs(request.points) > 10_000_000):
        raise HTTPException(status_code=422, detail="بيانات تعديل النقاط غير صالحة.")
    if not reason:
        raise HTTPException(status_code=422, detail="اكتب سبب تعديل النقاط.")
    cur.execute("SELECT pg_advisory_xact_lock(hashtextextended(%s, 0))",
                (f"loyalty:{request.manager_id}:{request.member}",))
    cur.execute('SELECT 1 FROM "LoyaltyAdjustments" WHERE id = %s', (request.operation_id,))
    if cur.fetchone():
        return
    if request.points < 0:
        cur.execute("SELECT balance FROM public.loyalty_balance(%s, %s, %s, true)",
                    (request.manager_id, request.branch_id, request.member))
        balance = cur.fetchone()[0]
        if balance + request.points < 0:
            raise HTTPException(status_code=409, detail=f"رصيد العميل {max(int(balance), 0)} نقطة فقط.")
    cur.execute('INSERT INTO "LoyaltyAdjustments" (id, data) VALUES (%s, %s)', (request.operation_id, Json({
        "id": request.operation_id, "posManagerId": request.manager_id, "posId": request.branch_id,
        "m_id": request.manager_id, "p_id": request.branch_id,
        "customerId": request.customer_id, "customerName": request.customer_name, "member": request.member,
        "points": request.points, "reason": reason, "userId": request.user_id, "userName": request.user_name,
        "date": time_ns() // 1_000_000,
    })))


def _loyalty_report(cur, request):
    """What the store owes its customers in points, and every change made by hand."""
    _require_branch_admin(cur, request)
    if not LOYALTY_ALL_BRANCHES:
        raise HTTPException(status_code=422, detail="التقرير متاح من السيرفر الرئيسي فقط.")
    cur.execute("SELECT public.loyalty_settings(%s, %s)", (request.manager_id, request.branch_id))
    settings = cur.fetchone()[0]
    cur.execute(
        """SELECT member, name, phone, balance, earned, redeemed, expired, last_at
           FROM public.loyalty_report(%s, %s)""", (request.manager_id, request.branch_id))
    columns = ("member", "name", "phone", "balance", "earned", "redeemed", "expired", "lastDate")
    customers = [
        {name: int(value) if isinstance(value, Decimal) else value for name, value in zip(columns, row)}
        for row in cur.fetchall()
    ]
    cur.execute(
        """SELECT data FROM "LoyaltyAdjustments" WHERE data->>'posManagerId' = %s
           ORDER BY (data->>'date')::bigint DESC LIMIT 300""", (request.manager_id,))
    return {
        "settings": settings,
        "outstanding": sum(max(row["balance"], 0) for row in customers),
        "earned": sum(row["earned"] for row in customers),
        "redeemed": sum(row["redeemed"] for row in customers),
        "expired": sum(row["expired"] for row in customers),
        "count": len(customers),
        "customers": customers[:500],
        "adjustments": [row[0] for row in cur.fetchall()],
    }


class ReturnRequest(BaseModel):
    operation_id: str
    manager_id: str
    branch_id: str
    user_id: str
    user_name: str
    session_id: str
    invoice_id: str
    lines: list[dict]
    note: str = ""
    password: str = ""


def _return_policy(cur, branch_id):
    cur.execute('SELECT data FROM "POS_settings" WHERE id = %s', (branch_id,))
    settings = (cur.fetchone() or [{}])[0] or {}
    enabled = settings.get("returnPolicyEnabled")
    if enabled is None:
        # Branches that never saved the policy: on for clothing, unchanged for the rest.
        cur.execute('SELECT data->>\'type\' FROM "PointOfSales" WHERE id = %s', (branch_id,))
        row = cur.fetchone()
        enabled = bool(row and row[0] == "apparel")
    days = settings.get("returnDays")
    return {
        "enabled": enabled is True,
        "days": 14 if days is None else max(0, int(_number(days))),
        "withoutInvoice": settings.get("returnWithoutInvoice") is True,
        "password": str(settings.get("transactionPassword") or ""),
    }


def _line_key(lines, index):
    line_id = str(lines[index].get("id") or "")
    if line_id and sum(str(line.get("id") or "") == line_id for line in lines) == 1:
        return line_id
    return f"#{index}"


def _returned_quantities(cur, invoice_id):
    cur.execute(
        """SELECT line->>'originalLineId', sum(public.warehouse_decimal(line->>'quantity'))
           FROM "CashInvoices" invoice
           CROSS JOIN LATERAL jsonb_array_elements(invoice.data->'cartItems') line
           WHERE invoice.data->>'type' = '11'
             AND invoice.data->'cartItems'->0->>'originalInvoiceId' = %s
           GROUP BY 1""",
        (invoice_id,),
    )
    return {key: Decimal(quantity or 0) for key, quantity in cur.fetchall()}


def _returnable_lines(cur, invoice_id, invoice):
    """What is left to return from a sale, and what the customer paid for it."""
    lines = invoice.get("cartItems") or []

    def amount(value):
        return Decimal(str(_number(value or 0)))

    subtotal = sum((amount(line.get("totalPrice")) for line in lines), Decimal(0))
    discount = amount(invoice.get("discountAmount"))
    if invoice.get("isDisPercent") is True:
        discount = subtotal * discount / 100
    returned = _returned_quantities(cur, invoice_id)
    result = []
    for index, line in enumerate(lines):
        key = _line_key(lines, index)
        quantity, total = amount(line.get("quantity")), amount(line.get("totalPrice"))
        paid = total - (discount * total / subtotal if subtotal else 0)
        done = returned.get(key, Decimal(0))
        result.append({"key": key, "line": line, "quantity": quantity, "returned": done,
                       "remaining": max(Decimal(0), quantity - done), "paid": max(Decimal(0), paid)})
    return result


def _refund(row, quantity):
    """Refund in mills. Partial returns always add up to what was paid."""
    from decimal import ROUND_HALF_UP

    def upto(units):
        return (row["paid"] * 1000 * units / row["quantity"]).quantize(Decimal(1), rounding=ROUND_HALF_UP)

    return int(upto(row["returned"] + quantity) - upto(row["returned"]))


def _return_lines(cur, request, invoice_id, requested):
    """Check requested quantities against a locked sale and price them."""
    invoice = _lock(cur, "CashInvoices", invoice_id)
    if not invoice or (invoice.get("posManagerId"), invoice.get("posId")) != (
        request.manager_id, request.branch_id
    ):
        raise HTTPException(status_code=404, detail="الفاتورة غير موجودة في هذا الفرع.")
    if invoice.get("type") == "4":
        _conflict("هذه فاتورة ذمم. الإرجاع النقدي والتبديل للفواتير المدفوعة فقط.")
    if invoice.get("type") not in ("1", "8", "9") or invoice.get("warehouseTenderCopy") is True:
        _conflict("هذه الفاتورة غير قابلة للإرجاع.")
    rows = {row["key"]: row for row in _returnable_lines(cur, invoice_id, invoice)}
    wanted = {}
    for key, value in requested:
        wanted[key] = wanted.get(key, Decimal(0)) + Decimal(str(_number(value, positive=True)))
    if not wanted:
        _conflict("حدد المواد المرتجعة أولًا.")
    result = []
    for key, quantity in wanted.items():
        row = rows.get(key)
        if not row or not row["line"].get("categoryId"):
            _conflict("إحدى المواد غير موجودة في الفاتورة الأصلية.")
        line = row["line"]
        name = line.get("categoryArName") or line.get("categoryId")
        if quantity > row["remaining"]:
            _conflict(f"المتبقي للإرجاع من «{name}» هو {row['remaining'].normalize():f} فقط.")
        mills = _refund(row, quantity)
        total = mills / 1000
        result.append({
            **{field: value for field, value in line.items() if field not in ("cartItems", "unitDiscount")},
            "quantity": float(quantity), "oldQuantity": 0, "price": float(Decimal(mills) / 1000 / quantity),
            "discountPercent": 0, "discountAmount": 0, "totalPrice": total, "baseTotal": total,
            "taxAmount": total * _number(line.get("tax") or 0) / 100, "cartItems": [],
            "originalInvoiceId": invoice_id, "originalLineId": key,
        })
    return invoice, result


def _check_return_period(policy, permissions, invoice, password):
    if permissions.get("admin") is True or not policy["enabled"]:
        return
    age = time_ns() // 1_000_000 - _number(invoice.get("date") or 0)
    if age <= policy["days"] * 86_400_000:
        return
    if password and policy["password"] and password == policy["password"]:
        return
    if password:
        raise HTTPException(status_code=403, detail="كلمة سر المعاملات غير صحيحة.")
    # 428 tells the app to ask for the manager's password and send the request again.
    raise HTTPException(
        status_code=428,
        detail=f"مضى على الفاتورة أكثر من {policy['days']} يوم. موافقة المدير مطلوبة.",
    )


def _return_operator(cur, request):
    permissions = _user_permissions(cur, request)
    if not (permissions.get("returnInv") is True or permissions.get("admin") is True):
        raise HTTPException(status_code=403, detail="المستخدم لا يملك صلاحية الإرجاع.")
    return permissions


def _return_lookup(cur, request):
    _return_operator(cur, request)
    policy = _return_policy(cur, request.branch_id)
    column, value = ("id", request.invoice_id) if request.invoice_id else ("data->>'billNo'", request.bill_no.strip())
    if not value:
        _conflict("أدخل رقم الفاتورة.")
    cur.execute(
        f"""SELECT id, data FROM "CashInvoices"
            WHERE {column} = %s AND data->>'posId' = %s AND data->>'posManagerId' = %s
              AND data->>'type' IN ('1', '4', '8', '9')
              AND COALESCE(data->>'warehouseTenderCopy', '') <> 'true'
            ORDER BY public.warehouse_decimal(data->>'date') DESC NULLS LAST LIMIT 10""",
        (value, request.branch_id, request.manager_id),
    )
    now = time_ns() // 1_000_000
    invoices = []
    for invoice_id, invoice in cur.fetchall():
        rows = _returnable_lines(cur, invoice_id, invoice)
        invoices.append({
            "id": invoice_id, "billNo": invoice.get("billNo"), "date": invoice.get("date"),
            "type": invoice.get("type"), "userName": invoice.get("userName", ""),
            "customerName": invoice.get("customerName") or "",
            "needsApproval": policy["enabled"] and
                now - _number(invoice.get("date") or 0) > policy["days"] * 86_400_000,
            "lines": [{
                "key": row["key"], "name": row["line"].get("categoryArName", ""),
                "colorName": row["line"].get("colorName") or "", "sizeName": row["line"].get("sizeName") or "",
                "barcode": row["line"].get("barcode", ""), "categoryId": row["line"].get("categoryId", ""),
                "quantity": float(row["quantity"]), "returned": float(row["returned"]),
                "remaining": float(row["remaining"]),
                "paid": float(row["paid"]),
            } for row in rows],
        })
    return {"invoices": invoices, "days": policy["days"]}


def _open_session(cur, request):
    session = _lock(cur, "Sessions", request.session_id)
    if not session or (
        session.get("posManagerId"), session.get("posId"), session.get("userId")
    ) != (request.manager_id, request.branch_id, request.user_id) or str(session.get("dateEnd")) != "0":
        _conflict("افتح جلسة صندوق للمتابعة.")


def _return_sale(cur, request):
    """Cash refund for lines of one sale. Repeating an operation returns the same invoice."""
    if not request.operation_id or len(request.operation_id) > 60:
        _conflict("معرّف العملية غير صالح.")
    cur.execute("SELECT pg_advisory_xact_lock(hashtextextended(%s, 0))", ("return:" + request.operation_id,))
    permissions = _return_operator(cur, request)
    invoice_id = f"return-{request.operation_id}"
    saved = _lock(cur, "CashInvoices", invoice_id)
    if saved:
        if (saved.get("posManagerId"), saved.get("posId")) != (request.manager_id, request.branch_id):
            _conflict("معرّف العملية مستخدم مسبقًا.")
        return saved, True
    _open_session(cur, request)
    if _lock(cur, "POS_settings", request.branch_id) is None:
        _conflict("إعدادات نقطة البيع غير موجودة.")
    invoice, lines = _return_lines(cur, request, request.invoice_id,
                                   [(line.get("key"), line.get("quantity")) for line in request.lines])
    _check_return_period(_return_policy(cur, request.branch_id), permissions, invoice, request.password)
    note = f"مرتجع فاتورة رقم {invoice.get('billNo')}"
    data = {
        # No customerId: the money is handed back, so the customer's balance must not move.
        "id": invoice_id, "type": "11", "paymentType": "", "sessionId": request.session_id,
        "note": f"{note} - {request.note.strip()}" if request.note.strip() else note,
        "customerName": invoice.get("customerName") or "", "customerPhone": invoice.get("customerPhone") or "",
        "paymentAmount": 0, "uid": request.user_id, "uname": request.user_name,
        "udate": time_ns() // 1_000_000,
    }
    user = {"pointOfSaleId": request.branch_id, "posManagerId": request.manager_id,
            "id": request.user_id, "name": request.user_name, "sessionId": request.session_id}
    cur.execute("SELECT set_config('magic_pos.warehouse_capture', 'off', true), "
                "set_config('magic_pos.warehouse_tender_copy', 'off', true)")
    cur.execute("SELECT create_invoice(%s::jsonb,%s::jsonb,%s::jsonb,true,true,false)",
                (Json(data), Json(lines), Json(user)))
    result = cur.fetchone()[0]
    if not result.get("success"):
        _conflict(result.get("message") or "تعذّر حفظ المرتجع.")
    return _lock(cur, "CashInvoices", result["invoice_id"]), False


def _check_exchange_return(cur, request, permissions, returned, approved):
    """Price exchanged goods from their sale. Returns the cart lines to save."""
    lines = returned.get("cartItems") or []
    policy = _return_policy(cur, request.branch_id)
    originals = {line.get("originalInvoiceId") or "" for line in lines}
    if originals == {""}:
        if policy["enabled"] and permissions.get("admin") is not True and not (
            policy["withoutInvoice"] and permissions.get("returnWithoutInvoice") is True
        ):
            _conflict("التبديل يحتاج رقم الفاتورة الأصلية.")
        return returned
    if len(originals) != 1:
        _conflict("مواد التبديل يجب أن تكون من فاتورة واحدة.")
    invoice, priced = _return_lines(
        cur, request, originals.pop(),
        [(line.get("originalLineId"), line.get("quantity")) for line in lines])
    if not approved:
        _check_return_period(policy, permissions, invoice, str(request.exchange.get("returnPassword") or ""))
    return {**returned, "cartItems": priced, "discountAmount": 0, "isDisPercent": False,
            "tableServiceAmount": 0, "deliveryMethodAmount": 0, "deliveryAmount": 0, "customerId": ""}


def install_warehouse_transfer(app, get_connection, ensure_table, notify_websockets, authenticate=None):
    def local_principal():
        return None

    principal_dependency = Depends(authenticate or local_principal)

    def check_scope(request, principal):
        if principal is None:
            return
        allowed = (principal.get("m_id"), principal.get("sub")) == (request.manager_id, request.user_id)
        if allowed and principal.get("p_id") != request.branch_id:
            with get_connection() as conn:
                conn.autocommit = False
                with conn, conn.cursor() as cur:
                    permissions = _lock(cur, "UsersPermissions", request.user_id)
                    allowed = _is_store_admin(cur, request, permissions)
        if not allowed:
            raise HTTPException(status_code=403, detail="الطلب خارج نطاق المستخدم.")

    @app.post("/api/warehouse/save_exchange")
    def save_exchange(request: ExchangeRequest, background_tasks: BackgroundTasks, principal=principal_dependency):
        check_scope(request, principal)
        with get_connection() as conn:
            conn.autocommit = False
            with conn, conn.cursor() as cur:
                for collection in ("Exchanges", "Sessions", "CashInvoices", "PosEmps", "UsersPermissions"):
                    ensure_table(cur, collection)
                record, changes, replay = _save_or_complete_exchange(cur, request)
        for collection, document_id, data, old in changes:
            background_tasks.add_task(
                notify_websockets, collection, "update",
                {"docId": document_id, "type": "update" if old else "set", "data": data},
            )
        return {"success": True, "exchange": record, "replay": replay}

    @app.post("/api/warehouse/save_apparel_model")
    def save_apparel_model(request: ApparelModelRequest, background_tasks: BackgroundTasks, principal=principal_dependency):
        check_scope(request, principal)
        with get_connection() as conn:
            conn.autocommit = False
            with conn, conn.cursor() as cur:
                for collection in ("Categories", "CategoryTransAction", "MainItems", "POS_settings", "PosEmps",
                                   "PurchaseInvoices", "Stocks", "StockVouchers", "UsersPermissions"):
                    ensure_table(cur, collection)
                record, changes = _save_apparel_model(cur, request)
        for collection, document_id, data, old in changes:
            background_tasks.add_task(
                notify_websockets, collection, "update",
                {"docId": document_id, "type": "update" if old else "set", "data": data},
            )
        return {"success": True, **record}

    def loyalty_action(request, principal, action):
        check_scope(request, principal)
        with get_connection() as conn:
            conn.autocommit = False
            with conn, conn.cursor() as cur:
                for collection in ("CashInvoices", "Customers", "LoyaltyAdjustments", "POS_settings",
                                   "PointOfSales", "UsersPermissions"):
                    ensure_table(cur, collection)
                return {"success": True, **(action(cur, request) or {})}

    @app.post("/api/warehouse/loyalty_customer")
    def loyalty_customer(request: LoyaltyLookup, principal=principal_dependency):
        return loyalty_action(request, principal, _loyalty_customer)

    @app.post("/api/warehouse/loyalty_shared")
    def loyalty_shared(request: LoyaltyShared, principal=principal_dependency):
        def export(cur, request):
            cur.execute("SELECT public.loyalty_export(%s, %s, %s)",
                        (request.manager_id, request.branch_id, request.member))
            return cur.fetchone()[0]
        return loyalty_action(request, principal, export)

    @app.post("/api/warehouse/loyalty_adjust")
    def loyalty_adjust(request: LoyaltyAdjustment, principal=principal_dependency):
        return loyalty_action(request, principal, _loyalty_adjust)

    @app.post("/api/warehouse/loyalty_report")
    def loyalty_report(request: LoyaltyReport, principal=principal_dependency):
        return loyalty_action(request, principal, _loyalty_report)

    @app.post("/api/warehouse/return_lookup")
    def return_lookup(request: ReturnLookup, principal=principal_dependency):
        check_scope(request, principal)
        with get_connection() as conn:
            conn.autocommit = False
            with conn, conn.cursor() as cur:
                for collection in ("CashInvoices", "PointOfSales", "POS_settings", "PosEmps", "UsersPermissions"):
                    ensure_table(cur, collection)
                return {"success": True, **_return_lookup(cur, request)}

    @app.post("/api/warehouse/return_invoice")
    def return_invoice(request: ReturnRequest, principal=principal_dependency):
        check_scope(request, principal)
        with get_connection() as conn:
            conn.autocommit = False
            with conn, conn.cursor() as cur:
                for collection in ("CashInvoices", "PointOfSales", "POS_settings", "PosEmps", "Sessions",
                                   "UsersPermissions"):
                    ensure_table(cur, collection)
                invoice, replay = _return_sale(cur, request)
        return {"success": True, "invoice": invoice, "replay": replay}

    @app.post("/api/warehouse/approve_transfer")
    def approve_transfer(request: TransferApproval, background_tasks: BackgroundTasks, principal=principal_dependency):
        check_scope(request, principal)
        with get_connection() as conn:
            conn.autocommit = False
            with conn, conn.cursor() as cur:
                for collection in ("Categories", "CategoryTransAction", "POS_settings", "Stocks", "StockVouchers"):
                    ensure_table(cur, collection)
                changes = _approve(cur, request)
        for collection, document_id, data, old in changes:
            background_tasks.add_task(
                notify_websockets, collection, "update",
                {"docId": document_id, "type": "update" if old else "set", "data": data},
            )
        return {"success": True, "voucher_id": request.voucher_id}


    @app.post("/api/warehouse/stock_count_preview")
    def stock_count_preview(request: StockCountPreview, principal=principal_dependency):
        check_scope(request, principal)
        with get_connection() as conn:
            conn.autocommit = False
            with conn, conn.cursor() as cur:
                category, version = _count_category(cur, request)
        return {"version": version, "quantity": _balance(category.get("entryVouchers") or [])}

    @app.post("/api/warehouse/approve_stock_count")
    def approve_stock_count(request: StockCountApproval, background_tasks: BackgroundTasks, principal=principal_dependency):
        check_scope(request, principal)
        with get_connection() as conn:
            conn.autocommit = False
            with conn, conn.cursor() as cur:
                record, changes = _approve_stock_count(cur, request)
        for collection, document_id, data, old in changes:
            background_tasks.add_task(
                notify_websockets, collection, "update",
                {"docId": document_id, "type": "update" if old else "set", "data": data},
            )
        return {"success": True, "count": record}


    @app.post("/api/warehouse/approve_recipe_release")
    def approve_recipe_release(request: RecipeRelease, background_tasks: BackgroundTasks, principal=principal_dependency):
        check_scope(request, principal)
        with get_connection() as conn:
            conn.autocommit = False
            with conn, conn.cursor() as cur:
                record, changes = _approve_recipe_release(cur, request)
        for collection, document_id, data, old in changes:
            background_tasks.add_task(
                notify_websockets, collection, "update",
                {"docId": document_id, "type": "update" if old else "set", "data": data},
            )
        return {"success": True, "voucher": record}


    @app.post("/api/warehouse/approve_voucher")
    def approve_voucher(request: VoucherApproval, background_tasks: BackgroundTasks, principal=principal_dependency):
        check_scope(request, principal)
        with get_connection() as conn:
            conn.autocommit = False
            with conn, conn.cursor() as cur:
                for collection in ("Categories", "CategoryTransAction", "POS_settings", "Stocks",
                                   "StockVouchers", "PurchaseInvoices"):
                    ensure_table(cur, collection)
                record, changes = _approve_voucher(cur, request)
        for collection, document_id, data, old in changes:
            background_tasks.add_task(
                notify_websockets, collection, "update",
                {"docId": document_id, "type": "update" if old else "set", "data": data},
            )
        return {"success": True, "voucher": record}

    @app.post("/api/warehouse/delete_voucher")
    def delete_voucher(request: TransferApproval, background_tasks: BackgroundTasks, principal=principal_dependency):
        check_scope(request, principal)
        with get_connection() as conn:
            conn.autocommit = False
            with conn, conn.cursor() as cur:
                for collection in ("Categories", "CategoryTransAction", "StockVouchers", "PurchaseInvoices"):
                    ensure_table(cur, collection)
                changes, deleted = _delete_voucher(cur, request)
        for collection, document_id, data, old in changes:
            background_tasks.add_task(
                notify_websockets, collection, "update",
                {"docId": document_id, "type": "update" if old else "set", "data": data},
            )
        if deleted is not None:
            background_tasks.add_task(notify_websockets, "StockVouchers", "update",
                                      {"docId": request.voucher_id, "type": "delete"})
        return {"success": True, "restored": bool(changes)}


    @app.post("/api/warehouse/select_main")
    def select_main_warehouse(request: MainWarehouseSelection, background_tasks: BackgroundTasks, principal=principal_dependency):
        check_scope(request, principal)
        with get_connection() as conn:
            conn.autocommit = False
            with conn, conn.cursor() as cur:
                changes = _select_main_warehouse(cur, request)
        for collection, document_id, data, _ in changes:
            background_tasks.add_task(notify_websockets, collection, "update",
                                      {"docId": document_id, "type": "update", "data": data})
        return {"success": True}


    @app.post("/api/warehouse/financial_report")
    def warehouse_financial_report(request: WarehouseFinancialReport, principal=principal_dependency):
        check_scope(request, principal)
        if request.end <= request.start:
            _conflict("فترة التقرير غير صالحة.")
        with get_connection() as conn:
            conn.autocommit = False
            with conn, conn.cursor() as cur:
                _require_branch_admin(cur, request)
                return {"inventory": _inventory_values(cur, request),
                        "profit": _profit_rows(cur, request)}


    @app.post("/api/warehouse/import_excel_update")
    def import_excel_update(request: ExcelMaterialUpdate, background_tasks: BackgroundTasks, principal=principal_dependency):
        check_scope(request, principal)
        with get_connection() as conn:
            conn.autocommit = False
            with conn, conn.cursor() as cur:
                for collection in ("Categories", "MainItems", "StockVouchers", "CategoryTransAction", "POS_settings"):
                    ensure_table(cur, collection)
                changes = _update_excel_material(cur, request)
        for collection, document_id, data, old in changes:
            background_tasks.add_task(notify_websockets, collection, "update",
                                      {"docId": document_id, "type": "update" if old else "set", "data": data})
        return {"success": True}


    @app.post("/api/warehouse/dashboard")
    def warehouse_dashboard(request: WarehouseDashboardReport, principal=principal_dependency):
        check_scope(request, principal)
        if request.end <= request.start:
            _conflict("فترة التقرير غير صالحة.")
        try:
            with get_connection() as conn:
                conn.autocommit = False
                with conn, conn.cursor() as cur:
                    _require_branch_admin(cur, request)
                    return _warehouse_dashboard(cur, request)
        except (errors.UndefinedTable, errors.UndefinedFunction) as error:
            raise HTTPException(
                status_code=503,
                detail="قاعدة البيانات تحتاج تحديث المستودع warehouse_update.sql.",
            ) from error

install_warehouse_transfer(app, lambda: closing(get_connection()), ensure_table,
                           notify_websockets, authenticate=get_current_user)

# Begin Magic Customers HTTP routes
from contextlib import closing
from decimal import Decimal, InvalidOperation

from fastapi import HTTPException


def install_public_menu(app, connect):
    @app.get("/api/public/menu/{table_id}")
    def read_public_menu(table_id: str):
        if len(table_id) > 128:
            raise HTTPException(status_code=404, detail="الطاولة غير متاحة.")

        with closing(connect()) as connection, connection.cursor() as cursor:
            cursor.execute(
                """
                SELECT t.data->>'name',
                       COALESCE(NULLIF(p.data->>'ar_name', ''), p.data->>'en_name'),
                       t.data->>'posId', t.data->>'posManagerId'
                FROM public."HallsTables" AS t
                JOIN public."PointOfSales" AS p ON p.id = t.data->>'posId'
                WHERE t.id = %s
                  AND NULLIF(t.data->>'posManagerId', '') =
                      COALESCE(NULLIF(p.data->>'m_id', ''), p.data->>'posAdminManagerId')
                  AND COALESCE(p.data->>'hideRestaurantFeatures', 'false') <> 'true'
                """,
                (table_id,),
            )
            table = cursor.fetchone()
            if table is None:
                raise HTTPException(status_code=404, detail="الطاولة غير متاحة.")
            table_name, branch_name, branch_id, manager_id = table
            cursor.execute(
                """
                SELECT c.id,
                       COALESCE(NULLIF(c.data->>'ar_name', ''), c.data->>'en_name') AS name,
                       c.data->>'itemPrice',
                       COALESCE(NULLIF(m.data->>'ar_name', ''), m.data->>'en_name', ''),
                       COALESCE(NULLIF(c.data->>'ar_description', ''), c.data->>'en_description', ''),
                       CASE WHEN length(c.data->>'image') <= 240000 THEN c.data->>'image' ELSE '' END
                FROM public."Categories" AS c
                LEFT JOIN public."MainItems" AS m
                  ON m.id = c.data->>'mainItemId'
                  AND m.data->>'posId' = c.data->>'posId'
                  AND m.data->>'posManagerId' = c.data->>'posManagerId'
                WHERE c.data->>'posId' = %s AND c.data->>'posManagerId' = %s
                  AND c.data->>'active' = 'true'
                  AND COALESCE(c.data->>'rawMaterials', 'false') <> 'true'
                  AND c.data->>'categoryType' IN ('3', '4', '5')
                ORDER BY name, c.id
                """,
                (branch_id, manager_id),
            )
            items = []
            for item_id, name, value, category, description, image in cursor.fetchall():
                if not name or not value:
                    continue
                try:
                    price = Decimal(value)
                except InvalidOperation:
                    continue
                if price.is_finite() and 0 <= price < 10**10:
                    items.append({
                        "id": item_id,
                        "name": name,
                        "category": category,
                        "description": description,
                        "image": image or "",
                        "displayPrice": format(price, ",.3f").rstrip("0").rstrip("."),
                    })

        return {"branchName": branch_name or "", "tableName": table_name or "", "items": items}

"""Customer QR session generation and durable order intake."""

from contextlib import closing
from decimal import Decimal, InvalidOperation, ROUND_HALF_UP
from hashlib import pbkdf2_hmac
from hmac import compare_digest
import json
from secrets import randbelow
from uuid import UUID, uuid4

from fastapi import Depends, HTTPException
from pydantic import BaseModel, Field


class CustomerOrderLine(BaseModel):
    item_id: str = Field(min_length=1, max_length=128)
    quantity: int = Field(ge=1, le=50)
    unit_price_mills: int = Field(ge=0)


class CustomerOrderResume(BaseModel):
    code: str = Field(pattern=r"^[0-9]{5}$")


class CustomerOrderRequest(CustomerOrderResume):
    request_id: UUID
    lines: list[CustomerOrderLine] = Field(min_length=1, max_length=50)


def _new_session_digest(session_id, code):
    return pbkdf2_hmac("sha256", code.encode(), UUID(session_id).bytes, 600_000).hex()


def _require_staff(cursor, user, permission):
    employee, manager, branch = (user.get(key) for key in ("sub", "m_id", "p_id"))
    if not all((employee, manager, branch)):
        raise HTTPException(403, "الحساب غير مرتبط بفرع.")
    cursor.execute(
        """
        SELECT 1 FROM public."PosEmps" e
        JOIN public."UsersPermissions" p ON p.id = e.id
        WHERE e.id = %s AND e.data->>'posManagerId' = %s
          AND e.data->>'pointOfSaleId' = %s
          AND (p.data->>'admin' = 'true' OR p.data->>%s = 'true')
        """,
        (employee, manager, branch, permission),
    )
    if cursor.fetchone() is None:
        raise HTTPException(403, "الصلاحية مطلوبة.")
    return manager, branch


def _queue_order(cursor, request_id, manager, branch, status, payload=None):
    document = {
        **(payload or {}), "id": request_id, "requestId": request_id,
        "m_id": manager, "p_id": branch, "status": status,
    }
    cursor.execute(
        """
        INSERT INTO public.task_queue
          (id, actiontype, collection, doc_id, data, createdat, m_id, p_id)
        VALUES (
          public.warehouse_next_queue_id((extract(epoch from clock_timestamp()) * 1000)::bigint),
          'set', 'CustomerQrOrders', %s, %s::jsonb, clock_timestamp(), %s, %s
        )
        """,
        (request_id, json.dumps(document), manager, branch),
    )


# Match the lifecycle of the reservation, rather than only the QR URL.
_ACTIVE_QR_SESSION = """
    s.manager_id = t.data->>'posManagerId' AND s.branch_id = t.data->>'posId'
    AND (
        (s.booking_started_at IS NOT NULL AND t.data->>'available' = 'false'
         AND s.booking_started_at = t.data->>'bookFrom')
        OR (s.booking_started_at IS NULL AND t.data->>'available' = 'true'
            AND s.table_version = t.updated_at::timestamptz
            AND (
                EXISTS (SELECT 1 FROM public.customer_table_orders AS pending
                        WHERE pending.session_id = s.session_id AND pending.status = 'pending')
                OR (s.created_at > clock_timestamp() - interval '4 hours'
                    AND NOT EXISTS (SELECT 1 FROM public.customer_table_orders AS prior
                                    WHERE prior.session_id = s.session_id))
            ))
    )
"""


def _lock_qr_session(cursor, table_id):
    cursor.execute(
        'SELECT data FROM public."HallsTables" WHERE id = %s FOR SHARE', (table_id,),
    )
    table = cursor.fetchone()
    if table is None:
        raise HTTPException(404, "الطاولة غير متاحة.")
    cursor.execute(
        f"""SELECT s.session_id::text, s.manager_id, s.branch_id, s.code_digest,
                   s.failed_attempts, s.decision_mode, s.code_scheme
            FROM public.customer_table_sessions AS s
            JOIN public."HallsTables" AS t ON t.id = s.table_id
            WHERE s.table_id = %s AND {_ACTIVE_QR_SESSION} FOR UPDATE OF s""",
        (table_id,),
    )
    session = cursor.fetchone()
    if session is None:
        raise HTTPException(409, "جلسة الطاولة منتهية. اطلب رمزاً جديداً.")
    return table[0], session


def _check_qr_code(cursor, table_id, session, code):
    session_id, _, _, expected, attempts, _, scheme = session
    if attempts >= 5:
        raise HTTPException(429, "الرمز موقوف. اطلب رمزاً جديداً من الموظف.")
    if scheme != "pbkdf2-sha256":
        raise HTTPException(409, "اطلب رمزاً جديداً للطاولة.")
    if compare_digest(expected, _new_session_digest(session_id, code)):
        return True
    cursor.execute(
        """UPDATE public.customer_table_sessions
           SET failed_attempts = failed_attempts + 1 WHERE table_id = %s""",
        (table_id,),
    )
    return False


def install_customer_table_orders(app, connect, authenticate):
    @app.post("/api/customer-tables/{table_id}/session")
    def create_session(table_id: str, user: dict = Depends(authenticate)):
        code = f"{randbelow(100000):05}"
        session = str(uuid4())
        with closing(connect()) as db:
            db.autocommit = False
            with db, db.cursor() as cursor:
                manager, branch = _require_staff(cursor, user, "generateCustomerTableCode")
                cursor.execute(
                    """
                    SELECT updated_at::timestamptz FROM public."HallsTables"
                    WHERE id = %s AND data->>'posManagerId' = %s AND data->>'posId' = %s
                      AND data->>'available' = 'true'
                    FOR UPDATE
                    """,
                    (table_id, manager, branch),
                )
                table = cursor.fetchone()
                if table is None:
                    raise HTTPException(409, "توليد الرمز متاح لطاولة فاضية من فرعك.")
                cursor.execute(
                    """
                    INSERT INTO public.customer_table_sessions
                      (table_id, session_id, manager_id, branch_id, code_digest, table_version, code_scheme)
                    VALUES (%s, %s, %s, %s, %s, %s, 'pbkdf2-sha256')
                    ON CONFLICT (table_id) DO UPDATE SET
                      session_id = EXCLUDED.session_id, manager_id = EXCLUDED.manager_id,
                      branch_id = EXCLUDED.branch_id, code_digest = EXCLUDED.code_digest,
                      table_version = EXCLUDED.table_version, created_at = clock_timestamp(),
                      failed_attempts = 0, booking_started_at = NULL, order_no = NULL,
                      decision_mode = 'web', code_scheme = EXCLUDED.code_scheme
                    RETURNING created_at
                    """,
                    (table_id, session, manager, branch, _new_session_digest(session, code), table[0]),
                )
                created_at = cursor.fetchone()[0]
                cursor.execute(
                    """UPDATE public.customer_table_orders SET status = 'expired'
                       WHERE table_id = %s AND manager_id = %s AND branch_id = %s
                         AND session_id <> %s AND status = 'pending'
                       RETURNING request_id::text""",
                    (table_id, manager, branch, session),
                )
                for (expired,) in cursor.fetchall():
                    _queue_order(cursor, expired, manager, branch, 'expired')
        return {"code": code, "createdAt": created_at}

    @app.post("/api/public/menu/{table_id}/orders", status_code=202)
    def submit_order(table_id: str, request: CustomerOrderRequest):
        quantities = {line.item_id: line.quantity for line in request.lines}
        if len(quantities) != len(request.lines):
            raise HTTPException(422, "الأصناف مكررة.")
        quoted = {line.item_id: line.unit_price_mills for line in request.lines}
        request_id = str(request.request_id)
        response = {"requestId": request_id, "status": "pending"}
        invalid = False
        with closing(connect()) as db:
            db.autocommit = False
            with db, db.cursor() as cursor:
                table, session = _lock_qr_session(cursor, table_id)
                session_id, manager, branch, _, _, mode, _ = session
                if not _check_qr_code(cursor, table_id, session, request.code):
                    invalid = True
                else:
                    cursor.execute(
                        """
                        SELECT items FROM public.customer_table_orders
                        WHERE request_id = %s AND session_id = %s
                        """,
                        (request_id, session_id),
                    )
                    previous = cursor.fetchone()
                    if previous is not None:
                        if {line["id"]: line["quantity"] for line in previous[0]} != quantities:
                            raise HTTPException(409, "تغيّر محتوى الطلب. أعد تجهيز الطلب.")
                        return response
                    cursor.execute(
                        """
                        SELECT id, COALESCE(NULLIF(data->>'ar_name', ''), data->>'en_name'),
                               data->>'itemPrice'
                        FROM public."Categories"
                        WHERE id = ANY(%s) AND data->>'posId' = %s
                          AND data->>'posManagerId' = %s AND data->>'active' = 'true'
                          AND COALESCE(data->>'rawMaterials', 'false') <> 'true'
                          AND data->>'categoryType' IN ('3', '4', '5')
                        ORDER BY id
                        """,
                        (list(quantities), branch, manager),
                    )
                    items = []
                    for item_id, name, raw_price in cursor.fetchall():
                        try:
                            price = Decimal(raw_price or '')
                        except InvalidOperation:
                            continue
                        if not name or not price.is_finite() or not 0 <= price < 10**10:
                            continue
                        mills = int((price * 1000).to_integral_value(rounding=ROUND_HALF_UP))
                        if mills != quoted[item_id]:
                            raise HTTPException(409, "تغيّر سعر صنف. حدّث المنيو قبل الإرسال.")
                        items.append({
                            "id": item_id, "name": name, "quantity": quantities[item_id],
                            "unitPriceMills": mills,
                        })
                    if len(items) != len(quantities):
                        raise HTTPException(409, "صنف من الطلب صار غير متاح.")
                    cart = _reservation_lines(cursor, items, manager, branch)
                    cursor.execute(
                        """
                        INSERT INTO public.customer_table_orders
                          (request_id, session_id, table_id, manager_id, branch_id, items, total_mills, cart_items)
                        VALUES (%s, %s, %s, %s, %s, %s::jsonb, %s, %s::jsonb)
                        ON CONFLICT (request_id) DO NOTHING
                        """,
                        (request_id, session_id, table_id, manager, branch, json.dumps(items),
                         sum(item["unitPriceMills"] * item["quantity"] for item in items), json.dumps(cart)),
                    )
                    if cursor.rowcount != 1:
                        raise HTTPException(409, "مرجع الطلب مستخدم.")
                    _queue_order(cursor, request_id, manager, branch, 'pending', {
                        "tableId": table_id, "tableName": table.get("name", ""),
                        "hallName": table.get("hallName", ""), "items": items,
                        "cartItems": cart, "expiresAt": 253402300799000, "sessionId": session_id, "decisionMode": mode,
                        "totalMills": sum(item["unitPriceMills"] * item["quantity"] for item in items),
                    })
        if invalid:
            raise HTTPException(403, "رمز الطاولة غير صحيح.")
        return response

    @app.get("/api/public/menu/{table_id}/resume")
    def can_resume_order(table_id: str):
        with closing(connect()) as db, db.cursor() as cursor:
            cursor.execute(
                f"""SELECT EXISTS (
                    SELECT 1 FROM public.customer_table_sessions AS s
                    JOIN public."HallsTables" AS t ON t.id = s.table_id
                    JOIN public.customer_table_orders AS o ON o.session_id = s.session_id
                    WHERE s.table_id = %s AND {_ACTIVE_QR_SESSION}
                      AND o.status IN ('pending', 'accepted')
                )""",
                (table_id,),
            )
            return {"canResume": cursor.fetchone()[0]}

    @app.post("/api/public/menu/{table_id}/resume")
    def resume_order(table_id: str, request: CustomerOrderResume):
        order = None
        with closing(connect()) as db:
            db.autocommit = False
            with db, db.cursor() as cursor:
                _, session = _lock_qr_session(cursor, table_id)
                valid = _check_qr_code(cursor, table_id, session, request.code)
                if valid:
                    cursor.execute(
                        """SELECT request_id::text, status, items, total_mills
                           FROM public.customer_table_orders WHERE session_id = %s
                             AND status IN ('pending', 'accepted')
                           ORDER BY created_at DESC, request_id DESC LIMIT 1""",
                        (session[0],),
                    )
                    order = cursor.fetchone()
        if not valid:
            raise HTTPException(403, "رمز الطاولة غير صحيح.")
        if order is None:
            raise HTTPException(404, "ما في طلب مفتوح لهذه الجلسة.")
        return {"requestId": order[0], "status": order[1],
                "items": order[2], "totalMills": order[3]}

    @app.get("/api/public/menu/{table_id}/orders/{order_id}/status")
    def public_order_status(table_id: str, order_id: UUID):
        with closing(connect()) as db, db.cursor() as cursor:
            cursor.execute(
                f"""SELECT CASE
                       WHEN o.status = 'pending' AND s.booking_started_at IS NULL
                            AND s.session_id IS NOT NULL AND t.data->>'available' = 'false'
                            THEN 'pending'
                       WHEN o.status IN ('pending', 'accepted')
                            AND NOT COALESCE(({_ACTIVE_QR_SESSION}), false) THEN 'expired'
                       ELSE o.status END
                    FROM public.customer_table_orders AS o
                    JOIN public."HallsTables" AS t ON t.id = o.table_id
                    LEFT JOIN public.customer_table_sessions AS s
                        ON s.table_id = o.table_id AND s.session_id = o.session_id
                    WHERE o.table_id = %s AND o.request_id = %s""",
                (table_id, str(order_id)),
            )
            row = cursor.fetchone()
        if row is None:
            raise HTTPException(404, "الطلب غير متاح.")
        return {"status": row[0]}

    @app.post("/api/customer-tables/orders/pending")
    def pending_orders(user: dict = Depends(authenticate)):
        with closing(connect()) as db, db.cursor() as cursor:
            manager, branch = _require_staff(cursor, user, "confirmCustomerTableOrders")
            cursor.execute(
                """
                SELECT o.request_id::text, o.table_id, t.data->>'name',
                       o.items, o.total_mills, o.created_at
                FROM public.customer_table_orders o
                JOIN public.customer_table_sessions s
                  ON s.session_id = o.session_id AND s.table_id = o.table_id
                JOIN public."HallsTables" t ON t.id = o.table_id
                WHERE o.manager_id = %s AND o.branch_id = %s AND o.status = 'pending'
                  AND s.decision_mode = 'web'
                  AND ((s.booking_started_at IS NULL AND t.updated_at = s.table_version
                        AND t.data->>'available' = 'true')
                       OR (s.booking_started_at = t.data->>'bookFrom'
                           AND t.data->>'available' = 'false'))
                ORDER BY o.created_at, o.request_id
                """,
                (manager, branch),
            )
            return [
                {"requestId": order_id, "tableId": table_id, "tableName": name,
                 "items": items, "totalMills": total, "createdAt": created}
                for order_id, table_id, name, items, total, created in cursor.fetchall()
            ]

    @app.post("/api/customer-tables/orders/recent-accepted")
    def recently_accepted_orders(user: dict = Depends(authenticate)):
        with closing(connect()) as db, db.cursor() as cursor:
            manager, branch = _require_staff(cursor, user, "confirmCustomerTableOrders")
            cursor.execute(
                """
                SELECT request_id::text, print_payload->>'tableName', total_mills
                FROM public.customer_table_orders
                WHERE manager_id = %s AND branch_id = %s AND status = 'accepted'
                  AND decision_at > clock_timestamp() - interval '24 hours'
                ORDER BY decision_at DESC LIMIT 100
                """,
                (manager, branch),
            )
            return [
                {"requestId": order_id, "tableName": table_name, "totalMills": total}
                for order_id, table_name, total in cursor.fetchall()
            ]


    @app.post("/api/customer-tables/orders/{order_id}/{decision}")
    def decide_order(order_id: UUID, decision: str, user: dict = Depends(authenticate)):
        if decision not in ("accept", "reject", "reprint"):
            raise HTTPException(404, "الإجراء غير متاح.")
        request_id = str(order_id)
        with closing(connect()) as db:
            db.autocommit = False
            with db, db.cursor() as cursor:
                manager, branch = _require_staff(cursor, user, "confirmCustomerTableOrders")
                cursor.execute(
                    """SELECT table_id FROM public.customer_table_orders
                       WHERE request_id = %s AND manager_id = %s AND branch_id = %s""",
                    (request_id, manager, branch),
                )
                found = cursor.fetchone()
                if found is None:
                    raise HTTPException(404, "الطلب غير متاح.")
                table_id = found[0]
                cursor.execute(
                    """SELECT data, updated_at::timestamptz FROM public."HallsTables"
                       WHERE id = %s AND data->>'posManagerId' = %s
                         AND data->>'posId' = %s FOR UPDATE""",
                    (table_id, manager, branch),
                )
                table_row = cursor.fetchone()
                if table_row is None:
                    raise HTTPException(409, "الطاولة غير متاحة.")
                table, updated_at = table_row
                cursor.execute(
                    """SELECT session_id::text, booking_started_at, table_version,
                              order_no, decision_mode
                       FROM public.customer_table_sessions WHERE table_id = %s FOR UPDATE""",
                    (table_id,),
                )
                session = cursor.fetchone()
                cursor.execute(
                    """SELECT session_id::text, items, status, print_payload, cart_items
                       FROM public.customer_table_orders WHERE request_id = %s FOR UPDATE""",
                    (request_id,),
                )
                order_session, items, status, payload, cart = cursor.fetchone()
                if session and session[0] == order_session and session[4] == 'local':
                    raise HTTPException(409, "هذا الطلب بانتظار تأكيد الكاشير على الأساسي.")
                if decision == 'reprint':
                    if status != 'accepted' or not payload:
                        raise HTTPException(409, "الطلب غير جاهز لإعادة الطباعة.")
                    return {"status": "accepted", "print": payload}
                if status != 'pending':
                    return {"status": status, "alreadyDecided": True}
                if not session or session[0] != order_session:
                    raise HTTPException(409, "تغيّرت جلسة الطاولة.")
                if decision == 'reject':
                    cursor.execute(
                        """UPDATE public.customer_table_orders SET status = 'rejected',
                             decision_by = %s, decision_at = clock_timestamp() WHERE request_id = %s""",
                        (user['sub'], request_id),
                    )
                    _queue_order(cursor, request_id, manager, branch, "rejected")
                    return {"status": "rejected"}
                fresh = table.get("available") is True
                same_session = session and session[0] == order_session
                if not same_session or (
                    (fresh and (session[1] is not None or session[2] != updated_at)) or
                    (not fresh and session[1] != str(table.get("bookFrom", "")))
                ):
                    raise HTTPException(409, "تغيّرت جلسة الطاولة.")
                new_lines = cart or _reservation_lines(cursor, items, manager, branch)
                staff = {"posId": branch, "posManagerId": manager, "userId": user["sub"],
                         "userName": user.get("name", "")}
                table["invItems"] = [*(table.get("invItems") or []), *new_lines]
                if fresh:
                    cursor.execute("SELECT public.book_table(%s::jsonb, %s, %s::jsonb, true)",
                                   (json.dumps(table), table['hallId'], json.dumps(staff)))
                else:
                    cursor.execute("SELECT public.update_reservation(%s::jsonb, %s::jsonb)",
                                   (json.dumps(table), json.dumps(staff)))
                result = cursor.fetchone()[0]
                if not result.get("success"):
                    raise HTTPException(409, result.get("message", "تعذّر حفظ طلب الطاولة."))
                cursor.execute('SELECT data FROM public."HallsTables" WHERE id = %s', (table_id,))
                booking = cursor.fetchone()[0]
                order_no = session[3]
                if fresh:
                    cursor.execute(
                        """SELECT COALESCE((data->>'orderNo')::integer, 0)
                           FROM public."POS_settings" WHERE id = %s""",
                        (branch,),
                    )
                    order_no = cursor.fetchone()[0]
                await_print = {
                    "id": request_id, "tableId": table_id, "tableName": booking["name"],
                    "hallId": booking["hallId"], "hallName": booking.get("hallName", ""),
                    "posId": branch, "posManagerId": manager, "paymentType": "1",
                    "kitchenPrint": True, "isUpdated": not fresh, "cartItems": new_lines,
                    "orderNo": order_no or 0,
                }
                cursor.execute(
                    """UPDATE public.customer_table_sessions SET booking_started_at = %s, order_no = %s
                       WHERE table_id = %s""", (str(booking["bookFrom"]), order_no, table_id),
                )
                cursor.execute(
                    """UPDATE public.customer_table_orders SET status = 'accepted',
                         decision_by = %s, decision_at = clock_timestamp(),
                         print_payload = %s::jsonb WHERE request_id = %s""",
                    (user['sub'], json.dumps(await_print), request_id),
                )
                _queue_order(cursor, request_id, manager, branch, "accepted")
                return {"status": "accepted", "print": await_print}


def _reservation_lines(cursor, items, manager, branch):
    cursor.execute(
        """SELECT id, data FROM public."Categories"
           WHERE id = ANY(%s) AND data->>'posManagerId' = %s
             AND data->>'posId' = %s AND data->>'active' = 'true'
             AND COALESCE(data->>'rawMaterials', 'false') <> 'true'
             AND data->>'categoryType' IN ('3', '4', '5')""",
        ([line["id"] for line in items], manager, branch),
    )
    categories = dict(cursor.fetchall())
    lines = []
    for line in items:
        item = categories.get(line["id"])
        if item is None:
            raise HTTPException(409, "صنف من الطلب صار غير متاح.")
        price = line["unitPriceMills"] / 1000
        quantity = line["quantity"]
        tax = float(item.get("taxPercent") or 0)
        lines.append({
            "id": str(uuid4()), "categoryId": line["id"],
            "categoryArName": item.get("ar_name") or line["name"],
            "categoryEnName": item.get("en_name") or "",
            "barcode": (item.get("serialNo") or "") + "_" + uuid4().hex,
            "posId": branch, "posManagerId": manager, "mainItemId": item.get("mainItemId") or "",
            "subItemId": item.get("subItemId") or "", "stockId": item.get("stockId") or "",
            "stockName": item.get("stockName") or "", "printerId": item.get("printerId") or "",
            "quantityType": item.get("quantityType") or "", "quantity": quantity,
            "price": price, "baseTotal": price * quantity, "totalPrice": price * quantity,
            "discountAmount": 0, "discountPercent": 0,
            "purchasePrice": float(item.get("purchasePrice") or 0),
            "tax": tax, "taxAmount": price * quantity * tax / 100,
            "isPrinted": True,
        })
    return lines

install_public_menu(app, get_connection)
install_customer_table_orders(app, get_connection, get_current_user)
# End Magic Customers HTTP routes

if __name__ == "__main__":
    import uvicorn
    uvicorn.run(
        app,
        host="0.0.0.0", 
        port=9602
    )

"""
VinFast Battery — Unified API Server
Hợp nhất Data + AI + Admin vào 1 service duy nhất.
Firebase Auth middleware + RBAC (user/admin).

Port: 5000
"""
import sys
from typing import TYPE_CHECKING

if TYPE_CHECKING:
    from google.cloud.firestore_v1.client import Client as FirestoreClient
if sys.platform == 'win32':
    try:
        sys.stdout.reconfigure(encoding='utf-8', errors='replace')
        sys.stderr.reconfigure(encoding='utf-8', errors='replace')
    except Exception:
        pass

import os
try:
    from dotenv import load_dotenv
    _server_dir = os.path.dirname(os.path.abspath(__file__))
    for _env_candidate in [
        os.path.join(_server_dir, '.env'),
        os.path.join(_server_dir, '.env.local'),
        os.path.join(_server_dir, '..', '.env'),
    ]:
        if os.path.isfile(_env_candidate):
            load_dotenv(_env_candidate, override=False)
except Exception:
    pass
import io
import csv
import html
import uuid
import re
import json
import hashlib
from csv_security import csv_text
from telemetry_schema import TelemetryValidationError, normalize_telemetry
from sync_writes import commit_owned_writes, valid_document_id
from request_limits import rate_limit
from vehicle_catalog import (
    PERSONAL_VEHICLE_FIELDS,
    create_catalog_blueprint,
    create_user_vehicle,
    read_many,
)
import math
import random
import functools
import glob
import warnings
import time

import request_timing
import threading
from concurrent.futures import ThreadPoolExecutor, wait
import numpy as np
from datetime import datetime, timedelta, timezone
from flask import Flask, jsonify, Response, redirect, send_file, g, stream_with_context
from auth_context import AuthenticatedRequest, request
from flask_cors import CORS
from werkzeug.exceptions import HTTPException

_RUNTIME_ENV = os.environ.get('APP_ENV', os.environ.get('FLASK_ENV', 'development')).strip().lower()
_IS_PRODUCTION = _RUNTIME_ENV in ('prod', 'production')

try:
    import joblib
except Exception:
    joblib = None

try:
    import pandas as pd
except Exception:
    pd = None

try:
    from ai_server.model_store import ModelStore
    from ai_server.registry import list_groups as ai_list_groups, list_types as ai_list_types
except Exception:
    ModelStore = None
    ai_list_groups = None
    ai_list_types = None

# ═══════════════════════════════════════════════════════════════
# CONSUMPTION MODEL LOADER (ev_soc_pipeline.pkl)
# ═══════════════════════════════════════════════════════════════
_consumption_model = None
_consumption_model_status = 'not_loaded'
_consumption_model_error = None

def _load_consumption_model():
    """Load sklearn Pipeline from ev_soc_pipeline.pkl.
    Search order: EV_SOC_MODEL_PATH env, then relative paths."""
    global _consumption_model, _consumption_model_status, _consumption_model_error
    if not joblib:
        _consumption_model_status = 'dependency_missing'
        _consumption_model_error = 'joblib not installed'
        print('⚠ Consumption model: joblib not available')
        return

    root = os.path.dirname(os.path.abspath(__file__))
    candidates = []
    env_path = os.environ.get('EV_SOC_MODEL_PATH', '').strip()
    if env_path:
        candidates.append(env_path)
    candidates += [
        os.path.join(root, 'ev_soc_pipeline.pkl'),
        os.path.join(root, '..', 'ev_soc_pipeline.pkl'),
        os.path.join(root, 'models', 'ev_soc_pipeline.pkl'),
        # The repository copy (the old root duplicate was removed, QA 131).
        os.path.join(root, 'models', 'soc', 'v_legacy-1.pkl'),
    ]

    for path in candidates:
        if os.path.isfile(path):
            try:
                with warnings.catch_warnings():
                    warnings.simplefilter('ignore')
                    _consumption_model = joblib.load(path)
                _consumption_model_status = 'loaded'
                print(f'✅ Consumption model loaded: {path}')
                return
            except Exception as e:
                _consumption_model_error = str(e)
                _consumption_model_status = 'load_error'
                print(f'⚠ Consumption model load error: {e}')
                return

    _consumption_model_status = 'file_not_found'
    _consumption_model_error = 'ev_soc_pipeline.pkl not found'
    print('⚠ Consumption model: file not found')

if _RUNTIME_ENV != 'testing':
    _load_consumption_model()

# 19 feature names expected by ev_soc_pipeline
_CONSUMPTION_FEATURES = [
    'distance_km', 'duration_min', 'speed_avg_kmh', 'speed_max_kmh',
    'acceleration_avg', 'deceleration_avg', 'altitude_gain_m', 'altitude_loss_m',
    'temperature_c', 'payload_kg', 'tire_pressure_psi', 'hvac_on',
    'headlights_on', 'rain', 'traffic_factor', 'road_type',
    'soc_start', 'vehicle_age_months', 'odometer_km',
]

def _build_consumption_features(body: dict) -> tuple[list, int]:
    """Build 19-dim feature vector from request body.
    Supports two modes:
    1. Full features: client sends all 19 fields.
    2. Minimal context: client sends distance, payload, speed/efficiency
       history — server infers the rest with fixed rules + clamp.
    Returns (features_list, inferred_count)."""
    features = body.get('features', {})
    inferred = 0

    # Convenience aliases
    distance = features.get('distance_km', body.get('distance', body.get('distanceKm', 0)))
    soc_start = features.get('soc_start', body.get('socStart', body.get('currentBattery', 80)))
    payload_kg = features.get('payload_kg', body.get('payloadKg', 75))  # default 1 người ~75kg
    speed_avg = features.get('speed_avg_kmh', body.get('avgSpeed', 0))
    odometer = features.get('odometer_km', body.get('odometerKm', body.get('odometer', 5000)))
    vehicle_age = features.get('vehicle_age_months', body.get('vehicleAgeMonths', 12))

    # Auto-infer missing fields
    if speed_avg <= 0:
        speed_avg = max(25.0, min(60.0, distance / max(distance / 30.0, 0.1)))
        inferred += 1

    duration = features.get('duration_min')
    if duration is None:
        duration = (distance / max(speed_avg, 1)) * 60  # minutes
        inferred += 1

    speed_max = features.get('speed_max_kmh')
    if speed_max is None:
        speed_max = speed_avg * 1.6
        inferred += 1

    acc_avg = features.get('acceleration_avg')
    if acc_avg is None:
        acc_avg = 0.8  # m/s^2 moderate
        inferred += 1

    dec_avg = features.get('deceleration_avg')
    if dec_avg is None:
        dec_avg = -0.9
        inferred += 1

    alt_gain = features.get('altitude_gain_m', 0)
    alt_loss = features.get('altitude_loss_m', 0)
    if alt_gain == 0 and alt_loss == 0:
        alt_gain = distance * 2.0  # mild terrain assumption
        alt_loss = distance * 2.0
        inferred += 2

    temp = features.get('temperature_c')
    if temp is None:
        temp = 30.0  # Vietnam average
        inferred += 1

    tire = features.get('tire_pressure_psi')
    if tire is None:
        tire = 32.0
        inferred += 1

    hvac = features.get('hvac_on', 0)
    headlights = features.get('headlights_on', 0)
    rain = features.get('rain', 0)
    traffic = features.get('traffic_factor', 1.0)
    road_type = features.get('road_type', 1)  # 0=highway 1=urban 2=mixed

    row = [
        float(distance), float(duration), float(speed_avg), float(speed_max),
        float(acc_avg), float(dec_avg), float(alt_gain), float(alt_loss),
        float(temp), float(payload_kg), float(tire), int(hvac),
        int(headlights), int(rain), float(traffic), int(road_type),
        float(soc_start), float(vehicle_age), float(odometer),
    ]
    return row, inferred

def _heuristic_consumption(distance: float, soc_start: float, payload_kg: float,
                           speed_avg: float) -> dict:
    """Rule-based fallback when ML model is unavailable."""
    # Base: ~1.2 km per 1% for VinFast Feliz
    base_efficiency = 1.2
    # Payload adjustment: +30% drain per extra 75kg above solo rider
    payload_factor = 1.0 + max(0, (payload_kg - 75) / 75) * 0.3
    # Speed penalty: above 45 km/h, efficiency drops
    speed_factor = 1.0 + max(0, (speed_avg - 45) / 45) * 0.15

    drain_pct = (distance / base_efficiency) * payload_factor * speed_factor
    drain_pct = max(0.0, min(100.0, drain_pct))
    remaining = max(0.0, soc_start - drain_pct)
    enough = remaining >= 5.0

    return {
        'predictedConsumptionPercent': round(drain_pct, 2),
        'estimatedBatteryDrainPercent': round(drain_pct, 2),
        'predictedRemainingSocPercent': round(remaining, 2),
        'isEnoughForTrip': enough,
        'confidence': 35.0,
        'modelSource': 'heuristic-fallback',
        'inferredFeatureCount': 19,
    }

# ═══════════════════════════════════════════════════════════════
# FIREBASE ADMIN SDK
# ═══════════════════════════════════════════════════════════════
_firebase_available = False
_firestore_db: "FirestoreClient | None" = None
_firebase_auth = None
_firebase_messaging = None
_allow_demo_data = os.environ.get('ALLOW_DEMO_DATA', '0').lower() in ('1', 'true', 'yes')

def _find_service_account_path() -> str | None:
    """
    Tìm file service-account hợp lệ theo thứ tự ưu tiên:
    1) GOOGLE_APPLICATION_CREDENTIALS
    2) Các tên file phổ biến trong thư mục project
    """
    root = os.path.dirname(os.path.abspath(__file__))
    env_path = os.environ.get('GOOGLE_APPLICATION_CREDENTIALS', '').strip()
    # Production must use an explicitly supplied credential path or the
    # FIREBASE_CREDENTIALS_JSON environment variable; never auto-discover a
    # key file that happens to be present in the application directory.
    if _IS_PRODUCTION and not env_path:
        return None
    candidates = []
    if env_path:
        candidates.append(env_path)
    for name in (
        'serviceAccountKey.json',
        'service-account-key.json',
        'firebase-adminsdk.json',
        'firebase-service-account.json',
    ):
        candidates.append(os.path.join(root, name))
        candidates.append(os.path.join(root, 'secrets', name))

    for path in candidates:
        if path and os.path.isfile(path):
            return path

    # Fallback: tìm theo pattern phổ biến (ví dụ file tải từ Firebase Console)
    patterns = (
        os.path.join(root, '*firebase-adminsdk*.json'),
        os.path.join(root, '*service*account*.json'),
        os.path.join(root, 'secrets', '*firebase-adminsdk*.json'),
        os.path.join(root, 'secrets', '*service*account*.json'),
    )
    for pattern in patterns:
        matches = sorted(glob.glob(pattern))
        if matches:
            return matches[0]
    return None

def _load_firebase_cred_from_env():
    """
    Load Firebase credential from FIREBASE_CREDENTIALS_JSON.

    Docker deployments historically used a Base64-encoded service-account JSON,
    but Docker Compose also supports a compact raw JSON value in an ignored env
    file. Accept both forms so a valid local setup never silently falls back to
    in-memory storage after a server migration.

    Base64 remains convenient for CI; neither representation is logged.
    """
    import base64, json as _json, tempfile
    raw = os.environ.get('FIREBASE_CREDENTIALS_JSON', '').strip()
    if not raw:
        return None
    try:
        if raw.startswith('{'):
            data = _json.loads(raw)
        else:
            decoded = base64.b64decode(raw, validate=True).decode('utf-8')
            data = _json.loads(decoded)
        if not isinstance(data, dict) or not data.get('project_id'):
            raise ValueError('service account JSON không có project_id')
        tmp = tempfile.NamedTemporaryFile(mode='w', suffix='.json', delete=False)
        _json.dump(data, tmp)
        tmp.close()
        return tmp.name
    except Exception as exc:
        print(f'⚠ Không thể parse FIREBASE_CREDENTIALS_JSON: {exc}')
        return None

try:
    if _RUNTIME_ENV == 'testing':
        raise RuntimeError('Firebase initialization disabled in isolated tests')
    import firebase_admin
    from firebase_admin import credentials, firestore, auth as fb_auth, messaging
    from google.cloud.firestore_v1.client import Client as FirestoreClient

    # Ưu tiên 1: FIREBASE_CREDENTIALS_JSON (base64) — dùng cho Docker
    cred_path = _load_firebase_cred_from_env()
    if cred_path:
        print('🔐 Firebase: dùng FIREBASE_CREDENTIALS_JSON (base64 env var)')
    else:
        # Ưu tiên 2: file trên đĩa (local dev)
        cred_path = _find_service_account_path()

    if cred_path:
        cred = credentials.Certificate(cred_path)
        firebase_admin.initialize_app(cred)
        os.environ['GOOGLE_APPLICATION_CREDENTIALS'] = cred_path
        print(f'✅ Firebase Admin SDK initialized with service account: {cred_path}')
    else:
        firebase_admin.initialize_app()
        print('✅ Firebase Admin SDK initialized with Application Default Credentials')
    client = firestore.client()
    if not isinstance(client, FirestoreClient):
        raise TypeError('The API requires a synchronous Firestore client')
    _firestore_db = client
    _firebase_auth = fb_auth
    _firebase_messaging = messaging
    _firebase_available = True
except Exception as e:
    print(f'⚠ Firebase Admin SDK not available: {e}')
    print('  → Sử dụng in-memory fallback')
    print('  → Docker: set FIREBASE_CREDENTIALS_JSON=<base64 của file key.json>')
    print('  → Local:  đặt file serviceAccountKey.json cạnh server.py')
    if _IS_PRODUCTION:
        raise RuntimeError(
            'Firebase Admin SDK bắt buộc phải khởi tạo thành công trong production'
        ) from e

# ═══════════════════════════════════════════════════════════════
# FLASK APP
# ═══════════════════════════════════════════════════════════════
app = Flask(__name__)
app.request_class = AuthenticatedRequest
app.config['MAX_CONTENT_LENGTH'] = 65 * 1024 * 1024
_cors_origins_raw = os.environ.get('CORS_ORIGINS', '').strip()
if _IS_PRODUCTION and not _cors_origins_raw:
    raise RuntimeError('CORS_ORIGINS phải được cấu hình trong môi trường production')
def _clean_cors_origin(origin_str: str) -> str:
    from urllib.parse import urlparse
    val = origin_str.strip()
    if not val or val == '*':
        return val
    p = urlparse(val)
    if p.scheme and p.netloc:
        return f"{p.scheme}://{p.netloc}"
    return val.rstrip('/')


_cors_origins = [_clean_cors_origin(origin) for origin in _cors_origins_raw.split(',') if origin.strip()]
_cors_origins = [o for o in _cors_origins if o]
if _IS_PRODUCTION and '*' in _cors_origins:
    raise RuntimeError('CORS_ORIGINS không được dùng wildcard trong production')
CORS(app, origins=_cors_origins or ['http://localhost:3000', 'http://127.0.0.1:3000'])
app.secret_key = os.urandom(24)


_INCOMING_REQUEST_ID = re.compile(r'^[A-Za-z0-9_-]{8,64}$')


def _request_id() -> str:
    """Return the stable request id for the current HTTP request.

    A well-formed incoming ``X-Request-Id`` (app, dashboard) is kept so one id
    follows the request end to end (Task 125); otherwise a new one is made."""
    current = getattr(g, 'request_id', None)
    if current:
        return current
    incoming = (request.headers.get('X-Request-Id') or '').strip()
    current = incoming if _INCOMING_REQUEST_ID.match(incoming) else str(uuid.uuid4())[:12]
    g.request_id = current
    return current


@app.before_request
def assign_request_id():
    _request_id()
    g.request_started = time.perf_counter()
    from deployment_policy import staging_hardware_guard
    return staging_hardware_guard()


@app.after_request
def add_security_headers(response):
    """Apply defense-in-depth headers even when the API is reached directly."""
    response.headers.setdefault('X-Content-Type-Options', 'nosniff')
    response.headers.setdefault('X-Frame-Options', 'DENY')
    response.headers.setdefault('Referrer-Policy', 'strict-origin-when-cross-origin')
    response.headers.setdefault('Permissions-Policy', 'camera=(), microphone=(), geolocation=()')
    response.headers.setdefault('Cross-Origin-Opener-Policy', 'same-origin')
    response.headers.setdefault('Content-Security-Policy', "default-src 'none'; frame-ancestors 'none'; base-uri 'none'")
    if request.is_secure or request.headers.get('X-Forwarded-Proto', '').lower() == 'https':
        response.headers.setdefault('Strict-Transport-Security', 'max-age=31536000')
    if request.path.startswith('/api/'):
        response.headers.setdefault('Cache-Control', 'no-store')
        response.headers.setdefault('X-Request-Id', _request_id())
        # Preserve the existing wire shape while adding the fields needed by
        # the typed mobile client.  Non-JSON responses (for example OPTIONS)
        # are left untouched.
        payload = response.get_json(silent=True)
        if isinstance(payload, dict):
            payload.setdefault('requestId', _request_id())
            payload.setdefault('success', response.status_code < 400)
            if payload.get('success') is False:
                error = payload.get('error')
                if isinstance(error, dict):
                    # Blueprint routes send error={code,message,retryable}:
                    # surface the same envelope fields as server.py routes
                    # (AGENTS 3.1) instead of a dict userMessage (Task 125).
                    payload.setdefault('code', error.get('code') or f'HTTP_{response.status_code}')
                    if error.get('retryable') is not None:
                        payload.setdefault('retryable', bool(error.get('retryable')))
                    error = error.get('message')
                message = payload.get('userMessage') or error or 'Yêu cầu thất bại'
                payload.setdefault('userMessage', message)
                payload.setdefault('error', message)
                payload.setdefault('retryable', response.status_code >= 500 or response.status_code == 429)
                payload.setdefault('code', f'HTTP_{response.status_code}')
                payload.setdefault('statusCode', response.status_code)
            response.set_data(json.dumps(payload, ensure_ascii=False, separators=(',', ':')))
            response.headers['Content-Type'] = 'application/json; charset=utf-8'
            response.headers.pop('Content-Length', None)
        _log_request(response)
    return response


def _internal_error(exc: BaseException):
    """500 without internals (Task 125): the detail goes to the log with the
    request id; the client gets a fixed, Vietnamese envelope."""
    print(f'[error] rid={_request_id()} route={getattr(request.url_rule, "rule", "?")} '
          f'type={type(exc).__name__}', flush=True)
    return jsonify({'success': False, 'code': 'internalError',
                    'error': 'Máy chủ gặp lỗi khi xử lý yêu cầu. Hãy thử lại.'}), 500


_QUIET_PATHS = frozenset({'/api/health', '/api/ready'})


_ERROR_CODE_RE = re.compile(r'^[A-Za-z0-9_.:-]{1,64}$')


def _error_code(response) -> str | None:
    """The envelope's machine code of an error response (never free text,
    so no user data reaches the log)."""
    if response.status_code < 400 or response.direct_passthrough:
        return None
    try:
        body = response.get_json(silent=True)
    except Exception:
        return None
    if not isinstance(body, dict):
        return None
    error = body.get('error')
    code = body.get('code') or (error.get('code') if isinstance(error, dict) else None)
    code = str(code or '')
    return code if _ERROR_CODE_RE.match(code) else None


def _log_request(response) -> None:
    """One JSON line per API request (Task 125: production had no access log).
    The route template, not the concrete path, so ids never reach logs."""
    if request.path in _QUIET_PATHS:
        return
    started = getattr(g, 'request_started', None)
    rule = getattr(request.url_rule, 'rule', None) or 'unmatched'
    entry = {
        'rid': _request_id(), 'method': request.method, 'route': rule,
        'status': response.status_code,
        'ms': int((time.perf_counter() - started) * 1000) if started else None,
    }
    code = _error_code(response)
    if code:
        # Why it failed (QA 129: five 503s on /live had no cause in the log).
        entry['code'] = code
    steps = request_timing.marks()
    if steps:
        entry['steps'] = steps
    try:
        print('[access] ' + json.dumps(entry, separators=(',', ':')), flush=True)
    except Exception:
        pass


@app.route('/', methods=['GET'])
@app.route('/dashboard', methods=['GET'])
def open_dashboard():
    """Redirect root URL to React Admin Portal."""
    dashboard_url = os.environ.get('DASHBOARD_URL', 'http://localhost:3000')
    return redirect(dashboard_url, code=302)

def _parse_admin_emails(raw: str) -> set[str]:
    return {
        e.strip().lower()
        for e in (raw or '').split(',')
        if e.strip()
    }


# Admin email allowlist
# - Có thể truyền nhiều email bằng dấu phẩy
# - Hỗ trợ wildcard "*" cho môi trường local/dev
# Never grant administrator access from a built-in/demo address. Development
# may leave this empty and use Firebase custom claims; production must provide
# an explicit allow-list through the environment.
_admin_emails_raw = os.environ.get('ADMIN_EMAILS', '').strip()
if _IS_PRODUCTION and not _admin_emails_raw:
    raise RuntimeError('ADMIN_EMAILS phải được cấu hình trong môi trường production')
ADMIN_EMAILS = _parse_admin_emails(_admin_emails_raw)
if _IS_PRODUCTION and '*' in ADMIN_EMAILS:
    raise RuntimeError('ADMIN_EMAILS=* chỉ được phép trong môi trường development')

# In-memory fallback stores
_local_profiles: dict = {}
_local_audit: list = []
_local_push_tokens: dict = {}
_local_push_deliveries: set = set()

# Mobile foreground bootstrap is intentionally cheap.  Catalog metadata is
# shared by all users and notification counts are cached per user so opening
# the app repeatedly does not issue the same Firestore reads.
_mobile_catalog_meta_cache: tuple[float, int] | None = None
_mobile_unread_cache: dict[str, tuple[float, int]] = {}
_mobile_bootstrap_lock = threading.RLock()


# ═══════════════════════════════════════════════════════════════
# AUTH MIDDLEWARE
# ═══════════════════════════════════════════════════════════════
# Task 122: a GET poll (/live, /status, …) re-uses a successful revocation
# check of the same token for 5 minutes. Signature and expiry are still
# verified on every request; state-changing requests (ON/OFF/safety/redeem)
# always ask Firebase whether the token was revoked.
_REVOCATION_CHECK_TTL_SECONDS = 300
_revocation_checked: dict[str, float] = {}
_revocation_lock = threading.Lock()


def _revocation_recently_checked(token: str) -> bool:
    key = hashlib.sha256(token.encode('utf-8')).hexdigest()
    with _revocation_lock:
        expiry = _revocation_checked.get(key)
        return expiry is not None and expiry > time.monotonic()


def _remember_revocation_check(token: str) -> None:
    key = hashlib.sha256(token.encode('utf-8')).hexdigest()
    now = time.monotonic()
    with _revocation_lock:
        if len(_revocation_checked) > 2000:
            for stale in [k for k, v in _revocation_checked.items() if v <= now]:
                _revocation_checked.pop(stale, None)
            if len(_revocation_checked) > 2000:
                _revocation_checked.clear()
        _revocation_checked[key] = now + _REVOCATION_CHECK_TTL_SECONDS


def _verify_token():
    """
    Verify Firebase ID token từ Authorization header.
    Trả (uid, email, role) hoặc (None, None, None) nếu không xác thực được.
    """
    request._auth_failure = None
    auth_header = request.headers.get('Authorization', '')
    if not auth_header.startswith('Bearer '):
        request._auth_failure = 'unauthorized'
        return None, None, None

    token = auth_header[7:]
    if not _firebase_available or not _firebase_auth:
        request._auth_failure = 'authUnavailable'
        return None, None, None

    try:
        read_only = request.method in ('GET', 'HEAD')
        check_revoked = not (read_only and _revocation_recently_checked(token))
        try:
            decoded = _firebase_auth.verify_id_token(token, check_revoked=check_revoked)
        except TypeError:  # lightweight test doubles retain the old signature
            decoded = _firebase_auth.verify_id_token(token)
        if check_revoked:
            _remember_revocation_check(token)
        # QA 138: deleting one's own account needs a recent sign-in.
        request._auth_time = decoded.get('auth_time')
        uid = decoded.get('uid', '')
        email = decoded.get('email', '')
        email_norm = (email or '').strip().lower()
        # Admin check: custom claim hoặc allowlist email
        role = 'admin' if (
            decoded.get('admin') is True or email_norm in (set(ADMIN_EMAILS) - {'*'})
        ) else 'user'
        if decoded.get('accountDisabled') is True:
            request._auth_failure = 'accountDisabled'
            return None, None, None
        # Firebase Auth is authoritative here.  Reading the Firestore profile
        # on every request both burns quota and can turn a temporary
        # RESOURCE_EXHAUSTED error into a misleading 401.  Account disable
        # operations disable Auth and revoke refresh tokens, which is checked
        # by verify_id_token(check_revoked=True).
        return uid, email, role
    except Exception as exc:
        error_name = type(exc).__name__
        token_errors = {
            'InvalidIdTokenError', 'ExpiredIdTokenError', 'RevokedIdTokenError',
            'UserDisabledError', 'CertificateFetchError', 'InvalidArgumentError',
        }
        request._auth_failure = 'invalidToken' if error_name in token_errors else 'authUnavailable'
        return None, None, None


def require_auth(f):
    """Decorator: yêu cầu đăng nhập."""
    @functools.wraps(f)
    def decorated(*args, **kwargs):
        uid, email, role = _verify_token()
        if not uid:
            if getattr(request, '_auth_failure', None) == 'authUnavailable':
                return jsonify({'success': False, 'error': 'Authentication service is temporarily unavailable.', 'code': 'authUnavailable'}), 503
            return jsonify({'success': False, 'error': 'Unauthorized — cần đăng nhập', 'code': getattr(request, '_auth_failure', None) or 'unauthorized'}), 401
        request._uid = uid
        request._email = email
        request._role = role
        return f(*args, **kwargs)
    return decorated


_DEV_ADMIN_KEY = os.environ.get('DEV_ADMIN_KEY', '').strip()

def _dev_admin_allowed():
    """Explicit local-only escape hatch. A Bearer identity is never overridden."""
    return (
        not _IS_PRODUCTION
        and request.remote_addr in ('127.0.0.1', '::1')
        and os.environ.get('ALLOW_DEV_ADMIN_KEY', '').lower() == 'true'
        and not request.headers.get('Authorization')
        and bool(_DEV_ADMIN_KEY)
        and request.headers.get('X-Admin-Key') == _DEV_ADMIN_KEY
    )

def _retired_route(f):
    """Task 125: legacy endpoint no client calls any more. It used to run
    without authentication (cross-account reads, unbounded Firestore reads),
    so it answers 410 without executing; the body is kept until cleanup."""
    @functools.wraps(f)
    def decorated(*args, **kwargs):
        return jsonify({'success': False, 'code': 'endpointRetired',
                        'error': 'Endpoint đã ngừng hỗ trợ.'}), 410
    return decorated


def require_admin(f):
    """Decorator: yêu cầu quyền admin."""
    @functools.wraps(f)
    def decorated(*args, **kwargs):
        # Dev bypass: X-Admin-Key header (only when Firebase not available or key matches)
        if _dev_admin_allowed():
            request._uid = 'dev-admin'
            request._email = 'dev@local'
            request._role = 'admin'
            return f(*args, **kwargs)

        uid, email, role = _verify_token()
        if not uid:
            if getattr(request, '_auth_failure', None) == 'authUnavailable':
                return jsonify({'success': False, 'error': 'Authentication service is temporarily unavailable.', 'code': 'authUnavailable'}), 503
            return jsonify({'success': False, 'error': 'Unauthorized', 'code': getattr(request, '_auth_failure', None) or 'unauthorized'}), 401
        if role != 'admin':
            return jsonify({'success': False, 'error': 'Forbidden — cần quyền admin', 'code': 'forbidden'}), 403
        request._uid = uid
        request._email = email
        request._role = role
        return f(*args, **kwargs)
    return decorated


# ═══════════════════════════════════════════════════════════════
# AUDIT LOG HELPER
# ═══════════════════════════════════════════════════════════════
def _audit_entry(action: str, entity: str, entity_id: str, actor_uid: str,
                 actor_email: str = '', details: dict = None) -> dict:
    return {
        'id': str(uuid.uuid4()),
        'action': action,
        'entity': entity,
        'entityId': entity_id,
        'actorUid': actor_uid,
        'actorEmail': actor_email,
        'details': details or {},
        'timestamp': datetime.now(timezone.utc).isoformat().replace('+00:00', 'Z'),
    }


def _audit(action: str, entity: str, entity_id: str, actor_uid: str,
           actor_email: str = '', details: dict = None):
    entry = _audit_entry(action, entity, entity_id, actor_uid, actor_email, details)
    if _firebase_available and _firestore_db:
        _firestore_db.collection('AuditLogs').add(entry)
    else:
        _local_audit.append(entry)


# ═══════════════════════════════════════════════════════════════
# FIRESTORE HELPERS
# ═══════════════════════════════════════════════════════════════
ENTITIES = {
    'vehicles': 'Vehicles',
    'charge-logs': 'ChargeLogs',
    'charge-samples': 'ChargeSamples',
    'trip-logs': 'TripLogs',
    'maintenance': 'MaintenanceTasks',
    'telemetry': 'TelemetryPoints',
}


def _fs():
    """Get Firestore client hoặc None."""
    return _firestore_db


def _utcnow():
    return datetime.now(timezone.utc).isoformat().replace('+00:00', 'Z')


def _hard_delete_collection(col_name: str, batch_size: int = 300) -> int:
    """Hard-delete toàn bộ document trong 1 collection."""
    deleted = 0
    if not _fs():
        return 0
    while True:
        docs = list(_fs().collection(col_name).limit(batch_size).stream())
        if not docs:
            break
        batch = _fs().batch()
        for doc in docs:
            batch.delete(doc.reference)
        batch.commit()
        deleted += len(docs)
        if len(docs) < batch_size:
            break
    return deleted


def _ensure_schema(data: dict, entity: str) -> dict:
    """Bổ sung các field chuẩn hóa nếu thiếu."""
    now = _utcnow()
    data.setdefault('createdAt', now)
    data['updatedAt'] = now
    data.setdefault('isDeleted', False)
    data.setdefault('deletedAt', None)
    data.setdefault('deletedBy', None)
    return data


# ═══════════════════════════════════════════════════════════════
# HEALTH CHECK
# ═══════════════════════════════════════════════════════════════
@app.route('/api/health', methods=['GET'])
def health_check():
    """Minimal liveness probe; dependency state belongs to /api/ready."""
    return jsonify({
        'success': True,
        'status': 'ok',
        'service': 'VinFast Battery Unified API',
        'requestId': _request_id(),
    })

    return jsonify({
        'status': 'ok',
        'service': 'VinFast Battery — Unified API',
        'version': '4.1',
        'firebaseConnected': _firebase_available,
        'consumptionModel': {
            'status': _consumption_model_status,
            'available': _consumption_model is not None,
            'error': _consumption_model_error,
        },
        'endpoints': [
            'GET  /api/health',
            'POST /api/auth/set-admin',
            'GET  /api/user/vehicles',
            'CRUD /api/admin/...',
            'POST /api/ai/predict-degradation',
            'POST /api/ai/predict-consumption',
            'POST /api/ai/analyze-patterns',
            'POST /api/ai/train-vehicle-profile',
            'GET  /api/ai/profile-status/<vehicleId>',
            'POST /api/telemetry',
        ],
    })


@app.route('/api/ready', methods=['GET'])
def readiness_check():
    """Dependency-aware readiness probe used by the public ingress.

    Firebase is required for authentication/profile/vehicle operations.  AI
    is deliberately reported as degraded rather than making the core mobile
    API unavailable: the app can still complete onboarding and show cached
    data while prediction services recover.
    """
    firebase_ready = bool(_firebase_available and _fs())
    ai_ready = bool(_consumption_model is not None)
    payload = {
        'success': firebase_ready,
        'status': 'ready' if firebase_ready else 'not_ready',
        'data': {
            'service': 'VinFast Battery — Unified API',
            'firebase': 'ready' if firebase_ready else 'unavailable',
            'ai': 'ready' if ai_ready else 'degraded',
            'dependencies': {
                'firebase': firebase_ready,
                'ai': ai_ready,
            },
        },
        'requestId': _request_id(),
        'statusCode': 200,
    }
    if not firebase_ready:
        payload.update({
            'error': 'Dịch vụ dữ liệu chưa sẵn sàng',
            'userMessage': 'Máy chủ đang khởi động. Vui lòng thử lại sau.',
            'code': 'dependenciesUnavailable',
            'retryable': True,
        })
    return jsonify(payload), 200 if firebase_ready else 503


# ═══════════════════════════════════════════════════════════════
# AUTH ENDPOINTS
# ═══════════════════════════════════════════════════════════════
@app.route('/api/auth/me', methods=['GET'])
@require_auth
def auth_me():
    """Thông tin user hiện tại."""
    return jsonify({
        'success': True,
        'data': {
            'uid': request._uid,
            'email': request._email,
            'role': request._role,
        },
    })


@app.route('/api/auth/set-admin', methods=['POST'])
@require_admin
def set_admin():
    """Cấp quyền admin cho email (chỉ admin gọi được)."""
    data = request.get_json() or {}
    target_email = data.get('email', '').strip().lower()
    if not target_email:
        return jsonify({'success': False, 'error': 'email là bắt buộc'}), 400

    if _firebase_available and _firebase_auth:
        try:
            user = _firebase_auth.get_user_by_email(target_email)
            _firebase_auth.set_custom_user_claims(user.uid, {'admin': True})
            ADMIN_EMAILS.add(target_email)
            _audit('set_admin', 'User', user.uid, request._uid, request._email,
                   {'targetEmail': target_email})
            return jsonify({'success': True, 'message': f'{target_email} → admin'})
        except Exception as e:
            return jsonify({'success': False, 'error': str(e)}), 400

    ADMIN_EMAILS.add(target_email)
    return jsonify({'success': True, 'message': f'{target_email} → admin (local)'})


# ═══════════════════════════════════════════════════════════════
# USER PROFILE & ONBOARDING APIs
# ═══════════════════════════════════════════════════════════════
# QA 143: one odometer range everywhere (scan, learning, onboarding).
MAX_ODO_KM = 999_999
# Names the survey screen falls back to when it opened before registration
# finished writing the profile; never a reason to replace a real name.
_PLACEHOLDER_NAMES = {'bạn', 'ban', 'người dùng', 'nguoi dung', 'user'}


def onboarding_identity(existing: dict, name: str, phone) -> tuple[str, str]:
    """Name and phone the onboarding commit stores (QA 143).

    Registration writes name and phone first; the survey may commit a
    placeholder name or an empty phone. Keep the registered values then.
    """
    current_name = str(existing.get('name') or existing.get('displayName') or '').strip()
    new_name = str(name or '').strip()
    if current_name and (not new_name or new_name.lower() in _PLACEHOLDER_NAMES):
        new_name = current_name
    new_phone = str(phone or '').strip()[:20]
    if not new_phone:
        new_phone = str(existing.get('phone') or '').strip()[:20]
    return new_name[:100], new_phone


def validate_date_of_birth(dob_str: str) -> tuple[bool, str | None]:
    """Validate date of birth format YYYY-MM-DD, non-future, age <= 120."""
    if not isinstance(dob_str, str):
        return False, "Ngày sinh phải là chuỗi định dạng YYYY-MM-DD"
    dob_str = dob_str.strip()
    if not re.match(r'^\d{4}-\d{2}-\d{2}$', dob_str):
        return False, "Định dạng ngày sinh phải là YYYY-MM-DD"
    try:
        dt = datetime.strptime(dob_str, "%Y-%m-%d")
    except ValueError:
        return False, "Ngày sinh không hợp lệ"
    today = datetime.now(timezone.utc).date()
    dob_date = dt.date()
    if dob_date > today:
        return False, "Ngày sinh không thể ở tương lai"
    age = today.year - dob_date.year - ((today.month, today.day) < (dob_date.month, dob_date.day))
    if age < 16:
        return False, "Người dùng phải từ đủ 16 tuổi trở lên"
    if age > 120:
        return False, "Tuổi không hợp lệ (vượt quá 120 tuổi)"
    return True, None


@app.route('/api/mobile/registration-bootstrap', methods=['POST'])
@require_auth
def registration_bootstrap():
    """Idempotently create the profile required by the new-account flow.

    Firebase Auth is the account authority.  This endpoint deliberately does
    not create another Auth user, so a transient Firestore failure can safely
    be retried after registration without asking the owner to sign up again.
    """
    if not _fs():
        return jsonify({'success': False, 'error': 'Firestore unavailable', 'code': 'firestoreUnavailable'}), 503
    body = request.get_json(silent=True) or {}
    name = str(body.get('name') or '').strip()
    phone = str(body.get('phone') or '').strip()
    if len(name) > 100 or len(phone) > 20:
        return jsonify({'success': False, 'error': 'Invalid registration profile', 'code': 'invalidProfile'}), 400
    now_iso = datetime.now(timezone.utc).isoformat()
    payload = {
        'uid': request._uid,
        'email': request._email,
        'registrationFlowVersion': 2,
        'source': 'flutter_app',
        'updatedAt': now_iso,
    }
    if name:
        payload.update({'name': name, 'displayName': name})
    if phone:
        payload['phone'] = phone
    try:
        ref = _fs().collection('users').document(request._uid)
        ref.set(payload, merge=True)
        data = ref.get().to_dict() or payload
        return jsonify({'success': True, 'data': {
            'registrationFlowVersion': int(data.get('registrationFlowVersion') or 2),
            'isCompleted': bool(data.get('onboardingCompletedAt')),
            'onboardingCompletedAt': data.get('onboardingCompletedAt'),
        }})
    except Exception as exc:
        return jsonify({'success': False, 'error': f'Registration bootstrap failed: {exc}', 'code': 'bootstrapFailed'}), 503


@app.route('/api/user/profile', methods=['PATCH'])
@require_auth
def patch_user_profile():
    """Cập nhật thông tin cá nhân của user (name, phone, dateOfBirth)."""
    uid = request._uid
    if not _fs():
        return jsonify({'success': False, 'error': 'Firestore không khả dụng'}), 503
    body = request.get_json(silent=True) or {}
    if not isinstance(body, dict):
        return jsonify({'success': False, 'error': 'JSON object bắt buộc'}), 400

    updates = {}
    if 'name' in body:
        name = str(body['name']).strip()
        if not name or len(name) > 100:
            return jsonify({'success': False, 'error': 'Họ tên không được để trống và tối đa 100 ký tự'}), 400
        updates['name'] = name
        updates['displayName'] = name

    if 'phone' in body:
        phone = body['phone']
        if phone is not None:
            phone = str(phone).strip()
            if len(phone) > 20:
                return jsonify({'success': False, 'error': 'Số điện thoại tối đa 20 ký tự'}), 400
            updates['phone'] = phone
        else:
            updates['phone'] = ''

    if 'dateOfBirth' in body:
        dob = body['dateOfBirth']
        if dob:
            is_valid, err = validate_date_of_birth(str(dob))
            if not is_valid:
                return jsonify({'success': False, 'error': err}), 400
            updates['dateOfBirth'] = str(dob).strip()
        else:
            updates['dateOfBirth'] = None

    # Optional onboarding personalization fields.  Keep validation server
    # side so a forged mobile payload cannot write arbitrary profile keys.
    if 'avgDailyDistanceKm' in body:
        try:
            distance = float(body['avgDailyDistanceKm'])
        except (TypeError, ValueError):
            return jsonify({'success': False, 'error': 'Quãng đường trung bình không hợp lệ', 'code': 'invalidDistance'}), 400
        if not 0 <= distance <= 1000:
            return jsonify({'success': False, 'error': 'Quãng đường trung bình phải từ 0 đến 1000 km', 'code': 'invalidDistance'}), 400
        updates['avgDailyDistanceKm'] = distance
    if 'usagePurpose' in body:
        purpose = str(body['usagePurpose'] or '').strip()
        if len(purpose) > 80:
            return jsonify({'success': False, 'error': 'Mục đích sử dụng quá dài', 'code': 'invalidUsagePurpose'}), 400
        updates['usagePurpose'] = purpose
    if 'typicalSocWhenCharge' in body:
        try:
            typical_soc = float(body['typicalSocWhenCharge'])
        except (TypeError, ValueError):
            return jsonify({'success': False, 'error': 'Mức pin sạc thường dùng không hợp lệ', 'code': 'invalidTypicalSoc'}), 400
        if not 0 <= typical_soc <= 100:
            return jsonify({'success': False, 'error': 'Mức pin sạc thường dùng phải từ 0 đến 100%', 'code': 'invalidTypicalSoc'}), 400
        updates['typicalSocWhenCharge'] = typical_soc

    if not updates:
        return jsonify({'success': False, 'error': 'Không có trường thông tin nào để cập nhật'}), 400

    now_iso = datetime.now(timezone.utc).isoformat()
    updates['updatedAt'] = now_iso

    try:
        user_ref = _fs().collection('users').document(uid)
        user_ref.set(updates, merge=True)
        updated_doc = user_ref.get()
        data = updated_doc.to_dict() if (updated_doc and updated_doc.exists) else updates
        data['uid'] = uid
        return jsonify({'success': True, 'data': data})
    except Exception as e:
        return jsonify({'success': False, 'error': f'Lỗi cập nhật hồ sơ: {e}'}), 500


@app.route('/api/user/onboarding', methods=['GET'])
@require_auth
def get_user_onboarding():
    """Kiểm tra tiến độ onboarding của user hiện tại."""
    uid = request._uid
    if not _fs():
        return jsonify({'success': False, 'error': 'Firestore không khả dụng'}), 503

    try:
        user_doc = _fs().collection('users').document(uid).get()
        user_data = user_doc.to_dict() if (user_doc and user_doc.exists) else {}

        # Active vehicles
        active_vehicles = []
        veh_docs = _fs().collection('Vehicles').where('ownerUid', '==', uid).stream()
        for doc in veh_docs:
            d = doc.to_dict() or {}
            if d.get('isDeleted') is not True and d.get('isArchived') is not True:
                d['vehicleId'] = doc.id
                active_vehicles.append(d)

        name = user_data.get('name') or user_data.get('displayName') or ''
        is_profile_complete = bool(name and name.strip())
        onboarding_completed_at = user_data.get('onboardingCompletedAt')
        reg_version = user_data.get('registrationFlowVersion', 1)
        shelly_status = user_data.get(
            'shellyOnboardingStatus',
            'skipped' if onboarding_completed_at else 'pending'
        )

        return jsonify({
            'success': True,
            'data': {
                'registrationFlowVersion': reg_version,
                'isCompleted': bool(onboarding_completed_at),
                'onboardingCompletedAt': onboarding_completed_at,
                'profile': {
                    'name': name,
                    'phone': user_data.get('phone', ''),
                    'dateOfBirth': user_data.get('dateOfBirth'),
                    'avgDailyDistanceKm': user_data.get('avgDailyDistanceKm'),
                    'usagePurpose': user_data.get('usagePurpose'),
                    'typicalSocWhenCharge': user_data.get('typicalSocWhenCharge'),
                    'isComplete': is_profile_complete,
                },
                'vehicle': {
                    'hasVehicle': len(active_vehicles) > 0,
                    'count': len(active_vehicles),
                    'vehicles': active_vehicles,
                },
                'shelly': {
                    'status': shelly_status,
                },
            },
        })
    except Exception as e:
        return jsonify({'success': False, 'error': f'Lỗi kiểm tra onboarding: {e}'}), 500


@app.route('/api/user/onboarding/complete', methods=['POST'])
@require_auth
def complete_user_onboarding():
    """Xác nhận hoàn thành onboarding khi thỏa mãn họ tên + ít nhất 1 xe active."""
    uid = request._uid
    if not _fs():
        return jsonify({'success': False, 'error': 'Firestore không khả dụng'}), 503

    try:
        user_ref = _fs().collection('users').document(uid)
        user_doc = user_ref.get()
        user_data = user_doc.to_dict() if (user_doc and user_doc.exists) else {}

        name = user_data.get('name') or user_data.get('displayName') or ''
        if not name or not name.strip():
            return jsonify({'success': False, 'error': 'Hồ sơ phải có họ tên trước khi hoàn tất onboarding'}), 400

        # Check at least 1 active vehicle
        veh_docs = _fs().collection('Vehicles').where('ownerUid', '==', uid).stream()
        active_count = 0
        for doc in veh_docs:
            d = doc.to_dict() or {}
            if d.get('isDeleted') is not True and d.get('isArchived') is not True:
                active_count += 1

        if active_count == 0:
            return jsonify({'success': False, 'error': 'Bạn phải chọn ít nhất một xe trước khi hoàn tất onboarding'}), 400

        body = request.get_json(silent=True) or {}
        shelly_status = body.get('shellyStatus', 'skipped')
        if shelly_status not in ('connected', 'skipped'):
            shelly_status = 'skipped'

        now_iso = datetime.now(timezone.utc).isoformat()
        current_flow_ver = user_data.get('registrationFlowVersion')
        try:
            current_flow_ver = int(current_flow_ver) if current_flow_ver is not None else 2
        except (ValueError, TypeError):
            current_flow_ver = 2

        update_payload = {
            'onboardingCompletedAt': now_iso,
            'registrationFlowVersion': max(current_flow_ver, 2),
            'shellyOnboardingStatus': shelly_status,
            'updatedAt': now_iso,
        }
        user_ref.set(update_payload, merge=True)

        return jsonify({
            'success': True,
            'message': 'Onboarding completed successfully',
            'data': update_payload,
        })
    except Exception as e:
        return jsonify({'success': False, 'error': f'Lỗi hoàn tất onboarding: {e}'}), 500


@app.route('/api/mobile/onboarding/commit', methods=['POST'])
@require_auth
def commit_mobile_onboarding():
    """Commit a local-first onboarding draft exactly once.

    Firebase Auth remains the identity authority.  The idempotency key is
    persisted server-side and also determines the vehicle document id, so a
    lost response or process restart cannot create a second vehicle.
    """
    database = _fs()
    if not database:
        return jsonify({
            'success': False,
            'error': 'Firestore unavailable',
            'userMessage': 'Dịch vụ dữ liệu tạm thời chưa sẵn sàng.',
            'code': 'firestoreUnavailable',
            'retryable': True,
        }), 503

    idempotency_key = (request.headers.get('Idempotency-Key') or '').strip()
    body = request.get_json(silent=True) or {}
    operation_id = str(body.get('operationId') or idempotency_key).strip()
    if not idempotency_key or len(idempotency_key) > 160 or not operation_id or len(operation_id) > 160:
        return jsonify({
            'success': False,
            'error': 'Idempotency-Key và operationId là bắt buộc',
            'userMessage': 'Không thể đồng bộ onboarding. Vui lòng thử lại.',
            'code': 'idempotencyKeyRequired',
            'retryable': False,
        }), 400

    receipt_id = hashlib.sha256(
        f'{request._uid}:{operation_id}'.encode('utf-8')
    ).hexdigest()
    receipt_ref = database.collection('OnboardingOperationReceipts').document(receipt_id)
    # Keep the idempotency key itself unique as well as the operation id.
    key_receipt_id = hashlib.sha256(
        f'{request._uid}:key:{idempotency_key}'.encode('utf-8')
    ).hexdigest()
    key_receipt_ref = database.collection('OnboardingOperationReceiptsByKey').document(key_receipt_id)
    # QA 170 R-04 (commit p50 6.5 s, every read one after the other): the
    # plan's vehicle limit is read while the receipts are checked, and both
    # receipts come in one round trip.
    limit_pool = ThreadPoolExecutor(max_workers=1)
    limit_job = limit_pool.submit(_plan_limit, request._uid, 'max_vehicles', 2)
    limit_pool.shutdown(wait=False)
    try:
        for receipt in read_many(database, [receipt_ref, key_receipt_ref]):
            if receipt.exists:
                saved = receipt.to_dict() or {}
                return jsonify(saved.get('response') or {
                    'success': False,
                    'error': 'Onboarding operation receipt is invalid',
                    'code': 'invalidReceipt',
                    'retryable': True,
                }), int(saved.get('statusCode') or 200)
    except Exception:
        # A receipt read failure must not expose internals; the main operation
        # may still succeed and will be retried safely by deterministic IDs.
        pass

    profile = body.get('profile') if isinstance(body.get('profile'), dict) else {}
    vehicle = body.get('vehicle') if isinstance(body.get('vehicle'), dict) else {}
    try:
        schema_version = int(body.get('schemaVersion', 1))
    except (TypeError, ValueError):
        schema_version = 0
    if schema_version != 1:
        return jsonify({'success': False, 'error': 'schemaVersion không được hỗ trợ', 'userMessage': 'Phiên bản dữ liệu onboarding không được hỗ trợ.', 'code': 'unsupportedSchema', 'retryable': False}), 400
    name = str(profile.get('name') or '').strip()
    catalog_id = str(vehicle.get('catalogId') or '').strip()
    if not name:
        return jsonify({'success': False, 'error': 'Họ tên là bắt buộc', 'userMessage': 'Vui lòng nhập họ tên.', 'code': 'nameRequired', 'retryable': False}), 400
    if not catalog_id:
        return jsonify({'success': False, 'error': 'catalogId là bắt buộc', 'userMessage': 'Vui lòng chọn mẫu xe.', 'code': 'catalogRequired', 'retryable': False}), 400
    if len(name) > 100:
        return jsonify({'success': False, 'error': 'Họ tên tối đa 100 ký tự', 'userMessage': 'Họ tên quá dài.', 'code': 'invalidName', 'retryable': False}), 400
    try:
        initial_odo = int(vehicle.get('initialOdo', 0))
    except (TypeError, ValueError):
        return jsonify({'success': False, 'error': 'ODO không hợp lệ', 'userMessage': 'ODO ban đầu không hợp lệ.', 'code': 'invalidOdo', 'retryable': False}), 400
    # QA 143: a scooter odometer shows at most 6 digits (QA 142 scan range).
    if initial_odo < 0 or initial_odo > MAX_ODO_KM:
        return jsonify({'success': False, 'error': 'ODO ngoài phạm vi', 'userMessage': 'ODO ban đầu phải từ 0 đến 999 999 km.', 'code': 'invalidOdo', 'retryable': False}), 400

    dob = profile.get('dateOfBirth')
    if dob:
        valid_dob, dob_error = validate_date_of_birth(str(dob))
        if not valid_dob:
            return jsonify({'success': False, 'error': dob_error, 'userMessage': dob_error, 'code': 'invalidDateOfBirth', 'retryable': False}), 400

    # Validate numeric profile fields before touching Firestore. This keeps
    # the fallback test store atomic too, instead of creating a vehicle and
    # only then discovering invalid survey data.
    validated_profile_numbers = {}
    for key, low, high in (('avgDailyDistanceKm', 0, 1000), ('typicalSocWhenCharge', 0, 100)):
        if profile.get(key) is None:
            continue
        try:
            number = float(profile.get(key))
        except (TypeError, ValueError):
            return jsonify({'success': False, 'error': f'{key} invalid', 'userMessage': 'Thông tin onboarding không hợp lệ.', 'code': 'invalidProfile', 'retryable': False}), 400
        if not low <= number <= high:
            return jsonify({'success': False, 'error': f'{key} out of range', 'userMessage': 'Thông tin onboarding ngoài phạm vi cho phép.', 'code': 'invalidProfile', 'retryable': False}), 400
        validated_profile_numbers[key] = number

    # QA 135: the plan decides (Free 1, Pro 2, Ultra 10).
    max_vehicles = limit_job.result()
    deterministic_vehicle_id = str(uuid.uuid5(
        uuid.NAMESPACE_URL,
        f'vinfast-battery:onboarding:{request._uid}:{operation_id}',
    ))
    vehicle_payload = {
        'catalogId': catalog_id,
        'nickname': vehicle.get('nickname'),
        'licensePlate': vehicle.get('licensePlate'),
        'initialOdo': initial_odo,
    }
    # Keep vehicle, profile, completion and receipt writes in one Firestore
    # transaction when the production client supports transactions. The fake
    # store used by unit tests falls back to the legacy direct-write path.
    def commit_operation(transaction):
        # SDK transactional() begins the transaction before any reads and
        # commits all queued writes together. A raw transaction() is inactive.
        # Recheck receipts inside that transaction to protect concurrent retry.
        for receipt in read_many(database, [receipt_ref, key_receipt_ref], transaction):
            if receipt.exists:
                saved = receipt.to_dict() or {}
                if not isinstance(saved.get('response'), dict):
                    raise ValueError('Invalid onboarding receipt')
                return jsonify(saved['response']), int(saved.get('statusCode') or 200)
        vehicle_result, vehicle_status = create_user_vehicle(
            database,
            request._uid,
            vehicle_payload,
            max_vehicles=max_vehicles,
            vehicle_id=deterministic_vehicle_id,
            runner=(lambda operation: operation(transaction)) if transaction is not None else None,
        )
        request_timing.mark('createVehicle')
        if vehicle_status >= 300 or vehicle_result.get('success') is not True:
            retryable = vehicle_status >= 500
            message = vehicle_result.get('error') or 'Không thể tạo xe'
            return jsonify({
                'success': False,
                'error': message,
                'userMessage': message,
                'code': vehicle_result.get('code') or 'vehicleCommitFailed',
                'retryable': retryable,
            }), vehicle_status

        now_iso = datetime.now(timezone.utc).isoformat()
        user_ref = database.collection('users').document(request._uid)
        try:
            existing_snapshot = user_ref.get(transaction=transaction) if transaction is not None else user_ref.get()
            existing_user = (existing_snapshot.to_dict() or {}) if existing_snapshot.exists else {}
        except Exception:
            existing_user = {}
        kept_name, kept_phone = onboarding_identity(existing_user, name, profile.get('phone'))
        profile_update = {
            'uid': request._uid,
            'email': request._email,
            'name': kept_name,
            'displayName': kept_name,
            'dateOfBirth': str(dob).strip() if dob else None,
            'registrationFlowVersion': 2,
            'updatedAt': now_iso,
            'source': 'flutter_app',
        }
        for key, limit in (('usagePurpose', 80),):
            value = str(profile.get(key) or '').strip()
            if value:
                profile_update[key] = value[:limit]
        profile_update.update(validated_profile_numbers)
        for key, low, high in (('avgDailyDistanceKm', 0, 1000), ('typicalSocWhenCharge', 0, 100)):
            if profile.get(key) is not None:
                try:
                    number = float(profile.get(key))
                except (TypeError, ValueError):
                    return jsonify({'success': False, 'error': f'{key} không hợp lệ', 'userMessage': 'Thông tin onboarding không hợp lệ.', 'code': 'invalidProfile', 'retryable': False}), 400
                if not low <= number <= high:
                    return jsonify({'success': False, 'error': f'{key} ngoài phạm vi', 'userMessage': 'Thông tin onboarding ngoài phạm vi cho phép.', 'code': 'invalidProfile', 'retryable': False}), 400
                profile_update[key] = number

        shelly_status = body.get('shellyStatus', 'skipped')
        if shelly_status not in ('connected', 'skipped'):
            shelly_status = 'skipped'
        profile_update.update({
            'onboardingCompletedAt': now_iso,
            'shellyOnboardingStatus': shelly_status,
        })
        if kept_phone:
            profile_update['phone'] = kept_phone
        if transaction is not None:
            transaction.set(user_ref, profile_update, merge=True)
        else:
            user_ref.set(profile_update, merge=True)
        response_payload = {
            'success': True,
            'data': {
                'vehicle': vehicle_result.get('data') or {},
                'onboardingCompletedAt': now_iso,
                'shellyOnboardingStatus': shelly_status,
                'syncState': 'synced',
            },
            'requestId': _request_id(),
            'statusCode': 200,
        }
        receipt_data = {
                'uid': request._uid,
                'operationId': operation_id,
                'idempotencyKey': idempotency_key,
                'statusCode': 200,
                'response': response_payload,
                'createdAt': now_iso,
            }
        if transaction is not None:
            transaction.set(receipt_ref, receipt_data)
            transaction.set(key_receipt_ref, receipt_data)
        else:
            receipt_ref.set(receipt_data)
            key_receipt_ref.set(receipt_data)
        user_doc = database.collection('users').document(request._uid)
        collection_factory = getattr(user_doc, 'collection', None)
        draft_ref = (
            collection_factory('onboardingDrafts').document('current')
            if callable(collection_factory)
            else None
        )
        if transaction is not None:
            if draft_ref is not None:
                transaction.delete(draft_ref)
            # The audit entry rides in the same commit (it was one more
            # round trip after it); a receipt replay is not audited again.
            entry = _audit_entry('onboarding_commit', 'users', request._uid, request._uid,
                                 request._email, {'operationId': operation_id})
            transaction.set(database.collection('AuditLogs').document(entry['id']), entry)
            audited.append(True)
        elif draft_ref is not None and hasattr(draft_ref, 'delete'):
            draft_ref.delete()
        return jsonify(response_payload), 200
    request_timing.mark('validated')
    audited: list[bool] = []
    try:
        if hasattr(database, 'transaction'):
            from google.cloud import firestore
            result = firestore.transactional(commit_operation)(database.transaction())
        else:
            result = commit_operation(None)
        request_timing.mark('transaction')
    except Exception as exc:
        app.logger.warning(
            'onboarding_commit_failed request_id=%s error=%s',
            _request_id(), type(exc).__name__,
        )
        return jsonify({
            'success': False,
            'error': 'Onboarding commit was not confirmed',
            'userMessage': 'Chưa xác nhận được dữ liệu đã lưu. Vui lòng thử lại.',
            'code': 'ONBOARDING_COMMIT_UNCONFIRMED',
            'retryable': True,
            'requestId': _request_id(),
            'statusCode': 503,
        }), 503
    if result[1] == 200 and not audited:
        _audit('onboarding_commit', 'users', request._uid, request._uid, request._email, {'operationId': operation_id})
        request_timing.mark('audit')
    return result


# ═══════════════════════════════════════════════════════════════
# USER DATA APIs — scoped by ownerUid
# ═══════════════════════════════════════════════════════════════
@app.route('/api/user/vehicles', methods=['GET'])
@require_auth
def user_vehicles():
    """Lấy danh sách xe của user hiện tại."""
    uid = request._uid
    if not _fs():
        return jsonify({'success': True, 'data': []})
    # Legacy records may not contain isDeleted. Keep the Firestore query
    # owner-scoped and apply archive filtering without excluding those rows.
    docs = _fs().collection('Vehicles') \
        .where('ownerUid', '==', uid) \
        .stream()
    vehicles = []
    for doc in docs:
        d = doc.to_dict()
        if d.get('isDeleted') is True or d.get('isArchived') is True or d.get('archivedAt') is not None:
            continue
        d['vehicleId'] = doc.id
        vehicles.append(d)
    return jsonify({'success': True, 'data': vehicles})


@app.route('/api/user/vehicles', methods=['POST'])
@require_auth
def user_add_vehicle():
    """Create a vehicle from one reviewed catalog configuration."""
    if not _fs():
        return jsonify({'success': False, 'error': 'Firestore unavailable'}), 503
    # QA 135: the plan decides (Free 1, Pro 2, Ultra 10).
    max_vehicles = _plan_limit(request._uid, 'max_vehicles', 2)
    result, status = create_user_vehicle(
        _fs(),
        request._uid,
        request.get_json(silent=True) or {},
        max_vehicles=max_vehicles,
    )
    if status < 300 and not result.get('alreadyExists'):
        vehicle = result.get('data') or {}
        _audit(
            'create',
            'Vehicles',
            vehicle.get('vehicleId', ''),
            request._uid,
            request._email,
            {'catalogId': vehicle.get('catalogId')},
        )
    return jsonify(result), status


@app.route('/api/user/charge-logs', methods=['GET'])
@require_auth
def user_charge_logs():
    uid = request._uid
    vehicle_id = request.args.get('vehicleId', '')
    if not _fs():
        return jsonify({'success': True, 'data': []})

    try:
        limit = max(1, min(int(request.args.get('limit', 100)), 200))
    except (TypeError, ValueError):
        limit = 100
    # Do not require isDeleted == false: old sessions predate that field and
    # were otherwise silently omitted from history synchronization.
    q = _fs().collection('ChargeLogs').where('ownerUid', '==', uid)
    if vehicle_id:
        q = q.where('vehicleId', '==', vehicle_id)
    docs = q.order_by('startTime', direction='DESCENDING').limit(limit * 2).stream()
    logs = []
    for doc in docs:
        d = doc.to_dict()
        if (d.get('isDeleted') is True or d.get('isArchived') is True or
                d.get('archivedAt') is not None or d.get('hiddenByUserAt') is not None):
            continue
        d['logId'] = doc.id
        logs.append(d)
        if len(logs) >= limit:
            break
    return jsonify({'success': True, 'data': logs})


@app.route('/api/mobile/notifications', methods=['DELETE'])
@require_auth
def delete_all_mobile_notifications():
    """Permanently delete only the authenticated user's notifications.

    Firestore batches are capped below the platform limit. Repeating the
    request is safe and never enumerates or mutates another account's data.
    """
    database = _fs()
    if not database:
        return jsonify({'success': False, 'error': 'Firestore unavailable'}), 503

    deleted = 0
    while True:
        documents = list(
            database.collection('UserNotifications')
            .where('userId', '==', request._uid)
            .limit(400)
            .stream()
        )
        if not documents:
            break
        batch = database.batch()
        for document in documents:
            batch.delete(document.reference)
        batch.commit()
        deleted += len(documents)
        if len(documents) < 400:
            break

    with _mobile_bootstrap_lock:
        _mobile_unread_cache[request._uid] = (time.monotonic(), 0)
    return jsonify({'success': True, 'data': {'deleted': deleted}})


@app.route('/api/user/trip-logs', methods=['GET'])
@require_auth
def user_trip_logs():
    uid = request._uid
    vehicle_id = request.args.get('vehicleId', '')
    if not _fs():
        return jsonify({'success': True, 'data': []})

    q = _fs().collection('TripLogs') \
        .where('ownerUid', '==', uid) \
        .where('isDeleted', '==', False)
    if vehicle_id:
        q = q.where('vehicleId', '==', vehicle_id)
    docs = q.order_by('startTime', direction='DESCENDING').stream()
    logs = [{'tripId': doc.id, **doc.to_dict()} for doc in docs]
    return jsonify({'success': True, 'data': logs})


@app.route('/api/user/maintenance', methods=['GET'])
@require_auth
def user_maintenance():
    uid = request._uid
    vehicle_id = request.args.get('vehicleId', '')
    if not _fs():
        return jsonify({'success': True, 'data': []})

    q = _fs().collection('MaintenanceTasks') \
        .where('ownerUid', '==', uid) \
        .where('isDeleted', '==', False)
    if vehicle_id:
        q = q.where('vehicleId', '==', vehicle_id)
    docs = q.stream()
    tasks = [{'taskId': doc.id, **doc.to_dict()} for doc in docs]
    return jsonify({'success': True, 'data': tasks})


# ═══════════════════════════════════════════════════════════════
# ADMIN CRUD APIs — toàn quyền trên mọi user data
# ═══════════════════════════════════════════════════════════════

# ── List all with filters ──
@app.route('/api/admin/<entity>', methods=['GET'])
@require_admin
def admin_list(entity):
    col_name = ENTITIES.get(entity)
    if not col_name:
        return jsonify({'success': False, 'error': f'Entity không hợp lệ: {entity}'}), 400
    if not _fs():
        return jsonify({'success': True, 'data': []})

    q = _fs().collection(col_name)
    # Optional filters
    owner = request.args.get('ownerUid')
    vehicle = request.args.get('vehicleId')
    include_deleted = request.args.get('includeDeleted', 'false') == 'true'

    if owner:
        q = q.where('ownerUid', '==', owner)
    if vehicle:
        q = q.where('vehicleId', '==', vehicle)
    if not include_deleted:
        q = q.where('isDeleted', '==', False)

    docs = q.stream()
    items = []
    for doc in docs:
        d = doc.to_dict()
        d['_id'] = doc.id
        items.append(d)
    return jsonify({'success': True, 'data': items, 'total': len(items)})


# ── Get single ──
@app.route('/api/admin/<entity>/<doc_id>', methods=['GET'])
@require_admin
def admin_get(entity, doc_id):
    col_name = ENTITIES.get(entity)
    if not col_name:
        return jsonify({'success': False, 'error': f'Entity không hợp lệ'}), 400
    if not _fs():
        return jsonify({'success': False, 'error': 'Firestore unavailable'}), 503

    doc = _fs().collection(col_name).document(doc_id).get()
    if not doc.exists:
        return jsonify({'success': False, 'error': 'Không tìm thấy'}), 404
    d = doc.to_dict()
    d['_id'] = doc.id
    return jsonify({'success': True, 'data': d})


# ── Create ──
@app.route('/api/admin/<entity>', methods=['POST'])
@require_admin
def admin_create(entity):
    col_name = ENTITIES.get(entity)
    if not col_name:
        return jsonify({'success': False, 'error': f'Entity không hợp lệ'}), 400

    data = request.get_json() or {}
    data = _ensure_schema(data, entity)

    if not _fs():
        return jsonify({'success': False, 'error': 'Firestore unavailable'}), 503

    doc_id = data.pop('_id', None) or str(uuid.uuid4())
    _fs().collection(col_name).document(doc_id).set(data)
    _audit('admin_create', col_name, doc_id, request._uid, request._email)
    data['_id'] = doc_id
    return jsonify({'success': True, 'data': data}), 201


# ── Update ──
@app.route('/api/admin/<entity>/<doc_id>', methods=['PUT'])
@require_admin
def admin_update(entity, doc_id):
    col_name = ENTITIES.get(entity)
    if not col_name:
        return jsonify({'success': False, 'error': f'Entity không hợp lệ'}), 400

    data = request.get_json() or {}
    data['updatedAt'] = _utcnow()
    data.pop('_id', None)

    if not _fs():
        return jsonify({'success': False, 'error': 'Firestore unavailable'}), 503

    _fs().collection(col_name).document(doc_id).update(data)
    _audit('admin_update', col_name, doc_id, request._uid, request._email,
           {'fields': list(data.keys())})
    return jsonify({'success': True, 'message': 'Cập nhật thành công'})


# ── Soft Delete ──
@app.route('/api/admin/<entity>/<doc_id>', methods=['DELETE'])
@require_admin
def admin_delete(entity, doc_id):
    col_name = ENTITIES.get(entity)
    if not col_name:
        return jsonify({'success': False, 'error': f'Entity không hợp lệ'}), 400
    if not _fs():
        return jsonify({'success': False, 'error': 'Firestore unavailable'}), 503

    _fs().collection(col_name).document(doc_id).update({
        'isDeleted': True,
        'deletedAt': _utcnow(),
        'deletedBy': request._uid,
        'updatedAt': _utcnow(),
    })
    _audit('admin_soft_delete', col_name, doc_id, request._uid, request._email)
    return jsonify({'success': True, 'message': 'Đã xóa mềm'})


# ── Restore ──
@app.route('/api/admin/<entity>/<doc_id>/restore', methods=['POST'])
@require_admin
def admin_restore(entity, doc_id):
    col_name = ENTITIES.get(entity)
    if not col_name:
        return jsonify({'success': False, 'error': f'Entity không hợp lệ'}), 400
    if not _fs():
        return jsonify({'success': False, 'error': 'Firestore unavailable'}), 503

    _fs().collection(col_name).document(doc_id).update({
        'isDeleted': False,
        'deletedAt': None,
        'deletedBy': None,
        'updatedAt': _utcnow(),
    })
    _audit('admin_restore', col_name, doc_id, request._uid, request._email)
    return jsonify({'success': True, 'message': 'Đã khôi phục'})


# ── Bulk Delete ──
@app.route('/api/admin/<entity>/bulk-delete', methods=['POST'])
@require_admin
def admin_bulk_delete(entity):
    col_name = ENTITIES.get(entity)
    if not col_name:
        return jsonify({'success': False, 'error': f'Entity không hợp lệ'}), 400
    if not _fs():
        return jsonify({'success': False, 'error': 'Firestore unavailable'}), 503

    ids = (request.get_json() or {}).get('ids', [])
    batch = _fs().batch()
    for did in ids:
        ref = _fs().collection(col_name).document(did)
        batch.update(ref, {
            'isDeleted': True, 'deletedAt': _utcnow(), 'deletedBy': request._uid,
        })
    batch.commit()
    _audit('admin_bulk_delete', col_name, ','.join(ids), request._uid, request._email,
           {'count': len(ids)})
    return jsonify({'success': True, 'message': f'Đã xóa mềm {len(ids)} bản ghi'})


# ── Audit Log ──
@app.route('/api/admin/audit-logs', methods=['GET'])
@require_admin
def admin_audit_logs():
    if _fs():
        docs = _fs().collection('AuditLogs') \
            .order_by('timestamp', direction='DESCENDING') \
            .limit(200).stream()
        logs = [{'_id': d.id, **d.to_dict()} for d in docs]
    else:
        logs = sorted(_local_audit, key=lambda x: x['timestamp'], reverse=True)[:200]
    return jsonify({'success': True, 'data': logs})


@app.route('/api/admin/reset-all', methods=['POST'])
@_retired_route
@require_admin
def admin_reset_all_data():
    """Xóa toàn bộ dữ liệu nghiệp vụ cũ để làm sạch hệ thống."""
    force = (request.args.get('force', 'false') or '').lower() == 'true'
    if not force:
        return jsonify({
            'success': False,
            'error': 'Thiếu xác nhận force=true để reset toàn bộ dữ liệu',
        }), 400

    targets = ['Vehicles', 'ChargeLogs', 'ChargeSamples', 'TripLogs', 'MaintenanceTasks', 'TelemetryPoints']

    # Firestore mode
    if _fs():
        summary = {}
        for col in targets:
            summary[col] = _hard_delete_collection(col)

        # Dọn AI profile collections (nếu có)
        summary['AIProfiles'] = _hard_delete_collection('AIProfiles')
        summary['AiVehicleProfiles'] = _hard_delete_collection('AiVehicleProfiles')

        _audit(
            'admin_reset_all',
            'system',
            'all_collections',
            request._uid,
            request._email,
            {'deleted': summary},
        )
        return jsonify({'success': True, 'message': 'Đã xóa toàn bộ dữ liệu', 'data': summary})

    # In-memory fallback mode
    _telemetry_seed.clear()
    _local_profiles.clear()
    _local_audit.clear()
    return jsonify({
        'success': True,
        'message': 'Đã reset dữ liệu in-memory fallback',
        'data': {'mode': 'in-memory'},
    })


def _list_auth_users():
    """Return the Firebase Auth directory in a JSON-safe, reusable shape."""
    if not _firebase_available or not _firebase_auth:
        return []
    users = []
    page = _firebase_auth.list_users()
    for u in page.iterate_all():
        users.append({
            'uid': u.uid,
            'email': u.email,
            'displayName': u.display_name,
            'disabled': u.disabled,
            'createdAt': u.user_metadata.creation_timestamp,
            'lastSignIn': u.user_metadata.last_sign_in_timestamp,
            'isAdmin': (
                (u.custom_claims or {}).get('admin') is True
                or (u.email or '').strip().lower() in (ADMIN_EMAILS - {'*'})
            ),
        })
    return users


# ── Users list (Firebase Auth) ──
@app.route('/api/admin/users', methods=['GET'])
@require_admin
def admin_users():
    users = _list_auth_users()
    return jsonify({'success': True, 'data': users})


def _account_plan(profile: dict) -> str:
    """Plan mirrored onto the profile by billing (no extra read); an
    expired or revoked plan is Free."""
    tier = str(profile.get('planTier') or 'free').lower()
    if tier not in ('pro', 'ultra') or profile.get('planStatus') not in ('active', 'trial'):
        return 'free'
    try:
        from billing.entitlements import _utc
        expires = _utc(profile.get('planExpiresAt'))
    except Exception:
        expires = None
    if expires is None or expires <= datetime.now(timezone.utc):
        return 'free'
    return tier


def _account_record(auth_user, profile: dict | None = None) -> dict:
    profile = profile or {}
    metadata = getattr(auth_user, 'user_metadata', None)
    email = (getattr(auth_user, 'email', None) or profile.get('email') or '').strip()
    uid = str(getattr(auth_user, 'uid', '') or profile.get('uid') or '')
    is_admin = bool((getattr(auth_user, 'custom_claims', None) or {}).get('admin')) or email.lower() in (ADMIN_EMAILS - {'*'})
    return {
        'uid': uid,
        'tier': _account_plan(profile),
        'email': email,
        'displayName': getattr(auth_user, 'display_name', None) or profile.get('displayName') or profile.get('name') or '',
        'phone': getattr(auth_user, 'phone_number', None) or profile.get('phone') or '',
        'disabled': bool(getattr(auth_user, 'disabled', False)),
        'status': 'disabled' if getattr(auth_user, 'disabled', False) or profile.get('accountStatus') == 'disabled' else 'active',
        'accountStatus': 'disabled' if getattr(auth_user, 'disabled', False) or profile.get('accountStatus') == 'disabled' else 'active',
        'isAdmin': is_admin,
        'authOnly': not bool(profile),
        'authRecordMissing': False,
        'createdAt': getattr(metadata, 'creation_timestamp', None),
        'lastSignIn': getattr(metadata, 'last_sign_in_timestamp', None),
        'profileUpdatedAt': profile.get('updatedAt'),
    }


def _admin_account_or_404(uid: str):
    if not _firebase_available or not _firebase_auth:
        return None, (jsonify({'success': False, 'error': 'Firebase Auth is unavailable', 'code': 'authUnavailable'}), 503)
    try:
        user = _firebase_auth.get_user(uid)
    except Exception:
        return None, (jsonify({'success': False, 'error': 'Account not found', 'code': 'accountNotFound'}), 404)
    profile = {}
    if _fs():
        snapshot = _fs().collection('users').document(uid).get()
        profile = snapshot.to_dict() if snapshot.exists else {}
    return (user, profile), None


@app.route('/api/admin/accounts', methods=['GET'])
@require_admin
def admin_accounts():
    """Paged Firebase Auth directory merged with the app profile document."""
    if not _firebase_available or not _firebase_auth:
        return jsonify({'success': False, 'error': 'Firebase Auth is unavailable', 'code': 'authUnavailable'}), 503
    try:
        limit = max(1, min(int(request.args.get('limit', 30)), 100))
    except (TypeError, ValueError):
        return jsonify({'success': False, 'error': 'limit must be an integer', 'code': 'invalidLimit'}), 400
    cursor = str(request.args.get('cursor') or '').strip() or None
    query = str(request.args.get('query') or '').strip().lower()
    status = str(request.args.get('status') or 'all').strip().lower()
    if status == 'auth_only':
        status = 'profile-missing'
    if status not in {'all', 'active', 'disabled', 'profile-missing'}:
        return jsonify({'success': False, 'error': 'status is invalid', 'code': 'invalidStatus'}), 400

    try:
        page = _firebase_auth.list_users(page_token=cursor, max_results=limit)
        auth_users = list(getattr(page, 'users', []) or [])
        next_cursor = getattr(page, 'next_page_token', None)
    except Exception as exc:
        print(f'Admin accounts list failed: {exc}')
        return jsonify({'success': False, 'error': 'Account directory could not be loaded', 'code': 'accountDirectoryUnavailable'}), 503
    items = []
    for user in auth_users:
        profile = {}
        if _fs():
            document = _fs().collection('users').document(user.uid).get()
            profile = document.to_dict() if document.exists else {}
        item = _account_record(user, profile)
        # Do not issue a vehicle query for every account in the list.  The
        # inspector loads account-owned datasets on demand; older profiles
        # without a denormalized count remain explicitly unknown.
        if 'activeVehicleCount' in profile:
            item['vehicleCount'] = profile.get('activeVehicleCount')
        if status == 'active' and item['status'] != 'active':
            continue
        if status == 'disabled' and item['status'] != 'disabled':
            continue
        if status == 'profile-missing' and profile:
            continue
        if query and query not in ' '.join(str(item.get(key) or '').lower() for key in ('uid', 'email', 'displayName')):
            continue
        items.append(item)
    return jsonify({'success': True, 'data': items, 'nextCursor': next_cursor, 'limit': limit})


@app.route('/api/admin/accounts/<uid>', methods=['GET'])
@require_admin
def admin_account_detail(uid: str):
    resolved, failure = _admin_account_or_404(uid)
    if failure:
        return failure
    user, profile = resolved
    record = _account_record(user, profile)
    summary = {'vehicles': 0, 'chargeLogs': 0, 'tripLogs': 0, 'notifications': 0}
    if _fs():
        for key, collection in {'vehicles': 'Vehicles', 'chargeLogs': 'ChargeLogs', 'tripLogs': 'TripLogs', 'notifications': 'UserNotifications'}.items():
            field = 'userId' if collection == 'UserNotifications' else 'ownerUid'
            summary[key] = len(list(_fs().collection(collection).where(field, '==', uid).limit(101).stream()))
    return jsonify({'success': True, 'data': {'account': record, 'profile': _redact_admin_snapshot(profile), 'summary': summary}})


_ACCOUNT_DATASETS = {
    'vehicles': ('Vehicles', 'ownerUid'), 'chargeLogs': ('ChargeLogs', 'ownerUid'),
    'tripLogs': ('TripLogs', 'ownerUid'), 'telemetry': ('TelemetryPoints', 'ownerUid'),
    'aiInsights': ('AiVehicleInsights', 'ownerUid'), 'aiProfiles': ('AiVehicleProfiles', 'ownerUid'),
    'notifications': ('UserNotifications', 'userId'),
}


@app.route('/api/admin/accounts/<uid>/data', methods=['GET'])
@require_admin
def admin_account_data(uid: str):
    _, failure = _admin_account_or_404(uid)
    if failure:
        return failure
    dataset = str(request.args.get('dataset') or '').strip()
    if dataset not in {*_ACCOUNT_DATASETS, 'ai'}:
        return jsonify({'success': False, 'error': 'dataset is invalid', 'code': 'invalidDataset'}), 400
    try:
        limit = max(1, min(int(request.args.get('limit', 100)), 500))
    except (TypeError, ValueError):
        return jsonify({'success': False, 'error': 'limit must be an integer', 'code': 'invalidLimit'}), 400
    if dataset == 'ai':
        docs = [*list(_fs().collection('AiVehicleInsights').where('ownerUid', '==', uid).limit(limit + 1).stream()), *list(_fs().collection('AiVehicleProfiles').where('ownerUid', '==', uid).limit(limit + 1).stream())]
    else:
        collection, field = _ACCOUNT_DATASETS[dataset]
        docs = list(_fs().collection(collection).where(field, '==', uid).limit(limit + 1).stream())
    return jsonify({'success': True, 'data': [_redact_admin_snapshot(_doc_to_json(doc, 'id')) for doc in docs[:limit]], 'truncated': len(docs) > limit})


@app.route('/api/admin/accounts/<uid>/status', methods=['PATCH'])
@require_admin
def admin_account_status(uid: str):
    resolved, failure = _admin_account_or_404(uid)
    if failure:
        return failure
    user, profile = resolved
    target = _account_record(user, profile)
    requested = str((request.get_json(silent=True) or {}).get('status') or '').lower()
    if requested not in {'active', 'disabled'}:
        return jsonify({'success': False, 'error': 'status must be active or disabled', 'code': 'invalidStatus'}), 400
    if uid == request._uid or target['isAdmin']:
        return jsonify({'success': False, 'error': 'Administrator accounts cannot be disabled here', 'code': 'protectedAccount'}), 403
    disabled = requested == 'disabled'
    try:
        _firebase_auth.update_user(uid, disabled=disabled)
        claims = dict(getattr(user, 'custom_claims', None) or {})
        if disabled:
            claims['accountDisabled'] = True
        else:
            claims.pop('accountDisabled', None)
        _firebase_auth.set_custom_user_claims(uid, claims)
        if disabled:
            _firebase_auth.revoke_refresh_tokens(uid)
        if _fs():
            _fs().collection('users').document(uid).set({
                'accountStatus': requested,
                'disabledAt': _utcnow() if disabled else None,
                'disabledBy': request._uid if disabled else None,
                'updatedAt': _utcnow(),
            }, merge=True)
        _audit('account_disable' if disabled else 'account_enable', 'users', uid, request._uid, request._email, {'status': requested})
        return jsonify({'success': True, 'data': {'uid': uid, 'status': requested}})
    except Exception as exc:
        print(f'Account status update failed for {uid}: {exc}')
        return jsonify({'success': False, 'error': 'Account status could not be updated', 'code': 'accountStatusFailed'}), 503


@app.route('/api/admin/accounts/<uid>/revoke-sessions', methods=['POST'])
@require_admin
def admin_account_revoke_sessions(uid: str):
    resolved, failure = _admin_account_or_404(uid)
    if failure:
        return failure
    user, profile = resolved
    if uid == request._uid or _account_record(user, profile)['isAdmin']:
        return jsonify({'success': False, 'error': 'Administrator sessions cannot be revoked here', 'code': 'protectedAccount'}), 403
    _firebase_auth.revoke_refresh_tokens(uid)
    _audit('account_revoke_sessions', 'users', uid, request._uid, request._email)
    return jsonify({'success': True, 'data': {'uid': uid}})


@app.route('/api/admin/accounts/<uid>/password-reset-audit', methods=['POST'])
@require_admin
def admin_account_password_reset_audit(uid: str):
    _, failure = _admin_account_or_404(uid)
    if failure:
        return failure
    _audit('account_password_reset_requested', 'users', uid, request._uid, request._email)
    return jsonify({'success': True, 'data': {'uid': uid}})


_ACCOUNT_PURGE_COLLECTIONS = {
    'Vehicles': 'ownerUid',
    'ChargeLogs': 'ownerUid',
    'TripLogs': 'ownerUid',
    'MaintenanceTasks': 'ownerUid',
    'TelemetryPoints': 'ownerUid',
    'battery_states': 'ownerUid',
    'trip_predictions': 'ownerUid',
    'soc_predictions': 'ownerUid',
    'charge_feedback': 'ownerUid',
    'AiVehicleInsights': 'ownerUid',
    'AiVehicleProfiles': 'ownerUid',
    'UserNotifications': 'userId',
    'ShellyCredentialVault': 'ownerUid',
    'shellyDeviceLocks': 'ownerUid',
    # QA 135 data outside users/{uid} (QA 138).
    'nightPlans': 'uid',
    'supportTickets': 'uid',
}
_ACCOUNT_PURGE_MAX_DOCUMENTS = 2000
# QA 138: the owner deletes their own account only right after signing in
# again (the app asks for the password first).
_ACCOUNT_SELF_DELETE_RECENT_SECONDS = 600
_ACCOUNT_SELF_DELETE_PHRASE = 'XOA TAI KHOAN'


def _delete_document_tree(reference, deleted: list[int]):
    """Delete a document and its subcollections without leaving orphans."""
    for collection in reference.collections():
        for document in collection.stream():
            _delete_document_tree(document.reference, deleted)
    reference.delete()
    deleted[0] += 1


@app.route('/api/admin/accounts/<uid>', methods=['DELETE'])
@require_admin
def admin_account_delete(uid: str):
    """Permanently purge a non-admin account after explicit UID confirmation."""
    body = request.get_json(silent=True) or {}
    if str(body.get('confirmUid') or '') != uid:
        return jsonify({'success': False, 'error': 'Type the exact account UID to confirm deletion', 'code': 'confirmationRequired'}), 400
    resolved, failure = _admin_account_or_404(uid)
    if failure:
        return failure
    user, profile = resolved
    target = _account_record(user, profile)
    if uid == request._uid or target['isAdmin']:
        return jsonify({'success': False, 'error': 'The current administrator or an administrator account cannot be deleted here', 'code': 'protectedAccount'}), 403
    payload, status = _purge_account(uid, 'account_purge')
    return jsonify(payload), status


def _purge_account(uid: str, audit_action: str):
    """Disable, purge and delete one account (admin portal and, QA 138, the
    owner in the app). Returns (json payload, HTTP status)."""
    def fail(status, code, error, user_message):
        return {'success': False, 'code': code, 'error': error, 'userMessage': user_message}, status

    database = _fs()
    if not database:
        return fail(503, 'firestoreUnavailable', 'Firestore is unavailable; account data was not deleted',
                    'Máy chủ chưa xóa được dữ liệu lúc này. Hãy thử lại sau.')
    try:
        # Never remove a device lock while it may still represent an active
        # relay session. The operator must stop Smart Charge first so its
        # terminal flow can turn the relay off and record final energy safely.
        lock_documents = list(
            database.collection('shellyDeviceLocks')
            .where('ownerUid', '==', uid)
            .stream()
        )
        active_locks = []
        now = datetime.now(timezone.utc)
        for lock in lock_documents:
            expires_at = (lock.to_dict() or {}).get('expiresAt')
            if hasattr(expires_at, 'to_datetime'):
                expires_at = expires_at.to_datetime()
            if isinstance(expires_at, datetime) and expires_at.tzinfo is None:
                expires_at = expires_at.replace(tzinfo=timezone.utc)
            if not isinstance(expires_at, datetime) or expires_at > now:
                active_locks.append(lock)
        if active_locks:
            return fail(409, 'activeSmartCharge', 'Stop the active Smart Charge session before deleting this account',
                        'Đang có phiên sạc. Hãy dừng sạc rồi xóa tài khoản.')
        # Lock access first. A retry after a partial purge remains safe.
        _firebase_auth.update_user(uid, disabled=True)
        _firebase_auth.revoke_refresh_tokens(uid)

        references = [database.collection('users').document(uid)]
        for collection, owner_field in _ACCOUNT_PURGE_COLLECTIONS.items():
            references.extend(
                document.reference
                for document in database.collection(collection)
                .where(owner_field, '==', uid)
                .limit(_ACCOUNT_PURGE_MAX_DOCUMENTS + 1)
                .stream()
            )
        unique = {reference.path: reference for reference in references}
        if len(unique) > _ACCOUNT_PURGE_MAX_DOCUMENTS:
            return fail(409, 'purgeTooLarge', 'Account has too much data for a safe one-step purge',
                        'Tài khoản có nhiều dữ liệu; hãy gửi yêu cầu xóa qua mục Trợ giúp.')

        deleted = [0]
        for reference in unique.values():
            _delete_document_tree(reference, deleted)
        _firebase_auth.delete_user(uid)
        # A self-deletion keeps no email in the audit trail.
        actor_email = request._email if audit_action == 'account_purge' else ''
        _audit(audit_action, 'users', uid, request._uid, actor_email, {'deletedDocuments': deleted[0]})
        return {'success': True, 'data': {'uid': uid, 'deletedDocuments': deleted[0]}}, 200
    except Exception as exc:
        print(f'Account purge failed for {uid}: {type(exc).__name__}')
        return fail(503, 'accountPurgeFailed',
                    'Account purge could not finish. The account remains disabled; retry after reviewing server logs.',
                    'Chưa xóa xong tài khoản. Tài khoản đã bị khóa; hãy thử lại hoặc liên hệ hỗ trợ.')


@app.route('/api/account', methods=['DELETE'])
@require_auth
def account_self_delete():
    """QA 138: the owner deletes their own account from the app (Google Play
    and App Store rule). Needs the confirmation phrase and a sign-in within
    the last 10 minutes; refused while a Smart Charge session holds the
    outlet (the same purge as the admin portal)."""
    body = request.get_json(silent=True) or {}
    if str(body.get('confirm') or '').strip().upper() != _ACCOUNT_SELF_DELETE_PHRASE:
        message = 'Hãy xác nhận xóa tài khoản.'
        return jsonify({'success': False, 'code': 'confirmationRequired', 'error': message, 'userMessage': message}), 400
    auth_time = getattr(request, '_auth_time', None)
    if (isinstance(auth_time, bool) or not isinstance(auth_time, (int, float))
            or time.time() - float(auth_time) > _ACCOUNT_SELF_DELETE_RECENT_SECONDS):
        message = 'Hãy nhập lại mật khẩu để xác nhận xóa tài khoản.'
        return jsonify({'success': False, 'code': 'recentLoginRequired', 'error': message,
                        'userMessage': message, 'retryable': True}), 401
    if request._role == 'admin':
        message = 'Tài khoản quản trị không xóa được trong app.'
        return jsonify({'success': False, 'code': 'protectedAccount', 'error': message, 'userMessage': message}), 403
    payload, status = _purge_account(request._uid, 'account_self_delete')
    return jsonify(payload), status


@app.route('/xoa-tai-khoan', methods=['GET'])
@app.route('/account-deletion', methods=['GET'])
def account_deletion_page():
    """Public page the stores ask for: how to delete a Pinova account and
    what is removed. The contact line shows only when configured."""
    contact = html.escape(os.environ.get('ACCOUNT_DELETION_CONTACT', '').strip())
    contact_line = (f'<p>Không mở được app? Gửi email tới <strong>{contact}</strong> từ địa chỉ email của tài khoản, '
                    'tiêu đề "Xóa tài khoản Pinova". Chúng tôi xác minh và xóa trong 7 ngày.</p>') if contact else ''
    page = f"""<!doctype html><html lang="vi"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1"><title>Xóa tài khoản Pinova</title>
<style>body{{font:16px/1.6 system-ui,sans-serif;max-width:640px;margin:0 auto;padding:24px 16px;color:#16181a;background:#f6f7f5}}
h1{{font-size:1.5rem}}li{{margin:4px 0}}</style></head><body>
<h1>Xóa tài khoản Pinova</h1>
<p>Bạn có thể xóa tài khoản và dữ liệu ngay trong app:</p>
<ol><li>Mở Pinova, vào <strong>Cài đặt</strong> → chạm thẻ tên của bạn (<strong>Hồ sơ</strong>).</li>
<li>Chọn <strong>Xóa tài khoản</strong>, nhập lại mật khẩu và xác nhận.</li>
<li>Nếu đang sạc, hãy dừng sạc trước.</li></ol>
{contact_line}
<h2>Dữ liệu bị xóa</h2>
<p>Hồ sơ, xe, lịch sử sạc và chuyến đi, số đọc pin và ODO, dữ liệu AI cá nhân, liên kết ổ Shelly, thông báo,
kế hoạch sạc đêm, yêu cầu hỗ trợ và gói Premium. Việc xóa không thể hoàn tác.</p>
<p>Một số nhật ký bảo mật (ví dụ ghi nhận việc xóa, theo mã tài khoản) có thể được giữ lại để chống lạm dụng.
Bản ghi giao dịch thanh toán (mã đơn, số tiền, thời gian) được giữ theo quy định kế toán.</p>
</body></html>"""
    return page, 200, {'Content-Type': 'text/html; charset=utf-8', 'Cache-Control': 'public, max-age=3600'}


_ADMIN_SNAPSHOT_COLLECTIONS = {
    'profiles': ('users', 'uid'),
    'vehicleSpecs': ('VinFastModelSpecs', 'modelId'),
    'vehicles': ('Vehicles', 'vehicleId'),
    'chargeLogs': ('ChargeLogs', 'id'),
    'chargeSamples': ('ChargeSamples', 'id'),
    'chargeFeedback': ('charge_feedback', 'id'),
    'tripLogs': ('TripLogs', 'id'),
    'legacyTripLogs': ('trip_logs', 'id'),
    'maintenance': ('MaintenanceTasks', 'id'),
    'telemetry': ('TelemetryPoints', 'id'),
    'batteryStates': ('battery_states', 'id'),
    'tripPredictions': ('trip_predictions', 'id'),
    'socPredictions': ('soc_predictions', 'id'),
    'aiProfiles': ('AiVehicleProfiles', 'id'),
    'aiInsights': ('AiVehicleInsights', 'vehicleId'),
    'aiDeployments': ('AiModelDeployments', 'typeKey'),
    'notifications': ('UserNotifications', 'id'),
    'auditLogs': ('AuditLogs', 'id'),
}

_ADMIN_SNAPSHOT_SUBCOLLECTIONS = {
    'smartChargingSessions': ('smartChargingSessions', 'sessionId', 'ownerUid'),
    'chargingTrainingSamples': ('chargingTrainingSamples', 'sessionId', 'ownerUid'),
    'smartChargePreferences': ('smartChargePreferences', 'id', 'ownerUid'),
    'vehicleChargerBindings': ('vehicleChargerBindings', 'id', 'ownerUid'),
    'smartChargeTelemetry': ('smartChargeTelemetry', 'id', 'sessionId'),
}

# A dashboard does not need every historical collection to render its first
# view.  Keeping these groups explicit lets the API do a bounded, parallel
# read and gives Data Explorer a way to request a single, heavier dataset.
_ADMIN_SNAPSHOT_GROUPS = {
    'core': ('profiles', 'vehicles', 'chargeLogs', 'tripLogs'),
    'operations': ('telemetry', 'maintenance', 'notifications', 'auditLogs'),
    'ai': ('aiProfiles', 'aiInsights', 'tripPredictions', 'socPredictions', 'aiDeployments'),
    'explorer': (
        'vehicleSpecs', 'chargeSamples', 'chargeFeedback', 'legacyTripLogs',
        'batteryStates', 'smartChargingSessions', 'chargingTrainingSamples',
        'smartChargePreferences', 'vehicleChargerBindings', 'smartChargeTelemetry',
    ),
}
_ADMIN_SNAPSHOT_DEFAULT_GROUPS = ('core',)
_ADMIN_SNAPSHOT_MAX_WORKERS = 8
_ADMIN_SNAPSHOT_TIMEOUT_SECONDS = 12
_ADMIN_SNAPSHOT_CACHE_TTL_SECONDS = max(30, int(os.environ.get('ADMIN_SNAPSHOT_CACHE_TTL_SECONDS', '300')))
_ADMIN_SNAPSHOT_CACHE = {}
_ADMIN_SNAPSHOT_CACHE_LOCK = threading.Lock()
_ADMIN_SNAPSHOT_REFRESH_AT = {}

_SNAPSHOT_SECRET_FIELDS = {
    'password', 'localpassword', 'cloudauthkey', 'authkey', 'token',
    'accesstoken', 'refreshtoken', 'secret', 'privatekey', 'credential',
    'credentials', 'authorization',
}


def _snapshot_cache_get(key, limit, allow_stale=True):
    cache_key = (key, int(limit))
    with _ADMIN_SNAPSHOT_CACHE_LOCK:
        entry = _ADMIN_SNAPSHOT_CACHE.get(cache_key)
    if not entry:
        return None, False
    age = max(0.0, time.monotonic() - entry['stored_at'])
    if age <= _ADMIN_SNAPSHOT_CACHE_TTL_SECONDS:
        return entry['data'], True
    return (entry['data'], False) if allow_stale else (None, False)


def _snapshot_cache_put(key, limit, data):
    with _ADMIN_SNAPSHOT_CACHE_LOCK:
        _ADMIN_SNAPSHOT_CACHE[(key, int(limit))] = {
            'data': data,
            'stored_at': time.monotonic(),
            'generated_at': _utcnow(),
        }


def _redact_admin_snapshot(value):
    """Prevent credentials from reaching the browser even for administrators."""
    if isinstance(value, dict):
        return {
            key: ('[redacted]' if str(key).replace('_', '').lower() in _SNAPSHOT_SECRET_FIELDS
                  else _redact_admin_snapshot(item))
            for key, item in value.items()
        }
    if isinstance(value, list):
        return [_redact_admin_snapshot(item) for item in value]
    return value


def _admin_snapshot_collection(collection_name: str, id_field: str, limit: int) -> dict:
    snapshots = list(_fs().collection(collection_name).limit(limit + 1).stream())
    truncated = len(snapshots) > limit
    items = [_redact_admin_snapshot(_doc_to_json(doc, id_field)) for doc in snapshots[:limit]]
    return {'items': items, 'loaded': len(items), 'truncated': truncated}


def _admin_snapshot_collection_group(group_name: str, id_field: str,
                                     parent_id_field: str, limit: int) -> dict:
    snapshots = list(_fs().collection_group(group_name).limit(limit + 1).stream())
    truncated = len(snapshots) > limit
    items = []
    for doc in snapshots[:limit]:
        item = _doc_to_json(doc, id_field)
        parent = getattr(getattr(doc, 'reference', None), 'parent', None)
        owner_ref = getattr(parent, 'parent', None)
        if not item.get(parent_id_field) and owner_ref is not None:
            item[parent_id_field] = owner_ref.id
        items.append(_redact_admin_snapshot(item))
    return {'items': items, 'loaded': len(items), 'truncated': truncated}


def _admin_snapshot_selection(raw_datasets: str | None):
    """Expand requested groups/keys while rejecting accidental full scans."""
    all_keys = set(_ADMIN_SNAPSHOT_COLLECTIONS) | set(_ADMIN_SNAPSHOT_SUBCOLLECTIONS)
    requested = [item.strip() for item in (raw_datasets or '').split(',') if item.strip()]
    if not requested:
        requested = list(_ADMIN_SNAPSHOT_DEFAULT_GROUPS)
    if 'all' in requested:
        requested = list(_ADMIN_SNAPSHOT_GROUPS) + [key for key in all_keys if key not in {
            item for group in _ADMIN_SNAPSHOT_GROUPS.values() for item in group
        }]

    unknown = [item for item in requested if item not in _ADMIN_SNAPSHOT_GROUPS and item not in all_keys and item != 'accounts']
    if unknown:
        raise ValueError('Unknown dataset: ' + ', '.join(sorted(set(unknown))))

    selected = []
    for item in requested:
        expanded = _ADMIN_SNAPSHOT_GROUPS.get(item, (item,))
        for key in expanded:
            if key in all_keys and key not in selected:
                selected.append(key)
    # Accounts are a projection of Auth + profiles.  They are always useful
    # with profiles and are cheap to derive after the parallel reads finish.
    include_accounts = 'accounts' in requested or 'profiles' in selected
    if include_accounts and 'profiles' not in selected:
        selected.insert(0, 'profiles')
    return selected, include_accounts


@app.route('/api/admin/data-snapshot', methods=['GET'])
@require_admin
@rate_limit(30, 60)
def admin_data_snapshot():
    """A bounded, partial-tolerant view of data written by the app/backend."""
    if not _fs():
        return jsonify({'success': False, 'error': 'Firestore unavailable'}), 503

    try:
        limit = int(request.args.get('limit', 100))
    except (TypeError, ValueError):
        return jsonify({'success': False, 'error': 'limit must be an integer'}), 400
    limit = max(1, min(limit, 100))
    try:
        selected, include_accounts = _admin_snapshot_selection(request.args.get('datasets'))
    except ValueError as exc:
        return jsonify({'success': False, 'error': str(exc)}), 400

    datasets = {}
    errors = {}
    error_details = {}
    cache_hits = 0
    cache_dataset_keys = set()
    stale_datasets = []
    request_id = _request_id()
    started = time.monotonic()
    force_requested = str(request.args.get('force', '')).lower() in ('1', 'true', 'yes')
    force_refresh = force_requested
    refresh_key = str(getattr(request, '_uid', '') or request.remote_addr or 'anonymous')
    refresh_allowed = True
    if force_refresh:
        with _ADMIN_SNAPSHOT_CACHE_LOCK:
            last_refresh = _ADMIN_SNAPSHOT_REFRESH_AT.get(refresh_key, 0.0)
            refresh_allowed = (time.monotonic() - last_refresh) >= 60.0
            if refresh_allowed:
                _ADMIN_SNAPSHOT_REFRESH_AT[refresh_key] = time.monotonic()
    refresh_throttled = force_requested and not refresh_allowed
    if refresh_throttled:
        force_refresh = False
    executor = ThreadPoolExecutor(max_workers=min(_ADMIN_SNAPSHOT_MAX_WORKERS, max(1, len(selected) + int(include_accounts))))
    futures = {}
    try:
        for key in selected:
            cached, fresh = _snapshot_cache_get(key, limit, allow_stale=True)
            if cached is not None and (fresh and not force_refresh or refresh_throttled):
                datasets[key] = cached
                cache_hits += 1
                cache_dataset_keys.add(key)
                if not fresh:
                    stale_datasets.append(key)
                continue
            if key in _ADMIN_SNAPSHOT_COLLECTIONS:
                collection_name, id_field = _ADMIN_SNAPSHOT_COLLECTIONS[key]
                futures[executor.submit(_admin_snapshot_collection, collection_name, id_field, limit)] = key
            else:
                group_name, id_field, parent_id_field = _ADMIN_SNAPSHOT_SUBCOLLECTIONS[key]
                futures[executor.submit(
                    _admin_snapshot_collection_group, group_name, id_field, parent_id_field, limit
                )] = key
        auth_future = executor.submit(_list_auth_users) if include_accounts else None
        wait_set = set(futures)
        if auth_future is not None:
            wait_set.add(auth_future)
        done, pending = wait(wait_set, timeout=_ADMIN_SNAPSHOT_TIMEOUT_SECONDS)
        for future, key in futures.items():
            if future not in done:
                stale, _ = _snapshot_cache_get(key, limit, allow_stale=True)
                datasets[key] = stale or {'items': [], 'loaded': 0, 'truncated': False}
                errors[key] = 'Dataset timed out. Refresh this dataset to try again.'
                error_details[key] = {'code': 'datasetTimeout', 'message': errors[key], 'retryable': True}
                if stale is not None:
                    stale_datasets.append(key)
                continue
            try:
                datasets[key] = future.result()
                _snapshot_cache_put(key, limit, datasets[key])
            except Exception as exc:
                stale, _ = _snapshot_cache_get(key, limit, allow_stale=True)
                datasets[key] = stale or {'items': [], 'loaded': 0, 'truncated': False}
                is_quota = 'quota' in str(exc).lower() or 'resourceexhausted' in type(exc).__name__.lower()
                errors[key] = 'Firestore daily read quota exhausted.' if is_quota else 'Dataset could not be loaded.'
                error_details[key] = {
                    'code': 'firestoreQuotaExceeded' if is_quota else 'datasetUnavailable',
                    'message': errors[key],
                    'retryable': True,
                }
                if stale is not None:
                    stale_datasets.append(key)
                print(f'Admin snapshot [{request_id}] failed for {key}: {exc}')
        if auth_future is not None:
            auth_users = []
            if auth_future in done:
                try:
                    auth_users = auth_future.result()
                except Exception as exc:
                    errors['accounts'] = 'Firebase Auth directory could not be loaded.'
                    error_details['accounts'] = {'code': 'authDirectoryUnavailable', 'message': errors['accounts'], 'retryable': True}
                    print(f'Admin snapshot [{request_id}] failed for Firebase Auth accounts: {exc}')
            else:
                errors['accounts'] = 'Firebase Auth directory timed out.'
                error_details['accounts'] = {'code': 'datasetTimeout', 'message': errors['accounts'], 'retryable': True}
    finally:
        # Firestore streams cannot always be cancelled.  Do not wait for a
        # straggler and make a healthy subset available to the dashboard.
        executor.shutdown(wait=False, cancel_futures=True)

    if include_accounts:
        profiles_by_uid = {
            str(item.get('uid') or item.get('ownerUid')): item
            for item in datasets.get('profiles', {}).get('items', [])
            if item.get('uid') or item.get('ownerUid')
        }
        accounts = []
        for auth_user in auth_users:
            uid = str(auth_user.get('uid') or '')
            accounts.append({**profiles_by_uid.get(uid, {}), **auth_user, 'uid': uid})
        known_uids = {item['uid'] for item in accounts}
        for uid, profile in profiles_by_uid.items():
            if uid not in known_uids:
                accounts.append({**profile, 'uid': uid, 'authRecordMissing': True})
        datasets['accounts'] = {'items': accounts, 'loaded': len(accounts), 'truncated': False}

    totals = {key: dataset['loaded'] for key, dataset in datasets.items()}
    estimated_reads = sum(
        int(dataset.get('loaded') or 0) + (1 if dataset.get('truncated') else 0)
        for key, dataset in datasets.items()
        if key not in cache_dataset_keys
    )
    duration_ms = round((time.monotonic() - started) * 1000)
    if errors or duration_ms > 5000:
        print(f'Admin snapshot [{request_id}] datasets={",".join(selected)} durationMs={duration_ms} partial={bool(errors)}')
    return jsonify({
        'success': True,
        'data': {
            'schemaVersion': 'admin-data-snapshot-v1',
            'generatedAt': _utcnow(),
            'limitPerDataset': limit,
            'datasets': datasets,
            'totals': totals,
            'partial': bool(errors),
            'errors': errors,
            'errorDetails': error_details,
            'cache': {
                'hit': cache_hits > 0,
                'stale': sorted(set(stale_datasets)),
                'generatedAt': _utcnow(),
                'refreshThrottled': refresh_throttled,
            },
            'requestId': request_id,
            'durationMs': duration_ms,
            'requestedDatasets': selected,
            # Approximate usage for Developer Hub; cached datasets contribute
            # zero new reads and writes are always zero for this GET.
            'usage': {
                'firestoreReads': estimated_reads,
                'firestoreWrites': 0,
                'cacheHits': cache_hits,
            },
        },
    })


# ============================================================================
# MOBILE FOREGROUND BOOTSTRAP
# ============================================================================
@app.route('/api/mobile/bootstrap', methods=['GET'])
@require_auth
def mobile_bootstrap():
    """Return the small set of invalidation state needed on foreground.

    Authentication is deliberately resolved by Firebase Auth only.  The
    endpoint reads catalog metadata and the user's unread count at most once
    per cache window, allowing the app to stop maintaining expensive realtime
    listeners while retaining a fresh badge and catalog revision.
    """
    global _mobile_catalog_meta_cache
    now = time.monotonic()
    catalog_revision = 0
    unread_count = 0
    catalog_cache_hit = False
    unread_cache_hit = False
    try:
        with _mobile_bootstrap_lock:
            if _mobile_catalog_meta_cache and now - _mobile_catalog_meta_cache[0] < 300:
                catalog_revision = _mobile_catalog_meta_cache[1]
                catalog_cache_hit = True
            elif _fs():
                meta = _fs().collection('VehicleCatalogMeta').document('current').get()
                raw = meta.to_dict() if meta.exists else {}
                catalog_revision = int(raw.get('revision') or 0)
                _mobile_catalog_meta_cache = (now, catalog_revision)

            cached_unread = _mobile_unread_cache.get(request._uid)
            if cached_unread and now - cached_unread[0] < 60:
                unread_count = cached_unread[1]
                unread_cache_hit = True
            elif _fs():
                query = (_fs().collection('UserNotifications')
                         .where('userId', '==', request._uid)
                         .where('status', '==', 'unread'))
                try:
                    from google.cloud.firestore_v1 import aggregation
                    aggregate = aggregation.AggregationQuery(query)
                    aggregate.count(alias='unread')
                    result = list(aggregate.get())
                    unread_count = int(result[0][0].value) if result else 0
                except Exception:
                    # Compatibility with older SDKs; cap the fallback so a
                    # corrupt account cannot turn foreground into a full scan.
                    unread_count = len(list(query.limit(1000).stream()))
                _mobile_unread_cache[request._uid] = (now, unread_count)
    except Exception as exc:
        # Bootstrap must never log a user out because Firestore is temporarily
        # unavailable.  The app keeps its local cache and retries later.
        print(f'[mobile-bootstrap] Firestore unavailable: {type(exc).__name__}')
        return jsonify({'success': True, 'data': {
            'serverTime': _utcnow(),
            'catalogRevision': catalog_revision,
            'unreadNotificationCount': unread_count,
            'accountState': 'active',
            'stale': True,
        }})
    return jsonify({'success': True, 'data': {
        'serverTime': _utcnow(),
        'catalogRevision': catalog_revision,
        'unreadNotificationCount': unread_count,
        'accountState': 'active',
        'cache': {
            'catalogHit': catalog_cache_hit,
            'unreadHit': unread_cache_hit,
        },
    }})


# ============================================================================
# MOBILE PUSH TOKEN REGISTRY (server-only Firestore collection)
# ============================================================================
@app.route('/api/mobile/push-tokens/<device_id>', methods=['PUT'])
@require_auth
def upsert_mobile_push_token(device_id):
    """Register one FCM/APNs token without exposing pushTokens to clients."""
    try:
        uuid.UUID(device_id)
    except (ValueError, AttributeError):
        return jsonify({'success': False, 'error': {'code': 'invalidDeviceId', 'message': 'deviceId must be a UUID'}}), 400
    body = request.get_json(silent=True) or {}
    token = str(body.get('token') or '').strip()
    platform = str(body.get('platform') or '').strip().lower()
    bundle_id = str(body.get('bundleId') or '').strip()
    app_version = str(body.get('appVersion') or '').strip()
    locale = str(body.get('locale') or '').strip()
    if not token or platform not in {'ios', 'android'} or not bundle_id or not app_version:
        return jsonify({'success': False, 'error': {'code': 'invalidPayload', 'message': 'token, platform, bundleId and appVersion are required'}}), 400
    data = {
        'token': token,
        'platform': platform,
        'bundleId': bundle_id,
        'appVersion': app_version,
        'locale': locale[:32],
        'uid': request._uid,
        'updatedAt': datetime.now(timezone.utc),
    }
    if _firebase_available and _firestore_db:
        _firestore_db.collection('users').document(request._uid).collection('pushTokens').document(device_id).set(data, merge=True)
    else:
        _local_push_tokens[(request._uid, device_id)] = data
    return jsonify({'success': True, 'data': {'deviceId': device_id}})


@app.route('/api/mobile/push-tokens/<device_id>', methods=['DELETE'])
@require_auth
def revoke_mobile_push_token(device_id):
    try:
        uuid.UUID(device_id)
    except (ValueError, AttributeError):
        return jsonify({'success': False, 'error': {'code': 'invalidDeviceId', 'message': 'deviceId must be a UUID'}}), 400
    if _firebase_available and _firestore_db:
        ref = _firestore_db.collection('users').document(request._uid).collection('pushTokens').document(device_id)
        ref.delete()
    else:
        _local_push_tokens.pop((request._uid, device_id), None)
    return jsonify({'success': True})


def send_smart_charge_push(uid, *, session_id, vehicle_id=None, state, target_percent=None, route='smart_charge',
                           silent=False, stop_reason=None, estimated_soc=None, energy_wh=None,
                           start_soc=None, duration_seconds=None):
    """Send one durable Smart Charge event, deduplicated by eventKey.
    ``silent`` = data-only refresh signal for the account's other phones."""
    if silent:
        from shelly.push_notifications import send_state_push
        return send_state_push(uid, session_id=session_id, vehicle_id=vehicle_id, state=state,
            db=_firestore_db if _firebase_available else None, messaging=_firebase_messaging,
            local_tokens=_local_push_tokens)
    from shelly.push_notifications import send_terminal_push
    return send_terminal_push(uid, session_id=session_id, vehicle_id=vehicle_id,
        state=state, target_percent=target_percent, route=route,
        stop_reason=stop_reason, estimated_soc=estimated_soc, energy_wh=energy_wh,
        start_soc=start_soc, duration_seconds=duration_seconds,
        db=_firestore_db if _firebase_available else None, messaging=_firebase_messaging,
        local_tokens=_local_push_tokens, local_deliveries=_local_push_deliveries)


# ═══════════════════════════════════════════════════════════════
# IMPORT / EXPORT
# ═══════════════════════════════════════════════════════════════
@app.route('/api/admin/export', methods=['GET'])
@require_admin
def admin_export():
    entity = request.args.get('entity', '')
    fmt = request.args.get('format', 'json')
    col_name = ENTITIES.get(entity)
    if not col_name:
        return jsonify({'success': False, 'error': 'Entity không hợp lệ'}), 400
    if not _fs():
        return jsonify({'success': False, 'error': 'Firestore unavailable'}), 503

    q = _fs().collection(col_name)
    owner = request.args.get('ownerUid')
    vehicle = request.args.get('vehicleId')
    if owner:
        q = q.where('ownerUid', '==', owner)
    if vehicle:
        q = q.where('vehicleId', '==', vehicle)

    docs = q.stream()
    rows = []
    for doc in docs:
        d = doc.to_dict()
        d['_id'] = doc.id
        # Convert non-serializable types
        for k, v in d.items():
            if hasattr(v, 'isoformat'):
                d[k] = v.isoformat()
            elif hasattr(v, 'timestamp'):
                d[k] = v.isoformat() if hasattr(v, 'isoformat') else str(v)
        rows.append(d)

    if fmt == 'csv':
        if not rows:
            return Response('', mimetype='text/csv')
        return Response(
            csv_text(rows),
            mimetype='text/csv',
            headers={'Content-Disposition': f'attachment; filename={entity}.csv'},
        )

    return jsonify({'success': True, 'data': rows, 'total': len(rows)})


@app.route('/api/admin/import', methods=['POST'])
@require_admin
def admin_import():
    entity = request.args.get('entity', '')
    mode = request.args.get('mode', 'upsert')
    col_name = ENTITIES.get(entity)
    if not col_name:
        return jsonify({'success': False, 'error': 'Entity không hợp lệ'}), 400
    if not _fs():
        return jsonify({'success': False, 'error': 'Firestore unavailable'}), 503

    # Support JSON body or file upload
    records = []
    if request.is_json:
        records = request.get_json() or []
        if isinstance(records, dict):
            records = records.get('data', [])
    elif 'file' in request.files:
        f = request.files['file']
        content = f.read().decode('utf-8')
        if f.filename.endswith('.csv'):
            reader = csv.DictReader(io.StringIO(content))
            records = list(reader)
        else:
            records = json.loads(content)
            if isinstance(records, dict):
                records = records.get('data', records)

    inserted = 0
    updated = 0
    rejected = 0
    errors = []

    for i, record in enumerate(records):
        try:
            record = _ensure_schema(record, entity)
            doc_id = record.pop('_id', None) or str(uuid.uuid4())

            if mode == 'upsert':
                _fs().collection(col_name).document(doc_id).set(record, merge=True)
                updated += 1
            else:
                _fs().collection(col_name).document(doc_id).set(record)
                inserted += 1
        except Exception as e:
            rejected += 1
            errors.append({'row': i, 'error': str(e)})

    _audit('admin_import', col_name, '', request._uid, request._email,
           {'inserted': inserted, 'updated': updated, 'rejected': rejected})

    return jsonify({
        'success': True,
        'data': {
            'inserted': inserted,
            'updated': updated,
            'rejected': rejected,
            'errorDetails': errors,
        },
    })


# ═══════════════════════════════════════════════════════════════
# TELEMETRY (public cho dashboard, dùng seed data khi chưa có auth)
# ═══════════════════════════════════════════════════════════════
_telemetry_seed = []


def _seed_telemetry():
    now = datetime.now(timezone.utc).replace(second=0, microsecond=0)
    trips = [
        {'trip_id': 'TRIP-001', 'base_lat': 21.0285, 'base_lng': 105.8542, 'soc_start': 95, 'offset_h': -8},
        {'trip_id': 'TRIP-002', 'base_lat': 21.0285, 'base_lng': 105.8542, 'soc_start': 82, 'offset_h': -6},
        {'trip_id': 'TRIP-003', 'base_lat': 21.0350, 'base_lng': 105.8400, 'soc_start': 68, 'offset_h': -2},
    ]
    for t in trips:
        lat, lng, soc = t['base_lat'], t['base_lng'], t['soc_start']
        for i in range(5):
            spd = random.randint(0, 60) if i > 0 else 0
            alt = random.randint(5, 40)
            ts = (now + timedelta(hours=t['offset_h'], minutes=i * 5)).strftime('%Y-%m-%dT%H:%M:%SZ')
            _telemetry_seed.append({
                'trip_id': t['trip_id'], 'timestamp': ts,
                'latitude': round(lat + i * 0.003 * random.uniform(0.5, 1.5), 6),
                'longitude': round(lng - i * 0.005 * random.uniform(0.5, 1.5), 6),
                'speed_kmh': spd, 'altitude_m': alt,
                'current_soc': max(0, soc - i * random.randint(1, 3)),
            })


_seed_telemetry()


@app.route('/api/telemetry', methods=['GET'])
@require_auth
def get_telemetry():
    """Trả telemetry — ưu tiên Firestore, chỉ fallback demo khi bật ALLOW_DEMO_DATA."""
    if _fs():
        q = _fs().collection('TelemetryPoints').where('isDeleted', '==', False)
        if request._role != 'admin':
            q = q.where('ownerUid', '==', request._uid)
        trip = request.args.get('trip_id')
        if trip:
            q = q.where('trip_id', '==', trip)
        docs = q.limit(500).stream()
        data = [{'_id': d.id, **d.to_dict()} for d in docs]
        return jsonify(data)
    if not _allow_demo_data:
        return jsonify([])
    # Fallback to seed only in demo mode
    trip = request.args.get('trip_id')
    data = [r for r in _telemetry_seed if not trip or r['trip_id'] == trip]
    return jsonify(data)


# Backward-compatible endpoints (cho dashboard hiện tại)
@app.route('/api/charge-logs', methods=['GET'])
@require_auth
def get_charge_logs():
    """Public charge logs — ưu tiên Firestore, chỉ fallback demo khi bật ALLOW_DEMO_DATA."""
    vid = request.args.get('vehicleId')
    if _fs():
        q = _fs().collection('ChargeLogs').where('isDeleted', '==', False)
        if request._role != 'admin':
            q = q.where('ownerUid', '==', request._uid)
        if vid:
            q = q.where('vehicleId', '==', vid)
        docs = q.order_by('startTime', direction='DESCENDING').limit(100).stream()
        logs = [{'logId': d.id, **d.to_dict()} for d in docs]
        return jsonify({'success': True, 'data': logs})
    if not _allow_demo_data:
        return jsonify({'success': True, 'data': []})
    # Seed fallback only in demo mode
    seed = _seed_charge_logs()
    logs = [l for l in seed if not vid or l['vehicleId'] == vid]
    return jsonify({'success': True, 'data': logs})


def _seed_charge_logs():
    now = datetime.now()
    out = []
    for sb, eb, odo, d in [(15, 100, 1230, 1), (30, 95, 1180, 3), (8, 100, 1100, 5),
                            (22, 88, 1020, 7), (5, 100, 950, 10)]:
        out.append({
            'logId': str(uuid.uuid4()), 'vehicleId': 'VF-OPES-001',
            'startTime': (now - timedelta(days=d, hours=8)).isoformat(),
            'endTime': (now - timedelta(days=d, hours=5)).isoformat(),
            'startBatteryPercent': sb, 'endBatteryPercent': eb, 'odoAtCharge': odo,
        })
    return out


# ═══════════════════════════════════════════════════════════════
# AI MODEL — Battery Degradation (chuyển nguyên từ ai_api.py)
# ═══════════════════════════════════════════════════════════════

class BatteryDegradationModel:
    MAX_CYCLES = 800
    NOMINAL_CAPACITY_KWH = 1.5
    CRITICAL_HEALTH = 60

    def predict_degradation(self, charge_logs: list) -> dict:
        if not charge_logs or len(charge_logs) < 3:
            return {
                'healthScore': 100.0, 'healthStatus': 'Chưa đủ dữ liệu',
                'healthStatusCode': 'insufficient_data',
                'equivalentCycles': 0, 'remainingCycles': self.MAX_CYCLES,
                'estimatedLifeMonths': None, 'avgChargeRate': 0, 'avgDoD': 0,
                'degradationFactors': [],
                'recommendations': ['Cần ít nhất 3 lần sạc để phân tích'],
                'confidence': 0.0,
            }

        equivalent_cycles = self._calc_eq_cycles(charge_logs)
        avg_dod = self._calc_avg_dod(charge_logs)
        avg_charge_rate = self._calc_avg_rate(charge_logs)
        charge_rate_trend = self._calc_rate_trend(charge_logs)
        total_odo = max((l.get('odoAtCharge', 0) for l in charge_logs), default=0)

        cycle_aging = (equivalent_cycles / self.MAX_CYCLES) * 100
        dod_stress = max(0, (avg_dod - 50) / 100.0) if avg_dod > 50 else 0
        rate_stress = max(0, (avg_charge_rate - 20) / 100.0) if avg_charge_rate > 20 else 0
        calendar_stress = self._calendar_stress(charge_logs)
        total_aging = cycle_aging * (1 + dod_stress + rate_stress) + calendar_stress
        health_score = max(0, min(100, 100 - total_aging))

        remaining_cycles = max(0, self.MAX_CYCLES - equivalent_cycles)
        cpm = self._cycles_per_month(charge_logs)
        est_life = round(remaining_cycles / cpm, 1) if cpm > 0 else None

        factors = self._factors(avg_dod, avg_charge_rate, charge_rate_trend, equivalent_cycles)
        recs = self._recommendations(health_score, avg_dod, avg_charge_rate, charge_rate_trend)
        confidence = min(1.0, len(charge_logs) / 50) * 100

        if health_score >= 80:
            status, code = 'Tốt', 'good'
        elif health_score >= 60:
            status, code = 'Khá', 'fair'
        elif health_score >= 40:
            status, code = 'Trung bình', 'average'
        else:
            status, code = 'Cần thay pin', 'poor'

        return {
            'healthScore': round(health_score, 1), 'healthStatus': status,
            'healthStatusCode': code,
            'equivalentCycles': round(equivalent_cycles, 1),
            'remainingCycles': round(remaining_cycles, 1),
            'estimatedLifeMonths': est_life,
            'avgChargeRate': round(avg_charge_rate, 2),
            'avgDoD': round(avg_dod, 1),
            'chargeRateTrend': round(charge_rate_trend, 3),
            'totalOdometer': total_odo,
            'degradationFactors': factors, 'recommendations': recs,
            'confidence': round(confidence, 1), 'modelVersion': '2.0-statistical',
        }

    def _calc_eq_cycles(self, logs):
        return sum((l['endBatteryPercent'] - l['startBatteryPercent']) / 100.0 for l in logs)

    def _calc_avg_dod(self, logs):
        return sum(100 - l['startBatteryPercent'] for l in logs) / len(logs) if logs else 0

    def _calc_avg_rate(self, logs):
        rates = []
        for l in logs:
            try:
                h = (datetime.fromisoformat(l['endTime']) - datetime.fromisoformat(l['startTime'])).total_seconds() / 3600
                if h > 0:
                    rates.append((l['endBatteryPercent'] - l['startBatteryPercent']) / h)
            except (ValueError, KeyError):
                pass
        return sum(rates) / len(rates) if rates else 0

    def _calc_rate_trend(self, logs):
        rates = []
        for l in sorted(logs, key=lambda x: x.get('startTime', '')):
            try:
                h = (datetime.fromisoformat(l['endTime']) - datetime.fromisoformat(l['startTime'])).total_seconds() / 3600
                if h > 0:
                    rates.append((l['endBatteryPercent'] - l['startBatteryPercent']) / h)
            except (ValueError, KeyError):
                pass
        if len(rates) < 3:
            return 0.0
        n = len(rates)
        xm = (n - 1) / 2
        ym = sum(rates) / n
        num = sum((i - xm) * (rates[i] - ym) for i in range(n))
        den = sum((i - xm) ** 2 for i in range(n))
        return num / den if den else 0

    def _calendar_stress(self, logs):
        try:
            times = [datetime.fromisoformat(l['startTime']) for l in logs]
            return max(0, ((datetime.now() - min(times)).days / 365) * 2.0) if times else 0
        except (ValueError, KeyError):
            return 0

    def _cycles_per_month(self, logs):
        try:
            times = sorted(datetime.fromisoformat(l['startTime']) for l in logs)
            if len(times) < 2:
                return 0
            months = max(1, (times[-1] - times[0]).days / 30)
            return self._calc_eq_cycles(logs) / months
        except (ValueError, KeyError):
            return 0

    def _factors(self, dod, rate, trend, cycles):
        f = []
        if cycles > self.MAX_CYCLES * 0.7:
            f.append({'factor': 'Số chu kỳ sạc cao', 'severity': 'high',
                       'detail': f'{cycles:.0f}/{self.MAX_CYCLES} chu kỳ'})
        if dod > 80:
            f.append({'factor': 'Xả pin quá sâu', 'severity': 'high',
                       'detail': f'DoD TB {dod:.0f}%'})
        elif dod > 60:
            f.append({'factor': 'Mức xả pin trung bình', 'severity': 'medium',
                       'detail': f'DoD TB {dod:.0f}%'})
        if trend < -0.1:
            f.append({'factor': 'Tốc độ sạc giảm dần', 'severity': 'medium',
                       'detail': f'Giảm {abs(trend):.2f} %/h/chu kỳ'})
        if rate > 30:
            f.append({'factor': 'Sạc quá nhanh', 'severity': 'medium',
                       'detail': f'TB {rate:.1f} %/h'})
        if not f:
            f.append({'factor': 'Không phát hiện vấn đề', 'severity': 'low',
                       'detail': 'Pin hoạt động bình thường'})
        return f

    def _recommendations(self, score, dod, rate, trend):
        r = []
        if dod > 80:
            r.append('🔋 Sạc pin sớm hơn — tránh để dưới 20%')
        if rate > 30:
            r.append('⚡ Giảm tốc độ sạc — sạc chậm bền hơn')
        if trend < -0.1:
            r.append('📉 Tốc độ sạc đang giảm — cân nhắc kiểm tra')
        if score < 60:
            r.append('🔧 Sức khỏe < 60% — nên đến VinFast kiểm tra')
        if not r:
            r.append('✅ Pin hoạt động tốt — duy trì thói quen hiện tại')
        return r


class ChargingPatternAnalyzer:
    def analyze(self, charge_logs: list) -> dict:
        if not charge_logs or len(charge_logs) < 3:
            return {
                'peakChargingHour': None, 'peakChargingDay': None,
                'avgCycleDays': None, 'chargeFrequencyPerWeek': None,
                'avgSessionDuration': None, 'preferredChargeRange': None,
                'patterns': [],
            }

        hour_counts = [0] * 24
        day_counts = [0] * 7
        day_names = ['Thứ 2', 'Thứ 3', 'Thứ 4', 'Thứ 5', 'Thứ 6', 'Thứ 7', 'Chủ nhật']
        durations = []
        starts_pct = []
        ends_pct = []

        for l in charge_logs:
            try:
                t = datetime.fromisoformat(l['startTime'])
                hour_counts[t.hour] += 1
                day_counts[t.weekday()] += 1
            except (ValueError, KeyError):
                pass
            try:
                s = datetime.fromisoformat(l['startTime'])
                e = datetime.fromisoformat(l['endTime'])
                durations.append((e - s).total_seconds() / 3600)
            except (ValueError, KeyError):
                pass
            starts_pct.append(l.get('startBatteryPercent', 50))
            ends_pct.append(l.get('endBatteryPercent', 100))

        peak_hour = hour_counts.index(max(hour_counts))
        peak_day = day_counts.index(max(day_counts))

        try:
            times = sorted(datetime.fromisoformat(l['startTime']) for l in charge_logs)
            gaps = [(times[i] - times[i - 1]).total_seconds() / 86400 for i in range(1, len(times))]
            avg_cycle = sum(gaps) / len(gaps) if gaps else None
        except (ValueError, KeyError):
            avg_cycle = None

        freq = (7 / avg_cycle) if avg_cycle and avg_cycle > 0 else None
        avg_dur = sum(durations) / len(durations) if durations else None
        pref = {
            'avgStart': round(sum(starts_pct) / len(starts_pct)) if starts_pct else 0,
            'avgEnd': round(sum(ends_pct) / len(ends_pct)) if ends_pct else 0,
        }

        patterns = []
        if peak_hour >= 22 or peak_hour <= 5:
            patterns.append('🌙 Thường sạc ban đêm')
        elif 6 <= peak_hour <= 9:
            patterns.append('🌅 Thường sạc buổi sáng')
        elif 17 <= peak_hour <= 21:
            patterns.append('🌆 Thường sạc buổi tối')
        if pref['avgStart'] < 20:
            patterns.append('⚠️ Thường xả pin rất sâu')
        elif pref['avgStart'] > 40:
            patterns.append('👍 Sạc khi còn nhiều pin')
        if pref['avgEnd'] >= 95:
            patterns.append('🔌 Thường sạc đầy 100%')

        return {
            'peakChargingHour': f'{peak_hour:02d}:00',
            'peakChargingDay': day_names[peak_day],
            'avgCycleDays': round(avg_cycle, 1) if avg_cycle else None,
            'chargeFrequencyPerWeek': round(freq, 1) if freq else None,
            'avgSessionDuration': round(avg_dur, 1) if avg_dur else None,
            'preferredChargeRange': pref,
            'patterns': patterns,
        }


degradation_model = BatteryDegradationModel()
pattern_analyzer = ChargingPatternAnalyzer()


# ═══════════════════════════════════════════════════════════════
# AI ENDPOINTS
# ═══════════════════════════════════════════════════════════════
def _get_profile(vehicle_id: str):
    if _fs():
        doc = _fs().collection('AiVehicleProfiles').document(vehicle_id).get()
        return doc.to_dict() if doc.exists else None
    return _local_profiles.get(vehicle_id)


def _save_profile(vehicle_id: str, profile: dict):
    if _fs():
        _fs().collection('AiVehicleProfiles').document(vehicle_id).set(profile, merge=True)
    else:
        _local_profiles[vehicle_id] = profile


def _can_access_vehicle(vehicle_id: str) -> bool:
    """Authorize a personal AI profile against the verified request identity."""
    if getattr(request, '_role', None) == 'admin':
        return True
    if not valid_document_id(vehicle_id):
        return False
    if _fs():
        snapshot = _fs().collection('Vehicles').document(vehicle_id).get()
        return bool(snapshot.exists and (snapshot.to_dict() or {}).get('ownerUid') == request._uid)
    profile = _local_profiles.get(vehicle_id) or {}
    return profile.get('ownerUid') == getattr(request, '_uid', None)


def _to_dt(v):
    if v is None:
        return None
    if isinstance(v, datetime):
        return v
    if hasattr(v, 'to_datetime'):
        return v.to_datetime()
    if hasattr(v, 'isoformat') and not isinstance(v, str):
        return v
    if isinstance(v, str):
        try:
            return datetime.fromisoformat(v.replace('Z', '+00:00'))
        except ValueError:
            return None
    return None


def _build_training_dataset(vehicle_id: str):
    """Build dataset đầy đủ trường từ Firestore cho train AI."""
    if not _fs():
        return []

    charge_docs = list(
        _fs().collection('ChargeLogs')
        .where('vehicleId', '==', vehicle_id)
        .where('isDeleted', '==', False)
        .limit(500)
        .stream()
    )
    if not charge_docs:
        return []

    trip_docs = list(
        _fs().collection('TripLogs')
        .where('vehicleId', '==', vehicle_id)
        .where('isDeleted', '==', False)
        .stream()
    )
    telemetry_docs = list(
        _fs().collection('TelemetryPoints')
        .where('vehicleId', '==', vehicle_id)
        .where('isDeleted', '==', False)
        .limit(1000)
        .stream()
    )
    sample_docs = list(
        _fs().collection('ChargeSamples')
        .where('vehicleId', '==', vehicle_id)
        .where('isDeleted', '==', False)
        .limit(1500)
        .stream()
    )

    trips = []
    for d in trip_docs:
        x = d.to_dict() or {}
        x['_id'] = d.id
        x['_start'] = _to_dt(x.get('startTime'))
        x['_end'] = _to_dt(x.get('endTime'))
        trips.append(x)

    telemetry = []
    for d in telemetry_docs:
        x = d.to_dict() or {}
        x['_time'] = _to_dt(x.get('timestamp')) or _to_dt(x.get('createdAt'))
        telemetry.append(x)

    samples_by_session = {}
    for d in sample_docs:
        x = d.to_dict() or {}
        sid = x.get('sessionId')
        if sid:
            samples_by_session.setdefault(sid, []).append(x)

    from shelly import history_quality

    records = []
    for d in charge_docs:
        c = d.to_dict() or {}
        # Hidden and junk logs never train a model (Task 126).
        if not history_quality.is_visible(c):
            continue
        start = _to_dt(c.get('startTime'))
        end = _to_dt(c.get('endTime'))
        if not start or not end:
            continue

        gain = (c.get('endBatteryPercent', 0) - c.get('startBatteryPercent', 0))
        hours = max((end - start).total_seconds() / 3600, 1e-6)
        avg_rate = gain / hours
        session_id = c.get('sessionId') or d.id
        samples = samples_by_session.get(session_id, [])

        recent_trips = [
            t for t in trips
            if t.get('_end') and t.get('_end') <= start and (start - t.get('_end')).days <= 14
        ]
        recent_trips = sorted(recent_trips, key=lambda x: x.get('_end'), reverse=True)[:5]
        avg_trip_distance = round(sum((t.get('distance') or 0) for t in recent_trips) / len(recent_trips), 3) if recent_trips else 0
        avg_trip_speed = round(sum((t.get('avgSpeedKmh') or 0) for t in recent_trips) / len(recent_trips), 3) if recent_trips else 0
        avg_trip_consumption = round(sum((t.get('batteryConsumed') or 0) for t in recent_trips) / len(recent_trips), 3) if recent_trips else 0

        telemetry_near = [
            p for p in telemetry
            if p.get('_time') and start - timedelta(hours=24) <= p.get('_time') <= end + timedelta(hours=2)
        ]

        rec = {
            'recordId': d.id,
            'vehicleId': vehicle_id,
            'ownerUid': c.get('ownerUid'),
            'sessionId': session_id,
            'startTime': start.isoformat(),
            'endTime': end.isoformat(),
            'startBatteryPercent': int(c.get('startBatteryPercent', 0)),
            'endBatteryPercent': int(c.get('endBatteryPercent', 0)),
            'chargeGainPercent': int(gain),
            'odoAtCharge': int(c.get('odoAtCharge', 0)),
            'targetBatteryPercent': c.get('targetBatteryPercent'),
            'durationHours': round(hours, 4),
            'avgChargeRate': round(avg_rate, 4),
            'chargeRatePerMin': round(avg_rate / 60.0, 6),
            'recentTripCount': len(recent_trips),
            'recentTripAvgDistanceKm': avg_trip_distance,
            'recentTripAvgSpeedKmh': avg_trip_speed,
            'recentTripAvgConsumptionPercent': avg_trip_consumption,
            'telemetryPointCountAroundSession': len(telemetry_near),
            'chargeSampleCount': len(samples),
            'dataQualityScore': 1.0,
            'source': c.get('source', 'app_live_charge'),
            'normalizedAt': _utcnow(),
            'schemaVersion': 'ai-dataset-v2',
        }
        records.append(rec)
    return records


@app.route('/api/admin/ai/dataset/<vehicle_id>', methods=['GET'])
@require_admin
def ai_dataset(vehicle_id):
    records = _build_training_dataset(vehicle_id)
    return jsonify({
        'success': True,
        'data': {
            'vehicleId': vehicle_id,
            'total': len(records),
            'schemaVersion': 'ai-dataset-v2',
            'requiredFields': [
                'startBatteryPercent', 'endBatteryPercent', 'startTime', 'endTime',
                'durationHours', 'avgChargeRate', 'chargeGainPercent',
                'recentTripAvgDistanceKm', 'recentTripAvgConsumptionPercent',
                'telemetryPointCountAroundSession',
            ],
            'records': records,
        },
    })


@app.route('/api/ai/predict-degradation', methods=['POST'])
@require_auth
@rate_limit(90, 60)
def ai_predict():
    data = request.get_json() or {}
    charge_logs = data.get('chargeLogs', [])
    vehicle_id = data.get('vehicleId', '')
    if vehicle_id and not _can_access_vehicle(vehicle_id):
        return jsonify({'success': False, 'error': 'Forbidden'}), 403
    if not charge_logs:
        return jsonify({'success': False, 'error': 'Cần cung cấp chargeLogs'}), 400
    try:
        pred = degradation_model.predict_degradation(charge_logs)
        pred['vehicleId'] = vehicle_id
        pred['analyzedAt'] = _utcnow()
        profile = _get_profile(vehicle_id) if vehicle_id else None
        if profile and profile.get('trainedAt'):
            adj = profile.get('healthAdjustment', 0)
            pred['healthScore'] = round(max(0, min(100, pred['healthScore'] + adj)), 1)
            pred['modelSource'] = 'personalized'
            pred['profileVersion'] = profile.get('version')
            pred['profileTrainedAt'] = profile.get('trainedAt')
        else:
            pred['modelSource'] = 'rule-based'
        return jsonify({'success': True, 'data': pred})
    except Exception as e:
        return _internal_error(e)


@app.route('/api/ai/analyze-patterns', methods=['POST'])
@require_auth
@rate_limit(90, 60)
def ai_analyze():
    data = request.get_json() or {}
    charge_logs = data.get('chargeLogs', [])
    vehicle_id = data.get('vehicleId', '')
    if vehicle_id and not _can_access_vehicle(vehicle_id):
        return jsonify({'success': False, 'error': 'Forbidden'}), 403
    try:
        result = pattern_analyzer.analyze(charge_logs)
        result['vehicleId'] = vehicle_id
        result['analyzedAt'] = _utcnow()
        profile = _get_profile(vehicle_id) if vehicle_id else None
        result['modelSource'] = 'personalized' if profile and profile.get('trainedAt') else 'rule-based'
        return jsonify({'success': True, 'data': result})
    except Exception as e:
        return _internal_error(e)


@app.route('/api/ai/train-vehicle-profile', methods=['POST'])
@require_auth
@rate_limit(3, 3600)
def ai_train():
    data = request.get_json() or {}
    vehicle_id = data.get('vehicleId', '')
    charge_logs = data.get('chargeLogs', [])
    if not vehicle_id:
        return jsonify({'success': False, 'error': 'vehicleId là bắt buộc'}), 400
    if not _can_access_vehicle(vehicle_id):
        return jsonify({'success': False, 'error': 'Forbidden'}), 403
    if len(charge_logs) < 5:
        return jsonify({'success': False, 'error': f'Cần ≥ 5 lần sạc (hiện {len(charge_logs)})'}), 400
    try:
        pred = degradation_model.predict_degradation(charge_logs)
        patt = pattern_analyzer.analyze(charge_logs)
        dod, rate, cyc = pred.get('avgDoD', 50), pred.get('avgChargeRate', 20), pred.get('equivalentCycles', 0)
        adj = 0.0
        if dod < 60: adj += 2.0
        elif dod > 85: adj -= 3.0
        if rate < 25: adj += 1.5
        elif rate > 35: adj -= 2.0

        profile = {
            'vehicleId': vehicle_id, 'trainedAt': _utcnow(), 'version': '1.0',
            'ownerUid': request._uid,
            'dataPoints': len(charge_logs), 'healthAdjustment': round(adj, 2),
            'stats': {
                'avgDoD': round(dod, 1), 'avgChargeRate': round(rate, 2),
                'equivalentCycles': round(cyc, 1),
                'peakChargingHour': patt.get('peakChargingHour'),
                'chargeFrequencyPerWeek': patt.get('chargeFrequencyPerWeek'),
            },
        }
        _save_profile(vehicle_id, profile)
        return jsonify({'success': True, 'data': profile,
                        'message': f'Profile trained cho {vehicle_id}'})
    except Exception as e:
        return _internal_error(e)


@app.route('/api/ai/profile-status/<vehicle_id>', methods=['GET'])
@require_auth
def ai_profile_status(vehicle_id):
    if not _can_access_vehicle(vehicle_id):
        return jsonify({'success': False, 'error': 'Forbidden'}), 403
    profile = _get_profile(vehicle_id)
    if not profile:
        return jsonify({'success': True, 'data': {
            'vehicleId': vehicle_id, 'hasTrained': False,
            'trainedAt': None, 'version': None, 'dataPoints': 0,
        }})
    return jsonify({'success': True, 'data': {
        'vehicleId': vehicle_id, 'hasTrained': True,
        'trainedAt': profile.get('trainedAt'), 'version': profile.get('version'),
        'dataPoints': profile.get('dataPoints', 0),
        'healthAdjustment': profile.get('healthAdjustment', 0),
        'stats': profile.get('stats'),
    }})


# ── Admin AI: normalize + train + test ──
@app.route('/api/admin/ai/normalize-dataset', methods=['POST'])
@require_admin
def ai_normalize():
    """Chuẩn hóa dataset trước khi train."""
    data = request.get_json() or {}
    records = data.get('records', [])
    cleaned = []
    rejected = []
    for i, r in enumerate(records):
        try:
            # Validate required fields
            for k in ('startBatteryPercent', 'endBatteryPercent', 'startTime', 'endTime'):
                if k not in r:
                    raise ValueError(f'Thiếu field {k}')
            sb, eb = int(r['startBatteryPercent']), int(r['endBatteryPercent'])
            if not (0 <= sb <= 100 and 0 <= eb <= 100):
                raise ValueError('Pin phải 0-100')
            if eb <= sb:
                raise ValueError('endBattery phải > startBattery')
            datetime.fromisoformat(r['startTime'])
            datetime.fromisoformat(r['endTime'])
            r['dataQualityScore'] = 1.0
            r['normalizedAt'] = _utcnow()
            r['source'] = r.get('source', 'import')
            cleaned.append(r)
        except Exception as e:
            rejected.append({'row': i, 'error': str(e)})

    return jsonify({
        'success': True,
        'data': {'cleaned': len(cleaned), 'rejected': len(rejected),
                 'records': cleaned, 'errors': rejected},
    })


@app.route('/api/admin/ai/train', methods=['POST'])
@require_admin
def ai_admin_train():
    """Train model cho vehicle từ dataset đã normalize."""
    data = request.get_json() or {}
    vehicle_id = data.get('vehicleId', '')
    records = data.get('records', [])
    if not records and vehicle_id:
        records = _build_training_dataset(vehicle_id)
    if not vehicle_id or len(records) < 5:
        return jsonify({'success': False, 'error': 'Cần vehicleId + ≥ 5 records'}), 400

    pred = degradation_model.predict_degradation(records)
    patt = pattern_analyzer.analyze(records)
    dod, rate = pred.get('avgDoD', 50), pred.get('avgChargeRate', 20)
    adj = 0.0
    if dod < 60: adj += 2.0
    elif dod > 85: adj -= 3.0
    if rate < 25: adj += 1.5
    elif rate > 35: adj -= 2.0

    profile = {
        'vehicleId': vehicle_id, 'trainedAt': _utcnow(), 'version': '2.0',
        'modelType': 'vinfast-personalized-degradation',
        'schemaVersion': 'ai-profile-v2',
        'dataPoints': len(records), 'healthAdjustment': round(adj, 2),
        'featureSchema': [
            'startBatteryPercent', 'endBatteryPercent', 'durationHours',
            'avgChargeRate', 'recentTripAvgDistanceKm',
            'recentTripAvgConsumptionPercent', 'telemetryPointCountAroundSession',
        ],
        'stats': {
            'avgDoD': round(dod, 1), 'avgChargeRate': round(rate, 2),
            'equivalentCycles': round(pred.get('equivalentCycles', 0), 1),
            'peakChargingHour': patt.get('peakChargingHour'),
            'chargeFrequencyPerWeek': patt.get('chargeFrequencyPerWeek'),
            'avgSessionDuration': patt.get('avgSessionDuration'),
        },
        'trainingSummary': {
            'recordsUsed': len(records),
            'modelSource': 'firestore-auto' if data.get('records') in (None, []) else 'request-payload',
        },
    }
    _save_profile(vehicle_id, profile)
    _audit('ai_train', 'AiVehicleProfiles', vehicle_id, request._uid, request._email,
           {'dataPoints': len(records)})

    # Auto-refresh insight after train
    insight_ok, insight_err = _refresh_vehicle_insight(vehicle_id)

    return jsonify({
        'success': True,
        'data': profile,
        'insightRefreshed': insight_ok,
        'insightError': insight_err,
    })


@app.route('/api/admin/ai/test', methods=['POST'])
@require_admin
def ai_admin_test():
    """Test model đã train trên dataset."""
    data = request.get_json() or {}
    vehicle_id = data.get('vehicleId', '')
    records = data.get('records', [])
    if not records and vehicle_id:
        records = _build_training_dataset(vehicle_id)
    profile = _get_profile(vehicle_id)
    if not profile:
        return jsonify({'success': False, 'error': 'Chưa có profile — cần train trước'}), 400

    pred = degradation_model.predict_degradation(records)
    adj = profile.get('healthAdjustment', 0)
    pred['healthScore'] = round(max(0, min(100, pred['healthScore'] + adj)), 1)
    pred['modelSource'] = 'personalized'
    pred['testDataPoints'] = len(records)
    return jsonify({'success': True, 'data': pred})


# ═══════════════════════════════════════════════════════════════
# AI ENDPOINT — Predict Consumption (ML model)
# ═══════════════════════════════════════════════════════════════
@app.route('/api/ai/predict-consumption', methods=['POST'])
@_retired_route
@rate_limit(90, 60)
def ai_predict_consumption():
    """Predict battery consumption for a planned trip using ev_soc_pipeline.
    Accepts full 19-feature input or minimal context (distance, payload, etc.).
    Falls back to heuristic when model/dependencies unavailable."""
    body = request.get_json() or {}

    # Extract convenience fields for heuristic fallback
    features_raw = body.get('features', {})
    distance = features_raw.get('distance_km', body.get('distance', body.get('distanceKm', 0)))
    soc_start = features_raw.get('soc_start', body.get('socStart', body.get('currentBattery', 80)))
    payload_kg = features_raw.get('payload_kg', body.get('payloadKg', 75))
    speed_avg = features_raw.get('speed_avg_kmh', body.get('avgSpeed', 25))

    # Validate minimum input
    if distance <= 0:
        return jsonify({
            'success': False,
            'error': 'distance (km) phải > 0',
        }), 400

    # Try ML model first
    if _consumption_model is not None and pd is not None:
        try:
            row, inferred_count = _build_consumption_features(body)
            df = pd.DataFrame([row], columns=_CONSUMPTION_FEATURES)
            pred = _consumption_model.predict(df)
            drain_pct = float(pred[0])
            # Clamp to sane range
            drain_pct = max(0.0, min(100.0, drain_pct))
            remaining = max(0.0, float(soc_start) - drain_pct)
            enough = remaining >= 5.0
            confidence = max(50.0, 95.0 - inferred_count * 3.0)

            return jsonify({
                'success': True,
                'data': {
                    'predictedConsumptionPercent': round(drain_pct, 2),
                    'estimatedBatteryDrainPercent': round(drain_pct, 2),
                    'predictedRemainingSocPercent': round(remaining, 2),
                    'isEnoughForTrip': enough,
                    'confidence': round(confidence, 1),
                    'modelSource': 'ev_soc_pipeline',
                    'inferredFeatureCount': inferred_count,
                },
            })
        except Exception as e:
            print(f'⚠ ML prediction error, falling back to heuristic: {e}')
            # Fall through to heuristic

    # Heuristic fallback
    result = _heuristic_consumption(
        float(distance), float(soc_start), float(payload_kg), float(speed_avg)
    )
    return jsonify({'success': True, 'data': result})


def _predict_remaining_range(payload: dict) -> dict:
    """Interpretable hybrid EV range estimator shared by app and admin web."""
    soc = max(0.0, min(100.0, float(payload.get('batteryPercent', payload.get('soc', 50)))))
    soh = max(50.0, min(100.0, float(payload.get('stateOfHealth', 100))))
    efficiency = max(0.1, min(5.0, float(payload.get('baseEfficiencyKmPerPercent', 1.2))))
    temperature = max(-20.0, min(60.0, float(payload.get('temperatureC', 30))))
    speed = max(5.0, min(140.0, float(payload.get('averageSpeedKmh', 35))))
    payload_kg = max(0.0, min(500.0, float(payload.get('payloadKg', 75))))
    reserve = max(0.0, min(20.0, float(payload.get('reservePercent', 5))))
    usable_soc = max(0.0, soc - reserve)
    health_factor = soh / 100.0
    temperature_factor = max(0.72, 1.0 - abs(temperature - 25.0) * 0.009)
    speed_factor = max(0.70, 1.0 - max(0.0, speed - 40.0) * 0.006)
    payload_factor = max(0.78, 1.0 - max(0.0, payload_kg - 75.0) * 0.0009)
    adjusted_efficiency = efficiency * health_factor * temperature_factor * speed_factor * payload_factor
    estimated_km = usable_soc * adjusted_efficiency
    uncertainty = max(0.08, min(0.22, 0.08 + abs(temperature - 25.0) * 0.002 + max(0.0, speed - 50.0) * 0.001))
    return {
        'estimatedRangeKm': round(estimated_km, 1),
        'rangeLowKm': round(max(0.0, estimated_km * (1.0 - uncertainty)), 1),
        'rangeHighKm': round(estimated_km * (1.0 + uncertainty), 1),
        'adjustedEfficiencyKmPerPercent': round(adjusted_efficiency, 3),
        'usableBatteryPercent': round(usable_soc, 1),
        'reservePercent': round(reserve, 1),
        'confidence': round(max(0.65, min(0.92, 0.92 - uncertainty * 0.7)), 2),
        'modelSource': 'hybrid-range-v1',
        'factors': {'health': round(health_factor, 3), 'temperature': round(temperature_factor, 3), 'speed': round(speed_factor, 3), 'payload': round(payload_factor, 3)},
    }


@app.route('/api/ai/predict-range', methods=['POST'])
@require_auth
@rate_limit(90, 60)
def ai_predict_range():
    try:
        result = _predict_remaining_range(request.get_json(silent=True) or {})
        return jsonify({'success': True, 'data': result, **result})
    except (TypeError, ValueError) as exc:
        return jsonify({'success': False, 'error': f'Dữ liệu đầu vào không hợp lệ: {exc}'}), 400


# ═══════════════════════════════════════════════════════════════
# AI ENDPOINT — Predict Charging Time
# ═══════════════════════════════════════════════════════════════
def _predict_charging_time(current_battery: float, target_battery: float,
                           battery_health: float = 100.0,
                           temperature: float = 25.0,
                           charger_type: str = 'standard',
                           battery_capacity_wh: float = 2400.0) -> dict:
    """Heuristic charging time prediction with CC-CV simulation.
    
    VinFast Feliz 2025 LFP battery characteristics:
    - Nominal: 2400 Wh (48V × 50Ah)
    - Standard charger: ~600W
    - Fast charger: ~1200W (higher amperage)
    
    CC-CV profile: constant current to ~80%, then taper to target.
    """
    if current_battery >= target_battery:
        return {
            'estimatedMinutes': 0,
            'estimatedHours': 0.0,
            'formattedTime': '0 phút',
            'chargeRatePercentPerHour': 0,
            'chargeGainPercent': 0,
            'energyNeededWh': 0,
            'chargePowerW': 0,
            'recommendations': ['Pin đã đạt mức mong muốn.'],
            'confidence': 95.0,
            'modelSource': 'heuristic-v1',
            'chargingCurve': [],
        }

    # ── Charger power (watts) ──
    charger_powers = {
        'standard': 200.0,   # 48V × ~4.2A
        'fast': 400.0,       # 2× standard
        'slow': 100.0,       # trickle / weak outlet
    }
    base_power = charger_powers.get(charger_type, 200.0)

    # ── Derating factors ──
    # SoH: degraded battery charges slower
    soh_factor = max(0.6, battery_health / 100.0)
    
    # Temperature: optimal 20-30°C, drops outside
    if temperature < 10:
        temp_factor = 0.7
    elif temperature < 20:
        temp_factor = 0.85
    elif temperature <= 35:
        temp_factor = 1.0
    else:
        temp_factor = 0.85  # heat throttle

    effective_power = base_power * soh_factor * temp_factor

    # ── Effective capacity ──
    effective_capacity_wh = battery_capacity_wh * soh_factor

    # ── CC-CV simulation: simulate per-percent charging time ──
    charge_gain = target_battery - current_battery
    energy_needed = effective_capacity_wh * (charge_gain / 100.0)
    
    charging_curve = []
    total_minutes = 0.0
    soc = current_battery

    while soc < target_battery:
        # CC phase: full power up to ~80%
        # CV phase: power tapers linearly from 80% to 100%
        if soc < 80:
            phase_power = effective_power
        else:
            # Taper: at 80% → 100% power, at 100% → 20% power
            taper = 1.0 - 0.8 * ((soc - 80.0) / 20.0)
            phase_power = effective_power * max(0.2, taper)

        # Energy for 1% of battery
        energy_per_pct = effective_capacity_wh / 100.0
        # Time for this % in hours
        time_hours = energy_per_pct / max(phase_power, 1.0)
        minutes_for_pct = time_hours * 60.0
        
        total_minutes += minutes_for_pct
        soc += 1.0

        # Record curve point every 5%
        if int(soc) % 5 == 0 or soc >= target_battery:
            charging_curve.append({
                'soc': round(min(soc, target_battery), 1),
                'minutesElapsed': round(total_minutes, 1),
                'powerW': round(phase_power, 0),
            })

    total_minutes = round(total_minutes, 1)
    hours = total_minutes / 60.0
    avg_rate = charge_gain / max(hours, 0.001)  # %/hour

    # Format time
    h = int(total_minutes // 60)
    m = int(total_minutes % 60)
    if h > 0:
        formatted = f'{h} giờ {m} phút'
    else:
        formatted = f'{m} phút'

    # Recommendations
    recs = []
    if target_battery > 90:
        recs.append('Sạc đến 80-90% sẽ nhanh hơn đáng kể do pha CV taper.')
    if temperature > 35:
        recs.append('Nhiệt độ cao — để xe nơi mát để sạc nhanh hơn.')
    elif temperature < 10:
        recs.append('Nhiệt độ thấp — thời gian sạc sẽ lâu hơn bình thường.')
    if battery_health < 80:
        recs.append('SoH thấp — cân nhắc kiểm tra pin tại trung tâm dịch vụ.')
    if charger_type == 'standard' and charge_gain > 60:
        recs.append('Sạc lượng lớn — cân nhắc dùng sạc nhanh nếu có.')
    if not recs:
        recs.append('Điều kiện sạc tốt, thời gian ước tính đáng tin cậy.')

    # Confidence: affected by how many assumptions
    confidence = 85.0
    if battery_health < 80:
        confidence -= 10
    if temperature < 10 or temperature > 40:
        confidence -= 5

    return {
        'estimatedMinutes': total_minutes,
        'estimatedHours': round(hours, 2),
        'formattedTime': formatted,
        'chargeRatePercentPerHour': round(avg_rate, 1),
        'chargeGainPercent': round(charge_gain, 1),
        'energyNeededWh': round(energy_needed, 1),
        'chargePowerW': round(effective_power, 0),
        'recommendations': recs,
        'confidence': round(confidence, 1),
        'modelSource': 'heuristic-v1',
        'chargingCurve': charging_curve,
        'factors': {
            'sohFactor': round(soh_factor, 2),
            'tempFactor': round(temp_factor, 2),
            'chargerType': charger_type,
            'effectivePowerW': round(effective_power, 0),
        },
    }


def _format_duration(seconds: float) -> str:
    """Format seconds to hours/minutes string."""
    hours = int(seconds // 3600)
    mins = int((seconds % 3600) // 60)
    if hours > 0:
        return f"{hours} giờ {mins} phút"
    return f"{mins} phút"


def _ai_predict_charging_time(current: float, target: float, ambient_temp_c: float = 25.0) -> dict:
    """Call AI Center charging_time model. Returns (result_dict, is_success)."""
    if _http is None:
        return None, False
    
    url = f'{AI_SERVER_URL}/v1/models/charging_time/predict'
    payload = {
        'start_soc': current,
        'end_soc': target,
        'ambient_temp_c': ambient_temp_c,
    }
    try:
        resp = _http.post(
            url,
            json=payload,
            headers=_ai_headers({'Content-Type': 'application/json'}),
            timeout=AI_SERVER_TIMEOUT,
        )
        if resp.status_code != 200:
            return None, False
        data = resp.json()
        if not data.get('success'):
            return None, False
        result = data.get('data', {})
        # Extract prediction in seconds (AI model returns seconds)
        predicted_sec = result.get('predictionSeconds') or result.get('prediction', 0)
        if predicted_sec <= 0:
            return None, False
        return {
            'predictedDurationSec': predicted_sec,
            'predictedDurationMin': predicted_sec / 60.0,
            'formattedDuration': _format_duration(predicted_sec),
            'modelVersion': result.get('modelVersion', 'unknown'),
            'rawPrediction': result.get('rawPrediction'),
            'processedInput': result.get('processedInput'),
            'chartData': result.get('chartData'),
            'warnings': result.get('warnings', []),
        }, True
    except Exception as e:
        print(f'[AI Charging] Error calling AI model: {e}')
        return None, False


def _heuristic_predict_charging_time(current: float, target: float, 
                                     battery_health: float = 100.0,
                                     temperature: float = 25.0,
                                     charger_type: str = 'standard',
                                     battery_capacity_wh: float = 2400.0) -> dict:
    """Fallback heuristic charging time prediction."""
    result = _predict_charging_time(current, target, battery_health, temperature, 
                                    charger_type, battery_capacity_wh)
    # Convert minutes to seconds for consistent output
    estimated_sec = result['estimatedMinutes'] * 60
    return {
        'predictedDurationSec': estimated_sec,
        'predictedDurationMin': estimated_sec / 60.0,
        'formattedDuration': result['formattedTime'],
        'chargeRatePercentPerHour': result['chargeRatePercentPerHour'],
        'chargeGainPercent': result['chargeGainPercent'],
        'energyNeededWh': result['energyNeededWh'],
        'chargePowerW': result['chargePowerW'],
        'recommendations': result['recommendations'],
        'confidence': result['confidence'],
        'chargingCurve': result['chargingCurve'],
        'factors': result['factors'],
    }


def _guardrail_check(ai_result: dict, heuristic_result: dict, 
                     current: float, target: float) -> tuple[dict, str]:
    """Check AI result against guardrails. Returns (result, source)."""
    predicted_sec = ai_result.get('predictedDurationSec', 0)
    
    # Guardrail conditions
    if math.isnan(predicted_sec) or predicted_sec <= 0:
        return heuristic_result, 'heuristic_guardrail_nan'
    if predicted_sec < 300:  # < 5 minutes
        return heuristic_result, 'heuristic_guardrail_too_short'
    if predicted_sec > 43200:  # > 12 hours
        return heuristic_result, 'heuristic_guardrail_too_long'
    
    # Compare with heuristic - if deviation too large (>50%), use heuristic
    heuristic_sec = heuristic_result['predictedDurationSec']
    if heuristic_sec > 0:
        deviation_ratio = abs(predicted_sec - heuristic_sec) / heuristic_sec
        if deviation_ratio > 0.5:  # > 50% deviation
            return heuristic_result, 'heuristic_guardrail_deviation'
    
    return ai_result, 'ai_model'


@app.route('/api/ai/predict-charging-time', methods=['POST'])
@require_auth
@rate_limit(90, 60)
def ai_predict_charging_time():
    """Predict charging time — uses AI Center model with heuristic fallback.
    
    Request: { vehicleId, currentBattery, targetBattery, ambientTempC? }
    Response: { predictedDurationSec, predictedDurationMin, formattedDuration,
                modelSource, modelVersion, isBeta, confidence, warnings, ... }
    """
    body = request.get_json() or {}
    current = float(body.get('currentBattery', 20))
    target = float(body.get('targetBattery', 80))
    ambient_temp_c = float(body.get('ambientTempC', 25.0))
    strict_ai = bool(body.get('strictAi', False))
    
    # For fallback heuristic
    health = float(body.get('batteryHealth', 100))
    charger = body.get('chargerType', 'standard')
    capacity = float(body.get('batteryCapacityWh', 2400))

    # Validation
    if current < 0 or current > 100 or target < 0 or target > 100:
        return jsonify({'success': False, 'error': 'Battery % phải từ 0 đến 100'}), 400
    if current >= target:
        return jsonify({'success': False, 'error': 'Target phải lớn hơn current battery'}), 400

    try:
        # Try AI model first
        ai_result, ai_success = _ai_predict_charging_time(current, target, ambient_temp_c)
        
        # Always compute heuristic for comparison and fallback
        heuristic_result = _heuristic_predict_charging_time(current, target, health, 
                                                              ambient_temp_c, charger, capacity)
        
        if strict_ai:
            if not ai_success or not ai_result:
                return jsonify({
                    'success': False,
                    'error': 'Model AI hiện chưa khả dụng.',
                    'debugCode': 'AI_MODEL_UNAVAILABLE'
                }), 503
            
            final_result, source = _guardrail_check(ai_result, heuristic_result, current, target)
            if source != 'ai_model':
                return jsonify({
                    'success': False,
                    'error': 'Kết quả AI chưa đủ tin cậy.',
                    'debugCode': 'AI_PREDICTION_REJECTED',
                    'debugDetail': source
                }), 422
            
            warnings = list(ai_result.get('warnings', []))
        else:
            if ai_success:
                # Apply guardrails
                final_result, source = _guardrail_check(ai_result, heuristic_result, current, target)
                warnings = list(ai_result.get('warnings', []))
                if source != 'ai_model':
                    warnings.append(f'AI output bị chặn bởi guardrail, dùng {source}')
            else:
                # AI failed, use heuristic
                final_result = heuristic_result
                source = 'heuristic_fallback'
                warnings = ['AI model không khả dụng, dùng heuristic']
        
        # Build standardized response
        response_data = {
            'predictedDurationSec': round(final_result['predictedDurationSec'], 1),
            'predictedDurationMin': round(final_result['predictedDurationMin'], 1),
            'formattedDuration': final_result['formattedDuration'],
            'modelSource': source,
            'modelVersion': final_result.get('modelVersion', 'heuristic-v1'),
            'isBeta': True,
            'confidence': final_result.get('confidence', 70.0),
            'warnings': warnings,
            'analyzedAt': _utcnow(),
            # Backward compat fields
            'estimatedMinutes': round(final_result['predictedDurationMin'], 1),
            'formattedTime': final_result['formattedDuration'],
        }
        
        # Include heuristic details if using fallback
        if source != 'ai_model':
            response_data['heuristicDetails'] = {
                'chargeRatePercentPerHour': heuristic_result['chargeRatePercentPerHour'],
                'chargeGainPercent': heuristic_result['chargeGainPercent'],
                'energyNeededWh': heuristic_result['energyNeededWh'],
                'chargePowerW': heuristic_result['chargePowerW'],
                'recommendations': heuristic_result['recommendations'],
            }
        
        return jsonify({'success': True, 'data': response_data})
    except Exception as e:
        return _internal_error(e)


# Backward-compat: redirect old AI endpoints (ai_api.py used /api/ prefix)
@app.route('/api/predict-degradation', methods=['POST'])
def compat_predict():
    return ai_predict()


@app.route('/api/predict-consumption', methods=['POST'])
def compat_predict_consumption():
    return ai_predict_consumption()


@app.route('/api/analyze-patterns', methods=['POST'])
def compat_analyze():
    return ai_analyze()


@app.route('/api/train-vehicle-profile', methods=['POST'])
def compat_train():
    return ai_train()


@app.route('/api/profile-status/<vehicle_id>', methods=['GET'])
def compat_profile_status(vehicle_id):
    return ai_profile_status(vehicle_id)


# ═══════════════════════════════════════════════════════════════
# AI VEHICLE INSIGHTS — Web-managed cache for app
# ═══════════════════════════════════════════════════════════════
def _build_vehicle_insight(vehicle_id: str) -> dict:
    """Build composite AiVehicleInsights document from profile + charge/trip data."""
    profile = _get_profile(vehicle_id)
    if not profile or not profile.get('trainedAt'):
        return None

    # Fetch charge logs for degradation prediction
    charge_logs = []
    owner_uid = None
    if _fs():
        docs = list(
            _fs().collection('ChargeLogs')
            .where('vehicleId', '==', vehicle_id)
            .where('isDeleted', '==', False)
            .stream()
        )
        for d in docs:
            rec = d.to_dict()
            charge_logs.append(rec)
            if not owner_uid:
                owner_uid = rec.get('ownerUid')

    if not owner_uid and _fs():
        vdoc = _fs().collection('Vehicles').document(vehicle_id).get()
        if vdoc.exists:
            owner_uid = vdoc.to_dict().get('ownerUid')

    # Run models
    pred = degradation_model.predict_degradation(charge_logs) if len(charge_logs) >= 3 else {}
    patt = pattern_analyzer.analyze(charge_logs) if len(charge_logs) >= 3 else {}

    adj = profile.get('healthAdjustment', 0)
    raw_score = pred.get('healthScore', 100.0)
    health = round(max(0, min(100, raw_score + adj)), 1)

    if health >= 80:
        status = 'Tốt'
    elif health >= 60:
        status = 'Khá'
    elif health >= 40:
        status = 'Trung bình'
    else:
        status = 'Cần thay pin'

    insight = {
        'vehicleId': vehicle_id,
        'ownerUid': owner_uid or '',
        'hasTrained': True,
        'trainedAt': profile.get('trainedAt'),
        'profileVersion': profile.get('version', '2.0'),
        'dataPoints': profile.get('dataPoints', 0),
        'healthAdjustment': adj,
        'healthScore': health,
        'healthStatus': status,
        'estimatedLifeMonths': pred.get('estimatedLifeMonths'),
        'confidence': round(pred.get('confidence', 0), 1),
        'peakChargingHour': patt.get('peakChargingHour'),
        'peakChargingDay': patt.get('peakChargingDay'),
        'chargeFrequencyPerWeek': patt.get('chargeFrequencyPerWeek'),
        'avgSessionDuration': patt.get('avgSessionDuration'),
        'recommendations': pred.get('recommendations', []),
        'equivalentCycles': pred.get('equivalentCycles'),
        'remainingCycles': pred.get('remainingCycles'),
        'avgDoD': pred.get('avgDoD'),
        'avgChargeRate': pred.get('avgChargeRate'),
        'patterns': patt.get('patterns', []),
        'lastInferenceAt': _utcnow(),
        'lastInferenceStatus': 'ok',
        'lastInferenceError': None,
        'updatedAt': _utcnow(),
        'schemaVersion': 'insight-v1',
    }
    return insight


def _write_vehicle_insight(vehicle_id: str, insight: dict):
    """Write AiVehicleInsights doc to Firestore."""
    if not _fs():
        return False
    try:
        _fs().collection('AiVehicleInsights').document(vehicle_id).set(insight, merge=True)
        return True
    except Exception as e:
        print(f'\u26a0 Failed to write insight for {vehicle_id}: {e}')
        return False


def _refresh_vehicle_insight(vehicle_id: str) -> tuple:
    """Build + write insight. Returns (success: bool, error: str|None)."""
    try:
        insight = _build_vehicle_insight(vehicle_id)
        if not insight:
            return False, 'No trained profile found'
        ok = _write_vehicle_insight(vehicle_id, insight)
        return ok, None if ok else 'Firestore write failed'
    except Exception as e:
        # Write error status
        if _fs():
            try:
                _fs().collection('AiVehicleInsights').document(vehicle_id).set({
                    'vehicleId': vehicle_id,
                    'lastInferenceAt': _utcnow(),
                    'lastInferenceStatus': 'error',
                    'lastInferenceError': str(e),
                    'updatedAt': _utcnow(),
                }, merge=True)
            except Exception:
                pass
        return False, str(e)


@app.route('/api/admin/ai/refresh-insights', methods=['POST'])
@require_admin
def ai_refresh_insights():
    """Manually refresh AiVehicleInsights for a specific vehicle."""
    data = request.get_json() or {}
    vehicle_id = data.get('vehicleId', '')
    if not vehicle_id:
        return jsonify({'success': False, 'error': 'vehicleId là bắt buộc'}), 400

    ok, err = _refresh_vehicle_insight(vehicle_id)
    if ok:
        _audit('ai_refresh_insights', 'AiVehicleInsights', vehicle_id,
               request._uid, request._email)
        return jsonify({'success': True, 'message': f'Insight refreshed cho {vehicle_id}'})
    return jsonify({'success': False, 'error': err or 'Refresh failed'}), 400


@app.route('/api/admin/ai/status', methods=['GET'])
@require_admin
def ai_center_status():
    """KPI vận hành cơ bản cho AI Center."""
    profile_count = 0
    insight_count = 0
    last_refresh = None

    if _fs():
        try:
            profile_count = len(list(_fs().collection('AiVehicleProfiles').limit(100).stream()))
        except Exception:
            pass
        try:
            insight_docs = list(
                _fs().collection('AiVehicleInsights')
                .order_by('updatedAt', direction='DESCENDING')
                .limit(1)
                .stream()
            )
            insight_count = len(list(_fs().collection('AiVehicleInsights').limit(100).stream()))
            if insight_docs:
                last_doc = insight_docs[0].to_dict()
                last_refresh = last_doc.get('updatedAt')
        except Exception:
            pass

    return jsonify({
        'success': True,
        'data': {
            'consumptionModel': {
                'status': _consumption_model_status,
                'available': _consumption_model is not None,
                'error': _consumption_model_error,
            },
            'firebase': {
                'connected': _firebase_available,
            },
            'profileCount': profile_count,
            'insightCount': insight_count,
            'lastRefresh': last_refresh,
        },
    })


# ═══════════════════════════════════════════════════════════════
# LEGACY MIGRATION
# ═══════════════════════════════════════════════════════════════
@app.route('/api/admin/migrate-legacy', methods=['POST'])
@_retired_route
@require_admin
def migrate_legacy():
    """Đánh dấu bản ghi cũ không có ownerUid là legacy."""
    if not _fs():
        return jsonify({'success': False, 'error': 'Firestore unavailable'}), 503

    count = 0
    for col in ENTITIES.values():
        docs = _fs().collection(col).stream()
        batch = _fs().batch()
        batch_count = 0
        for doc in docs:
            d = doc.to_dict()
            if not d.get('ownerUid'):
                batch.update(doc.reference, {
                    'source': 'legacy', 'isLegacy': True,
                    'isDeleted': False, 'updatedAt': _utcnow(),
                })
                count += 1
                batch_count += 1
                if batch_count >= 400:
                    batch.commit()
                    batch = _fs().batch()
                    batch_count = 0
        if batch_count > 0:
            batch.commit()

    _audit('migrate_legacy', 'ALL', '', request._uid, request._email,
           {'documentsTagged': count})
    return jsonify({'success': True, 'message': f'Đã tag {count} bản ghi legacy'})


# ═══════════════════════════════════════════════════════════════
# GLOBAL ERROR HANDLERS
# ═══════════════════════════════════════════════════════════════
@app.errorhandler(HTTPException)
def handle_http_exception(err: HTTPException):
    if request.path.startswith('/api/'):
        request_id = _request_id()
        retryable = err.code >= 500 or err.code == 429
        return jsonify({
            'success': False,
            'error': err.description or 'HTTP error',
            'userMessage': err.description or 'HTTP error',
            'code': err.code,
            'retryable': retryable,
            'requestId': request_id,
        }), err.code
    return err


@app.errorhandler(Exception)
def handle_unexpected_exception(err: Exception):
    request_id = _request_id()
    print(f'❌ API error [{request_id}] {request.method} {request.path}: {err}')
    if request.path.startswith('/api/'):
        debug_mode = os.environ.get('FLASK_DEBUG', '0').lower() in ('1', 'true', 'yes')
        return jsonify({
            'success': False,
            'error': str(err) if debug_mode else 'Lỗi hệ thống, vui lòng thử lại',
            'userMessage': str(err) if debug_mode else 'Lỗi hệ thống, vui lòng thử lại',
            'code': 'internalError',
            'retryable': True,
            'requestId': request_id,
        }), 500
    raise err


# ═══════════════════════════════════════════════════════════════
# SOC PREDICTION ENDPOINTS — proxy to FastAPI AI server
# ═══════════════════════════════════════════════════════════════
try:
    import requests as _http
except Exception:
    _http = None

AI_SERVER_URL = os.environ.get('AI_SERVER_URL', 'http://127.0.0.1:8001').rstrip('/')
AI_SERVER_TOKEN = os.environ.get('AI_SERVER_INTERNAL_TOKEN', '').strip()
if _IS_PRODUCTION and not AI_SERVER_TOKEN:
    raise RuntimeError('AI_SERVER_INTERNAL_TOKEN phải được cấu hình trong môi trường production')
AI_SERVER_TIMEOUT = float(os.environ.get('AI_SERVER_TIMEOUT', '15'))
AI_MODELS_BASE_DIR = os.environ.get(
    'AI_SERVER_MODELS_DIR',
    os.path.join(os.path.dirname(os.path.abspath(__file__)), 'models'),
)
APP_COMPATIBLE_MODEL_EXTS = {'.tflite', '.lite'}


def _ai_headers(extra=None):
    h = {'X-Internal-Token': AI_SERVER_TOKEN}
    if extra:
        h.update(extra)
    return h


def _ai_proxy_json(method, path, *, json_body=None, params=None):
    """Forward JSON request to FastAPI; surface upstream status/body."""
    if _http is None:
        return jsonify({'success': False, 'error': 'requests library not installed'}), 500
    url = f'{AI_SERVER_URL}{path}'
    try:
        resp = _http.request(
            method, url,
            json=json_body, params=params,
            headers=_ai_headers({'Content-Type': 'application/json'}) if json_body is not None else _ai_headers(),
            timeout=AI_SERVER_TIMEOUT,
        )
    except Exception as e:
        return jsonify({'success': False, 'code': 'aiUnavailable', 'userMessage': 'Trợ lý chưa sẵn sàng. Hãy thử lại.'}), 502
    try:
        data = resp.json()
    except Exception:
        return jsonify({'success': False, 'error': f'invalid AI server response (HTTP {resp.status_code})'}), 502
    return jsonify(data), resp.status_code


def _ai_request_json(method, path, *, json_body=None, params=None):
    """Internal helper for server-side composition with the FastAPI AI service."""
    if _http is None:
        raise RuntimeError('requests library not installed')

    url = f'{AI_SERVER_URL}{path}'
    resp = _http.request(
        method,
        url,
        json=json_body,
        params=params,
        headers=_ai_headers({'Content-Type': 'application/json'}) if json_body is not None else _ai_headers(),
        timeout=AI_SERVER_TIMEOUT,
    )
    try:
        data = resp.json()
    except Exception as exc:
        raise RuntimeError(f'invalid AI server response (HTTP {resp.status_code})') from exc
    return data, resp.status_code


def _model_store_for(type_key: str):
    if ModelStore is None:
        return None
    return ModelStore(os.path.join(AI_MODELS_BASE_DIR, type_key))


def _active_model_artifact(type_key: str):
    store = _model_store_for(type_key)
    if store is None:
        return None

    active_version = store.active_version()
    if not active_version:
        return None

    for version_meta in store.list_versions():
        if version_meta.get('version') == active_version:
            return version_meta
    return None


def _normalize_json_value(value):
    if isinstance(value, dict):
        return {k: _normalize_json_value(v) for k, v in value.items()}
    if isinstance(value, (list, tuple, set)):
        return [_normalize_json_value(v) for v in value]
    if isinstance(value, bytes):
        return value.hex()
    if hasattr(value, 'latitude') and hasattr(value, 'longitude'):
        return {
            'latitude': float(value.latitude),
            'longitude': float(value.longitude),
        }
    if hasattr(value, 'path') and not isinstance(value, str):
        return str(value.path)
    if hasattr(value, 'isoformat') and not isinstance(value, str):
        return value.isoformat()
    return value


def _doc_to_json(doc, id_field: str):
    data = _normalize_json_value(doc.to_dict() or {})
    data[id_field] = doc.id
    return data


def _sync_upsert_doc(collection_name: str, doc_id: str, payload: dict, owner_uid: str,
                     *, id_field: str | None = None):
    data = dict(payload or {})
    if id_field and doc_id:
        data[id_field] = doc_id
    data['ownerUid'] = owner_uid
    data.setdefault('source', 'flutter_app')
    data = _ensure_schema(data, collection_name)
    _fs().collection(collection_name).document(doc_id).set(data, merge=True)
    return doc_id


# ═══════════════════════════════════════════════════════════════
# AI DEPLOYMENT LIFECYCLE (per PLAN1)
# ═══════════════════════════════════════════════════════════════

# In-memory deployment status (backed by Firestore when available)
# Structure: {type_key: {'deploymentStatus': 'planned'|'not_deployed'|'deployed', ...}}
_ai_deployment_cache: dict = {}


def _get_model_deployment_status(type_key: str) -> dict:
    """Lấy deployment status từ cache hoặc Firestore."""
    if type_key in _ai_deployment_cache:
        return _ai_deployment_cache[type_key]
    
    # Default status based on registry status
    if ai_list_types:
        types = {t['key']: t for t in ai_list_types()}
        if type_key in types:
            registry_status = types[type_key].get('status', 'planned')
            # Map registry status to deployment status
            if registry_status == 'ready':
                default_status = 'planned'
            elif registry_status == 'in_progress':
                default_status = 'planned'
            else:
                default_status = 'planned'
        else:
            default_status = 'planned'
    else:
        default_status = 'planned'
    
    default = {
        'deploymentStatus': default_status,  # planned | not_deployed | deployed
        'deploymentVersion': None,
        'deployedAt': None,
        'deployedBy': None,
        'runtimeHealth': 'inactive',  # loaded | inactive | error
        'latestUploadedVersion': None,
    }
    
    # Try to load from Firestore if available
    if _firestore_db:
        try:
            doc = _firestore_db.collection('AiModelDeployments').document(type_key).get()
            if doc.exists:
                data = doc.to_dict()
                default.update({
                    'deploymentStatus': data.get('deploymentStatus', default_status),
                    'deploymentVersion': data.get('deploymentVersion'),
                    'deployedAt': data.get('deployedAt'),
                    'deployedBy': data.get('deployedBy'),
                    'runtimeHealth': data.get('runtimeHealth', 'inactive'),
                })
        except Exception as e:
            print(f'⚠️ Failed to load deployment status for {type_key}: {e}')
    
    _ai_deployment_cache[type_key] = default
    return default


def _save_model_deployment_status(type_key: str, status: dict):
    """Lưu deployment status vào cache và Firestore."""
    _ai_deployment_cache[type_key] = status
    if _firestore_db:
        try:
            _firestore_db.collection('AiModelDeployments').document(type_key).set({
                'deploymentStatus': status.get('deploymentStatus'),
                'deploymentVersion': status.get('deploymentVersion'),
                'deployedAt': status.get('deployedAt'),
                'deployedBy': status.get('deployedBy'),
                'runtimeHealth': status.get('runtimeHealth'),
                'updatedAt': datetime.now(timezone.utc),
            }, merge=True)
        except Exception as e:
            print(f'⚠️ Failed to save deployment status for {type_key}: {e}')


def _update_runtime_health(type_key: str):
    """Cập nhật runtime health từ AI server status."""
    status = _get_model_deployment_status(type_key)
    
    # Check AI server runtime status
    try:
        data, code = _ai_request_json('GET', f'/v1/models/{type_key}/status')
        if code == 200 and isinstance(data, dict):
            ai_status = data.get('status') or data.get('runtimeStatus')
            active_version = data.get('activeVersion') or data.get('active_version')
            
            if ai_status == 'loaded' and active_version:
                status['runtimeHealth'] = 'loaded'
            elif ai_status == 'error':
                status['runtimeHealth'] = 'error'
            else:
                status['runtimeHealth'] = 'inactive'
                
            # Sync deployment version if loaded
            if active_version and status['deploymentVersion'] == active_version:
                pass  # In sync
            elif active_version and status['deploymentVersion'] != active_version:
                # Runtime has different version than deployment record
                status['runtimeHealth'] = 'error'
        else:
            status['runtimeHealth'] = 'inactive'
    except Exception:
        status['runtimeHealth'] = 'inactive'
    
    _save_model_deployment_status(type_key, status)


# ── Admin Model Deployment APIs ──────────────────────────────────

_ADMIN_MODEL_ENGLISH_COPY = {
    'soc': {
        'label': 'Battery consumption prediction', 'shortName': 'SOC Consumption',
        'description': 'Predict the SOC consumed by a trip.',
        'useCase': 'Estimate battery use from distance, speed, acceleration, payload, weather and elevation.',
        'outputDescription': 'Expected SOC consumed during the trip.',
        'outputMeaning': 'Predicted SOC reduction in percentage points.',
    },
    'dte': {
        'label': 'Dynamic remaining range', 'shortName': 'Dynamic DTE',
        'description': 'Estimate remaining range from battery condition and operating context.',
        'useCase': 'Correct the base range estimate using SOC, SoH, temperature, speed and payload.',
        'outputDescription': 'Expected remaining driving range.',
        'outputMeaning': 'Distance the vehicle can travel under the current conditions.',
    },
    'eco_driving': {
        'label': 'Driving behavior score', 'shortName': 'Eco-driving score',
        'description': 'Score a trip from acceleration, braking and speed behavior.',
        'useCase': 'Classify driving style as efficient, normal or aggressive and support coaching.',
        'outputDescription': 'A 1-100 score with an efficient, normal or aggressive label.',
        'outputMeaning': 'Energy-efficient driving score from 0 to 100.', 'outputUnit': 'points',
    },
    'eco_routing': {
        'label': 'Energy-efficient route recommendation', 'shortName': 'Eco-routing',
        'description': 'Compare candidate routes and identify the most energy-efficient option.',
        'useCase': 'Rank routes using distance, traffic, elevation, battery level and temperature.',
        'outputDescription': 'Predicted SOC use by route with a recommended option.',
        'outputMeaning': 'Expected battery consumption for each route.',
    },
    'charging_time': {
        'label': 'Smart Charge', 'shortName': 'Smart Charge',
        'description': 'Predict charging time and support automatic Shelly cut-off.',
        'useCase': 'Estimate time to the target SOC using charging rate, temperature and battery condition.',
        'outputDescription': 'Expected time required to reach the target SOC.',
        'outputMeaning': 'Required charging time in seconds; clients format it as hours and minutes.',
        'outputUnit': 'seconds',
    },
    'charging_recommender': {
        'label': 'Smart charging recommendation', 'shortName': 'Charging recommendation',
        'description': 'Learn weekly mobility patterns and recommend when to charge.',
        'useCase': 'Use battery level and recent trip and charging behavior to suggest the next charge.',
        'outputDescription': 'Probability of needing a charge within 24 hours and a suggested time.',
        'outputMeaning': 'Probability that the vehicle should be connected within the next 24 hours.',
    },
    'trip_labeling': {
        'label': 'Automatic trip purpose', 'shortName': 'Trip labeling',
        'description': 'Classify trip purpose from location, time and route frequency.',
        'useCase': 'Label recurring journeys without requiring manual input from the user.',
        'outputDescription': 'Trip category and prediction confidence.',
        'outputMeaning': 'Trip purpose inferred by the model.', 'outputUnit': 'class',
    },
    'soh_degradation': {
        'label': 'Battery health degradation forecast', 'shortName': 'SoH degradation',
        'description': 'Forecast LFP battery aging and time to 80% SoH.',
        'useCase': 'Estimate degradation from charge cycles, depth of discharge, temperature and driving behavior.',
        'outputDescription': 'Months until SoH reaches 80%, with a monthly forecast curve.',
        'outputMeaning': 'Estimated time remaining before the battery health threshold.',
        'outputUnit': 'months',
    },
    'anomaly_detection': {
        'label': 'Battery anomaly detection', 'shortName': 'Anomaly detection',
        'description': 'Detect unusual SOC loss by comparing measured and predicted consumption.',
        'useCase': 'Identify repeated deviations that may indicate tire pressure, battery-cell or sensor issues.',
        'outputDescription': 'Anomaly score, likely cause and 30-day trend.',
        'outputMeaning': 'Severity score from 0 for normal to 1 for critical.',
    },
}


_ADMIN_FIELD_ENGLISH_COPY = {
    'distance_km': ('Distance', 'Trip distance', 'km'),
    'duration_min': ('Duration', 'Expected trip duration', 'min'),
    'avg_speed_kmh': ('Average speed', 'Average trip speed', 'km/h'),
    'max_speed_kmh': ('Maximum speed', 'Highest trip speed', 'km/h'),
    'avg_acceleration': ('Average acceleration', 'Average trip acceleration', 'm/s²'),
    'max_acceleration': ('Maximum acceleration', 'Highest positive acceleration', 'm/s²'),
    'min_acceleration': ('Braking acceleration', 'Highest deceleration', 'm/s²'),
    'payload_kg': ('Payload', 'Passengers and cargo mass', 'kg'),
    'ambient_temp_c': ('Ambient temperature', 'Surrounding air temperature', '°C'),
    'weather_encoded': ('Weather', '0: dry, 1: light rain, 2: heavy rain', 'code'),
    'elevation_change_m': ('Elevation change', 'Net elevation change along the trip', 'm'),
    'batteryPercent': ('Current battery', 'Current battery state of charge', '%'),
    'stateOfHealth': ('Battery health', 'Current battery state of health', '%'),
    'temperatureC': ('Temperature', 'Operating temperature', '°C'),
    'averageSpeedKmh': ('Average speed', 'Expected average speed', 'km/h'),
    'payloadKg': ('Payload', 'Passengers and cargo mass', 'kg'),
    'baseEfficiencyKmPerPercent': ('Base efficiency', 'Baseline distance per SOC percentage point', 'km/%'),
    'hardAccelCount': ('Hard accelerations', 'Number of abrupt acceleration events', 'events'),
    'hardBrakeCount': ('Hard braking events', 'Number of abrupt braking events', 'events'),
    'avgSpeed': ('Average speed', 'Average trip speed', 'km/h'),
    'maxSpeed': ('Maximum speed', 'Highest trip speed', 'km/h'),
    'accelerationStd': ('Acceleration variation', 'Variation in pedal input', 'm/s²'),
    'tripDurationMin': ('Trip duration', 'Total driving time', 'min'),
    'idleTimeMin': ('Idle time', 'Time stopped during the trip', 'min'),
    'currentBattery': ('Current battery', 'Current battery state of charge', '%'),
    'temperature': ('Temperature', 'Ambient operating temperature', '°C'),
    'start_soc': ('Starting SOC', 'Battery level at the start of charging', '%'),
    'end_soc': ('Target SOC', 'Desired battery level', '%'),
    'dayOfWeek': ('Day of week', '1: Monday through 7: Sunday', 'day'),
    'avgDailyKm_lastWeek': ('Last-week daily distance', 'Average daily distance last week', 'km'),
    'avgDailyKm_sameDow': ('Same-day average distance', 'Average distance on this weekday', 'km'),
    'lastChargeHoursAgo': ('Last charge', 'Hours since the previous charge', 'hours'),
    'nightChargeRatio': ('Night charging ratio', 'Share of sessions performed overnight', 'ratio'),
    'weekendTrips': ('Weekend trips', 'Expected number of weekend trips', 'trips'),
    'startLat': ('Start latitude', 'Latitude of the trip origin', '°'),
    'startLng': ('Start longitude', 'Longitude of the trip origin', '°'),
    'endLat': ('End latitude', 'Latitude of the trip destination', '°'),
    'endLng': ('End longitude', 'Longitude of the trip destination', '°'),
    'startHour': ('Start hour', 'Departure hour from 0 to 23', 'hour'),
    'durationMin': ('Travel time', 'Trip duration', 'min'),
    'distanceKm': ('Distance', 'Trip distance', 'km'),
    'frequencyLastMonth': ('Monthly frequency', 'Similar trips during the previous month', 'trips'),
    'currentSoH': ('Current battery health', 'Current state of health', '%'),
    'cycleCount': ('Charge cycles', 'Accumulated charge-discharge cycles', 'cycles'),
    'avgDoD': ('Average depth of discharge', 'Average battery depth of discharge', 'DoD'),
    'fastChargeRatio': ('Fast charging ratio', 'Share of high-power charging sessions', 'ratio'),
    'avgTempCharging': ('Average charging temperature', 'Average temperature while charging', '°C'),
    'monthsInUse': ('Months in service', 'Vehicle age in months', 'months'),
    'aggressiveDrivingRatio': ('Aggressive driving ratio', 'Share of aggressive driving events', 'ratio'),
    'predictedSoCDrop': ('Predicted SOC drop', 'Model-estimated battery consumption', '%'),
    'actualSoCDrop': ('Measured SOC drop', 'Observed battery consumption', '%'),
    'tripDistanceKm': ('Trip distance', 'Length of the trip', 'km'),
    'consecutiveAnomalies': ('Consecutive anomalies', 'Recent trips with a large deviation', 'trips'),
}


def _english_admin_model_meta(meta: dict) -> dict:
    translated = dict(meta)
    translated.update(_ADMIN_MODEL_ENGLISH_COPY.get(meta.get('key'), {}))
    translated['inputSchema'] = {}
    for field, definition in (meta.get('inputSchema') or {}).items():
        translated_definition = dict(definition or {})
        copy = _ADMIN_FIELD_ENGLISH_COPY.get(field)
        if copy:
            label, description, unit = copy
            translated_definition.update({'label': label, 'desc': description, 'unit': unit})
        translated['inputSchema'][field] = translated_definition
    return translated


@app.route('/api/admin/ai/types', methods=['GET'])
@require_admin
def admin_ai_types():
    """List registered model types with deployment + runtime status."""
    if ai_list_types is None:
        return jsonify({'success': False, 'error': 'AI registry unavailable'}), 503
    
    types_meta = ai_list_types()
    result = []
    
    for meta in types_meta:
        key = meta['key']
        # Get deployment status
        deploy = _get_model_deployment_status(key)
        
        # Get AI server status
        try:
            data, code = _ai_request_json('GET', f'/v1/models/{key}/status')
            ai_status = data if (code == 200 and isinstance(data, dict)) else {}
        except Exception:
            ai_status = {}
        
        # Update runtime health
        runtime_health = ai_status.get('status') or ai_status.get('runtimeStatus') or deploy.get('runtimeHealth', 'inactive')
        deploy['runtimeHealth'] = runtime_health
        
        # Get latest uploaded version + active version from store
        store_active_version = None
        store = _model_store_for(key)
        if store:
            store_active_version = store.active_version()
            versions = store.list_versions()
            if versions:
                latest = max(versions, key=lambda v: v.get('uploadedAt', '') or '')
                deploy['latestUploadedVersion'] = latest.get('version')
        
        # Get store info for versions count
        versions_count = len(versions) if store and versions else 0
        runtime_active_version = ai_status.get('activeVersion') or ai_status.get('active_version')

        # Reconcile older activation paths: some code paths only update the
        # model-store active pointer, while the dashboard card reads deployment
        # status. If a store active version exists, the model is deployed.
        if store_active_version and deploy.get('deploymentStatus') != 'deployed':
            deploy.update({
                'deploymentStatus': 'deployed',
                'deploymentVersion': store_active_version,
                'runtimeHealth': runtime_health or deploy.get('runtimeHealth', 'inactive'),
            })
            _save_model_deployment_status(key, deploy)
        elif (
            deploy.get('deploymentStatus') == 'deployed'
            and not deploy.get('deploymentVersion')
            and store_active_version
        ):
            deploy['deploymentVersion'] = store_active_version
            _save_model_deployment_status(key, deploy)

        effective_active_version = (
            runtime_active_version
            or store_active_version
            or (
                deploy.get('deploymentVersion')
                if deploy.get('deploymentStatus') == 'deployed'
                else None
            )
        )
        
        # Build runtime status object (frontend expects object not string)
        runtime_status_obj = {
            'isLoaded': ai_status.get('isLoaded') or ai_status.get('is_loaded') or False,
            'isPredictable': ai_status.get('isPredictable') or ai_status.get('is_predictable') or False,
            'predictorKind': ai_status.get('predictorKind') or ai_status.get('predictor_kind'),
            'featureCount': ai_status.get('featureCount') or ai_status.get('feature_count'),
            'activeVersion': effective_active_version,
            'versionsCount': versions_count,
            'lastError': ai_status.get('lastError') or ai_status.get('last_error'),
            'validationError': ai_status.get('validationError') or ai_status.get('validation_error'),
            'deploymentStatus': deploy['deploymentStatus'],
            'deploymentVersion': deploy['deploymentVersion'],
            'runtimeHealth': deploy['runtimeHealth'],
            'lastLoadAt': ai_status.get('lastLoadAt') or ai_status.get('last_load_at') or deploy.get('deployedAt'),
        }
        
        # Build response
        result.append({
            **_english_admin_model_meta(meta),
            'deploymentStatus': deploy['deploymentStatus'],
            'deploymentVersion': deploy['deploymentVersion'],
            'deployedAt': deploy['deployedAt'],
            'deployedBy': deploy['deployedBy'],
            'runtimeHealth': deploy['runtimeHealth'],
            'latestUploadedVersion': deploy.get('latestUploadedVersion'),
            'activeVersion': effective_active_version,
            'runtimeStatus': runtime_status_obj,
        })
    
    # Get groups (hardcoded temporarily to ensure frontend works)
    groups = [
        {"key": "survival", "label": "Tính năng Sinh tồn", "subtitle": "Giải quyết nỗi lo hết pin", "phase": "v1.0", "order": 1},
        {"key": "assistant", "label": "Trợ lý Thông minh", "subtitle": "Can thiệp thói quen người dùng", "phase": "v2.0", "order": 2},
        {"key": "health", "label": "Sức khỏe Xe", "subtitle": "Bảo dưỡng dự đoán", "phase": "v3.0", "order": 3},
    ]
    
    groups = [
        {'key': 'survival', 'label': 'Core range and energy', 'subtitle': 'Reduce uncertainty around range and consumption', 'phase': 'v1.0', 'order': 1},
        {'key': 'assistant', 'label': 'Smart assistant', 'subtitle': 'Support daily charging and trip decisions', 'phase': 'v2.0', 'order': 2},
        {'key': 'health', 'label': 'Vehicle health', 'subtitle': 'Predict battery health and maintenance needs', 'phase': 'v3.0', 'order': 3},
    ]
    return jsonify({'success': True, 'data': {'types': result, 'groups': groups}})


@app.route('/api/admin/ai/models/<type_key>/test-version', methods=['POST'])
@require_admin
def admin_test_version(type_key):
    """Test nhanh một version chưa deploy (load tạm, chạy predict, không activate)."""
    body = request.get_json() or {}
    version = body.get('version', '').strip()
    test_input = body.get('testInput')
    
    if not version:
        return jsonify({'success': False, 'error': 'version is required'}), 400
    
    try:
        data, code = _ai_request_json(
            'POST',
            f'/v1/models/{type_key}/test-version',
            json_body={'version': version, 'testInput': test_input},
        )
        return jsonify(data), code
    except Exception as e:
        return jsonify({'success': False, 'error': f'AI server error: {e}'}), 502


@app.route('/api/admin/ai/models/<type_key>/deploy', methods=['POST'])
@require_admin
@rate_limit(12, 600)
def admin_deploy_model(type_key):
    """Deploy một version — đổi deploymentStatus sang 'deployed'."""
    body = request.get_json(silent=True)
    if not isinstance(body, dict) or not isinstance(body.get('version'), str):
        return jsonify({'success': False, 'error': 'version is required'}), 400
    version = body['version'].strip()
    
    if not version:
        return jsonify({'success': False, 'error': 'version is required'}), 400
    
    # Deploy to AI server — activate specific version
    try:
        # The AI worker is the sole writer of active pointers. Flask must not
        # change the shared manifest before runtime validation succeeds.
        data, code = _ai_request_json('POST', f'/v1/models/{type_key}/deploy', json_body={'version': version})
        if code != 200:
            return jsonify({'success': False, 'error': 'Chưa triển khai được model. Phiên bản đang chạy được giữ nguyên nếu chưa có xác nhận.'}), code
        confirmed = data.get('data', {}) if isinstance(data, dict) else {}
        if data.get('success') is not True or confirmed.get('activeVersion') != version:
            return jsonify({'success': False, 'error': 'Chưa xác nhận được version đang chạy. Hãy làm mới trạng thái.'}), 502
    except Exception as e:
        return jsonify({'success': False, 'error': f'AI server error: {e}'}), 502
    
    # Update deployment status
    status = _get_model_deployment_status(type_key)
    status.update({
        'deploymentStatus': 'deployed',
        'deploymentVersion': version,
        'deployedAt': datetime.now(timezone.utc).isoformat(),
        'deployedBy': getattr(request, '_email', 'unknown'),
        'runtimeHealth': 'loaded',
    })
    _save_model_deployment_status(type_key, status)
    
    # Audit log
    if _firestore_db:
        try:
            _firestore_db.collection('AuditLogs').add({
                'action': 'ai.model.deploy',
                'type': type_key,
                'version': version,
                'actor': getattr(request, '_email', 'unknown'),
                'timestamp': datetime.now(timezone.utc),
            })
        except Exception as e:
            print(f'⚠️ Failed to audit deploy: {e}')
    
    return jsonify({
        'success': True,
        'data': {
            'typeKey': type_key,
            'deploymentStatus': 'deployed',
            'deploymentVersion': version,
            'runtimeHealth': 'loaded',
        }
    })


@app.route('/api/admin/ai/models/<type_key>/reset', methods=['POST'])
@require_admin
@rate_limit(6, 3600)
def admin_reset_model(type_key):
    """Clear all versions for a model type (safety reset).
    
    PLAN1: Allows admin to clear old broken versions before re-uploading.
    """
    response, code = _ai_proxy_json('POST', f'/v1/models/{type_key}/reset')
    if code != 200:
        return response, code

    status = _get_model_deployment_status(type_key)
    status.update({
        'deploymentStatus': 'not_deployed',
        'deploymentVersion': None,
        'deployedAt': None,
        'deployedBy': None,
        'runtimeHealth': 'inactive',
        'latestUploadedVersion': None,
    })
    _save_model_deployment_status(type_key, status)
    return response, code


@app.route('/api/admin/ai/models/<type_key>/undeploy', methods=['POST'])
@require_admin
def admin_undeploy_model(type_key):
    """Undeploy — đổi deploymentStatus sang 'not_deployed', deactivate model."""
    # Deactivate on AI server
    try:
        data, code = _ai_request_json('POST', f'/v1/models/{type_key}/deactivate')
        # 200 or 404 (already inactive) are both OK
        if code not in (200, 404):
            return jsonify({'success': False, 'error': data.get('error', 'Undeploy failed')}), code
    except Exception as e:
        return jsonify({'success': False, 'error': f'AI server error: {e}'}), 502
    
    # Update deployment status
    status = _get_model_deployment_status(type_key)
    status.update({
        'deploymentStatus': 'not_deployed',
        'deploymentVersion': None,
        'deployedAt': None,
        'deployedBy': None,
        'runtimeHealth': 'inactive',
    })
    _save_model_deployment_status(type_key, status)
    
    # Audit log
    if _firestore_db:
        try:
            _firestore_db.collection('AuditLogs').add({
                'action': 'ai.model.undeploy',
                'type': type_key,
                'actor': getattr(request, '_email', 'unknown'),
                'timestamp': datetime.now(timezone.utc),
            })
        except Exception as e:
            print(f'⚠️ Failed to audit undeploy: {e}')
    
    return jsonify({
        'success': True,
        'data': {
            'typeKey': type_key,
            'deploymentStatus': 'not_deployed',
            'runtimeHealth': 'inactive',
        }
    })


# ── User-facing: deployed models only ───────────────────────────

@app.route('/api/user/ai/models/deployed', methods=['GET'])
def user_ai_models_deployed():
    """
    Chỉ trả về models đã deploy ('deploymentStatus' == 'deployed').
    Dùng cho app sync để biết model nào cần tải.
    Auth: Firebase token hoặc X-Admin-Key.
    """
    try:
        _require_user_or_admin()
    except ValueError as e:
        return jsonify({'success': False, 'error': str(e)}), 401
    
    if ai_list_types is None:
        return jsonify({'success': False, 'error': 'AI registry unavailable'}), 503
    
    types_meta = {t['key']: t for t in ai_list_types()}
    result = []
    
    for key, meta in types_meta.items():
        # Only include deployed models
        deploy = _get_model_deployment_status(key)
        store = _model_store_for(key)
        store_active_version = store.active_version() if store else None
        if deploy.get('deploymentStatus') != 'deployed' and not store_active_version:
            continue
        
        # Get runtime status
        try:
            data, code = _ai_request_json('GET', f'/v1/models/{key}/status')
            if code == 200 and isinstance(data, dict):
                ai_status = data.get('data') if isinstance(data.get('data'), dict) else data
            else:
                ai_status = {}
        except Exception:
            ai_status = {}
        
        active_version = (
            deploy.get('deploymentVersion') or
            ai_status.get('activeVersion') or
            ai_status.get('active_version') or
            store_active_version
        )
        
        # Determine mobile compatibility
        mobile_compatible = False
        artifact_ext = None
        if active_version:
            if store:
                for v in store.list_versions():
                    if v.get('version') == active_version:
                        artifact_ext = v.get('ext', '.pkl')
                        mobile_compatible = artifact_ext in ('.tflite', '.lite')
                        break
        
        result.append({
            'key': key,
            'label': meta.get('label'),
            'shortName': meta.get('shortName'),
            'description': meta.get('description'),
            'group': meta.get('group'),
            'deploymentStatus': deploy.get('deploymentStatus') or ('deployed' if active_version else 'planned'),
            'deploymentVersion': active_version,
            'deployedAt': deploy.get('deployedAt'),
            'runtimeHealth': deploy.get('runtimeHealth') or ('loaded' if active_version else 'inactive'),
            'mobileCompatible': mobile_compatible,
            'artifactExt': artifact_ext,
            'downloadUrl': f'/api/user/ai/models/{key}/download' if mobile_compatible else None,
        })
    
    return jsonify({'success': True, 'data': {'types': result, 'count': len(result)}})


# ── Diagnostics: runtime status probe ────────────────────────────
# Giữ route phụ để debug runtime, tránh trùng canonical /api/user/ai/models.

@app.route('/api/user/ai/models/runtime-diagnostics', methods=['GET'])
def user_ai_models_runtime_diagnostics():
    """
    Runtime diagnostics catalog for debugging.
    Auth: Firebase token hoặc X-Admin-Key.
    Schema (per model):
      key, label, shortName, description, group, phase,
      runtimeStatus: 'loaded'|'not_loaded'|'error',
      isLoaded: bool, isPredictable: bool,
      activeVersion: str|None, runMode: str,
      featureCount: int|None, lastLoadAt: str|None, lastError: str|None,
      mobileCompatible: bool, downloadUrl: str|None
    """
    try:
        _require_user_or_admin()
    except ValueError as e:
        return jsonify({'success': False, 'error': str(e)}), 401

    if ai_list_types is None:
        return jsonify({'success': False, 'error': 'AI registry unavailable'}), 503

    types_meta = {t['key']: t for t in ai_list_types()}
    result = []

    for key, meta in types_meta.items():
        deploy = _get_model_deployment_status(key)

        # ── 1. Lấy AI server status ─────────────────────────────────────
        ai_status = {}
        try:
            data, code = _ai_request_json('GET', f'/v1/models/{key}/status')
            if code == 200 and isinstance(data, dict):
                ai_status = data
        except Exception:
            pass

        # ── 2. Self-heal: nếu có active version nhưng chưa loaded → load-active ──
        active_version = (
            ai_status.get('activeVersion') or ai_status.get('active_version') or
            deploy.get('deploymentVersion')
        )
        runtime_is_loaded = (
            ai_status.get('isLoaded') or ai_status.get('is_loaded') or
            ai_status.get('status') == 'loaded'
        )
        if active_version and not runtime_is_loaded:
            try:
                la_data, la_code = _ai_request_json('POST', f'/v1/models/{key}/load-active')
                if la_code == 200:
                    # Re-fetch status after load
                    data2, code2 = _ai_request_json('GET', f'/v1/models/{key}/status')
                    if code2 == 200 and isinstance(data2, dict):
                        ai_status = data2
                        runtime_is_loaded = (
                            ai_status.get('isLoaded') or
                            ai_status.get('is_loaded') or
                            ai_status.get('status') == 'loaded'
                        )
            except Exception as e:
                print(f'⚠️ Auto load-active failed for {key}: {e}')

        # ── 3. Smoke predict để xác nhận isPredictable ───────────────────
        is_predictable = (
            ai_status.get('isPredictable') or ai_status.get('is_predictable') or False
        )
        if runtime_is_loaded and not is_predictable:
            try:
                sp_data, sp_code = _ai_request_json(
                    'POST', f'/v1/models/{key}/predict',
                    json_body={'smoke': True}
                )
                is_predictable = sp_code == 200
            except Exception:
                pass

        # ── 4. Xác định runtimeStatus string ────────────────────────────
        if runtime_is_loaded and is_predictable:
            runtime_status_str = 'loaded'
        elif ai_status.get('status') == 'error' or ai_status.get('lastError'):
            runtime_status_str = 'error'
        else:
            runtime_status_str = 'not_loaded'

        # ── 5. Mobile compatibility ──────────────────────────────────────
        mobile_compatible = False
        artifact_ext = None
        download_url = None
        if active_version:
            store = _model_store_for(key)
            if store:
                for v in store.list_versions():
                    if v.get('version') == active_version:
                        artifact_ext = v.get('ext', '.pkl')
                        mobile_compatible = artifact_ext in APP_COMPATIBLE_MODEL_EXTS
                        break
        if mobile_compatible:
            download_url = f'/api/user/ai/models/{key}/download'

        # Với server-only (.keras/.pkl) model đã loaded, vẫn cho predict qua server
        run_mode = meta.get('runMode', 'server_only')
        if not mobile_compatible and runtime_is_loaded:
            run_mode = 'server_only'

        result.append({
            'key': key,
            'label': meta.get('label'),
            'shortName': meta.get('shortName'),
            'description': meta.get('description'),
            'group': meta.get('group'),
            'phase': meta.get('phase'),
            # Flat status schema (PLAN)
            'runtimeStatus': runtime_status_str,
            'isLoaded': runtime_is_loaded,
            'isPredictable': is_predictable,
            'activeVersion': active_version,
            'runMode': run_mode,
            'featureCount': ai_status.get('featureCount') or ai_status.get('feature_count'),
            'lastLoadAt': deploy.get('deployedAt'),
            'lastError': ai_status.get('lastError') or ai_status.get('last_error'),
            'versionsCount': len(ai_status.get('versions', [])) if ai_status.get('versions') else 0,
            # Deployment info
            'deploymentStatus': deploy.get('deploymentStatus', 'planned'),
            'deploymentVersion': deploy.get('deploymentVersion'),
            'deployedAt': deploy.get('deployedAt'),
            # Mobile
            'mobileCompatible': mobile_compatible,
            'artifactExt': artifact_ext,
            'downloadUrl': download_url,
        })

    return jsonify({'success': True, 'data': {'types': result, 'count': len(result)}})


# ── Legacy SOC endpoints removed per PLAN1 ───────────────────────
# NOTE: /api/soc/predict and /api/soc/status removed
# Migration: Use heuristic/fallback for battery consumption prediction


# ── Admin Model Management (additional proxy endpoints) ───────────
@app.route('/api/admin/ai/models/<type_key>', methods=['GET'])
@require_admin
def admin_list_models_for_type(type_key):
    return _ai_proxy_json('GET', f'/v1/models/{type_key}')


@app.route('/api/admin/ai/models/<type_key>/status', methods=['GET'])
@require_admin
def admin_status_for_type(type_key):
    return _ai_proxy_json('GET', f'/v1/models/{type_key}/status')


@app.route('/api/admin/ai/models/<type_key>/rollback', methods=['POST'])
@require_admin
@rate_limit(12, 600)
def admin_rollback_model_for_type(type_key):
    return _ai_proxy_json('POST', f'/v1/models/{type_key}/rollback', json_body=request.get_json() or {})


@app.route('/api/admin/ai/models/<type_key>/load-active', methods=['POST'])
@require_admin
def admin_load_active_model(type_key):
    """Ensure the active model version is loaded into memory."""
    return _ai_proxy_json('POST', f'/v1/models/{type_key}/load-active')


@app.route('/api/admin/ai/models/<type_key>/activate', methods=['POST'])
@require_admin
def admin_activate_model(type_key):
    """Activate a model version (same as deploy but without confirmation)."""
    data = request.get_json() or {}
    version = data.get('version', '').strip()
    if not version:
        return jsonify({'success': False, 'error': 'version field is required'}), 400
    
    # Use the same logic as deploy
    return _ai_proxy_json('POST', f'/v1/models/{type_key}/deploy', json_body={'version': version})


@app.route('/api/admin/ai/models/<type_key>/deactivate', methods=['POST'])
@require_admin
def admin_deactivate_model(type_key):
    """Deactivate the current active model (clear active version)."""
    return _ai_proxy_json('POST', f'/v1/models/{type_key}/deactivate')


@app.route('/api/admin/ai/models/<type_key>/validate-version', methods=['POST'])
@require_admin
def admin_validate_version(type_key):
    """Validate a version can be loaded without activating it."""
    return _ai_proxy_json('POST', f'/v1/models/{type_key}/validate-version', json_body=request.get_json() or {})


@app.route('/api/admin/ai/models/<type_key>/predict', methods=['POST'])
@require_admin
def admin_quick_predict(type_key):
    """Admin-facing quick prediction for testing a model from the UI."""
    return _ai_proxy_json('POST', f'/v1/models/{type_key}/predict', json_body=request.get_json() or {})


# NOTE: This generic /<version> route MUST come after all specific routes
# to avoid shadowing paths like /deactivate, /validate-version, etc.
@app.route('/api/admin/ai/models/<type_key>/<version>', methods=['DELETE'])
@require_admin
def admin_delete_model_for_type(type_key, version):
    return _ai_proxy_json('DELETE', f'/v1/models/{type_key}/{version}')


@app.route('/api/admin/ai/models/<type_key>/upload', methods=['POST'])
@require_admin
@rate_limit(6, 3600)
def admin_upload_model_for_type(type_key):
    """Forward multipart upload to FastAPI (per type)."""
    if _http is None:
        return jsonify({'success': False, 'error': 'requests library not installed'}), 500
    if 'file' not in request.files:
        return jsonify({'success': False, 'error': 'file field is required'}), 400
    upload = request.files['file']
    version = (request.form.get('version') or '').strip()
    note = request.form.get('note') or ''
    from ai_server.upload_policy import validate_upload
    try:
        validate_upload(upload.filename, version)
    except ValueError as exc:
        return jsonify({'success': False, 'error': str(exc)}), 400
    if not version:
        return jsonify({'success': False, 'error': 'version field is required'}), 400

    files = {'file': (upload.filename or 'model.pkl', upload.stream, upload.mimetype or 'application/octet-stream')}
    skip_smoke = request.form.get('skipSmokeTest') or 'false'
    data = {'version': version, 'note': note, 'skipSmokeTest': skip_smoke}
    try:
        resp = _http.post(
            f'{AI_SERVER_URL}/v1/models/{type_key}/upload',
            files=files, data=data, headers=_ai_headers(),
            timeout=max(AI_SERVER_TIMEOUT, 60),
        )
    except Exception as e:
        return jsonify({'success': False, 'error': f'AI server unavailable: {e}'}), 502

    # Audit log
    try:
        if _firestore_db:
            _firestore_db.collection('AuditLogs').add({
                'action': 'ai.model.upload',
                'type': type_key,
                'version': version,
                'note': note,
                'status': resp.status_code,
                'actor': getattr(request, 'user_email', None) or 'unknown',
                'timestamp': datetime.now(timezone.utc),
            })
    except Exception:
        pass

    try:
        return jsonify(resp.json()), resp.status_code
    except Exception:
        return jsonify({'success': False, 'error': f'invalid AI server response (HTTP {resp.status_code})'}), 502


# ── Legacy (type=soc) aliases kept for backward compat ────────────
@app.route('/api/admin/ai/models', methods=['GET'])
@require_admin
def admin_list_models_legacy():
    return _ai_proxy_json('GET', '/v1/models/soc')


@app.route('/api/admin/ai/models/rollback', methods=['POST'])
@require_admin
def admin_rollback_legacy():
    return _ai_proxy_json('POST', '/v1/models/soc/rollback', json_body=request.get_json() or {})


@app.route('/api/admin/ai/models/upload', methods=['POST'])
@require_admin
def admin_upload_model_legacy():
    return admin_upload_model_for_type('soc')

@app.route('/api/soc/history', methods=['GET'])
@_retired_route
def soc_history():
    """Get SOC prediction history for a vehicle."""
    try:
        vehicle_id = request.args.get('vehicleId')
        limit = int(request.args.get('limit', 10))
        
        if not vehicle_id:
            return jsonify({
                'success': False,
                'error': 'vehicleId parameter required'
            }), 400
        
        if not _firestore_db:
            return jsonify({
                'success': False,
                'error': 'Firestore not available'
            }), 503
        
        # Get predictions from Firestore
        docs = (_firestore_db.collection('soc_predictions')
                .order_by('createdAt', direction='DESCENDING')
                .limit(limit)
                .get())
        
        predictions = []
        for doc in docs:
            data = doc.to_dict()
            if 'result' in data:
                predictions.append(data['result'])
        
        return jsonify({
            'success': True,
            'data': {
                'vehicleId': vehicle_id,
                'predictions': predictions,
                'count': len(predictions)
            }
        })
        
    except Exception as e:
        print(f'❌ SOC history error: {e}')
        return jsonify({
            'success': False,
            'error': str(e)
        }), 500


# ═══════════════════════════════════════════════════════════════
# TRIP PREDICTION ENDPOINTS
# ═══════════════════════════════════════════════════════════════
@app.route('/api/trip/predict', methods=['POST'])
@_retired_route
def trip_predict():
    """Predict battery consumption for a trip using AI or heuristic."""
    try:
        body = request.get_json() or {}
        
        # Validate required fields
        required_fields = ['vehicleId', 'from', 'to', 'distance', 'currentBattery']
        for field in required_fields:
            if field not in body:
                return jsonify({
                    'success': False,
                    'error': f'Missing required field: {field}'
                }), 400
        
        vehicle_id = body['vehicleId']
        from_location = body['from']
        to_location = body['to']
        distance = float(body['distance'])
        current_battery = float(body['currentBattery'])
        temperature = float(body.get('temperature', 25.0))
        rider_weight = float(body.get('riderWeight', 70.0))
        weather = body.get('weather', 'sunny')
        
        # Validate ranges
        if distance <= 0:
            return jsonify({
                'success': False,
                'error': 'Distance must be greater than 0'
            }), 400
            
        if not (0 <= current_battery <= 100):
            return jsonify({
                'success': False,
                'error': 'Current battery must be between 0 and 100'
            }), 400
        
        # Calculate prediction
        prediction = _calculate_trip_prediction(
            distance=distance,
            current_battery=current_battery,
            temperature=temperature,
            rider_weight=rider_weight,
            weather=weather
        )
        
        # Create response
        result = {
            'vehicleId': vehicle_id,
            'from': from_location,
            'to': to_location,
            'distance': distance,
            'predictedConsumption': prediction['consumption'],
            'predictedEndBattery': prediction['end_battery'],
            'estimatedDuration': prediction['duration'],
            'isSafe': prediction['is_safe'],
            'reasoningText': prediction['reasoning_text'],
            'reasoningScore': prediction['reasoning_score'],
            'confidence': prediction['confidence'],
            'weather': weather,
            'temperature': temperature,
            'riderWeight': rider_weight,
            'timestamp': datetime.now(timezone.utc).isoformat(),
            'status': 'planned'
        }
        
        # Store prediction in Firestore if available
        if _firestore_db:
            try:
                doc_ref = _firestore_db.collection('trip_predictions').add({
                    'vehicleId': vehicle_id,
                    'from': from_location,
                    'to': to_location,
                    'distance': distance,
                    'duration': prediction['duration'],
                    'consumption': prediction['consumption'],
                    'reasoning': prediction['reasoning_score'],
                    'reasoningText': prediction['reasoning_text'],
                    'confidence': prediction['confidence'],
                    'startBattery': current_battery,
                    'endBattery': prediction['end_battery'],
                    'isSafe': prediction['is_safe'],
                    'weather': weather,
                    'temperature': temperature,
                    'riderWeight': rider_weight,
                    'timestamp': datetime.now(timezone.utc),
                    'status': 'planned'
                })
                print(f'✅ Trip prediction saved: {doc_ref[1].id}')
            except Exception as e:
                print(f'⚠️ Failed to save trip prediction: {e}')
        
        return jsonify({
            'success': True,
            'data': result
        })
        
    except Exception as e:
        print(f'❌ Trip prediction error: {e}')
        return jsonify({
            'success': False,
            'error': str(e)
        }), 500

@app.route('/api/trip/history', methods=['GET'])
@_retired_route
def trip_history():
    """Get trip prediction history for a vehicle."""
    try:
        vehicle_id = request.args.get('vehicleId')
        limit = int(request.args.get('limit', 10))
        
        if not vehicle_id:
            return jsonify({
                'success': False,
                'error': 'vehicleId parameter required'
            }), 400
        
        if not _firestore_db:
            return jsonify({
                'success': False,
                'error': 'Firestore not available'
            }), 503
        
        # Get predictions from Firestore
        docs = (_firestore_db.collection('trip_predictions')
                .where('vehicleId', '==', vehicle_id)
                .order_by('timestamp', direction='DESCENDING')
                .limit(limit)
                .get())
        
        predictions = []
        for doc in docs:
            data = doc.to_dict()
            predictions.append({
                'id': doc.id,
                **data
            })
        
        return jsonify({
            'success': True,
            'data': {
                'vehicleId': vehicle_id,
                'predictions': predictions,
                'count': len(predictions)
            }
        })
        
    except Exception as e:
        print(f'❌ Trip history error: {e}')
        return jsonify({
            'success': False,
            'error': str(e)
        }), 500

def _calculate_trip_prediction(distance, current_battery, temperature, rider_weight, weather):
    """Calculate trip prediction using AI or heuristic."""
    
    # Base consumption: 0.8% per km for VinFast Feliz Neo
    base_consumption = distance * 0.8
    
    # Temperature factor
    temp_factor = 1.0
    if temperature < 10:
        temp_factor = 1.2  # Cold weather increases consumption
    elif temperature > 35:
        temp_factor = 1.1  # Hot weather increases consumption
    
    # Weight factor
    weight_factor = 1.0 + ((rider_weight - 70) / 70) * 0.3  # 30% more for every 70kg above base
    
    # Weather factor
    weather_factor = 1.0
    if weather.lower() in ['rain', 'mưa']:
        weather_factor = 1.3
    elif weather.lower() in ['cloudy', 'nhiều mây']:
        weather_factor = 1.1
    
    # Calculate final consumption
    consumption = base_consumption * temp_factor * weight_factor * weather_factor
    consumption = round(consumption, 2)
    
    # Calculate end battery
    end_battery = max(0, current_battery - consumption)
    
    # Calculate duration (average speed 30 km/h)
    duration = int((distance / 30) * 60)
    
    # Check if safe
    is_safe = end_battery > 15
    
    # Generate reasoning text
    temp_desc = 'thời tiết lạnh' if temperature < 10 else 'thời tiết nóng' if temperature > 35 else 'thời tiết lý tưởng'
    weight_desc = 'nặng' if rider_weight > 80 else 'nhẹ' if rider_weight < 60 else 'trung bình'
    weather_desc = 'mưa' if weather.lower() in ['rain', 'mưa'] else 'nhiều mây' if weather.lower() in ['cloudy', 'nhiều mây'] else 'nắng'
    
    reasoning_text = f'Dự đoán dựa trên quãng đường {distance}km với {temp_desc}, trọng lượng {weight_desc} và thời tiết {weather_desc}. Tiêu hao pin ước tính là {consumption}%.'
    
    return {
        'consumption': consumption,
        'end_battery': end_battery,
        'duration': duration,
        'is_safe': is_safe,
        'reasoning_text': reasoning_text,
        'reasoning_score': 0.8,
        'confidence': 0.85
    }

# ═══════════════════════════════════════════════════════════════
# AI CHARGING ENDPOINTS
# ═══════════════════════════════════════════════════════════════

_charge_feedback_store = []
_charging_model_version = 'v1.0.0'
_charging_model_samples = 0

@app.route('/api/ai/charge-feedback', methods=['POST'])
@require_auth
@rate_limit(30, 3600)
def ai_charge_feedback():
    """Submit charge feedback for ML training."""
    global _charging_model_samples
    try:
        body = request.get_json() or {}
        
        # Validate required fields
        required = ['vehicleId', 'predictionId', 'predictedDurationMinutes', 'actualSOC', 'targetSOC', 'chargingMode']
        missing = [f for f in required if f not in body]
        if missing:
            return jsonify({'success': False, 'error': f'Missing fields: {missing}'}), 400
        if not _can_access_vehicle(str(body['vehicleId'])):
            return jsonify({'success': False, 'error': 'Forbidden'}), 403
        
        # Calculate error
        predicted_duration = body['predictedDurationMinutes']
        actual_soc = body['actualSOC']
        target_soc = body['targetSOC']
        error_percent = abs((target_soc - actual_soc) / target_soc * 100) if target_soc > 0 else 0
        
        # Store feedback
        feedback_record = {
            **body,
            'ownerUid': request._uid,
            'errorPercent': error_percent,
            'createdAt': datetime.now(timezone.utc).isoformat(),
            'id': f"fb_{datetime.now().timestamp()}",
        }
        _charge_feedback_store.append(feedback_record)
        _charging_model_samples += 1
        
        # Also store to Firestore if available
        if _firestore_db:
            _firestore_db.collection('charge_feedback').add({
                **feedback_record,
                'syncedAt': datetime.now(timezone.utc),
            })
        
        print(f'✅ Charge feedback received: {error_percent:.1f}% error, {len(_charge_feedback_store)} total samples')
        
        return jsonify({
            'success': True,
            'data': {
                'feedbackId': feedback_record['id'],
                'errorPercent': error_percent,
                'message': 'Feedback recorded for model improvement'
            }
        })
        
    except Exception as e:
        print(f'❌ Charge feedback error: {e}')
        return _internal_error(e)

@app.route('/api/ai/charging-model-status', methods=['GET'])
def ai_charging_model_status():
    """Return deployment/runtime truth for the canonical charging_time model."""
    try:
        avg_error = 0
        if _charge_feedback_store:
            recent_feedback = _charge_feedback_store[-50:]
            avg_error = sum(f.get('errorPercent', 0) for f in recent_feedback) / len(recent_feedback)

        deployment = _get_model_deployment_status('charging_time')
        store = _model_store_for('charging_time')
        versions = store.list_versions() if store else []
        active_version = (
            deployment.get('deploymentVersion') or
            (store.active_version() if store else None)
        )
        active_meta = next(
            (item for item in versions if item.get('version') == active_version),
            {},
        )
        runtime = {}
        try:
            runtime_data, runtime_code = _ai_request_json('GET', '/v1/types')
            payload = runtime_data.get('data', runtime_data) if isinstance(runtime_data, dict) else {}
            for item in payload.get('types', []) if isinstance(payload, dict) else []:
                if isinstance(item, dict) and (item.get('key') or item.get('type_key')) == 'charging_time':
                    runtime = item.get('runtimeStatus', item)
                    break
            if runtime_code != 200:
                runtime = {}
        except Exception:
            runtime = {}

        active_version = (
            runtime.get('activeVersion') or
            runtime.get('active_version') or
            active_version
        )
        validation_error = runtime.get('validationError') or runtime.get('lastError')
        loaded = bool(
            not validation_error and (
                runtime.get('isLoaded') or
                runtime.get('isPredictable') or
                deployment.get('runtimeHealth') == 'loaded'
            )
        )
        samples = int(
            active_meta.get('trainingSamples') or
            active_meta.get('samples') or
            0
        )
        return jsonify({
            'success': True,
            'data': {
                'modelKey': 'charging_time',
                'version': active_version or 'unknown',
                'activeVersion': active_version,
                'samples': samples,
                'averageErrorPercent': round(avg_error, 2),
                'status': 'active' if loaded else ('error' if validation_error else 'not_loaded'),
                'runtimeHealth': 'loaded' if loaded else ('error' if validation_error else 'not_loaded'),
                'isLoaded': loaded,
                'isPredictable': bool(runtime.get('isPredictable') or loaded),
                'validationError': validation_error,
                'lastUpdated': (
                    runtime.get('lastLoadAt') or
                    deployment.get('deployedAt') or
                    active_meta.get('createdAt')
                ),
            }
        })
        
    except Exception as e:
        print(f'❌ Model status error: {type(e).__name__}')
        return jsonify({
            'success': False,
            'error': 'Chưa đọc được trạng thái mô hình.',
            'data': {
                'version': 'unknown',
                'samples': 0,
                'status': 'error'
            }
        }), 500

# ── AI Dataset Management & Fine-Tuning Endpoints ───────────────────

@app.route('/api/ai/dataset', methods=['GET'])
@require_admin
def ai_get_dataset():
    """Retrieve charging time dataset records and summary statistics."""
    try:
        from ai_server.dataset_manager import load_dataset, get_dataset_stats
        records = load_dataset()
        stats = get_dataset_stats()

        vehicle_id = request.args.get('vehicle_id') or request.args.get('vehicleId')
        if vehicle_id:
            records = [r for r in records if r.get('vehicle_id') == vehicle_id]

        confirmed_only = request.args.get('confirmed')
        if confirmed_only and confirmed_only.lower() in ('true', '1'):
            records = [r for r in records if r.get('is_user_confirmed')]

        return jsonify({
            'success': True,
            'data': {
                'stats': stats,
                'records': records,
            },
            'stats': stats,
            'records': records,
        })
    except Exception as exc:
        print(f"Error reading AI dataset: {exc}")
        return _internal_error(exc)


@app.route('/api/ai/dataset/export-csv', methods=['GET'])
@require_admin
def ai_export_dataset_csv():
    """Download the charging time dataset as CSV file."""
    try:
        from ai_server.dataset_manager import export_csv_text
        csv_data = export_csv_text()
        return Response(
            csv_data,
            mimetype='text/csv',
            headers={
                'Content-Disposition': 'attachment; filename=charging_time_dataset.csv',
                'Cache-Control': 'no-cache',
            }
        )
    except Exception as exc:
        return _internal_error(exc)


@app.route('/api/ai/dataset/records/<session_id>', methods=['PUT'])
@require_admin
def ai_update_dataset_record(session_id):
    """Update a specific record in the dataset file (Developer Mode edit)."""
    try:
        from ai_server.dataset_manager import update_record
        updates = request.get_json(silent=True) or {}
        updated = update_record(session_id, updates)
        if not updated:
            return jsonify({'success': False, 'error': f'Sample {session_id} not found'}), 404
        return jsonify({'success': True, 'data': updated})
    except Exception as exc:
        return _internal_error(exc)


@app.route('/api/ai/dataset/records', methods=['POST'])
@require_admin
def ai_add_dataset_record():
    """Add a new test sample to the dataset file (Developer Mode)."""
    try:
        from ai_server.dataset_manager import add_manual_record
        data = request.get_json(silent=True) or {}
        record = add_manual_record(data)
        return jsonify({'success': True, 'data': record})
    except Exception as exc:
        return _internal_error(exc)


@app.route('/api/ai/models/charging_time/fine-tune', methods=['POST'])
@require_admin
@rate_limit(3, 3600)
def ai_fine_tune_charging_time():
    """Trigger fine-tuning of charging_time model using physical dataset and export joblib + tflite."""
    try:
        uid, _ = _require_user_or_admin()
    except ValueError as e:
        return jsonify({'success': False, 'error': str(e)}), 401

    try:
        from ai_server.dataset_manager import load_dataset
        from ai_server.fine_tune import run_fine_tuning

        body = request.get_json(silent=True) or {}
        learning_rate = float(body.get('learning_rate') or body.get('learningRate') or 0.08)
        n_estimators = int(body.get('n_estimators') or body.get('nEstimators') or 120)
        max_depth = int(body.get('max_depth') or body.get('maxDepth') or 3)

        # 1. Load from dataset file (contains verified ground-truth actual_end_soc)
        dataset_records = load_dataset()
        sessions = [dict(r) for r in dataset_records if not r.get('training_excluded')]

        # 2. Augment with any live shelly history
        service = app.extensions.get('smart_charge_service')
        repository = service.repository if service is not None else None
        if repository is not None:
            try:
                history = repository.history(uid, 100)
                known_ids = {r.get('session_id') for r in sessions}
                for s in history:
                    s_dict = s.to_dict() if hasattr(s, 'to_dict') else s
                    sid = s_dict.get('sessionId') or s_dict.get('session_id')
                    if sid and sid not in known_ids:
                        sessions.append(s_dict)
            except Exception as ex:
                print(f"Could not read shelly history: {ex}")
        
        models_dir = os.path.join(os.path.dirname(__file__), 'ai_models', 'charging_time')
        os.makedirs(models_dir, exist_ok=True)
        
        result = run_fine_tuning(
            sessions,
            models_dir,
            learning_rate=learning_rate,
            n_estimators=n_estimators,
            max_depth=max_depth,
        )
        if not result.get('success'):
            return jsonify({'success': False, 'error': result.get('error', 'Fine-tuning failed')}), 500

        version = result['version']
        store = _model_store_for('charging_time')
        if store:
            try:
                store.save_version(
                    version=version,
                    source_path=result['joblibPath'],
                    metadata={
                        'mape': result['metrics']['mape'],
                        'rmse': result['metrics']['rmseSeconds'],
                        'accuracyPct': result['metrics']['accuracyPct'],
                        'realSamplesCount': result['dataset']['realSamplesCount'],
                        'trainedAt': datetime.now(timezone.utc).isoformat(),
                        'tflitePath': result.get('tflitePath'),
                        'hyperparameters': {
                            'learningRate': learning_rate,
                            'nEstimators': n_estimators,
                            'maxDepth': max_depth,
                        },
                    }
                )
            except Exception as ex:
                print(f"Could not save version in store: {ex}")

        return jsonify({'success': True, 'data': result})
    except Exception as exc:
        print(f"Fine-tuning failed: {exc}")
        return _internal_error(exc)


# ── Per-Vehicle Charging Time Adapter Endpoints ────────────────────

@app.route('/api/ai/models/charging_time/fine-tune/vehicle', methods=['POST'])
def ai_fine_tune_vehicle_charging_time():
    """Trigger personalized fine-tuning of vehicle-specific adapter."""
    try:
        uid, _ = _require_user_or_admin()
    except ValueError as e:
        return jsonify({'success': False, 'error': str(e)}), 401

    try:
        body = request.get_json() or {}
        vehicle_id = body.get('vehicle_id') or body.get('vehicleId')
        if not vehicle_id:
            return jsonify({'success': False, 'error': 'Thiếu vehicle_id'}), 400

        service = app.extensions.get('smart_charge_service')
        repository = service.repository if service is not None else None
        if repository is None:
            return jsonify({'success': False, 'code': 'dependenciesUnavailable',
                            'error': 'Dịch vụ tạm thời chưa sẵn sàng.'}), 503
        if repository.vehicle_for_owner(uid, vehicle_id) is None:
            return jsonify({'success': False, 'error': 'Forbidden'}), 403

        sessions = body.get('sessions')
        if not isinstance(sessions, list) or not sessions:
            sessions = []
            if repository is not None:
                try:
                    history = [session for session in repository.history(uid, 200)
                               if session.vehicle_id == vehicle_id]
                    sessions = [s.to_dict() if hasattr(s, 'to_dict') else s for s in history]
                except Exception as ex:
                    print(f"Could not read vehicle shelly history: {ex}")

        from ai_server.fine_tune import run_vehicle_adapter_training
        from ai_server.lifecycle import vehicle_adapter_quality_gate
        from ai_server.training_snapshot_service import TrainingSnapshotService

        adapters_dir = os.path.join(os.path.dirname(__file__), 'ai_models', 'vehicle_adapters')
        snapshots_dir = os.path.join(os.path.dirname(__file__), 'ai_models', 'training_snapshots')
        os.makedirs(adapters_dir, exist_ok=True)
        os.makedirs(snapshots_dir, exist_ok=True)

        res = run_vehicle_adapter_training(
            vehicle_id=vehicle_id,
            sessions=sessions,
            output_dir=adapters_dir,
        )

        adapter_data = res.get('adapter', {})
        quality_gate = vehicle_adapter_quality_gate(adapter_data)

        # Save training snapshot
        snapshot_service = TrainingSnapshotService(storage_dir=snapshots_dir)
        session_ids = [str(s.get('session_id') or s.get('id') or idx) for idx, s in enumerate(sessions)]
        snapshot = snapshot_service.save_snapshot(
            vehicle_id=vehicle_id,
            version=adapter_data.get('adapter_version', 'v1'),
            session_ids=session_ids,
            adapter_weights=adapter_data,
            metrics={
                'validation_mape': adapter_data.get('validation_mape'),
                'session_count': adapter_data.get('session_count'),
                'stage': adapter_data.get('personalization_stage'),
            },
            feature_summary={
                'effective_capacity_wh': adapter_data.get('effective_capacity_wh'),
                'wh_per_soc_avg': adapter_data.get('wh_per_soc_avg'),
            },
        )

        return jsonify({
            'success': True,
            'data': {
                'adapter': adapter_data,
                'quality_gate': quality_gate,
                'snapshot_version': snapshot.get('version'),
            },
        })
    except Exception as exc:
        print(f"Vehicle fine-tuning failed: {exc}")
        return _internal_error(exc)


@app.route('/api/ai/models/charging_time/adapters', methods=['GET'])
@_retired_route
def ai_list_vehicle_adapters():
    """List all trained vehicle calibration adapters."""
    try:
        from ai_server.vehicle_adapter import VehicleAdapterTrainer
        adapters_dir = os.path.join(os.path.dirname(__file__), 'ai_models', 'vehicle_adapters')
        trainer = VehicleAdapterTrainer(adapters_dir=adapters_dir)
        adapters = trainer.list_all_adapters()
        return jsonify({'success': True, 'data': adapters})
    except Exception as exc:
        return _internal_error(exc)


@app.route('/api/ai/models/charging_time/adapters/<vehicle_id>', methods=['GET'])
@_retired_route
def ai_get_vehicle_adapter(vehicle_id):
    """Get vehicle adapter details by vehicle_id."""
    try:
        from ai_server.vehicle_adapter import VehicleAdapterTrainer
        adapters_dir = os.path.join(os.path.dirname(__file__), 'ai_models', 'vehicle_adapters')
        trainer = VehicleAdapterTrainer(adapters_dir=adapters_dir)
        adapter = trainer.load_adapter(vehicle_id)
        if not adapter:
            return jsonify({'success': False, 'error': f'Không tìm thấy adapter cho xe {vehicle_id}'}), 404
        return jsonify({'success': True, 'data': adapter.to_dict()})
    except Exception as exc:
        return _internal_error(exc)


@app.route('/api/ai/models/charging_time/predict', methods=['POST'])
@_retired_route
def ai_model_predict_charging_time():
    """Predict charging duration using global model + per-vehicle adapter calibration."""
    try:
        body = request.get_json() or {}
        vehicle_id = str(body.get('vehicle_id') or body.get('vehicleId') or 'unknown')
        start_soc = float(body.get('start_soc') or body.get('startSoc') or 0.0)
        target_soc = float(body.get('target_soc') or body.get('targetSoc') or 100.0)
        ambient_temp = float(body.get('ambient_temp_c') or body.get('ambientTempC') or 30.0)

        if target_soc <= start_soc:
            return jsonify({
                'success': True,
                'data': {
                    'predicted_seconds': 0.0,
                    'predicted_minutes': 0.0,
                    'stage': 'base',
                    'vehicle_id': vehicle_id,
                }
            })

        delta_soc = target_soc - start_soc
        # Baseline physics model: ~22.5% per hour with temperature factor
        temp_dev = abs(ambient_temp - 27.0)
        temp_factor = 1.0 + (temp_dev * 0.015)
        base_rate = 22.5 / temp_factor
        base_seconds = (delta_soc / base_rate) * 3600.0

        # Try to apply vehicle adapter
        from ai_server.vehicle_adapter import VehicleAdapterTrainer
        adapters_dir = os.path.join(os.path.dirname(__file__), 'ai_models', 'vehicle_adapters')
        trainer = VehicleAdapterTrainer(adapters_dir=adapters_dir)
        adapter = trainer.load_adapter(vehicle_id)

        if adapter:
            adjusted_seconds = adapter.adjust_prediction(base_seconds, start_soc, target_soc)
            stage = adapter.personalization_stage
            adapter_version = adapter.version
            effective_scale = adapter.global_time_scale
        else:
            adjusted_seconds = base_seconds
            stage = 'base'
            adapter_version = None
            effective_scale = 1.0

        return jsonify({
            'success': True,
            'data': {
                'predicted_seconds': round(adjusted_seconds, 1),
                'predicted_minutes': round(adjusted_seconds / 60.0, 1),
                'base_seconds': round(base_seconds, 1),
                'personalization_stage': stage,
                'adapter_version': adapter_version,
                'effective_scale': round(effective_scale, 3),
                'vehicle_id': vehicle_id,
            }
        })
    except Exception as exc:
        return _internal_error(exc)


@app.route('/api/ai/models/charging_time/training-readiness/<vehicle_id>', methods=['GET'])
@_retired_route
def ai_vehicle_training_readiness(vehicle_id):
    """Check data sufficiency and stage readiness for a vehicle."""
    try:
        from ai_server.vehicle_adapter import VehicleAdapterTrainer
        adapters_dir = os.path.join(os.path.dirname(__file__), 'ai_models', 'vehicle_adapters')
        trainer = VehicleAdapterTrainer(adapters_dir=adapters_dir)
        adapter = trainer.load_adapter(vehicle_id)

        session_count = adapter.session_count if adapter else 0
        data_days = adapter.data_days if adapter else 0
        stage = adapter.personalization_stage if adapter else 'base'

        return jsonify({
            'success': True,
            'data': {
                'vehicle_id': vehicle_id,
                'session_count': session_count,
                'data_days': data_days,
                'stage': stage,
                'can_calibrate': session_count >= 5,
                'can_personalize': session_count >= 30 and data_days >= 14,
                'sessions_to_calibrate': max(0, 5 - session_count),
                'sessions_to_personalize': max(0, 30 - session_count),
            }
        })
    except Exception as exc:
        return _internal_error(exc)


@app.route('/api/smart-charge/shadow-status', methods=['GET'])
def smart_charge_shadow_status():
    """Return shadow mode promotion readiness evaluation."""
    try:
        uid, _ = _require_user_or_admin()
    except ValueError as e:
        return jsonify({'success': False, 'error': str(e)}), 401

    try:
        vehicle_id = request.args.get('vehicle_id') or request.args.get('vehicleId')
        sessions = []
        service = app.extensions.get('smart_charge_service')
        repository = service.repository if service is not None else None
        if repository is None:
            return jsonify({'success': False, 'code': 'dependenciesUnavailable',
                            'error': 'Dịch vụ tạm thời chưa sẵn sàng.'}), 503
        if repository is not None:
            history = repository.history(uid, 50)
            if vehicle_id:
                history = [session for session in history if session.vehicle_id == vehicle_id]
            sessions = [s.to_dict() if hasattr(s, 'to_dict') else s for s in history]
        
        from shelly.shadow_promotion import evaluate_shadow_promotion
        evaluation = evaluate_shadow_promotion(sessions)
        return jsonify({'success': True, 'data': evaluation})
    except Exception as exc:
        print(f"Failed to evaluate shadow promotion: {exc}")
        return _internal_error(exc)


# ═══════════════════════════════════════════════════════════════
# WEB SYNC ENDPOINTS
# ═══════════════════════════════════════════════════════════════
@app.route('/api/web/sync/battery-state', methods=['POST'])
@require_auth
def web_sync_battery_state():
    """Sync battery state from mobile app to web dashboard."""
    try:
        body = request.get_json(silent=True)
        if not isinstance(body, dict):
            return jsonify({'success': False, 'error': 'JSON object required'}), 400
        
        if not _firestore_db:
            return jsonify({
                'success': False,
                'error': 'Firestore not available'
            }), 503
        vehicle_id = str(body.get('vehicleId') or '').strip()
        if not valid_document_id(vehicle_id):
            return jsonify({'success': False, 'error': 'vehicleId is required'}), 400
        if not _can_access_vehicle(vehicle_id):
            return jsonify({'success': False, 'error': 'Forbidden'}), 403
        
        try:
            # Keep every legacy field, then add the stable v1 measurement envelope.
            telemetry = normalize_telemetry(body, default_source='manual_entry')
        except TelemetryValidationError as exc:
            return jsonify({'success': False, 'error': str(exc)}), 400
        telemetry['syncedAt'] = datetime.now(timezone.utc)
        telemetry['ownerUid'] = request._uid
        telemetry.setdefault('source', 'flutter_app')
        state_id = str(body.get('batteryStateId') or body.get('id') or '').strip()
        if state_id and valid_document_id(state_id):
            _firestore_db.collection('battery_states').document(state_id).set(telemetry, merge=True)
            document_id = state_id
        else:
            document_id = _firestore_db.collection('battery_states').add(telemetry)[1].id
        
        print(f'Battery state synced from mobile: {document_id}')
        
        return jsonify({
            'success': True,
            'data': {
                'id': document_id,
                'syncedAt': datetime.now(timezone.utc).isoformat()
            }
        })
        
    except Exception as e:
        return _internal_error(e)


@app.route('/api/telemetry', methods=['POST'])
def ingest_telemetry():
    """Ingest manual, Shelly, BMS or AI telemetry in battery-telemetry/v1."""
    try:
        uid, _email = _require_user_or_admin()
    except ValueError as exc:
        return jsonify({'success': False, 'error': str(exc)}), 401
    if not _fs():
        return jsonify({'success': False, 'error': 'Firestore không khả dụng'}), 503
    try:
        telemetry = normalize_telemetry(request.get_json() or {})
    except TelemetryValidationError as exc:
        return jsonify({'success': False, 'error': str(exc)}), 400
    telemetry['ownerUid'] = uid
    telemetry['syncedAt'] = datetime.now(timezone.utc)
    doc_ref = _fs().collection('TelemetryPoints').add(telemetry)
    return jsonify({'success': True, 'data': {'id': doc_ref[1].id, 'telemetry': telemetry}}), 201

@app.route('/api/web/sync/trip-prediction', methods=['POST'])
@require_auth
def web_sync_trip_prediction():
    """Sync trip prediction from mobile app to web dashboard."""
    try:
        body = request.get_json(silent=True)
        if not isinstance(body, dict):
            return jsonify({'success': False, 'error': 'JSON object required'}), 400
        
        if not _firestore_db:
            return jsonify({
                'success': False,
                'error': 'Firestore not available'
            }), 503
        vehicle_id = str(body.get('vehicleId') or '').strip()
        if not valid_document_id(vehicle_id):
            return jsonify({'success': False, 'error': 'vehicleId is required'}), 400
        if not _can_access_vehicle(vehicle_id):
            return jsonify({'success': False, 'error': 'Forbidden'}), 403
        
        # Store trip prediction
        prediction = {
            **body,
            'ownerUid': request._uid,
            'syncedAt': datetime.now(timezone.utc),
            'source': 'mobile_app'
        }
        prediction_id = str(body.get('predictionId') or body.get('id') or '').strip()
        if prediction_id and valid_document_id(prediction_id):
            _firestore_db.collection('trip_predictions').document(prediction_id).set(prediction, merge=True)
            document_id = prediction_id
        else:
            document_id = _firestore_db.collection('trip_predictions').add(prediction)[1].id
        
        print(f'Trip prediction synced from mobile: {document_id}')
        
        return jsonify({
            'success': True,
            'data': {
                'id': document_id,
                'syncedAt': datetime.now(timezone.utc).isoformat()
            }
        })
        
    except Exception as e:
        print(f'❌ Trip prediction sync error: {e}')
        return _internal_error(e)


# ═══════════════════════════════════════════════════════════════
# USER-FACING AI ENDPOINTS (mục 2 plan)
# Auth: Firebase token hoặc X-Admin-Key (cho dev/testing)
# ═══════════════════════════════════════════════════════════════

def _require_user_or_admin():
    """
    Xác thực user-facing request: chấp nhận Firebase token HOẶC X-Admin-Key.
    Trả (uid, email) hoặc raise ValueError nếu không xác thực được.
    """
    if _dev_admin_allowed():
        return 'dev-admin', 'dev@local'
    uid, email, _role = _verify_token()
    if not uid:
        raise ValueError('Unauthorized')
    return uid, email


def _mobile_compatible(ext: str) -> bool:
    return ext.lower() in APP_COMPATIBLE_MODEL_EXTS


def _build_run_mode(active_ext) -> str:
    if not active_ext:
        return 'none'
    return 'on_device' if _mobile_compatible(active_ext) else 'server_only'


@app.route('/api/user/ai/models', methods=['GET'])
def user_ai_models():
    """
    Catalog model types kèm runtime status + runMode cho app.
    Auth: Firebase token hoặc X-Admin-Key.
    """
    try:
        _require_user_or_admin()
    except ValueError as e:
        return jsonify({'success': False, 'error': str(e)}), 401

    if ai_list_types is None:
        return jsonify({'success': False, 'error': 'AI registry unavailable'}), 503

    types_meta = {t['key']: t for t in ai_list_types()}

    # Lấy status từ AI server (non-fatal nếu AI server down)
    status_map: dict = {}
    try:
        data, code = _ai_request_json('GET', '/v1/types')
        if code == 200 and isinstance(data, dict):
            payload = data.get('data') if isinstance(data.get('data'), dict) else data
            items = payload.get('types', []) if isinstance(payload, dict) else []
            for item in items:
                if not isinstance(item, dict):
                    continue
                k = item.get('key') or item.get('type_key')
                if k:
                    status_map[k] = item
    except Exception:
        pass

    result = []
    for key, meta in types_meta.items():
        deploy = _get_model_deployment_status(key)
        store = _model_store_for(key)
        versions = store.list_versions() if store else []

        # `st` là dict trả về từ AI server /v1/types (có nested runtimeStatus)
        st = status_map.get(key, {})
        # Extract runtimeStatus nested object từ AI server response
        rt = st.get('runtimeStatus', {}) if isinstance(st, dict) else {}
        if not isinstance(rt, dict):
            rt = {}

        store_active_version = store.active_version() if store else None
        active_version = (
            rt.get('activeVersion') or
            st.get('activeVersion') or
            st.get('active_version') or
            deploy.get('deploymentVersion') or
            store_active_version
        )
        active_ext = None
        if active_version and versions:
            for v in versions:
                if v.get('version') == active_version:
                    active_ext = v.get('ext', '.pkl')
                    break

        run_mode = _build_run_mode(active_ext)
        download_url = None
        if run_mode == 'on_device' and active_version:
            download_url = f'/api/user/ai/models/{key}/download'

        # Compute runtime status string từ nested rt
        is_loaded = bool(rt.get('isLoaded', False))
        is_predictable = bool(rt.get('isPredictable', False))
        validation_error = rt.get('validationError') or rt.get('lastError')
        has_active_artifact = bool(active_version and active_ext)
        is_loaded_effective = bool(
            not validation_error and (
                is_loaded or
                is_predictable or
                has_active_artifact or
                deploy.get('runtimeHealth') == 'loaded'
            )
        )
        is_predictable_effective = bool(is_predictable or is_loaded_effective)

        if is_loaded_effective and not validation_error:
            runtime_status = 'loaded'
        elif validation_error:
            runtime_status = 'error'
        elif active_version:
            runtime_status = 'loaded'  # server-only model có active_version coi là loaded
        else:
            runtime_status = 'not_loaded'

        result.append({
            'key': key,
            'label': meta.get('label'),
            'shortName': meta.get('shortName'),
            'description': meta.get('description'),
            'group': meta.get('group'),
            'phase': meta.get('phase'),
            'status': meta.get('status'),
            'icon': meta.get('icon'),
            'accent': meta.get('accent'),
            'inputSchema': meta.get('inputSchema'),
            'visibleInputFields': meta.get('visibleInputFields'),
            'derivedFields': meta.get('derivedFields'),
            'sampleInput': meta.get('sampleInput'),
            'outputKind': meta.get('outputKind'),
            'outputUnit': meta.get('outputUnit'),
            'outputMeaning': meta.get('outputMeaning'),
            'activeVersion': active_version,
            'runMode': run_mode,
            'mobileCompatible': run_mode == 'on_device',
            'downloadUrl': download_url,
            # Flat stable fields cho app (PLAN)
            'runtimeStatus': runtime_status,
            'isLoaded': is_loaded_effective,
            'isPredictable': is_predictable_effective,
            'featureCount': rt.get('featureCount'),
            'lastLoadAt': rt.get('lastLoadAt') or rt.get('last_load_at') or deploy.get('deployedAt'),
            'lastError': rt.get('lastError'),
            'validationError': validation_error,
            'predictorKind': rt.get('predictorKind'),
            'versionsCount': rt.get('versionsCount') or len(versions),
            'deploymentStatus': deploy.get('deploymentStatus') or ('deployed' if active_version else meta.get('status')),
            'deploymentVersion': deploy.get('deploymentVersion') or active_version,
            'deployedAt': deploy.get('deployedAt'),
            'runtimeHealth': 'loaded' if is_loaded_effective else deploy.get('runtimeHealth'),
            'artifactExt': active_ext,
        })

    groups = []
    try:
        groups = ai_list_groups() if ai_list_groups else []
    except Exception:
        pass

    return jsonify({'success': True, 'data': {'types': result, 'groups': groups}})


@app.route('/api/user/ai/models/<type_key>/download', methods=['GET'])
def user_ai_model_download(type_key):
    """
    Tải file model .tflite về app. Chỉ cho tải khi active artifact là .tflite/.lite.
    Auth: Firebase token hoặc X-Admin-Key.
    """
    try:
        _require_user_or_admin()
    except ValueError as e:
        return jsonify({'success': False, 'error': str(e)}), 401

    store = _model_store_for(type_key)
    if not store:
        return jsonify({'success': False, 'error': 'AI registry unavailable'}), 503

    active_version = store.active_version()
    if not active_version:
        return jsonify({'success': False, 'error': 'Không có model active cho type này'}), 404

    active_path = store.active_path()
    if not active_path:
        return jsonify({'success': False, 'error': 'File model không tồn tại'}), 404

    ext = os.path.splitext(active_path)[1].lower()
    if not _mobile_compatible(ext):
        return jsonify({
            'success': False,
            'error': f'Model active ({ext}) không phải .tflite — chỉ server_only, không hỗ trợ tải về app',
            'runMode': 'server_only',
        }), 403

    filename = f'{type_key}_v{active_version}{ext}'
    return send_file(
        active_path,
        as_attachment=True,
        download_name=filename,
        mimetype='application/octet-stream',
    )


@app.route('/api/user/ai/models/<type_key>/predict', methods=['POST'])
def user_ai_model_predict(type_key):
    """
    Server-side predict cho app khi local model không khả dụng.
    Auth: Firebase token hoặc X-Admin-Key.
    Proxy sang FastAPI AI server.
    """
    try:
        _require_user_or_admin()
    except ValueError as e:
        return jsonify({'success': False, 'error': str(e)}), 401

    body = request.get_json() or {}
    if not body:
        return jsonify({'success': False, 'error': 'Request body trống'}), 400

    return _ai_proxy_json('POST', f'/v1/models/{type_key}/predict', json_body=body)


# ═══════════════════════════════════════════════════════════════
# SYNC ENDPOINTS (mục 4 plan)
# ═══════════════════════════════════════════════════════════════

_STANDARD_COLLECTIONS = {
    'users':        'users',
    'vehicles':     'Vehicles',
    'chargeLogs':   'ChargeLogs',
    'tripLogs':     'TripLogs',
    'maintenance':  'MaintenanceTasks',
    'chargeSamples':'ChargeSamples',
    'telemetry':    'TelemetryPoints',
}


_SYNC_PROFILE_FIELDS = frozenset({
    'name', 'displayName', 'phone', 'phoneNumber', 'photoURL',
    'dateOfBirth', 'updatedAt', 'lastLogin', 'lastLoginSource', 'source',
    'syncedToWeb', 'lastWebSync',
})


@app.route('/api/web/sync/user', methods=['POST'])
def sync_user():
    """Upsert user profile vào Firestore. Auth: Firebase token hoặc X-Admin-Key."""
    try:
        uid, email = _require_user_or_admin()
    except ValueError as e:
        return jsonify({'success': False, 'error': str(e)}), 401

    if not _fs():
        return jsonify({'success': False, 'error': 'Firestore không khả dụng'}), 503

    body = request.get_json(silent=True) or {}
    raw_profile = body.get('profile', body)
    if not isinstance(raw_profile, dict):
        return jsonify({'success': False, 'error': 'profile phải là object'}), 400
    # Task 125: same whitelist as /sync/full — a client must never write
    # role, accountStatus, quota or onboarding flags into users/{uid}.
    profile = {k: v for k, v in raw_profile.items() if k in _SYNC_PROFILE_FIELDS}
    profile['ownerUid'] = uid
    profile.setdefault('email', email)
    profile.setdefault('source', 'flutter_app')
    profile['syncedAt'] = datetime.now(timezone.utc).isoformat()

    _fs().collection('users').document(uid).set(profile, merge=True)
    return jsonify({'success': True, 'data': {'uid': uid}})


@app.route('/api/web/sync/vehicle', methods=['POST'])
def sync_vehicle():
    """Upsert một vehicle vào Firestore. Auth: Firebase token hoặc X-Admin-Key."""
    try:
        uid, _email = _require_user_or_admin()
    except ValueError as e:
        return jsonify({'success': False, 'error': str(e)}), 401

    if not _fs():
        return jsonify({'success': False, 'error': 'Firestore không khả dụng'}), 503

    body = request.get_json(silent=True)
    if not isinstance(body, dict):
        return jsonify({'success': False, 'error': 'JSON object bắt buộc'}), 400
    vehicle_id = body.get('vehicleId') or body.get('id')
    if not valid_document_id(vehicle_id):
        return jsonify({'success': False, 'error': 'vehicleId bắt buộc'}), 400

    existing = _fs().collection('Vehicles').document(vehicle_id).get()
    if not existing.exists:
        return jsonify({
            'success': False,
            'error': 'Create vehicles with POST /api/user/vehicles and a published catalogId.',
        }), 409
    current = existing.to_dict() or {}
    if current.get('ownerUid') != uid:
        return jsonify({'success': False, 'error': 'Không có quyền đồng bộ xe này'}), 403
    payload = {
        key: value for key, value in body.items()
        if key in PERSONAL_VEHICLE_FIELDS
    }
    payload['ownerUid'] = uid
    payload['vehicleId'] = vehicle_id
    payload['source'] = current.get('source', 'catalog_api')
    payload['syncedAt'] = datetime.now(timezone.utc).isoformat()
    payload['updatedAt'] = _utcnow()

    try:
        commit_owned_writes(_fs(), [('Vehicles', vehicle_id, payload)], uid)
    except PermissionError:
        return jsonify({'success': False, 'error': 'Không có quyền đồng bộ xe này'}), 403
    except ValueError as exc:
        return jsonify({'success': False, 'error': str(exc)}), 400
    except Exception:
        return jsonify({'success': False, 'error': 'Chưa đồng bộ được xe. Hãy thử lại sau.'}), 503
    return jsonify({'success': True, 'data': {'vehicleId': vehicle_id}})


@app.route('/api/web/sync/full', methods=['POST'])
def sync_full():
    """
    Full snapshot sync từ app lên Firestore.
    Payload: { profile?, vehicles?, chargeLogs?, tripLogs?, maintenance?, chargeSamples? }
    Auth: Firebase token hoặc X-Admin-Key.
    """
    try:
        uid, email = _require_user_or_admin()
    except ValueError as e:
        return jsonify({'success': False, 'error': str(e)}), 401

    if not _fs():
        return jsonify({'success': False, 'error': 'Firestore không khả dụng'}), 503

    body = request.get_json(silent=True)
    if not isinstance(body, dict):
        return jsonify({'success': False, 'error': 'JSON object bắt buộc'}), 400
    stats: dict = {}
    writes = []
    now_iso = datetime.now(timezone.utc).isoformat()

    # Upsert profile (whitelisted to prevent injecting accountStatus, role, quota, onboarding)
    if 'profile' in body:
        if not isinstance(body['profile'], dict):
            return jsonify({'success': False, 'error': 'profile phải là object'}), 400
        raw_profile = dict(body['profile'])
        profile = {k: v for k, v in raw_profile.items() if k in _SYNC_PROFILE_FIELDS}
        profile['ownerUid'] = uid
        profile.setdefault('email', email)
        profile['syncedAt'] = now_iso
        writes.append(('users', uid, profile))
        stats['profile'] = 'synced'

    # Upsert collections
    collection_keys = ['vehicles', 'chargeLogs', 'tripLogs', 'maintenance', 'chargeSamples', 'telemetry']
    for key in collection_keys:
        items = body.get(key, [])
        if not isinstance(items, list) or any(not isinstance(item, dict) for item in items):
            return jsonify({'success': False, 'error': f'{key} phải là danh sách object'}), 400
        if not items:
            continue
        col_name = _STANDARD_COLLECTIONS[key]
        id_field = 'vehicleId' if key == 'vehicles' else 'id'
        count = 0
        for item in items:
            item = dict(item)
            if key == 'vehicles':
                candidate_id = item.get('vehicleId') or item.get('id')
                if not valid_document_id(candidate_id):
                    return jsonify({'success': False, 'error': 'vehicleId bắt buộc'}), 400
                existing_vehicle = _fs().collection('Vehicles').document(str(candidate_id)).get()
                if not existing_vehicle.exists:
                    return jsonify({
                        'success': False,
                        'error': 'Vehicles must be created from the published catalog.',
                    }), 409
                current_vehicle = existing_vehicle.to_dict() or {}
                if current_vehicle.get('ownerUid') != uid:
                    return jsonify({'success': False, 'error': 'Không có quyền đồng bộ xe này'}), 403
                item = {
                    field: value for field, value in item.items()
                    if field in PERSONAL_VEHICLE_FIELDS
                }
                item['vehicleId'] = str(candidate_id)
                item['source'] = current_vehicle.get('source', 'catalog_api')
            item['ownerUid'] = uid
            item['syncedAt'] = now_iso
            item.setdefault('source', 'flutter_app')
            if key == 'telemetry':
                try:
                    item = normalize_telemetry(item, default_source='manual_entry')
                except TelemetryValidationError as exc:
                    return jsonify({'success': False, 'error': f'telemetry không hợp lệ: {exc}'}), 400
                item['ownerUid'] = uid
                item['syncedAt'] = now_iso
            if key == 'vehicles':
                item['updatedAt'] = now_iso
            else:
                item = _ensure_schema(item, col_name)
            doc_id = item.get(id_field) or item.get('id')
            if doc_id:
                writes.append((col_name, str(doc_id), item))
            else:
                if key == 'vehicles':
                    return jsonify({'success': False, 'error': 'vehicleId bắt buộc'}), 400
                return jsonify({'success': False, 'error': f'{key}: id ổn định bắt buộc để tránh ghi trùng khi retry'}), 400
            count += 1
        stats[key] = count

    try:
        commit_owned_writes(_fs(), writes, uid)
    except PermissionError:
        return jsonify({'success': False, 'error': 'Không có quyền đồng bộ bản ghi hoặc xe liên quan'}), 403
    except ValueError as exc:
        return jsonify({'success': False, 'error': str(exc)}), 400
    except Exception:
        return jsonify({'success': False, 'error': 'Chưa đồng bộ được dữ liệu. Hãy thử lại sau.'}), 503
    return jsonify({'success': True, 'data': {'uid': uid, 'synced': stats, 'syncedAt': now_iso}})


@app.route('/api/user/sync/overview', methods=['GET'])
def sync_overview():
    """
    Bootstrap snapshot cho app: profile + vehicles + recent logs.
    Auth: Firebase token hoặc X-Admin-Key.
    """
    try:
        uid, _email = _require_user_or_admin()
    except ValueError as e:
        return jsonify({'success': False, 'error': str(e)}), 401

    if not _fs():
        return jsonify({'success': False, 'error': 'Firestore không khả dụng'}), 503

    limit = int(request.args.get('limit', 20))

    # Profile
    profile = {}
    try:
        doc = _fs().collection('users').document(uid).get()
        if doc.exists:
            profile = _doc_to_json(doc, 'uid')
    except Exception:
        pass

    # Vehicles
    vehicles = []
    try:
        docs = _fs().collection('Vehicles').where('ownerUid', '==', uid).stream()
        vehicles = [_doc_to_json(d, 'vehicleId') for d in docs]
    except Exception:
        pass

    # Recent charge logs
    charge_logs = []
    try:
        docs = (_fs().collection('ChargeLogs')
                .where('ownerUid', '==', uid)
                .order_by('createdAt', direction='DESCENDING')
                .limit(limit).stream())
        charge_logs = [_doc_to_json(d, 'id') for d in docs]
    except Exception:
        pass

    # Recent trip logs
    trip_logs = []
    try:
        docs = (_fs().collection('TripLogs')
                .where('ownerUid', '==', uid)
                .order_by('createdAt', direction='DESCENDING')
                .limit(limit).stream())
        trip_logs = [_doc_to_json(d, 'id') for d in docs]
    except Exception:
        pass

    # Maintenance tasks
    maintenance = []
    try:
        docs = _fs().collection('MaintenanceTasks').where('ownerUid', '==', uid).stream()
        maintenance = [_doc_to_json(d, 'id') for d in docs]
    except Exception:
        pass

    return jsonify({
        'success': True,
        'data': {
            'uid': uid,
            'profile': profile,
            'vehicles': vehicles,
            'chargeLogs': charge_logs,
            'tripLogs': trip_logs,
            'maintenance': maintenance,
            'retrievedAt': datetime.now(timezone.utc).isoformat(),
        }
    })


# ═══════════════════════════════════════════════════════════════
# ADMIN MIGRATION (mục 4 plan — gọi thủ công 1 lần)
# ═══════════════════════════════════════════════════════════════

_MIGRATION_MAP = {
    'vehicles':     'Vehicles',
    'charge_logs':  'ChargeLogs',
    'trip_logs':    'TripLogs',
    'maintenance_tasks': 'MaintenanceTasks',
    'charge_samples': 'ChargeSamples',
    'telemetry_points': 'TelemetryPoints',
}


@app.route('/api/admin/migrate', methods=['POST'])
@require_admin
def admin_migrate_collections():
    """
    Migration một lần: copy dữ liệu từ collection lowercase sang collection chuẩn (PascalCase).
    Không xóa collection cũ — an toàn, idempotent.
    """
    if not _fs():
        return jsonify({'success': False, 'error': 'Firestore không khả dụng'}), 503

    dry_run = request.args.get('dry_run', 'false').lower() == 'true'
    stats: dict = {}

    for old_col, new_col in _MIGRATION_MAP.items():
        try:
            docs = list(_fs().collection(old_col).stream())
            count = 0
            for doc in docs:
                data = doc.to_dict() or {}
                data.setdefault('source', 'migrated')
                data.setdefault('migratedAt', datetime.now(timezone.utc).isoformat())
                data = _ensure_schema(data, new_col)
                if not dry_run:
                    _fs().collection(new_col).document(doc.id).set(data, merge=True)
                count += 1
            stats[old_col] = {'migrated': count, 'target': new_col}
        except Exception as exc:
            stats[old_col] = {'error': str(exc)}

    return jsonify({
        'success': True,
        'data': {
            'dryRun': dry_run,
            'stats': stats,
            'migratedAt': datetime.now(timezone.utc).isoformat(),
        }
    })


# ═══════════════════════════════════════════════════════════════
# APP CONFIG & UPDATE ENDPOINT
# ═══════════════════════════════════════════════════════════════

_APP_DIR = os.path.dirname(os.path.abspath(__file__))
_APK_DIR = os.environ.get('APK_DIR', os.path.join(_APP_DIR, 'apk'))
os.makedirs(_APK_DIR, exist_ok=True)
# Lưu config cùng volume APK để không mất sau mỗi lần rebuild container.
_APP_CONFIG_FILE = os.environ.get(
    'APP_CONFIG_FILE', os.path.join(_APK_DIR, 'app_config.json')
)

def _load_app_config() -> dict:
    """Đọc app_config.json, trả default nếu không tồn tại."""
    default = {
        'latestVersion': '1.0.0',
        'latestBuild': 1,
        'forceUpdate': False,
        'minSupportedBuild': 1,
        'releaseChannel': 'apk',  # apk | shorebird
        'remindLaterHours': 6,
        'apkUrl': '',
        'releaseNotes': '',
        # iOS/TestFlight delivery is URL-only; never serve an APK to iOS.
        'iosLatestVersion': '',
        'iosLatestBuild': 0,
        'iosMinSupportedBuild': 0,
        'iosReleaseNotes': '',
        'iosStoreUrl': '',
        'features': {},
    }
    try:
        if os.path.exists(_APP_CONFIG_FILE):
            # utf-8-sig accepts both normal UTF-8 and legacy PowerShell files
            # that were written with a BOM.
            with open(_APP_CONFIG_FILE, 'r', encoding='utf-8-sig') as f:
                data = json.load(f)
                return {**default, **data}
    except Exception:
        pass
    return default


@app.route('/api/app/config', methods=['GET'])
def app_config():
    """
    Trả về version mới nhất + remote config + APK download URL.
    Public endpoint — không cần auth.
    """
    cfg = _load_app_config()
    return jsonify({'success': True, 'data': cfg})


@app.route('/api/app/config', methods=['POST'])
@require_admin
def update_app_config():
    """Cập nhật app_config.json. Auth: admin only."""
    body = request.get_json() or {}
    cfg = _load_app_config()
    cfg.update(body)
    try:
        with open(_APP_CONFIG_FILE, 'w', encoding='utf-8') as f:
            json.dump(cfg, f, ensure_ascii=False, indent=2)
        return jsonify({'success': True, 'data': cfg})
    except Exception as e:
        return _internal_error(e)


@app.route('/api/app/download', methods=['GET'])
def app_download():
    """Redirect tải APK mới nhất."""
    cfg = _load_app_config()
    apk_url = cfg.get('apkUrl', '')
    if not apk_url:
        return jsonify({'success': False, 'error': 'APK chưa được cấu hình'}), 404
    if apk_url.startswith('http'):
        return redirect(apk_url)
    apk_path = os.path.join(_APK_DIR, os.path.basename(apk_url))
    if not os.path.exists(apk_path):
        return jsonify({'success': False, 'error': 'File APK không tồn tại trên server'}), 404
    return send_file(apk_path, as_attachment=True,
                     download_name=os.path.basename(apk_path),
                     mimetype='application/vnd.android.package-archive')


# ═══════════════════════════════════════════════════════════════
# RUN
# ═══════════════════════════════════════════════════════════════
def _billing_user_lookup(query):
    """Portal search: an email or a UID → the Firebase account."""
    if _firebase_auth is None:
        return {'uid': query, 'email': None, 'displayName': None}
    try:
        record = (_firebase_auth.get_user_by_email(query) if '@' in query
                  else _firebase_auth.get_user(query))
    except Exception:
        return None
    return {'uid': record.uid, 'email': record.email, 'displayName': record.display_name}


def _register_billing():
    """Pinova Premium (QA 135): plans, gates, promo codes."""
    from billing.entitlements import EntitlementService
    from billing.promos import PromoService
    from billing.routes import create_billing_blueprint

    from billing.momo import MomoClient
    from billing.payments import PaymentService

    db = _firestore_db if _firebase_available else None
    entitlements = EntitlementService(db)
    promos = PromoService(db)
    # QA 145: MoMo for the APK build; closed until PAYMENTS_ENABLED and the
    # MOMO_* secrets are set.
    payments = PaymentService(entitlements=entitlements, promos=promos, momo=MomoClient.from_env(),
                              db=db, audit=_audit)
    app.register_blueprint(create_billing_blueprint(
        entitlements=entitlements, promos=promos, auth_resolver=_verify_token,
        require_admin=require_admin, audit=_audit, user_lookup=_billing_user_lookup,
        payments=payments,
        accounts_total=(lambda: len(_list_auth_users())) if _firebase_auth is not None else None,
    ))
    app.extensions['billing'] = entitlements


_register_billing()


def _register_support():
    """Help for every plan (QA 135): tickets, admin email, replies."""
    from assistant.quota import DailyQuota
    from shelly.azure_dispatch import configured_store
    from shelly.push_notifications import send_user_push, write_notice
    from support.mailer import SupportMailer
    from support.routes import create_support_blueprint
    from support.tickets import SupportService

    db = _firestore_db if _firebase_available else None

    def notify(uid, ticket_id, title, message):
        if db is not None:
            write_notice(db, uid, notice_id=f'support_{ticket_id}', title=title, message=message,
                         action_target=f'/support?ticketId={ticket_id}',
                         payload={'ticketId': ticket_id})
        send_user_push(uid, title=title, body=message,
                       data={'event': 'support_reply', 'ticketId': ticket_id, 'route': 'support'},
                       db=db, messaging=_firebase_messaging, local_tokens=_local_push_tokens)

    try:
        store = configured_store()
    except Exception:
        store = None
    billing = app.extensions.get('billing')
    service = SupportService(
        db, mailer=SupportMailer(), notifier=notify,
        quota=DailyQuota(store, limit=5, partition='supportQuota'),
        portal_url=os.environ.get('PORTAL_URL', ''),
    )
    app.register_blueprint(create_support_blueprint(
        service=service, auth_resolver=_verify_token, require_admin=require_admin,
        tier_of=(billing.tier if billing is not None else None), audit=_audit,
    ))
    app.extensions['support'] = service


_register_support()


def _plan_limit(uid, name, fallback):
    billing = app.extensions.get('billing')
    if billing is None:
        return fallback
    value = billing.limit(uid, name)
    return fallback if value is None else value


def _register_smart_charge_cloud_first():
    """Register modular Smart Charge API after AI/Firebase dependencies exist."""
    from shelly.crypto import verify_shelly_trust
    from shelly.providers import (
        FakeShellyProvider,
        IntegratorShellyProvider,
        LegacyCloudControlProvider,
        VaultCloudControlProvider,
        ProviderError,
    )
    from shelly.repositories import SmartChargeRepository
    from shelly.routes import create_blueprint
    from shelly.service import SmartChargeError, SmartChargeService

    repository = SmartChargeRepository(_firestore_db)
    provider_name = os.environ.get('SHELLY_PROVIDER', 'vault_cloud').strip().lower()
    try:
        if provider_name == 'fake':
            provider = FakeShellyProvider()
        elif provider_name == 'legacy':
            provider = LegacyCloudControlProvider()
        elif provider_name == 'vault_cloud':
            provider = VaultCloudControlProvider(repository)
        else:
            provider = IntegratorShellyProvider()
    except ProviderError as exc:
        print(f'⚠ Smart Charge provider disabled: {exc.code}')
        provider = IntegratorShellyProvider()

    def predictor(payload):
        current = float(payload.get('currentSoc', 20))
        target = float(payload.get('targetSoc', 80))
        ambient = float(payload.get('ambientTempC', 25))
        capacity_raw = payload.get('estimatedCapacityWh', payload.get('batteryCapacityWh'))
        capacity = float(capacity_raw or 0)
        ai_result, ai_success = _ai_predict_charging_time(current, target, ambient)
        heuristic = None
        if capacity > 0:
            heuristic = _heuristic_predict_charging_time(
                current,
                target,
                float(payload.get('batteryHealth', 100)),
                ambient,
                payload.get('chargingMode', 'standard'),
                capacity,
            )
        if ai_success and heuristic is not None:
            result, source = _guardrail_check(ai_result, heuristic, current, target)
        elif ai_success:
            result, source = ai_result, 'ai_model'
        elif heuristic is not None:
            result, source = heuristic, 'heuristic_fallback'
        else:
            raise SmartChargeError(
                'predictionUnavailable',
                'Model AI tạm thời không khả dụng và xe chưa có dữ liệu dung lượng pin.',
                503,
            )
        warnings = list(result.get('warnings') or ([] if source == 'ai_model' else [f'Đang dùng nguồn dự phòng: {source}']))
        if capacity <= 0:
            warnings.append('Chưa có dung lượng pin; các chỉ số Wh/SOC sau sạc sẽ để trống.')
        return {
            'predictedDurationSeconds': int(round(float(result['predictedDurationSec']))),
            'predictedMinutes': float(result['predictedDurationMin']),
            'modelSource': source,
            'modelKey': 'charging_time',
            'modelVersion': str(result.get('modelVersion') or ('heuristic-v1' if source != 'ai_model' else 'unknown')),
            'runtimeHealth': 'loaded' if source == 'ai_model' else 'fallback',
            'confidence': result.get('confidence', 70),
            'warnings': warnings,
            'fallbackReason': None if source == 'ai_model' else source,
            'analyzedAt': _utcnow(),
            'aiChargeEligible': source == 'ai_model',
        }

    # Task 126: previews use shelly.charge_model (physics + what this
    # vehicle learned from confirmed battery readings). The legacy global AI
    # predictor above stays only for the admin model lab.
    service = SmartChargeService(
        repository,
        provider,
        None,
        push_notifier=send_smart_charge_push,
    )
    app.register_blueprint(create_blueprint(
        service,
        repository,
        _verify_token,
        trust_verifier=verify_shelly_trust,
        dev_admin_allowed=_dev_admin_allowed,
    ))
    # QA 135: Premium gates (target charging, target edit, training).
    service.entitlements = app.extensions.get('billing')

    def night_alert(uid, *, title, body):
        from shelly.push_notifications import send_user_push
        # QA 138: not a safety event, so no alarm channel.
        send_user_push(uid, title=title, body=body, data={'event': 'night_alert'},
                       db=_firestore_db if _firebase_available else None, messaging=_firebase_messaging,
                       local_tokens=_local_push_tokens)

    service.night_alert = night_alert

    def anomaly_alert(uid, *, session_id, vehicle_id, event):
        from shelly.push_notifications import send_anomaly_push
        send_anomaly_push(uid, session_id=session_id, vehicle_id=vehicle_id, event=event,
                          db=_firestore_db if _firebase_available else None, messaging=_firebase_messaging,
                          local_tokens=_local_push_tokens)

    service.anomaly_alert = anomaly_alert  # QA 167
    app.extensions['smart_charge_service'] = service
    print(f'✅ Smart Charge Cloud-First provider: {provider.name}')


_register_smart_charge_cloud_first()


def _register_assistant():
    """BatteryBot v2 (Task 124): Gemini via this API, knowledge, memory."""
    from assistant.engine import AssistantEngine
    from assistant.gemini import GeminiClient
    from assistant.knowledge import KnowledgeBase
    from assistant.memory import AssistantMemory
    from assistant.quota import DailyQuota
    from assistant.routes import create_assistant_blueprint
    from shelly.azure_dispatch import configured_store

    db = _firestore_db if _firebase_available else None
    service = app.extensions.get('smart_charge_service')
    repository = getattr(service, 'repository', None)
    billing = app.extensions.get('billing')

    def live_reader(uid, vehicle_id):
        return service.live(uid, vehicle_id)

    def history_reader(uid, vehicle_id, limit):
        items, _cursor = repository.history_page(uid, limit, None, None, vehicle_id)
        return [item.to_dict() for item in items]

    knowledge = KnowledgeBase(db)
    memory = AssistantMemory(db)
    # QA 163: Mẹo nhỏ, for the app's screen and Pinova Bot.
    from assistant.tips import TipStore
    tips = TipStore(db)
    try:
        store = configured_store()
    except Exception:
        store = None
    def charge_estimator(uid, vehicle_id, current, target, history_power_w):
        return service.estimate_charge(uid, vehicle_id, current, target, history_power_w)

    def trip_params_reader(uid, vehicle_id):
        params = service.current_trip_params(uid, vehicle_id)
        return params.to_dict() if params else None

    from assistant.routing import OsmRouter
    from assistant.trip_routes import create_trip_route_blueprint

    # One router (spacing + cache) for Pinova Bot and, QA 138, the trip planner.
    router = OsmRouter()
    app.register_blueprint(create_trip_route_blueprint(
        router=router, auth_resolver=_verify_token, entitlements=app.extensions.get('billing')))

    from assistant.config_store import PinovaConfigStore
    from assistant.care_tools import maintenance_reader, monitor_reader

    engine = AssistantEngine(
        gemini=GeminiClient(), knowledge=knowledge, memory=memory,
        # QA 172 (GĐ5): versions, kill switch and the question queue in
        # Firestore, read by every API replica (it was a file per container).
        config_store=PinovaConfigStore(db),
        live_reader=live_reader if service else None,
        history_reader=history_reader if repository else None,
        # Task 126: trip estimates (OpenStreetMap) and learned charge times.
        router=router,
        charge_estimator=charge_estimator if service else None,
        trip_params_reader=trip_params_reader if service else None,
        entitlements=app.extensions.get('billing'),
        # QA 135: % pin chai and the night plan for Pinova Bot.
        health_reader=service.battery_health if service else None,
        night_reader=service.night_plan if service else None,
        tips=tips,
        # QA 172 GĐ4: Giám sát sạc and Bảo dưỡng of the owner's own vehicle.
        monitor_reader=monitor_reader(service) if service else None,
        maintenance_reader=maintenance_reader(db, repository.vehicle_for_owner) if repository else None,
    )
    app.register_blueprint(create_assistant_blueprint(
        engine=engine, memory=memory, knowledge=knowledge, tips=tips,
        # QA 135: Free 10 / Pro 30 / Ultra 100 messages a day.
        quota=DailyQuota(store, limit_for=(lambda uid: billing.limit(uid, 'assistant_daily'))
                         if billing is not None else None),
        auth_resolver=_verify_token, require_admin=require_admin, db=db, audit=_audit,
        # QA 164: a photo to Pinova Bot uses the same AI photos as the scan.
        image_quota=DailyQuota(store, limit=5, partition='scanAiQuota',
                               limit_for=(lambda uid: billing.limit(uid, 'scan_ai_daily'))
                               if billing is not None else None),
    ))
    app.extensions['assistant_engine'] = engine


_register_assistant()


def _register_scan():
    """Dashboard photo reading with Gemini (QA 135): the phone's fallback."""
    from assistant.gemini import GeminiClient
    from assistant.quota import DailyQuota
    from scan.reader import DashboardImageReader
    from scan.routes import create_scan_blueprint
    from shelly.azure_dispatch import configured_store

    try:
        store = configured_store()
    except Exception:
        store = None
    billing = app.extensions.get('billing')
    from scan.model_registry import ScanModelRegistry, configured_model_store
    from scan.model_routes import create_scan_model_blueprint
    from scan.model_stats import ScanModelStats

    # The owner's dashboard detector versions (ONNX here, TFLite on phones).
    registry = ScanModelRegistry(lambda: _firestore_db if _firebase_available else None,
                                 configured_model_store())
    app.extensions['scan_models'] = registry
    app.register_blueprint(create_scan_model_blueprint(
        registry=registry, auth_resolver=_verify_token, require_admin=require_admin, audit=_audit,
        stats=ScanModelStats(lambda: _firestore_db if _firebase_available else None),
    ))
    app.register_blueprint(create_scan_blueprint(
        detector_getter=registry.detector,
        reader=DashboardImageReader(GeminiClient(timeout=15.0)),
        # Free 5 / Pro 30 / Ultra 100 images a day.
        quota=DailyQuota(store, limit=5, partition='scanAiQuota',
                         limit_for=(lambda uid: billing.limit(uid, 'scan_ai_daily'))
                         if billing is not None else None),
        auth_resolver=_verify_token,
    ))


_register_scan()

# Catalog routes receive narrow dependencies after auth and Firestore helpers
# have been initialized. This keeps the catalog module independently testable.
app.register_blueprint(create_catalog_blueprint(
    require_admin=require_admin,
    require_auth=require_auth,
    get_db=_fs,
    audit=_audit,
))


if __name__ == '__main__':
    print('\n⚡ VinFast Battery — Unified API Server v4.1')
    print('📡 Endpoints:')
    print('   Auth:   GET /api/auth/me, POST /api/auth/set-admin')
    print('   User:   GET /api/user/vehicles|charge-logs|trip-logs|maintenance')
    print('   Admin:  CRUD /api/admin/<entity>, /api/admin/users, /api/admin/audit-logs')
    print('   Export: GET /api/admin/export?entity=&format=json|csv')
    print('   Import: POST /api/admin/import?entity=&mode=upsert')
    print('   AI:     /api/ai/predict-degradation|predict-consumption|analyze-patterns|train-vehicle-profile')
    print('   Admin AI: /api/admin/ai/normalize-dataset|train|test')
    print('   SOC:    /api/soc/predict|status|history  (proxy → AI server)')
    print('   Models: GET/POST /api/admin/ai/models[/upload|/rollback|/<ver>]')
    print('   Trip:   /api/trip/predict|history')
    print('   Sync:   /api/web/sync/battery-state|trip-prediction|user|vehicle|full, POST /api/telemetry')
    print('   SyncRd: GET /api/user/sync/overview')
    print('   UserAI: GET /api/user/ai/models, GET .../download, POST .../predict')
    print('   Migrate: POST /api/admin/migrate[?dry_run=true]')
    print(f'   AI server URL: {AI_SERVER_URL}')
    print(f'   Consumption model: {_consumption_model_status}')
    print(f'🌐 http://localhost:5000\n')
    debug_mode = os.environ.get('FLASK_DEBUG', '0').lower() in ('1', 'true', 'yes')
    use_reloader = os.environ.get('FLASK_USE_RELOADER', '0').lower() in ('1', 'true', 'yes')
    app.run(debug=debug_mode, use_reloader=use_reloader, host='0.0.0.0', port=5000)

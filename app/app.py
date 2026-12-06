"""
Minimal social-media REST backend for the Cloud Run lab.

  POST /login              {"username", "password"}  -> {"token"}
  POST /images             multipart: file=<image>, caption=<text>   (JWT)
  GET  /images             list all images, newest first             (JWT)
  GET  /images/<id>        raw image bytes, streamed from GCS        (JWT)

Lab shortcuts (NOT production practice): plaintext hardcoded passwords,
hardcoded default secrets, tables created at startup.
"""
import datetime
import os
import uuid
from contextlib import contextmanager
from functools import wraps

import jwt
import psycopg2
import psycopg2.extras
from flask import Flask, Response, g, jsonify, request
from google.cloud import storage

# ---------------------------------------------------------------------------
# Config (Terraform sets these as Cloud Run env vars)
# ---------------------------------------------------------------------------
DB_NAME = os.environ.get("DB_NAME", "social")
DB_USER = os.environ.get("DB_USER", "app")
DB_PASS = os.environ.get("DB_PASS", "app-password-123")
# Locally: "localhost". On Cloud Run: "/cloudsql/<project>:<region>:<instance>"
# (psycopg2 treats a host starting with "/" as a Unix socket directory).
DB_HOST = os.environ.get("DB_HOST", "localhost")
BUCKET_NAME = os.environ.get("BUCKET_NAME")
JWT_SECRET = os.environ.get("JWT_SECRET", "local-dev-jwt-secret-please-change-me")
JWT_TTL_HOURS = 12

app = Flask(__name__)
app.config["MAX_CONTENT_LENGTH"] = 10 * 1024 * 1024  # 10 MB uploads (Cloud Run caps requests at 32 MB)

_storage_client = None


def bucket():
    global _storage_client
    if not BUCKET_NAME:
        raise RuntimeError("BUCKET_NAME environment variable is not set")
    if _storage_client is None:
        # On Cloud Run this authenticates as the service's service account automatically.
        _storage_client = storage.Client()
    return _storage_client.bucket(BUCKET_NAME)


@contextmanager
def db_cursor():
    """Open a connection, yield a cursor, commit on success / rollback on error, always close.
    (A connection per request keeps the lab simple; real apps use a pool.)"""
    conn = psycopg2.connect(
        dbname=DB_NAME, user=DB_USER, password=DB_PASS, host=DB_HOST,
        cursor_factory=psycopg2.extras.RealDictCursor,
    )
    try:
        with conn, conn.cursor() as cur:
            yield cur
    finally:
        conn.close()


# ---------------------------------------------------------------------------
# Schema + seed data
# ---------------------------------------------------------------------------
SCHEMA = """
CREATE TABLE IF NOT EXISTS users (
    id       SERIAL PRIMARY KEY,
    username TEXT UNIQUE NOT NULL,
    password TEXT NOT NULL              -- plaintext on purpose: lab only!
);

CREATE TABLE IF NOT EXISTS images (
    id           SERIAL PRIMARY KEY,
    user_id      INTEGER NOT NULL REFERENCES users(id),
    gcs_path     TEXT NOT NULL,
    content_type TEXT NOT NULL,
    caption      TEXT,
    created_at   TIMESTAMPTZ NOT NULL DEFAULT now()
);

INSERT INTO users (username, password) VALUES
    ('alice', 'alice123'),
    ('bob',   'bob123')
ON CONFLICT (username) DO NOTHING;
"""


def init_db():
    with db_cursor() as cur:
        # Several workers/instances may boot at once; serialize the DDL.
        cur.execute("SELECT pg_advisory_xact_lock(7374)")
        cur.execute(SCHEMA)


# ---------------------------------------------------------------------------
# JWT auth
# ---------------------------------------------------------------------------
def make_token(user):
    now = datetime.datetime.now(datetime.timezone.utc)
    payload = {
        "sub": str(user["id"]),
        "username": user["username"],
        "iat": now,
        "exp": now + datetime.timedelta(hours=JWT_TTL_HOURS),
    }
    return jwt.encode(payload, JWT_SECRET, algorithm="HS256")


def require_auth(fn):
    @wraps(fn)
    def wrapper(*args, **kwargs):
        header = request.headers.get("Authorization", "")
        if not header.startswith("Bearer "):
            return jsonify(error="missing Bearer token"), 401
        try:
            claims = jwt.decode(header[7:], JWT_SECRET, algorithms=["HS256"])
        except jwt.ExpiredSignatureError:
            return jsonify(error="token expired"), 401
        except jwt.InvalidTokenError:
            return jsonify(error="invalid token"), 401
        g.user_id = int(claims["sub"])
        g.username = claims["username"]
        return fn(*args, **kwargs)
    return wrapper


# ---------------------------------------------------------------------------
# Routes
# ---------------------------------------------------------------------------
@app.get("/")
def health():
    return jsonify(status="ok", service="social-api")


@app.post("/login")
def login():
    body = request.get_json(silent=True) or {}
    username, password = body.get("username"), body.get("password")
    if not username or not password:
        return jsonify(error="username and password required"), 400

    with db_cursor() as cur:
        cur.execute("SELECT id, username, password FROM users WHERE username = %s", (username,))
        user = cur.fetchone()

    if not user or user["password"] != password:
        return jsonify(error="invalid credentials"), 401
    return jsonify(token=make_token(user))


@app.post("/images")
@require_auth
def upload_image():
    f = request.files.get("file")
    if f is None or f.filename == "":
        return jsonify(error="multipart field 'file' is required"), 400
    if not (f.mimetype or "").startswith("image/"):
        return jsonify(error=f"not an image: {f.mimetype}"), 400

    ext = os.path.splitext(f.filename)[1].lower()
    gcs_path = f"images/{g.user_id}/{uuid.uuid4().hex}{ext}"
    bucket().blob(gcs_path).upload_from_file(f.stream, content_type=f.mimetype)

    with db_cursor() as cur:
        cur.execute(
            """INSERT INTO images (user_id, gcs_path, content_type, caption)
               VALUES (%s, %s, %s, %s)
               RETURNING id, gcs_path, content_type, caption, created_at""",
            (g.user_id, gcs_path, f.mimetype, request.form.get("caption")),
        )
        row = cur.fetchone()
    return jsonify(row), 201


@app.get("/images")
@require_auth
def list_images():
    with db_cursor() as cur:
        cur.execute(
            """SELECT i.id, u.username, i.caption, i.content_type, i.created_at
               FROM images i JOIN users u ON u.id = i.user_id
               ORDER BY i.created_at DESC
               LIMIT 100"""
        )
        rows = cur.fetchall()
    for r in rows:
        r["url"] = f"/images/{r['id']}"
    return jsonify(images=rows)


@app.get("/images/<int:image_id>")
@require_auth
def get_image(image_id):
    with db_cursor() as cur:
        cur.execute("SELECT gcs_path, content_type FROM images WHERE id = %s", (image_id,))
        row = cur.fetchone()
    if not row:
        return jsonify(error="not found"), 404
    data = bucket().blob(row["gcs_path"]).download_as_bytes()
    return Response(data, mimetype=row["content_type"])


# Create tables when the module is imported (by gunicorn or `python app.py`).
init_db()

if __name__ == "__main__":
    app.run(host="0.0.0.0", port=int(os.environ.get("PORT", 8080)), debug=True)

"""
pg-hello-py — Daari secrets-binding smoke test app.

A minimal FastAPI app that proves a Postgres-backed service binding made
its way into a running pod's environment via `c2a daari secrets bind`.

Required environment variables (all fail-fast at import time if missing):
    POSTGRES_HOST
    POSTGRES_USER
    POSTGRES_PASSWORD
    POSTGRES_DB
Optional:
    POSTGRES_PORT   (default: 5432)

Endpoints:
    GET /          simple HTML landing page linking to /db-check
    GET /db-check  opens a connection, runs SELECT 1, returns JSON
"""
import os
import sys
from datetime import datetime, timezone

from fastapi import FastAPI
from fastapi.responses import HTMLResponse, JSONResponse
import psycopg2

REQUIRED_ENV_VARS = (
    "POSTGRES_HOST",
    "POSTGRES_USER",
    "POSTGRES_PASSWORD",
    "POSTGRES_DB",
)


def _check_required_env() -> None:
    """Fail loudly (and immediately) if any required env var is missing.

    This is intentional: a silently-missing binding is exactly the bug
    class this demo app exists to surface (coordinator#187). Better to
    crash on boot with a clear message than to serve requests that will
    fail confusingly later at connection time.
    """
    missing = [name for name in REQUIRED_ENV_VARS if not os.environ.get(name)]
    if missing:
        sys.stderr.write(
            "FATAL: pg-hello-py is missing required environment variable(s): "
            f"{', '.join(missing)}\n"
            "These should come from a Daari service binding "
            "(see `c2a daari secrets bind`). Refusing to start.\n"
        )
        raise SystemExit(1)


_check_required_env()

POSTGRES_HOST = os.environ["POSTGRES_HOST"]
POSTGRES_PORT = os.environ.get("POSTGRES_PORT", "5432")
POSTGRES_USER = os.environ["POSTGRES_USER"]
POSTGRES_PASSWORD = os.environ["POSTGRES_PASSWORD"]
POSTGRES_DB = os.environ["POSTGRES_DB"]

app = FastAPI(title="pg-hello-py")


@app.get("/", response_class=HTMLResponse)
def root() -> str:
    return f"""<!doctype html>
<html>
  <head><title>pg-hello-py</title></head>
  <body style="font-family: sans-serif; max-width: 640px; margin: 4rem auto;">
    <h1>pg-hello-py</h1>
    <p>Daari secrets-binding smoke test app.</p>
    <p>Configured to talk to <code>{POSTGRES_HOST}:{POSTGRES_PORT}/{POSTGRES_DB}</code>.</p>
    <p><a href="/db-check">GET /db-check</a> &mdash; opens a connection and runs
       <code>SELECT 1</code>.</p>
  </body>
</html>
"""


@app.get("/db-check")
def db_check():
    try:
        conn = psycopg2.connect(
            host=POSTGRES_HOST,
            port=POSTGRES_PORT,
            user=POSTGRES_USER,
            password=POSTGRES_PASSWORD,
            dbname=POSTGRES_DB,
            connect_timeout=5,
        )
        with conn, conn.cursor() as cur:
            cur.execute("SELECT 1")
            cur.fetchone()
        conn.close()
        return JSONResponse({
            "ok": True,
            "dbTimestamp": datetime.now(timezone.utc).isoformat(),
            "host": POSTGRES_HOST,
            "db": POSTGRES_DB,
        })
    except Exception as e:  # noqa: BLE001 - deliberately broad: surface any failure as ok:false
        return JSONResponse({"ok": False, "error": str(e)}, status_code=500)

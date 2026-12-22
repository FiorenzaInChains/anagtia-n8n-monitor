"""Lightweight multi-host health & log agent for Anagtia V3 (zero external deps)."""

import hmac
import json
import os
import shutil
import subprocess
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

PORT = int(os.getenv("AGENT_PORT", "8080"))
DEFAULT_TOKEN = "change-me-in-production"
AGENT_TOKEN = os.getenv("AGENT_TOKEN", DEFAULT_TOKEN).strip()
AGENT_MODE = os.getenv("AGENT_MODE", "demo")  # 'demo' (safe local test) | 'systemd' (real Linux host)

# Strict allowlist prevents arbitrary command injection via query parameters
ALLOWED_SERVICES = {
    s.strip()
    for s in os.getenv("ALLOWED_SERVICES", "postgresql,nginx,redis,payments-worker").split(",")
    if s.strip()
}

# Realistic failure logs returned in demo mode so Ollama can analyze a real-looking crash
DEMO_FAILING_LOGS = [
    "2026-12-09T10:14:01Z ERROR [payments-worker] Failed to acquire DB connection from pool (timeout=5000ms)",
    "2026-12-09T10:14:06Z ERROR [payments-worker] psycopg2.OperationalError: connection to server at 10.0.2.15 port 5432 failed: Connection refused",
    "2026-12-09T10:14:07Z WARN  [payments-worker] Retry 3/3 failed - worker exiting with status 1",
    "2026-12-09T10:14:07Z CRIT  [systemd] payments-worker.service: Main process exited, code=exited, status=1/FAILURE",
]


def get_system_stats() -> dict:
    """Collect basic host disk and CPU load metrics."""
    total, used, _ = shutil.disk_usage("/")
    disk_pct = round((used / total) * 100, 1) if total else 0.0
    load_1m = round(os.getloadavg()[0], 2) if hasattr(os, "getloadavg") else 0.0
    return {"disk_used_pct": disk_pct, "load_avg_1m": load_1m}


def check_service(service_name: str) -> tuple[bool, str]:
    """Verify whether a service is active via systemd or demo simulation."""
    if AGENT_MODE == "systemd":
        try:
            proc = subprocess.run(
                ["systemctl", "is-active", service_name],
                capture_output=True,
                text=True,
                timeout=5,
            )
            is_up = proc.returncode == 0 and proc.stdout.strip() == "active"
            detail = proc.stdout.strip() or proc.stderr.strip() or f"exit={proc.returncode}"
            return is_up, detail
        except subprocess.TimeoutExpired:
            return False, "systemctl timed out after 5s"
        except FileNotFoundError:
            return False, "systemctl binary not found on host"

    if service_name == "payments-worker":
        return False, "Service inactive (exit code 1): DB connection refused on 10.0.2.15:5432"
    return True, "active"


def read_logs(service_name: str, lines: int) -> tuple[int, list[str]]:
    """Fetch recent log lines (clamped 5..100). Returns (http_status, log_lines)."""
    lines = max(5, min(lines, 100))
    if AGENT_MODE == "systemd":
        try:
            proc = subprocess.run(
                ["journalctl", "-u", service_name, "-n", str(lines), "--no-pager"],
                capture_output=True,
                text=True,
                timeout=5,
            )
            if proc.returncode != 0:
                err = proc.stderr.strip() or f"journalctl exited with status {proc.returncode}"
                return 500, [f"ERROR reading journalctl for {service_name}: {err}"]
            return 200, proc.stdout.splitlines()[-lines:]
        except subprocess.TimeoutExpired:
            return 504, [f"ERROR: journalctl timed out after 5s for {service_name}"]
        except FileNotFoundError:
            return 500, ["ERROR: journalctl binary not found on host"]

    if service_name == "payments-worker":
        return 200, DEMO_FAILING_LOGS[-lines:]
    return 200, [f"INFO [{service_name}] Service running normally."]


class AgentHandler(BaseHTTPRequestHandler):
    def _send_json(self, code: int, payload: dict):
        body = json.dumps(payload).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _is_authorized(self) -> bool:
        # Constant-time comparison avoids timing attacks on the Bearer token
        auth = self.headers.get("Authorization", "")
        return bool(AGENT_TOKEN) and hmac.compare_digest(auth, f"Bearer {AGENT_TOKEN}")

    def do_GET(self):
        if not self._is_authorized():
            return self._send_json(401, {"error": "Unauthorized"})

        parsed = urlparse(self.path)
        params = parse_qs(parsed.query)
        service_name = (params.get("service") or [""])[0].strip()

        if not service_name or service_name not in ALLOWED_SERVICES:
            return self._send_json(
                400,
                {"error": "Invalid or disallowed service", "allowed": sorted(ALLOWED_SERVICES)},
            )

        if parsed.path == "/health":
            is_up, detail = check_service(service_name)
            payload = {
                "service": service_name,
                "status": "up" if is_up else "down",
                "detail": detail,
                "system": get_system_stats(),
            }
            return self._send_json(200 if is_up else 503, payload)

        if parsed.path == "/logs":
            raw_lines = (params.get("lines") or ["30"])[0]
            try:
                lines = int(raw_lines)
            except ValueError:
                return self._send_json(400, {"error": "Invalid lines parameter"})

            status_code, log_lines = read_logs(service_name, lines)
            return self._send_json(
                status_code,
                {
                    "service": service_name,
                    "system": get_system_stats(),
                    "logs": "\n".join(log_lines),
                },
            )

        return self._send_json(404, {"error": "Endpoint not found"})

    def log_message(self, format, *args):
        return  # Silence default HTTP access logs


if __name__ == "__main__":
    # Fail fast in production mode if token is missing or still set to default
    if AGENT_MODE == "systemd" and (not AGENT_TOKEN or AGENT_TOKEN == DEFAULT_TOKEN):
        raise SystemExit("ERROR: Set a strong AGENT_TOKEN when AGENT_MODE=systemd.")

    server = ThreadingHTTPServer(("0.0.0.0", PORT), AgentHandler)
    print(f"Anagtia Agent listening on :{PORT} (mode={AGENT_MODE})")
    server.serve_forever()
# 🏢 Anagtia — Company Implementation Guide

This guide explains how an IT team or SMB can deploy **Anagtia** in a real production environment, covering edition selection, private networking, Linux `systemd` agent setup, notification permissions, read-only Grafana observability, and monitor self-health (*Dead Man's Switch*).

---

## 1. Choosing the Right Edition

| Company Profile | Recommended Edition | Why |
| :--- | :--- | :--- |
| **Small team / 5–25 web targets** | **V2.0 (Google Sheets)** | No database setup required; editable via spreadsheets in ~15 minutes. |
| **SMB / Mixed Linux + API fleet** | **V3.2 (PostgreSQL + Agent + AI + Grafana)** | No API rate limits, atomic state transitions, SLA latency history, multi-host Linux checks without root SSH, private local AI diagnostics, and read-only Grafana dashboards. |

---

## 2. Production Network Topology (V3.2)

1. **Private Control Plane:** Host n8n + PostgreSQL + Grafana on a dedicated VM (on-premise or Cloud VPS) behind a TLS reverse proxy (Nginx/Caddy/Traefik). Restrict access to the n8n UI (`5678`) and Grafana (`3000`) to **VPN/SSO only**.
2. **Mesh VPN / Private VPC:** Connect the n8n host and monitored internal servers over **WireGuard** or **Tailscale** (or VPC peering). Never expose `anagtia-agent` ports (`8080`) to the public internet.
3. **Firewall Whitelisting:** On each monitored Linux host, allow port `8080` **only** from the n8n server's private VPN IP.

---

## 3. Deploying `agent.py` on Real Linux Servers (`systemd`)

Instead of granting n8n `root` SSH access across your fleet, run `agent.py` as a restricted non-root `systemd` service in `AGENT_MODE=systemd`. *(Note: `agent.py` enforces a fail-fast startup check and refuses to start in `systemd` mode if `AGENT_TOKEN` is missing or left at the default placeholder).*

### Step A: Create a dedicated user with read-only journal access
```bash
sudo useradd --system --no-create-home --shell /usr/sbin/nologin anagtia
# Allow reading journalctl logs without root privileges:
sudo usermod -aG systemd-journal anagtia

sudo mkdir -p /opt/anagtia-agent
sudo cp v3-stack/agent/agent.py /opt/anagtia-agent/agent.py
sudo chown -R anagtia:anagtia /opt/anagtia-agent
```

### Step B: Create `/etc/systemd/system/anagtia-agent.service`
```ini
[Unit]
Description=Anagtia Lightweight Health & Log Agent
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=anagtia
Group=anagtia
SupplementaryGroups=systemd-journal
Environment="AGENT_MODE=systemd"
Environment="AGENT_PORT=8080"
Environment="AGENT_TOKEN=REPLACE_WITH_LONG_RANDOM_TOKEN"
Environment="ALLOWED_SERVICES=postgresql,nginx,redis"
ExecStart=/usr/bin/python3 /opt/anagtia-agent/agent.py
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
```

### Step C: Enable and verify
```bash
sudo systemctl daemon-reload
sudo systemctl enable --now anagtia-agent
sudo systemctl status anagtia-agent
```
In `anagtia.services` (PostgreSQL), add each host using its private VPN IP:
`http://10.10.0.12:8080/health?service=postgresql`

---

## 4. Configuring Integrations in n8n & Grafana

1. **PostgreSQL:** Run `v3-stack/init.sql` once, then connect the n8n PostgreSQL credential to your database.
2. **Header Auth (Agent):** Create an HTTP Header Auth credential (`Name: Authorization`, `Value: Bearer <AGENT_TOKEN>`).
3. **Slack App:** Create a Slack App with bot scope `chat:write`, install it to your workspace, and invite the bot (`/invite @Anagtia`) into every channel listed in `slack_channel` (e.g., `#ops-alerts`, `#ops-backend`, `#ops-dba`).
4. **SMTP:** Configure TLS/STARTTLS credentials (Microsoft 365, Google Workspace, Amazon SES, or internal Postfix) with valid SPF/DKIM records, and update `TEAM_ROUTING` in `BuildEmailDigest`.
5. **Local AI (Optional / GDPR-Safe):** Run Ollama (`llama3.2:3b` or `qwen2.5:7b`) on an internal host with 8–16 GB RAM so logs never leave your private network. To disable AI temporarily, toggle off `FilterRunAI` without affecting monitoring or alerts.
6. **Grafana Dashboard (Read-Only):** Rotate both `GRAFANA_ADMIN_PASSWORD` and the `anagtia_reader` PostgreSQL password (`ALTER ROLE anagtia_reader WITH PASSWORD '...';`) in `.env` before exposing Grafana over your internal VPN.

---

## 5. Production Best Practices

* **Dead Man's Switch ("Monitor the Monitor"):** If the VM running n8n goes down, no alerts will fire. Add a lightweight external heartbeat ping (e.g., Healthchecks.io or an external cron probe) triggered at the end of each n8n run—if n8n stops checking in for 15 minutes, the external service alerts your on-call team.
* **Database Backups:** Schedule daily `pg_dump` backups of the `anagtia` schema (and n8n's database) alongside a secure backup of `N8N_ENCRYPTION_KEY`.
* **Activate the Workflow:** Once credentials and tests pass, enable the workflow (**Active / Publish** in n8n) so the `Every5MinCheck` Cron runs autonomously.
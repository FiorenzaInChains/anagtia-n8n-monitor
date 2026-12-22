# 🐍 Project Anagtia - Service & Incident Monitor (n8n)

**Anagtia** is an open-source, multi-protocol monitoring and incident management framework built on **n8n**. It evolves across three progressive architectures:
* **V1.1:** Zero-dependency Proof of Concept (`HTTP` + Mock `SSH`).
* **V2.0:** Stateful incident & SLA monitor backed by **Google Sheets**, **Slack**, and **Email**.
* **V3.2:** Production-grade monitor backed by **PostgreSQL** (TTL lease locking and atomic stored functions), a hardened multi-threaded **Python agent**, recovery hysteresis, unified Slack threading, cached non-blocking **Ollama AI** root-cause analysis, and an auto-provisioned **Grafana** dashboard.

> **Official n8n Community Templates:** [Import Anagtia V2 (Google Sheets)](https://n8n.io/workflows/23494-monitor-http-and-ssh-services-with-retry-logic-and-email-digests/) · [Import Anagtia V3 (PostgreSQL + Local AI)](https://n8n.io/workflows/25534-monitor-incidents-and-send-alerts-with-postgresql-slack-and-ollama/)

> **Why "Anagtia"?**
> Named after the ancient Samnite goddess of healing and protection (whose sacred animal was the snake), *Anagtia* acts as the silent guardian of your IT infrastructure—monitoring services, filtering noise, and notifying the right teams before minor issues turn into prolonged outages.

---

## 📦 Versions: Which one should you use?

* **Just want to test the core routing & retry logic in 1 minute (zero setup)?** → Use **V1.1 (PoC)**.
* **Small team without Docker/Postgres looking for easy spreadsheet management?** → Use **V2.0 (Sheets Edition)**.
* **Production team needing PostgreSQL SLA metrics, multi-host Linux checks, local AI diagnostics, and Grafana?** → Use **V3.2 (Docker Stack)**.

| Feature | **V1.1 (PoC)** | **V2.0 (Sheets Edition)** | **V3.2 (PostgreSQL + AI + Grafana)** |
| :--- | :--- | :--- | :--- |
| **Workflow File** | [`anagtia_v1.1_workflow.json`](workflows/anagtia_v1.1_workflow.json) | [`anagtia_v2_workflow.json`](workflows/anagtia_v2_workflow.json) | [`anagtia_v3_workflow.json`](workflows/anagtia_v3_workflow.json) |
| **n8n Template** | *GitHub only (PoC)* | [Import V2 on n8n](https://n8n.io/workflows/23494-monitor-http-and-ssh-services-with-retry-logic-and-email-digests/) | [Import V3 on n8n](https://n8n.io/workflows/25534-monitor-incidents-and-send-alerts-with-postgresql-slack-and-ollama/) |
| **Dependencies** | None (out-of-the-box) | Google Sheets + Slack + SMTP (+ SSH) | Docker (`Postgres` + `Ollama` + `Agent` + `Grafana`) + Slack/SMTP |
| **Service Inventory** | Hardcoded in `ListProgram` | Google Sheet (`Services` tab) | PostgreSQL (`anagtia.services`) |
| **Checks Supported** | HTTP + Mock SSH | HTTP (`expected_text` + latency) + native SSH | HTTP (`expected_text` + `error.code`) + Multi-Host Threaded Agent (`/health`) |
| **Anti-Flapping & Locking** | Collective 60s wait | Collective 60s wait (`down` only) | Collective 60s wait + `first_failed_at` + **recovery hysteresis** + TTL lease lock |
| **State & SLA History** | Stateless | Stateful (`Services` + `Incident_Log`) | Atomic stored functions (`record_service_check`) + `check_metrics` + AI logs |
| **Alert Channels** | Team HTML Email Digest | Real-time Slack + Critical Email Digest | Unified **Slack `thread_ts`** (open/AI/reminder/recovery) + Critical Email |
| **AI & Observability** | None | None | Async **Ollama (`llama3.2:3b`)** + **7-day `ai_cache`** + **Grafana Dashboard** |

---

## 🚀 How Anagtia V3.2 Works

1. **Execution Lease Lock & Inventory (`Every5MinCheck` → `AcquireExecutionLock` → `LoadServicesFromPG`):**
   Runs every 5 minutes (`0 */5 * * * *`). Calls `anagtia.acquire_lock(...)` to reserve a 4-minute TTL lease in `anagtia.execution_locks` so overlapping runs exit cleanly (`LockBusySkipped`), then loads active targets from `anagtia.services`.
2. **Dual-Protocol Check (`ServiceLoop` → `PrepCheckTimer` → `RouteCheckType` → `RecordCheckResult`):**
   - **HTTP (`CheckHTTP`):** Captures full status codes (`neverError: true`), optional `expected_text` body matching, `error.code` + `error.message`, and latency in ms.
   - **Multi-Host Threaded Agent (`CheckAgent`):** Calls `agent.py` (`ThreadingHTTPServer`) over HTTP with Bearer token Header Auth, overcoming n8n's single-host static SSH credential limit.
   - Records `first_failed_at` **before** the 60s wait so SLA downtime calculations remain exact.
3. **Collective 60s Anti-Flap Retry (`FilterNeedsRetry` → `Wait60Sec` → `RetryLoop` → `MergeAllResults`):**
   Healthy and `degraded` targets skip via `SkipRetry`; only `down` targets share a single 60-second collective pause before re-verification.
4. **Atomic State Engine & Lock Release (`AtomicUpdateServiceState` → `DeriveActionFlags` → `ReleaseExecutionLock`):**
   Calls the atomic PostgreSQL stored function `anagtia.record_service_check(...)` (keeping row-level `FOR UPDATE` locking and transactional logic cleanly inside the database) to eliminate read-modify-write races:
   - `incident_opened` (`UP/DEGRADED → DOWN`): Opens incident, logs event, triggers immediate alert + async AI branch.
   - `suppressed_cooldown` / `incident_reminder` (`DOWN → DOWN`): Suppresses duplicates until `cooldown_minutes` elapses.
   - `recovering_pending` / `incident_resolved` (`DOWN → UP`): Requires `recovery_threshold` consecutive healthy checks before resolving and computing exact `downtime_minutes`.
   - `latency_degraded` (`UP → DEGRADED`): Warns on slow responses without triggering a `down` retry cycle.
   - Releases the lease via `anagtia.release_lock(...)` and persists time-series metrics (`SaveCheckMetric`) and SLA transitions (`AppendIncidentLog`).
5. **Unified Slack Threading & Cached Non-Blocking Ollama AI (`FilterNotify` & `FilterRunAI`):**
   - Alerts dispatch immediately (AI latency never blocks incident notifications).
   - `SaveSlackThreadTs` stores Slack's `ts` on `incident_opened` so reminders, recoveries, and AI diagnostics all reply inside the **same Slack thread** (`replyValues.thread_ts`).
   - On `incident_opened`, `AILoop` fetches sanitized agent `/logs` (or HTTP error excerpts), redacts tokens/passwords/emails (`BuildPromptAndSignature`), computes a normalized `error_signature`, and calls `anagtia.lookup_ai_cache(...)` (7-day TTL). **Cache HIT** reuses the stored diagnosis immediately (`hit_count + 1`); **Cache MISS** queries local **Ollama (`llama3.2:3b`)** with a 30s timeout, caches valid responses (`ShouldCacheAI` → `anagtia.save_ai_cache(...)`), updates `incident_log` via `anagtia.save_ai_analysis(...)`, and replies in Slack.

---

## 🐳 Quick Start (V3.2 Docker Stack)

A complete local/VPS stack is included in [`v3-stack/`](v3-stack):

1. **Configure environment variables:**
   ```bash
   cd v3-stack
   cp .env.v3.example .env
   ```
   Edit `.env` with a random `N8N_ENCRYPTION_KEY`, `POSTGRES_PASSWORD`, `ANAGTIA_AGENT_TOKEN`, and Grafana credentials (`GRAFANA_ADMIN_PASSWORD`, `GRAFANA_DB_PASSWORD`).

2. **Start PostgreSQL, n8n, Ollama, Python Agent, and Grafana:**
   ```bash
   docker compose up -d --build
   docker compose exec ollama ollama pull llama3.2:3b
   ```
   `init.sql` automatically creates the full `anagtia` schema (5 tables: `services`, `incident_log`, `check_metrics`, `execution_locks`, `ai_cache`, 6 atomic stored functions, and the read-only `anagtia_reader` role) and seeds 4 demo targets (`Company Website`, `Management API` HTTP 500, healthy `postgresql` agent, and failing `payments-worker` agent).
   *(Upgrading an existing V3.0 database? Run `v3-stack/migrations_v3_1.sql` and `v3-stack/migrations_grafana_reader.sql` once against Postgres).*

3. **Import & configure in n8n (`http://localhost:5678`):**
   - Import [`workflows/anagtia_v3_workflow.json`](workflows/anagtia_v3_workflow.json) (or from the [official n8n V3 template](https://n8n.io/workflows/25534-monitor-incidents-and-send-alerts-with-postgresql-slack-and-ollama/)).
   - Create one **PostgreSQL** credential (`host: postgres`, `db: n8n`, `user: n8n`, `port: 5432`) and assign it to the Postgres nodes.
   - Create one **Header Auth** credential (`Name: Authorization`, `Value: Bearer <ANAGTIA_AGENT_TOKEN>`) and assign it to `CheckAgent`, `CheckAgentRetry`, and `FetchAgentLogs`.
   - Connect **Slack** and **SMTP** credentials (or deactivate those 3 notification nodes temporarily for local AI/DB testing).

4. **Open Grafana (`http://localhost:3000`):**
   Log in with `GRAFANA_ADMIN_USER` / `GRAFANA_ADMIN_PASSWORD` from `.env`—the `Anagtia V3.1 — Service & AI Observability` dashboard opens automatically as the home screen.

---

## 🛠️ Setup Guide (V2 - Google Sheets Edition)

### 1. Create the Google Sheet (2 Tabs)
Ready-to-import CSV templates are provided in `docs/`:
1. Create a new Google Sheet.
2. Import [`docs/services_template.csv`](docs/services_template.csv) into a tab named **`Services`**.
3. Import [`docs/incident_log_template.csv`](docs/incident_log_template.csv) into a tab named **`Incident_Log`**.
4. Replace `YOUR_GOOGLE_SHEET_ID` in `LoadServices`, `UpdateServiceState`, and `AppendIncidentLog`, then connect Google Sheets OAuth2, Slack, SMTP, and (optional) SSH credentials.

*(Note: For V1 zero-dependency testing without any external credentials, import [`workflows/anagtia_v1.1_workflow.json`](workflows/anagtia_v1.1_workflow.json)).*

---

## ☁️ Cloud Deployment & Architecture Docs
* **Cloud & Hardening Guide:** See [Cloud Deployment Guide](docs/CLOUD_DEPLOYMENT.md) for Docker, PaaS persistence (`PostgreSQL` + `N8N_ENCRYPTION_KEY`), VPN setup, and least-privilege security.
* **Architecture & Trade-offs:** See [Architecture & Design Decisions](docs/DESIGN_DECISIONS.md) for the rationale behind V1 → V2 → V3.2.
* **Company Implementation Playbook:** See [Company Implementation Guide](docs/IMPLEMENTATION_GUIDE.md) for VPN topology, Linux `systemd` agent setup, Slack bot scopes, and Dead Man's Switch monitoring.

## 📊 Observability Dashboard (Grafana)
Anagtia V3.2 ships with an auto-provisioned **Grafana** dashboard (*Dashboard as Code* via `v3-stack/grafana/provisioning/`), backed by a dedicated **read-only** PostgreSQL role (`anagtia_reader`, `SELECT`-only access):
* **Live KPIs & Team Filter:** Dynamic `Team` dropdown (`All`, `backend`, `dba`, `web-ops`) filtering all 9 panels.
* **Telemetry & SLA:** Live service status, 24h uptime %, smooth latency time-series, and 7-day downtime per service.
* **AI Insights:** Recent incident log with **Ollama RCA** output and **`anagtia.ai_cache`** hit tracking.

## 🔮 Future Improvements
- **Controlled Auto-Remediation (V4):** Trigger safe runbooks (e.g., container/service restart with Circuit Breaker caps and multi-channel Slack/Teams/Discord/Email dispatching) via HMAC-signed agent endpoints.

## 📁 Repository Structure

```text
anagtia-n8n-monitor/
├── .gitignore
├── LICENSE
├── README.md
├── grafana_v3.png                       # Grafana observability dashboard screenshot
├── service.png                          # V1.1 workflow screenshot
├── service_v2.png                       # V2.0 workflow screenshot
├── service_v3.png                       # V3.1 workflow screenshot
├── docs/
│   ├── CLOUD_DEPLOYMENT.md              # Docker, PaaS, Kubernetes & hardening guide
│   ├── DESIGN_DECISIONS.md              # Architecture & V1 -> V2 -> V3.2 trade-offs
│   ├── IMPLEMENTATION_GUIDE.md          # Step-by-step company rollout & systemd setup
│   ├── incident_log_template.csv        # V2 Google Sheets template (Incident_Log)
│   └── services_template.csv            # V2 Google Sheets template (Services)
├── v3-stack/
│   ├── .env.v3.example                  # Sample environment variables for V3.2 + Grafana
│   ├── docker-compose.yml               # PostgreSQL + n8n + Ollama + Python Agent + Grafana
│   ├── init.sql                         # Full PostgreSQL schema, functions, seed & reader role
│   ├── migrations_v3_1.sql              # Incremental migration & functions for V3.0 -> V3.1
│   ├── migrations_grafana_reader.sql    # Read-only PostgreSQL role (anagtia_reader) for Grafana
│   ├── agent/
│   │   ├── Dockerfile                   # Non-root Python 3.12 Alpine container
│   │   └── agent.py                     # Threaded zero-deps HTTP health & log agent
│   └── grafana/
│       └── provisioning/
│           ├── datasources/
│           │   └── postgres.yml         # Auto-provisioned read-only Postgres datasource
│           └── dashboards/
│               ├── dashboards.yml       # Auto-provisioning dashboard provider
│               └── json/
│                   └── anagtia_v3_overview.json  # 9-panel NOC & AI cache dashboard
└── workflows/
    ├── anagtia_v1.1_workflow.json       # V1.1 zero-dependency PoC
    ├── anagtia_v2_workflow.json         # V2.0 Google Sheets stateful monitor
    └── anagtia_v3_workflow.json         # V3.1 Atomic PostgreSQL + Agent + Cached Ollama AI
```

## 📸 Workflow Screenshots

### V3.1 — Atomic PostgreSQL, Multi-Host Agent & Cached Local AI (Ollama)
![Anagtia V3.1 Workflow](service_v3.png)

### V2.0 — Stateful Incident & Uptime Monitor (Google Sheets)
![Anagtia V2 Workflow](service_v2.png)

### V1.1 — Proof of Concept (Zero-Dependency)
![Anagtia V1 Workflow](service.png)

### Grafana — Service & Local AI Observability Dashboard
![Anagtia Grafana Dashboard](grafana_v3.png)

*Note: Greyed-out nodes in n8n execution views represent conditional branches that were correctly skipped during that specific run.*

---
*Disclaimer: All sample company names, URLs, and `@example.com` addresses in this repository are fictional placeholders for demonstration purposes.*
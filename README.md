# 🐍 Project Anagtia - Service & Incident Monitor (n8n)

**Anagtia** is an open-source, dual-protocol (**HTTP + SSH**) monitoring and incident management framework built on **n8n**. It starts from a zero-dependency Proof of Concept (**V1**) and evolves into a stateful, production-oriented uptime and SLA monitor (**V2**) with latency thresholds, cooldown deduplication, downtime calculation, and multi-channel escalation (Slack + Email).

> **Why "Anagtia"?**
> Named after the ancient Samnite goddess of healing and protection (whose sacred animal was the snake), *Anagtia* acts as the silent guardian of your IT infrastructure—monitoring services, filtering noise, and notifying the right teams before minor issues turn into prolonged outages.

---

## 📦 Versions: Which one should you use?

| Feature | **V1.1 (PoC)** | **V2.0 (Stateful & Production)** |
| :--- | :--- | :--- |
| **Workflow File** | [`workflows/anagtia_v1.1_workflow.json`](workflows/anagtia_v1.1_workflow.json) | [`workflows/anagtia_v2_workflow.json`](workflows/anagtia_v2_workflow.json) |
| **Dependencies** | None (runs out-of-the-box) | Google Sheets + Slack + SMTP (+ SSH if enabled) |
| **Service Inventory** | Hardcoded in `ListProgram` (Code) | Dynamic Google Sheet (`Services` tab) |
| **Checks Supported** | HTTP status + Mock SSH | HTTP (status + `expected_text` + latency ms) + native SSH |
| **Anti-Flapping Retry** | Collective 60s wait | Collective 60s wait (`down` only; `degraded` skips retry) |
| **State & Deduplication** | Stateless (alerts on every run) | Stateful (`incident_opened`, cooldown suppression, recovery) |
| **Incident History / SLA** | None | Appends transitions & `downtime_minutes` to `Incident_Log` |
| **Alert Channels** | Team-grouped HTML Email Digest | Real-time **Slack** + Critical **HTML Email Digest** |

---

## 🚀 How Anagtia V2 Works

1. **Schedule & Inventory (`HourlyCheck` → `LoadServices` → `NormalizeServices`):**
   Runs every 15 minutes (`0 */15 * * * *`), reads active targets from the `Services` tab in Google Sheets, and applies safe defaults (`max_latency_ms: 2000`, `cooldown_minutes: 240`).
2. **Dual-Protocol Check & Latency (`ServiceLoop` → `PrepCheckTimer` → `RouteCheckType` → `RecordCheckResult`):**
   - **HTTP (`CheckHTTP`):** Uses `fullResponse`, `neverError`, and a `10s` timeout. Verifies `2xx` status codes and optional `expected_text` body matching.
   - **SSH (`CheckSSH`):** Executes remote service commands via n8n's native SSH node and evaluates exit codes/`stderr`.
   - Classifies each target as `up`, `degraded` (healthy but latency > `max_latency_ms`), or `down`.
3. **Collective 60s Anti-Flap Retry (`FilterNeedsRetry` → `Wait60Sec` → `RetryLoop` → `MergeAllResults`):**
   Healthy and `degraded` targets bypass the wait via `SkipRetry`. Only `down` targets share a **single 60-second collective pause** and are re-verified before merging back.
4. **Stateful Incident Engine (`EvaluateIncidentState`):**
   Compares `final_status` against `last_status` persisted in Google Sheets:
   - `UP / DEGRADED → DOWN`: Opens incident (`incident_opened`), triggers immediate alert & log.
   - `DOWN → DOWN`: Increments `consecutive_failures`; suppresses spam (`suppressed_cooldown`) until `cooldown_minutes` elapses (`incident_reminder`).
   - `DOWN → UP / DEGRADED`: Closes incident (`incident_resolved`), calculates `downtime_minutes`, and notifies recovery.
   - `UP → DEGRADED`: Emits a `latency_degraded` warning on Slack.
5. **State Sync & Multi-Channel Escalation:**
   - **Persistence:** Updates `Services` (`UpdateServiceState`) and appends state transitions to `Incident_Log` (`AppendIncidentLog`).
   - **Slack (`SendSlackNotification`):** Receives all transitions (`opened`, `reminder`, `degraded`, `resolved`) routed to each service's `slack_channel`.
   - **Email (`BuildEmailDigest` → `SendEmailDigest`):** Sends a consolidated team HTML digest **only** for `critical` outages and recoveries.

---

## 🛠️ Setup Guide (V2)

### 1. Create the Google Sheet (2 Tabs)
Ready-to-import CSV templates are provided in `docs/`:
1. Create a new Google Sheet.
2. Import [`docs/services_template.csv`](docs/services_template.csv) into a tab named **`Services`** (includes all 19 required columns and 3 sample rows, with the SSH sample disabled by default for easy HTTP testing).
3. Import [`docs/incident_log_template.csv`](docs/incident_log_template.csv) into a second tab named **`Incident_Log`**.
4. Copy the Spreadsheet ID from the URL and replace `YOUR_GOOGLE_SHEET_ID` in `LoadServices`, `UpdateServiceState`, and `AppendIncidentLog`.

### 2. Configure Credentials in n8n
- **Google Sheets:** Connect OAuth2 credentials on `LoadServices`, `UpdateServiceState`, and `AppendIncidentLog`.
- **Slack:** Connect Slack credentials on `SendSlackNotification`.
- **SMTP:** Connect SMTP credentials on `SendEmailDigest`, set a valid `fromEmail`, and update `TEAM_ROUTING` inside `BuildEmailDigest`.
- **SSH (Optional):** If enabling `type: ssh` rows, configure SSH credentials on `CheckSSH` and `CheckSSHRetry`.

### 3. Operational Notes
* **SSH Multi-Host Scope:** n8n's native SSH node binds to one static host credential per node. For a single server, configure it directly; for a multi-host fleet, route SSH targets through a bastion/Ansible runner (`Execute Command` with dedicated non-root keys) or expose authenticated HTTP healthcheck agents over VPN.
* **V1 Zero-Dependency PoC:** If you want to test the core routing and retry logic without setting up Google Sheets or Slack, import [`workflows/anagtia_v1.1_workflow.json`](workflows/anagtia_v1.1_workflow.json) instead.

---

## ☁️ Cloud Deployment & Architecture Docs
* **Cloud & Hardening Guide:** See [Cloud Deployment Guide](docs/CLOUD_DEPLOYMENT.md) for Docker, PaaS persistence (`PostgreSQL` + `N8N_ENCRYPTION_KEY`), VPN setup, and least-privilege security.
* **Architecture & Trade-offs:** See [Architecture & Design Decisions](docs/DESIGN_DECISIONS.md) for the rationale behind the collective retry, state machine, and escalation design.

## 🔮 Future Improvements
- **PostgreSQL / Redis Backend Option:** Swap Google Sheets for PostgreSQL/Redis when scaling past ~50 high-frequency targets to eliminate API rate limits.
- **Context-Aware AI Diagnostics (Optional V3):** Integrate a local LLM (e.g., via Ollama) to enrich `incident_opened` alerts with root-cause hints **after** capturing sanitized error bodies or tailed service logs, running asynchronously under a strict timeout so critical alerts are never delayed.

## 📁 Repository Structure

```text
anagtia-n8n-monitor/
├── LICENSE
├── README.md
├── service.png                          # V1.1 workflow screenshot
├── service_v2.png                       # V2 workflow screenshot
├── docs/
│   ├── CLOUD_DEPLOYMENT.md              # Docker, PaaS, Kubernetes & hardening guide
│   ├── DESIGN_DECISIONS.md              # Architecture & V1 -> V2 trade-offs
│   ├── incident_log_template.csv        # Google Sheets template (Incident_Log tab)
│   └── services_template.csv            # Google Sheets template (Services tab)
└── workflows/
    ├── anagtia_v1.1_workflow.json       # V1.1 zero-dependency PoC
    └── anagtia_v2_workflow.json         # V2 stateful incident & uptime monitor
```

## 📸 Workflow Screenshots

### V2 — Stateful Incident & Uptime Monitor
![Anagtia V2 Workflow](service_v2.png)

### V1.1 — Proof of Concept (Zero-Dependency)
![Anagtia V1 Workflow](service.png)

*Note: Greyed-out nodes in n8n execution views represent conditional branches that were correctly skipped during that specific run (e.g., `SkipRetry` when services failed, or `RecoveredAfterRetry` when outages persisted).*

---
*Disclaimer: All sample company names, URLs, and `@example.com` addresses in this repository are fictional placeholders for demonstration purposes.*
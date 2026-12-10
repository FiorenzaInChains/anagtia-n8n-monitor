# 🐍 Anagtia - Architecture & Design Decisions

This document explains the architectural choices, trade-offs, and evolution of **Anagtia** from a stateless Proof of Concept (**V1**) to a stateful incident monitor (**V2**).

## 1. Core Architectural Philosophy
* **Orchestration over Silos:** Embedding monitoring inside n8n allows health checks to connect directly to ticketing, chatops, and automated remediation without maintaining standalone custom scripts.
* **Collective Retry over In-Loop Blocking:** Waiting 60 seconds inside a per-item loop creates an $O(N \times 60\text{s})$ bottleneck when multiple services fail simultaneously. Separating the *Check Pass* from the *Collective 60s Wait & Retry Pass* keeps the retry delay fixed at ~60 seconds regardless of outage size.
* **Unified Digest Alerting (DRY):** Rather than duplicating email nodes across HTTP and SSH branches (which causes inbox floods during broad outages), confirmed failures converge into a team-grouped HTML digest.

## 2. V2 Evolution: Stateful Incident Engine
Moving from V1 (PoC) to V2 required solving four production monitoring gaps:

### A. Google Sheets as a Lightweight State Store
* **Why Google Sheets instead of requiring PostgreSQL/Redis out of the box?** For SMBs and low-code IT teams, Google Sheets acts as an instantly editable mini-CMDB (`Services`) and SLA audit trail (`Incident_Log`) with zero database provisioning.
* **Trade-off:** Google Sheets API has rate limits and higher write latency than a local database. Once monitoring >50–100 high-frequency services (e.g., 1-minute intervals), `LoadServices` / `UpdateServiceState` / `AppendIncidentLog` should be swapped for PostgreSQL or Redis.

### B. State Machine & Anti-Fatigue Cooldown (`EvaluateIncidentState`)
Comparing `curr_status` against the persisted `last_status` prevents repetitive alerts:
1. **`incident_opened` (`UP/DEGRADED → DOWN`):** Triggers immediate alert and logs `incident_started_at`.
2. **`suppressed_cooldown` / `incident_reminder` (`DOWN → DOWN`):** Suppresses repeated alerts until `cooldown_minutes` (default `240`) has elapsed.
3. **`incident_resolved` (`DOWN → UP/DEGRADED`):** Computes `downtime_minutes` automatically from `incident_started_at`, resets counters, and dispatches recovery notices.
4. **`latency_degraded` (`UP → DEGRADED`):** Surfaces slow responses (`latency_ms > max_latency_ms`) without triggering an unnecessary 60-second `down` retry cycle.

### C. Severity-Based Multi-Channel Escalation
* **Slack (Real-time Operational Feed):** Receives all transitions (`opened`, `reminder`, `degraded`, `resolved`) routed per `slack_channel`.
* **Email Digest (Critical Escalation):** Reserved strictly for `severity === "critical"` outages and recoveries (`FilterCriticalEmail`), protecting email inboxes from `warning` or transient `degraded` noise.

### D. Content Verification & Latency Timing
`PrepCheckTimer` and `PrepRetryTimer` capture `Date.now()` before each check, while `RecordCheckResult` supports optional `expected_text` substring matching—catching "silent failures" where an API returns `HTTP 200` with an error page or empty body.

## 3. Known Architectural Boundaries
1. **Multi-Host SSH Limitation:** n8n's native SSH node binds to one static host credential per node. Single-host service checks work directly; multi-host fleets should either invoke an Ansible/bastion runner via `Execute Command` (with dedicated non-root keys) or expose authenticated HTTP healthcheck agents over VPN.
2. **Merge Branch Behavior:** `MergeAllResults` combines `RetryLoop` and `SkipRetry` in `executionOrder: v1`. When modifying the workflow, always validate both edge cases (0 services failing and 100% services failing).

## 4. Future AI Integration (V3 Roadmap)
Adding a local LLM (e.g., via Ollama) remains planned as an optional V3 enrichment layer, subject to two safeguards:
1. **Real Diagnostic Context:** Passing only `"HTTP 500"` produces generic hallucinations. V3 must capture sanitized error bodies or tailed logs (`journalctl`) before prompting the model.
2. **Non-Blocking Alerting:** Incident alerts must never wait on LLM inference latency or fail if Ollama is unreachable. Dispatch the immediate alert first, then send AI root-cause analysis asynchronously or under a strict timeout.
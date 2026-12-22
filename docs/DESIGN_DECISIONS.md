# 🐍 Anagtia - Architecture & Design Decisions

This document explains the architectural choices, trade-offs, and evolution of **Anagtia** across its iterations: stateless PoC (**V1.1**), Google Sheets stateful monitor (**V2.0**), and PostgreSQL + local AI + Grafana observability platform (**V3.0 → V3.2**).

## 1. Core Architectural Philosophy
* **Orchestration over Silos:** Embedding monitoring inside n8n allows health checks to connect directly to ticketing, chatops, and automated remediation without maintaining standalone custom scripts.
* **Collective Retry over In-Loop Blocking:** Waiting 60 seconds inside a per-item loop creates an $O(N \times 60\text{s})$ bottleneck when multiple services fail simultaneously. Separating the *Check Pass* from the *Collective 60s Wait & Retry Pass* keeps the retry delay fixed at ~60 seconds regardless of outage size.
* **Unified Digest Alerting (DRY):** Rather than duplicating email nodes across check branches, confirmed failures converge into a team-grouped HTML digest.

## 2. V2 Evolution: Stateful Incident Engine (Google Sheets)
Moving from V1 to V2 introduced state persistence and multi-channel escalation:
* **Google Sheets as a Low-Barrier Store:** Acts as an immediately editable mini-CMDB (`Services`) and SLA audit trail (`Incident_Log`) with zero database provisioning.
* **State Machine (`EvaluateIncidentState`):** Distinguishes `incident_opened`, `suppressed_cooldown` / `incident_reminder`, `incident_resolved` (calculating `downtime_minutes`), and `latency_degraded`.
* **Severity Escalation:** Routes all state changes to Slack in real-time while reserving HTML Email Digests strictly for `critical` events.

## 3. V3 Evolution: PostgreSQL, Multi-Host Agent, AI & Observability
V3 addresses the production scaling and architectural bottlenecks identified in V2 (including community code-review feedback on read-modify-write races, recovery flapping, and Slack thread noise):

### A. PostgreSQL Dedicated Schema (`anagtia.*`)
* **Eliminating Sheets API Limits:** Moving state to `anagtia.services` (with parameterized queries `$1, $2...`) removes Google Sheets rate limits and read-after-write lag, enabling 5-minute or 1-minute intervals.
* **Time-Series Metrics (`anagtia.check_metrics`):** Persisting every check's status, HTTP code, and latency enables downstream SLA/MTTR dashboards (Grafana) without bloating the operational `services` table.

### B. Multi-Host Python HTTP Agent (`v3-stack/agent/agent.py`)
* **Why an HTTP Agent instead of n8n's native SSH node?** n8n's native SSH node binds to one static host credential per node, preventing a single loop from dynamically querying 50+ distinct Linux servers.
* **Security by Design:** The agent uses Python's standard library only (zero third-party pip dependencies), runs as a non-root user in Docker, authenticates via constant-time `hmac.compare_digest` Bearer token validation, and enforces a strict `ALLOWED_SERVICES` allowlist to eliminate shell-injection risks.
* **Dual Mode:** Runs in `demo` mode inside Docker Compose for instant local testing (including realistic `payments-worker` failure logs) and switches to `systemd` mode (`systemctl is-active` + `journalctl`) on real Linux hosts behind a VPN.

### C. Recovery Hysteresis & Accurate First-Failure Downtime
* **Hysteresis (`recovery_threshold`):** A single lucky `200 OK` after an outage should not prematurely close an incident on a flapping service. V3 requires `consecutive_successes >= recovery_threshold` (default `2`) before emitting `incident_resolved`.
* **Accurate SLA Timing (`first_failed_at`):** `RecordCheckResult` captures `first_failed_at` *before* entering the 60-second `Wait60Sec` node, ensuring `downtime_minutes` includes the initial outage window rather than undercounting by 1 minute.
* **Complete Error Normalization:** Captures both `error.code` (e.g., `ECONNREFUSED`, `ETIMEDOUT`) and `error.message` across `continueErrorOutput` branches, alongside `expected_text` body matching to catch silent `200 OK` maintenance pages.

### D. Unified Slack Threading (`thread_ts`)
* When `incident_opened` posts to Slack, `SaveSlackThreadTs` persists the returned message `ts` in `anagtia.services`.
* Subsequent `incident_reminder`, `incident_resolved`, and AI root-cause replies all target that `thread_ts`—keeping the main team channel clean and scannable.

### E. Non-Blocking Local AI Diagnostics (`Ollama` + Secret Redaction)
1. **Never Block Critical Alerts:** Slack and Email notifications dispatch immediately upon `incident_opened`. AI enrichment runs in a parallel branch (`FilterRunAI` → `AILoop`).
2. **Real Diagnostic Context:** Rather than prompting an LLM with just `"HTTP 500"`, `RouteAIContext` fetches the failing service's recent `/logs` from the Python agent (or captures the HTTP error body excerpt) plus host disk/CPU metrics.
3. **Pre-Prompt Redaction (`BuildPromptAndSignature`):** Strips Bearer tokens, `password`/`secret`/`api_key` assignments, and email addresses before sending context to `http://ollama:11434/api/generate` (`llama3.2:3b`, `format: "json"`, `timeout: 30s`).
4. **Graceful Degradation:** If Ollama is offline or times out, `ParseAndPrepareCache` falls back cleanly without poisoning the cache or failing the monitoring run.

### F. V3.1 Concurrency Hardening & AI Diagnosis Caching
Based on community peer review after V3.0, V3.1 closes two remaining production edge cases:
1. **Database Lease Lock (`anagtia.execution_locks`) instead of Session Advisory Locks:** Because n8n nodes may draw different TCP connections from the PostgreSQL pool, session-scoped `pg_try_advisory_lock` calls risk leaking locks across nodes. A row-level lease with a 4-minute TTL (`anagtia.acquire_lock` / `anagtia.release_lock`) safely guards against overlapping ticks and self-recovers if a run terminates mid-flight.
2. **Atomic State Transitions (`anagtia.record_service_check`):** Computing failure/recovery streaks directly inside PostgreSQL (`SELECT ... FOR UPDATE`) eliminates the read-modify-write race window between reading state and updating counters in JavaScript.
3. **Finding-Kind AI Cache (`anagtia.ai_cache`):** Normalizing errors into signatures (`service_id::type::status_code::normalized_error`) lets V3.1 reuse valid Ollama diagnoses for repeat failure kinds over a 7-day TTL (`hit_count + 1`), reducing redundant local LLM inference while never caching fallback or timeout errors (`ShouldCacheAI`).
4. **Database Stored Functions:** Encapsulating the lock, state-transition, and cache logic inside PostgreSQL functions (`anagtia.*`) keeps n8n nodes to single-line parameterized calls and prevents WAF false positives during template uploads.

### G. V3.2 Agent Hardening & Read-Only Grafana Observability
1. **Concurrent & Resilient Host Agent (`v3-stack/agent/agent.py`):** Switched from single-threaded `HTTPServer` to `ThreadingHTTPServer` so slow `/logs` queries never block parallel `/health` checks, added strict `400` validation for invalid `?lines=` values, handled `subprocess.TimeoutExpired` / `FileNotFoundError` / non-zero `journalctl` exit codes cleanly (forwarding real `stderr` to Ollama), and enforced a fail-fast startup guard rejecting the default token in `systemd` mode.
2. **Dashboard as Code (`Grafana` + `anagtia_reader`):** Auto-provisioned a 9-panel NOC dashboard (`anagtia_v3_overview.json`) with a dynamic `Team` variable, smooth latency curves, SLA downtime gauges, and AI cache metrics, backed by a dedicated read-only PostgreSQL role (`SELECT`-only on `anagtia.*`) so visualization tools can never mutate monitoring state.

## 4. Known Architectural Boundaries
* **Agent Transport Security:** When deploying `agent.py` across remote servers, always place it behind a private mesh VPN (WireGuard/Tailscale) or a TLS reverse proxy (Caddy/Nginx) rather than exposing plain HTTP externally.
* **Single-Node Monitor Risk:** As with any self-hosted monitor, pair Anagtia with an external heartbeat check (*Dead Man's Switch*) so teams are alerted if the VM hosting n8n itself goes offline.
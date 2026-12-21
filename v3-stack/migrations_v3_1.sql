-- =============================================================================
-- Anagtia V3.1 - Migration: Lease Execution Lock & AI Finding-Kind Cache
-- =============================================================================

-- 1. Execution lease lock table (safe across n8n Postgres connection pooling)
CREATE TABLE IF NOT EXISTS anagtia.execution_locks (
    lock_name TEXT PRIMARY KEY,
    locked_until TIMESTAMPTZ NOT NULL DEFAULT NOW() - INTERVAL '1 second',
    locked_by TEXT NOT NULL DEFAULT ''
);

INSERT INTO anagtia.execution_locks (lock_name)
VALUES ('main_monitor_loop')
ON CONFLICT (lock_name) DO NOTHING;

-- 2. AI diagnosis cache keyed by normalized error signature ("finding kind")
CREATE TABLE IF NOT EXISTS anagtia.ai_cache (
    error_signature TEXT PRIMARY KEY,
    service_id TEXT NOT NULL REFERENCES anagtia.services(service_id) ON DELETE CASCADE,
    model TEXT NOT NULL,
    ai_analysis TEXT NOT NULL,
    hit_count INTEGER NOT NULL DEFAULT 1,
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_ai_cache_updated_at
    ON anagtia.ai_cache (updated_at DESC);

-- =============================================================================
-- Anagtia V3.1 - Atomic PostgreSQL Functions (called by n8n workflow)
-- =============================================================================

CREATE OR REPLACE FUNCTION anagtia.acquire_lock(p_locked_by TEXT)
RETURNS TABLE (lock_name TEXT, locked_by TEXT, locked_until TIMESTAMPTZ)
LANGUAGE sql AS $$
  UPDATE anagtia.execution_locks
  SET locked_until = NOW() + INTERVAL '4 minutes',
      locked_by = p_locked_by
  WHERE execution_locks.lock_name = 'main_monitor_loop'
    AND execution_locks.locked_until < NOW()
  RETURNING execution_locks.lock_name, execution_locks.locked_by, execution_locks.locked_until;
$$;

CREATE OR REPLACE FUNCTION anagtia.release_lock(p_locked_by TEXT)
RETURNS VOID
LANGUAGE sql AS $$
  UPDATE anagtia.execution_locks
  SET locked_until = NOW() - INTERVAL '1 second',
      locked_by = ''
  WHERE execution_locks.lock_name = 'main_monitor_loop'
    AND execution_locks.locked_by = p_locked_by;
$$;

CREATE OR REPLACE FUNCTION anagtia.record_service_check(
  p_service_id TEXT,
  p_measured_status TEXT,
  p_checked_at TEXT,
  p_latency_ms INTEGER,
  p_first_failed_at TEXT,
  p_error_detail TEXT
)
RETURNS TABLE (
  service_id TEXT,
  program_name TEXT,
  type TEXT,
  target TEXT,
  owner_team TEXT,
  severity TEXT,
  slack_channel TEXT,
  recipient TEXT,
  recovery_threshold INTEGER,
  cooldown_minutes INTEGER,
  prev_status TEXT,
  curr_status TEXT,
  consecutive_failures INTEGER,
  consecutive_successes INTEGER,
  prev_slack_thread_ts TEXT,
  prev_slack_channel_id TEXT,
  latency_ms INTEGER,
  error_detail TEXT,
  action TEXT,
  downtime_minutes INTEGER
)
LANGUAGE plpgsql AS $$
DECLARE
  v_old anagtia.services%ROWTYPE;
  v_new_status TEXT;
  v_new_failures INTEGER;
  v_new_successes INTEGER;
  v_new_started TIMESTAMPTZ;
  v_new_last_alert TIMESTAMPTZ;
  v_new_thread_ts TEXT;
  v_new_channel_id TEXT;
  v_action TEXT := 'healthy_no_alert';
  v_downtime INTEGER := 0;
  v_checked_ts TIMESTAMPTZ := COALESCE(NULLIF(p_checked_at, '')::timestamptz, NOW());
  v_first_fail_ts TIMESTAMPTZ := COALESCE(NULLIF(p_first_failed_at, '')::timestamptz, NOW());
  v_cooldown_ok BOOLEAN;
BEGIN
  SELECT * INTO v_old
  FROM anagtia.services s
  WHERE s.service_id = p_service_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RETURN;
  END IF;

  v_new_status := p_measured_status;
  v_new_failures := v_old.consecutive_failures;
  v_new_successes := v_old.consecutive_successes;
  v_new_started := v_old.incident_started_at;
  v_new_last_alert := v_old.last_alert_at;
  v_new_thread_ts := v_old.slack_thread_ts;
  v_new_channel_id := v_old.slack_channel_id;
  v_cooldown_ok := v_old.last_alert_at IS NULL
    OR NOW() - v_old.last_alert_at >= (v_old.cooldown_minutes * INTERVAL '1 minute');

  IF p_measured_status = 'down' AND v_old.last_status IS DISTINCT FROM 'down' THEN
    v_action := 'incident_opened';
    v_new_failures := v_old.consecutive_failures + 1;
    v_new_successes := 0;
    v_new_started := v_first_fail_ts;
    v_new_last_alert := NOW();
  ELSIF p_measured_status = 'down' AND v_old.last_status = 'down' THEN
    v_new_failures := v_old.consecutive_failures + 1;
    v_new_successes := 0;
    v_new_started := COALESCE(v_old.incident_started_at, v_first_fail_ts);
    IF v_cooldown_ok THEN
      v_action := 'incident_reminder';
      v_new_last_alert := NOW();
    ELSE
      v_action := 'suppressed_cooldown';
    END IF;
  ELSIF p_measured_status IS DISTINCT FROM 'down' AND v_old.last_status = 'down' THEN
    v_new_successes := v_old.consecutive_successes + 1;
    IF v_new_successes < v_old.recovery_threshold THEN
      v_new_status := 'down';
      v_action := 'recovering_pending';
    ELSE
      v_action := 'incident_resolved';
      IF v_old.incident_started_at IS NOT NULL THEN
        v_downtime := GREATEST(1, ROUND(EXTRACT(EPOCH FROM (NOW() - v_old.incident_started_at)) / 60.0))::integer;
      ELSE
        v_downtime := 1;
      END IF;
      v_new_failures := 0;
      v_new_successes := 0;
      v_new_started := NULL;
      v_new_last_alert := NULL;
      v_new_thread_ts := '';
      v_new_channel_id := '';
    END IF;
  ELSIF p_measured_status = 'degraded' AND v_old.last_status = 'up' THEN
    v_action := 'latency_degraded';
    v_new_failures := 0;
    v_new_successes := 0;
    v_new_last_alert := NOW();
  ELSE
    v_new_failures := 0;
    v_new_successes := 0;
    IF p_measured_status = 'up' THEN
      v_new_started := NULL;
    END IF;
  END IF;

  UPDATE anagtia.services s
  SET last_status = v_new_status,
      last_checked_at = v_checked_ts,
      last_latency_ms = p_latency_ms,
      consecutive_failures = v_new_failures,
      consecutive_successes = v_new_successes,
      incident_started_at = v_new_started,
      last_alert_at = v_new_last_alert,
      slack_thread_ts = v_new_thread_ts,
      slack_channel_id = v_new_channel_id,
      last_error = p_error_detail,
      updated_at = NOW()
  WHERE s.service_id = p_service_id;

  RETURN QUERY SELECT
    v_old.service_id, v_old.program_name, v_old.type, v_old.target,
    v_old.owner_team, v_old.severity, v_old.slack_channel, v_old.recipient,
    v_old.recovery_threshold, v_old.cooldown_minutes,
    v_old.last_status, v_new_status, v_new_failures, v_new_successes,
    v_old.slack_thread_ts, v_old.slack_channel_id,
    p_latency_ms, p_error_detail, v_action, v_downtime;
END;
$$;

CREATE OR REPLACE FUNCTION anagtia.lookup_ai_cache(p_sig TEXT)
RETURNS TABLE (error_signature TEXT, ai_analysis TEXT, hit_count INTEGER)
LANGUAGE sql AS $$
  UPDATE anagtia.ai_cache
  SET hit_count = ai_cache.hit_count + 1,
      updated_at = NOW()
  WHERE ai_cache.error_signature = p_sig
    AND ai_cache.updated_at > NOW() - INTERVAL '7 days'
  RETURNING ai_cache.error_signature, ai_cache.ai_analysis, ai_cache.hit_count;
$$;

CREATE OR REPLACE FUNCTION anagtia.save_ai_cache(p_sig TEXT, p_service_id TEXT, p_model TEXT, p_analysis TEXT)
RETURNS VOID
LANGUAGE sql AS $$
  INSERT INTO anagtia.ai_cache (error_signature, service_id, model, ai_analysis)
  VALUES (p_sig, p_service_id, p_model, p_analysis)
  ON CONFLICT (error_signature) DO UPDATE SET
    ai_analysis = EXCLUDED.ai_analysis,
    model = EXCLUDED.model,
    hit_count = 1,
    updated_at = NOW();
$$;

CREATE OR REPLACE FUNCTION anagtia.save_ai_analysis(p_analysis TEXT, p_service_id TEXT, p_slack_text TEXT)
RETURNS TABLE (service_id TEXT, slack_ai_text TEXT, updated_rows BIGINT)
LANGUAGE plpgsql AS $$
DECLARE
  v_count BIGINT;
BEGIN
  UPDATE anagtia.incident_log
  SET ai_analysis = p_analysis
  WHERE id = (
    SELECT il.id FROM anagtia.incident_log il
    WHERE il.service_id = p_service_id AND il.event_type = 'incident_opened'
    ORDER BY il.logged_at DESC LIMIT 1
  );
  GET DIAGNOSTICS v_count = ROW_COUNT;
  RETURN QUERY SELECT p_service_id, p_slack_text, v_count;
END;
$$;
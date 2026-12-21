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
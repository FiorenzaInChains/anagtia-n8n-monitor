-- =============================================================================
-- Anagtia V3.1 - Read-Only PostgreSQL Role for Grafana
-- =============================================================================
-- Grants SELECT-only access to the 'anagtia' schema so Grafana can never
-- modify or delete operational monitoring data.
-- In production, rotate the password immediately after running this script.
-- =============================================================================

DO $$
BEGIN
    IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'anagtia_reader') THEN
        CREATE ROLE anagtia_reader WITH LOGIN PASSWORD 'anagtia_reader_pass';
    END IF;
END
$$;

GRANT USAGE ON SCHEMA anagtia TO anagtia_reader;
GRANT SELECT ON ALL TABLES IN SCHEMA anagtia TO anagtia_reader;
ALTER DEFAULT PRIVILEGES IN SCHEMA anagtia GRANT SELECT ON TABLES TO anagtia_reader;
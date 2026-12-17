-- +goose Up
-- +goose StatementBegin
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.schema_ready() RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,pg_temp AS $$
 SELECT (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS NOT DISTINCT FROM ARRAY(SELECT generate_series(0,45)::bigint)
$$;
SET LOCAL ROLE hisuda_owner;


-- 所有运行开关同样强制行级授权，服务只能通过受限函数读取。
ALTER TABLE run.worker_gate ENABLE ROW LEVEL SECURITY;
ALTER TABLE run.worker_gate FORCE ROW LEVEL SECURITY;
CREATE POLICY gate_owner ON run.worker_gate TO hisuda_owner USING(true);
CREATE POLICY gate_execution ON run.worker_gate FOR SELECT TO hisuda_execution
 USING(session_user='hisuda_runtime' AND current_database()='hisuda_test');
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;
-- +goose StatementEnd

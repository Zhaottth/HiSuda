-- +goose Up
-- +goose StatementBegin
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.schema_ready() RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,pg_temp AS $$
 SELECT (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS NOT DISTINCT FROM ARRAY(SELECT generate_series(0,82)::bigint)
$$;
SET LOCAL ROLE hisuda_owner;
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;


-- 产品回执在 app.remote_finish 事务中唤醒。原运行时只探测其自有句柄，避免双消费。
CREATE OR REPLACE TRIGGER task_failures AFTER UPDATE OF state ON run.effects FOR EACH ROW
 WHEN (NEW.task_id IS NOT NULL AND NEW.kind='tool' AND OLD.state IN ('dispatching','pending')
 AND NOT (NEW.executor='product' AND NEW.tool_name='mcp')
 AND NEW.state IN ('failed','succeeded')) EXECUTE FUNCTION run.task_failures();
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.check_tasks() RETURNS void LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE f run.effects;
BEGIN
 FOR f IN SELECT * FROM run.effects WHERE task_id IS NOT NULL AND NOT (executor='product' AND tool_name IS NOT DISTINCT FROM 'mcp') AND state='pending' AND next_check_at<=clock_timestamp()
  ORDER BY next_check_at LIMIT 8 LOOP
  BEGIN
   PERFORM run.record_task_result(f.id,f.dispatch_owner,f.dispatch_generation,f.external_ref,'unknown',NULL);
  EXCEPTION WHEN SQLSTATE 'HS003' THEN CONTINUE; END;
 END LOOP;
 UPDATE run.tasks SET state='failed',next_check_at=NULL,revision=revision+1,updated_at=clock_timestamp()
 WHERE id IN(SELECT id FROM run.tasks WHERE deadline<=clock_timestamp() AND state IN ('ready','waiting')
  ORDER BY deadline FOR UPDATE SKIP LOCKED LIMIT 8) AND state IN ('ready','waiting');
END $$;

SET LOCAL ROLE hisuda_owner;
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;

-- +goose StatementEnd

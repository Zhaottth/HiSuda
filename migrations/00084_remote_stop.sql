-- +goose Up
-- +goose StatementBegin
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.schema_ready() RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,pg_temp AS $$
 SELECT (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS NOT DISTINCT FROM ARRAY(SELECT generate_series(0,84)::bigint)
$$;
SET LOCAL ROLE hisuda_owner;
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;


-- Stop 只撤销执行资格，已发送操作保留原键。待查句柄优先进入下次恢复扫描。
CREATE FUNCTION app.remote_stopped() RETURNS trigger LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
BEGIN
 IF OLD.state='dispatching' AND NEW.state='dispatching' THEN
  NEW.state:='unknown'; NEW.dispatch_owner:=NULL; NEW.dispatch_until:=NULL;
 END IF;
 IF NEW.state IN ('unknown','pending') THEN NEW.next_check_at:=clock_timestamp(); END IF;
 RETURN NEW;
END $$;
REVOKE EXECUTE ON FUNCTION app.remote_stopped() FROM PUBLIC;
CREATE TRIGGER remote_stop BEFORE UPDATE OF cancel_requested_at ON run.effects FOR EACH ROW
 WHEN (OLD.executor='product' AND OLD.tool_name='mcp' AND OLD.cancel_requested_at IS NULL AND NEW.cancel_requested_at IS NOT NULL)
 EXECUTE FUNCTION app.remote_stopped();

-- +goose StatementEnd

-- +goose Up
-- +goose StatementBegin
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.schema_ready() RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,pg_temp AS $$
 SELECT (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS NOT DISTINCT FROM ARRAY(SELECT generate_series(0,86)::bigint)
$$;
SET LOCAL ROLE hisuda_owner;
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;


-- 产品侧只消费自己的挂起事件。具体轮询时刻及领取版本仍以原 Effect 为准。
CREATE FUNCTION app.remote_event(f run.effects) RETURNS void LANGUAGE plpgsql SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE p jsonb; waiting boolean:=f.state='pending';
BEGIN
 IF NOT waiting THEN
  UPDATE run.events SET state='done',updated_at=clock_timestamp(),revision=revision+1
   WHERE tenant_id=f.tenant_id AND source='mcp' AND consumer='product' AND kind='remote_wait'
    AND dedupe_key=f.id::text AND state='parked';
 END IF;
 -- 只记录关联键和隔离档案的计量类别，不把工具正文、附件、凭据或交互数据写入事件。
 p:=jsonb_build_object('schema_version',1,'effect',f.id,'operation',f.operation_key,'outcome',f.state,
  'generation',f.dispatch_generation,'metering','isolated_free','action',f.action);
 INSERT INTO run.events(tenant_id,root_id,task_id,consumer,source,kind,dedupe_key,payload,payload_hash,state,foreground)
 VALUES(f.tenant_id,f.root_id,f.task_id,'product','mcp',CASE WHEN waiting THEN 'remote_wait' ELSE 'remote_receipt' END,
  CASE WHEN waiting THEN f.id::text ELSE f.id||'/'||f.revision END,p,encode(sha256(convert_to(p::text,'UTF8')),'hex'),
  CASE WHEN waiting THEN 'parked' ELSE 'done' END,false);
 PERFORM pg_notify('hisuda_ready','');
END $$;
CREATE FUNCTION app.note_remote_event() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
BEGIN
 PERFORM app.remote_event(NEW);
 RETURN NEW;
END $$;
REVOKE EXECUTE ON FUNCTION app.remote_event(run.effects),app.note_remote_event() FROM PUBLIC;
CREATE TRIGGER remote_event AFTER UPDATE ON run.effects FOR EACH ROW
 WHEN (NEW.executor='product' AND NEW.tool_name='mcp' AND NEW.state<>OLD.state
  AND NEW.state IN ('pending','unknown','succeeded','failed','cancelled')) EXECUTE FUNCTION app.note_remote_event();
SELECT app.remote_event(f) FROM run.effects f WHERE f.executor='product' AND f.tool_name='mcp' AND f.state='pending';

-- 恢复仅选择真实等待。核对保存的凭据版本、协议状态和句柄，避免错接。
DO $patch$
DECLARE src text;
BEGIN
 src:=pg_get_functiondef('app.remote_due()'::regprocedure);
 IF strpos(src,'next_check_at<=now_at')=0 OR strpos(src,$q$p->>'args_hash'$q$)=0 THEN RAISE check_violation; END IF;
 src:=replace(src,'next_check_at<=now_at',$q$next_check_at<=now_at AND EXISTS(
    SELECT FROM run.events ev WHERE ev.tenant_id=effects.tenant_id AND ev.consumer='product' AND ev.source='mcp'
     AND ev.kind='remote_wait' AND ev.dedupe_key=effects.id::text AND ev.state='parked')$q$);
 EXECUTE replace(src,$q$IF p->>'args_hash'$q$,$q$IF p->>'credential_revision' IS DISTINCT FROM x.revision::text OR
  coalesce(p->>'handle',p->>'input') IS DISTINCT FROM f.external_ref OR p->>'schema_version' IS DISTINCT FROM '1'
  OR p->>'args_hash'$q$);
END $patch$;

-- 本地撤权与外部确认分别呈现，令牌轮换异常时公开待核状态。
CREATE OR REPLACE FUNCTION app.remote_info(c app.connections) RETURNS jsonb LANGUAGE sql SET search_path=pg_catalog,app,pg_temp AS $$
 SELECT jsonb_build_object('slot',c.id,'tenant',c.tenant_id,'provider',c.provider,'account',c.external_account_id,
 'protocol',c.protocol,'endpoint',c.endpoint_origin,'revision',c.credential_revision,'scopes',c.scopes,'state',c.state,
 'rotating',c.rotating,'revocation_pending',c.revocation_pending)
$$;


-- +goose StatementEnd

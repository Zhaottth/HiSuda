-- +goose Up
-- +goose StatementBegin
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.schema_ready() RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,pg_temp AS $$
 SELECT (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS NOT DISTINCT FROM ARRAY(SELECT generate_series(0,106)::bigint)
$$;
SET LOCAL ROLE hisuda_owner;
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;

-- 结算绑定原会话，迟到结果只能对账。停止提供一次性设备栅栏，不能切回普通控制。
DO $patch$
DECLARE src text:=pg_get_functiondef('app.sky_receipt(uuid,uuid,jsonb)'::regprocedure);
BEGIN
 EXECUTE replace(src,'dispatch_owner=session_id','dispatch_owner=sky_receipt.session_id');
 src:=pg_get_functiondef('app.desktop_access(bytea,uuid,bigint,text,bigint)'::regprocedure);
 EXECUTE replace(src,$q$IF op='fenced' THEN$q$,$q$IF op='stop' THEN
  IF ep<>d.control_epoch OR d.mode<>'stopped' THEN RAISE SQLSTATE 'HS001'; END IF;
 ELSIF op='fenced' THEN$q$);
 src:=pg_get_functiondef('app.sky(bytea,text,text,jsonb,boolean)'::regprocedure);
 src:=replace(src,'control_holder=NULL,control_until=NULL WHERE id=dev;', $q$control_holder=NULL,control_until=NULL WHERE id=dev RETURNING * INTO d;
    grant_data:=app.desktop_access(tok,dev,d.control_epoch,'stop',0);$q$);
 src:=replace(src,$q$WHERE id=s.id;
   RETURN app.sky_view(s);$q$,$q$WHERE id=s.id;
   RETURN app.sky_view(s)||jsonb_build_object('fence',grant_data);$q$);
 -- 不允许第二个请求采集或派发正在处理的窗口。
 src:=replace(src,$q$IF op IN ('trial','observe') AND EXISTS$q$,$q$IF op IN ('trial','observe') AND EXISTS(
   SELECT FROM run.effects WHERE id=s.model_effect AND state NOT IN ('prepared','succeeded')) THEN RAISE SQLSTATE 'HS001'; END IF;
 IF op IN ('trial','observe') AND EXISTS$q$);
 EXECUTE src;
END $patch$;

-- 控制代次改变立即中止临时录制，已入库版本沿用正式删除流程。
CREATE FUNCTION app.demo_stop() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,pg_temp AS $$
BEGIN
 UPDATE app.demonstrations SET state='discarded' WHERE device=NEW.id AND epoch<>NEW.control_epoch AND state IN ('record','preview');
 RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION app.demo_stop() FROM PUBLIC;
CREATE TRIGGER demo_stop AFTER UPDATE OF control_epoch ON app.devices FOR EACH ROW
 WHEN(OLD.control_epoch<>NEW.control_epoch) EXECUTE FUNCTION app.demo_stop();
-- +goose StatementEnd

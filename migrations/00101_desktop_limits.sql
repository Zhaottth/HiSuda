-- +goose Up
-- +goose StatementBegin
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.schema_ready() RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,pg_temp AS $$
 SELECT (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS NOT DISTINCT FROM ARRAY(SELECT generate_series(0,101)::bigint)
$$;
SET LOCAL ROLE hisuda_owner;
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;

-- 明确任务别名并核对原权限和截止时刻，已用量不能绕过周额。
DO $patch$
DECLARE src text:=pg_get_functiondef('app.sky(bytea,text,text,jsonb,boolean)'::regprocedure);
BEGIN
 src:=replace(src,'FROM run.tasks WHERE id=s.task','FROM run.tasks parent_task WHERE id=s.task');
 src:=replace(src,'app.pending_input(run.tasks)','app.pending_input(parent_task)');
 src:=replace(src,$q$IF op IN ('start','resume') THEN$q$,$q$
 IF op='resume' AND (app.sky_view(s)->>'used')::bigint+(card->>'max_tokens')::bigint>(card->>'session_tokens')::bigint
 THEN RAISE SQLSTATE 'HS005'; END IF;
 IF op IN ('start','resume') THEN$q$);
 EXECUTE src;
 src:=pg_get_functiondef('app.settle_model(uuid)'::regprocedure);
 EXECUTE replace(src,$q$h.limit_snapshot->>'purpose','openai'$q$,$q$h.limit_snapshot->>'purpose',CASE WHEN h.limit_snapshot->>'purpose'='skydive' THEN 'local' ELSE 'openai' END$q$);
END $patch$;

-- 审阅和隔离试跑分开。进程启动回执不能作为试跑通过证明。
CREATE FUNCTION app.demo_trial() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
BEGIN
 IF EXISTS(SELECT FROM app.demonstrations WHERE skill=NEW.id) AND NOT EXISTS(
  SELECT FROM app.demonstrations m JOIN app.file_versions v ON v.id=m.video JOIN app.files f ON f.id=v.file_id
  JOIN app.document_versions x ON x.document_id=NEW.id AND x.version=NEW.current_version
  JOIN run.effects a ON a.tenant_id=NEW.tenant_id AND a.action='box' AND a.state='succeeded'
  JOIN run.effects b ON b.tenant_id=a.tenant_id AND b.action='box' AND b.state='succeeded'
  WHERE m.skill=NEW.id AND m.state='draft' AND v.state='committed' AND f.state='active'
   AND a.args_ref#>>'{request,action}'='skill_trial' AND a.args_ref#>>'{request,sha256}'=x.content_hash
   AND a.args_ref#>>'{request,version_id}'=x.package_id::text AND b.args_ref#>>'{request,action}'='poll'
   AND b.receipt#>>'{process,handle_id}'=a.receipt#>>'{process,handle_id}' AND b.receipt#>>'{process,exited}'='true'
   AND b.receipt#>>'{process,exit_code}'='0') THEN RAISE insufficient_privilege; END IF;
 RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION app.demo_trial() FROM PUBLIC;
CREATE TRIGGER require_demo_trial BEFORE UPDATE ON app.documents FOR EACH ROW WHEN(NEW.state='active') EXECUTE FUNCTION app.demo_trial();
-- +goose StatementEnd

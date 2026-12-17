-- +goose Up
-- +goose StatementBegin
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.schema_ready() RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,pg_temp AS $$
 SELECT (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS NOT DISTINCT FROM ARRAY(SELECT generate_series(0,38)::bigint)
$$;
SET LOCAL ROLE hisuda_owner;
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;

CREATE INDEX box_workspace_sources ON run.effects(tenant_id,(receipt->>'box_id'),(receipt->>'generation'))
 WHERE executor='product' AND action='box' AND state='succeeded';
CREATE OR REPLACE FUNCTION app.box_authority(tok bytea, bot uuid, req jsonb) RETURNS app.grants
 LANGUAGE plpgsql SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE a text:=req->>'action'; g app.grants; f app.files; t run.tasks; source jsonb;
BEGIN
 IF bot IS NULL OR a IS NULL OR a NOT IN ('open','connect','destroy','shell','pty','input','resize','poll','kill','mount','save','probe')
 THEN RAISE check_violation; END IF;
 g:=app.authorize(tok,CASE WHEN a IN ('open','connect','destroy','probe') THEN 'box.control' ELSE 'box.work' END,bot);
 IF current_database()<>'hisuda_test' OR NOT coalesce((g.constraints->'box_bots') ? bot::text,false)
 OR NOT g.constraints @> '{"box_profile":"headless","box_cost":0}' THEN RAISE insufficient_privilege; END IF;
 IF a IN ('save','mount') THEN
  IF NOT g.actions @> ARRAY['files.read','files.write','box.files'] THEN RAISE insufficient_privilege; END IF;
  IF a='mount' THEN
   SELECT x.* INTO STRICT f FROM app.files x JOIN app.file_versions v ON (v.tenant_id,v.file_id)=(x.tenant_id,x.id)
    WHERE v.id=(req->>'version_id')::uuid AND x.owner_user_id=g.principal_id AND x.tenant_id=g.tenant_id
    AND x.state='active' AND v.state='committed' AND v.scan_state='clean' AND v.object_key=v.id
    AND v.sha256=req->>'sha256' AND x.task_id IS NOT DISTINCT FROM (req->>'task_id')::uuid FOR SHARE OF x,v;
  END IF;
  IF req ? 'task_id' THEN
   t:=app.check_file_task(g,(req->>'task_id')::uuid);
   IF t.owner_bot_id IS DISTINCT FROM bot THEN RAISE insufficient_privilege; END IF;
  END IF;
 END IF;
-- 个人电脑同一代只有一个工作区。控制和回收不授予读取已有字节的能力。
 IF a NOT IN ('open','connect','probe','destroy','kill') THEN
  IF EXISTS (
   SELECT FROM run.effects e
   WHERE e.tenant_id=g.tenant_id AND e.executor='product' AND e.action='box' AND e.state='succeeded'
    AND e.receipt->>'box_id'=req->>'box_id' AND e.receipt->>'generation'=req->>'generation'
    AND e.args_ref#>>'{request,action}' IN ('shell','pty','mount','save')
    AND (e.args_ref->>'bot' IS DISTINCT FROM bot::text OR e.args_ref->>'grant' IS DISTINCT FROM g.id::text
     OR e.args_ref->>'revision' IS DISTINCT FROM g.revision::text)
  ) THEN RAISE insufficient_privilege; END IF;
  -- 同一代已复制过的输入都必须仍有权读取。失效后只允许停止和销毁。
  FOR source IN
   SELECT DISTINCT e.args_ref->'request' FROM run.effects e
   WHERE e.tenant_id=g.tenant_id AND e.executor='product' AND e.action='box' AND e.state='succeeded'
    AND e.receipt->>'box_id'=req->>'box_id' AND e.receipt->>'generation'=req->>'generation'
    AND e.args_ref#>>'{request,action}'='mount'
  LOOP
   IF NOT g.actions @> ARRAY['files.read','box.files'] THEN RAISE insufficient_privilege; END IF;
   PERFORM FROM app.files x JOIN app.file_versions v ON (v.tenant_id,v.file_id)=(x.tenant_id,x.id)
    WHERE v.id=(source->>'version_id')::uuid AND x.owner_user_id=g.principal_id AND x.tenant_id=g.tenant_id
    AND x.state='active' AND v.state='committed' AND v.scan_state='clean' AND v.object_key=v.id
    AND v.sha256=source->>'sha256' AND x.task_id IS NOT DISTINCT FROM (source->>'task_id')::uuid FOR SHARE OF x,v;
   IF NOT FOUND THEN RAISE insufficient_privilege; END IF;
   IF source ? 'task_id' THEN
    BEGIN
     t:=app.check_file_task(g,(source->>'task_id')::uuid);
     IF t.owner_bot_id IS DISTINCT FROM bot THEN RAISE insufficient_privilege; END IF;
    EXCEPTION WHEN no_data_found THEN RAISE insufficient_privilege;
    END;
   END IF;
  END LOOP;
 END IF;
 RETURN g;
END $$;

-- +goose StatementEnd

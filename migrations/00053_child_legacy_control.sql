-- +goose Up
-- +goose StatementBegin
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.schema_ready() RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,pg_temp AS $$
 SELECT (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS NOT DISTINCT FROM ARRAY(SELECT generate_series(0,53)::bigint)
$$;
SET LOCAL ROLE hisuda_owner;
-- 旧任务仍逐项验证自己的可见流，只有独立子会话才沿同域工作任务核权。
CREATE OR REPLACE FUNCTION app.manage_task(token bytea,tid uuid,k text,action text,expected bigint,pause bigint) RETURNS jsonb
 LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE g app.grants:=app.authorize(token,'task.plan',NULL); t run.tasks; data jsonb; stored jsonb; anchor uuid;
BEGIN
 IF k IS NULL OR length(k) NOT BETWEEN 1 AND 96 OR action IS NULL OR action NOT IN ('pause','resume','cancel','totop')
 OR expected IS NULL OR expected<1 OR (action='resume')<>(pause IS NOT NULL) THEN RAISE check_violation; END IF;
 IF action='totop' AND NOT 'task.totop'=ANY(g.actions) THEN RAISE insufficient_privilege; END IF;
 SELECT p.id INTO anchor FROM run.tasks c JOIN run.tasks p ON p.root_id=c.root_id AND p.kind='work'
  AND p.tenant_id=c.tenant_id AND p.owner_bot_id=c.owner_bot_id AND p.authority_ref=c.authority_ref
  WHERE c.id=tid AND c.tenant_id=g.tenant_id AND (c.id=p.id OR c.kind='child' AND c.checkpoint @> '{"worker":true}' AND action<>'totop');
 IF NOT FOUND THEN anchor:=tid; END IF;
 PERFORM app.task_feed(token,anchor,NULL);
 SELECT * INTO STRICT t FROM run.tasks WHERE id=tid AND tenant_id=g.tenant_id;
 t:=app.lock_task_control(t);
 PERFORM app.task_feed(token,anchor,NULL);
 data:=jsonb_build_object('schema_version',1,'task',tid,'action',action,'expected_revision',expected,'pause_revision',pause);
 SELECT payload INTO stored FROM run.events WHERE tenant_id=t.tenant_id AND source='task_control' AND dedupe_key=k;
 IF FOUND THEN
  IF stored-ARRAY['revision','scope','outstanding','stop_receipt','status','adjusted','waiting_reason','queue_generation','task_id']<>data THEN RAISE SQLSTATE 'HS001'; END IF;
  RETURN stored;
 END IF;
 IF NOT (action='cancel' AND t.state IN ('succeeded','failed','cancelled')) AND
 (t.revision IS DISTINCT FROM expected OR t.state NOT IN ('waiting','ready','running') OR t.deadline<=clock_timestamp()
 OR action='resume' AND (t.pause_requested_at IS NULL OR t.checkpoint->>'pause_revision' IS DISTINCT FROM pause::text)
 OR action='pause' AND t.pause_requested_at IS NOT NULL) THEN RAISE SQLSTATE 'HS001'; END IF;
 IF action='totop' THEN
  data:=data||app.raise_task(t,g,'control/'||k);
 ELSIF action='cancel' THEN
  data:=data||app.request_cancel(t);
 ELSE
  UPDATE run.tasks SET pause_requested_at=CASE WHEN action='pause' THEN clock_timestamp() END,
   checkpoint=CASE WHEN action='pause' THEN jsonb_set(checkpoint,'{pause_revision}',to_jsonb(revision+1))
    ELSE checkpoint-'pause_revision' END,updated_at=clock_timestamp(),revision=revision+1 WHERE id=tid;
  data:=data||jsonb_build_object('revision',t.revision+1,'scope','subtree','outstanding',
   (SELECT count(*) FROM run.effects WHERE task_id=t.id AND state IN ('dispatching','pending','unknown')));
  PERFORM pg_notify('hisuda_ready','');
 END IF;
 INSERT INTO run.events(tenant_id,root_id,task_id,bot_tenant_id,bot_id,consumer,source,kind,dedupe_key,payload,payload_hash,state)
 VALUES(t.tenant_id,t.root_id,tid,t.tenant_id,t.owner_bot_id,'runtime','task_control',
 CASE WHEN action='cancel' AND data#>>'{stop_receipt,status}'<>'accepted' THEN 'cancel_observed' ELSE action END,k,data,
 encode(sha256(convert_to(data::text,'UTF8')),'hex'),'done');
 RETURN data;
END $$;

REVOKE CREATE ON SCHEMA run FROM hisuda_execution;
-- +goose StatementEnd

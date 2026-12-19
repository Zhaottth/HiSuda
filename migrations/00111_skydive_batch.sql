-- +goose Up
-- +goose StatementBegin
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
GRANT EXECUTE ON FUNCTION run.attend(run.tasks,text) TO hisuda_owner;
CREATE OR REPLACE FUNCTION run.schema_ready() RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,pg_temp AS $$
 SELECT (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS NOT DISTINCT FROM ARRAY(SELECT generate_series(0,111)::bigint)
$$;
DO $patch$
BEGIN
 EXECUTE replace(pg_get_functiondef('run.begin_attempt(uuid,uuid,bigint,text,bigint,jsonb)'::regprocedure),
  $$IN ('work','dm.summary')$$,$$IN ('work','dm.summary','skydive')$$);
END $patch$;
SET LOCAL ROLE hisuda_owner;
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;

-- 只接受当前会话、当前设备代次的下一条私聊。尚无任务时不采集、不预扣。
CREATE TABLE app.sky_requests(
 id uuid PRIMARY KEY DEFAULT uuidv7(), actor uuid NOT NULL REFERENCES app.auth_sessions(id),
 device uuid NOT NULL REFERENCES app.devices(id), epoch bigint NOT NULL, bot uuid NOT NULL, grant_id uuid NOT NULL,
 grant_revision bigint NOT NULL, plan uuid NOT NULL, request_key text NOT NULL, consent jsonb NOT NULL,
 expires timestamptz NOT NULL, source_id uuid UNIQUE, review text CHECK(review IN ('manual','declined')), reviewed_at timestamptz, cancelled boolean NOT NULL DEFAULT false, UNIQUE(actor,request_key));
ALTER TABLE app.sky_requests ENABLE ROW LEVEL SECURITY;
ALTER TABLE app.sky_requests FORCE ROW LEVEL SECURITY;
CREATE POLICY sky_requests_owner ON app.sky_requests TO hisuda_owner USING(true) WITH CHECK(true);
REVOKE ALL ON app.sky_requests FROM PUBLIC,hisuda_api,hisuda_runtime;
CREATE TABLE app.sky_batches(request_id uuid PRIMARY KEY,session_id uuid NOT NULL REFERENCES app.sky_sessions(id),
 run_id uuid NOT NULL,epoch bigint NOT NULL,seq bigint NOT NULL,frame text NOT NULL, UNIQUE(session_id,seq));
ALTER TABLE app.sky_batches ENABLE ROW LEVEL SECURITY;
ALTER TABLE app.sky_batches FORCE ROW LEVEL SECURITY;
CREATE POLICY sky_batches_owner ON app.sky_batches TO hisuda_owner USING(true) WITH CHECK(true);
REVOKE ALL ON app.sky_batches FROM PUBLIC,hisuda_api,hisuda_runtime;

CREATE FUNCTION app.batch_plan(g app.grants, opening boolean) RETURNS app.entitlements LANGUAGE plpgsql
 SET search_path=pg_catalog,app,pg_temp AS $$
DECLARE e app.entitlements; ts timestamptz:=clock_timestamp(); av jsonb; sky jsonb; card jsonb;
BEGIN
 IF current_database()<>'hisuda_test' OR app.computer_grant(g) IS NOT TRUE OR NOT 'desktop.sky'=ANY(g.actions)
 THEN RAISE insufficient_privilege; END IF;
 PERFORM app.require_computer(g);
 e:=app.current_plan(g.tenant_id,g.principal_id,ts);
 av:=app.quota_view(e,ts);sky:=app.skydive_view(e,av,NULL,ts);card:=e.benefits_snapshot->'skydive';
 IF av IS NULL OR sky->'entitled' IS DISTINCT FROM 'true'::jsonb OR card->>'model' IS DISTINCT FROM 'hy4-flash'
 OR card->>'profile' IS DISTINCT FROM 'skydive.hunyuan' OR (card->>'max_tokens')::int NOT BETWEEN 4096 AND 8192
 THEN RAISE SQLSTATE 'HS171'; END IF;
 IF opening AND (sky->>'reason'='skydive_budget_exhausted' OR (card->>'max_tokens')::int>(card->>'session_tokens')::int)
 THEN RAISE SQLSTATE 'HS005'; END IF;
 RETURN e;
END $$;
REVOKE ALL ON FUNCTION app.batch_plan(app.grants,boolean) FROM PUBLIC;

DO $patch$
DECLARE src text;
BEGIN
 src:=pg_get_functiondef('app.sky(bytea,text,text,jsonb,boolean)'::regprocedure);
 src:=replace(src,'DECLARE g app.grants;', 'DECLARE ar app.sky_requests; g app.grants;');
 src:=replace(src,$$IF op IN ('start','dispatch') AND$$,$q$
 IF op='arm' THEN
  IF NOT enabled OR k IS NULL OR k !~ '^[0-9A-Za-z._-]{1,120}$' OR
   (p @> '{"scope":"control","surface":"X11:18","consent":true,"audio":false}' AND p->>'speed' IN ('demo','balanced','fast')) IS NOT TRUE
   THEN RAISE insufficient_privilege; END IF;
  PERFORM app.lock_budget(g.tenant_id);
  SELECT * INTO STRICT d FROM app.devices WHERE id=(p->>'device_id')::uuid AND tenant_id=g.tenant_id
    AND owner_user_id=g.principal_id AND kind='cloud_desktop' AND state='active' FOR UPDATE;
  e:=app.batch_plan(g,true);
  SELECT * INTO ar FROM app.sky_requests WHERE actor=sid AND request_key=k;
  IF FOUND THEN
   IF ar.consent<>p OR ar.cancelled OR ar.source_id IS NOT NULL OR ar.expires<=clock_timestamp() THEN RAISE SQLSTATE 'HS001'; END IF;
  ELSE
   IF d.mode NOT IN ('watch','stopped') OR d.computer_run IS NOT NULL OR d.control_epoch IS DISTINCT FROM (p->>'control_epoch')::bigint
    OR d.desktop_bot::text IS DISTINCT FROM g.constraints->>'bot' THEN RAISE insufficient_privilege; END IF;
   UPDATE app.sky_requests SET cancelled=true WHERE device=d.id AND NOT cancelled AND source_id IS NULL;
   INSERT INTO app.sky_requests(actor,device,epoch,bot,grant_id,grant_revision,plan,request_key,consent,expires)
    VALUES(sid,d.id,d.control_epoch,d.desktop_bot,g.id,g.revision,e.id,k,p,least(g.expires_at,e.effective_until,clock_timestamp()+interval '2 minutes')) RETURNING * INTO ar;
  END IF;
 ELSIF op<>'start' THEN
  SELECT * INTO ar FROM app.sky_requests WHERE actor=sid AND id=(p->>'id')::uuid;
  IF FOUND THEN
   -- 单步审核不恢复原批次。仅授权用户本人接管，模型拿不到输入许可。
   IF op IN ('manual','declined') THEN
    SELECT * INTO STRICT d FROM app.devices WHERE id=ar.device AND owner_user_id=g.principal_id AND tenant_id=g.tenant_id
      AND state='active' AND mode='watch' AND computer_run IS NULL FOR UPDATE;
    SELECT z.* INTO STRICT s FROM app.sky_sessions z JOIN run.effects f ON f.id=z.model_effect
     WHERE z.id=ar.id AND z.actor=sid AND z.epoch+1=d.control_epoch AND z.state='stopped'
      AND z.expires>clock_timestamp() AND z.revision=(p->>'revision')::bigint AND f.state='succeeded'
      AND f.receipt @> '{"approval_required":true}';
    IF g.id<>ar.grant_id OR g.revision<>ar.grant_revision OR ar.cancelled OR ar.review IS NOT NULL OR
      (op='manual' AND (p->'consent' IS DISTINCT FROM 'true'::jsonb OR NOT 'device.control'=ANY(g.actions)))
     THEN RAISE insufficient_privilege; END IF;
    UPDATE app.sky_requests SET review=op,reviewed_at=clock_timestamp() WHERE id=ar.id AND review IS NULL AND NOT cancelled;
    IF NOT FOUND THEN RAISE SQLSTATE 'HS001'; END IF;
    RETURN app.sky_view(s);
   END IF;
   IF op NOT IN ('get','stop') THEN RAISE insufficient_privilege; END IF;
   IF op='stop' THEN
    PERFORM 1 FROM app.devices WHERE id=ar.device FOR UPDATE;
    UPDATE app.sky_requests SET cancelled=true WHERE id=ar.id RETURNING * INTO ar;
   END IF;
   IF EXISTS(SELECT FROM app.sky_sessions WHERE id=ar.id) THEN ar.id:=NULL; END IF;
  END IF;
 END IF;
 IF ar.id IS NOT NULL THEN
  RETURN jsonb_build_object('id',ar.id,'epoch',ar.epoch,'revision',1,'device_id',ar.device,'scope','control','mode','keyframe',
  'expires',ar.expires,'speed',ar.consent->>'speed','used',0,'reserved',0,'attempts',0,'state',
   CASE WHEN ar.cancelled OR ar.expires<=clock_timestamp() OR NOT EXISTS(SELECT FROM app.devices WHERE id=ar.device AND control_epoch=ar.epoch)
   THEN 'stopped' ELSE 'armed' END);
 END IF;
 IF op IN ('start','dispatch') AND$q$);
 EXECUTE src;
 EXECUTE replace(pg_get_functiondef('app.sky_view(app.sky_sessions)'::regprocedure),
  $$'mode','keyframe'$$,$$'mode','keyframe','speed',s.consent->>'speed',
   'review',CASE WHEN s.state='stopped' AND s.expires>clock_timestamp() THEN
    (SELECT coalesce(ar.review,'pending') FROM app.sky_requests ar JOIN run.effects f ON f.id=s.model_effect
      JOIN app.devices d ON d.id=ar.device AND d.control_epoch=s.epoch+1
     WHERE ar.id=s.id AND f.receipt @> '{"approval_required":true}' AND NOT ar.cancelled) END$$);
 EXECUTE replace(pg_get_functiondef('app.skydive_view(app.entitlements,jsonb,uuid,timestamp with time zone)'::regprocedure),
  $$'weekly_tokens',s->'weekly_tokens'$$,$$'batch_plan',s->>'profile'='skydive.hunyuan' AND s->>'model'='hy4-flash','weekly_tokens',s->'weekly_tokens'$$);
 EXECUTE replace(pg_get_functiondef('app.accept_message(bytea,uuid,text,text,text,integer,uuid)'::regprocedure),
  'WHERE source_id=m.id AND origin=root;',$q$WHERE source_id=m.id AND origin=root;
  UPDATE app.sky_requests ar SET source_id=m.id FROM app.dm_inputs i
   WHERE i.source_id=m.id AND i.origin=root AND ar.actor=i.computer_session AND ar.bot=i.bot_id AND ar.device=i.computer_device
    AND ar.epoch=i.computer_epoch AND ar.grant_id=g.id AND ar.grant_revision=g.revision
    AND ar.source_id IS NULL AND NOT ar.cancelled AND ar.expires>clock_timestamp();$q$);
 -- 让主模型知道本条消息所指的桌面，不把批次规划交给主模型。
 EXECUTE replace(pg_get_functiondef('app.dm_manifest(uuid,uuid,jsonb)'::regprocedure),
  $$'computer',decision AND app.chat_text_allowed(root)$$,$q$
  'skydive_armed',decision AND EXISTS(SELECT FROM app.sky_requests ar JOIN app.devices d ON d.id=ar.device
    WHERE ar.source_id=(a->>'source')::uuid AND ar.bot=(a->>'bot')::uuid AND ar.grant_id=(a->>'grant')::uuid
     AND ar.grant_revision=(a->>'revision')::bigint AND ar.epoch=d.control_epoch AND NOT ar.cancelled AND ar.expires>clock_timestamp()),
  'computer',decision AND app.chat_text_allowed(root)$q$);
 EXECUTE replace(pg_get_functiondef('app.task_public(run.tasks)'::regprocedure), $$'task_state',t.state,$$,$q$
 'computer_review',CASE WHEN t.checkpoint ? 'computer' THEN (SELECT coalesce(ar.review,'pending') FROM app.sky_sessions z
  JOIN app.sky_requests ar ON ar.id=z.id JOIN run.effects f ON f.id=z.model_effect
  WHERE z.task=t.id AND f.receipt @> '{"approval_required":true}' LIMIT 1) END,
 'computer_budget',CASE WHEN t.checkpoint ? 'computer' AND t.state<>'succeeded' THEN EXISTS(
  SELECT FROM run.tasks c WHERE c.root_id=t.root_id AND c.wait_spec->>'reason'='cost_limit') END,
 'task_state',t.state,$q$);
END $patch$;

-- 复用同一笔 runtime effect 和原有 Skydive 配额算法，不创建第二个模型操作。
DO $patch$
DECLARE src text;
BEGIN
 src:=pg_get_functiondef('app.sky_hold(app.sky_sessions)'::regprocedure);
 src:=replace(src,'app.sky_hold(s app.sky_sessions)','app.batch_hold(s app.sky_sessions,f run.effects)');
 src:=split_part(src,' INSERT INTO run.effects',1)||' eid:=f.id; h:=f.intent_hash; INSERT INTO app.reservations'||split_part(src,' INSERT INTO app.reservations',2);
 EXECUTE replace(src,$$'account','local:sky'$$,$$'account','tencent:sky','mode','FULL'$$);
 src:=pg_get_functiondef('app.reserve_model(run.effects)'::regprocedure);
 src:=replace(src,'desktop boolean:=coalesce(', $q$accelerated boolean:=coalesce(f.args_ref#>>'{spec,Purpose}'='skydive',false);
 sky app.sky_sessions; card jsonb;
 desktop boolean:=accelerated OR coalesce($q$);
 src:=replace(src,'IF desktop AND (NOT working', $q$IF accelerated THEN
  IF NOT working OR s->>'Account' IS DISTINCT FROM encode(sha256(convert_to('tencent:sky','UTF8')),'hex')
   OR jsonb_array_length(s->'ToolSpecs') IS DISTINCT FROM 1 OR s#>>'{ToolSpecs,0,Name}' IS DISTINCT FROM 'action_batch'
   OR s#>>'{ToolSpecs,0,Scope}' IS DISTINCT FROM 'skydive' OR s#>>'{ToolSpecs,0,Executor}' IS DISTINCT FROM 'runtime'
   THEN RAISE insufficient_privilege; END IF;
 ELSIF desktop AND (NOT working$q$);
 src:=replace(src,$$CASE WHEN desktop THEN 'computer.hunyuan.v1'$$,$$CASE WHEN accelerated THEN 'skydive.hunyuan' WHEN desktop THEN 'computer.hunyuan.v1'$$);
 src:=replace(src,$$WHEN working THEN 'work'$$,$$WHEN accelerated THEN 'skydive' WHEN working THEN 'work'$$);
 src:=replace(src,'now_at:=clock_timestamp();',$q$now_at:=clock_timestamp();
 IF accelerated THEN
  SELECT z.* INTO STRICT sky FROM app.sky_sessions z JOIN app.devices d ON d.id=z.device AND d.control_epoch=z.epoch
   JOIN run.tasks c ON c.parent_id=z.task AND c.id=f.task_id JOIN run.tasks t ON t.id=z.task AND t.root_id=f.root_id
   JOIN app.sky_requests ar ON ar.id=z.id AND NOT ar.cancelled AND ar.source_id=(t.goal->>'source')::uuid
   JOIN app.grants gr ON gr.id=ar.grant_id AND gr.revision=z.grant_revision
   WHERE z.state='active' AND z.scope='control' AND d.mode='sky' AND d.computer_run=f.originating_run_id
    AND z.expires>now_at AND z.attempts<15 AND z.plan=(app.batch_plan(gr,true)).id
    AND NOT EXISTS(SELECT FROM app.reservations WHERE effect_id=z.model_effect AND state IN ('open','disputed')) FOR UPDATE OF z;
  SELECT benefits_snapshot->'skydive' INTO STRICT card FROM app.entitlements WHERE id=sky.plan;
  IF (app.sky_view(sky)->>'used')::bigint+(card->>'max_tokens')::bigint>(card->>'session_tokens')::bigint THEN RAISE SQLSTATE 'HS005'; END IF;
  PERFORM app.batch_hold(sky,f);
  UPDATE app.sky_sessions SET model_effect=f.id,attempts=attempts+1,revision=revision+1 WHERE id=sky.id;
  RETURN (SELECT id FROM app.reservations WHERE effect_id=f.id);
 END IF;$q$);
 EXECUTE src;
 EXECUTE replace(pg_get_functiondef('app.settle_model(uuid)'::regprocedure),
  $$CASE WHEN h.limit_snapshot->>'purpose'='skydive'$$,$$CASE WHEN h.limit_snapshot->>'account'='tencent:sky' THEN 'tencent' WHEN h.limit_snapshot->>'purpose'='skydive'$$);
 src:=pg_get_functiondef('app.publish(run.runs,uuid,text,text,uuid,bigint)'::regprocedure);
 src:=replace(src,$$IN ('work','dm.summary') AND originating_run_id=a.id$$,$$IN ('work','dm.summary','skydive') AND originating_run_id=a.id$$);
 EXECUTE replace(src,$$m.args_ref#>>'{spec,Purpose}'='work' AND NOT app.current_result$$,
  $$m.args_ref#>>'{spec,Purpose}' IN ('work','skydive') AND NOT app.current_result$$);
 src:=replace(pg_get_functiondef('app.deliver_child(run.tasks,run.events,uuid)'::regprocedure),
  $$ELSE 'work' END$$,$$WHEN EXISTS(SELECT FROM app.sky_sessions WHERE task=t.id AND model_effect=z.id) THEN 'skydive' ELSE 'work' END$$);
 EXECUTE replace(src,'SELECT jsonb_agg(jsonb_build_object(''op'',''update''', $q$
 IF m.args_ref#>>'{spec,Purpose}'='skydive' AND (m.receipt @> '{"approval_required":true}' OR m.receipt @> '{"batch_interrupted":true}') THEN
  PERFORM run.attend(t,'verification_required');
  RETURN;
 END IF;
 SELECT jsonb_agg(jsonb_build_object('op','update'$q$);
END $patch$;
REVOKE ALL ON FUNCTION app.batch_hold(app.sky_sessions,run.effects) FROM PUBLIC;
DO $patch$
DECLARE src text:=pg_get_functiondef('app.computer_access(uuid,uuid,bigint,text,jsonb)'::regprocedure);
BEGIN
 src:=replace(src,'DECLARE t run.tasks;', 'DECLARE ar app.sky_requests; s app.sky_sessions; plan app.entitlements; t run.tasks;');
 src:=replace(src,'UPDATE app.devices SET computer_run=NULL WHERE computer_run=rid', $q$
  SELECT * INTO d FROM app.devices WHERE computer_run=rid AND mode='sky' AND EXISTS(
   SELECT FROM run.runs WHERE id=rid AND claim_generation=gen AND claim_owner=worker) FOR UPDATE;
  IF FOUND THEN
   UPDATE app.sky_sessions SET state='stopped',revision=revision+1 WHERE device=d.id AND state='active' AND epoch=d.control_epoch;
   UPDATE app.devices SET computer_run=NULL,mode='watch',input_seq=0,control_holder=NULL,control_until=NULL WHERE id=d.id;
   UPDATE app.devices SET control_epoch=control_epoch+1,screen_generation=screen_generation+1 WHERE id=d.id;
  END IF;
  UPDATE app.devices SET computer_run=NULL WHERE computer_run=rid$q$);
 src:=replace(src,$$IF op='open' AND (d.id$$,$q$
 SELECT * INTO ar FROM app.sky_requests WHERE source_id=i.source_id;
 IF FOUND THEN
  IF ar.cancelled OR p->>'enabled' IS DISTINCT FROM 'true' OR ar.device IS DISTINCT FROM d.id OR ar.actor<>i.computer_session
   OR ar.bot<>t.owner_bot_id OR ar.grant_id<>g.id OR ar.grant_revision<>g.revision OR (op='open' AND ar.expires<=clock_timestamp())
   OR (ar.consent->>'speed'='fast' AND p->>'fast' IS DISTINCT FROM 'true') THEN RAISE insufficient_privilege; END IF;
  plan:=app.batch_plan(g,op='open');
  IF plan.id<>ar.plan OR op IN ('input','receipt') THEN RAISE insufficient_privilege; END IF;
  IF op<>'open' THEN
   SELECT * INTO STRICT s FROM app.sky_sessions WHERE id=ar.id AND epoch=d.control_epoch AND state='active'
    AND device=d.id AND task=t.id AND d.mode='sky' AND actor=d.control_holder AND expires>clock_timestamp();
  END IF;
 END IF;
 IF op='open' AND (d.id$q$);
 src:=replace(src,$$OR d.mode NOT IN ('watch','stopped')$$,$$OR (s.id IS NULL AND d.mode NOT IN ('watch','stopped'))$$);
 src:=replace(src,$$UPDATE app.devices SET computer_run=rid,mode='watch'$$,$q$
  IF ar.id IS NOT NULL THEN
   IF ar.epoch<>d.control_epoch THEN RAISE insufficient_privilege; END IF;
   INSERT INTO app.sky_sessions(id,device,actor,task,task_revision,plan,grant_revision,epoch,scope,state,request_key,consent,expires)
    VALUES(ar.id,d.id,ar.actor,t.id,t.revision,ar.plan,g.revision,d.control_epoch+1,'control','active',ar.request_key,ar.consent,
     least(t.deadline,plan.effective_until,g.expires_at,b.lease_until,clock_timestamp()+make_interval(secs=>(plan.benefits_snapshot#>>'{skydive,session_seconds}')::int)))
    RETURNING * INTO s;
   UPDATE app.devices SET input_seq=0,control_holder=ar.actor,control_until=s.expires,control_epoch=s.epoch,screen_generation=screen_generation+1 WHERE id=d.id;
  END IF;
  UPDATE app.devices SET computer_run=rid,mode=CASE WHEN ar.id IS NULL THEN 'watch' ELSE 'sky' END$q$);
 src:=replace(src,$$OR d.mode<>'watch'$$,$$OR (s.id IS NULL AND d.mode<>'watch')$$);
 src:=replace(src,$$IF op='input' THEN$$,$q$
 IF op='batch' THEN
  IF s.id IS NULL OR NOT EXISTS(SELECT FROM run.effects f JOIN app.reservations h ON h.effect_id=f.id
   WHERE f.id=s.model_effect AND f.originating_run_id=rid AND f.request_id=(p->>'request')::uuid AND f.state='dispatching'
    AND f.args_ref#>>'{spec,Purpose}'='skydive' AND f.args_ref#>>'{spec,ToolSpecs,0,Target}'=p->>'frame_id'
    AND h.state='open' AND h.expires_at>clock_timestamp()) THEN RAISE insufficient_privilege; END IF;
  UPDATE app.devices SET input_seq=input_seq+1 WHERE id=d.id RETURNING input_seq INTO seqno;
  INSERT INTO app.sky_batches VALUES((p->>'request')::uuid,s.id,rid,d.control_epoch,seqno,p->>'frame');
  task_step:='batch';
 ELSIF op='input' THEN$q$);
 EXECUTE replace(src,$$'seq',seqno,$$,$$'seq',seqno,'speed',s.consent->>'speed',$$);
END $patch$;
-- +goose StatementEnd

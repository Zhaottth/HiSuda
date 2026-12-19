-- +goose Up
-- +goose StatementBegin
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
GRANT EXECUTE ON FUNCTION run.child_live(uuid,uuid,bigint) TO hisuda_owner;
CREATE OR REPLACE FUNCTION run.schema_ready() RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,pg_temp AS $$
 SELECT (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS NOT DISTINCT FROM ARRAY(SELECT generate_series(0,110)::bigint)
$$;
DO $patch$
DECLARE src text:=pg_get_functiondef('run.read_task_context(uuid,uuid,bigint,uuid,bigint,uuid[],integer,integer)'::regprocedure);
BEGIN
 EXECUTE replace(src,'IF max_output=1536 THEN',$q$
  IF EXISTS(SELECT FROM run.tasks w WHERE w.id=a.task_id AND w.checkpoint @> '{"computer":true}') THEN
   page:=jsonb_set(page,'{brief,computer}','true');
  END IF;
  IF max_output=1536 THEN$q$);
END $patch$;
SET LOCAL ROLE hisuda_owner;
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;

-- 锁定原始私聊的会话及发送时的控制代次，不持久化令牌、截图和键入内容。
ALTER TABLE app.dm_inputs ADD COLUMN computer_session uuid, ADD COLUMN computer_device uuid, ADD COLUMN computer_epoch bigint,
 ADD COLUMN computer_claim uuid, ADD COLUMN computer_fenced boolean;
CREATE UNIQUE INDEX computer_claim_once ON app.dm_inputs(computer_claim) WHERE computer_claim IS NOT NULL;
CREATE TABLE app.computer_steps(
 request_id uuid PRIMARY KEY, run_id uuid NOT NULL REFERENCES run.runs(id),
 device uuid NOT NULL REFERENCES app.devices(id), epoch bigint NOT NULL, seq bigint NOT NULL,
 kind text NOT NULL, frame text NOT NULL, at timestamptz NOT NULL DEFAULT clock_timestamp(),
 outcome text NOT NULL DEFAULT 'pending' CHECK(outcome IN ('pending','confirmed','stale')), finished timestamptz
);
ALTER TABLE app.computer_steps ENABLE ROW LEVEL SECURITY;
ALTER TABLE app.computer_steps FORCE ROW LEVEL SECURITY;
CREATE POLICY computer_steps_owner ON app.computer_steps TO hisuda_owner USING(true) WITH CHECK(true);
REVOKE ALL ON app.computer_steps FROM PUBLIC,hisuda_api,hisuda_runtime;
ALTER TABLE app.devices ADD COLUMN computer_run uuid REFERENCES run.runs(id);
CREATE FUNCTION app.computer_grant(g app.grants) RETURNS boolean LANGUAGE sql STABLE SET search_path=pg_catalog,pg_temp AS $$
 SELECT g.actions @> ARRAY['task.child','task.chat_text','desktop.open','device.control','device.manage','device.view','box.control','computer.work']
 AND g.constraints->>'computer_account' ~ '^[a-f0-9]{64}$'
 AND NOT g.constraints ?| ARRAY['work_parts','work_read','chat_parts','text_output']
$$;
REVOKE ALL ON FUNCTION app.computer_grant(app.grants) FROM PUBLIC;

DO $patch$
DECLARE src text;
BEGIN
 src:=pg_get_functiondef('app.accept_message(bytea,uuid,text,text,text,integer,uuid)'::regprocedure);
 EXECUTE replace(src,'VALUES(t,(auth->>''bot'')::uuid,room,n,m.id,ev,root,app.current_share(room,g.id));',$q$
 VALUES(t,(auth->>'bot')::uuid,room,n,m.id,ev,root,app.current_share(room,g.id));
 IF app.computer_grant(g) THEN
  UPDATE app.dm_inputs SET computer_session=(SELECT id FROM app.auth_sessions WHERE token_hash=token),
   (computer_device,computer_epoch)=(SELECT id,control_epoch FROM app.devices WHERE tenant_id=t
   AND owner_user_id=u AND state='active' AND kind='cloud_desktop')
  WHERE source_id=m.id AND origin=root;
 END IF;$q$);
 src:=pg_get_functiondef('app.dm_manifest(uuid,uuid,jsonb)'::regprocedure);
 EXECUTE replace(src,'CASE WHEN spec IS NULL THEN jsonb_build_object(''recipient_dm'',',$q$CASE WHEN spec IS NULL THEN jsonb_build_object(
  'computer',decision AND app.chat_text_allowed(root) AND EXISTS(SELECT FROM app.grants p JOIN app.dm_inputs i
    ON i.source_id=(a->>'source')::uuid AND i.origin=root WHERE p.id=(a->>'grant')::uuid AND i.computer_session IS NOT NULL AND app.computer_grant(p)),
  'recipient_dm',$q$);
 src:=pg_get_functiondef('app.submit_immediate_actions(run.runs,run.effects,jsonb,jsonb)'::regprocedure);
 src:=replace(src,$q$OR (item ? 'mode')<>(item ? 'task_id') OR item ? 'mode' AND (item->>'mode'<>'amend' OR item ? 'target_bot_id')$q$,
 $q$OR CASE WHEN item->>'mode'='computer' THEN item-'op'-'mode'<>'{}' OR jsonb_array_length(args->'actions')<>1
    ELSE (item ? 'mode')<>(item ? 'task_id') OR item ? 'mode' AND (item->>'mode'<>'amend' OR item ? 'target_bot_id') END$q$);
 EXECUTE replace(src,'IF app.chat_text_allowed(a.root_id) AND NOT t.checkpoint ? ''parts'' THEN',$q$
 IF item->>'mode'='computer' THEN
  IF NOT (app.computer_grant(g) AND app.chat_text_allowed(a.root_id) AND EXISTS(SELECT FROM app.dm_inputs
    WHERE source_id=action_source AND origin=a.root_id AND computer_session IS NOT NULL)) IS TRUE THEN RAISE insufficient_privilege; END IF;
  PERFORM app.require_computer(g);
  UPDATE run.tasks SET checkpoint=checkpoint||'{"computer":true,"computer_steps":[]}' WHERE id=t.id;
 ELSIF app.chat_text_allowed(a.root_id) AND NOT t.checkpoint ? 'parts' THEN$q$);
 src:=pg_get_functiondef('run.admit_child(uuid,uuid,bigint,text)'::regprocedure);
 EXECUTE replace(src,'expiry:=least(t.deadline,clock_timestamp()+interval ''15 seconds'');',$q$expiry:=least(t.deadline,clock_timestamp()+
   CASE WHEN t.checkpoint ? 'computer' THEN interval '200 seconds' ELSE interval '15 seconds' END);$q$);
 src:=pg_get_functiondef('app.task_public(run.tasks)'::regprocedure);
 EXECUTE replace(src,'''task_state'',t.state,',$q$'computer_fenced',CASE WHEN t.checkpoint ? 'computer' AND t.state<>'succeeded'
   THEN (SELECT computer_fenced FROM app.dm_inputs WHERE source_id=(t.goal->>'source')::uuid AND origin=t.root_id) END,
  'computer_steps',t.checkpoint->'computer_steps','task_state',t.state,$q$);
END $patch$;

-- 只给当前持有设备、读完本次上下文的工作子任务开放视觉工具。沿用原价卡、预占、结算。
DO $patch$
DECLARE src text:=pg_get_functiondef('app.reserve_model(run.effects)'::regprocedure);
BEGIN
 src:=replace(src,'working boolean:=EXISTS(', $q$desktop boolean:=coalesce(f.args_ref#>>'{spec,ModelConfigVersion}'='computer.hunyuan.v1',false);
 working boolean:=EXISTS($q$);
 src:=replace(src,'IF session_user<>''hisuda_runtime''',$q$
 IF desktop AND (NOT working OR s->>'Purpose' IS DISTINCT FROM 'work' OR s->>'OutputMode' IS DISTINCT FROM 'text'
  OR NOT EXISTS(SELECT FROM run.tasks c JOIN run.tasks t ON t.id=c.parent_id AND t.root_id=c.root_id
   JOIN app.grants p ON p.id=(t.authority_ref->>'grant')::uuid JOIN app.devices d ON d.computer_run=f.originating_run_id
   WHERE c.id=f.task_id AND t.checkpoint @> '{"computer":true}' AND app.computer_grant(p)
    AND d.mode='watch' AND d.state='active' AND d.desktop_bot=t.owner_bot_id AND d.owner_user_id=p.principal_id
    AND s->>'Account'=p.constraints->>'computer_account' AND jsonb_array_length(s->'ToolSpecs')=9
    AND NOT EXISTS(SELECT FROM jsonb_array_elements(s->'ToolSpecs') x WHERE x->>'Scope' IS DISTINCT FROM 'computer'
     OR x->>'Executor' IS DISTINCT FROM 'runtime' OR coalesce(x->>'Name','') NOT IN ('computer_screenshot','computer_click',
     'computer_double_click','computer_move','computer_drag','computer_scroll','computer_type','computer_key','computer_wait')))
  OR (SELECT count(*) FROM run.effects WHERE originating_run_id=f.originating_run_id AND kind='model')>15)
 THEN RAISE insufficient_privilege; END IF;
 IF session_user<>'hisuda_runtime'$q$);
 src:=replace(src,'(CASE WHEN jsonb_typeof(s->''ToolSpecs'')','(CASE WHEN desktop THEN ''computer.hunyuan.v1'' WHEN jsonb_typeof(s->''ToolSpecs'')');
 src:=replace(src,'(''gpt-6.3-astra''::text,','(CASE WHEN desktop THEN ''hy4-flash'' ELSE ''gpt-6.3-astra''::text END,');
 src:=replace(src,'IF s->>''Account'' IS DISTINCT FROM g.authority_snapshot->>''account'' OR s->>''OutputMode''','IF NOT desktop AND s->>''Account'' IS DISTINCT FROM g.authority_snapshot->>''account'' OR s->>''OutputMode''');
 src:=replace(src,'OR coalesce(s->''ToolSpecs'',''null'') NOT IN','OR NOT desktop AND coalesce(s->''ToolSpecs'',''null'') NOT IN');
 src:=replace(src,$r$AND CASE WHEN s->>'Purpose'='dm.summary' THEN$r$,$q$AND CASE WHEN desktop THEN
        t.checkpoint ? 'computer' AND c.parent_id=t.id
        AND split_part(s#>>'{Messages,1,content}',chr(10),1)='frame_id='||(s#>>'{ToolSpecs,0,Target}')
        AND encode(sha256(convert_to(substr(s#>>'{Messages,1,content}',strpos(s#>>'{Messages,1,content}',chr(10))+1),'UTF8')),'hex')=v.sha256
       WHEN s->>'Purpose'='dm.summary' THEN$q$);
 src:=replace(src,'AND adopted_by IS NULL;', 'AND (adopted_by IS NULL OR desktop);');
 src:=replace(src,'+256;', '+256+CASE WHEN desktop THEN 4096 ELSE 0 END;');
 EXECUTE src;
END $patch$;

-- 主动接管、登录保护和停止提升代次，旧 child 不可在归还后重新取得设备。
CREATE FUNCTION app.computer_fence() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
BEGIN
 IF NEW.control_epoch<>OLD.control_epoch THEN
  IF OLD.computer_run IS NOT NULL THEN
   UPDATE app.dm_inputs SET computer_fenced=true WHERE computer_claim=OLD.computer_run;
  END IF;
  NEW.computer_run:=NULL;
 END IF;
 RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION app.computer_fence() FROM PUBLIC;
CREATE TRIGGER computer_fence BEFORE UPDATE OF control_epoch ON app.devices FOR EACH ROW EXECUTE FUNCTION app.computer_fence();

CREATE FUNCTION app.computer_access(rid uuid,worker uuid,gen bigint,op text,p jsonb) RETURNS jsonb
 LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE t run.tasks; i app.dm_inputs; d app.devices; b app.boxes; g app.grants; tok bytea; grant_data jsonb;
 req jsonb; operation_name text; effect uuid; task_step text; who uuid; seqno bigint; old run.effects;
BEGIN
 IF NOT app.customer_ready() THEN RAISE insufficient_privilege; END IF;
 IF op='close' THEN
  UPDATE app.devices SET computer_run=NULL WHERE computer_run=rid AND EXISTS(
   SELECT FROM run.runs WHERE id=rid AND claim_generation=gen AND claim_owner=worker);
  RETURN '{}';
 END IF;
 SELECT w.* INTO STRICT t FROM run.runs a JOIN run.tasks c ON c.id=a.task_id JOIN run.tasks w ON w.id=c.parent_id
  WHERE a.id=rid AND w.kind='work' AND w.checkpoint @> '{"computer":true}' AND w.root_id=a.root_id
   AND w.checkpoint->'constraint_revision'=c.checkpoint->'constraint_revision'
   AND run.child_live(rid,worker,gen) AND NOT app.pending_input(w);
 SELECT * INTO STRICT i FROM app.dm_inputs WHERE source_id=(t.goal->>'source')::uuid AND origin=t.root_id AND bot_id=t.owner_bot_id;
 SELECT token_hash INTO STRICT tok FROM app.auth_sessions WHERE id=i.computer_session;
 g:=app.authorize(tok,'computer.work',t.owner_bot_id);
 IF g.id::text IS DISTINCT FROM t.authority_ref->>'grant' OR g.revision::text IS DISTINCT FROM t.authority_ref->>'revision'
  OR app.computer_grant(g) IS NOT TRUE THEN RAISE insufficient_privilege; END IF;
 PERFORM app.require_computer(g);
 who:=g.principal_id;
 SELECT * INTO b FROM app.boxes WHERE owner_account_id=who AND tenant_id=g.tenant_id AND scope_kind='personal'
 AND box_kind='computer' AND observed_state<>'destroyed';
 SELECT * INTO d FROM app.devices WHERE owner_user_id=who AND tenant_id=g.tenant_id AND kind='cloud_desktop' AND state='active' FOR UPDATE;
 IF op='open' AND (d.id IS NULL OR b.observed_state='paused') THEN
  -- 使用原产品队列及原键。已下发但回执未知时只查询，不能重复建机。
  IF i.computer_device IS NOT NULL AND d.id IS DISTINCT FROM i.computer_device THEN RAISE insufficient_privilege; END IF;
  IF b.id IS NULL THEN req:='{"action":"open","cpu_millicores":1000,"memory_mib":1024}';
  ELSIF b.observed_state='paused' THEN req:=jsonb_build_object('action','resume','box_id',b.id,'generation',b.generation);
  ELSIF b.observed_state='running' THEN
   req:=jsonb_build_object('action','desktop','box_id',b.id,'generation',b.generation,'locale',
    (SELECT CASE WHEN locale IN ('zh-CN','zh-TW') THEN locale ELSE 'en' END FROM app.users WHERE id=who));
  ELSE RETURN '{"pending":true}'; END IF;
  operation_name:='computer.'||t.id||'.'||(req->>'action');
  SELECT * INTO old FROM run.effects WHERE operation_key='box/'||who||'/'||operation_name AND tenant_id=g.tenant_id;
  IF NOT FOUND THEN effect:=app.box_submit(tok,t.owner_bot_id,operation_name,req,(p->>'capacity')::int);
  ELSIF old.state NOT IN ('prepared','dispatching','pending') THEN RAISE SQLSTATE 'HS001'; END IF;
  RETURN '{"pending":true}';
 END IF;
 IF d.id IS NULL OR d.desktop_bot IS DISTINCT FROM t.owner_bot_id OR d.box_id IS DISTINCT FROM b.id
  OR d.box_generation<>b.generation OR d.mode NOT IN ('watch','stopped') THEN RAISE insufficient_privilege; END IF;
 IF op='open' THEN
  IF (i.computer_device IS NULL AND d.control_epoch<>1) OR (i.computer_device IS NOT NULL AND
   (i.computer_device<>d.id OR i.computer_epoch<>d.control_epoch)) OR d.computer_run IS NOT NULL
   OR EXISTS(SELECT FROM app.computer_steps WHERE device=d.id AND outcome='pending')
   OR EXISTS(SELECT FROM run.effects WHERE originating_run_id=rid AND kind='model') THEN RAISE insufficient_privilege; END IF;
  UPDATE app.dm_inputs SET computer_claim=rid WHERE source_id=i.source_id AND origin=i.origin AND computer_claim IS NULL;
  IF NOT FOUND THEN RAISE insufficient_privilege; END IF;
  UPDATE app.devices SET computer_run=rid,mode='watch' WHERE id=d.id RETURNING * INTO d;
 ELSIF d.computer_run IS DISTINCT FROM rid OR d.mode<>'watch' OR d.id::text IS DISTINCT FROM p->>'device'
   OR d.control_epoch::text IS DISTINCT FROM p->>'epoch' THEN RAISE insufficient_privilege;
 END IF;
 grant_data:=app.desktop_access(tok,d.id,d.control_epoch,'view',0);
 seqno:=d.input_seq;
 IF op='input' THEN
  IF NOT EXISTS(SELECT FROM run.effects f WHERE f.originating_run_id=rid AND f.request_id=(p->>'request')::uuid
   AND f.kind='model' AND f.state='succeeded' AND f.receipt->>'finish'='tool_calls'
   AND f.receipt->>'screen_digest'=p->>'frame' AND f.receipt->>'tool'=p->>'tool'
   AND f.args_ref#>>'{spec,ModelConfigVersion}'='computer.hunyuan.v1'
   AND f.receipt->>'frame_id'=f.args_ref#>>'{spec,ToolSpecs,0,Target}')
   OR EXISTS(SELECT FROM app.computer_steps WHERE device=d.id AND outcome='pending') THEN RAISE insufficient_privilege; END IF;
  IF p->>'kind' NOT IN ('wait','screenshot') THEN
   UPDATE app.devices SET input_seq=input_seq+1 WHERE id=d.id RETURNING input_seq INTO seqno;
  END IF;
  INSERT INTO app.computer_steps(request_id,run_id,device,epoch,seq,kind,frame)
   VALUES((p->>'request')::uuid,rid,d.id,d.control_epoch,seqno,p->>'kind',p->>'frame');
 ELSIF op='receipt' THEN
  UPDATE app.computer_steps SET outcome=p->>'outcome',finished=clock_timestamp()
   WHERE request_id=(p->>'request')::uuid AND run_id=rid AND device=d.id AND epoch=d.control_epoch AND outcome='pending'
    AND seq=(p->>'ack')::bigint RETURNING CASE WHEN outcome='stale' THEN 'stale' ELSE kind END INTO STRICT task_step;
 ELSIF op='observed' THEN task_step:='view';
 ELSIF op NOT IN ('open','check','frame') THEN RAISE check_violation;
 END IF;
 IF task_step IS NOT NULL THEN
  UPDATE run.tasks SET revision=revision+1,updated_at=clock_timestamp(),
   checkpoint=jsonb_set(checkpoint,'{computer_steps}',(checkpoint->'computer_steps')||to_jsonb(task_step)) WHERE id=t.id;
 END IF;
 RETURN grant_data||jsonb_build_object('device',d.id,'seq',seqno,'account',g.constraints->>'computer_account');
END $$;
REVOKE ALL ON FUNCTION app.computer_access(uuid,uuid,bigint,text,jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.computer_access(uuid,uuid,bigint,text,jsonb) TO hisuda_api;
-- 保留旧会话及回执供审计，撤销三应用启动路径。
REVOKE EXECUTE ON FUNCTION app.sky_launch(bytea,jsonb,boolean) FROM hisuda_api;
-- +goose StatementEnd

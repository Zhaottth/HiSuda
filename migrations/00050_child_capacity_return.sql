-- +goose Up
-- +goose StatementBegin
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.schema_ready() RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,pg_temp AS $$
 SELECT (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS NOT DISTINCT FROM ARRAY(SELECT generate_series(0,50)::bigint)
$$;
CREATE OR REPLACE FUNCTION run.step_lease(rid uuid,worker uuid,gen bigint,action text)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE a run.runs:=run.fence(rid,worker,gen); expiry timestamptz; holder uuid; c run.tasks; t run.tasks;
BEGIN
 IF action='renew' THEN
  SELECT least(deadline,clock_timestamp()+interval '15 seconds') INTO expiry FROM run.root_scopes WHERE id=a.root_id;
  holder:=rid;
  UPDATE run.runs SET claim_until=expiry,revision=revision+1 WHERE id=rid;
 ELSIF action IN ('succeeded','interrupted','failed','yielded','cancelled') THEN
  UPDATE run.runs SET state=action,ended_at=clock_timestamp(),revision=revision+1 WHERE id=rid;
  -- 模型槽在领取后被占用，只有未派发的分支可退回原队列，首启不退还。
  IF a.mode='work' AND action='yielded' AND NOT EXISTS(SELECT FROM run.effects WHERE task_id=a.task_id) THEN
   SELECT * INTO STRICT c FROM run.tasks WHERE id=a.task_id AND kind='child' AND state='running' AND root_id=a.root_id;
   SELECT * INTO STRICT t FROM run.tasks WHERE id=c.parent_id AND state='running' AND root_id=a.root_id
    AND checkpoint->'constraint_revision'=c.checkpoint->'constraint_revision';
   UPDATE run.tasks SET state='ready',revision=revision+1,wait_spec=jsonb_build_object('type','attention',
    'reason','queued','help_key',id||'/capacity','deadline',deadline)
    WHERE id=c.id OR (id=t.id AND NOT t.checkpoint ? 'parts');
   UPDATE run.events SET state='ready',revision=revision+1,available_at=clock_timestamp()+interval '100 milliseconds'
    WHERE id=a.event_refs[1] AND root_id=a.root_id AND task_id=t.id AND state='done' AND source='dm'
      AND kind='task_resume' AND payload @> '{"child":true}';
   IF NOT FOUND THEN RAISE SQLSTATE 'HS002'; END IF;
  END IF;
  PERFORM pg_notify('hisuda_ready','');
 ELSE RAISE check_violation; END IF;
 UPDATE run.sessions SET writer_until=expiry,writer_owner=holder,revision=revision+1 WHERE id=a.session_id;
 UPDATE run.bot_leases SET expires_at=expiry,owner_run_id=holder,revision=revision+1 WHERE owner_run_id=rid;
END $$;

SET LOCAL ROLE hisuda_owner;

CREATE OR REPLACE FUNCTION run.admit_child(ev uuid,worker uuid,gen bigint,account text)
 RETURNS TABLE(rid uuid,root uuid,run_gen bigint,sid uuid,head bigint,room text,src text,requirements bigint)
 LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE e run.events; t run.tasks; c run.tasks; r run.root_scopes; s run.sessions; data jsonb; expiry timestamptz;
BEGIN
 IF session_user<>'hisuda_runtime' OR current_database()<>'hisuda_test' OR NOT run.schema_ready() THEN RAISE insufficient_privilege; END IF;
 SELECT * INTO STRICT e FROM run.events WHERE id=ev AND state='claimed' AND claim_owner=worker AND claim_generation=gen
  AND claim_until>clock_timestamp() AND consumer='runtime' AND (source='child_done' OR
   source='dm' AND kind='task_resume' AND payload @> '{"child":true}');
 SELECT * INTO STRICT t FROM run.tasks WHERE id=e.task_id AND kind='work' AND checkpoint @> '{"worker":true}'
   AND root_id=e.root_id AND owner_bot_id=e.bot_id;
 t:=app.lock_task_control(t);
 SELECT * INTO STRICT r FROM run.root_scopes WHERE id=e.root_id;
 PERFORM FROM run.events WHERE id=ev AND state='claimed' AND claim_owner=worker AND claim_generation=gen
  AND claim_until>clock_timestamp() FOR UPDATE;
 IF NOT FOUND THEN RAISE SQLSTATE 'HS002'; END IF;
 root:=t.root_id;room:=t.authority_ref->>'room';src:=t.goal->>'source';requirements:=(t.checkpoint->>'constraint_revision')::bigint;
 run_gen:=0;sid:=t.session_id;head:=0;
 IF t.state NOT IN ('ready','running') OR t.cancel_epoch<>0 OR t.deadline<=clock_timestamp() OR r.state<>'active'
  OR r.cancel_epoch<>0 OR NOT app.work_allowed(root) OR t.authority_ref->>'account' IS DISTINCT FROM account
  OR NOT EXISTS(SELECT FROM app.occurrences o JOIN app.automations rule ON rule.id=o.automation_id
   WHERE o.root_id=t.root_id AND o.event_id=r.origin_event_id AND o.status='accepted'
   AND t.checkpoint->>'rule'=rule.id::text AND o.definition_version=rule.definition_version
   AND rule.state='active' AND rule.definition->>'Mode'='auto' AND rule.expires_at>clock_timestamp())
  AND NOT EXISTS(SELECT FROM run.effects f WHERE f.root_id=t.root_id AND f.action='SendMessage' AND f.state='succeeded'
    AND f.args_ref#>>'{call,Name}'='TaskAction' AND (f.receipt ? 'message_id' OR f.receipt @> '{"silent":true,"policy":"on_completion"}')
    AND EXISTS(SELECT FROM jsonb_array_elements(f.receipt->'items') i WHERE i->>'task_id'=t.id::text AND i->>'status'='accepted'))
 THEN
  UPDATE run.events SET state='dead',last_error='worker_scope_changed',claim_owner=NULL,claim_until=NULL WHERE id=ev;
  RETURN NEXT;RETURN;
 END IF;
 PERFORM app.dm_manifest(root,t.session_id,NULL);
 IF t.pause_requested_at IS NOT NULL OR app.pending_input(t) OR e.source='dm' AND (
   (SELECT draining FROM run.worker_gate FOR SHARE) OR NOT app.child_capacity(t)) THEN
  UPDATE run.events SET state='ready',claim_owner=NULL,claim_until=NULL,available_at=clock_timestamp()+interval '1 second' WHERE id=ev;
  RETURN NEXT;RETURN;
 END IF;
 IF e.source='child_done' THEN
  -- 早到的完成回执先消费。根锁内最后一个收齐时只发一次。
  IF t.checkpoint ? 'parts' AND (EXISTS(SELECT FROM run.tasks WHERE parent_id=t.id AND state IN ('running','waiting','ready'))
    OR EXISTS(SELECT FROM run.events WHERE task_id=t.id AND source='child_done' AND id<>ev AND state IN ('ready','claimed'))) THEN
   NULL;
  ELSIF e.payload->>'state'='succeeded' AND (e.payload->>'revision')::bigint=requirements
    AND NOT EXISTS(SELECT FROM run.tasks WHERE parent_id=t.id AND state<>'succeeded') THEN
   PERFORM app.deliver_child(t,e,worker);
   UPDATE run.root_scopes SET state='closed',revision=revision+1 WHERE id=t.root_id AND state='active'
    AND NOT EXISTS(SELECT FROM run.tasks WHERE root_id=t.root_id AND state IN ('waiting','running','ready'));
  ELSE
   UPDATE run.tasks SET state='failed',revision=revision+1 WHERE id=t.id AND state='running';
  END IF;
 ELSE
  IF t.checkpoint ? 'parts' THEN
   SELECT * INTO c FROM run.tasks WHERE parent_id=t.id AND root_id=t.root_id AND id=(e.payload->>'assignment')::uuid
    AND spawn_key=e.dedupe_key AND state='ready' AND kind='child' AND authority_ref=t.authority_ref
    AND checkpoint->'part'=e.payload->'part' AND checkpoint->'parts'=t.checkpoint->'parts'
    AND checkpoint->'constraint_revision'=t.checkpoint->'constraint_revision' AND cancel_epoch=0 AND deadline>clock_timestamp()
    AND pause_requested_at IS NULL FOR UPDATE;
   IF NOT FOUND OR t.wait_generation<>(e.payload->>'generation')::bigint THEN
    UPDATE run.events SET state='dead',claim_owner=NULL,claim_until=NULL,last_error='assignment_changed' WHERE id=ev;
    RETURN NEXT; RETURN;
   END IF;
   -- 事件可能被不同进程先后领走。后面的分项不得越过尚在准入的前项。
   IF EXISTS(SELECT FROM run.tasks earlier WHERE earlier.parent_id=t.id AND (
      earlier.state='ready' OR earlier.state='running' AND NOT EXISTS(
       SELECT FROM run.effects sent WHERE sent.task_id=earlier.id AND sent.kind='model' AND sent.dispatch_generation>0))
     AND (earlier.checkpoint->>'part')::int<(c.checkpoint->>'part')::int) THEN
    UPDATE run.events SET state='ready',claim_owner=NULL,claim_until=NULL,available_at=clock_timestamp()+interval '50 milliseconds' WHERE id=ev;
    RETURN NEXT; RETURN;
   END IF;
   IF EXISTS(SELECT FROM run.effects WHERE root_id=t.root_id AND state IN ('unknown','pending')) THEN
    PERFORM run.attend(t,'verification_required');
    UPDATE run.events SET state='ready',claim_owner=NULL,claim_until=NULL,available_at=clock_timestamp()+interval '1 second' WHERE id=ev;
    RETURN NEXT; RETURN;
   END IF;
  ELSIF t.state<>'ready' OR t.wait_generation<>(e.payload->>'generation')::bigint
    OR EXISTS(SELECT FROM run.tasks WHERE parent_id=t.id AND state<>'ready')
    OR EXISTS(SELECT FROM run.effects WHERE root_id=t.root_id AND state IN ('unknown','dispatching','pending'))
   THEN RAISE SQLSTATE 'HS003'; END IF;
  expiry:=least(t.deadline,clock_timestamp()+interval '15 seconds');
  rid:=uuidv7();
  SELECT coalesce(max(claim_generation),0)+1 INTO run_gen FROM run.runs WHERE root_id=t.root_id;
  IF NOT t.checkpoint ? 'parts' THEN
   SELECT * INTO c FROM run.tasks WHERE parent_id=t.id AND kind='child' AND state='ready' AND first_run_id IS NOT NULL
    AND authority_ref=t.authority_ref AND checkpoint->'constraint_revision'=t.checkpoint->'constraint_revision' FOR UPDATE;
  END IF;
  IF c.id IS NOT NULL THEN
   IF c.first_run_id IS NULL THEN
    UPDATE run.root_scopes SET children_started=children_started+1 WHERE id=t.root_id
      AND children_started<least(8,max_children,children_created);
    IF NOT FOUND THEN RAISE SQLSTATE 'HS005'; END IF;
    UPDATE run.tasks SET first_run_id=rid,first_started_at=clock_timestamp() WHERE id=c.id AND first_run_id IS NULL;
    IF NOT FOUND THEN RAISE SQLSTATE 'HS003'; END IF;
   END IF;
   UPDATE run.sessions SET writer_owner=rid,writer_until=expiry,writer_epoch=writer_epoch+1
    WHERE id=c.session_id AND writer_owner IS NULL AND scope_ref->>'task'=c.id::text RETURNING * INTO STRICT s;
   sid:=s.id;
   UPDATE run.tasks SET state='running',wait_spec=NULL,revision=revision+1 WHERE id=c.id;
  ELSE
  IF EXISTS(SELECT FROM run.tasks WHERE parent_id=t.id) THEN RAISE SQLSTATE 'HS003'; END IF;
  c.id:=uuidv7();
  INSERT INTO run.sessions(tenant_id,bot_tenant_id,bot_id,kind,config_version,scope_ref,writer_epoch,writer_owner,writer_until)
   SELECT tenant_id,tenant_id,bot_id,'child',config_version,jsonb_build_object('schema_version',1,'purpose','work',
     'root',t.root_id,'task',c.id),1,rid,expiry FROM run.sessions WHERE id=t.session_id RETURNING * INTO STRICT s;
  sid:=s.id;
  UPDATE run.root_scopes SET children_started=children_started+1 WHERE id=t.root_id AND children_started<least(8,max_children);
  IF NOT FOUND THEN RAISE SQLSTATE 'HS005'; END IF;
  INSERT INTO run.tasks(id,tenant_id,root_id,parent_id,owner_bot_tenant_id,owner_bot_id,session_id,kind,goal,constraints,
   authority_ref,state,checkpoint,request_hash,deadline,first_run_id,first_started_at,spawn_key)
  VALUES(c.id,t.tenant_id,t.root_id,t.id,t.tenant_id,t.owner_bot_id,sid,'child',t.goal,t.constraints,t.authority_ref,
   'running',t.checkpoint-'plan',t.request_hash,t.deadline,rid,clock_timestamp(),e.dedupe_key) RETURNING * INTO c;
  END IF;
  INSERT INTO run.runs(id,tenant_id,root_id,session_id,mode,event_refs,claim_owner,claim_generation,claim_until,
   session_writer_epoch,root_cancel_epoch,checkpoint,task_id,foreground)
  VALUES(rid,t.tenant_id,t.root_id,sid,'work',ARRAY[ev],worker,run_gen,expiry,s.writer_epoch,r.cancel_epoch,'{"schema_version":1}',c.id,false);
  UPDATE run.tasks SET state='running',wait_spec=NULL,revision=revision+1 WHERE id=t.id AND state='ready';
  data:=jsonb_build_object('kind','user_input','input',src,'mode','direct','message',jsonb_build_object('role','user','content',src));
  IF s.next_seq=1 THEN head:=run.write_fact(s,rid,t.root_id,ev,'input/'||src,data);
  ELSE head:=s.next_seq; END IF;
 END IF;
 UPDATE run.events SET state='done',claim_owner=NULL,claim_until=NULL,revision=revision+1 WHERE id=ev;
 RETURN NEXT;
END $$;

REVOKE CREATE ON SCHEMA run FROM hisuda_execution;
-- +goose StatementEnd

-- +goose Up
-- +goose StatementBegin
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.schema_ready() RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,pg_temp AS $$
 SELECT (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS NOT DISTINCT FROM ARRAY(SELECT generate_series(0,48)::bigint)
$$;

CREATE OR REPLACE FUNCTION run.late_fact(op text,attempt bigint,rid uuid,worker uuid,proof jsonb) RETURNS boolean
 LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE s run.sessions; observation jsonb;
BEGIN
 -- 子会话不能借用 Main。只收原写者、同一派发代次的补证，不更改终态和写权。
 IF EXISTS(SELECT FROM run.runs WHERE id=rid AND mode='work') THEN
  SELECT v.* INTO s FROM run.runs a JOIN run.sessions v ON v.id=a.session_id AND v.kind='child'
   JOIN run.effects f ON f.originating_run_id=a.id AND f.session_id=v.id AND f.task_id=a.task_id
    AND f.tenant_id=a.tenant_id AND f.root_id=a.root_id AND f.operation_key=op AND f.kind='model'
    AND f.dispatch_generation=attempt AND replace(f.request_id::text,'-','')=proof->>'request'
   WHERE a.id=rid AND a.mode='work' AND a.claim_owner=worker AND v.scope_ref->>'task'=a.task_id::text
    AND v.scope_ref->>'root'=a.root_id::text AND run.schema_ready();
  IF NOT FOUND THEN RETURN false; END IF;
 ELSE s:=run.run_session(rid); END IF;
 observation:=jsonb_build_object('phase','late','generation',attempt,'run',rid,'proof',proof);
 UPDATE run.effects f SET dispatch_evidence=jsonb_set(dispatch_evidence,'{events}',(dispatch_evidence->'events')||observation)
 WHERE f.session_id=s.id AND f.operation_key=op AND f.executor='runtime'
 AND f.dispatch_evidence->'events' @> jsonb_build_array(jsonb_build_object('run',rid,'generation',attempt,'phase','authorized'))
 AND EXISTS(SELECT FROM run.runs WHERE id=rid AND session_id=s.id AND claim_owner=worker)
 AND NOT (f.dispatch_evidence->'events' @> jsonb_build_array(observation));
 RETURN FOUND;
END $$;
-- 失联只保留原账目和核查路径。等待不再占用会话和活跃工作许可。
CREATE OR REPLACE FUNCTION run.unconfirmed_task() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE t run.tasks; parent run.tasks;
BEGIN
 SELECT * INTO t FROM run.tasks WHERE id=NEW.task_id AND state='running' FOR UPDATE;
 IF NOT FOUND THEN RETURN NEW; END IF;
 PERFORM run.attend(t,'verification_required');
 IF t.kind='child' AND NEW.kind='model' AND NEW.executor='runtime' AND t.first_run_id IS NOT NULL THEN
  SELECT * INTO parent FROM run.tasks WHERE id=t.parent_id AND root_id=t.root_id AND tenant_id=t.tenant_id
   AND kind='work' AND state='running' FOR UPDATE;
  IF FOUND THEN PERFORM run.attend(parent,'verification_required'); END IF;
  UPDATE run.runs SET state='yielded',ended_at=clock_timestamp(),revision=revision+1
   WHERE id=NEW.originating_run_id AND state='active' AND mode='work' AND task_id=t.id AND session_id=t.session_id;
  UPDATE run.sessions SET writer_owner=NULL,writer_until=NULL,revision=revision+1
   WHERE id=t.session_id AND writer_owner=NEW.originating_run_id AND kind='child';
 END IF;
 RETURN NEW;
END $$;

CREATE OR REPLACE FUNCTION run.finish_task() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE c run.tasks; data jsonb;
BEGIN
 IF NEW.mode='work' THEN
  -- 过期回执不能转成功。工作写者已结束时，把未确认的原尝试交回账务核查。
  UPDATE run.effects SET state='unknown',dispatch_until=NULL,dispatch_owner=NULL,revision=revision+1,
   updated_at=clock_timestamp(),next_check_at=clock_timestamp()
   WHERE originating_run_id=NEW.id AND root_id=NEW.root_id AND task_id=NEW.task_id
    AND tenant_id=NEW.tenant_id AND executor='runtime' AND kind='model' AND state='dispatching'
    AND dispatch_owner=NEW.claim_owner;
  UPDATE run.tasks SET state=CASE WHEN NEW.state='succeeded' AND EXISTS(
    SELECT FROM run.effects f JOIN run.history_entries h ON h.run_id=NEW.id AND h.request_id=f.request_id
     WHERE f.originating_run_id=NEW.id AND f.kind='model' AND f.state='succeeded' AND f.receipt->>'finish'='stop'
       AND h.entry_kind='model_response' AND h.body->>'state'='completed') THEN 'succeeded' ELSE 'failed' END,
   revision=revision+1 WHERE id=NEW.task_id AND state='running' RETURNING * INTO c;
  IF FOUND THEN
   data:=jsonb_build_object('schema_version',1,'child',c.id,'run',NEW.id,'revision',c.checkpoint->'constraint_revision','state',c.state);
   INSERT INTO run.events(tenant_id,root_id,task_id,bot_tenant_id,bot_id,consumer,source,kind,dedupe_key,
    payload,payload_hash,priority,deadline,foreground)
   VALUES(c.tenant_id,c.root_id,c.parent_id,c.tenant_id,c.owner_bot_id,'runtime','child_done','terminal',c.id::text,
    data,encode(sha256(convert_to(data::text,'UTF8')),'hex'),4,c.deadline,false);
  END IF;
  RETURN NEW;
 END IF;
 UPDATE run.tasks SET state=CASE WHEN NEW.state='succeeded' AND EXISTS(SELECT FROM run.effects
   WHERE task_id=NEW.task_id AND action='SendMessage' AND state='succeeded') THEN 'succeeded'
   WHEN NEW.state='cancelled' THEN 'cancelled' ELSE 'failed' END,
   revision=revision+1,updated_at=clock_timestamp(),next_check_at=NULL WHERE id=NEW.task_id AND state='running';
 RETURN NEW;
END $$;

SET LOCAL ROLE hisuda_owner;
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;
-- +goose StatementEnd

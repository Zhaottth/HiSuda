-- +goose Up
-- +goose StatementBegin
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.schema_ready() RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,pg_temp AS $$
 SELECT (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS NOT DISTINCT FROM ARRAY(SELECT generate_series(0,47)::bigint)
$$;
SET LOCAL ROLE hisuda_owner;

-- 自动化只绑定本人已授权的原始输入。外部事件只带来源和稳定编号。
CREATE TABLE app.automations(
 id uuid PRIMARY KEY DEFAULT uuidv7(),tenant_id uuid NOT NULL,bot_id uuid NOT NULL,created_by uuid NOT NULL,
 grant_id uuid NOT NULL REFERENCES app.grants(id),grant_revision bigint NOT NULL,definition_version bigint NOT NULL DEFAULT 1,
 reproduction jsonb,disable_key text,disable_receipt jsonb,input_id uuid NOT NULL,definition jsonb NOT NULL,request_key text NOT NULL,
 state text NOT NULL CHECK(state IN ('active','disabled')),next_due_at timestamptz,
 starts_at timestamptz NOT NULL,expires_at timestamptz NOT NULL,remaining int NOT NULL CHECK(remaining BETWEEN 0 AND 100),
 CHECK(starts_at<expires_at AND definition_version>0 AND jsonb_array_length(definition->'Sources')<=8),
 UNIQUE(tenant_id,created_by,request_key), UNIQUE(tenant_id,id),
 FOREIGN KEY(tenant_id,bot_id) REFERENCES app.bots(tenant_id,id),
 FOREIGN KEY(tenant_id,input_id) REFERENCES app.dm_inputs(tenant_id,source_id)
);
CREATE INDEX due_rules ON app.automations(next_due_at,id) WHERE state='active' AND next_due_at IS NOT NULL;
CREATE TABLE app.occurrences(
 tenant_id uuid NOT NULL,automation_id uuid NOT NULL,definition_version bigint NOT NULL,source text NOT NULL,
 occurrence_key text NOT NULL,body_hash bytea NOT NULL CHECK(octet_length(body_hash)=32),
 status text NOT NULL,received_at timestamptz NOT NULL DEFAULT clock_timestamp(),happened_at timestamptz NOT NULL,
 event_id uuid UNIQUE,root_id uuid UNIQUE,signature_checked boolean NOT NULL,
 PRIMARY KEY(automation_id,definition_version,source,occurrence_key),
 CHECK((status='accepted')=(event_id IS NOT NULL) AND (root_id IS NULL)=(event_id IS NULL)),
 CHECK((source='clock')<>signature_checked),
 FOREIGN KEY(tenant_id,automation_id) REFERENCES app.automations(tenant_id,id),
 FOREIGN KEY(tenant_id,root_id,event_id) REFERENCES run.events(tenant_id,root_id,id)
);
ALTER TABLE app.automations ENABLE ROW LEVEL SECURITY;
ALTER TABLE app.automations FORCE ROW LEVEL SECURITY;
CREATE POLICY rule_owner ON app.automations TO hisuda_owner USING(true);
ALTER TABLE app.occurrences ENABLE ROW LEVEL SECURITY;
ALTER TABLE app.occurrences FORCE ROW LEVEL SECURITY;
CREATE POLICY occurrence_owner ON app.occurrences TO hisuda_owner USING(true);

CREATE FUNCTION app.define_automation(token bytea,k text,d jsonb,due timestamptz) RETURNS jsonb
 LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE bot uuid:=(d->>'Bot')::uuid; g app.grants:=app.authorize(token,'automation.run',bot); a app.automations; proof jsonb;
 start_at timestamptz:=to_timestamp((d->>'Start')::bigint);until_at timestamptz:=to_timestamp((d->>'End')::bigint);
BEGIN
 PERFORM pg_advisory_xact_lock(hashtextextended(g.id::text,46));
 SELECT * INTO a FROM app.automations WHERE tenant_id=g.tenant_id AND created_by=g.principal_id AND request_key=k;
 IF FOUND THEN
  IF a.definition<>d THEN RAISE SQLSTATE 'HS001'; END IF;
  RETURN jsonb_build_object('id',a.id,'revision',1);
 END IF;
 IF NOT (g.actions @> ARRAY['task.work','task.child','files.task','task.action','task.plan'])
  OR g.constraints->>'bot' IS DISTINCT FROM bot::text OR until_at>g.expires_at OR until_at<=clock_timestamp()
  OR d->>'Mode' NOT IN ('off','observe','auto','reproduction') OR d->>'Mode'='auto' AND g.constraints->>'proactive' IS DISTINCT FROM 'auto'
  OR d->>'Mode'='observe' AND coalesce(g.constraints->>'proactive','off')='off'
  OR d->>'Overlap' NOT IN ('skip','queue','replace') OR d->>'Misfire' NOT IN ('skip','coalesce','catch_up')
  OR (d->>'Budget')::bigint NOT BETWEEN 1 AND (g.constraints->>'cost')::bigint
  OR (d->>'Count')::int NOT BETWEEN 1 AND 100 OR (due IS NULL)<>(d->>'Schedule'='')
  OR due<start_at OR due>=until_at OR jsonb_typeof(d->'Sources') IS DISTINCT FROM 'array'
  OR EXISTS(SELECT FROM jsonb_array_elements_text(d->'Sources') x WHERE x='clock'
    OR coalesce(g.constraints->'sources'->>x,'') !~ '^[a-f0-9]{64}$')
  OR NOT EXISTS(SELECT FROM app.dm_inputs i JOIN run.root_scopes r ON r.id=i.origin
    WHERE i.tenant_id=g.tenant_id AND i.source_id=(d->>'Input')::uuid AND i.bot_id=bot AND i.share_id IS NULL
     AND i.answer_id IS NOT NULL AND i.action_id IS NULL AND NOT r.authority_snapshot ? 'personal_group'
     AND r.authority_snapshot->>'revision'=g.revision::text AND app.work_allowed(r.id))
 THEN RAISE insufficient_privilege; END IF;
 -- 限定到一份预授权。缺少隔离执行能力时只记录原因，不接触正式目标。
 IF d->>'Mode'='reproduction' THEN
  proof:=g.constraints->'reproduction';
  IF NOT 'automation.reproduce'=ANY(g.actions) OR proof->>'id' IS DISTINCT FROM d->>'Reproduction'
    OR proof->>'input_hash' IS DISTINCT FROM g.constraints->>'work_hash' OR proof->>'isolation' IS DISTINCT FROM 'copy'
    OR coalesce(proof->>'evidence','')='' OR coalesce(proof->>'target','')=''
    OR coalesce((proof->>'input_version')::bigint,0)<>(SELECT message_revision FROM app.messages WHERE id=(d->>'Input')::uuid)
    OR coalesce((proof->>'cooldown')::int,0)<1 OR coalesce((proof->>'attempts')::int,0)<(d->>'Count')::int
    OR coalesce((proof->>'budget')::bigint,0)<(d->>'Budget')::bigint*(d->>'Count')::int
    OR EXISTS(SELECT FROM app.automations WHERE grant_id=g.id AND reproduction->>'id'=proof->>'id')
  THEN RAISE insufficient_privilege; END IF;
 END IF;
 IF (d->>'Mode'='auto' AND coalesce((g.constraints->>'handoff_read_tokens')::int,0)<1024) THEN RAISE insufficient_privilege; END IF;
 IF d->>'Mode'='auto' AND (d->>'Budget')::bigint*(d->>'Count')::int+
  (SELECT coalesce(sum((definition->>'Budget')::bigint*(definition->>'Count')::int),0)
   FROM app.automations WHERE grant_id=g.id AND grant_revision=g.revision AND definition->>'Mode'='auto')
  >coalesce((g.constraints->>'automation_budget')::bigint,0) THEN RAISE insufficient_privilege; END IF;
 INSERT INTO app.automations(reproduction,tenant_id,bot_id,created_by,grant_id,grant_revision,input_id,definition,request_key,
  state,next_due_at,starts_at,expires_at,remaining)
 VALUES(proof,g.tenant_id,bot,g.principal_id,g.id,g.revision,(d->>'Input')::uuid,d,k,
  CASE WHEN d->>'Mode'='off' THEN 'disabled' ELSE 'active' END,due,start_at,until_at,(d->>'Count')::int) RETURNING * INTO a;
 RETURN jsonb_build_object('id',a.id,'revision',a.definition_version);
END $$;

-- 停用先递增定义版本，再由共用取消事务核查已受理的每个根。
CREATE FUNCTION app.disable_rule(token bytea,rule_id uuid,expected bigint,k text) RETURNS jsonb LANGUAGE plpgsql
 SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE g app.grants:=app.authorize(token,'automation.run',NULL); a app.automations; t run.tasks;
 pending int:=0; result jsonb; item jsonb;
BEGIN
 SELECT * INTO STRICT a FROM app.automations WHERE id=rule_id AND tenant_id=g.tenant_id
  AND created_by=g.principal_id AND grant_id=g.id FOR UPDATE;
 IF a.disable_key=k AND a.definition_version=expected+1 THEN RETURN a.disable_receipt; END IF;
 IF a.state<>'active' OR a.definition_version<>expected THEN RAISE SQLSTATE 'HS001'; END IF;
 UPDATE app.automations SET definition_version=definition_version+1,state='disabled',next_due_at=NULL WHERE id=rule_id;
 FOR t IN SELECT w.* FROM run.tasks w JOIN app.occurrences o ON w.root_id=o.root_id
   WHERE o.automation_id=rule_id AND w.kind='work' ORDER BY w.id LOOP
  IF t.state IN ('ready','running','waiting') AND t.deadline>clock_timestamp() THEN
   item:=app.request_cancel(app.lock_task_control(t));
   pending:=pending+coalesce((item->>'outstanding')::int,0);
  ELSE
   pending:=pending+(SELECT count(*) FROM run.effects WHERE root_id=t.root_id AND state IN ('dispatching','pending','unknown'));
  END IF;
 END LOOP;
 result:=jsonb_build_object('revision',expected+1,'state','disabled','outstanding',pending);
 UPDATE app.automations SET disable_key=k,disable_receipt=result WHERE id=rule_id;
 RETURN result;
END $$;
REVOKE EXECUTE ON FUNCTION app.disable_rule(bytea,uuid,bigint,text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.disable_rule(bytea,uuid,bigint,text) TO hisuda_api;

CREATE FUNCTION app.channel_public(rule_id uuid,provider text) RETURNS bytea LANGUAGE sql SECURITY DEFINER
 SET search_path=pg_catalog,app,pg_temp AS $$
 SELECT decode(g.constraints->'sources'->>provider,'hex') FROM app.automations a JOIN app.grants g ON g.id=a.grant_id
  WHERE a.id=rule_id AND g.revision=a.grant_revision AND g.revoked_at IS NULL AND g.expires_at>clock_timestamp()
   AND a.definition->'Sources' ? provider AND a.state='active' AND current_database()='hisuda_test'
$$;

CREATE FUNCTION app.due_rules() RETURNS jsonb LANGUAGE sql SECURITY DEFINER SET search_path=pg_catalog,app,pg_temp AS $$
 SELECT coalesce(jsonb_agg(x),'[]') FROM (
  SELECT id,bot_id AS bot,definition_version AS revision,definition->>'Schedule' AS schedule,definition->>'Timezone' AS timezone,
    definition->>'Misfire' AS misfire,next_due_at AS due,statement_timestamp() AS now
   FROM app.automations WHERE state='active' AND next_due_at<=statement_timestamp() AND current_database()='hisuda_test'
   ORDER BY next_due_at,id LIMIT 16) x
$$;

-- 时钟及验签成功的渠道在同一行锁下受理。未知回执只查原编号，不据重试重建。
CREATE FUNCTION app.fire_rule(rule_id uuid,ver bigint,provider text,occ text,digest bytea,happened timestamptz,
 expected_due timestamptz,next_due timestamptz,skip_missed boolean,verified_key bytea)
 RETURNS text LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE a app.automations; g app.grants; prev app.occurrences; auth jsonb; outcome text; e uuid; root uuid;
 t run.tasks; other run.tasks; payload jsonb; deadline_at timestamptz; now_at timestamptz:=clock_timestamp();
BEGIN
 IF session_user<>'hisuda_api' OR current_database()<>'hisuda_test' OR NOT run.schema_ready() OR provider IS NULL
  OR ver IS NULL OR happened IS NULL OR skip_missed IS NULL OR length(occ) NOT BETWEEN 1 AND 128 THEN RAISE insufficient_privilege; END IF;
 SELECT * INTO STRICT a FROM app.automations WHERE id=rule_id FOR UPDATE;
 IF ver<>a.definition_version THEN RAISE SQLSTATE 'HS001'; END IF;
 IF provider<>'clock' AND (expected_due IS NOT NULL OR next_due IS NOT NULL OR skip_missed OR verified_key IS NULL
    OR verified_key IS DISTINCT FROM app.channel_public(rule_id,provider) OR happened<now_at-interval '5 minutes'
    OR happened>now_at+interval '30 seconds') THEN RAISE insufficient_privilege; END IF;
 SELECT * INTO prev FROM app.occurrences WHERE automation_id=rule_id AND definition_version=ver AND source=provider AND occurrence_key=occ;
 IF FOUND THEN
  IF prev.body_hash<>digest THEN RAISE SQLSTATE 'HS001'; END IF;
  RETURN prev.status;
 END IF;
 IF provider='clock' THEN
  IF expected_due IS NULL OR expected_due IS DISTINCT FROM a.next_due_at OR expected_due<>happened OR expected_due>now_at
    OR next_due IS NULL OR next_due<=expected_due THEN RAISE SQLSTATE 'HS001'; END IF;
  UPDATE app.automations SET next_due_at=CASE WHEN next_due<a.expires_at THEN next_due END WHERE id=a.id;
 END IF;
 SELECT * INTO g FROM app.grants WHERE id=a.grant_id AND tenant_id=a.tenant_id AND revision=a.grant_revision
  AND revoked_at IS NULL AND expires_at>now_at AND 'automation.run'=ANY(actions) FOR SHARE;
 IF NOT FOUND OR a.state<>'active' THEN outcome:='revoked';
 ELSIF a.expires_at<=now_at OR happened>=a.expires_at THEN outcome:='expired';
 ELSIF a.remaining=0 THEN outcome:='exhausted';
 ELSIF now_at<a.starts_at OR happened<a.starts_at THEN outcome:='too_early';
 ELSIF skip_missed THEN outcome:='missed';
 ELSIF a.definition->>'Mode'='reproduction' THEN
  outcome:=CASE WHEN a.reproduction IS DISTINCT FROM g.constraints->'reproduction' OR NOT 'automation.reproduce'=ANY(g.actions)
    THEN 'revoked' ELSE 'isolation_unavailable' END;
 ELSIF a.definition->>'Mode'='observe' AND g.constraints->>'proactive' IN ('observe','auto') THEN outcome:='observed';
 ELSIF g.constraints->>'proactive' IS DISTINCT FROM 'auto' OR a.definition->>'Mode' IS DISTINCT FROM 'auto' THEN outcome:='disabled';
 ELSIF (SELECT draining FROM run.worker_gate FOR SHARE) THEN outcome:='draining';
 ELSE
  BEGIN
   SELECT r.authority_snapshot INTO STRICT auth FROM app.dm_inputs i JOIN run.root_scopes r ON r.id=i.origin
    WHERE i.tenant_id=a.tenant_id AND i.source_id=a.input_id AND i.bot_id=a.bot_id AND app.work_allowed(r.id);
   PERFORM app.dm_manifest((SELECT origin FROM app.dm_inputs WHERE source_id=a.input_id),(auth->>'session')::uuid,NULL);
   PERFORM app.lock_budget(a.tenant_id);
   PERFORM FROM run.dispatch_scopes WHERE tenant_id=a.tenant_id AND consumer='runtime' FOR UPDATE;
   IF NOT EXISTS(SELECT FROM run.dispatch_scopes WHERE tenant_id=a.tenant_id AND consumer='runtime' AND admission_limit>=2)
      OR NOT EXISTS(SELECT FROM app.quota_periods WHERE tenant_id=a.tenant_id AND quota_key='advanced.week'
       AND period_end>now_at AND period_start<=now_at AND limit_units>used_units+reserved_units)
      OR NOT EXISTS(SELECT FROM app.ledger_accounts WHERE tenant_id=a.tenant_id AND kind='payer' AND owner_id=a.created_by
       AND balance_micro>=(a.definition->>'Budget')::bigint+
         (SELECT coalesce(sum(reserved_amount),0) FROM app.reservations WHERE tenant_id=a.tenant_id
           AND payer_account_id=app.ledger_accounts.id AND state IN ('open','disputed')))
      OR (SELECT count(*) FROM run.events WHERE tenant_id=a.tenant_id AND consumer='runtime' AND state IN ('ready','claimed','parked'))>=128
    THEN outcome:='capacity'; END IF;
   IF outcome IS NULL THEN
    FOR other IN SELECT w.* FROM run.tasks w JOIN app.occurrences o ON o.root_id=w.root_id
      WHERE o.automation_id=a.id AND w.kind='work' AND w.state IN ('ready','running','waiting') ORDER BY w.id LOOP
     IF a.definition->>'Overlap'='skip' THEN outcome:='overlap';EXIT;
     ELSIF a.definition->>'Overlap'='replace' THEN
      IF (app.request_cancel(app.lock_task_control(other))->>'outstanding')::int>0 THEN outcome:='reconcile';EXIT; END IF;
     END IF;
    END LOOP;
    IF EXISTS(SELECT FROM app.occurrences o JOIN run.effects f ON f.root_id=o.root_id WHERE o.automation_id=a.id
       AND f.state IN ('pending','unknown','dispatching') AND (f.cancel_requested_at IS NOT NULL OR f.state='unknown'))
     THEN outcome:='reconcile'; END IF;
   END IF;
  EXCEPTION WHEN insufficient_privilege OR no_data_found THEN outcome:='revoked'; END;
  IF outcome IS NULL THEN
   outcome:='accepted'; e:=uuidv7();
   deadline_at:=least(a.expires_at,g.expires_at,now_at+interval '1 hour');
   INSERT INTO run.root_scopes(tenant_id,origin_event_id,authority_snapshot,token_limit,cost_limit_micro,deadline,max_children,max_steps,wake_limit)
   VALUES(a.tenant_id,e,auth,4096,(a.definition->>'Budget')::bigint,deadline_at,least(8,coalesce((g.constraints->>'root_starts')::int,8)),8,8)
   RETURNING id INTO root;
   INSERT INTO run.tasks(tenant_id,root_id,owner_bot_tenant_id,owner_bot_id,session_id,kind,goal,constraints,authority_ref,state,
    wait_spec,checkpoint,request_hash,deadline)
   VALUES(a.tenant_id,root,a.tenant_id,a.bot_id,(auth->>'session')::uuid,'work',
    jsonb_build_object('source',auth->'source','revision',auth->'source_revision','digest',auth->'source_hash'),'[]',auth,'ready',
    jsonb_build_object('type','attention','reason','queued','help_key',e,'deadline',deadline_at),
    jsonb_build_object('schema_version',1,'constraint_revision',1,'worker',true,'rule',a.id,'definition_version',ver,
     'limits',jsonb_build_object('steps_used',0,'max_steps',8,'cost_limit',a.definition->'Budget','unit','development')),
    encode(sha256(convert_to(auth::text,'UTF8')),'hex'),deadline_at) RETURNING * INTO t;
   payload:=jsonb_build_object('schema_version',1,'child',true,'generation',0,'automation',a.id,'version',ver,
     'source',provider,'occurrence',occ,'input',a.input_id,'input_revision',auth->'source_revision');
   INSERT INTO run.events(id,tenant_id,root_id,task_id,bot_tenant_id,bot_id,consumer,source,kind,dedupe_key,
    payload,payload_hash,priority,deadline,foreground)
   VALUES(e,a.tenant_id,root,t.id,a.tenant_id,a.bot_id,'runtime','dm','task_resume',
    'rule/'||encode(sha256(convert_to(payload::text,'UTF8')),'hex'),payload,encode(sha256(convert_to(payload::text,'UTF8')),'hex'),7,deadline_at,false);
   PERFORM pg_notify('hisuda_ready','');
  END IF;
 END IF;
 INSERT INTO app.occurrences(tenant_id,automation_id,definition_version,source,occurrence_key,body_hash,status,happened_at,event_id,root_id,signature_checked)
 VALUES(a.tenant_id,a.id,ver,provider,occ,digest,outcome,happened,e,root,provider<>'clock');
 IF outcome IN ('accepted','observed') THEN
  UPDATE app.automations SET remaining=remaining-1,next_due_at=CASE WHEN remaining>1 THEN next_due_at END WHERE id=a.id;
 ELSIF outcome IN ('expired','revoked','exhausted','disabled','isolation_unavailable') THEN
  UPDATE app.automations SET next_due_at=NULL WHERE id=a.id;
 END IF;
 RETURN outcome;
END $$;

REVOKE EXECUTE ON FUNCTION app.define_automation(bytea,text,jsonb,timestamptz),app.channel_public(uuid,text),app.due_rules(),
 app.fire_rule(uuid,bigint,text,text,bytea,timestamptz,timestamptz,timestamptz,boolean,bytea) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.define_automation(bytea,text,jsonb,timestamptz),app.channel_public(uuid,text),app.due_rules(),
 app.fire_rule(uuid,bigint,text,text,bytea,timestamptz,timestamptz,timestamptz,boolean,bytea) TO hisuda_api;

CREATE OR REPLACE FUNCTION app.work_allowed(root uuid) RETURNS boolean LANGUAGE sql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
 SELECT EXISTS(SELECT FROM run.root_scopes g JOIN app.grants p ON p.tenant_id=g.tenant_id
 AND p.id=(g.authority_snapshot->>'grant')::uuid WHERE g.id=root AND p.revision=(g.authority_snapshot->>'revision')::bigint
 AND p.revoked_at IS NULL AND p.expires_at>clock_timestamp() AND 'task.work'=ANY(p.actions)
 AND (NOT g.authority_snapshot ? 'personal_group' OR (g.authority_snapshot->>'bot'=p.constraints->>'bot' AND 'task.action'=ANY(p.actions)
  AND NOT EXISTS(SELECT FROM run.tasks other WHERE other.tenant_id=g.tenant_id AND other.owner_bot_id=(g.authority_snapshot->>'bot')::uuid
    AND other.goal->>'source'=g.authority_snapshot->>'source' AND other.root_id<>g.id)))
 AND NOT EXISTS(SELECT FROM app.occurrences o JOIN app.automations a ON a.id=o.automation_id
  WHERE o.root_id=g.id AND (a.state<>'active' OR a.definition_version<>o.definition_version OR a.expires_at<=clock_timestamp()
   OR a.grant_id<>p.id OR a.grant_revision<>p.revision OR a.bot_id::text<>g.authority_snapshot->>'bot'
   OR p.constraints->>'proactive' IS DISTINCT FROM 'auto' OR NOT 'automation.run'=ANY(p.actions)))
 AND p.constraints->>'work_hash'=g.authority_snapshot->>'source_hash')
$$;

CREATE OR REPLACE FUNCTION app.child_capacity(t run.tasks) RETURNS boolean LANGUAGE sql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
 SELECT EXISTS(SELECT FROM app.grants g JOIN run.root_scopes r ON r.id=t.root_id AND g.tenant_id=r.tenant_id
 WHERE NOT EXISTS(SELECT FROM app.occurrences mine JOIN app.occurrences older ON mine.automation_id=older.automation_id
  AND older.event_id<mine.event_id JOIN run.tasks w ON w.root_id=older.root_id AND w.kind='work'
  WHERE mine.root_id=t.root_id AND w.state IN ('ready','running','waiting') AND w.deadline>clock_timestamp())
 AND g.id=(t.authority_ref->>'grant')::uuid AND g.revision=(t.authority_ref->>'revision')::bigint
 AND g.revoked_at IS NULL AND g.expires_at>clock_timestamp() AND 'task.child'=ANY(g.actions)
 AND (SELECT count(*) FROM run.runs WHERE mode='work' AND state='active') < (SELECT slots FROM run.worker_gate)
 AND r.state='active' AND (r.children_started<least(r.max_children,8)
  OR EXISTS(SELECT FROM run.tasks prior WHERE prior.parent_id=t.id AND prior.state='ready' AND prior.first_run_id IS NOT NULL)) AND r.steps_used<r.max_steps
 AND (SELECT count(*) FROM run.runs a WHERE a.mode='work' AND a.root_id=r.id AND a.state='active')
   <least(3,coalesce((g.constraints->>'root_workers')::int,3))
 AND (SELECT count(*) FROM run.runs a JOIN run.sessions s ON s.id=a.session_id WHERE a.mode='work'
   AND s.bot_id=t.owner_bot_id AND a.state='active')<coalesce((g.constraints->>'bot_workers')::int,2)
 AND (SELECT count(*) FROM run.runs a WHERE a.mode='work' AND a.tenant_id=r.tenant_id AND a.state='active')
   <coalesce((g.constraints->>'account_workers')::int,1))
$$;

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
  IF e.payload->>'state'='succeeded' AND (e.payload->>'revision')::bigint=requirements THEN
   PERFORM app.deliver_child(t,e,worker);
   UPDATE run.root_scopes SET state='closed',revision=revision+1 WHERE id=t.root_id AND state='active'
    AND NOT EXISTS(SELECT FROM run.tasks WHERE root_id=t.root_id AND state IN ('waiting','running','ready'));
  ELSE
   UPDATE run.tasks SET state='failed',revision=revision+1 WHERE id=t.id AND state='running';
  END IF;
 ELSE
  IF t.state<>'ready' OR t.wait_generation<>(e.payload->>'generation')::bigint
    OR EXISTS(SELECT FROM run.tasks WHERE parent_id=t.id AND state<>'ready')
    OR EXISTS(SELECT FROM run.effects WHERE root_id=t.root_id AND state IN ('unknown','dispatching','pending'))
   THEN RAISE SQLSTATE 'HS003'; END IF;
  expiry:=least(t.deadline,clock_timestamp()+interval '15 seconds');
  rid:=uuidv7();
  SELECT coalesce(max(claim_generation),0)+1 INTO run_gen FROM run.runs WHERE root_id=t.root_id;
  SELECT * INTO c FROM run.tasks WHERE parent_id=t.id AND kind='child' AND state='ready' AND first_run_id IS NOT NULL
    AND authority_ref=t.authority_ref AND checkpoint->'constraint_revision'=t.checkpoint->'constraint_revision' FOR UPDATE;
  IF FOUND THEN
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
  UPDATE run.tasks SET state='running',wait_spec=NULL,revision=revision+1 WHERE id=t.id;
  data:=jsonb_build_object('kind','user_input','input',src,'mode','direct','message',jsonb_build_object('role','user','content',src));
  IF s.next_seq=1 THEN head:=run.write_fact(s,rid,t.root_id,ev,'input/'||src,data);
  ELSE head:=s.next_seq; END IF;
 END IF;
 UPDATE run.events SET state='done',claim_owner=NULL,claim_until=NULL,revision=revision+1 WHERE id=ev;
 RETURN NEXT;
END $$;

REVOKE CREATE ON SCHEMA run FROM hisuda_execution;
-- +goose StatementEnd

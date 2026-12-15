-- +goose Up
-- +goose StatementBegin
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.schema_ready() RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,pg_temp AS $$
 SELECT (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS NOT DISTINCT FROM ARRAY[0,1,2,3,4,5,6,7,8,9,10,11]::bigint[]
$$;
GRANT EXECUTE ON FUNCTION run.schema_ready() TO hisuda_owner;
SET LOCAL ROLE hisuda_owner;
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;

-- A customer grant never authorizes the controlled test operation implicitly.
CREATE OR REPLACE FUNCTION app.password_session(target bytea,proof bytea,flow text,stored text,token bytea,agreement text)
 RETURNS text LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,pg_temp AS $$
DECLARE u uuid; t uuid; i uuid; epoch bigint;
BEGIN
 IF NOT app.customer_ready() THEN RAISE insufficient_privilege; END IF;
 UPDATE app.auth_challenges SET attempts=1,state='failed',consumed_at=clock_timestamp(),
 updated_at=clock_timestamp(),revision=revision+1 WHERE proof_hash=proof AND purpose=flow AND channel='password'
 AND target_lookup_hash=target AND state='issued' AND expires_at>clock_timestamp();
 IF NOT FOUND OR stored IS NULL OR stored NOT LIKE '$argon2id$v=19$m=65536,t=3,p=1$%' THEN RETURN 'denied'; END IF;
 IF flow='register' THEN
  IF agreement IS DISTINCT FROM 'dev-1' THEN RETURN 'denied'; END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended(encode(target,'hex'),102));
  IF EXISTS(SELECT FROM app.identities WHERE address_lookup_hash=target AND provider='password') THEN RETURN 'conflict'; END IF;
  INSERT INTO app.users(realm,display_name,locale,timezone,state,password_hash)
   VALUES('customer','user','zh-CN','UTC','active',stored) RETURNING id,security_epoch INTO u,epoch;
  INSERT INTO app.identities(user_id,realm,provider,issuer,subject,address_lookup_hash,state)
   VALUES(u,'customer','password','hisuda',encode(target,'hex'),target,'active') RETURNING id INTO i;
  INSERT INTO app.tenants(kind,owner_user_id,name,state) VALUES('personal',u,'personal','active') RETURNING id INTO t;
  INSERT INTO app.tenant_members(tenant_id,user_id,role,state) VALUES(t,u,'owner','active');
  INSERT INTO app.grants(tenant_id,principal_kind,principal_id,resource_kind,resource_id,actions,constraints,
   data_release_scope,policy_epoch,data_epoch) VALUES(t,'user',u,'personal',t,ARRAY['bot.create','bot.read','bot.rename'],
   '{"schema_version":1,"bots":4,"execution":false,"cost":0}','owner',1,1);
 ELSIF flow='login' THEN
  SELECT x.id,y.id,z.id,x.security_epoch INTO u,i,t,epoch FROM app.users x JOIN app.identities y ON y.user_id=x.id
   JOIN app.tenants z ON z.owner_user_id=x.id JOIN app.tenant_members m ON m.tenant_id=z.id AND m.user_id=x.id
   WHERE x.realm='customer' AND x.state='active' AND y.state='active' AND y.address_lookup_hash=target
   AND y.provider='password' AND x.password_hash=stored AND m.state='active' AND z.state='active'
   AND z.kind='personal' AND z.settings @> '{"development":false}' FOR SHARE OF x,y,z,m;
  IF NOT FOUND THEN RETURN 'denied'; END IF;
 ELSE RETURN 'denied'; END IF;
 UPDATE app.auth_challenges SET state='consumed',user_id=u,flow_metadata=flow_metadata||jsonb_build_object('agreement',agreement)
 WHERE proof_hash=proof;
 INSERT INTO app.auth_sessions(user_id,identity_id,tenant_id,audience,token_hash,security_epoch,expires_at)
 VALUES(u,i,t,'customer',token,epoch,clock_timestamp()+interval '30 minutes');
 RETURN t::text;
END $$;
UPDATE app.grants SET actions=array_append(actions,'bot.rename'),revision=revision+1
 WHERE actions=ARRAY['bot.create','bot.read'] AND revoked_at IS NULL
 AND constraints='{"schema_version":1,"bots":4,"execution":false,"cost":0}' AND current_database()='hisuda_test';
ALTER TABLE app.request_receipts DROP CONSTRAINT request_receipts_check,
 ADD CHECK(response IS NOT NULL AND (
 (message_id IS NULL AND ((operation='bot.create' AND http_status=201) OR
 (operation IN ('bot.rename','bot.rename_queued','bot.probe_cancel') AND http_status=200)
 OR (operation='bot.probe' AND http_status=202))) OR
 (operation='message.send' AND http_status=202 AND message_id IS NOT NULL)));
CREATE UNIQUE INDEX single_product_effect ON run.effects(tenant_id,source_event_id)
 WHERE executor='product' AND action='bot.probe';
CREATE INDEX product_recovery ON run.effects(next_check_at,dispatch_until) WHERE executor='product' AND state IN ('unknown','dispatching');
CREATE TRIGGER fixed_consumer BEFORE UPDATE OF consumer ON run.events FOR EACH ROW
 WHEN(OLD.consumer IS DISTINCT FROM NEW.consumer) EXECUTE FUNCTION app.immutable_fact();

-- The function owner sees occupancy across both partitions, but only modifies the caller's lane.
DO $$
DECLARE rel text;
BEGIN
 FOREACH rel IN ARRAY ARRAY['events','effects','sessions','runs','dispatch_scopes','bot_leases','root_scopes'] LOOP
  EXECUTE format('CREATE POLICY product_counts ON run.%I FOR SELECT TO hisuda_execution USING(session_user=''hisuda_api'' AND current_database()=''hisuda_test'')',rel);
 END LOOP;
END $$;
CREATE POLICY product_pick ON run.events FOR UPDATE TO hisuda_execution USING(session_user='hisuda_api' AND consumer='product');
CREATE POLICY product_pick ON run.dispatch_scopes FOR UPDATE TO hisuda_execution USING(session_user='hisuda_api' AND consumer='product');
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE VIEW run.occupancy WITH (security_invoker=true) AS
 SELECT tenant_id,foreground,bot_id,consumer FROM run.events
 WHERE state='claimed' AND claim_until>clock_timestamp()
 UNION ALL
 SELECT a.tenant_id,a.foreground,s.bot_id,'runtime' FROM run.runs a JOIN run.sessions s ON s.id=a.session_id
 WHERE a.state='active' AND a.claim_until>clock_timestamp()
 UNION ALL
 SELECT tenant_id,foreground,NULL::uuid,'product' FROM run.effects
 WHERE executor='product' AND state='dispatching' AND dispatch_until>clock_timestamp();
CREATE OR REPLACE FUNCTION run.pick(wanted uuid,worker uuid,p jsonb)
 RETURNS TABLE(event_id uuid,generation bigint,reason text)
 LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE s run.sessions; lane text; scope run.dispatch_scopes; e run.events;
 cap int:=(p->>'Capacity')::int; instant timestamptz:=clock_timestamp(); active boolean; demand int;
 used int; back int; reserved int; borrowed timestamptz; frontier numeric; rejoin boolean;
BEGIN
 IF cap IS NULL OR cap NOT BETWEEN 0 AND 256 OR worker IS NULL THEN RAISE check_violation; END IF;
 IF session_user='hisuda_api' AND wanted IS NULL AND run.schema_ready() THEN
  lane:='product';
 ELSIF session_user='hisuda_runtime' THEN
  lane:='runtime';
  s:=run.dev_main();
 ELSE RAISE insufficient_privilege; END IF;
 -- Same-run steering transfers no second admission.
 IF lane='runtime' AND EXISTS(SELECT FROM run.events q JOIN run.runs a ON a.root_id=q.root_id
 WHERE q.id=wanted AND q.bot_id=s.bot_id AND q.state='ready' AND q.consumer=lane AND a.state='active'
 AND a.claim_owner=worker AND a.claim_until>instant AND a.session_id=s.id) THEN
  UPDATE run.events SET state='claimed',claim_owner=worker,claim_generation=claim_generation+1,
   claim_until=instant+interval '5 seconds',attempts=attempts+1 WHERE id=wanted AND state='ready'
   RETURNING id,claim_generation INTO event_id,generation;
  IF FOUND THEN reason:='attached';RETURN NEXT; RETURN; END IF;
 END IF;
 IF wanted IS NOT NULL AND NOT EXISTS(SELECT FROM run.events WHERE id=wanted AND bot_id=s.bot_id AND consumer=lane AND source='dev_chat') THEN RAISE insufficient_privilege; END IF;
 -- Serialize only the short pool accounting step. No model work runs under this lock.
 PERFORM pg_advisory_xact_lock(70401);
 instant:=clock_timestamp();
 SELECT count(*),count(*) FILTER(WHERE NOT foreground) INTO used,back FROM run.occupancy;
 SELECT min(d.virtual_finish) INTO frontier FROM run.dispatch_scopes d WHERE d.consumer=lane
 AND d.last_served_at>instant-interval '1 minute';
 frontier:=coalesce(frontier,0);
 reason:='execution_capacity';generation:=0;event_id:=wanted;
 IF used<cap THEN
 FOR scope IN SELECT d.* FROM run.dispatch_scopes d WHERE d.consumer=lane
 AND EXISTS(SELECT FROM run.events q WHERE q.tenant_id=d.tenant_id AND q.consumer=d.consumer AND q.available_at<=instant
 AND (q.state='ready' OR (q.state='claimed' AND q.claim_until<=instant)))
 ORDER BY CASE WHEN coalesce(last_served_at<instant-interval '1 minute',d.created_at>(SELECT min(ds.last_served_at) FROM run.dispatch_scopes ds WHERE ds.consumer=lane)) THEN greatest(virtual_finish,frontier) ELSE virtual_finish END,
 last_served_at NULLS FIRST,d.tenant_id FOR UPDATE SKIP LOCKED LIMIT 64 LOOP
  SELECT count(*) INTO scope.active_admissions FROM run.occupancy WHERE tenant_id=scope.tenant_id AND consumer=lane;
  IF scope.active_admissions>=scope.admission_limit THEN reason:='tenant_capacity';CONTINUE; END IF;
  SELECT count(DISTINCT bot_id) INTO demand FROM (
    SELECT bot_id FROM run.occupancy WHERE foreground AND tenant_id=scope.tenant_id
    UNION ALL SELECT bot_id FROM run.events WHERE tenant_id=scope.tenant_id AND foreground AND consumer=lane
    AND state='ready' AND available_at<=instant AND (deadline IS NULL OR deadline>instant)) z;
  active:=demand>0 OR coalesce(scope.last_human_at>instant-make_interval(secs=>(p->>'Active')::int),false);
  reserved:=least(cap,(p->>'Max')::int,greatest((p->>'Min')::int,demand));
  FOR e IN SELECT q.* FROM run.events q WHERE q.consumer=lane AND q.tenant_id=scope.tenant_id AND q.available_at<=instant
   AND (q.state='ready' OR (q.state='claimed' AND q.claim_until<=instant))
   ORDER BY (NOT q.foreground AND back+1>cap-reserved AND (active OR (cap>1 AND NOT (p->>'Borrow')::boolean)
     OR q.bounded_step_ms IS NULL OR q.bounded_step_ms>(p->>'BorrowMS')::int)),
     EXISTS(SELECT FROM run.occupancy o WHERE o.bot_id=q.bot_id),
     greatest(0,q.priority-floor(extract(epoch FROM instant-q.created_at)/(p->>'Aging')::int)
      - CASE WHEN q.deadline<=instant+interval '5 seconds' THEN 2 ELSE 0 END),
      q.deadline NULLS LAST,q.created_at,q.id FOR UPDATE SKIP LOCKED LIMIT 64 LOOP
   IF e.deadline<=instant OR e.created_at+make_interval(secs=>(p->>'Wait')::int)<=instant OR
   EXISTS(SELECT FROM run.root_scopes WHERE id=e.root_id AND (state<>'active' OR deadline<=instant)) THEN
    UPDATE run.events SET state='dead',claim_owner=NULL,claim_until=NULL,last_error='deadline_or_closed' WHERE id=e.id;
    CONTINUE;
   END IF;
   IF lane='runtime' AND (EXISTS(SELECT FROM run.occupancy WHERE bot_id=e.bot_id AND consumer=lane) OR EXISTS(SELECT FROM run.bot_leases WHERE bot_id=e.bot_id AND expires_at>instant)) THEN
    reason:='bot_busy';CONTINUE;
   END IF;
   borrowed:=NULL;
   IF NOT e.foreground AND back+1>cap-reserved THEN
    IF active OR (cap>1 AND NOT (p->>'Borrow')::boolean) OR e.bounded_step_ms IS NULL OR e.bounded_step_ms>(p->>'BorrowMS')::int THEN
     reason:='foreground_reserve';CONTINUE;
    END IF;
    borrowed:=instant+e.bounded_step_ms*interval '1 millisecond';
   END IF;
   IF wanted IS NOT NULL AND e.id<>wanted THEN
    reason:='fair_turn';RETURN NEXT;RETURN;
   END IF;
   UPDATE run.events SET state='claimed',claim_owner=worker,claim_generation=claim_generation+1,
    claim_until=instant+interval '5 seconds',attempts=attempts+1,revision=revision+1,borrowed_until=borrowed,
    policy_version=scope.policy_version,last_error=NULL WHERE id=e.id RETURNING id,claim_generation INTO event_id,generation;
   rejoin:=coalesce(scope.last_served_at<instant-interval '1 minute',
    scope.created_at>(SELECT min(last_served_at) FROM run.dispatch_scopes WHERE consumer=lane));
   UPDATE run.dispatch_scopes SET active_admissions=scope.active_admissions+1,
    virtual_finish=(CASE WHEN rejoin THEN greatest(virtual_finish,frontier) ELSE virtual_finish END)+1.0/weight,
    last_served_at=instant,revision=revision+1 WHERE tenant_id=e.tenant_id AND consumer=lane;
   reason:='claimed';RETURN NEXT;RETURN;
  END LOOP;
 END LOOP;
 END IF;
 IF wanted IS NOT NULL THEN UPDATE run.events SET last_error=reason WHERE id=wanted AND state='ready'; END IF;
 RETURN NEXT;
END $$;
CREATE OR REPLACE FUNCTION run.transfer_slot() RETURNS trigger LANGUAGE plpgsql SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE e run.events;
BEGIN
 IF TG_OP='INSERT' THEN
  SELECT * INTO STRICT e FROM run.events WHERE id=NEW.event_refs[1];
  IF e.state='done' THEN
   PERFORM pg_advisory_xact_lock(70401);
   IF (SELECT count(*) FROM run.occupancy WHERE consumer='runtime' AND tenant_id=NEW.tenant_id)>=(SELECT admission_limit FROM run.dispatch_scopes WHERE tenant_id=NEW.tenant_id AND consumer='runtime') THEN RAISE lock_not_available; END IF;
  END IF;
  NEW.foreground:=e.foreground; NEW.borrowed_until:=e.borrowed_until; NEW.policy_version:=e.policy_version;
  IF NEW.borrowed_until<=clock_timestamp() THEN RAISE SQLSTATE 'HS002'; END IF;
 ELSIF NEW.state<>'active' AND OLD.state='active' THEN
  UPDATE run.dispatch_scopes SET active_admissions=(SELECT count(*) FROM run.occupancy
   WHERE consumer='runtime' AND tenant_id=NEW.tenant_id AND bot_id<>(SELECT bot_id FROM run.sessions WHERE id=NEW.session_id))
   WHERE tenant_id=NEW.tenant_id AND consumer='runtime';
  PERFORM pg_notify('hisuda_ready','');
 END IF;
 RETURN NEW;
END $$;
CREATE OR REPLACE FUNCTION run.admit_checked(ev uuid,worker uuid,gen bigint,expected bigint,current_run uuid,
 current_gen bigint,pending text,capacity integer)
RETURNS TABLE(rid uuid,root uuid,run_gen bigint,head bigint)
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE s run.sessions:=run.dev_main();
BEGIN
 IF capacity IS NULL OR capacity NOT BETWEEN 1 AND 256 THEN RAISE lock_not_available; END IF;
 SELECT x.* INTO STRICT rid,root,run_gen,head FROM run.admit(ev,worker,gen,expected,current_run,current_gen,pending) x;
 IF current_run IS NULL THEN
  PERFORM pg_advisory_xact_lock(70401);
  IF (SELECT count(*) FROM run.occupancy)>capacity THEN RAISE lock_not_available; END IF;
  UPDATE run.dispatch_scopes SET active_admissions=(SELECT count(*) FROM run.occupancy WHERE consumer='runtime' AND tenant_id=s.tenant_id)
  WHERE tenant_id=s.tenant_id AND consumer='runtime';
 END IF;
 RETURN NEXT;
END $$;
GRANT EXECUTE ON FUNCTION run.pick(uuid,uuid,jsonb) TO hisuda_api;
GRANT SELECT ON run.occupancy TO hisuda_owner;
SET LOCAL ROLE hisuda_owner;
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;

-- A direct edit never consumes an Event or Run.
CREATE FUNCTION app.bot_command(token bytea,act text,target uuid,k text,label text,expected bigint,queue_limit int)
 RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE g app.grants:=app.authorize(token,act,target); t uuid:=g.tenant_id; u uuid:=g.principal_id; prior app.request_receipts;
 b app.bots; data jsonb; result jsonb; req bytea; ev uuid:=uuidv7(); eid uuid:=uuidv7(); proof text; sid uuid;
BEGIN
 IF act NOT IN ('bot.rename','bot.probe') OR expected IS NULL OR expected<1 THEN RAISE check_violation; END IF;
 req:=sha256(convert_to(jsonb_build_array(target,act,label,expected)::text,'UTF8'));
 PERFORM pg_advisory_xact_lock(hashtextextended(t::text,103));
 SELECT * INTO prior FROM app.request_receipts WHERE actor_id=u AND operation=act AND idempotency_key=k;
 IF FOUND THEN
  IF prior.request_hash<>req THEN RAISE SQLSTATE 'HS001'; END IF;
  RETURN prior.response;
 END IF;
 SELECT * INTO STRICT b FROM app.bots WHERE tenant_id=t AND id=target AND owner_user_id=u AND state='active' FOR UPDATE;
 IF b.revision<>expected THEN RAISE SQLSTATE 'HS001'; END IF;
 IF act='bot.rename' THEN
  IF label IS NULL OR length(btrim(label)) NOT BETWEEN 1 AND 64 OR label ~ '[[:cntrl:]]' THEN RAISE check_violation; END IF;
  UPDATE app.bots SET name=label,revision=revision+1,updated_at=clock_timestamp() WHERE id=target RETURNING * INTO b;
  result:=jsonb_build_object('version',1,'bot',app.bot_view(b));
 ELSE
  IF current_database()<>'hisuda_test' OR queue_limit IS NULL OR queue_limit NOT BETWEEN 1 AND 4096
   OR (SELECT count(*) FROM run.events WHERE tenant_id=t AND consumer='product' AND state IN ('claimed','ready'))>=queue_limit
   THEN RAISE SQLSTATE 'HS004'; END IF;
  SELECT id INTO STRICT sid FROM app.auth_sessions WHERE token_hash=token;
  data:=jsonb_build_object('schema_version',1,'bot',target,'actor',u,'session',sid,'grant',g.id,'grant_revision',g.revision,
   'bot_revision',b.revision,'effect',eid,'action',act,'cost',0);
  proof:=encode(sha256(convert_to(data::text,'UTF8')),'hex');
  INSERT INTO run.dispatch_scopes(tenant_id,consumer) VALUES(t,'product') ON CONFLICT DO NOTHING;
  INSERT INTO run.events(id,tenant_id,consumer,source,kind,dedupe_key,payload_hash,payload,deadline)
  VALUES(ev,t,'product',act,act,k,proof,data,clock_timestamp()+interval '2 minutes');
  INSERT INTO run.effects(id,tenant_id,executor,kind,operation_key,intent_hash,action,args_ref,args_hash,source_event_id,replay_policy)
  VALUES(eid,t,'product','product',act||'/'||u||'/'||k,proof,act,data,proof,ev,'query');
  result:=jsonb_build_object('version',1,'effect_id',eid,'effect_state','prepared','request_id',ev,
   'status_url','/api/operations/'||eid);
 END IF;
 INSERT INTO app.request_receipts(tenant_id,actor_realm,actor_kind,actor_id,operation,idempotency_key,request_hash,
 http_status,result_ref,expires_at,response) VALUES(t,'customer','user',u,act,k,req,CASE WHEN act='bot.rename' THEN 200 ELSE 202 END,
 target,clock_timestamp()+interval '1 day',result);
 RETURN result;
END $$;

CREATE FUNCTION app.sync_product(t uuid) RETURNS void LANGUAGE sql SECURITY DEFINER SET search_path=pg_catalog,run,pg_temp AS $$
 UPDATE run.dispatch_scopes SET active_admissions=(SELECT count(*) FROM run.occupancy WHERE tenant_id=t AND consumer='product')
 WHERE tenant_id=t AND consumer='product'
$$;

CREATE FUNCTION app.product_status(token bytea,eid uuid,k text) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE f run.effects; g app.grants; target uuid; prior app.request_receipts; result jsonb; req bytea:=sha256(uuid_send(eid));
BEGIN
 SELECT (args_ref->>'bot')::uuid INTO STRICT target FROM run.effects WHERE id=eid AND action='bot.probe' AND executor='product';
 g:=app.authorize(token,CASE WHEN k IS NULL THEN 'bot.read' ELSE 'bot.probe' END,target);
 IF k IS NOT NULL THEN
  PERFORM pg_advisory_xact_lock(hashtextextended(g.tenant_id::text,104));
  SELECT * INTO prior FROM app.request_receipts WHERE actor_id=g.principal_id AND operation='bot.probe_cancel' AND idempotency_key=k;
  IF FOUND THEN
   IF prior.request_hash<>req THEN RAISE SQLSTATE 'HS001'; END IF;
   RETURN prior.response;
  END IF;
  PERFORM FROM run.dispatch_scopes WHERE tenant_id=g.tenant_id AND consumer='product' FOR UPDATE;
  SELECT * INTO STRICT f FROM run.effects WHERE id=eid AND tenant_id=g.tenant_id FOR UPDATE;
  IF f.state IN ('prepared','dispatching','unknown') AND f.cancel_requested_at IS NULL THEN
   UPDATE run.effects SET cancel_requested_at=clock_timestamp(),revision=revision+1,
    dispatch_generation=dispatch_generation+1,dispatch_until=NULL,dispatch_owner=NULL,
    next_check_at=clock_timestamp(),state=CASE WHEN state='prepared' THEN 'cancelled' ELSE 'unknown' END,
    receipt=CASE WHEN state='prepared' THEN '{"schema_version":1,"reason":"unsent"}'::jsonb ELSE receipt END
    WHERE id=eid RETURNING * INTO f;
   UPDATE run.events SET state='dead',claim_owner=NULL,claim_until=NULL,last_error='cancelled'
    WHERE id=f.source_event_id AND consumer='product' AND state IN ('claimed','ready');
   PERFORM app.sync_product(g.tenant_id);
  END IF;
 ELSE
  SELECT * INTO STRICT f FROM run.effects WHERE id=eid AND tenant_id=g.tenant_id;
 END IF;
 result:=jsonb_build_object('version',1,'effect_id',eid,'effect_state',f.state,'stop_requested',f.cancel_requested_at IS NOT NULL);
 IF k IS NOT NULL THEN
  INSERT INTO app.request_receipts(tenant_id,actor_realm,actor_kind,actor_id,operation,idempotency_key,request_hash,
  http_status,result_ref,expires_at,response) VALUES(g.tenant_id,'customer','user',g.principal_id,'bot.probe_cancel',k,req,
  200,target,clock_timestamp()+interval '1 day',result);
 END IF;
 RETURN result;
END $$;

-- Claim is a separate transaction. Bind the session and current grant again before handing off.
CREATE FUNCTION app.start_product(ev uuid,worker uuid,gen bigint) RETURNS TABLE(eid uuid,attempt bigint,proof text)
 LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE e run.events; f run.effects; g app.grants; token bytea; allowed boolean:=false; target uuid;
BEGIN
 IF NOT app.customer_ready() OR worker IS NULL OR gen IS NULL THEN RAISE insufficient_privilege; END IF;
 SELECT * INTO STRICT e FROM run.events WHERE id=ev AND consumer='product' AND source='bot.probe';
 target:=(e.payload->>'bot')::uuid;
 SELECT token_hash INTO token FROM app.auth_sessions WHERE id=(e.payload->>'session')::uuid AND tenant_id=e.tenant_id;
 BEGIN
  g:=app.authorize(token,'bot.probe',target);
  PERFORM FROM app.bots WHERE id=target AND revision=(e.payload->>'bot_revision')::bigint FOR SHARE;
  allowed:=FOUND AND g.id=(e.payload->>'grant')::uuid AND g.revision=(e.payload->>'grant_revision')::bigint
   AND g.principal_id=(e.payload->>'actor')::uuid;
 EXCEPTION WHEN invalid_password OR insufficient_privilege OR no_data_found THEN allowed:=false;
 END;
 PERFORM FROM run.dispatch_scopes WHERE tenant_id=e.tenant_id AND consumer='product' FOR UPDATE;
 SELECT * INTO f FROM run.effects WHERE source_event_id=ev AND tenant_id=e.tenant_id AND action='bot.probe'
 AND executor='product' AND state='prepared' AND dispatch_generation=0 AND cancel_requested_at IS NULL
 AND intent_hash=e.payload_hash AND args_ref=e.payload AND dispatch_evidence @> '{"reconciliation_only":false}' FOR UPDATE;
 IF NOT FOUND THEN RETURN; END IF;
 allowed:=allowed IS TRUE AND e.deadline>clock_timestamp();
 UPDATE run.events SET state=CASE WHEN allowed THEN 'done' ELSE 'dead' END,claim_owner=NULL,claim_until=NULL,revision=revision+1
 WHERE id=ev AND state='claimed' AND claim_owner=worker AND claim_generation=gen AND claim_until>clock_timestamp()
 AND consumer='product' AND payload_hash=e.payload_hash;
 IF NOT FOUND THEN RETURN; END IF;
 IF allowed THEN
  UPDATE run.effects SET state='dispatching',dispatch_generation=dispatch_generation+1,revision=revision+1,
   dispatch_owner=worker,dispatch_until=least(e.deadline,clock_timestamp()+interval '5 seconds'),
   dispatch_evidence=jsonb_set(dispatch_evidence,'{events}',jsonb_build_array(jsonb_build_object(
    'phase','authorized','owner',worker,'generation',dispatch_generation+1,'request_started_at',clock_timestamp())))
  WHERE id=f.id RETURNING id,dispatch_generation,intent_hash INTO eid,attempt,proof;
  RETURN NEXT;
 ELSE
  UPDATE run.effects SET state='cancelled',receipt='{"schema_version":1,"reason":"not_authorized_or_expired"}',revision=revision+1 WHERE id=f.id;
 END IF;
 PERFORM app.sync_product(e.tenant_id);
END $$;

-- Expiry can permit observation but never another file creation.
CREATE FUNCTION app.probe_due() RETURNS TABLE(eid uuid,attempt bigint,proof text)
 LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE f run.effects;
BEGIN
 IF NOT app.customer_ready() THEN RAISE insufficient_privilege; END IF;
 -- Refresh stale projections from live leases even if no item is ready for another claim.
 WITH expired AS (SELECT d.tenant_id FROM run.dispatch_scopes d WHERE d.consumer='product'
  AND d.active_admissions<>(SELECT count(*) FROM run.occupancy o WHERE o.tenant_id=d.tenant_id AND o.consumer='product')
  ORDER BY d.tenant_id LIMIT 16 FOR UPDATE SKIP LOCKED)
 UPDATE run.dispatch_scopes d SET active_admissions=(SELECT count(*) FROM run.occupancy o WHERE o.tenant_id=d.tenant_id AND o.consumer='product')
 FROM expired WHERE d.tenant_id=expired.tenant_id AND d.consumer='product';
 FOR f IN SELECT x.* FROM run.effects x JOIN run.events e ON e.id=x.source_event_id
  WHERE x.executor='product' AND x.action='bot.probe' AND
  ((x.state='dispatching' AND x.dispatch_until<=clock_timestamp()) OR
   (x.state='unknown' AND x.next_check_at<=clock_timestamp()) OR
   (x.state='prepared' AND e.state='dead'))
  ORDER BY coalesce(x.next_check_at,x.dispatch_until,e.created_at),x.id LIMIT 16 FOR UPDATE OF x SKIP LOCKED LOOP
  IF f.state='prepared' THEN
   UPDATE run.effects SET state='cancelled',receipt='{"schema_version":1,"reason":"unsent"}',revision=revision+1 WHERE id=f.id;
  ELSE
   UPDATE run.effects SET state='unknown',dispatch_until=NULL,dispatch_owner=NULL,
    dispatch_generation=dispatch_generation+CASE WHEN state='dispatching' THEN 1 ELSE 0 END,
    revision=revision+1,next_check_at=CASE WHEN created_at>clock_timestamp()-interval '1 hour'
     THEN clock_timestamp()+interval '2 seconds' END
    WHERE id=f.id RETURNING id,dispatch_generation,intent_hash INTO eid,attempt,proof;
   RETURN NEXT;
  END IF;
 END LOOP;
END $$;

CREATE FUNCTION app.finish_product(eid uuid,worker uuid,gen bigint,proof text,observed boolean)
 RETURNS text LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE f run.effects; t uuid; detail jsonb; outcome text;
BEGIN
 IF NOT app.customer_ready() THEN RAISE insufficient_privilege; END IF;
 SELECT tenant_id INTO STRICT t FROM run.effects WHERE id=eid AND executor='product' AND action='bot.probe';
 PERFORM FROM run.dispatch_scopes WHERE tenant_id=t AND consumer='product' FOR UPDATE;
 SELECT * INTO STRICT f FROM run.effects WHERE id=eid AND executor='product' AND action='bot.probe' FOR UPDATE;
 IF proof IS DISTINCT FROM f.intent_hash OR gen IS NULL OR observed IS NULL THEN RAISE check_violation; END IF;
 IF worker IS NOT NULL AND NOT f.dispatch_evidence->'events' @>
  jsonb_build_array(jsonb_build_object('phase','authorized','generation',gen,'owner',worker)) THEN RAISE insufficient_privilege; END IF;
 detail:=jsonb_build_object('phase',CASE WHEN worker IS NULL THEN 'query' ELSE 'receipt' END,
  'generation',gen,'proof',proof,'observed',observed);
 IF f.dispatch_generation<>gen OR (worker IS NULL AND f.state<>'unknown') OR (worker IS NOT NULL AND
  (f.state<>'dispatching' OR f.dispatch_owner<>worker OR f.dispatch_until<=clock_timestamp())) THEN
  IF worker IS NOT NULL AND observed AND NOT f.dispatch_evidence->'events' @> jsonb_build_array(detail) THEN
   UPDATE run.effects SET dispatch_evidence=jsonb_set(dispatch_evidence,'{events}',(dispatch_evidence->'events')||detail)
   WHERE id=eid;
  END IF;
  RETURN 'stale';
 END IF;
 outcome:=CASE WHEN observed THEN 'succeeded' ELSE 'unknown' END;
 UPDATE run.effects SET state=outcome,revision=revision+1,dispatch_until=NULL,dispatch_owner=NULL,
  next_check_at=CASE WHEN NOT observed THEN clock_timestamp()+interval '2 seconds' END,
  receipt=CASE WHEN observed THEN jsonb_build_object('schema_version',1,'digest',proof) END,
  dispatch_evidence=jsonb_set(dispatch_evidence,'{events}',(dispatch_evidence->'events')||detail)
  WHERE id=eid;
 PERFORM app.sync_product(t);
 RETURN outcome;
END $$;
GRANT EXECUTE ON FUNCTION app.bot_command(bytea,text,uuid,text,text,bigint,int),app.product_status(bytea,uuid,text),
 app.start_product(uuid,uuid,bigint),app.probe_due(),app.finish_product(uuid,uuid,bigint,text,boolean) TO hisuda_api;
-- +goose StatementEnd

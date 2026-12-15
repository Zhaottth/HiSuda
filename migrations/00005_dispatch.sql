-- +goose Up
-- +goose StatementBegin
ALTER TABLE run.dispatch_scopes ADD last_human_at timestamptz;
ALTER TABLE run.events ADD foreground boolean NOT NULL DEFAULT true,
 ADD borrowed_until timestamptz, ADD bounded_step_ms integer CHECK(bounded_step_ms>0),
 ADD policy_version bigint NOT NULL DEFAULT 1;
ALTER TABLE run.runs ADD foreground boolean NOT NULL DEFAULT true, ADD borrowed_until timestamptz,
 ADD policy_version bigint NOT NULL DEFAULT 1;
ALTER TABLE run.effects ADD foreground boolean NOT NULL DEFAULT true;
CREATE INDEX ready_fair ON run.events(consumer,tenant_id,available_at,priority,created_at,id) WHERE state='ready';
CREATE INDEX dispatch_live ON run.effects(tenant_id,state) WHERE kind='model';

GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.dev_main() RETURNS run.sessions LANGUAGE plpgsql
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE s run.sessions; t app.tenants;
BEGIN
 IF session_user<>'hisuda_runtime' OR current_database()<>'hisuda_test'
 OR (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS DISTINCT FROM ARRAY[0,1,2,3,4,5]::bigint[] THEN RAISE EXCEPTION 'invalid development schema'; END IF;
 SELECT * INTO STRICT t FROM app.tenants WHERE state='active' AND kind='personal'
 AND settings @> '{"development":true}' FOR SHARE;
 PERFORM set_config('hisuda.tenant_id',t.id::text,true),set_config('hisuda.actor',t.owner_user_id::text,true),
 set_config('hisuda.scope','dev_chat',true);
 SELECT ss.* INTO STRICT s FROM run.sessions ss
 JOIN app.bots b ON (ss.tenant_id,ss.bot_id,ss.id)=(b.tenant_id,b.id,b.main_session_id)
 JOIN app.tenant_members m ON (b.tenant_id,b.owner_user_id)=(m.tenant_id,m.user_id)
 JOIN app.users u ON u.id=m.user_id
 WHERE b.name=coalesce(nullif(current_setting('hisuda.dev_bot',true),''),'hisuda') AND ss.tenant_id=t.id AND ss.kind='main' AND ss.state='active' AND b.state='active'
 AND m.role='owner' AND m.state='active' AND u.id=t.owner_user_id AND u.realm='customer' AND u.state='active'
 AND ss.config_version=b.config_version AND ss.scope_ref=jsonb_build_object('schema_version',1,'owner',u.id,'purpose','dev_chat')
 FOR SHARE OF b,m,u;
 RETURN s;
END $$;


REVOKE EXECUTE ON FUNCTION run.claim_input(uuid,uuid) FROM hisuda_runtime;
DROP FUNCTION run.claim_input(uuid,uuid);
CREATE FUNCTION run.note_human() RETURNS trigger LANGUAGE plpgsql SET search_path=pg_catalog,app,run,pg_temp AS $$
BEGIN
 IF NEW.source='dev_chat' AND NEW.consumer='runtime' THEN
  UPDATE run.dispatch_scopes SET last_human_at=clock_timestamp() WHERE tenant_id=NEW.tenant_id AND consumer='runtime';
 END IF;
 RETURN NEW;
END $$;
GRANT EXECUTE ON FUNCTION run.note_human() TO hisuda_owner;
SET LOCAL ROLE hisuda_owner;
CREATE TRIGGER human_input AFTER INSERT ON run.events FOR EACH ROW EXECUTE FUNCTION run.note_human();
SET LOCAL ROLE hisuda_execution;

CREATE VIEW run.occupancy WITH (security_invoker=true) AS
 SELECT tenant_id,foreground,bot_id FROM run.events
 WHERE state='claimed' AND claim_until>clock_timestamp() AND consumer='runtime'
 UNION ALL
 SELECT a.tenant_id,a.foreground,s.bot_id FROM run.runs a JOIN run.sessions s ON s.id=a.session_id
 WHERE a.state='active' AND a.claim_until>clock_timestamp();

CREATE FUNCTION run.pick(wanted uuid,worker uuid,p jsonb)
 RETURNS TABLE(event_id uuid,generation bigint,reason text)
 LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE s run.sessions:=run.dev_main(); scope run.dispatch_scopes; e run.events;
 cap int:=(p->>'Capacity')::int; instant timestamptz:=clock_timestamp(); active boolean; demand int;
 used int; back int; reserved int; borrowed timestamptz; frontier numeric; rejoin boolean;
BEGIN
 IF cap IS NULL OR cap NOT BETWEEN 0 AND 256 OR worker IS NULL THEN RAISE check_violation; END IF;
 -- Same-run steering transfers no second admission.
 IF EXISTS(SELECT FROM run.events q JOIN run.runs a ON a.root_id=q.root_id
 WHERE q.id=wanted AND q.bot_id=s.bot_id AND q.state='ready' AND q.consumer='runtime' AND a.state='active'
 AND a.claim_owner=worker AND a.claim_until>instant AND a.session_id=s.id) THEN
  UPDATE run.events SET state='claimed',claim_owner=worker,claim_generation=claim_generation+1,
   claim_until=instant+interval '5 seconds',attempts=attempts+1 WHERE id=wanted AND state='ready'
   RETURNING id,claim_generation INTO event_id,generation;
  IF FOUND THEN reason:='attached';RETURN NEXT; RETURN; END IF;
 END IF;
 IF wanted IS NOT NULL AND NOT EXISTS(SELECT FROM run.events WHERE id=wanted AND bot_id=s.bot_id AND consumer='runtime' AND source='dev_chat') THEN RAISE insufficient_privilege; END IF;
 -- Serialize only the short pool accounting step. No model work runs under this lock.
 PERFORM pg_advisory_xact_lock(70401);
 instant:=clock_timestamp();
 SELECT count(*),count(*) FILTER(WHERE NOT foreground) INTO used,back FROM run.occupancy;
 SELECT min(d.virtual_finish) INTO frontier FROM run.dispatch_scopes d WHERE d.consumer='runtime'
 AND d.last_served_at>instant-interval '1 minute';
 frontier:=coalesce(frontier,0);
 reason:='execution_capacity';generation:=0;event_id:=wanted;
 IF used<cap THEN
 FOR scope IN SELECT d.* FROM run.dispatch_scopes d WHERE d.consumer='runtime'
 AND EXISTS(SELECT FROM run.events q WHERE q.tenant_id=d.tenant_id AND q.consumer=d.consumer AND q.available_at<=instant
 AND (q.state='ready' OR (q.state='claimed' AND q.claim_until<=instant)))
 ORDER BY CASE WHEN coalesce(last_served_at<instant-interval '1 minute',d.created_at>(SELECT min(ds.last_served_at) FROM run.dispatch_scopes ds WHERE ds.consumer='runtime')) THEN greatest(virtual_finish,frontier) ELSE virtual_finish END,
 last_served_at NULLS FIRST,d.tenant_id FOR UPDATE SKIP LOCKED LIMIT 64 LOOP
  SELECT count(*) INTO scope.active_admissions FROM run.occupancy WHERE tenant_id=scope.tenant_id;
  IF scope.active_admissions>=scope.admission_limit THEN reason:='tenant_capacity';CONTINUE; END IF;
  SELECT count(DISTINCT bot_id) INTO demand FROM (
    SELECT bot_id FROM run.occupancy WHERE foreground AND tenant_id=scope.tenant_id
    UNION ALL SELECT bot_id FROM run.events WHERE tenant_id=scope.tenant_id AND foreground AND consumer='runtime'
    AND state='ready' AND available_at<=instant AND (deadline IS NULL OR deadline>instant)) z;
  active:=demand>0 OR coalesce(scope.last_human_at>instant-make_interval(secs=>(p->>'Active')::int),false);
  reserved:=least(cap,(p->>'Max')::int,greatest((p->>'Min')::int,demand));
  FOR e IN SELECT q.* FROM run.events q WHERE q.consumer='runtime' AND q.tenant_id=scope.tenant_id AND q.available_at<=instant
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
   IF EXISTS(SELECT FROM run.occupancy WHERE bot_id=e.bot_id) OR EXISTS(SELECT FROM run.bot_leases WHERE bot_id=e.bot_id AND expires_at>instant) THEN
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
    scope.created_at>(SELECT min(last_served_at) FROM run.dispatch_scopes WHERE consumer='runtime'));
   UPDATE run.dispatch_scopes SET active_admissions=scope.active_admissions+1,
    virtual_finish=(CASE WHEN rejoin THEN greatest(virtual_finish,frontier) ELSE virtual_finish END)+1.0/weight,
    last_served_at=instant,revision=revision+1 WHERE tenant_id=e.tenant_id AND consumer='runtime';
   reason:='claimed';RETURN NEXT;RETURN;
  END LOOP;
 END LOOP;
 END IF;
 IF wanted IS NOT NULL THEN UPDATE run.events SET last_error=reason WHERE id=wanted AND state='ready'; END IF;
 RETURN NEXT;
END $$;

CREATE FUNCTION run.model_slot(rid uuid,worker uuid,gen bigint,p jsonb)
 RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE a run.runs:=run.fence(rid,worker,gen); used int; back int; cap int:=(p->>'Models')::int; demand int;
BEGIN
 PERFORM pg_advisory_xact_lock(70402);
 SELECT count(*),count(*) FILTER(WHERE NOT foreground) INTO used,back FROM run.effects
 WHERE kind='model' AND state IN ('dispatching','unknown','pending');
 SELECT count(DISTINCT bot_id) INTO demand FROM run.occupancy WHERE foreground AND tenant_id=a.tenant_id;
 RETURN cap BETWEEN 1 AND 256 AND used<cap AND (a.foreground OR back<cap-least(cap,(p->>'Max')::int,greatest((p->>'Min')::int,demand)));
END $$;
CREATE FUNCTION run.transfer_slot() RETURNS trigger LANGUAGE plpgsql SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE e run.events;
BEGIN
 IF TG_OP='INSERT' THEN
  SELECT * INTO STRICT e FROM run.events WHERE id=NEW.event_refs[1];
  IF e.state='done' THEN
   PERFORM pg_advisory_xact_lock(70401);
   IF (SELECT count(*) FROM run.occupancy WHERE tenant_id=NEW.tenant_id)>=(SELECT admission_limit FROM run.dispatch_scopes WHERE tenant_id=NEW.tenant_id AND consumer='runtime') THEN RAISE lock_not_available; END IF;
  END IF;
  NEW.foreground:=e.foreground; NEW.borrowed_until:=e.borrowed_until; NEW.policy_version:=e.policy_version;
  IF NEW.borrowed_until<=clock_timestamp() THEN RAISE SQLSTATE 'HS002'; END IF;
 ELSIF NEW.state<>'active' AND OLD.state='active' THEN
  UPDATE run.dispatch_scopes SET active_admissions=(SELECT count(*) FROM run.occupancy
   WHERE tenant_id=NEW.tenant_id AND bot_id<>(SELECT bot_id FROM run.sessions WHERE id=NEW.session_id))
   WHERE tenant_id=NEW.tenant_id AND consumer='runtime';
  PERFORM pg_notify('hisuda_ready','');
 END IF;
 RETURN NEW;
END $$;
CREATE FUNCTION run.mark_pool() RETURNS trigger LANGUAGE plpgsql SET search_path=pg_catalog,app,run,pg_temp AS $$
BEGIN
 IF NEW.kind='model' THEN SELECT foreground INTO STRICT NEW.foreground FROM run.runs WHERE id=NEW.originating_run_id; END IF;
 RETURN NEW;
END $$;
DROP FUNCTION run.submit_input(jsonb,uuid,uuid,bigint);
CREATE FUNCTION run.submit_input(body jsonb, parent_run uuid, worker uuid, gen bigint,policy jsonb)
 RETURNS TABLE(event_id uuid,replayed boolean) LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
#variable_conflict use_variable
DECLARE s run.sessions:=run.dev_main(); root uuid; ev uuid:=uuidv7(); prior run.events; h run.history_entries;
 data jsonb:=jsonb_build_object('schema_version',1,'input',body);
BEGIN
 IF body->>'kind' IS DISTINCT FROM 'user_input' OR body->>'mode' NOT IN ('direct','steer','follow') THEN RAISE check_violation; END IF;
 IF parent_run IS NOT NULL THEN root:=(run.fence(parent_run,worker,gen)).root_id; END IF;
 SELECT * INTO prior FROM run.events WHERE tenant_id=s.tenant_id AND source='dev_chat' AND dedupe_key=body->>'input';
 IF FOUND THEN
  IF prior.payload<>data THEN RAISE SQLSTATE 'HS001'; END IF;
  RETURN QUERY SELECT prior.id,true; RETURN;
 END IF;
 SELECT * INTO h FROM run.history_entries hh WHERE hh.session_id=s.id AND hh.entry_key='input/'||(body->>'input');
 IF FOUND THEN
  IF h.body<>body OR h.redacted_at IS NOT NULL THEN RAISE SQLSTATE 'HS001'; END IF;
  RETURN QUERY SELECT h.source_event_id,true; RETURN;
 END IF;
 IF root IS NULL THEN
  PERFORM pg_advisory_xact_lock(70403);
  IF (SELECT count(*) FROM run.events WHERE tenant_id=s.tenant_id AND consumer='runtime' AND state IN ('ready','claimed','parked')) >= (policy->>'Queue')::int THEN RAISE SQLSTATE 'HS004'; END IF;
  INSERT INTO run.root_scopes(tenant_id,origin_event_id,authority_snapshot,token_limit,deadline)
  VALUES(s.tenant_id,ev,'{"schema_version":1,"development":true}',4096,clock_timestamp()+interval '1 hour') RETURNING id INTO root;
 END IF;
 INSERT INTO run.dispatch_scopes(tenant_id,consumer) VALUES(s.tenant_id,'runtime') ON CONFLICT DO NOTHING;
 INSERT INTO run.events(id,tenant_id,consumer,source,kind,dedupe_key,payload_hash,payload,root_id,bot_tenant_id,bot_id)
 VALUES(ev,s.tenant_id,'runtime','dev_chat','input',body->>'input',encode(sha256(convert_to(data::text,'UTF8')),'hex'),data,root,s.bot_tenant_id,s.bot_id);
 RETURN QUERY SELECT ev,false;
EXCEPTION WHEN unique_violation THEN
 SELECT * INTO STRICT prior FROM run.events WHERE tenant_id=s.tenant_id AND source='dev_chat' AND dedupe_key=body->>'input';
 IF prior.payload<>data THEN RAISE SQLSTATE 'HS001'; END IF;
 RETURN QUERY SELECT prior.id,true;
END $$;

GRANT EXECUTE ON FUNCTION run.submit_input(jsonb,uuid,uuid,bigint,jsonb) TO hisuda_runtime;
CREATE FUNCTION run.pressure() RETURNS text LANGUAGE sql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
 SELECT count(*)::text FROM run.events e JOIN run.dev_main() s ON e.bot_id=s.bot_id
 WHERE e.consumer='runtime' AND e.state IN ('ready','claimed','parked')
$$;
GRANT EXECUTE ON FUNCTION run.pick(uuid,uuid,jsonb),run.model_slot(uuid,uuid,bigint,jsonb),run.pressure() TO hisuda_runtime;
GRANT EXECUTE ON FUNCTION run.transfer_slot(),run.mark_pool() TO hisuda_owner;
SET LOCAL ROLE hisuda_owner;
CREATE TRIGGER transfer_slot BEFORE INSERT OR UPDATE OF state ON run.runs FOR EACH ROW EXECUTE FUNCTION run.transfer_slot();
CREATE TRIGGER mark_pool BEFORE INSERT ON run.effects FOR EACH ROW EXECUTE FUNCTION run.mark_pool();
SET LOCAL ROLE hisuda_owner;
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;
-- +goose StatementEnd

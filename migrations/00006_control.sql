-- +goose Up
-- +goose StatementBegin

GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.dev_main() RETURNS run.sessions LANGUAGE plpgsql
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE s run.sessions; t app.tenants;
BEGIN
 IF session_user<>'hisuda_runtime' OR current_database()<>'hisuda_test'
 OR (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS DISTINCT FROM ARRAY[0,1,2,3,4,5,6]::bigint[] THEN RAISE EXCEPTION 'invalid development schema'; END IF;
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


-- The authenticated local actor can only address its own Bot and Session.
CREATE FUNCTION run.stop_work(target uuid,whole boolean) RETURNS text
 LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE s run.sessions:=run.dev_main(); root uuid; g run.root_scopes; a run.runs; unresolved boolean;
BEGIN
 IF whole THEN
  SELECT e.root_id INTO STRICT root FROM run.events e JOIN run.root_scopes z ON z.origin_event_id=e.id
   WHERE e.tenant_id=s.tenant_id AND e.bot_id=s.bot_id AND z.id=target AND e.consumer='runtime';
 ELSE
  SELECT r.root_id INTO STRICT root FROM run.runs r WHERE r.id=target AND r.session_id=s.id AND r.tenant_id=s.tenant_id;
 END IF;
 g:=run.lock_scope(s,root);
 IF g.state='closed' THEN RETURN 'already_completed'; END IF;
 IF whole AND g.state='active' THEN
  UPDATE run.root_scopes SET state='cancelled',cancel_epoch=cancel_epoch+1,revision=revision+1,updated_at=clock_timestamp() WHERE id=root;
 END IF;
 FOR a IN SELECT * FROM run.runs WHERE root_id=root AND session_id=s.id AND (whole OR id=target) ORDER BY id FOR UPDATE LOOP
  IF a.state='active' THEN
   UPDATE run.runs SET state='cancelled',phase='stopped',ended_at=clock_timestamp(),revision=revision+1 WHERE id=a.id;
   UPDATE run.bot_leases SET owner_run_id=NULL,expires_at=NULL,epoch=epoch+1
    WHERE bot_id=s.bot_id AND owner_run_id=a.id AND epoch=a.bot_lease_epoch;
   UPDATE run.sessions SET writer_owner=NULL,writer_until=NULL,writer_epoch=writer_epoch+1,revision=revision+1
    WHERE id=s.id AND writer_owner=a.id AND writer_epoch=a.session_writer_epoch;
  ELSIF NOT whole AND a.state<>'cancelled' THEN RETURN 'already_completed';
  END IF;
 END LOOP;
 PERFORM FROM run.effects WHERE root_id=root AND executor='runtime' AND (whole OR originating_run_id=target) ORDER BY id FOR UPDATE;
 UPDATE run.effects SET cancel_requested_at=clock_timestamp(),revision=revision+1,
 state=CASE state WHEN 'prepared' THEN 'cancelled' WHEN 'dispatching' THEN 'unknown' ELSE state END,
 receipt=CASE WHEN state='prepared' THEN '{"schema_version":1,"proof":"unsent"}'::jsonb ELSE receipt END,
 dispatch_owner=NULL,dispatch_until=NULL,dispatch_generation=dispatch_generation+1,
 next_check_at=CASE WHEN state<>'prepared' THEN clock_timestamp() END
 WHERE root_id=root AND executor='runtime' AND (whole OR originating_run_id=target)
 AND cancel_requested_at IS NULL AND state IN ('prepared','dispatching','pending','unknown');
 IF whole THEN
  UPDATE run.events SET state='dead',claim_owner=NULL,claim_until=NULL,last_error='root_cancelled',revision=revision+1
   WHERE root_id=root AND consumer='runtime' AND state IN ('ready','claimed','parked');
 END IF;
 SELECT EXISTS(SELECT FROM run.effects WHERE root_id=root AND (whole OR originating_run_id=target)
 AND state IN ('pending','unknown')) INTO unresolved;
 PERFORM pg_notify('hisuda_stop',target::text);
 PERFORM pg_notify('hisuda_ready','');
 RETURN CASE WHEN unresolved THEN 'stop_requested outcome_unknown' ELSE 'stopped' END;
END $$;

CREATE FUNCTION run.running(rid uuid,worker uuid,gen bigint) RETURNS boolean
 LANGUAGE sql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
 SELECT EXISTS(SELECT FROM run.dev_main() s JOIN run.runs r ON r.session_id=s.id
 JOIN run.root_scopes g ON g.id=r.root_id JOIN run.bot_leases b ON b.bot_id=s.bot_id
 WHERE r.id=rid AND r.claim_owner=worker AND r.claim_generation=gen AND r.state='active'
 AND g.state='active' AND r.root_cancel_epoch=g.cancel_epoch AND s.writer_owner=rid AND b.owner_run_id=rid
 AND s.writer_epoch=r.session_writer_epoch AND b.epoch=r.bot_lease_epoch
 AND least(r.claim_until,b.expires_at,s.writer_until,g.deadline)>clock_timestamp())
$$;

-- A stale holder may only contribute evidence tied to the original attempt.
CREATE FUNCTION run.late_fact(op text,attempt bigint,rid uuid,worker uuid,proof jsonb) RETURNS boolean
 LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE s run.sessions:=run.dev_main(); observation jsonb;
BEGIN
 observation:=jsonb_build_object('phase','late','generation',attempt,'run',rid,'proof',proof);
 UPDATE run.effects f SET dispatch_evidence=jsonb_set(dispatch_evidence,'{events}',(dispatch_evidence->'events')||observation)
 WHERE f.session_id=s.id AND f.operation_key=op AND f.executor='runtime'
 AND f.dispatch_evidence->'events' @> jsonb_build_array(jsonb_build_object('run',rid,'generation',attempt,'phase','authorized'))
 AND EXISTS(SELECT FROM run.runs WHERE id=rid AND session_id=s.id AND claim_owner=worker)
 AND NOT (f.dispatch_evidence->'events' @> jsonb_build_array(observation));
 RETURN FOUND;
END $$;

CREATE FUNCTION run.suppressed() RETURNS text[] LANGUAGE sql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
 SELECT ARRAY(SELECT DISTINCT h.body->>'input' FROM run.dev_main() s JOIN run.history_entries h ON h.session_id=s.id
 JOIN run.root_scopes g ON g.id=h.root_id
 WHERE h.entry_kind='user_input' AND NOT (s.input_watermarks->'processed' ? (h.body->>'input'))
 AND (g.state='cancelled' OR EXISTS(SELECT FROM run.runs a WHERE a.root_id=g.id AND a.state='cancelled'
 AND (a.id=h.run_id OR h.source_event_id=ANY(a.event_refs)))))
$$;
CREATE FUNCTION run.close_success() RETURNS trigger LANGUAGE plpgsql SET search_path=pg_catalog,app,run,pg_temp AS $$
BEGIN
 UPDATE run.root_scopes SET state='closed',revision=revision+1 WHERE id=NEW.root_id AND state='active'
 AND NOT EXISTS(SELECT FROM run.events WHERE root_id=NEW.root_id AND state IN ('ready','claimed','parked'))
 AND NOT EXISTS(SELECT FROM run.history_entries h JOIN run.sessions s ON s.id=h.session_id
  WHERE h.root_id=NEW.root_id AND h.entry_kind='user_input' AND NOT s.input_watermarks->'processed' ? (h.body->>'input'));
 RETURN NEW;
END $$;
GRANT EXECUTE ON FUNCTION run.close_success() TO hisuda_owner;
GRANT EXECUTE ON FUNCTION run.running(uuid,uuid,bigint),run.stop_work(uuid,boolean),
 run.late_fact(text,bigint,uuid,uuid,jsonb),run.suppressed() TO hisuda_runtime;
SET LOCAL ROLE hisuda_owner;
CREATE TRIGGER close_success AFTER UPDATE OF state ON run.runs FOR EACH ROW WHEN (NEW.state='succeeded') EXECUTE FUNCTION run.close_success();
SET LOCAL ROLE hisuda_owner;
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;
-- +goose StatementEnd

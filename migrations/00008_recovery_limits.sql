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
 IS DISTINCT FROM ARRAY[0,1,2,3,4,5,6,7,8]::bigint[] THEN RAISE EXCEPTION 'invalid development schema'; END IF;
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




-- Recovered work lacks a live claimed Event. Check global execution capacity
-- in the same transaction as the Run transfer, even on the legacy path.
REVOKE EXECUTE ON FUNCTION run.admit(uuid,uuid,bigint,bigint,uuid,bigint,text),
 run.dispatch_effect(uuid,uuid,bigint,text,bigint),run.model_slot(uuid,uuid,bigint,jsonb) FROM hisuda_runtime;
CREATE FUNCTION run.admit_checked(ev uuid,worker uuid,gen bigint,expected bigint,current_run uuid,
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
  UPDATE run.dispatch_scopes SET active_admissions=(SELECT count(*) FROM run.occupancy WHERE tenant_id=s.tenant_id)
  WHERE tenant_id=s.tenant_id AND consumer='runtime';
 END IF;
 RETURN NEXT;
END $$;

CREATE FUNCTION run.begin_attempt(rid uuid,worker uuid,gen bigint,op text,rev bigint,p jsonb)
RETURNS bigint LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE a run.runs:=run.fence(rid,worker,gen); k text;
BEGIN
 SELECT kind INTO STRICT k FROM run.effects WHERE operation_key=op AND tenant_id=a.tenant_id AND root_id=a.root_id;
 IF k='model' AND run.model_slot(rid,worker,gen,p) IS NOT TRUE THEN RETURN 0; END IF;
 RETURN run.dispatch_effect(rid,worker,gen,op,rev);
END $$;
GRANT EXECUTE ON FUNCTION run.admit_checked(uuid,uuid,bigint,bigint,uuid,bigint,text,integer),
 run.begin_attempt(uuid,uuid,bigint,text,bigint,jsonb) TO hisuda_runtime;
SET LOCAL ROLE hisuda_owner;
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;
-- +goose StatementEnd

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
 IS DISTINCT FROM ARRAY[0,1,2,3,4,5,6,7]::bigint[] THEN RAISE EXCEPTION 'invalid development schema'; END IF;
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



-- Only an attested model response and the absence of any tool attempt
-- permit closing a crash between receipt and tool dispatch as skipped.
CREATE FUNCTION run.unsent_call(req uuid,cid text) RETURNS boolean
 LANGUAGE sql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
 SELECT EXISTS(SELECT FROM run.dev_main() s JOIN run.effects m ON m.session_id=s.id
 JOIN run.history_entries h ON h.session_id=s.id AND h.request_id=m.request_id AND h.root_id=m.root_id
 WHERE m.kind='model' AND m.executor='runtime' AND m.state='succeeded' AND m.request_id=req
 AND m.receipt->>'finish'='tool_calls' AND h.entry_kind='tool_call' AND h.call_id=cid
 AND NOT EXISTS(SELECT FROM run.effects f WHERE f.session_id=s.id AND f.request_id=req
 AND f.call_id=cid AND (f.state<>'prepared' OR f.dispatch_generation<>0)))
$$;
CREATE FUNCTION run.skip_unsent(rid uuid,worker uuid,gen bigint,head bigint,req uuid,cid text)
 RETURNS bigint LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE a run.runs:=run.fence(rid,worker,gen); s run.sessions; request_key text:=replace(req::text,'-','');
BEGIN
 SELECT * INTO STRICT s FROM run.sessions WHERE id=a.session_id AND next_seq=head;
 IF NOT run.unsent_call(req,cid) OR NOT EXISTS(SELECT FROM run.history_entries WHERE session_id=s.id AND root_id=a.root_id
 AND request_id=req AND call_id=cid AND entry_kind='tool_call') THEN RAISE SQLSTATE 'HS003'; END IF;
 UPDATE run.effects SET state='cancelled',revision=revision+1,receipt='{"schema_version":1,"proof":"unsent"}'
 WHERE session_id=s.id AND root_id=a.root_id AND request_id=req AND call_id=cid AND state='prepared' AND dispatch_generation=0;
 RETURN run.write_fact(s,rid,a.root_id,NULL,'tool_result/'||request_key||'/'||cid,
 jsonb_build_object('kind','tool_result','request',request_key,'call',cid,'message',jsonb_build_object(
 'role','tool','tool_call_id',cid,'content','{"status":"KnownFailure","code":"skipped","executed":false}')));
END $$;
CREATE FUNCTION run.track_phase() RETURNS trigger LANGUAGE plpgsql SET search_path=pg_catalog,app,run,pg_temp AS $$
BEGIN
 IF NEW.run_id IS NOT NULL AND NEW.entry_kind<>'user_input' THEN
  UPDATE run.runs SET phase=CASE NEW.entry_kind WHEN 'control' THEN 'request'
   WHEN 'model_response' THEN 'answered' ELSE 'tools' END,
   active_request_id=CASE WHEN NEW.entry_kind='control' THEN NEW.id END,
   revision=revision+1,updated_at=clock_timestamp() WHERE id=NEW.run_id AND state='active';
 END IF;
 RETURN NEW;
END $$;
GRANT EXECUTE ON FUNCTION run.unsent_call(uuid,text),run.skip_unsent(uuid,uuid,bigint,bigint,uuid,text) TO hisuda_runtime;
GRANT EXECUTE ON FUNCTION run.track_phase() TO hisuda_owner;
SET LOCAL ROLE hisuda_owner;
CREATE TRIGGER track_phase AFTER INSERT ON run.history_entries FOR EACH ROW EXECUTE FUNCTION run.track_phase();
SET LOCAL ROLE hisuda_owner;
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;
-- +goose StatementEnd

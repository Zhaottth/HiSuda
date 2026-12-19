-- +goose Up
-- +goose StatementBegin
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.schema_ready() RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,pg_temp AS $$
 SELECT (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS NOT DISTINCT FROM ARRAY(SELECT generate_series(0,96)::bigint)
$$;
SET LOCAL ROLE hisuda_owner;
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;

-- 云端仍用原设备身份。一个活动实例只有一个桌面，旧代仅保留历史。
ALTER TABLE app.devices DROP CONSTRAINT devices_kind_check,
 ADD COLUMN box_id uuid REFERENCES app.boxes(id), ADD COLUMN box_generation bigint,
 ADD COLUMN desktop_bot uuid REFERENCES app.bots(id), ADD COLUMN input_seq bigint NOT NULL DEFAULT 0,
 ADD COLUMN mode text NOT NULL DEFAULT 'watch' CHECK(mode IN ('watch','transferring','human','login','stopped','sky')),
 ADD COLUMN observed_at timestamptz,
 ADD CHECK ((kind='development' AND box_id IS NULL) OR
  (kind='cloud_desktop' AND box_id IS NOT NULL AND box_generation IS NOT NULL AND desktop_bot IS NOT NULL));
CREATE UNIQUE INDEX one_desktop ON app.devices(box_id) WHERE state='active';
ALTER FUNCTION app.box_authority(bytea,uuid,jsonb) RENAME TO box_base_authority;
CREATE FUNCTION app.box_authority(tok bytea,bot uuid,req jsonb) RETURNS app.grants LANGUAGE plpgsql
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE a text:=req->>'action'; g app.grants; b app.boxes;
BEGIN
 g:=app.box_base_authority(tok,bot,CASE WHEN a='desktop' THEN req||'{"action":"connect"}' ELSE req END);
 IF a='open' THEN RETURN g; END IF;
 SELECT * INTO b FROM app.boxes WHERE id=(req->>'box_id')::uuid AND tenant_id=g.tenant_id AND owner_account_id=g.principal_id;
 IF a='desktop' THEN
  IF NOT g.actions @> ARRAY['device.manage','device.view','desktop.open'] THEN RAISE insufficient_privilege; END IF;
  IF b.id IS NULL THEN RAISE no_data_found; END IF;
  -- 与可执行代码隔离。使用过任意进程的实例先按原合同重置。
  IF EXISTS (SELECT FROM run.effects f WHERE f.tenant_id=g.tenant_id AND f.action='box'
   AND f.receipt->>'box_id'=b.id::text AND f.receipt->>'generation'=b.generation::text
   AND f.args_ref#>>'{request,action}' IN ('shell','pty','skill_trial','skill_run','stdio','desktop'))
   THEN RAISE SQLSTATE 'HS001'; END IF;
 END IF;
 IF a NOT IN ('destroy','reset','connect','hold','pause','resume','probe') AND EXISTS(
 SELECT FROM app.devices WHERE box_id=b.id AND state='active') THEN RAISE SQLSTATE 'HS001'; END IF;
 RETURN g;
END $$;

DO $patch$
DECLARE src text;
BEGIN
 src:=pg_get_functiondef('app.finish_box(uuid,uuid,bigint,uuid,bigint,text,text,jsonb)'::regprocedure);
 EXECUTE replace(src,'PERFORM app.sync_product(t);',$q$
 IF outcome='succeeded' THEN
  IF a='desktop' THEN
   INSERT INTO app.devices(tenant_id,owner_user_id,kind,endpoint_session,capabilities,box_id,box_generation,desktop_bot)
   VALUES(t,b.owner_account_id,'cloud_desktop',(f.args_ref->>'session')::uuid,ARRAY['view','control'],box,epoch,(f.args_ref->>'bot')::uuid);
  ELSIF swapped OR ended OR a='pause' THEN
   UPDATE app.devices SET state=CASE WHEN a='pause' THEN state ELSE 'revoked' END,
    mode='stopped',control_epoch=control_epoch+1,screen_generation=screen_generation+1,control_holder=NULL,control_until=NULL
    WHERE box_id=box AND state='active';
  END IF;
 END IF;
 PERFORM app.sync_product(t);$q$);
 -- 开发端票据不可越过桌面接管确认。
 src:=pg_get_functiondef('app.device_command(bytea,text,uuid,text,bigint,text[],text,bytea)'::regprocedure);
 EXECUTE replace(src,$q$IF purpose<>'' AND NOT$q$,$q$IF d.box_id IS NOT NULL AND op<>'revoke' THEN RAISE insufficient_privilege; END IF;
 IF purpose<>'' AND NOT$q$);
END $patch$;
CREATE OR REPLACE FUNCTION app.device_view(d app.devices) RETURNS jsonb LANGUAGE sql STABLE SET search_path=pg_catalog,pg_temp AS $$
 SELECT jsonb_build_object('version',1,'id',d.id,'kind',d.kind,'state',d.state,'capabilities',d.capabilities,
 'screen_generation',d.screen_generation,'control_epoch',d.control_epoch,'control_until',d.control_until)
 ||CASE WHEN d.box_id IS NULL THEN '{}' ELSE jsonb_build_object('box_id',d.box_id,'generation',d.box_generation,
  'bot_id',d.desktop_bot,'mode',d.mode,'input_seq',d.input_seq) END
$$;

CREATE FUNCTION app.desktop_access(tok bytea,dev uuid,ep bigint,op text,n bigint) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,pg_temp AS $$
DECLARE g app.grants; d app.devices; b app.boxes; sid uuid;
BEGIN
 g:=app.authorize(tok,CASE WHEN op IN ('stop','fenced') THEN 'device.manage' ELSE 'device.view' END,NULL);
 SELECT id INTO STRICT sid FROM app.auth_sessions WHERE token_hash=tok;
 SELECT * INTO STRICT d FROM app.devices WHERE id=dev AND tenant_id=g.tenant_id AND owner_user_id=g.principal_id AND kind='cloud_desktop' FOR UPDATE;
 SELECT * INTO STRICT b FROM app.boxes WHERE id=d.box_id AND tenant_id=d.tenant_id AND owner_account_id=g.principal_id;
 IF op NOT IN ('stop','fenced') THEN
  IF NOT g.actions @> ARRAY['desktop.open'] OR d.state<>'active' OR b.lease_until<=clock_timestamp()
    OR (d.mode='login' AND d.control_holder IS DISTINCT FROM sid) THEN RAISE insufficient_privilege; END IF;
  PERFORM app.box_base_authority(tok,d.desktop_bot,jsonb_build_object('action','connect','box_id',b.id,'generation',b.generation));
 END IF;
 IF b.observed_state<>'running' OR b.generation<>d.box_generation OR (op<>'stop' AND ep IS DISTINCT FROM d.control_epoch)
 OR (op NOT IN ('stop','fenced') AND b.active_effect IS NOT NULL) THEN RAISE SQLSTATE 'HS001'; END IF;
 IF op='input' THEN
  IF NOT 'device.control'=ANY(g.actions) OR d.mode NOT IN ('human','login') OR d.control_holder IS DISTINCT FROM sid
   OR d.control_until<=clock_timestamp() THEN RAISE insufficient_privilege; END IF;
  IF n IS DISTINCT FROM d.input_seq+1 THEN RAISE SQLSTATE 'HS001'; END IF;
  UPDATE app.devices SET input_seq=n WHERE id=dev;
 ELSIF op='frame' THEN
  IF d.mode IN ('transferring','login','sky') THEN RAISE insufficient_privilege; END IF;
  IF d.observed_at>clock_timestamp()-interval '500 milliseconds' THEN RAISE SQLSTATE 'HS004'; END IF;
  UPDATE app.devices SET observed_at=clock_timestamp() WHERE id=dev;
 ELSIF op='view' THEN
  IF d.mode='transferring' OR (d.mode='login' AND d.control_until<=clock_timestamp()) THEN RAISE insufficient_privilege; END IF;
 ELSE RAISE check_violation; END IF;
 RETURN jsonb_build_object('tenant',d.tenant_id,'resource',b.id,'generation',b.generation,'policy',g.policy_epoch,
 'operation',uuidv7(),'effect',uuidv7(),'dispatch',1,'provider',b.provider_id,'epoch',d.control_epoch,
 'screen',d.screen_generation,'mode',d.mode,'expires',floor(extract(epoch FROM least(clock_timestamp()+interval '4 seconds',g.expires_at,
 CASE WHEN op='input' THEN d.control_until END)))::bigint);
END $$;
REVOKE ALL ON FUNCTION app.box_authority(bytea,uuid,jsonb),app.desktop_access(bytea,uuid,bigint,text,bigint) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.desktop_access(bytea,uuid,bigint,text,bigint) TO hisuda_api;
-- +goose StatementEnd

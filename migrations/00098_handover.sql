-- +goose Up
-- +goose StatementBegin
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.schema_ready() RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,pg_temp AS $$
 SELECT (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS NOT DISTINCT FROM ARRAY(SELECT generate_series(0,98)::bigint)
$$;
SET LOCAL ROLE hisuda_owner;
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;

-- PG 先封锁旧代，Guest 确认收束后再授短租约，连接消失不会触发归还。
CREATE TABLE app.desktop_transfers(
 device uuid NOT NULL REFERENCES app.devices(id),epoch bigint NOT NULL,reason text NOT NULL,
 actor uuid NOT NULL REFERENCES app.auth_sessions(id),request_key text NOT NULL,confirmed boolean NOT NULL DEFAULT false,
 requested_at timestamptz NOT NULL DEFAULT clock_timestamp(),confirmed_at timestamptz,
 PRIMARY KEY(device,epoch),UNIQUE(actor,request_key));
ALTER TABLE app.desktop_transfers ENABLE ROW LEVEL SECURITY;
ALTER TABLE app.desktop_transfers FORCE ROW LEVEL SECURITY;
CREATE POLICY transfer_owner ON app.desktop_transfers TO hisuda_owner USING(true);

CREATE FUNCTION app.desktop_transfer(tok bytea,dev uuid,ep bigint,op text,k text,finish boolean)
 RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,pg_temp AS $$
DECLARE d app.devices; g app.grants; sid uuid; x app.desktop_transfers; ts timestamptz;
BEGIN
 IF op NOT IN ('login','take','return','stop') OR k !~ '^[0-9A-Za-z._-]{1,128}$' THEN RAISE check_violation; END IF;
 g:=app.authorize(tok,CASE WHEN op IN ('take','login') THEN 'device.control' ELSE 'device.manage' END,NULL);
 SELECT id,expires_at INTO STRICT sid,ts FROM app.auth_sessions WHERE token_hash=tok;
 SELECT * INTO STRICT d FROM app.devices WHERE id=dev AND tenant_id=g.tenant_id AND owner_user_id=g.principal_id AND kind='cloud_desktop' FOR UPDATE;
 SELECT * INTO x FROM app.desktop_transfers WHERE actor=sid AND request_key=k;
 IF FOUND THEN
  IF x.device<>dev OR x.reason<>op OR x.epoch<>d.control_epoch THEN RAISE SQLSTATE 'HS001'; END IF;
  IF x.confirmed THEN RETURN app.device_view(d)||'{"confirmed":true}'; END IF;
  IF NOT finish OR d.mode<>'transferring' OR d.control_epoch<>ep OR clock_timestamp()>x.requested_at+interval '5 seconds'
   THEN RAISE SQLSTATE 'HS001'; END IF;
  UPDATE app.devices SET mode=CASE op WHEN 'return' THEN 'watch' WHEN 'take' THEN 'human' WHEN 'login' THEN 'login' ELSE 'stopped' END,
    control_holder=CASE WHEN op IN ('take','login') THEN sid END,
    control_until=CASE WHEN op IN ('take','login') THEN least(ts,g.expires_at,clock_timestamp()+interval '90 seconds') END
    WHERE id=dev RETURNING * INTO d;
  UPDATE app.desktop_transfers SET confirmed=true,confirmed_at=clock_timestamp() WHERE device=dev AND epoch=ep;
  PERFORM pg_notify('desktop_control',jsonb_build_object('device',dev,'epoch',ep,'event',CASE WHEN op='return' THEN 'device.returned' ELSE op END)::text);
  RETURN app.device_view(d)||'{"confirmed":true}';
 END IF;
 IF finish OR op<>'stop' AND (ep IS DISTINCT FROM d.control_epoch OR d.state<>'active' OR d.mode='transferring'
   OR NOT g.actions @> ARRAY['desktop.open','device.view'] OR d.control_until>clock_timestamp() AND d.control_holder IS DISTINCT FROM sid
   OR op='return' AND (d.control_holder IS DISTINCT FROM sid OR d.control_until<=clock_timestamp()))
 THEN RAISE SQLSTATE 'HS001'; END IF;
 IF op IN ('take','login') AND d.control_until>clock_timestamp() THEN RAISE SQLSTATE 'HS001'; END IF;
 UPDATE app.devices SET mode='transferring',control_holder=NULL,control_until=NULL,input_seq=0,
  control_epoch=control_epoch+1,screen_generation=screen_generation+1 WHERE id=dev RETURNING * INTO d;
 INSERT INTO app.desktop_transfers(device,epoch,reason,actor,request_key) VALUES(dev,d.control_epoch,op,sid,k);
 RETURN app.desktop_access(tok,dev,d.control_epoch,'fenced',0);
END $$;

DO $patch$
DECLARE src text;
BEGIN
 src:=pg_get_functiondef('app.desktop_access(bytea,uuid,bigint,text,bigint)'::regprocedure);
 src:=replace(src,$q$IF op='input' THEN$q$,$q$IF op='fenced' THEN
  IF d.mode<>'transferring' THEN RAISE SQLSTATE 'HS001'; END IF;
 ELSIF op='input' THEN$q$);
 src:=replace(src,'UPDATE app.devices SET input_seq=n WHERE id=dev;', $q$UPDATE app.devices SET input_seq=n WHERE id=dev;
  UPDATE app.box_waits SET last_input=now(),expires_at=now()+interval '15 minutes' WHERE box_id=b.id AND generation=b.generation AND pause_effect IS NULL;$q$);
 EXECUTE replace(src,$q$OR (d.mode='login' AND d.control_holder IS DISTINCT FROM sid)$q$,$q$OR (d.mode='login' AND (d.control_holder IS DISTINCT FROM sid OR d.control_until<=clock_timestamp()))$q$);
END $patch$;

-- 原子任务的截图 Effect 只能读取签发时绑定的桌面，前台人工操作期间不向模型回传。
CREATE FUNCTION app.desktop_source(eid uuid,dev uuid,ep bigint) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE d app.devices; tok bytea;
BEGIN
 SELECT v.* INTO STRICT d FROM app.devices v JOIN run.effects e ON e.tenant_id=v.tenant_id
  JOIN run.tasks c ON c.id=e.task_id JOIN run.tasks p ON p.id=c.parent_id
  JOIN app.grants g ON g.id=(p.authority_ref->>'grant')::uuid AND g.revision=(p.authority_ref->>'revision')::bigint
 WHERE v.id=dev AND p.owner_bot_id=v.desktop_bot AND g.principal_id=v.owner_user_id AND v.mode='watch'
  AND e.id=eid AND e.action='child.read' AND e.state='dispatching' AND e.dispatch_until>clock_timestamp()
  AND e.args_ref#>>'{source,target}'='desktop://'||dev||'/'||v.control_epoch
  AND e.cancel_requested_at IS NULL AND p.state='running' AND c.state='running' AND app.work_allowed(p.root_id)
  AND NOT app.pending_input(p) FOR UPDATE OF v;
 SELECT token_hash INTO STRICT tok FROM app.auth_sessions WHERE id=d.endpoint_session;
 RETURN app.desktop_access(tok,dev,ep,CASE WHEN ep=d.control_epoch THEN 'frame' ELSE 'view' END,0);
END $$;
REVOKE ALL ON FUNCTION app.desktop_transfer(bytea,uuid,bigint,text,text,boolean),app.desktop_source(uuid,uuid,bigint) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.desktop_transfer(bytea,uuid,bigint,text,text,boolean),app.desktop_source(uuid,uuid,bigint) TO hisuda_api;
-- +goose StatementEnd

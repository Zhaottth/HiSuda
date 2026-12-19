-- +goose Up
-- +goose StatementBegin
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.schema_ready() RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,pg_temp AS $$
 SELECT (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS NOT DISTINCT FROM ARRAY(SELECT generate_series(0,94)::bigint)
$$;
SET LOCAL ROLE hisuda_owner;
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;


-- 等待截止独立于实例租约。只保存原 Effect、任务和代次，绝不存验证码或登录票据。
CREATE TABLE app.box_waits(
 box_id uuid NOT NULL,tenant_id uuid NOT NULL,generation bigint NOT NULL,task_id uuid NOT NULL,
 wait_generation bigint NOT NULL,source_effect uuid NOT NULL REFERENCES run.effects(id),
 last_input timestamptz NOT NULL,expires_at timestamptz NOT NULL,policy_revision int NOT NULL DEFAULT 1,
 pause_effect uuid REFERENCES run.effects(id),PRIMARY KEY(box_id,task_id),
 FOREIGN KEY(tenant_id,box_id) REFERENCES app.boxes(tenant_id,id),
 FOREIGN KEY(tenant_id,task_id) REFERENCES run.tasks(tenant_id,id),
 CHECK(expires_at=last_input+interval '15 minutes')
);
CREATE INDEX box_wait_due ON app.box_waits(expires_at) WHERE pause_effect IS NULL;
ALTER TABLE app.box_waits ENABLE ROW LEVEL SECURITY;
ALTER TABLE app.box_waits FORCE ROW LEVEL SECURITY;
CREATE POLICY box_wait_owner ON app.box_waits TO hisuda_owner USING(true);

CREATE FUNCTION app.box_idle(b app.boxes) RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,app,run,pg_temp AS $$
 SELECT b.observed_state='running' AND b.active_effect IS NULL AND b.input_hold AND
 NOT EXISTS(SELECT FROM app.box_waits w WHERE w.box_id=b.id AND w.generation=b.generation AND w.expires_at>clock_timestamp())
 AND NOT EXISTS(SELECT FROM run.effects e WHERE e.tenant_id=b.tenant_id AND e.action='box' AND e.state='succeeded'
   AND e.receipt->>'box_id'=b.id::text AND e.receipt->>'generation'=b.generation::text
   AND e.args_ref#>>'{request,action}' IN ('shell','pty','skill_trial','skill_run') AND e.receipt#>>'{process,running}'='true'
   AND NOT EXISTS(SELECT FROM run.effects x WHERE x.tenant_id=b.tenant_id AND x.action='box' AND x.state='succeeded'
     AND x.receipt->>'box_id'=b.id::text AND x.receipt->>'generation'=b.generation::text
     AND x.receipt#>>'{process,handle_id}'=e.receipt#>>'{process,handle_id}' AND x.receipt#>>'{process,exited}'='true'))
$$;
CREATE FUNCTION app.box_expire() RETURNS void LANGUAGE plpgsql SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE w app.box_waits; b app.boxes; f run.effects; tok bytea; eid uuid;
BEGIN
 SELECT * INTO w FROM app.box_waits x WHERE x.pause_effect IS NULL AND x.expires_at<=clock_timestamp()
  AND EXISTS(SELECT FROM app.boxes z WHERE z.id=x.box_id AND z.active_effect IS NULL)
  ORDER BY x.expires_at LIMIT 1;
 IF NOT FOUND THEN RETURN; END IF;
 SELECT * INTO STRICT f FROM run.effects WHERE id=w.source_effect;
 IF NOT pg_try_advisory_xact_lock(hashtextextended(f.args_ref->>'actor',1602)) THEN RETURN; END IF;
 SELECT * INTO b FROM app.boxes WHERE id=w.box_id AND generation=w.generation FOR UPDATE SKIP LOCKED;
 IF NOT FOUND THEN RETURN; END IF;
 IF NOT EXISTS(SELECT FROM run.tasks WHERE id=w.task_id AND state='waiting' AND wait_generation=w.wait_generation AND cancel_epoch=0) THEN
  DELETE FROM app.box_waits WHERE source_effect=w.source_effect;
  UPDATE app.boxes SET input_hold=EXISTS(SELECT FROM app.box_waits WHERE box_id=b.id) WHERE id=b.id;
  RETURN;
 END IF;
 IF NOT app.box_idle(b) THEN RETURN; END IF;
 SELECT token_hash INTO tok FROM app.auth_sessions WHERE id=(f.args_ref->>'session')::uuid AND tenant_id=b.tenant_id;
 BEGIN
  eid:=app.box_submit(tok,(f.args_ref->>'bot')::uuid,'idle.'||w.source_effect,
    jsonb_build_object('action','pause','box_id',b.id,'generation',b.generation),4096);
  UPDATE app.box_waits SET pause_effect=eid WHERE source_effect=w.source_effect;
 EXCEPTION WHEN invalid_password OR insufficient_privilege OR no_data_found OR SQLSTATE 'HS004' OR SQLSTATE 'HS001' THEN RETURN;
 END;
END $$;
REVOKE ALL ON FUNCTION app.box_expire(),app.box_idle(app.boxes) FROM PUBLIC;

DO $patch$
DECLARE src text;
BEGIN
 src:=pg_get_functiondef('app.box_authority(bytea,uuid,jsonb)'::regprocedure);
 EXECUTE replace(src,$q$IF a IN ('open','probe'$q$,$q$
 IF a='hold' AND NOT EXISTS(SELECT FROM app.check_file_task(g,(req->>'task_id')::uuid) t
   WHERE t.owner_bot_id=bot AND t.state='waiting' AND t.wait_generation>0 AND t.wait_spec IS NOT NULL)
 THEN RAISE insufficient_privilege; END IF;
 IF a IN ('open','probe'$q$);
 src:=pg_get_functiondef('app.start_box(uuid,uuid,bigint,boolean)'::regprocedure);
 EXECUTE replace(src,'expiry:=least', $q$
 IF f.operation_key LIKE 'box/%/idle.%' THEN
  allowed:=allowed AND app.box_idle(b) AND EXISTS(SELECT FROM app.box_waits w JOIN run.tasks t ON t.id=w.task_id
   WHERE w.pause_effect=f.id AND w.box_id=b.id AND w.generation=b.generation AND w.expires_at<=clock_timestamp()
    AND t.state='waiting' AND t.wait_generation=w.wait_generation AND t.cancel_epoch=0);
 END IF;
 expiry:=least$q$);
 src:=pg_get_functiondef('app.finish_box(uuid,uuid,bigint,uuid,bigint,text,text,jsonb)'::regprocedure);
 EXECUTE replace(src,'PERFORM app.sync_product(t);',$q$
 IF outcome='succeeded' THEN
  IF swapped OR ended OR a='pause' THEN
   DELETE FROM app.box_waits WHERE box_id=b.id;
   UPDATE app.boxes SET input_hold=false WHERE id=b.id;
  ELSIF a='hold' THEN
   INSERT INTO app.box_waits(box_id,tenant_id,generation,task_id,wait_generation,source_effect,last_input,expires_at)
   SELECT b.id,b.tenant_id,epoch,x.id,x.wait_generation,eid,now(),now()+interval '15 minutes' FROM run.tasks x
    WHERE x.id=(f.args_ref#>>'{request,task_id}')::uuid AND x.state='waiting' AND x.tenant_id=b.tenant_id
   ON CONFLICT(box_id,task_id) DO UPDATE SET wait_generation=excluded.wait_generation,source_effect=eid,
    last_input=excluded.last_input,expires_at=excluded.expires_at,pause_effect=NULL
    WHERE app.box_waits.wait_generation<>excluded.wait_generation;
   UPDATE app.boxes SET input_hold=EXISTS(SELECT FROM app.box_waits WHERE box_id=b.id) WHERE id=b.id;
  ELSIF a='input' THEN
   UPDATE app.box_waits SET last_input=now(),expires_at=now()+interval '15 minutes',pause_effect=NULL
    WHERE box_id=b.id AND generation=epoch;
  END IF;
 END IF;
 PERFORM app.sync_product(t);$q$);
 src:=pg_get_functiondef('app.box_due()'::regprocedure);
 EXECUTE replace(src,'SELECT x.* INTO f','PERFORM app.box_expire(); SELECT x.* INTO f');
END $patch$;
-- +goose StatementEnd

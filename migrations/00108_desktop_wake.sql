-- +goose Up
-- +goose StatementBegin
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.schema_ready() RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,pg_temp AS $$
 SELECT (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS NOT DISTINCT FROM ARRAY(SELECT generate_series(0,108)::bigint)
$$;
SET LOCAL ROLE hisuda_owner;
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;

-- 送模后的用量只按原请求确认。端点超时或草稿写入失败时，不得再次发起学习。
CREATE FUNCTION app.demo_receipt(rid uuid,req uuid,item jsonb) RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,pg_temp AS $$
BEGIN
 UPDATE app.demonstrations SET usage_receipt=item,
 state=CASE WHEN item#>>'{tokens,State}'='confirmed' THEN state WHEN state='learning' THEN 'unknown' ELSE state END
 WHERE id=rid AND request_id=req AND item->>'request'=req::text AND usage_receipt IS NULL
 AND state IN ('learning','discarded') AND item->>'purpose'='work';
 RETURN FOUND;
END $$;
REVOKE ALL ON FUNCTION app.demo_receipt(uuid,uuid,jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.demo_receipt(uuid,uuid,jsonb) TO hisuda_api;

DO $patch$
DECLARE src text;
BEGIN
 src:=pg_get_functiondef('app.demo(bytea,uuid,bigint,text,uuid,jsonb)'::regprocedure);
 EXECUTE replace(src,$q$ELSIF op='draft' AND rec.state='learning' THEN$q$,$q$ELSIF op='draft' AND rec.state='learning'
  AND rec.usage_receipt=data->'usage' AND rec.usage_receipt#>>'{tokens,State}'='confirmed' THEN$q$);
 src:=pg_get_functiondef('app.sky_hold(app.sky_sessions)'::regprocedure);
 EXECUTE replace(src,'req uuid:=uuidv7()','req uuid:=eid');
 -- 负代次只表示同一张图的回传复核，不得新取一帧。
 src:=pg_get_functiondef('app.desktop_source(uuid,uuid,bigint)'::regprocedure);
 EXECUTE replace(src,'app.desktop_access(tok,dev,ep,CASE','app.desktop_access(tok,dev,abs(ep),CASE');
END $patch$;

-- 仅唤醒与同一代桌面绑定的人工求助；不改变审批、验证码状态或未决效果。
CREATE FUNCTION app.desktop_wake() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE d app.devices; t run.tasks; payload jsonb;
BEGIN
 SELECT * INTO STRICT d FROM app.devices WHERE id=NEW.device AND control_epoch=NEW.epoch;
 FOR t IN SELECT a.* FROM app.box_waits w JOIN run.tasks a ON a.id=w.task_id
  JOIN app.grants g ON g.id=(a.authority_ref->>'grant')::uuid AND g.revision=(a.authority_ref->>'revision')::bigint
  WHERE w.box_id=d.box_id AND w.generation=d.box_generation AND w.wait_generation=a.wait_generation
   AND w.pause_effect IS NULL AND a.tenant_id=d.tenant_id AND a.owner_bot_id=d.desktop_bot
   AND g.principal_id=d.owner_user_id AND g.revoked_at IS NULL AND g.expires_at>clock_timestamp()
   AND a.state='waiting' AND a.wait_spec @> '{"type":"attention","reason":"desktop_help"}'
   AND a.wait_spec->>'device'=d.id::text AND a.wait_spec->>'control_epoch'=(NEW.epoch-1)::text
   AND a.wait_spec->>'help_key'=a.id||'/'||a.wait_generation
   AND a.pause_requested_at IS NULL AND a.cancel_epoch=0 AND a.deadline>clock_timestamp()
   AND NOT app.pending_input(a) AND app.work_allowed(a.root_id)
   AND NOT EXISTS(SELECT FROM run.effects f WHERE f.task_id=a.id AND f.state IN ('prepared','dispatching','pending','unknown'))
  FOR UPDATE OF a
 LOOP
  payload:=jsonb_build_object('schema_version',1,'generation',t.wait_generation,'observation_seq',t.observation_seq-1,
   'device',d.id,'control_epoch',d.control_epoch,'fresh_frame_required',true);
  UPDATE run.tasks SET state='ready',revision=revision+1,next_check_at=NULL,updated_at=clock_timestamp() WHERE id=t.id;
  INSERT INTO run.events(tenant_id,root_id,task_id,bot_tenant_id,bot_id,consumer,source,kind,dedupe_key,
   payload,payload_hash,priority,deadline,foreground)
  VALUES(t.tenant_id,t.root_id,t.id,t.tenant_id,t.owner_bot_id,'runtime','dm','task_resume',
   t.wait_spec->>'help_key',payload,encode(sha256(convert_to(payload::text,'UTF8')),'hex'),5,t.deadline,false);
  DELETE FROM app.box_waits WHERE box_id=d.box_id AND task_id=t.id;
  UPDATE app.boxes SET input_hold=EXISTS(SELECT FROM app.box_waits WHERE box_id=d.box_id) WHERE id=d.box_id;
  PERFORM pg_notify('hisuda_ready','');
 END LOOP;
 RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION app.desktop_wake() FROM PUBLIC;
CREATE TRIGGER resume_on_return AFTER UPDATE OF confirmed ON app.desktop_transfers FOR EACH ROW
 WHEN(NEW.confirmed AND NOT OLD.confirmed AND NEW.reason='return') EXECUTE FUNCTION app.desktop_wake();
-- +goose StatementEnd

-- +goose Up
-- +goose StatementBegin
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.schema_ready() RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,pg_temp AS $$
 SELECT (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS NOT DISTINCT FROM ARRAY[0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24]::bigint[]
$$;
SET LOCAL ROLE hisuda_owner;
CREATE OR REPLACE FUNCTION app.task_event() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE n bigint; room uuid:=(NEW.authority_ref->>'room')::uuid;
BEGIN
 IF NOT NEW.checkpoint ? 'plan' OR (NEW.revision=OLD.revision AND OLD.checkpoint ? 'plan') THEN RETURN NEW; END IF;
 INSERT INTO app.visible_streams(tenant_id,kind,resource_id) VALUES(NEW.tenant_id,'task',NEW.id) ON CONFLICT DO NOTHING;
 IF FOUND THEN
  UPDATE app.visible_streams SET next_seq=next_seq+1 WHERE tenant_id=NEW.tenant_id AND kind='room'
   AND resource_id=room RETURNING next_seq-1 INTO STRICT n;
  INSERT INTO app.visible_events(tenant_id,stream_kind,stream_id,seq,event_key,event_type,resource_revision,payload)
  VALUES(NEW.tenant_id,'room',room,n,(NEW.goal->>'source')::uuid,'task.link',0,
   jsonb_build_object('source_id',NEW.goal->>'source','task_id',NEW.id));
 END IF;
 UPDATE app.visible_streams SET next_seq=next_seq+1 WHERE tenant_id=NEW.tenant_id AND kind='task'
 AND resource_id=NEW.id RETURNING next_seq-1 INTO STRICT n;
 INSERT INTO app.visible_events(tenant_id,stream_kind,stream_id,seq,event_key,event_type,resource_revision,payload)
 VALUES(NEW.tenant_id,'task',NEW.id,n,NEW.id,'task.updated',NEW.revision,app.task_public(NEW));
 RETURN NEW;
END $$;

REVOKE CREATE ON SCHEMA run FROM hisuda_execution;
-- +goose StatementEnd

-- +goose Up
-- +goose StatementBegin
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.schema_ready() RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,pg_temp AS $$
 SELECT (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS NOT DISTINCT FROM ARRAY(SELECT generate_series(0,99)::bigint)
$$;
SET LOCAL ROLE hisuda_owner;
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;

-- 录像只由受控采集入口写入，来源与派生版本不可拆分。
DO $patch$
DECLARE src text;
BEGIN
 SELECT pg_get_constraintdef(oid) INTO STRICT src FROM pg_constraint WHERE conrelid='app.file_versions'::regclass AND conname='file_versions_media_type_check';
 ALTER TABLE app.file_versions DROP CONSTRAINT file_versions_media_type_check;
 EXECUTE 'ALTER TABLE app.file_versions ADD CONSTRAINT file_versions_media_type_check '||replace(src,'''text/plain''::text','''text/plain''::text, ''video/mp4''::text');
END $patch$;
CREATE TABLE app.demonstrations(
 id uuid PRIMARY KEY DEFAULT uuidv7(),device uuid NOT NULL REFERENCES app.devices(id),epoch bigint NOT NULL,
 actor uuid NOT NULL REFERENCES app.auth_sessions(id),grant_revision bigint NOT NULL,
 state text NOT NULL CHECK(state IN ('record','preview','saved','learning','draft','discarded','unknown')),
 expires_at timestamptz NOT NULL,video uuid REFERENCES app.file_versions(id),manifest jsonb,skill uuid REFERENCES app.documents(id),
 usage_receipt jsonb,request_id uuid UNIQUE);
CREATE UNIQUE INDEX one_demo ON app.demonstrations(device) WHERE state IN ('record','preview');
ALTER TABLE app.demonstrations ENABLE ROW LEVEL SECURITY;
ALTER TABLE app.demonstrations FORCE ROW LEVEL SECURITY;
CREATE POLICY demo_owner ON app.demonstrations TO hisuda_owner USING(true);
CREATE FUNCTION app.demo(tok bytea,dev uuid,ep bigint,op text,rid uuid,data jsonb) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,pg_temp AS $$
DECLARE g app.grants:=app.authorize(tok,'desktop.record',NULL); d app.devices; s uuid; rec app.demonstrations; result jsonb;
BEGIN
 SELECT id INTO STRICT s FROM app.auth_sessions WHERE token_hash=tok;
 SELECT * INTO STRICT d FROM app.devices WHERE id=dev AND tenant_id=g.tenant_id AND owner_user_id=g.principal_id FOR UPDATE;
 IF d.mode<>'human' OR d.control_holder IS DISTINCT FROM s OR d.control_until<=clock_timestamp() OR d.control_epoch<>ep
 OR NOT g.actions @> ARRAY['device.control','files.write'] THEN RAISE insufficient_privilege; END IF;
 result:=app.desktop_access(tok,dev,ep,'view',0);
 IF op='record' THEN
  UPDATE app.demonstrations SET state='discarded' WHERE device=dev AND state IN ('preview','record') AND (epoch<>ep OR expires_at<=clock_timestamp());
  INSERT INTO app.demonstrations(device,epoch,actor,grant_revision,state,expires_at)
   VALUES(dev,ep,s,g.revision,'record',least(d.control_until,clock_timestamp()+interval '30 seconds')) RETURNING * INTO rec;
 ELSE
  SELECT * INTO STRICT rec FROM app.demonstrations WHERE id=rid AND device=dev AND epoch=ep AND actor=s AND grant_revision=g.revision FOR UPDATE;
  IF rec.expires_at<=clock_timestamp() OR rec.state IN ('discarded','draft','unknown') THEN RAISE SQLSTATE 'HS001'; END IF;
  IF op='discard' AND rec.state IN ('record','preview') THEN UPDATE app.demonstrations SET state='discarded' WHERE id=rid;
  ELSIF op='preview' AND rec.state='record' THEN UPDATE app.demonstrations SET state='preview' WHERE id=rid;
  ELSIF op='save' AND rec.state='preview' THEN
   IF data IS NOT NULL THEN
    PERFORM FROM app.file_versions v JOIN app.files f ON f.id=v.file_id WHERE v.id=(data->>'version_id')::uuid AND v.state='committed'
     AND f.tenant_id=g.tenant_id AND f.owner_user_id=g.principal_id AND f.state='active' AND v.media_type='video/mp4' AND v.sha256=data->>'sha256';
    IF NOT FOUND THEN RAISE insufficient_privilege; END IF;
    UPDATE app.demonstrations SET state='saved',video=(data->>'version_id')::uuid,manifest=data,expires_at=d.control_until WHERE id=rid;
   END IF;
  ELSIF op IN ('learn','verify','draft') AND g.actions @> ARRAY['files.read','skills.manage','desktop.learn'] AND EXISTS(
   SELECT FROM app.file_versions v JOIN app.files f ON f.id=v.file_id WHERE v.id=rec.video AND f.state='active'
    AND v.state='committed' AND v.sha256=rec.manifest->>'sha256' FOR SHARE OF v,f) THEN
    IF op='learn' AND rec.state='saved' THEN
     UPDATE app.demonstrations SET state='learning',request_id=uuidv7() WHERE id=rid RETURNING * INTO rec;
    ELSIF op='draft' AND rec.state='learning' THEN
     result:=app.change_skill(tok,'demo.'||rid,NULL,'create',data->'skill');
     UPDATE app.demonstrations SET state='draft',skill=(result->>'id')::uuid,usage_receipt=data->'usage' WHERE id=rid;
     RETURN result;
    ELSIF op<>'verify' OR rec.state<>'learning' THEN RAISE SQLSTATE 'HS001'; END IF;
  ELSE RAISE SQLSTATE 'HS001'; END IF;
 END IF;
 RETURN result||jsonb_build_object('id',rec.id,'request',rec.request_id,'video',rec.video);
END $$;
REVOKE ALL ON FUNCTION app.demo(bytea,uuid,bigint,text,uuid,jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.demo(bytea,uuid,bigint,text,uuid,jsonb) TO hisuda_api;
CREATE FUNCTION app.invalidate_demo() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,pg_temp AS $$
BEGIN
 UPDATE app.documents SET state='deleted',data_epoch=data_epoch+1 WHERE id IN (SELECT skill FROM app.demonstrations WHERE video=NEW.id) AND state<>'deleted';
 UPDATE app.demonstrations SET state='discarded' WHERE video=NEW.id;
 RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION app.invalidate_demo() FROM PUBLIC;
CREATE TRIGGER delete_demo AFTER UPDATE OF state ON app.file_versions FOR EACH ROW WHEN(NEW.state='deleted') EXECUTE FUNCTION app.invalidate_demo();
-- +goose StatementEnd

-- +goose Up
-- +goose StatementBegin
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.schema_ready() RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,pg_temp AS $$
 SELECT (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS NOT DISTINCT FROM ARRAY(SELECT generate_series(0,93)::bigint)
$$;
SET LOCAL ROLE hisuda_owner;
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;


-- 只登记不可变离线分支。实际磁盘由同节点 Host 密封，复制不带任何租约、输入权或登录。
CREATE TABLE app.box_checkpoints(
 id uuid PRIMARY KEY REFERENCES run.effects(id), tenant_id uuid NOT NULL, box_id uuid NOT NULL,
 source_generation bigint NOT NULL, source_bot uuid NOT NULL, grant_id uuid NOT NULL, grant_revision bigint NOT NULL,
 kind text NOT NULL CHECK(kind='fs-only'), ready boolean NOT NULL, digest text NOT NULL CHECK(digest~'^[0-9a-f]{64}$'),
 refs jsonb NOT NULL CHECK(jsonb_typeof(refs)='array' AND jsonb_array_length(refs)<=64),
 parent_id uuid REFERENCES app.box_checkpoints(id), created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 FOREIGN KEY(tenant_id,box_id) REFERENCES app.boxes(tenant_id,id)
);
ALTER TABLE app.box_checkpoints ENABLE ROW LEVEL SECURITY;
ALTER TABLE app.box_checkpoints FORCE ROW LEVEL SECURITY;
CREATE POLICY checkpoint_owner ON app.box_checkpoints TO hisuda_owner USING(true);
ALTER TABLE app.boxes ADD COLUMN checkpoint_id uuid REFERENCES app.box_checkpoints(id);

CREATE FUNCTION app.box_refs(b app.boxes,r jsonb) RETURNS jsonb LANGUAGE plpgsql STABLE
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE base jsonb; mounted jsonb;
BEGIN
 IF r->>'action' IN ('restore','clone','fork') THEN
  SELECT refs INTO STRICT base FROM app.box_checkpoints WHERE id=(r->>'version_id')::uuid AND box_id=b.id
    AND tenant_id=b.tenant_id AND digest=r->>'sha256' AND ready;
  RETURN base;
 END IF;
 IF r->>'action' NOT IN ('snapshot','restart','force_restart') THEN RETURN '[]'; END IF;
 SELECT refs INTO base FROM app.box_checkpoints WHERE id=b.checkpoint_id;
 SELECT jsonb_agg(e.args_ref->'request' ORDER BY e.id) INTO mounted FROM run.effects e
 WHERE e.tenant_id=b.tenant_id AND e.action='box' AND e.state='succeeded'
  AND e.receipt->>'box_id'=b.id::text AND e.receipt->>'generation'=b.generation::text
  AND e.args_ref#>>'{request,action}'='mount';
 RETURN coalesce(base,'[]')||coalesce(mounted,'[]');
END $$;

ALTER FUNCTION app.box_authority(bytea,uuid,jsonb) RENAME TO box_power_authority;
CREATE FUNCTION app.box_authority(tok bytea,bot uuid,req jsonb) RETURNS app.grants LANGUAGE plpgsql
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE a text:=req->>'action'; g app.grants; b app.boxes; cp app.box_checkpoints; item jsonb;
BEGIN
 g:=app.box_power_authority(tok,bot,CASE WHEN a='force_restart' THEN req||'{"action":"restart"}' ELSE req END);
 IF a IN ('open','probe','connect','destroy','kill','reset','pause') THEN RETURN g; END IF;
 SELECT * INTO b FROM app.boxes WHERE id=(req->>'box_id')::uuid AND tenant_id=g.tenant_id AND owner_account_id=g.principal_id;
 IF a IN ('clone','fork','restore') AND NOT EXISTS(SELECT FROM app.box_checkpoints
   WHERE box_id=b.id AND tenant_id=g.tenant_id AND ready AND id=(req->>'version_id')::uuid AND digest=req->>'sha256')
 THEN RAISE no_data_found; END IF;
 FOR cp IN SELECT * FROM app.box_checkpoints WHERE box_id=b.id AND tenant_id=g.tenant_id
  AND (id=b.checkpoint_id OR (a IN ('clone','fork','restore') AND id=(req->>'version_id')::uuid))
 LOOP
  IF cp.source_bot<>bot OR cp.grant_id<>g.id OR cp.grant_revision<>g.revision OR NOT cp.ready THEN RAISE insufficient_privilege; END IF;
  FOR item IN SELECT value FROM jsonb_array_elements(cp.refs) LOOP
   BEGIN
    PERFORM app.box_file_authority(tok,bot,item||jsonb_build_object('generation',b.generation));
   EXCEPTION WHEN no_data_found THEN RAISE insufficient_privilege;
   END;
  END LOOP;
 END LOOP;
 IF a IN ('restart','force_restart','snapshot') AND (jsonb_array_length(app.box_refs(b,req))>64 OR EXISTS(
   SELECT FROM run.effects e WHERE e.tenant_id=g.tenant_id AND e.action='box' AND e.state='succeeded'
    AND e.receipt->>'box_id'=b.id::text AND e.receipt->>'generation'=b.generation::text AND
    e.args_ref#>>'{request,action}' IN ('skill_run','skill_trial'))) THEN RAISE insufficient_privilege; END IF;
 RETURN g;
END $$;
REVOKE ALL ON FUNCTION app.box_authority(bytea,uuid,jsonb),app.box_refs(app.boxes,jsonb) FROM PUBLIC;

DO $patch$
DECLARE src text;
BEGIN
 src:=pg_get_functiondef('app.start_box(uuid,uuid,bigint,boolean)'::regprocedure);
 EXECUTE replace(src,$q$'request',req,'expires'$q$,$q$'request',req,'refs',app.box_refs(b,req),'expires'$q$);
 src:=pg_get_functiondef('app.finish_box(uuid,uuid,bigint,uuid,bigint,text,text,jsonb)'::regprocedure);
 src:=replace(src,'ended boolean;', 'ended boolean; swapped boolean;');
 src:=replace(src,$q$ended:=a='destroy'$q$,$q$
 swapped:=a IN ('restart','force_restart','reset','restore') AND outcome='succeeded';
 IF swapped AND provider IS NOT DISTINCT FROM b.provider_id THEN RAISE check_violation; END IF;
 ended:=a='destroy'$q$);
 src:=replace(src,'(NOT creating AND provider','(NOT creating AND NOT swapped AND provider');
 src:=replace(src,'UPDATE app.boxes SET observed_state=state_next,',$q$
 IF outcome='succeeded' AND a IN ('snapshot','clone','fork','restart','force_restart','restore') THEN
  IF result->>'version_id' IS DISTINCT FROM eid::text THEN RAISE check_violation; END IF;
  INSERT INTO app.box_checkpoints(id,tenant_id,box_id,source_generation,source_bot,grant_id,grant_revision,kind,ready,digest,refs,parent_id)
  VALUES(eid,t,b.id,epoch,(f.args_ref->>'bot')::uuid,(f.args_ref->>'grant')::uuid,(f.args_ref->>'revision')::bigint,
    result->>'classification',true,result->>'sha256',app.box_refs(b,f.args_ref->'request'),
    coalesce((f.args_ref#>>'{request,version_id}')::uuid,b.checkpoint_id));
 END IF;
 IF outcome='unknown' AND a IN ('restart','force_restart','restore','reset') THEN state_next:='unknown'; END IF;
 UPDATE app.boxes SET observed_state=state_next,
  checkpoint_id=CASE WHEN ended OR (swapped AND a='reset') THEN NULL WHEN swapped THEN eid ELSE checkpoint_id END,
  input_hold=CASE WHEN swapped OR ended THEN false ELSE input_hold END,$q$);
 src:=replace(src,$q$WHEN a='resume' AND outcome$q$,$q$WHEN swapped OR a='resume' AND outcome$q$);
 src:=replace(src,$q$WHEN a IN ('pause','resume') THEN NULL$q$,$q$WHEN swapped OR ended OR a IN ('pause','resume') THEN NULL$q$);
 src:=replace(src,'provider_id=CASE WHEN creating','provider_id=CASE WHEN swapped OR creating');
 src:=replace(src,'generation=CASE WHEN ended','generation=CASE WHEN swapped OR ended');
 EXECUTE replace(src,$q$'generation',epoch,'observed'$q$,$q$'generation',CASE WHEN swapped THEN epoch+1 ELSE epoch END,'observed'$q$);
END $patch$;
-- +goose StatementEnd

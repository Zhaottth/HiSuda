-- +goose Up
-- +goose StatementBegin
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.schema_ready() RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,pg_temp AS $$
 SELECT (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS NOT DISTINCT FROM ARRAY(SELECT generate_series(0,88)::bigint)
$$;
SET LOCAL ROLE hisuda_owner;
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;


ALTER TABLE app.file_versions DROP CONSTRAINT file_versions_media_type_check;
ALTER TABLE app.file_versions ADD CONSTRAINT file_versions_media_type_check CHECK(media_type IN ('application/vnd.hisuda.skill+zip','text/plain','image/png','image/jpeg',
 'application/vnd.openxmlformats-officedocument.presentationml.presentation',
 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
 'application/vnd.openxmlformats-officedocument.wordprocessingml.document') OR
 media_type='application/x-ndjson' AND state<>'staging' AND source_ref ?& ARRAY['task','scope','parts','through']);
DO $$
DECLARE prior name;
BEGIN
 SELECT conname INTO STRICT prior FROM pg_constraint WHERE conrelid='app.document_versions'::regclass
 AND contype='c' AND pg_get_constraintdef(oid) LIKE '%jsonb_typeof(resources)%';
 EXECUTE format('ALTER TABLE app.document_versions DROP CONSTRAINT %I',prior);
END $$;
ALTER TABLE app.document_versions
 ADD CHECK(jsonb_typeof(resources)='object' AND (source='builtin' AND octet_length(resources::text)<=4096 OR
  source='owner' AND (resources='{}' OR resources ?& ARRAY['version_id','sha256','entries'] AND octet_length(resources::text)<=131072))),
 ADD COLUMN package_id uuid GENERATED ALWAYS AS ((resources->>'version_id')::uuid) STORED,
 ADD FOREIGN KEY(tenant_id,package_id) REFERENCES app.file_versions(tenant_id,id);

CREATE FUNCTION app.package_current(g app.grants,vid uuid,h text) RETURNS boolean LANGUAGE sql
 SET search_path=pg_catalog,app,pg_temp AS $$
 SELECT 'files.read'=ANY(g.actions) AND EXISTS(
  SELECT FROM app.files f JOIN app.file_versions v ON (v.tenant_id,v.file_id)=(f.tenant_id,f.id)
  WHERE v.id=vid AND f.tenant_id=g.tenant_id AND f.owner_user_id=g.principal_id AND f.state='active'
   AND f.classification='formal' AND v.state='committed' AND v.scan_state='clean' AND v.object_key=v.id
   AND v.media_type='application/vnd.hisuda.skill+zip' AND v.sha256=h AND v.bytes<=65536 FOR SHARE OF f,v)
$$;
CREATE FUNCTION app.package_allowed(tok bytea,vid uuid,h text) RETURNS boolean LANGUAGE sql SECURITY DEFINER
 SET search_path=pg_catalog,app,pg_temp AS $$
 SELECT app.package_current(app.skill_grant(tok,'skills.manage'),vid,h)
$$;
REVOKE ALL ON FUNCTION app.package_current(app.grants,uuid,text),app.package_allowed(bytea,uuid,text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.package_allowed(bytea,uuid,text) TO hisuda_api;

-- 复用旧写入回执与原工作领取。资源正文只在精确路径命中后进入工作证据。
DO $patch$
DECLARE src text;
BEGIN
 src:=pg_get_functiondef('app.change_skill(bytea,text,uuid,text,jsonb)'::regprocedure);
 src:=replace(src,'PERFORM pg_advisory_xact_lock', $q$
 IF p ? 'package' AND (op<>'create' OR NOT app.package_current(g,(p#>>'{package,version_id}')::uuid,p#>>'{package,sha256}')) THEN RAISE no_data_found; END IF;
 PERFORM pg_advisory_xact_lock$q$);
 src:=replace(src,'description,body,source,license)','description,body,source,license,resources)');
 EXECUTE replace(src,$q$'owner',p->>'license')$q$,$q$'owner',p->>'license',coalesce(p->'package','{}'))$q$);
 src:=pg_get_functiondef('app.read_skill(bytea,uuid,integer,bigint,text,text)'::regprocedure);
 EXECUTE replace(src,$q$IF op='read_skill_resource' THEN$q$,$q$
 IF v.package_id IS NOT NULL THEN
  IF NOT app.package_current(g,v.package_id,v.resources->>'sha256') THEN RAISE no_data_found; END IF;
  IF op='read_skill_resource' THEN
   IF NOT (v.resources->'entries') ? path OR path LIKE 'scripts/%' THEN RAISE no_data_found; END IF;
   RETURN app.skill_header(d,v)||(v.resources-'entries')||jsonb_build_object('resource',v.resources->'entries'->>path);
  ELSIF op IN ('export','load_skill') THEN
   RETURN app.skill_header(d,v)||(v.resources-'entries')||jsonb_build_object('body',v.body);
  END IF;
 END IF;
 IF op='read_skill_resource' THEN$q$);
 src:=pg_get_functiondef('app.skill_bound(app.grants,jsonb)'::regprocedure);
 EXECUTE replace(src,$q$AND (NOT src ? 'resource' OR v.source='builtin'$q$,$q$
  AND (v.package_id IS NULL OR app.package_current(g,v.package_id,v.resources->>'sha256'))
  AND (NOT src ? 'resource' OR v.package_id IS NOT NULL AND (v.resources->'entries') ? (src->>'resource')
   AND src->>'resource' ~ '^(assets|references)/' OR v.source='builtin'$q$);
 src:=pg_get_functiondef('app.child_source_sync(run.runs,uuid,uuid,jsonb)'::regprocedure);
 EXECUTE replace(src,$q$IF src ? 'resource' THEN$q$,$q$
 IF v.package_id IS NOT NULL AND src ? 'resource' THEN
  IF src->>'resource' !~ '^(assets|references)/' OR NOT (v.resources->'entries') ? (src->>'resource') THEN RAISE insufficient_privilege; END IF;
  data:=data||jsonb_build_object('path',src->>'resource','resource',v.resources->'entries'->>(src->>'resource'));
 ELSIF src ? 'resource' THEN$q$);
END $patch$;
-- +goose StatementEnd

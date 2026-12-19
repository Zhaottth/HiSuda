-- +goose Up
-- +goose StatementBegin
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.schema_ready() RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,pg_temp AS $$
 SELECT (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS NOT DISTINCT FROM ARRAY(SELECT generate_series(0,89)::bigint)
$$;
SET LOCAL ROLE hisuda_owner;
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;


-- 内置包与用户包走同一执行围栏，固定入口，不安装包内声明的依赖。
DO $$
DECLARE t uuid; d uuid;
BEGIN
 SELECT tenant_id INTO STRICT t FROM app.documents WHERE scope_type='platform' AND title='review-notes';
 INSERT INTO app.documents(tenant_id,scope_type,scope_id,title,state,approved)
 VALUES(t,'platform',t,'box-sum','active','{1}') RETURNING id INTO d;
 INSERT INTO app.document_versions(tenant_id,document_id,version,description,source,license,body,resources)
 VALUES(t,d,1,'Add two sample numbers in an isolated Box.','builtin','CC0-1.0',
 'Run the pinned Python 3 sample.', '{"scripts/run.py":"print(sum([19,23]))"}');
END $$;

CREATE FUNCTION app.script_source(g app.grants,r jsonb) RETURNS jsonb LANGUAGE plpgsql
 SET search_path=pg_catalog,app,pg_temp AS $$
DECLARE v app.document_versions;
BEGIN
 IF NOT (g.actions @> ARRAY['skills.execute','skills.read','box.work'] AND
   g.constraints @> '{"script_env":"python3-stdlib"}' AND coalesce(g.constraints->'script_pins' ? (r->>'path'),false))
 THEN RAISE insufficient_privilege; END IF;
 SELECT x.* INTO v FROM app.documents d JOIN app.document_versions x ON d.id=x.document_id
 WHERE app.skill_visible(d,g) AND d.id||'@'||x.version||'@'||d.data_epoch=r->>'path' AND x.content_hash=r->>'sha256'
 AND x.package_id::text IS NOT DISTINCT FROM r->>'version_id'
 AND ((r->>'action'='skill_run' AND d.state='active' AND x.version=ANY(d.approved)) OR
  (r->>'action'='skill_trial' AND 'skills.manage'=ANY(g.actions) AND x.source='owner' AND d.approved='{}'))
 AND (x.source='builtin' AND x.resources ? 'scripts/run.py' OR x.package_id IS NOT NULL AND
  app.package_current(g,x.package_id,x.resources->>'sha256') AND (x.resources->'entries') ? 'scripts/run.py') FOR SHARE OF d;
 IF NOT FOUND THEN RAISE insufficient_privilege; END IF;
 RETURN jsonb_build_object('version_id',v.package_id,'sha256',v.resources->>'sha256',
  'code',coalesce(v.resources->>'scripts/run.py',v.resources#>>'{entries,scripts/run.py}'));
END $$;

ALTER FUNCTION app.box_authority(bytea,uuid,jsonb) RENAME TO box_file_authority;
CREATE FUNCTION app.box_authority(tok bytea,bot uuid,req jsonb) RETURNS app.grants LANGUAGE plpgsql
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE a text:=req->>'action'; g app.grants; e run.effects;
BEGIN
 g:=app.box_file_authority(tok,bot,CASE WHEN a IN ('skill_trial','skill_run') THEN req||'{"action":"shell"}' ELSE req END);
 IF a IN ('skill_trial','skill_run') THEN PERFORM app.script_source(g,req); END IF;
 IF a NOT IN ('open','connect','probe','destroy','kill') THEN
  FOR e IN SELECT * FROM run.effects x WHERE x.tenant_id=g.tenant_id AND x.action='box' AND x.state='succeeded'
   AND x.receipt->>'box_id'=req->>'box_id' AND x.receipt->>'generation'=req->>'generation'
   AND x.args_ref#>>'{request,action}' IN ('skill_trial','skill_run')
  LOOP
   IF e.args_ref->>'bot'<>bot::text OR e.args_ref->>'grant'<>g.id::text OR e.args_ref->>'revision'<>g.revision::text
    THEN RAISE insufficient_privilege; END IF;
   BEGIN
    PERFORM app.script_source(g,e.args_ref->'request');
   EXCEPTION WHEN insufficient_privilege THEN
    -- 试跑转为已批准的同一版本仍有读取权。
    IF e.args_ref#>>'{request,action}'<>'skill_trial' THEN RAISE; END IF;
    PERFORM app.script_source(g,(e.args_ref->'request')||'{"action":"skill_run"}');
   END;
  END LOOP;
 END IF;
 RETURN g;
END $$;
CREATE FUNCTION app.box_script(eid uuid,worker uuid,gen bigint) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE f run.effects; g app.grants; tok bytea;
BEGIN
 SELECT * INTO STRICT f FROM run.effects WHERE id=eid AND action='box' AND executor='product' AND state='dispatching'
 AND dispatch_generation=gen AND dispatch_owner=worker AND dispatch_until>clock_timestamp()
 AND args_ref#>>'{request,action}' IN ('skill_trial','skill_run');
 SELECT token_hash INTO STRICT tok FROM app.auth_sessions WHERE id=(f.args_ref->>'session')::uuid AND tenant_id=f.tenant_id;
 g:=app.box_authority(tok,(f.args_ref->>'bot')::uuid,f.args_ref->'request');
 IF g.id::text<>f.args_ref->>'grant' OR g.revision::text<>f.args_ref->>'revision' THEN RAISE insufficient_privilege; END IF;
 RETURN app.script_source(g,f.args_ref->'request');
END $$;
REVOKE ALL ON FUNCTION app.script_source(app.grants,jsonb),app.box_authority(bytea,uuid,jsonb),app.box_script(uuid,uuid,bigint) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.box_script(uuid,uuid,bigint) TO hisuda_api;
DO $$
BEGIN
 EXECUTE replace(pg_get_functiondef('app.box_submit(bytea,uuid,text,jsonb,integer)'::regprocedure),
  $q$IN ('shell','pty')$q$,$q$IN ('shell','pty','skill_run','skill_trial')$q$);
END $$;
-- +goose StatementEnd

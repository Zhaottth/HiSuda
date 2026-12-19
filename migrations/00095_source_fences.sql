-- +goose Up
-- +goose StatementBegin
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.schema_ready() RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,pg_temp AS $$
 SELECT (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS NOT DISTINCT FROM ARRAY(SELECT generate_series(0,95)::bigint)
$$;
SET LOCAL ROLE hisuda_owner;
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;


-- 目录、显式启用和工作者共同继承撤权与删除。旧草稿仍允许所有者停用、删除。
DO $patch$
DECLARE src text;
BEGIN
 src:=pg_get_functiondef('app.discover_skills(bytea,text)'::regprocedure);
 EXECUTE replace(src,'AND app.skill_visible(d,g)', $q$AND app.skill_visible(d,g)
   AND NOT EXISTS(SELECT FROM app.document_versions x WHERE x.document_id=d.id AND x.version=d.current_version
    AND x.package_id IS NOT NULL AND NOT app.package_current(g,x.package_id,x.resources->>'sha256'))$q$);
 src:=pg_get_functiondef('app.change_skill(bytea,text,uuid,text,jsonb)'::regprocedure);
 src:=replace(src,$q$op<>'create' OR NOT app.package_current$q$,$q$op NOT IN ('create','version') OR NOT app.package_current$q$);
 EXECUTE replace(src,E'  CASE op\n',$q$
 IF p ? 'package' AND (d.title IS DISTINCT FROM p->>'name' OR d.scope_type IS DISTINCT FROM scope)
 THEN RAISE check_violation; END IF;
 IF op IN ('enable','rollback') AND EXISTS(SELECT FROM app.document_versions x WHERE x.document_id=d.id
   AND x.version=n AND x.package_id IS NOT NULL AND NOT app.package_current(g,x.package_id,x.resources->>'sha256'))
 THEN RAISE no_data_found; END IF;
 CASE op
$q$);
 src:=pg_get_functiondef('app.child_source_sync(run.runs,uuid,uuid,jsonb)'::regprocedure);
 EXECUTE replace(src,$q$RETURN (cmd||jsonb_build_object('Evidence'$q$,$q$
 IF v.package_id IS NOT NULL THEN cmd:=cmd||jsonb_build_object('Package',v.resources-'entries'); END IF;
 RETURN (cmd||jsonb_build_object('Evidence'$q$);
 src:=pg_get_functiondef('app.script_source(app.grants,jsonb)'::regprocedure);
 EXECUTE replace(src,$q$AND d.approved='{}'$q$,$q$AND NOT x.version=ANY(d.approved)$q$);
END $patch$;

-- 复用进程终态证明。正常检查点在写者未收束时拒绝，强制重启由用户单独发起。
DO $patch$
DECLARE src text;
BEGIN
 src:=pg_get_functiondef('app.box_idle(app.boxes)'::regprocedure);
 src:=replace(src,'app.box_idle(', 'app.box_quiescent(');
 EXECUTE replace(src, $q$AND b.input_hold AND
 NOT EXISTS(SELECT FROM app.box_waits w WHERE w.box_id=b.id AND w.generation=b.generation AND w.expires_at>clock_timestamp())$q$, '');
 src:=pg_get_functiondef('app.box_authority(bytea,uuid,jsonb)'::regprocedure);
 EXECUTE replace(src,$q$IF a IN ('restart','force_restart','snapshot')$q$,$q$
 IF a IN ('restart','snapshot') AND b.id IS NOT NULL AND b.active_effect IS NULL
    AND b.generation=(req->>'generation')::bigint AND NOT app.box_quiescent(b) THEN RAISE SQLSTATE 'HS001'; END IF;
 IF a IN ('restart','force_restart','snapshot')$q$);
 src:=pg_get_functiondef('app.start_box(uuid,uuid,bigint,boolean)'::regprocedure);
 EXECUTE replace(src,'EXCEPTION WHEN invalid_password OR', $q$EXCEPTION WHEN SQLSTATE 'HS001' OR invalid_password OR$q$);
END $patch$;
REVOKE ALL ON FUNCTION app.box_quiescent(app.boxes) FROM PUBLIC;
-- +goose StatementEnd

-- +goose Up
-- +goose StatementBegin
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.schema_ready() RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,pg_temp AS $$
 SELECT (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS NOT DISTINCT FROM ARRAY(SELECT generate_series(0,74)::bigint)
$$;
SET LOCAL ROLE hisuda_owner;
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;

-- 原撤权检查也收回技能来源失效的在途工作。只停原根，待核效果与预留沿用原回执。
CREATE OR REPLACE FUNCTION app.reap_delegations() RETURNS void LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE t run.tasks;
BEGIN
 IF session_user<>'hisuda_runtime' OR current_database()<>'hisuda_test' OR NOT run.schema_ready() THEN RAISE insufficient_privilege; END IF;
 FOR t IN SELECT w.* FROM run.tasks w JOIN run.root_scopes r ON w.root_id=r.id
  WHERE w.kind='work' AND (w.checkpoint ? 'delegation' OR w.checkpoint#>>'{work_read,kind}'='skill') AND w.state IN ('ready','running','waiting') AND r.state='active'
   AND least(r.deadline,w.deadline)>clock_timestamp() AND NOT app.work_allowed(w.root_id) ORDER BY w.id LIMIT 8 LOOP
  t:=app.lock_task_control(t);
  IF t.state IN ('ready','running','waiting') AND NOT app.work_allowed(t.root_id) THEN PERFORM app.request_cancel(t); END IF;
 END LOOP;
END $$;


-- 活动文档下的新草稿也必须明确标为不可用。此阶段无外部依赖或可执行权限。
CREATE OR REPLACE FUNCTION app.skill_header(d app.documents,v app.document_versions) RETURNS jsonb LANGUAGE sql STABLE
 SET search_path=pg_catalog,app,pg_temp AS $$
 SELECT jsonb_build_object('id',d.id,'scope',d.scope_type,'name',d.title,'description',v.description,
 'number',v.version,'revision',d.revision,'state',d.state,'hash',v.content_hash,'source',v.source,'license',v.license,
 'available',d.state='active' AND v.version=ANY(d.approved),'dependencies','[]'::jsonb,
 'required_capabilities',v.required_capabilities,'pin',d.id||'@'||v.version||'@'||d.data_epoch)
$$;

-- +goose StatementEnd

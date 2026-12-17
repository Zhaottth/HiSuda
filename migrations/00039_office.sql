-- +goose Up
-- +goose StatementBegin
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.schema_ready() RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,pg_temp AS $$
 SELECT (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS NOT DISTINCT FROM ARRAY(SELECT generate_series(0,39)::bigint)
$$;
SET LOCAL ROLE hisuda_owner;
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;

-- 只扩声明类型，原任务上下文仍不可上传，办公原件只走 Box 扫描与提交。
-- 32 的多列检查由 PG 命名，按唯一的上下文类型检查定位。
DO $$
DECLARE prior name;
BEGIN
 SELECT conname INTO STRICT prior FROM pg_constraint
 WHERE conrelid='app.file_versions'::regclass AND contype='c'
 AND pg_get_constraintdef(oid) LIKE '%application/x-ndjson%';
 EXECUTE format('ALTER TABLE app.file_versions DROP CONSTRAINT %I',prior);
END $$;
ALTER TABLE app.file_versions ADD CONSTRAINT file_versions_media_type_check CHECK(media_type IN ('text/plain','image/png','image/jpeg',
 'application/vnd.openxmlformats-officedocument.presentationml.presentation',
 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
 'application/vnd.openxmlformats-officedocument.wordprocessingml.document') OR
 media_type='application/x-ndjson' AND state<>'staging' AND source_ref ?& ARRAY['task','scope','parts','through']);
-- +goose StatementEnd

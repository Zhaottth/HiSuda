-- +goose Up
-- +goose StatementBegin
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.schema_ready() RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,pg_temp AS $$
 SELECT (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS NOT DISTINCT FROM ARRAY(SELECT generate_series(0,37)::bigint)
$$;
SET LOCAL ROLE hisuda_owner;
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;

-- 原登录只在数据库内复核，工作者不能提取可用作其他 API 的会话摘要。
REVOKE EXECUTE ON FUNCTION app.box_file_token(uuid,uuid,bigint) FROM PUBLIC,hisuda_api,hisuda_runtime;
CREATE FUNCTION app.box_transfer(eid uuid,worker uuid,gen bigint,op text,vid uuid,p jsonb)
 RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE tok bytea:=app.box_file_token(eid,worker,gen); req jsonb; who uuid; t uuid;
 k text:='box.'||eid::text; v jsonb;
BEGIN
 SELECT args_ref->'request',(args_ref->>'actor')::uuid,tenant_id INTO STRICT req,who,t FROM run.effects
 WHERE id=eid AND action='box' AND executor='product';
 IF req->>'action'='mount' THEN
  IF op IS DISTINCT FROM 'inspect' OR vid IS DISTINCT FROM (req->>'version_id')::uuid THEN RAISE insufficient_privilege; END IF;
 ELSIF req->>'action'='save' THEN
  IF op='begin' THEN
   IF vid IS NOT NULL OR p ? 'file_id' OR p ? 'base_version' OR p->>'task_id' IS DISTINCT FROM req->>'task_id'
    OR p->>'name' IS DISTINCT FROM regexp_replace(req->>'path','^.*/','') OR (p->>'bytes')::bigint NOT BETWEEN 1 AND 1048576
   THEN RAISE insufficient_privilege; END IF;
  ELSIF op NOT IN ('chunk','inspect','complete') OR NOT EXISTS(
   SELECT FROM app.request_receipts WHERE tenant_id=t AND actor_id=who AND operation='files.begin'
   AND idempotency_key=k AND file_version_id=vid) THEN RAISE insufficient_privilege;
  END IF;
 ELSE RAISE insufficient_privilege;
 END IF;
 v:=app.file_upload(tok,op,CASE WHEN op IN ('inspect','chunk') THEN '' ELSE k END,vid,p);
 RETURN v-'nonce';
END $$;
REVOKE EXECUTE ON FUNCTION app.box_transfer(uuid,uuid,bigint,text,uuid,jsonb) FROM PUBLIC,hisuda_runtime;
GRANT EXECUTE ON FUNCTION app.box_transfer(uuid,uuid,bigint,text,uuid,jsonb) TO hisuda_api;
-- +goose StatementEnd

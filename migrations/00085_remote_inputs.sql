-- +goose Up
-- +goose StatementBegin
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.schema_ready() RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,pg_temp AS $$
 SELECT (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS NOT DISTINCT FROM ARRAY(SELECT generate_series(0,85)::bigint)
$$;
SET LOCAL ROLE hisuda_owner;
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;


-- 授权主体从原 API 找到当前交互、草稿与未决项，不暴露远端不透明状态或令牌。
CREATE FUNCTION app.remote_index(tok bytea) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE g app.grants:=app.skill_grant(tok,'apps.manage');
BEGIN
 RETURN app.remote_access(tok,'list','{}')||jsonb_build_object(
  'interactions',coalesce((SELECT jsonb_agg(jsonb_build_object('effect',z.id,'slot',x.connection_id,'tool',x.tool,
    'status',z.state,'mode',z.continuation_state->>'mode','cancel_requested',z.cancel_requested_at IS NOT NULL,
    'cancel_sent',coalesce(z.continuation_state ? 'cancel_sent',false))) FROM app.remote_permits x JOIN run.effects z ON z.id=x.effect_id
    WHERE x.grant_id=g.id AND z.state IN ('pending','unknown','dispatching')),'[]'),
  'drafts',coalesce((SELECT jsonb_agg(rowdata) FROM (SELECT DISTINCT ON (id) jsonb_build_object('draft',id,'version',version,
    'tool',tool,'slot',slot,'approved',approved_at IS NOT NULL) rowdata FROM app.outbound_drafts WHERE grant_id=g.id
    ORDER BY id DESC,version DESC LIMIT 100) ds),'[]'));
END $$;

-- 在原句柄登记补问。重复轮询不换 nonce，不再消费同一回答。
CREATE FUNCTION app.remote_question(eid uuid,v bigint,p jsonb) RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
BEGIN
 UPDATE run.effects SET continuation_state=continuation_state||p,revision=revision+1,next_check_at=clock_timestamp()+interval '1 second'
  WHERE id=eid AND revision=v AND state='pending' AND tool_name='mcp' AND continuation_state ? 'handle'
   AND NOT continuation_state ? 'input' AND cancel_requested_at IS NULL AND app.work_allowed(root_id)
   AND p-ARRAY['nonce','input','mode','prompt','choices','url','question_hash']='{}';
 RETURN FOUND;
END $$;
CREATE FUNCTION app.validate_remote_answer() RETURNS trigger LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
DECLARE p jsonb:=NEW.continuation_state;
BEGIN
 IF OLD.continuation_state ? 'answer' AND p->>'answer' IS DISTINCT FROM OLD.continuation_state->>'answer'
 OR p ? 'answer' AND NOT coalesce(p->>'answer' IN ('decline','cancel') OR p->>'mode'='url' AND p->>'answer'='accept'
   OR p->>'mode'='form' AND (p->'choices') ? (p->>'answer'),false) THEN RAISE insufficient_privilege; END IF;
 RETURN NEW;
END $$;
CREATE TRIGGER remote_answer BEFORE UPDATE OF continuation_state ON run.effects FOR EACH ROW
 WHEN (OLD.tool_name='mcp') EXECUTE FUNCTION app.validate_remote_answer();
REVOKE EXECUTE ON FUNCTION app.remote_question(uuid,bigint,jsonb),app.remote_index(bytea),app.validate_remote_answer() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.remote_index(bytea),app.remote_question(uuid,bigint,jsonb) TO hisuda_api;

-- 轮换一经开始，旧令牌不再具有派发资格。限同一个已批准来源使用。
DO $patch$
DECLARE src text;
BEGIN
 src:=pg_get_functiondef('app.remote_bound(app.grants,jsonb)'::regprocedure);
 IF strpos(src,'x.revision=c.credential_revision')=0 THEN RAISE check_violation; END IF;
 EXECUTE replace(src,'x.revision=c.credential_revision',$q$x.revision=c.credential_revision AND NOT c.rotating
  AND (x.effect_id IS NULL OR EXISTS(SELECT FROM run.effects used JOIN run.tasks child ON child.id=used.task_id
   WHERE used.id=x.effect_id AND child.goal->>'source'=a->>'source'))
  AND (c.credential_id IS NULL OR EXISTS(SELECT FROM app.credentials k WHERE k.id=c.credential_id AND k.state='active'
   AND k.revision=c.credential_revision AND k.expires_at>clock_timestamp()))$q$);
END $patch$;

-- +goose StatementEnd

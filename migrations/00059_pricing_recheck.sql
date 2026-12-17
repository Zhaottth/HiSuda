-- +goose Up
-- +goose StatementBegin
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.schema_ready() RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,pg_temp AS $$
 SELECT (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS NOT DISTINCT FROM ARRAY(SELECT generate_series(0,59)::bigint)
$$;
-- 私有函数只在已鉴权的产品事务中复用。既不扩大执行角色的 RLS，也不向登录角色开放底表。
ALTER FUNCTION run.apply_task_input(run.runs,uuid,uuid,bigint) SECURITY INVOKER;
REVOKE EXECUTE ON FUNCTION run.apply_task_input(run.runs,uuid,uuid,bigint) FROM PUBLIC,hisuda_runtime,hisuda_api;
SET LOCAL ROLE hisuda_owner;
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;

-- 原 SendMessage 也能带改口标记。禁止在受限模式直接更新要求或抢交暂存前的版本。
CREATE FUNCTION app.check_change_budget() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE t run.tasks; i app.dm_inputs; e app.entitlements; ts timestamptz;
BEGIN
 SELECT * INTO STRICT t FROM run.tasks WHERE id=NEW.task_id AND tenant_id=NEW.tenant_id;
 ts:=clock_timestamp();
 e:=app.current_plan(t.tenant_id,(t.authority_ref->>'owner')::uuid,ts);
 IF e.id IS NULL THEN RETURN NEW; END IF;
 SELECT * INTO STRICT i FROM app.dm_inputs WHERE source_id=NEW.dedupe_key::uuid AND tenant_id=t.tenant_id;
 IF app.quota_view(e,ts)->'can_start_work' IS DISTINCT FROM 'true'::jsonb THEN RAISE insufficient_privilege; END IF;
 IF session_user='hisuda_api' THEN
  IF i.change_task IS DISTINCT FROM t.id OR i.change_state IS DISTINCT FROM 'saved' THEN RAISE insufficient_privilege; END IF;
 ELSIF NOT app.plan_work_allowed(t.tenant_id,e.beneficiary_id,i.model_id) OR
    EXISTS(SELECT FROM app.dm_inputs WHERE change_task=t.id AND change_state='saved')
 THEN RAISE insufficient_privilege; END IF;
 RETURN NEW;
END $$;
CREATE TRIGGER check_change_budget BEFORE INSERT ON run.events FOR EACH ROW
 WHEN (NEW.source='task' AND NEW.kind='requirements_changed') EXECUTE FUNCTION app.check_change_budget();

-- 只读的排队筛选不抢派发锁。准入时仍在原预留事务复核。
ALTER FUNCTION app.child_capacity(run.tasks) RENAME TO child_capacity_base;
REVOKE EXECUTE ON FUNCTION app.child_capacity_base(run.tasks) FROM hisuda_execution;
CREATE FUNCTION app.child_capacity(t run.tasks) RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE e app.entitlements; ts timestamptz:=clock_timestamp();
BEGIN
 IF NOT app.child_capacity_base(t) THEN RETURN false; END IF;
 e:=app.current_plan(t.tenant_id,(t.authority_ref->>'owner')::uuid,ts);
 IF e.id IS NULL THEN RETURN true; END IF;
 RETURN app.quota_view(e,ts)->'can_start_work' IS NOT DISTINCT FROM 'true'::jsonb
  AND NOT EXISTS(SELECT FROM app.dm_inputs i WHERE i.change_task=t.id AND i.change_state='saved');
END $$;
GRANT EXECUTE ON FUNCTION app.child_capacity(run.tasks) TO hisuda_execution;

-- 仅阻止新工作工具，保留发回执、停止和未知效果核查。
CREATE FUNCTION app.check_work_budget() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE owner_id uuid;
BEGIN
 SELECT (authority_snapshot->>'owner')::uuid INTO STRICT owner_id FROM run.root_scopes
  WHERE tenant_id=NEW.tenant_id AND id=NEW.root_id;
 IF owner_id IS NOT NULL AND NOT app.plan_work_allowed(NEW.tenant_id,owner_id,NULL) THEN RAISE SQLSTATE 'HS005'; END IF;
 RETURN NEW;
END $$;
CREATE TRIGGER check_work_budget BEFORE UPDATE OF state ON run.effects FOR EACH ROW
 WHEN (OLD.state='prepared' AND NEW.state='dispatching' AND NEW.kind='tool' AND NEW.action<>'SendMessage')
 EXECUTE FUNCTION app.check_work_budget();

-- 禁止非受审的来源跨用途套用。首次体验不可重复发放，不向客户和运行角色开放写权限。
CREATE UNIQUE INDEX onboarding_grant_once ON app.entitlements(tenant_id,beneficiary_id) WHERE source_kind='onboarding';
CREATE FUNCTION app.plan_consistency() RETURNS trigger LANGUAGE plpgsql SET search_path=pg_catalog,app,pg_temp AS $$
BEGIN
 IF NEW.source_kind NOT IN ('free','subscription','onboarding','enterprise') OR NEW.beneficiary_kind<>'user'
  OR NEW.effective_until IS NULL OR NEW.state<>'active' OR NEW.source_ref IS NULL OR NEW.grant_key='dev-model'
  OR NOT EXISTS(SELECT FROM app.catalog c JOIN app.config_versions v ON v.catalog_id=c.id
   WHERE c.key||'/'||v.version=NEW.plan_ref AND v.digest=NEW.policy_digest AND v.config=NEW.benefits_snapshot
    AND c.state='active' AND v.published_at<=NEW.effective_from)
 THEN RAISE check_violation; END IF;
 RETURN NEW;
END $$;
CREATE TRIGGER plan_consistency BEFORE INSERT ON app.entitlements FOR EACH ROW
 WHEN (NEW.plan_ref IS NOT NULL) EXECUTE FUNCTION app.plan_consistency();
-- +goose StatementEnd

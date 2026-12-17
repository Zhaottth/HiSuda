-- +goose Up
-- +goose StatementBegin
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.schema_ready() RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,pg_temp AS $$
 SELECT (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS NOT DISTINCT FROM ARRAY(SELECT generate_series(0,62)::bigint)
$$;
SET LOCAL ROLE hisuda_owner;
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;

-- 同一付款人只认当前有效的周池。临时预留和确实耗尽分开，群聊不消耗私聊陪伴池。
CREATE OR REPLACE FUNCTION app.reap_groups() RETURNS void LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE selected app.rooms; policy app.entitlements; at_time timestamptz; exhausted boolean;
BEGIN
 FOR selected IN SELECT q.* FROM app.rooms q JOIN run.events e ON e.id=(q.wave#>>'{current,event}')::uuid
  WHERE q.kind='group' AND q.wave#>>'{current,state}'='open' AND (e.state='dead' OR
    e.state='done' AND NOT EXISTS(SELECT FROM run.runs s WHERE s.root_id=e.root_id AND s.state='active' AND s.claim_until>clock_timestamp()))
  LIMIT 16 FOR UPDATE OF q SKIP LOCKED LOOP
  at_time:=clock_timestamp();
  policy:=app.current_plan(selected.tenant_id,selected.owner_user_id,at_time);
  IF policy.id IS NULL THEN
   exhausted:=EXISTS(SELECT FROM app.quota_periods q WHERE q.tenant_id=selected.tenant_id
    AND q.beneficiary_id=selected.owner_user_id AND q.quota_key='advanced.week'
    AND q.period_start<=at_time AND q.period_end>at_time AND q.used_units>=q.limit_units);
  ELSE
   exhausted:=app.quota_view(policy,at_time)#>>'{advanced,state}'='exhausted';
  END IF;
  PERFORM app.advance_group(selected.id,(selected.wave#>>'{current,root}')::uuid,
   CASE WHEN exhausted THEN 'quota' ELSE 'failed' END);
 END LOOP;
 UPDATE app.rooms r SET wave=wave-'retiring' WHERE kind='group' AND wave#>>'{retiring,state}'='retiring' AND
  NOT EXISTS(SELECT FROM run.events e WHERE e.id=(r.wave#>>'{retiring,event}')::uuid AND e.state IN ('ready','claimed','parked'))
  AND NOT EXISTS(SELECT FROM run.runs s WHERE s.root_id=(r.wave#>>'{retiring,root}')::uuid AND s.state='active');
END $$;

-- 只在本人本次授权的单跳文字任务中提供角色分工。主模型直接选择，接单事务仍核路线、版本和资源。
ALTER FUNCTION app.turn_material(uuid,jsonb) RENAME TO turn_material_v61;
CREATE FUNCTION app.turn_material(turn uuid,a jsonb) RETURNS jsonb LANGUAGE plpgsql
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE material jsonb:=app.turn_material_v61(turn,a); options jsonb;
BEGIN
 IF a ? 'personal_group' OR NOT app.can_decide(turn) OR NOT app.chat_text_allowed(turn) THEN RETURN material; END IF;
 SELECT jsonb_agg(jsonb_build_object('bot_id',b.id,'assignment',step->>'assignment',
  'available',step->'available'='true'::jsonb AND step->'accept'='true'::jsonb) ORDER BY b.id)
 INTO options FROM app.grants g JOIN app.bots b ON b.tenant_id=g.tenant_id AND b.owner_user_id=g.principal_id
 CROSS JOIN LATERAL (SELECT g.constraints->'delegate_routes'->b.id::text AS route) routes
 CROSS JOIN LATERAL (SELECT route->0 AS step) first_step
 WHERE g.id=(a->>'grant')::uuid AND g.principal_id::text=a->>'owner' AND g.revision::text=a->>'revision'
  AND g.actions @> ARRAY['task.delegate','task.accept'] AND b.state='active' AND b.id::text<>a->>'bot'
  AND g.constraints->'delegate_bots' ? b.id::text AND g.constraints->'chat_bots' ? b.id::text
  AND jsonb_typeof(g.constraints->'delegate_routes')='object' AND route=jsonb_build_array(step)
  AND step->>'bot'=b.id::text AND step->>'version'=b.config_version::text
  AND jsonb_typeof(step->'assignment')='string' AND length(btrim(step->>'assignment')) BETWEEN 1 AND 128
  AND jsonb_typeof(step->'available')='boolean' AND jsonb_typeof(step->'accept')='boolean'
  AND step-ARRAY['bot','version','assignment','accept','available']='{}';
 IF options IS NOT NULL THEN material:=material||jsonb_build_object('delegate_options',options); END IF;
 RETURN material;
END $$;
REVOKE EXECUTE ON FUNCTION app.turn_material(uuid,jsonb),app.turn_material_v61(uuid,jsonb)
 FROM PUBLIC,hisuda_runtime,hisuda_api;
-- +goose StatementEnd

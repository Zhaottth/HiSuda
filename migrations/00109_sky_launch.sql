-- +goose Up
-- +goose StatementBegin
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.schema_ready() RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,pg_temp AS $$
 SELECT (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS NOT DISTINCT FROM ARRAY(SELECT generate_series(0,109)::bigint)
$$;
SET LOCAL ROLE hisuda_owner;
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;

-- 自动任务绑定本次授权的指令摘要。仅一轮，发出后不得改指令、改为试验或重复送帧。
DO $patch$
DECLARE src text:=pg_get_functiondef('app.sky(bytea,text,text,jsonb,boolean)'::regprocedure);
BEGIN
 src:=replace(src,$q$IF s.scope='control' AND NOT$q$,$q$
 IF op='start' AND p ? 'goal_hash' AND (s.scope<>'control' OR (p->>'goal_hash') !~ '^[0-9a-f]{64}$') THEN
  RAISE insufficient_privilege;
 END IF;
 IF op<>'start' AND (s.consent ? 'goal_hash' OR p ? 'goal_hash') AND (
   s.scope<>'control' OR NOT s.consent ? 'goal_hash' OR s.consent->>'goal_hash' IS DISTINCT FROM p->>'goal_hash'
   OR op NOT IN ('observe','dispatch','check') OR op IN ('observe','dispatch') AND s.attempts>0)
 THEN RAISE insufficient_privilege; END IF;
 IF s.scope='control' AND NOT$q$);
 IF position('goal_hash' in src)=0 THEN RAISE check_violation; END IF;
 EXECUTE src;
END $patch$;

-- 沿用 check 的用户、设备代次、权益与任务检查。原模型回执结算后只签发一次短操作。
CREATE FUNCTION app.sky_launch(tok bytea,p jsonb,enabled boolean) RETURNS jsonb
 LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE g jsonb; s app.sky_sessions; ts timestamptz:=clock_timestamp();
BEGIN
 g:=app.sky(tok,'check','',p,enabled);
 SELECT * INTO STRICT s FROM app.sky_sessions WHERE id=(p->>'id')::uuid AND state='active' AND scope='control'
  AND model_effect=(p->>'model_effect')::uuid AND epoch=(p->>'epoch')::bigint
  AND attempts=1 AND last_frame=p->>'frame' AND consent ? 'goal_hash' AND consent->>'goal_hash'=p->>'goal_hash'
  AND expires>clock_timestamp()+interval '600 milliseconds' FOR UPDATE;
 IF p->>'application' IS NULL OR p->>'application' NOT IN ('browser','terminal','files') OR NOT EXISTS(
  SELECT FROM run.effects e JOIN app.reservations h ON h.effect_id=e.id
   WHERE e.id=s.model_effect AND e.state='succeeded' AND e.task_id=s.task AND e.receipt->>'source'=s.last_frame
   AND h.state='settled' AND h.limit_snapshot->>'purpose'='skydive'
 ) THEN RAISE insufficient_privilege; END IF;
 INSERT INTO app.sky_segments(session_id,k,epoch,kind,seq,expires) VALUES
 (s.id,'launch.'||s.model_effect,s.epoch,p->>'application',1,ts+interval '600 milliseconds');
 RETURN g;
END $$;
REVOKE ALL ON FUNCTION app.sky_launch(bytea,jsonb,boolean) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.sky_launch(bytea,jsonb,boolean) TO hisuda_api;
-- +goose StatementEnd

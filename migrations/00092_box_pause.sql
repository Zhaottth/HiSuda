-- +goose Up
-- +goose StatementBegin
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.schema_ready() RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,pg_temp AS $$
 SELECT (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS NOT DISTINCT FROM ARRAY(SELECT generate_series(0,92)::bigint)
$$;
SET LOCAL ROLE hisuda_owner;
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;


-- 个人电脑复用账户锁和原 Effect。暂停后允许查询、恢复或销毁，拒绝旁路开机。
ALTER FUNCTION app.box_authority(bytea,uuid,jsonb) RENAME TO box_work_authority;
CREATE FUNCTION app.box_authority(tok bytea,bot uuid,req jsonb) RETURNS app.grants LANGUAGE plpgsql
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE a text:=req->>'action'; g app.grants;
BEGIN
 IF a NOT IN ('pause','resume','snapshot','clone','fork','restore','restart','reset','hold') THEN
  RETURN app.box_work_authority(tok,bot,req);
 END IF;
 g:=app.box_work_authority(tok,bot,req||'{"action":"connect"}');
 IF NOT 'box.lifecycle'=ANY(g.actions) THEN RAISE insufficient_privilege; END IF;
 IF a NOT IN ('reset','pause') THEN PERFORM app.box_work_authority(tok,bot,req||'{"action":"shell"}'); END IF;
 RETURN g;
END $$;
REVOKE ALL ON FUNCTION app.box_authority(bytea,uuid,jsonb) FROM PUBLIC;

DO $patch$
DECLARE src text;
BEGIN
 src:=pg_get_functiondef('app.box_submit(bytea,uuid,text,jsonb,integer)'::regprocedure);
 src:=replace(src,$q$b.observed_state NOT IN ('running','destroyed')$q$,
 $q$(b.observed_state NOT IN ('running','destroyed') AND NOT (b.observed_state='paused' AND req->>'action' IN ('resume','destroy')))$q$);
 EXECUTE replace(src,$q$b.observed_state IS DISTINCT FROM 'running'$q$,
 $q$(b.observed_state IS DISTINCT FROM CASE WHEN req->>'action'='resume' THEN 'paused' ELSE 'running' END
  AND NOT (req->>'action'='destroy' AND b.observed_state='paused'))$q$);
 src:=pg_get_functiondef('app.start_box(uuid,uuid,bigint,boolean)'::regprocedure);
 src:=replace(src,$q$b.observed_state='running' AND b.provider_id$q$,
 $q$((b.observed_state='running' AND a<>'resume') OR (b.observed_state='paused' AND a IN ('resume','destroy'))) AND b.provider_id$q$);
 EXECUTE replace(src,$q$a IN ('destroy','poll','kill')$q$,$q$a IN ('destroy','poll','kill','pause','resume')$q$);
 src:=pg_get_functiondef('app.finish_box(uuid,uuid,bigint,uuid,bigint,text,text,jsonb)'::regprocedure);
 EXECUTE replace(src,'UPDATE app.boxes SET observed_state=state_next', $q$
 IF a IN ('pause','resume') THEN
  state_next:=CASE WHEN outcome='unknown' THEN 'unknown' WHEN outcome='failed' THEN b.observed_state
    WHEN a='pause' THEN 'paused' ELSE 'running' END;
 END IF;
 UPDATE app.boxes SET observed_state=state_next,
  lease_until=CASE WHEN a='resume' AND outcome='succeeded' THEN clock_timestamp()+interval '15 minutes' ELSE lease_until END,
  traffic_credential_id=CASE WHEN a IN ('pause','resume') THEN NULL ELSE traffic_credential_id END$q$);
END $patch$;
-- +goose StatementEnd

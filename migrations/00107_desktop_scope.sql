-- +goose Up
-- +goose StatementBegin
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.schema_ready() RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,pg_temp AS $$
 SELECT (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS NOT DISTINCT FROM ARRAY(SELECT generate_series(0,107)::bigint)
$$;
SET LOCAL ROLE hisuda_owner;
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;

-- 电脑权益与高级模型预算分别校验，查询/停用不依赖新派发额度。
CREATE FUNCTION app.require_computer(g app.grants) RETURNS void LANGUAGE plpgsql SET search_path=pg_catalog,app,pg_temp AS $$
DECLARE plan app.entitlements:=app.current_plan(g.tenant_id,g.principal_id,clock_timestamp());
BEGIN
 IF plan.id IS NOT NULL AND plan.benefits_snapshot->'computer' IS DISTINCT FROM 'true'::jsonb THEN RAISE insufficient_privilege; END IF;
END $$;
REVOKE ALL ON FUNCTION app.require_computer(app.grants) FROM PUBLIC;

DO $patch$
DECLARE src text;
BEGIN
 src:=pg_get_functiondef('app.box_authority(bytea,uuid,jsonb)'::regprocedure);
 EXECUTE replace(src,'IF a=''desktop'' THEN','IF a=''desktop'' THEN PERFORM app.require_computer(g);');
 src:=pg_get_functiondef('app.desktop_access(bytea,uuid,bigint,text,bigint)'::regprocedure);
 EXECUTE replace(src,'IF op NOT IN (''stop'',''fenced'') THEN','IF op NOT IN (''stop'',''fenced'') THEN PERFORM app.require_computer(g);');
 src:=pg_get_functiondef('app.sky(bytea,text,text,jsonb,boolean)'::regprocedure);
 src:=replace(src,'IF NOT enabled OR current_database()', $q$PERFORM app.require_computer(g);
 IF NOT enabled OR (card->>'max_tokens')::int<3072 OR current_database()$q$);
 src:=replace(src,$q$IF op='trial' THEN$q$,$q$IF op='observe' AND EXISTS(
  SELECT FROM app.reservations WHERE effect_id=s.model_effect AND state='settled') AND
  (card->>'max_tokens')::bigint+(
    SELECT coalesce(sum(CASE WHEN h.state='settled' THEN coalesce((v.measurement->>'Input')::bigint+
    (v.measurement->>'Output')::bigint,h.reserved_tokens) ELSE h.reserved_tokens END),0)
    FROM app.reservations h LEFT JOIN app.usage u ON u.effect_id=h.effect_id
    LEFT JOIN app.usage_revisions v ON v.usage_id=u.id AND v.revision=u.current_revision
    WHERE h.root_id=t.root_id AND h.state<>'released')>(SELECT token_limit FROM run.root_scopes WHERE id=t.root_id)
 THEN RAISE SQLSTATE 'HS005'; END IF;
 IF op='trial' THEN$q$);
 src:=replace(src,$q$IF op='start' THEN dev:=$q$,$q$IF op IN ('start','dispatch') AND (k IS NULL OR k !~ '^[0-9A-Za-z._-]{1,120}$') THEN RAISE check_violation; END IF;
 IF op='start' THEN dev:=$q$);
 EXECUTE src;
 src:=pg_get_functiondef('app.demo(bytea,uuid,bigint,text,uuid,jsonb)'::regprocedure);
 EXECUTE replace(src,$q$'video',rec.video$q$,$q$'video',rec.video,'frame_digest',rec.manifest->>'keyframe'$q$);
END $patch$;

CREATE FUNCTION app.demo_revoked() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,pg_temp AS $$
BEGIN
 IF NEW.revoked_at IS NOT NULL OR NOT NEW.actions @> ARRAY['desktop.learn','files.read','skills.manage'] THEN
  UPDATE app.documents SET state='deleted',data_epoch=data_epoch+1 WHERE state<>'deleted' AND id IN (
   SELECT m.skill FROM app.demonstrations m JOIN app.devices d ON d.id=m.device WHERE d.tenant_id=NEW.tenant_id
   AND d.owner_user_id=NEW.principal_id AND d.desktop_bot::text=OLD.constraints->>'bot');
  UPDATE app.demonstrations m SET state='discarded' FROM app.devices d WHERE d.id=m.device AND d.tenant_id=NEW.tenant_id
   AND d.owner_user_id=NEW.principal_id AND d.desktop_bot::text=OLD.constraints->>'bot' AND m.state IN ('draft','learning','saved');
 END IF;
 RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION app.demo_revoked() FROM PUBLIC;
CREATE TRIGGER demo_revoked AFTER UPDATE OF revoked_at,actions ON app.grants FOR EACH ROW
 WHEN(OLD.revoked_at IS DISTINCT FROM NEW.revoked_at OR OLD.actions IS DISTINCT FROM NEW.actions) EXECUTE FUNCTION app.demo_revoked();
-- +goose StatementEnd

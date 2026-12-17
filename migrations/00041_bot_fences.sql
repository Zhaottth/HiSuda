-- +goose Up
-- +goose StatementBegin
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.schema_ready() RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,pg_temp AS $$
 SELECT (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS NOT DISTINCT FROM ARRAY(SELECT generate_series(0,41)::bigint)
$$;
SET LOCAL ROLE hisuda_owner;


-- 改名、头像与角色沿用原写入者。同一事务更新 Main 版本，不替换身份或改历史。
CREATE FUNCTION app.bot_config_changed() RETURNS trigger LANGUAGE plpgsql
 SET search_path=pg_catalog,app,run,pg_temp AS $$
BEGIN
 IF OLD.main_session_id IS NOT NULL AND
    (NEW.name,NEW.persona,NEW.avatar,NEW.avatar_jpeg) IS DISTINCT FROM (OLD.name,OLD.persona,OLD.avatar,OLD.avatar_jpeg) THEN
  NEW.config_version:=OLD.config_version+1;
  UPDATE run.sessions SET config_version=NEW.config_version WHERE id=OLD.main_session_id AND bot_id=OLD.id AND kind='main';
  IF NOT FOUND THEN RAISE check_violation; END IF;
 END IF;
 RETURN NEW;
END $$;
REVOKE EXECUTE ON FUNCTION app.bot_config_changed() FROM PUBLIC;
CREATE TRIGGER bot_config_change BEFORE UPDATE OF name,persona,avatar,avatar_jpeg ON app.bots
 FOR EACH ROW EXECUTE FUNCTION app.bot_config_changed();

-- 选择主位和重读时都核双方的加入水位。
CREATE OR REPLACE FUNCTION app.preferences(token bytea,k text,expected bigint,target uuid,reduced boolean,predict boolean,feedback boolean,clear_primary boolean,mobile text,mood boolean) RETURNS jsonb
 LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,pg_temp AS $$
DECLARE g app.grants; m app.tenant_members; prior app.request_receipts; result jsonb;
 d bytea:=sha256(convert_to((jsonb_build_array(expected,target,reduced,predict,feedback)||
 CASE WHEN clear_primary OR mobile IS NOT NULL OR mood IS NOT NULL THEN jsonb_build_array(clear_primary,mobile,mood) ELSE '[]'::jsonb END)::text,'UTF8'));
BEGIN
 -- Serialize a member's edits across logins before authorize takes its shared row lock.
 IF k IS NOT NULL THEN
  PERFORM pg_advisory_xact_lock(hashtextextended(a.tenant_id::text||a.user_id::text,108))
   FROM app.auth_sessions a WHERE a.token_hash=token;
 END IF;
 g:=app.authorize(token,'bot.read',target);
 IF target IS NOT NULL AND NOT EXISTS(
  SELECT FROM app.bots b JOIN app.room_members h ON h.room_id=b.default_dm_id AND h.user_id=g.principal_id
  JOIN app.room_members z ON z.room_id=h.room_id AND z.bot_id=b.id AND z.state='active'
  JOIN app.rooms r ON r.id=h.room_id AND r.dm_bot_id=b.id
  WHERE z.joined_seq<=r.next_message_seq AND h.joined_seq<=r.next_message_seq AND b.id=target AND h.state='active' AND NOT h.hidden) THEN RAISE no_data_found; END IF;
 SELECT * INTO STRICT m FROM app.tenant_members WHERE tenant_id=g.tenant_id AND user_id=g.principal_id;
 IF k IS NOT NULL THEN
  IF clear_primary IS NULL OR num_nonnulls(target,reduced,predict,feedback,mobile,mood)+clear_primary::int<>1 OR expected IS NULL THEN RAISE check_violation; END IF;
  SELECT * INTO prior FROM app.request_receipts WHERE actor_id=m.user_id AND operation='chat.preferences' AND idempotency_key=k;
  IF FOUND THEN
   IF prior.request_hash<>d THEN RAISE SQLSTATE 'HS001'; END IF;
   RETURN prior.response;
  END IF;
  IF (predict OR feedback) AND NOT app.composer_allowed(g) THEN RAISE insufficient_privilege; END IF;
  UPDATE app.tenant_members SET
   composer_prediction_enabled=coalesce(predict,composer_prediction_enabled),
   composer_feedback_enabled=coalesce(feedback,composer_feedback_enabled),
   composer_since=CASE WHEN predict IS TRUE AND NOT composer_prediction_enabled THEN clock_timestamp() ELSE composer_since END,
   composer_epoch=composer_epoch+CASE WHEN predict IS NOT NULL OR feedback IS NOT NULL THEN 1 ELSE 0 END, primary_bot_id=CASE WHEN clear_primary THEN NULL ELSE coalesce(target,primary_bot_id) END,
   primary_initialized=primary_initialized OR clear_primary OR target IS NOT NULL,
   mobile_start=coalesce(mobile,mobile_start),show_mood=coalesce(mood,show_mood),reduce_motion=coalesce(reduced,reduce_motion),
   revision=revision+1,updated_at=clock_timestamp()
   WHERE user_id=m.user_id AND tenant_id=m.tenant_id AND revision=expected RETURNING * INTO m;
  IF NOT FOUND THEN RAISE SQLSTATE 'HS001'; END IF;
  IF predict IS NOT NULL OR feedback IS NOT NULL THEN
   UPDATE app.composer_predictions SET state='cancelled',suggestion=NULL,reason='preference_changed'
    WHERE tenant_id=m.tenant_id AND user_id=m.user_id AND state IN ('pending','ready');
  END IF;
 END IF;
 IF m.primary_bot_id IS NOT NULL AND NOT EXISTS(SELECT FROM app.bots b JOIN app.rooms r ON b.default_dm_id=r.id
  JOIN app.room_members h ON h.room_id=r.id AND h.user_id=m.user_id AND h.state='active'
  JOIN app.room_members z ON z.room_id=r.id AND z.bot_id=b.id AND z.state='active'
  WHERE z.joined_seq<=r.next_message_seq AND h.joined_seq<=r.next_message_seq AND r.kind='dm' AND r.dm_bot_id=b.id AND NOT h.hidden AND b.id=m.primary_bot_id AND b.owner_user_id=m.user_id AND b.state='active' AND r.state='active')
 THEN m.primary_bot_id:=NULL; END IF;
 result:=jsonb_build_object('version',m.revision,'mobile_start',m.mobile_start,'show_mood',m.show_mood,'primary_bot_id',m.primary_bot_id,'reduce_motion',m.reduce_motion,
 'composer_prediction_enabled',m.composer_prediction_enabled,'composer_feedback_enabled',m.composer_feedback_enabled,
 'composer_available',app.composer_allowed(g),'composer_epoch',m.composer_epoch);
 IF k IS NOT NULL THEN
 INSERT INTO app.request_receipts(tenant_id,actor_realm,actor_kind,actor_id,operation,idempotency_key,request_hash,
 http_status,expires_at,response) VALUES(m.tenant_id,'customer','user',m.user_id,'chat.preferences',k,d,200,now()+interval '1 day',result);
 END IF;
 RETURN result;
END $$;
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;
-- +goose StatementEnd

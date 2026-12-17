-- +goose Up
-- +goose StatementBegin
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.schema_ready() RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,pg_temp AS $$
 SELECT (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS NOT DISTINCT FROM ARRAY(SELECT generate_series(0,60)::bigint)
$$;
SET LOCAL ROLE hisuda_owner;

-- 一条波次只留一条付款人通知。独立于消息、共享流和模型上下文。
CREATE TABLE app.group_quota_notices(
 tenant_id uuid NOT NULL, payer uuid NOT NULL, room_id uuid NOT NULL, source_id uuid NOT NULL,
 wave_epoch bigint NOT NULL CHECK(wave_epoch>0), grant_id uuid NOT NULL, grant_revision bigint NOT NULL,
 created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 PRIMARY KEY(tenant_id,room_id,wave_epoch), UNIQUE(tenant_id,source_id)
);
CREATE INDEX group_quota_inbox ON app.group_quota_notices(tenant_id,payer,created_at DESC);
REVOKE ALL ON app.group_quota_notices FROM PUBLIC,hisuda_api,hisuda_runtime,hisuda_execution;
CREATE FUNCTION app.record_group_quota() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
BEGIN
 INSERT INTO app.group_quota_notices(tenant_id,payer,room_id,source_id,wave_epoch,grant_id,grant_revision)
 SELECT NEW.tenant_id,NEW.owner_user_id,NEW.id,m.id,NEW.wave_epoch,g.id,g.revision
 FROM app.messages m JOIN app.grants g ON g.tenant_id=m.tenant_id AND g.principal_id=m.sender_id
 JOIN run.root_scopes s ON s.tenant_id=g.tenant_id AND s.id=(NEW.wave#>>'{current,root}')::uuid
 WHERE m.room_id=NEW.id AND m.tenant_id=NEW.tenant_id AND m.sender_kind='user' AND m.sender_id=NEW.owner_user_id
 AND m.wave_epoch=NEW.wave_epoch AND m.id=(NEW.wave#>>'{current,source}')::uuid AND m.state='published'
 AND g.id=(NEW.wave#>>'{current,grant}')::uuid AND g.revision=(NEW.wave#>>'{current,grant_revision}')::bigint
 AND g.revoked_at IS NULL AND g.expires_at>clock_timestamp() AND 'group.chat'=ANY(g.actions)
 AND s.authority_snapshot->>'owner'=NEW.owner_user_id::text AND s.authority_snapshot->>'source'=m.id::text
 AND app.personal_room(NEW,NEW.owner_user_id)
 ON CONFLICT DO NOTHING;
 RETURN NEW;
END $$;
CREATE TRIGGER group_quota_closed AFTER UPDATE OF wave ON app.rooms FOR EACH ROW
 WHEN (NEW.kind='group' AND OLD.wave_epoch=NEW.wave_epoch AND OLD.wave#>>'{current,state}'='open'
 AND NEW.wave#>>'{current,state}'='closed' AND NEW.wave#>>'{current,reason}'='quota')
 EXECUTE FUNCTION app.record_group_quota();

-- 只读个人群和本人通知。所有成员仍须在当前授权，刷新不再触发结算或发言。
CREATE FUNCTION app.personal_groups(token bytea) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,pg_temp AS $$
DECLARE g app.grants:=app.authorize(token,'group.chat',NULL); result jsonb;
BEGIN
 IF NOT g.actions @> ARRAY['bot.read','message.send','dm.infer'] THEN RAISE insufficient_privilege; END IF;
 WITH allowed AS MATERIALIZED (
  SELECT r.id,r.title,r.wave_epoch,r.wave#>>'{current,state}'='open' AS speaking,
   ARRAY(SELECT h.bot_id FROM app.room_members h WHERE h.room_id=r.id AND h.bot_id IS NOT NULL ORDER BY h.bot_id) AS members
  FROM app.rooms r WHERE r.tenant_id=g.tenant_id AND r.owner_user_id=g.principal_id AND r.kind='group'
   AND app.personal_room(r,g.principal_id)
   AND NOT EXISTS(SELECT FROM app.room_members h LEFT JOIN app.bots b ON b.id=h.bot_id
    WHERE h.room_id=r.id AND h.bot_id IS NOT NULL AND (b.state IS DISTINCT FROM 'active'
     OR NOT coalesce(g.constraints->'group_bots' ? h.bot_id::text,false)))
 ), notes AS (
  SELECT n.* FROM app.group_quota_notices n JOIN allowed a ON a.id=n.room_id
  JOIN app.messages m ON m.id=n.source_id AND m.room_id=n.room_id AND m.state='published'
  WHERE n.tenant_id=g.tenant_id AND n.payer=g.principal_id AND n.grant_id=g.id AND n.grant_revision=g.revision
  ORDER BY n.created_at DESC,n.source_id LIMIT 32
 )
 SELECT jsonb_build_object('groups',coalesce((SELECT jsonb_agg(jsonb_build_object('room_id',id,'title',title,
  'bots',members,'speaking',coalesce(speaking,false),'wave_epoch',wave_epoch) ORDER BY id) FROM allowed),'[]'),
  'notices',coalesce((SELECT jsonb_agg(jsonb_build_object('room_id',room_id,'source_id',source_id,
   'wave_epoch',wave_epoch,'code','group_quota') ORDER BY created_at DESC,source_id) FROM notes),'[]')) INTO result;
 RETURN result;
END $$;
REVOKE EXECUTE ON FUNCTION app.record_group_quota(),app.personal_groups(bytea) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.personal_groups(bytea) TO hisuda_api;

-- 只在尚未创建 Run 的安全边界让出。同一事件保留根、期限、发言计数和原有预算。
CREATE FUNCTION app.yield_group_input(ev uuid,worker uuid,gen bigint) RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE e run.events; auth jsonb; r app.rooms;
BEGIN
 SELECT q.* INTO e FROM run.events q WHERE q.id=ev AND q.source='dm' AND q.kind='input'
  AND q.consumer='runtime' AND q.state='claimed' AND q.claim_owner=worker AND q.claim_generation=gen
  AND q.claim_until>clock_timestamp() AND position('/' IN q.dedupe_key)>0 FOR UPDATE;
 IF NOT FOUND THEN RETURN false; END IF;
 SELECT authority_snapshot INTO auth FROM run.root_scopes WHERE id=e.root_id AND tenant_id=e.tenant_id
  AND state='active' AND deadline>clock_timestamp() AND authority_snapshot @> '{"personal_group":true}';
 IF NOT FOUND THEN RETURN false; END IF;
 SELECT * INTO r FROM app.rooms WHERE tenant_id=e.tenant_id AND id=(auth->>'room')::uuid AND kind='group'
  AND wave_epoch=(auth->>'epoch')::bigint AND wave#>>'{current,state}'='open'
  AND wave#>>'{current,event}'=ev::text AND wave#>>'{current,root}'=e.root_id::text FOR UPDATE;
 IF NOT FOUND THEN RETURN false; END IF;
 -- 前台来信必须确属该 Bot 的本人私聊。重驱不适用于任何已落地意图或未知效果。
 IF NOT EXISTS(SELECT FROM run.events q JOIN app.dm_inputs i ON i.event_id=q.id AND i.origin=q.root_id
    JOIN app.rooms d ON d.id=i.room_id AND d.kind='dm' AND d.state='active'
    WHERE q.tenant_id=e.tenant_id AND q.bot_id=e.bot_id AND q.source='dm' AND q.kind='input'
     AND q.state='ready' AND q.available_at<=clock_timestamp() AND q.consumer='runtime'
     AND d.tenant_id=e.tenant_id AND d.dm_bot_id=e.bot_id AND d.owner_user_id=r.owner_user_id)
 THEN RETURN false; END IF;
 IF EXISTS(SELECT FROM run.runs WHERE root_id=e.root_id)
   OR EXISTS(SELECT FROM run.effects WHERE root_id=e.root_id)
   OR EXISTS(SELECT FROM run.tasks WHERE root_id=e.root_id) THEN RETURN false; END IF;
 UPDATE run.events SET state=CASE WHEN attempts<3 THEN 'ready' ELSE 'dead' END,
  available_at=clock_timestamp()+interval '250 milliseconds',claim_owner=NULL,claim_until=NULL,
  last_error=CASE WHEN attempts<3 THEN 'group_yield_dm' ELSE 'group_attempt_limit' END,revision=revision+1
  WHERE id=ev AND claim_until>clock_timestamp();
 RETURN FOUND;
END $$;
REVOKE EXECUTE ON FUNCTION app.yield_group_input(uuid,uuid,bigint) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.yield_group_input(uuid,uuid,bigint) TO hisuda_execution;

SET LOCAL ROLE hisuda_execution;
ALTER FUNCTION run.admit_dm(uuid,uuid,bigint,text) RENAME TO admit_dm_v59;
REVOKE EXECUTE ON FUNCTION run.admit_dm_v59(uuid,uuid,bigint,text) FROM PUBLIC,hisuda_runtime,hisuda_api;
CREATE FUNCTION run.admit_dm(ev uuid,worker uuid,gen bigint,account text)
 RETURNS TABLE(rid uuid,root uuid,run_gen bigint,head bigint,sid uuid,manifest jsonb)
 LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
BEGIN
 IF app.yield_group_input(ev,worker,gen) THEN RETURN; END IF;
 RETURN QUERY SELECT * FROM run.admit_dm_v59(ev,worker,gen,account);
END $$;
REVOKE EXECUTE ON FUNCTION run.admit_dm(uuid,uuid,bigint,text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION run.admit_dm(uuid,uuid,bigint,text) TO hisuda_runtime;
SET LOCAL ROLE hisuda_owner;
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;
-- +goose StatementEnd

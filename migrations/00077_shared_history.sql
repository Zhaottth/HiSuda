-- +goose Up
-- +goose StatementBegin
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.schema_ready() RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,pg_temp AS $$
 SELECT (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS NOT DISTINCT FROM ARRAY(SELECT generate_series(0,77)::bigint)
$$;
SET LOCAL ROLE hisuda_owner;
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;


-- 个人群切换前单独留存原主人的读取起点。无法证明来源的旧映射不猜测回填。
ALTER TABLE app.rooms ADD private_from_seq bigint,
 ADD CHECK(private_from_seq IS NULL OR (kind='shared' AND private_from_seq BETWEEN 1 AND shared_from_seq));
CREATE FUNCTION app.keep_personal_range() RETURNS trigger LANGUAGE plpgsql SET search_path=pg_catalog,app,pg_temp AS $$
BEGIN
 IF OLD.kind='group' AND NEW.kind='shared' THEN
  SELECT m.joined_seq INTO STRICT NEW.private_from_seq FROM app.room_members m WHERE m.room_id=OLD.id
   AND m.tenant_id=OLD.tenant_id AND m.principal_tenant_id=OLD.tenant_id AND m.user_id=OLD.owner_user_id
   AND m.role='owner' AND m.state='active' FOR SHARE;
 ELSIF NEW.private_from_seq IS DISTINCT FROM OLD.private_from_seq THEN RAISE check_violation;
 END IF;
 RETURN NEW;
END $$;
CREATE TRIGGER keep_personal_range BEFORE UPDATE OF kind,private_from_seq ON app.rooms
 FOR EACH ROW EXECUTE FUNCTION app.keep_personal_range();

-- 与共享房间历史分开。只返用户可见的原文和序号，不含任务、可执行字段或附件能力。
CREATE FUNCTION app.personal_archive(token bytea,rid uuid,after_seq bigint) RETURNS jsonb
 LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,pg_temp AS $$
DECLARE g app.grants:=app.authorize(token,'bot.read',NULL); r app.rooms;
BEGIN
 SELECT a.* INTO r FROM app.rooms a JOIN app.room_members m ON m.room_id=a.id AND m.user_id=g.principal_id
  WHERE a.id=rid AND a.tenant_id=g.tenant_id AND a.owner_user_id=g.principal_id AND a.kind='shared'
   AND a.private_from_seq IS NOT NULL AND a.state='active' AND m.role='owner' AND m.state='active'
   AND m.principal_tenant_id=g.tenant_id FOR SHARE OF a,m;
 IF NOT FOUND THEN RAISE insufficient_privilege; END IF;
 RETURN jsonb_build_object('version',1,'room',r.id,'posts',(SELECT coalesce(jsonb_agg(jsonb_build_object(
  'body',p.body,'seq',p.seq,'kind',p.sender_kind) ORDER BY p.seq),'[]'::jsonb) FROM
  (SELECT seq,body,sender_kind FROM app.messages WHERE tenant_id=r.tenant_id AND room_id=rid AND seq>after_seq
   AND seq>=r.private_from_seq AND seq<r.shared_from_seq AND state IN ('published','interrupted') ORDER BY seq LIMIT 100) p));
END $$;
REVOKE EXECUTE ON FUNCTION app.keep_personal_range(),app.personal_archive(bytea,uuid,bigint) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.personal_archive(bytea,uuid,bigint) TO hisuda_api;

-- +goose StatementEnd

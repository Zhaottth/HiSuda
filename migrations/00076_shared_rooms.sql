-- +goose Up
-- +goose StatementBegin
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.schema_ready() RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,pg_temp AS $$
 SELECT (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS NOT DISTINCT FROM ARRAY(SELECT generate_series(0,76)::bigint)
$$;
SET LOCAL ROLE hisuda_owner;
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;


-- 共享水位单向切换。旧群保留原消息、原序号及私人会话，禁止复制授权。
ALTER TABLE app.rooms DROP CONSTRAINT rooms_check, ADD shared_from_seq bigint,
 ADD CHECK ((kind='dm' AND dm_bot_id IS NOT NULL) OR (kind IN ('group','shared') AND dm_bot_id IS NULL)),
 ADD CHECK ((kind='shared')=(shared_from_seq IS NOT NULL) AND shared_from_seq BETWEEN 1 AND next_message_seq OR
  (kind IN ('dm','group') AND shared_from_seq IS NULL));
CREATE FUNCTION app.protect_shared() RETURNS trigger LANGUAGE plpgsql SET search_path=pg_catalog,app,pg_temp AS $$
BEGIN
 IF OLD.kind='shared' AND (NEW.shared_from_seq,NEW.kind,NEW.owner_user_id,NEW.tenant_id) IS DISTINCT FROM
  (OLD.shared_from_seq,OLD.kind,OLD.owner_user_id,OLD.tenant_id) OR NEW.kind='shared' AND OLD.kind<>'shared'
  AND (OLD.kind<>'group' OR NEW.shared_from_seq<>OLD.next_message_seq) THEN RAISE check_violation; END IF;
 RETURN NEW;
END $$;
CREATE TRIGGER protect_shared BEFORE UPDATE ON app.rooms FOR EACH ROW EXECUTE FUNCTION app.protect_shared();

DROP INDEX app.single_owner;
CREATE UNIQUE INDEX single_owner ON app.room_members(room_id) WHERE role='owner';
ALTER TABLE app.room_members DROP CONSTRAINT room_members_check,DROP CONSTRAINT room_members_check1,
 DROP CONSTRAINT room_members_role_check,DROP CONSTRAINT room_members_state_check,
 ADD CHECK(state IN ('active','left') AND joined_seq>0),
 ADD CHECK(num_nonnulls(user_id,bot_id)=1 AND ((bot_id IS NOT NULL AND role='bot') OR
  (user_id IS NOT NULL AND role IN ('owner','reader','writer'))));
CREATE OR REPLACE FUNCTION app.personal_member() RETURNS trigger LANGUAGE plpgsql
 SET search_path=pg_catalog,app,pg_temp AS $$
DECLARE r app.rooms;
BEGIN
 SELECT * INTO STRICT r FROM app.rooms WHERE id=NEW.room_id AND tenant_id=NEW.tenant_id FOR UPDATE;
 IF r.kind='shared' THEN
  IF (NEW.role='owner') IS DISTINCT FROM coalesce(NEW.user_id=r.owner_user_id,false)
   OR NEW.joined_seq<r.shared_from_seq OR NEW.joined_seq>r.next_message_seq
   OR (TG_OP='UPDATE' AND NEW.joined_seq<OLD.joined_seq)
   OR (NEW.role='owner' AND (NEW.principal_tenant_id<>r.tenant_id OR NEW.state<>'active')) THEN RAISE insufficient_privilege; END IF;
  RETURN NEW;
 END IF;
 IF NEW.principal_tenant_id<>r.tenant_id OR NEW.state<>'active' THEN RAISE insufficient_privilege; END IF;
 IF NEW.user_id IS NOT NULL THEN
  IF NEW.user_id<>r.owner_user_id OR NEW.role<>'owner' THEN RAISE insufficient_privilege; END IF;
 ELSIF r.kind='dm' THEN
  IF r.dm_bot_id<>NEW.bot_id THEN RAISE insufficient_privilege; END IF;
 ELSIF NOT EXISTS(SELECT FROM app.bots WHERE tenant_id=r.tenant_id AND id=NEW.bot_id AND owner_user_id=r.owner_user_id AND state='active')
  OR (SELECT count(*) FROM app.room_members WHERE room_id=r.id AND bot_id IS NOT NULL AND id<>NEW.id)>=6 THEN
  RAISE insufficient_privilege;
 END IF;
 RETURN NEW;
END $$;
CREATE OR REPLACE TRIGGER personal_member BEFORE INSERT OR UPDATE OF user_id,bot_id,room_id,tenant_id,principal_tenant_id,role,state,joined_seq
 ON app.room_members FOR EACH ROW EXECUTE FUNCTION app.personal_member();

CREATE TABLE app.shared_invites(
 id uuid PRIMARY KEY DEFAULT uuidv7(),tenant_id uuid NOT NULL,room_id uuid NOT NULL,target uuid NOT NULL REFERENCES app.users(id),
 role text NOT NULL CHECK(role IN ('reader','writer')),expires_at timestamptz NOT NULL DEFAULT clock_timestamp()+interval '10 minutes',
 consumed_at timestamptz, FOREIGN KEY(tenant_id,room_id) REFERENCES app.rooms(tenant_id,id)
);
CREATE TABLE app.room_permissions(
 id uuid PRIMARY KEY DEFAULT uuidv7(),tenant_id uuid NOT NULL,room_id uuid NOT NULL,
 bot_tenant_id uuid NOT NULL,bot_id uuid NOT NULL,owner_id uuid NOT NULL,payer uuid NOT NULL,
 budget int NOT NULL CHECK(budget BETWEEN 1152 AND 100000),held int NOT NULL DEFAULT 0,used int NOT NULL DEFAULT 0,
 accepted_at timestamptz,revoked_at timestamptz,expires_at timestamptz NOT NULL DEFAULT clock_timestamp()+interval '10 minutes',
 payer_grant uuid NOT NULL REFERENCES app.grants(id),payer_revision bigint NOT NULL,owner_grant uuid REFERENCES app.grants(id),owner_revision bigint,
 CHECK(held>=0 AND used>=0 AND held+used<=budget),
 FOREIGN KEY(tenant_id,payer) REFERENCES app.tenant_members(tenant_id,user_id),
 FOREIGN KEY(bot_tenant_id,owner_id) REFERENCES app.tenant_members(tenant_id,user_id),
 FOREIGN KEY(bot_tenant_id,bot_id) REFERENCES app.bots(tenant_id,id),
 FOREIGN KEY(tenant_id,room_id) REFERENCES app.rooms(tenant_id,id),
 UNIQUE(tenant_id,room_id,bot_id,id)
);
CREATE UNIQUE INDEX one_room_permission ON app.room_permissions(room_id,bot_id) WHERE revoked_at IS NULL;
-- 只追加共享文本。旧私聊的快照、搜索、通知、任务或附件路径都不消费这里的内容。
CREATE TABLE app.shared_posts(
 id uuid PRIMARY KEY DEFAULT uuidv7(),tenant_id uuid NOT NULL,room_id uuid NOT NULL,seq bigint NOT NULL CHECK(seq>0),
 sender uuid NOT NULL,kind text NOT NULL CHECK(kind IN ('user','bot')),body text NOT NULL CHECK(octet_length(body) BETWEEN 1 AND 4096),
 reply_to uuid,UNIQUE(room_id,seq),UNIQUE(tenant_id,room_id,id),UNIQUE(reply_to),
 CHECK((reply_to IS NOT NULL)=(kind='bot')),
 FOREIGN KEY(tenant_id,room_id,reply_to) REFERENCES app.shared_posts(tenant_id,room_id,id),
 FOREIGN KEY(tenant_id,room_id) REFERENCES app.rooms(tenant_id,id)
);
CREATE TABLE app.shared_receipts(
 actor uuid NOT NULL REFERENCES app.users(id),entry_key text NOT NULL,request_hash bytea NOT NULL,result jsonb NOT NULL,
 PRIMARY KEY(actor,entry_key)
);
-- 会话继续沿用 00002 的 room 复合外键及唯一索引，只有已接受的房间授权可建。
CREATE FUNCTION app.restricted_scope() RETURNS trigger LANGUAGE plpgsql SET search_path=pg_catalog,app,run,pg_temp AS $$
BEGIN
 IF NOT EXISTS(SELECT FROM app.room_permissions p JOIN app.rooms r ON r.id=p.room_id AND r.tenant_id=p.tenant_id
  WHERE (p.tenant_id,p.room_id,p.bot_tenant_id,p.bot_id)=(NEW.tenant_id,NEW.room_id,NEW.bot_tenant_id,NEW.bot_id)
  AND r.kind='shared' AND p.accepted_at IS NOT NULL AND p.revoked_at IS NULL AND p.expires_at>clock_timestamp()
  AND NEW.scope_ref=jsonb_build_object('schema_version',1,'room',r.id,'bot',p.bot_id)) THEN RAISE insufficient_privilege; END IF;
 RETURN NEW;
END $$;
CREATE TRIGGER restricted_scope BEFORE INSERT ON run.sessions FOR EACH ROW WHEN(NEW.kind='restricted') EXECUTE FUNCTION app.restricted_scope();
ALTER TABLE run.sessions ADD UNIQUE(tenant_id,room_id,bot_id,id);
CREATE TABLE app.shared_turns(
 id uuid PRIMARY KEY DEFAULT uuidv7(),tenant_id uuid NOT NULL,room_id uuid NOT NULL,bot_id uuid NOT NULL,
 room_revision bigint NOT NULL,actor uuid NOT NULL REFERENCES app.users(id),grant_id uuid NOT NULL REFERENCES app.grants(id),grant_revision bigint NOT NULL,
 session_id uuid NOT NULL,permission_id uuid NOT NULL,source_id uuid NOT NULL UNIQUE,ticket bytea NOT NULL UNIQUE,
 deadline timestamptz NOT NULL DEFAULT clock_timestamp()+interval '4 seconds',lease_epoch bigint,
 state text NOT NULL DEFAULT 'prepared' CHECK(state IN ('prepared','dispatched','revoked','unknown','published')),tokens int,
 FOREIGN KEY(tenant_id,room_id,source_id) REFERENCES app.shared_posts(tenant_id,room_id,id),
 FOREIGN KEY(tenant_id,room_id,bot_id,permission_id) REFERENCES app.room_permissions(tenant_id,room_id,bot_id,id),
 FOREIGN KEY(tenant_id,room_id,bot_id,session_id) REFERENCES run.sessions(tenant_id,room_id,bot_id,id),
 UNIQUE(bot_id,id)
);
-- 同一 Bot 仍只有一行写租约。旧 Main 的到期抢占保持原语义。
ALTER TABLE run.bot_leases DROP CONSTRAINT bot_leases_check,ADD room_owner uuid,
 ADD FOREIGN KEY(bot_id,room_owner) REFERENCES app.shared_turns(bot_id,id),
 ADD CHECK(num_nonnulls(owner_run_id,room_owner)=CASE WHEN expires_at IS NULL THEN 0 ELSE 1 END);
CREATE FUNCTION app.release_old_room() RETURNS trigger LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
BEGIN
 IF OLD.room_owner IS NOT NULL AND NEW.owner_run_id IS NOT NULL THEN
  IF OLD.expires_at>clock_timestamp() THEN RAISE lock_not_available; END IF;
  NEW.room_owner:=NULL;
 END IF;
 RETURN NEW;
END $$;
CREATE TRIGGER release_old_room BEFORE UPDATE ON run.bot_leases FOR EACH ROW EXECUTE FUNCTION app.release_old_room();
DO $$
DECLARE n text;
BEGIN
 FOREACH n IN ARRAY ARRAY['shared_invites','room_permissions','shared_posts','shared_turns','shared_receipts'] LOOP
  EXECUTE format('ALTER TABLE app.%I ENABLE ROW LEVEL SECURITY',n);
  EXECUTE format('ALTER TABLE app.%I FORCE ROW LEVEL SECURITY',n);
  EXECUTE format('CREATE POLICY bootstrap ON app.%I TO hisuda_owner USING(true)',n);
 END LOOP;
END $$;

CREATE FUNCTION app.shared_access(token bytea,k text,q jsonb,proof bytea) RETURNS jsonb
 LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE op text:=q->>'action'; g app.grants; me uuid; r app.rooms; m app.room_members; b app.bots; p app.room_permissions;
 rid uuid:=nullif(q->>'room','')::uuid; who uuid:=(q->>'target')::uuid; bot uuid:=(q->>'bot')::uuid; inv app.shared_invites;
 prior app.shared_receipts; d bytea:=sha256(convert_to(q::text,'UTF8')); result jsonb:='{}'; src uuid; turn_id uuid; sid uuid;
BEGIN
 IF op='self' THEN
  g:=app.authorize(token,'bot.read',NULL);
  RETURN jsonb_build_object('actor',g.principal_id);
 END IF;
 g:=app.authorize(token,'room.participate',NULL);me:=g.principal_id;
 PERFORM pg_advisory_xact_lock(hashtextextended(me::text||k,76));
 SELECT * INTO prior FROM app.shared_receipts WHERE actor=me AND entry_key=k;
 IF FOUND AND prior.request_hash<>d THEN RAISE unique_violation; END IF;
 IF op='create' THEN
  IF prior.actor IS NOT NULL THEN RETURN prior.result; END IF;
  IF rid IS NOT NULL THEN RAISE check_violation; END IF;
  INSERT INTO app.rooms(tenant_id,owner_user_id,kind,title,state,creation_key,shared_from_seq)
   VALUES(g.tenant_id,me,'shared','共享房间','active','shared/'||k,1) RETURNING * INTO r;
  rid:=r.id;
  INSERT INTO app.room_members(tenant_id,room_id,principal_tenant_id,user_id,role,state)
   VALUES(g.tenant_id,rid,g.tenant_id,me,'owner','active');
 ELSE
  SELECT * INTO r FROM app.rooms WHERE id=rid AND state='active' AND (kind='shared' OR (op='share' AND kind='group')) FOR UPDATE;
  IF NOT FOUND THEN RAISE insufficient_privilege; END IF;
  SELECT * INTO m FROM app.room_members WHERE room_id=rid AND user_id=me AND principal_tenant_id=g.tenant_id AND state='active';
  IF NOT FOUND AND op<>'accept' THEN RAISE insufficient_privilege; END IF;
  IF prior.actor IS NOT NULL THEN
   IF op='turn' THEN
    RETURN jsonb_build_object('state',(SELECT state FROM app.shared_turns WHERE id=(prior.result->>'dispatch')::uuid));
   END IF;
   RETURN prior.result;
  END IF;
  IF op IN ('share','invite','allow','remove','cancel_invite') AND m.role IS DISTINCT FROM 'owner' THEN RAISE insufficient_privilege; END IF;
  IF op IN ('post','turn','connect') AND m.role NOT IN ('owner','writer') THEN RAISE insufficient_privilege; END IF;
  IF op='share' THEN
   IF r.kind<>'group' OR NOT app.personal_room(r,me) OR r.wave#>>'{current,state}'='open'
    OR EXISTS(SELECT FROM app.messages WHERE room_id=rid AND state='streaming') THEN RAISE unique_violation; END IF;
   UPDATE app.rooms SET kind='shared',shared_from_seq=next_message_seq,revision=revision+1 WHERE id=rid;
   UPDATE app.room_members SET joined_seq=r.next_message_seq,state=CASE WHEN user_id=me THEN 'active' ELSE 'left' END WHERE room_id=rid;
  ELSIF op='invite' THEN
   IF who=me OR q->>'role' NOT IN ('reader','writer') OR EXISTS(SELECT FROM app.room_members WHERE room_id=rid AND user_id=who AND state='active')
    OR NOT EXISTS(SELECT FROM app.users WHERE id=who AND realm='customer' AND state='active') THEN RAISE insufficient_privilege; END IF;
   UPDATE app.shared_invites SET consumed_at=clock_timestamp() WHERE room_id=rid AND target=who AND consumed_at IS NULL;
   INSERT INTO app.shared_invites(tenant_id,room_id,target,role) VALUES(r.tenant_id,rid,who,q->>'role') RETURNING * INTO inv;
   result:=jsonb_build_object('invite',inv.id);
  ELSIF op='cancel_invite' THEN
   UPDATE app.shared_invites SET consumed_at=clock_timestamp() WHERE room_id=rid AND id=(q->>'invite')::uuid AND consumed_at IS NULL;
   IF NOT FOUND THEN RAISE insufficient_privilege; END IF;
  ELSIF op='accept' THEN
   UPDATE app.shared_invites SET consumed_at=clock_timestamp() WHERE room_id=rid AND id=(q->>'invite')::uuid AND target=me
    AND expires_at>clock_timestamp() AND consumed_at IS NULL RETURNING * INTO inv;
   IF NOT FOUND OR m.id IS NOT NULL THEN RAISE insufficient_privilege; END IF;
   INSERT INTO app.room_members(tenant_id,room_id,principal_tenant_id,user_id,role,state,joined_seq)
    VALUES(r.tenant_id,rid,g.tenant_id,me,inv.role,'active',r.next_message_seq)
    ON CONFLICT(room_id,user_id) DO UPDATE SET state='active',role=excluded.role,joined_seq=excluded.joined_seq,revision=app.room_members.revision+1;
  ELSIF op IN ('leave','remove') THEN
   IF op='leave' THEN who:=me; END IF;
   UPDATE app.room_members SET state='left',revision=revision+1 WHERE room_id=rid AND user_id=who AND role<>'owner' AND state='active';
   IF NOT FOUND THEN RAISE insufficient_privilege; END IF;
   UPDATE app.shared_invites SET consumed_at=clock_timestamp() WHERE room_id=rid AND target=who AND consumed_at IS NULL;
   WITH lost AS (UPDATE app.room_permissions SET revoked_at=clock_timestamp() WHERE room_id=rid AND owner_id=who AND revoked_at IS NULL RETURNING bot_id)
    UPDATE app.room_members SET state='left' WHERE room_id=rid AND bot_id IN (SELECT bot_id FROM lost);
  ELSIF op='allow' THEN
   SELECT * INTO b FROM app.bots WHERE id=bot AND state='active' FOR SHARE;
   IF NOT FOUND OR (q->>'payer')::uuid IS DISTINCT FROM me OR NOT EXISTS(SELECT FROM app.room_members
    WHERE room_id=rid AND user_id=b.owner_user_id AND role IN ('owner','writer') AND state='active') THEN RAISE insufficient_privilege; END IF;
   UPDATE app.room_permissions SET revoked_at=clock_timestamp() WHERE room_id=rid AND bot_id=bot AND revoked_at IS NULL AND expires_at<=clock_timestamp();
   INSERT INTO app.room_permissions(tenant_id,room_id,bot_id,bot_tenant_id,owner_id,payer,budget,payer_grant,payer_revision)
    VALUES(r.tenant_id,rid,b.id,b.tenant_id,b.owner_user_id,me,(q->>'budget')::int,g.id,g.revision);
  ELSIF op='connect' THEN
   SELECT * INTO b FROM app.bots WHERE id=bot AND tenant_id=g.tenant_id AND owner_user_id=me AND state='active' FOR SHARE;
   IF NOT FOUND THEN RAISE insufficient_privilege; END IF;
   UPDATE app.room_permissions SET accepted_at=clock_timestamp(),owner_grant=g.id,owner_revision=g.revision WHERE room_id=rid AND bot_id=bot
    AND owner_id=me AND accepted_at IS NULL AND revoked_at IS NULL AND expires_at>clock_timestamp() RETURNING * INTO p;
   IF NOT FOUND THEN RAISE insufficient_privilege; END IF;
   INSERT INTO app.room_members(tenant_id,room_id,principal_tenant_id,bot_id,role,state,joined_seq)
    VALUES(r.tenant_id,rid,b.tenant_id,bot,'bot','active',r.next_message_seq)
    ON CONFLICT(room_id,bot_id) DO UPDATE SET state='active',joined_seq=excluded.joined_seq,revision=app.room_members.revision+1;
   INSERT INTO run.sessions(tenant_id,bot_tenant_id,bot_id,room_id,kind,config_version,scope_ref)
    VALUES(r.tenant_id,b.tenant_id,bot,rid,'restricted',b.config_version,jsonb_build_object('schema_version',1,'room',rid,'bot',bot))
    ON CONFLICT(tenant_id,room_id,bot_id) WHERE kind='restricted' DO NOTHING;
  ELSIF op='disconnect' THEN
   UPDATE app.room_permissions SET revoked_at=clock_timestamp() WHERE room_id=rid AND bot_id=bot AND me IN (payer,owner_id) AND revoked_at IS NULL;
   IF NOT FOUND THEN RAISE insufficient_privilege; END IF;
   UPDATE app.room_members SET state='left' WHERE room_id=rid AND bot_id=bot;
  ELSIF op='history' THEN
   RETURN jsonb_build_object('room',rid,'revision',r.revision,'posts',(SELECT coalesce(jsonb_agg(jsonb_build_object(
     'body',z.body,'seq',z.seq,'kind',z.kind,'sender',z.sender) ORDER BY z.seq),'[]'::jsonb)
     FROM (SELECT * FROM app.shared_posts WHERE room_id=rid AND tenant_id=r.tenant_id AND seq>=greatest(r.shared_from_seq,m.joined_seq)
      ORDER BY seq DESC LIMIT 100) z));
  ELSIF op IN ('post','turn') THEN
   IF q->>'body' IS NULL OR octet_length(q->>'body') NOT BETWEEN 1 AND 1024 THEN RAISE check_violation; END IF;
   INSERT INTO app.shared_posts(tenant_id,room_id,seq,sender,kind,body)
    VALUES(r.tenant_id,rid,r.next_message_seq,me,'user',q->>'body') RETURNING id INTO src;
   UPDATE app.rooms SET next_message_seq=next_message_seq+1 WHERE id=rid;
   IF op='turn' THEN
    IF (q->>'revision')::bigint IS DISTINCT FROM r.revision THEN RAISE unique_violation; END IF;
    SELECT * INTO p FROM app.room_permissions WHERE room_id=rid AND bot_id=bot AND revoked_at IS NULL
     AND accepted_at IS NOT NULL AND expires_at>clock_timestamp() FOR UPDATE;
    IF NOT FOUND THEN RAISE insufficient_privilege; END IF;
    IF p.budget-p.held-p.used<1152 THEN RAISE SQLSTATE 'HS004'; END IF;
    SELECT id INTO sid FROM run.sessions WHERE tenant_id=r.tenant_id AND room_id=rid AND bot_id=bot AND kind='restricted'
     AND bot_tenant_id=p.bot_tenant_id AND state='active';
    IF NOT FOUND THEN RAISE insufficient_privilege; END IF;
    INSERT INTO app.shared_turns(tenant_id,room_id,bot_id,room_revision,actor,grant_id,grant_revision,session_id,permission_id,source_id,ticket)
     VALUES(r.tenant_id,rid,bot,r.revision,me,g.id,g.revision,sid,p.id,src,proof) RETURNING id INTO turn_id;
    -- 1024 字节输入上限加 128 输出，未知不释放、不重复扣减。
    UPDATE app.room_permissions SET held=held+1152 WHERE id=p.id;
    INSERT INTO run.bot_leases(bot_tenant_id,bot_id,room_owner,epoch,expires_at)
     VALUES(p.bot_tenant_id,bot,turn_id,1,clock_timestamp()+interval '5 seconds')
     ON CONFLICT(bot_id) DO UPDATE SET owner_run_id=NULL,room_owner=turn_id,expires_at=excluded.expires_at,
       epoch=run.bot_leases.epoch+1,revision=run.bot_leases.revision+1
     WHERE run.bot_leases.expires_at IS NULL OR run.bot_leases.expires_at<=clock_timestamp();
    IF NOT FOUND THEN RAISE unique_violation; END IF;
    UPDATE app.shared_turns SET lease_epoch=(SELECT epoch FROM run.bot_leases WHERE bot_id=bot) WHERE id=turn_id;
    result:=jsonb_build_object('dispatch',turn_id);
   END IF;
  ELSE RAISE check_violation;
  END IF;
 END IF;
 result:=result||jsonb_build_object('room',rid,'revision',(SELECT revision FROM app.rooms WHERE id=rid));
 INSERT INTO app.shared_receipts VALUES(me,k,d,result);
 RETURN result;
END $$;

-- 入场、派发和提交始终以同一资源房间、主体、授权版本和 BotLease 为准。
CREATE FUNCTION app.shared_allowed(token bytea,x app.shared_turns) RETURNS boolean LANGUAGE plpgsql
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE g app.grants;
BEGIN
 g:=app.authorize(token,'room.participate',NULL);
 IF (g.id,g.principal_id,g.revision)<>(x.grant_id,x.actor,x.grant_revision) OR x.deadline<=clock_timestamp() THEN RETURN false; END IF;
 PERFORM FROM app.rooms r JOIN app.room_permissions p ON p.room_id=r.id AND p.id=x.permission_id
  JOIN app.bots b ON b.id=p.bot_id AND b.tenant_id=p.bot_tenant_id AND b.owner_user_id=p.owner_id
  JOIN app.room_members h ON h.room_id=r.id AND h.bot_id=b.id AND h.principal_tenant_id=b.tenant_id
  JOIN app.room_members u ON u.room_id=r.id AND u.user_id=x.actor AND u.principal_tenant_id=g.tenant_id
  JOIN app.room_members o ON o.room_id=r.id AND o.user_id=p.owner_id AND o.principal_tenant_id=p.bot_tenant_id
  JOIN app.shared_posts m ON m.room_id=r.id AND m.id=x.source_id AND m.sender=x.actor
  JOIN run.bot_leases l ON l.bot_id=b.id AND l.room_owner=x.id AND l.epoch=x.lease_epoch
  WHERE r.id=x.room_id AND r.tenant_id=x.tenant_id AND r.kind='shared' AND r.state='active' AND r.revision=x.room_revision
   AND p.payer=r.owner_user_id AND p.bot_id=x.bot_id AND p.accepted_at IS NOT NULL AND p.revoked_at IS NULL
   AND p.expires_at>clock_timestamp() AND p.held>=1152 AND l.expires_at>clock_timestamp()
   AND b.state='active' AND h.state='active' AND u.state='active' AND o.state='active' AND u.role IN ('owner','writer')
   AND m.seq>=greatest(r.shared_from_seq,h.joined_seq,u.joined_seq,o.joined_seq)
   AND NOT EXISTS(SELECT FROM (VALUES(p.payer_grant,p.payer_revision),(p.owner_grant,p.owner_revision)) AS v(gid,rev)
    WHERE NOT EXISTS(SELECT FROM app.grants a JOIN app.tenants t ON t.id=a.tenant_id JOIN app.users y ON y.id=a.principal_id
     JOIN app.tenant_members z ON z.tenant_id=t.id AND z.user_id=y.id WHERE a.id=v.gid AND a.revision=v.rev AND a.revoked_at IS NULL
      AND (a.expires_at IS NULL OR a.expires_at>clock_timestamp()) AND a.policy_epoch=t.policy_epoch AND a.data_epoch=t.data_epoch
      AND t.state='active' AND y.state='active' AND z.state='active' AND 'room.participate'=ANY(a.actions) FOR SHARE OF a,t,y,z))
   FOR SHARE OF b,h,u,o,l,p;
 RETURN FOUND;
EXCEPTION WHEN invalid_password OR insufficient_privilege THEN RETURN false;
END $$;

CREATE FUNCTION app.shared_dispatch(token bytea,proof bytea,tid uuid)
 RETURNS TABLE(room uuid,sid uuid,source uuid,body text,release_ref text,deadline timestamptz)
 LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE x app.shared_turns;
BEGIN
 IF NOT app.customer_ready() THEN RAISE insufficient_privilege; END IF;
 SELECT * INTO x FROM app.shared_turns WHERE id=tid AND ticket=proof AND state='prepared' FOR UPDATE;
 IF NOT FOUND THEN RAISE insufficient_privilege; END IF;
 PERFORM FROM app.rooms WHERE id=x.room_id FOR UPDATE;
 IF NOT app.shared_allowed(token,x) THEN RAISE insufficient_privilege; END IF;
 UPDATE app.shared_turns SET state='dispatched' WHERE id=x.id;
 RETURN QUERY SELECT x.room_id,x.session_id,m.id,m.body,x.permission_id||'/'||x.room_revision,x.deadline FROM app.shared_posts m WHERE m.id=x.source_id;
END $$;

CREATE FUNCTION app.shared_finish(token bytea,proof bytea,tid uuid,answer text,cost int)
 RETURNS text LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE x app.shared_turns;r app.rooms;outcome text:='unknown';
BEGIN
 IF NOT app.customer_ready() THEN RAISE insufficient_privilege; END IF;
 SELECT * INTO x FROM app.shared_turns WHERE id=tid AND ticket=proof AND state='dispatched' FOR UPDATE;
 IF NOT FOUND THEN RAISE insufficient_privilege; END IF;
 SELECT * INTO r FROM app.rooms WHERE id=x.room_id FOR UPDATE;
 IF cost BETWEEN 1 AND 1152 THEN
  IF answer<>'' AND app.shared_allowed(token,x) THEN
   INSERT INTO app.shared_posts(tenant_id,room_id,seq,sender,kind,body,reply_to)
    VALUES(r.tenant_id,r.id,r.next_message_seq,x.bot_id,'bot',answer,x.source_id);
   UPDATE app.rooms SET next_message_seq=next_message_seq+1 WHERE id=r.id;
   outcome:='published';
  ELSE outcome:='revoked';
  END IF;
  UPDATE app.room_permissions SET held=held-1152,used=used+cost WHERE id=x.permission_id;
 END IF;
 UPDATE app.shared_turns SET state=outcome,tokens=nullif(cost,0) WHERE id=tid;
 UPDATE run.bot_leases SET room_owner=NULL,expires_at=NULL,revision=revision+1 WHERE bot_id=x.bot_id AND room_owner=tid AND epoch=x.lease_epoch;
 RETURN outcome;
END $$;
REVOKE EXECUTE ON FUNCTION app.protect_shared(),app.restricted_scope(),app.release_old_room(),app.shared_allowed(bytea,app.shared_turns),
 app.shared_access(bytea,text,jsonb,bytea),app.shared_dispatch(bytea,bytea,uuid),app.shared_finish(bytea,bytea,uuid,text,int) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.shared_access(bytea,text,jsonb,bytea),app.shared_dispatch(bytea,bytea,uuid),app.shared_finish(bytea,bytea,uuid,text,int) TO hisuda_api;

-- +goose StatementEnd

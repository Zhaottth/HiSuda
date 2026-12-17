-- +goose Up
-- +goose StatementBegin
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.schema_ready() RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,pg_temp AS $$
 SELECT (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS NOT DISTINCT FROM ARRAY(SELECT generate_series(0,40)::bigint)
$$;
SET LOCAL ROLE hisuda_owner;

-- 保留 DM、Main 和历史外键。停用和删除不允许再用 active 取得执行权。
ALTER TABLE app.bots DROP CONSTRAINT active_dm, DROP CONSTRAINT bot_main_state,
 ADD CONSTRAINT bot_main_state CHECK (
 (state='provisioning' AND main_session_id IS NULL AND default_dm_id IS NULL) OR
 (state IN ('active','paused','archived','deleted') AND main_session_id IS NOT NULL AND default_dm_id IS NOT NULL));
ALTER TABLE app.room_members ADD hidden boolean NOT NULL DEFAULT false, ADD pinned boolean NOT NULL DEFAULT false,
 ADD muted boolean NOT NULL DEFAULT false;
ALTER TABLE app.tenant_members ADD primary_initialized boolean NOT NULL DEFAULT false,
 ADD mobile_start text NOT NULL DEFAULT 'last_room' CHECK(mobile_start IN ('last_room','primary_dm')),
 ADD show_mood boolean NOT NULL DEFAULT false;
UPDATE app.tenant_members SET primary_initialized=true WHERE primary_bot_id IS NOT NULL;
ALTER TABLE app.request_receipts
 DROP CONSTRAINT request_receipts_check,
 ADD CHECK(response IS NOT NULL AND (
 (device_id IS NOT NULL AND device_session IS NOT NULL AND device_grant_revision IS NOT NULL
  AND operation IN ('device.register','device.ticket','device.redeem','device.handback','device.revoke')
  AND (ticket_hash IS NOT NULL)=(operation IN ('device.ticket','device.redeem'))
  AND file_version_id IS NULL AND http_status=200 AND message_id IS NULL AND result_ref IS NULL)
 OR (device_id IS NULL AND device_session IS NULL AND device_grant_revision IS NULL AND ticket_hash IS NULL AND (
 (operation IN ('files.begin','files.complete','files.cancel','files.delete','files.share','files.revoke')
  AND file_version_id IS NOT NULL AND http_status=200 AND message_id IS NULL AND result_ref IS NULL)
 OR (file_version_id IS NULL AND (
 (operation='composer.predict' AND http_status IN (200,202) AND message_id IS NULL AND result_ref IS NULL) OR
 (operation='chat.preferences' AND http_status=200 AND message_id IS NULL AND result_ref IS NULL) OR
 (result_ref IS NOT NULL AND (
 (message_id IS NULL AND ((operation='bot.create' AND http_status=201) OR
 (operation IN ('bot.lifecycle','bot.avatar','bot.rename','bot.rename_queued','bot.probe_cancel') AND http_status=200)
 OR (operation='bot.probe' AND http_status=202))) OR
 (operation='message.send' AND http_status=202 AND message_id IS NOT NULL)))))))));

-- 每次仅投影本人的默认 DM。缺失 Bot 成员或身份不明时不显示。
CREATE OR REPLACE FUNCTION app.customer_bots(token bytea,target uuid) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,pg_temp AS $$
DECLARE g app.grants:=app.authorize(token,'bot.read',NULL); result jsonb;
BEGIN
 SELECT coalesce(jsonb_agg(app.bot_view(b)||jsonb_build_object('state',b.state,'hidden',h.hidden,
  'muted',h.muted,'pinned',h.pinned,'config_version',b.config_version) ORDER BY h.pinned DESC,b.id),'[]'::jsonb)
 INTO result FROM app.bots b JOIN app.rooms r ON r.id=b.default_dm_id AND r.dm_bot_id=b.id AND r.tenant_id=b.tenant_id
 JOIN app.room_members h ON h.room_id=r.id AND h.user_id=g.principal_id AND h.state='active'
 JOIN app.room_members z ON z.room_id=r.id AND z.bot_id=b.id AND z.state='active'
 WHERE b.tenant_id=g.tenant_id AND b.owner_user_id=g.principal_id AND r.owner_user_id=g.principal_id AND r.kind='dm'
 AND r.state='active' AND b.state IN ('active','paused','archived') AND (target IS NULL OR b.id=target);
 IF target IS NOT NULL AND result='[]' THEN RAISE no_data_found; END IF;
 RETURN result;
END $$;

-- 克隆复用配额和创建事务。已删除身份保留墓碑，不重新占用可用数。
CREATE OR REPLACE FUNCTION app.create_bot(token bytea,k text,label text) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE g app.grants:=app.authorize(token,'bot.create',NULL); prior app.request_receipts;
 t uuid:=g.tenant_id; u uuid:=g.principal_id; b app.bots; r uuid; s uuid; result jsonb;
 digest bytea:=sha256(convert_to(label,'UTF8'));
BEGIN
 IF label IS NULL OR length(btrim(label)) NOT BETWEEN 1 AND 64 OR label ~ '[[:cntrl:]]' THEN RAISE check_violation; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended(t::text,103));
 SELECT * INTO prior FROM app.request_receipts WHERE actor_id=u AND operation='bot.create' AND idempotency_key=k;
 IF FOUND THEN
  PERFORM app.authorize(token,'bot.read',prior.result_ref);
  IF prior.request_hash<>digest THEN RAISE SQLSTATE 'HS001'; END IF;
  RETURN prior.response;
 END IF;
 IF (SELECT count(*) FROM app.bots WHERE tenant_id=t AND owner_user_id=u AND state<>'deleted')>=coalesce((g.constraints->>'bots')::int,0)
 THEN RAISE SQLSTATE 'HS005'; END IF;
 INSERT INTO app.bots(tenant_id,owner_user_id,name,persona,avatar) VALUES(t,u,label,'','') RETURNING * INTO b;
 INSERT INTO run.sessions(tenant_id,bot_tenant_id,bot_id,config_version,scope_ref)
 VALUES(t,t,b.id,b.config_version,jsonb_build_object('schema_version',1,'owner',u,'purpose','personal')) RETURNING id INTO s;
 INSERT INTO app.rooms(tenant_id,owner_user_id,kind,title,state,dm_bot_id,creation_key)
 VALUES(t,u,'dm',label,'active',b.id,'dm/'||b.id) RETURNING id INTO r;
 INSERT INTO app.room_members(tenant_id,room_id,principal_tenant_id,user_id,bot_id,role,state)
 VALUES(t,r,t,u,NULL,'owner','active'),(t,r,t,NULL,b.id,'bot','active');
 UPDATE app.bots SET state='active',main_session_id=s,default_dm_id=r WHERE id=b.id RETURNING * INTO b;
 result:=app.bot_view(b);
 INSERT INTO app.request_receipts(tenant_id,actor_realm,actor_kind,actor_id,operation,idempotency_key,request_hash,
 http_status,result_ref,expires_at,response) VALUES(t,'customer','user',u,'bot.create',k,digest,201,b.id,now()+interval '1 day',result);
 RETURN result;
END $$;

-- 旧偏好请求仍以原字段验摘要，清空和移动偏好有各自的请求语义。
CREATE FUNCTION app.preferences(token bytea,k text,expected bigint,target uuid,reduced boolean,predict boolean,feedback boolean,clear_primary boolean,mobile text,mood boolean) RETURNS jsonb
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
  WHERE b.id=target AND h.state='active' AND NOT h.hidden) THEN RAISE no_data_found; END IF;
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
  WHERE r.kind='dm' AND r.dm_bot_id=b.id AND NOT h.hidden AND b.id=m.primary_bot_id AND b.owner_user_id=m.user_id AND b.state='active' AND r.state='active')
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
GRANT EXECUTE ON FUNCTION app.preferences(bytea,text,bigint,uuid,boolean,boolean,boolean,boolean,text,boolean) TO hisuda_api;
CREATE OR REPLACE FUNCTION app.preferences(token bytea,k text,expected bigint,target uuid,reduced boolean,predict boolean,feedback boolean) RETURNS jsonb
 LANGUAGE sql SECURITY DEFINER SET search_path=pg_catalog,app,pg_temp AS $$
 SELECT app.preferences(token,k,expected,target,reduced,predict,feedback,false,NULL,NULL)
$$;

-- 读历史与当前执行分开。归档后仍可读，DM 仅限已证明的原两名成员。
CREATE OR REPLACE FUNCTION app.room_feed(token bytea,room uuid,marker text,seen bigint DEFAULT NULL,after_seq bigint DEFAULT NULL)
 RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,pg_temp AS $$
DECLARE g app.grants:=app.authorize(token,'bot.read',NULL); h app.room_members; s app.visible_streams;
 who bytea; n bigint; high bigint; rows jsonb; start_at bigint;
BEGIN
 SELECT m.* INTO STRICT h FROM app.room_members m JOIN app.rooms r ON r.id=m.room_id
 JOIN app.bots b ON b.id=r.dm_bot_id AND b.default_dm_id=r.id
 WHERE r.tenant_id=g.tenant_id AND r.owner_user_id=g.principal_id AND m.user_id=g.principal_id
 AND r.id=room AND m.state='active' AND r.state='active' AND r.kind='dm' AND b.state IN ('active','paused','archived') FOR SHARE OF r,b;
 SELECT * INTO STRICT s FROM app.visible_streams WHERE tenant_id=g.tenant_id AND resource_id=room AND kind='room';
 high:=s.next_seq-1;
 who:=sha256(token||uuid_send(h.id)||int8send(h.joined_seq)||int8send(g.revision));
 IF marker IS NOT NULL THEN
  IF marker !~ '^[0-9]{1,18}\.[0-9]{1,18}\.[a-f0-9]{64}$' THEN RAISE SQLSTATE 'HS010'; END IF;
  n:=split_part(marker,'.',1)::bigint;
  IF n>high OR marker IS DISTINCT FROM app.dm_cursor(s,who,n) THEN RAISE SQLSTATE 'HS010'; END IF;
 END IF;
 IF seen IS NOT NULL THEN
  IF n IS NULL OR seen<1 THEN RAISE check_violation; END IF;
  SELECT last_read_seq INTO STRICT start_at FROM app.room_members WHERE id=h.id FOR UPDATE;
  IF seen>start_at THEN
   start_at:=greatest(start_at,h.joined_seq-1);
   IF (SELECT count(*) FROM app.messages m WHERE room_id=room AND m.seq>start_at AND m.seq<=seen
     AND state IN ('published','interrupted','redacted') AND EXISTS(SELECT FROM app.visible_events e
      WHERE e.stream_id=room AND e.event_key=m.id AND e.resource_revision=m.message_revision AND e.seq<=n))
    <>seen-start_at THEN RAISE SQLSTATE 'HS001'; END IF;
   UPDATE app.room_members SET last_read_seq=seen WHERE id=h.id;
  END IF;
  RETURN jsonb_build_object('last_read_seq',greatest(start_at,seen));
 END IF;
 IF n IS NULL OR after_seq IS NOT NULL THEN
  IF after_seq IS NOT NULL AND (n IS DISTINCT FROM high OR after_seq<0) THEN RAISE SQLSTATE 'HS010'; END IF;
  SELECT coalesce(jsonb_agg(app.public_view(x) ORDER BY x.seq),'[]') INTO rows FROM
   (SELECT * FROM app.messages WHERE room_id=room AND seq>=h.joined_seq AND seq>coalesce(after_seq,0) ORDER BY seq LIMIT 64) x;
  RETURN jsonb_build_object('room_id',room,'room_watermark',(SELECT next_message_seq-1 FROM app.rooms WHERE id=room),'messages',rows,'tasks',coalesce((
    SELECT jsonb_object_agg(t.goal->>'source',t.id) FROM run.tasks t JOIN app.messages m ON m.id=(t.goal->>'source')::uuid
    WHERE m.room_id=room AND t.tenant_id=g.tenant_id AND m.seq>=h.joined_seq AND m.seq<=greatest(h.joined_seq-1,coalesce(after_seq,0))+64 AND m.seq>coalesce(after_seq,0) AND m.state='published'
    AND t.checkpoint ? 'plan' AND 'task.plan'=ANY(g.actions) AND t.authority_ref->>'revision'=g.revision::text
    AND t.authority_ref->>'grant'=g.id::text),'{}'),'cursor',app.dm_cursor(s,who,high),'visible_seq',high,'last_read_seq',h.last_read_seq);
 END IF;
 SELECT coalesce(jsonb_agg(jsonb_build_object('id',app.dm_cursor(s,who,x.seq),'seq',x.seq,
 'event',CASE WHEN x.allowed THEN x.event_type ELSE 'cursor' END,
 'data',CASE WHEN x.allowed THEN x.payload ELSE '{}'::jsonb END) ORDER BY x.seq),'[]') INTO rows
 FROM (SELECT e.*,m.seq>=h.joined_seq AND (e.event_type<>'task.link' OR (m.state='published' AND 'task.plan'=ANY(g.actions) AND EXISTS(
 SELECT FROM run.tasks t WHERE t.id=(e.payload->>'task_id')::uuid AND t.tenant_id=g.tenant_id AND t.goal->>'source'=m.id::text
 AND t.authority_ref->>'revision'=g.revision::text AND t.authority_ref->>'grant'=g.id::text))) AND e.redacted_at IS NULL AS allowed FROM app.visible_events e
 JOIN app.messages m ON m.id=e.event_key WHERE e.stream_id=room AND e.seq>n AND e.seq<=high ORDER BY e.seq LIMIT 16) x;
 IF jsonb_array_length(rows)<>least(16,high-n) THEN RAISE SQLSTATE 'HS010'; END IF;
 RETURN jsonb_build_object('events',rows,'high',high);
END $$;

-- 额外聊天身份需在授权清单内。多 Bot 聊天不得套用原单目标工作授权。
CREATE OR REPLACE FUNCTION app.dm_scope(t uuid,room uuid,actor uuid) RETURNS jsonb
 LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,pg_temp AS $$
DECLARE g app.grants; r app.rooms; b app.bots; epoch bigint;
BEGIN
 SELECT p.* INTO g FROM app.grants p
 JOIN app.tenants a ON a.id=p.tenant_id AND a.owner_user_id=p.principal_id
 JOIN app.tenant_members m ON m.tenant_id=a.id AND m.user_id=p.principal_id
 JOIN app.users u ON u.id=p.principal_id
 WHERE p.tenant_id=t AND p.principal_id=actor AND p.revoked_at IS NULL AND p.expires_at>clock_timestamp()
 AND a.state='active' AND a.kind='personal' AND a.settings @> '{"development":false}'
 AND u.state='active' AND u.realm='customer' AND m.role='owner' AND m.state='active'
 AND p.policy_epoch=a.policy_epoch AND p.data_epoch=a.data_epoch AND p.data_release_scope='owner'
 AND p.actions @> ARRAY['message.send','dm.infer'] AND p.constraints @> '{"execution":true,"schema_version":1}'
 AND p.constraints->>'account' ~ '^[a-f0-9]{64}$' AND (p.constraints->>'cost')::bigint BETWEEN 1 AND 10000000
 FOR SHARE OF p,a,m,u;
 IF NOT FOUND OR current_database()<>'hisuda_test' OR NOT run.schema_ready() THEN RAISE insufficient_privilege; END IF;
 SELECT security_epoch INTO STRICT epoch FROM app.users WHERE id=actor;
 SELECT * INTO r FROM app.rooms WHERE tenant_id=t AND id=room AND owner_user_id=actor
 AND kind='dm' AND state='active' AND (dm_bot_id=(g.constraints->>'bot')::uuid OR (
   jsonb_typeof(g.constraints->'chat_bots')='array' AND g.constraints->'chat_bots' ? dm_bot_id::text
   AND NOT g.actions && ARRAY['task.work','task.action','task.plan','composer.predict'])) FOR UPDATE;
 IF NOT FOUND THEN RAISE insufficient_privilege; END IF;
 SELECT x.* INTO b FROM app.bots x JOIN app.room_members h ON h.room_id=room AND h.user_id=actor
 JOIN app.room_members c ON c.room_id=room AND c.bot_id=x.id
 WHERE x.id=r.dm_bot_id AND x.tenant_id=t AND x.owner_user_id=actor AND x.default_dm_id=room
 AND NOT EXISTS(SELECT FROM app.room_members extra WHERE extra.room_id=room AND extra.state='active' AND extra.id NOT IN (h.id,c.id))
 AND x.state='active' AND h.state='active' AND c.state='active' AND h.joined_seq<=r.next_message_seq
 AND c.joined_seq<=r.next_message_seq FOR SHARE OF x,h,c;
 IF NOT FOUND THEN RAISE insufficient_privilege; END IF;
 RETURN jsonb_build_object('schema_version',1,'purpose','dm.reply','development',false,'owner',actor,
 'grant',g.id,'revision',g.revision,'security',epoch,'policy',g.policy_epoch,'data',g.data_epoch,
 'bot',b.id,'session',b.main_session_id,'config',b.config_version,'room',room,'audience',r.revision,
 'account',g.constraints->>'account','cost',(g.constraints->>'cost')::bigint);
END $$;

-- 沿用成员偏好与创建的锁序。主位和静音只改成员，不改 Main 或租约。
CREATE FUNCTION app.change_bot(token bytea,target uuid,k text,op text,expected bigint) RETURNS jsonb
 LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE g app.grants; b app.bots; dest app.bots; h app.room_members; prior app.request_receipts;
 result jsonb; next_state text; cloned uuid;
 d bytea:=sha256(convert_to(jsonb_build_array(target,op,expected)::text,'UTF8'));
BEGIN
 IF op IS NULL OR target IS NULL OR k IS NULL OR k !~ '^[A-Za-z0-9._-]{1,128}$' OR expected IS NULL OR expected<1 THEN RAISE check_violation; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended(a.tenant_id::text||a.user_id::text,108))
  FROM app.auth_sessions a WHERE a.token_hash=token;
 g:=app.authorize(token,'bot.manage',NULL);
 IF NOT g.actions @> ARRAY['bot.read'] THEN RAISE insufficient_privilege; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended(g.tenant_id::text,103));
 SELECT x.* INTO STRICT b FROM app.bots x JOIN app.rooms r ON r.id=x.default_dm_id AND r.dm_bot_id=x.id
  JOIN app.room_members z ON z.room_id=r.id AND z.bot_id=x.id AND z.state='active'
  WHERE x.id=target AND x.tenant_id=g.tenant_id AND x.owner_user_id=g.principal_id
  AND r.kind='dm' AND r.state='active' AND r.owner_user_id=g.principal_id FOR UPDATE OF r;
 SELECT * INTO STRICT b FROM app.bots WHERE id=target FOR UPDATE;
 SELECT * INTO STRICT h FROM app.room_members WHERE room_id=b.default_dm_id AND user_id=g.principal_id AND state='active' FOR UPDATE;
 SELECT * INTO prior FROM app.request_receipts WHERE tenant_id=g.tenant_id AND actor_id=g.principal_id
  AND operation='bot.lifecycle' AND idempotency_key=k;
 IF FOUND THEN
  IF prior.request_hash<>d THEN RAISE SQLSTATE 'HS001'; END IF;
  IF op<>'delete' AND (b.state='deleted' OR NOT EXISTS(SELECT FROM app.bots WHERE id=prior.result_ref AND state<>'deleted'))
   THEN RAISE no_data_found; END IF;
  IF op='clone' THEN PERFORM app.authorize(token,'bot.create',NULL); END IF;
  RETURN prior.response;
 END IF;
 IF b.state='deleted' THEN RAISE no_data_found; END IF;
 IF b.revision<>expected THEN RAISE SQLSTATE 'HS001'; END IF;
 IF op='clone' THEN
  IF b.state<>'active' THEN RAISE SQLSTATE 'HS001'; END IF;
  cloned:=(app.create_bot(token,uuidv7()::text,left(b.name,60)||' 副本')->>'id')::uuid;
  UPDATE app.bots SET persona=b.persona,avatar=b.avatar,avatar_jpeg=b.avatar_jpeg
   WHERE id=cloned AND tenant_id=g.tenant_id RETURNING * INTO STRICT dest;
 ELSIF op IN ('hide','show','mute','unmute','pin','unpin') THEN
  UPDATE app.room_members SET hidden=CASE WHEN op IN ('hide','show') THEN op='hide' ELSE hidden END,
   muted=CASE WHEN op IN ('mute','unmute') THEN op='mute' ELSE muted END,
   pinned=CASE WHEN op IN ('pin','unpin') THEN op='pin' ELSE pinned END WHERE id=h.id;
  UPDATE app.bots SET revision=revision+1,updated_at=clock_timestamp() WHERE id=target RETURNING * INTO dest;
 ELSE
  next_state:=CASE WHEN op='pause' AND b.state='active' THEN 'paused'
   WHEN op='resume' AND b.state='paused' THEN 'active'
   WHEN op='archive' AND b.state IN ('active','paused') THEN 'archived'
   WHEN op='restore' AND b.state='archived' THEN 'active'
   WHEN op='delete' THEN 'deleted' END;
  IF next_state IS NULL THEN RAISE SQLSTATE 'HS001'; END IF;
  -- 挂起工作先经原控制处理。外部结果不明时保留核对和释放资源的权限。
  IF EXISTS(SELECT FROM run.tasks WHERE owner_bot_id=target AND state IN ('running','waiting','ready'))
   OR EXISTS(SELECT FROM run.effects WHERE tenant_id=g.tenant_id AND executor='product'
    AND (args_ref->>'bot'=target::text OR args_ref->>'bot_id'=target::text)
    AND state IN ('prepared','dispatching','pending','unknown'))
   OR EXISTS(SELECT FROM app.boxes WHERE tenant_id=g.tenant_id AND observed_state<>'destroyed')
   THEN RAISE SQLSTATE 'HS001'; END IF;
  UPDATE app.bots SET state=next_state,lifecycle_epoch=lifecycle_epoch+1,config_version=config_version+1,
   revision=revision+1,updated_at=clock_timestamp() WHERE id=target RETURNING * INTO dest;
  UPDATE run.sessions SET config_version=dest.config_version WHERE id=b.main_session_id AND bot_id=b.id AND kind='main';
  IF NOT FOUND THEN RAISE check_violation; END IF;
 END IF;
 IF op IN ('hide','archive','delete') THEN
  UPDATE app.tenant_members SET primary_bot_id=NULL,primary_initialized=true,revision=revision+1,updated_at=clock_timestamp()
   WHERE tenant_id=g.tenant_id AND user_id=g.principal_id AND primary_bot_id=b.id;
 END IF;
 result:=jsonb_build_object('version',1,'action',op,'bot',app.bot_view(dest)||jsonb_build_object('state',dest.state));
 INSERT INTO app.request_receipts(tenant_id,actor_realm,actor_kind,actor_id,operation,idempotency_key,request_hash,
  http_status,result_ref,expires_at,response) VALUES(g.tenant_id,'customer','user',g.principal_id,
  'bot.lifecycle',k,d,200,dest.id,now()+interval '1 day',result);
 RETURN result;
END $$;
REVOKE EXECUTE ON FUNCTION app.change_bot(bytea,uuid,text,text,bigint) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.change_bot(bytea,uuid,text,text,bigint) TO hisuda_api;
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;
-- +goose StatementEnd

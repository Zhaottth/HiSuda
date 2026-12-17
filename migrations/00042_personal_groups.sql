-- +goose Up
-- +goose StatementBegin
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.schema_ready() RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,pg_temp AS $$
 SELECT (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS NOT DISTINCT FROM ARRAY(SELECT generate_series(0,42)::bigint)
$$;
SET LOCAL ROLE hisuda_owner;


-- 继续用原房间和成员。一个所有者的唯一约束保留，DM 也不能塞第二个 Bot。
ALTER TABLE app.rooms ALTER COLUMN dm_bot_id DROP NOT NULL, DROP CONSTRAINT rooms_kind_check,
 ADD CHECK((kind='dm' AND dm_bot_id IS NOT NULL) OR (kind='group' AND dm_bot_id IS NULL)),
 ADD wave jsonb NOT NULL DEFAULT '{}';
ALTER TABLE app.room_members DROP CONSTRAINT room_members_room_id_role_key;
CREATE UNIQUE INDEX single_owner ON app.room_members(room_id) WHERE user_id IS NOT NULL;
CREATE FUNCTION app.personal_member() RETURNS trigger LANGUAGE plpgsql
 SET search_path=pg_catalog,app,pg_temp AS $$
DECLARE r app.rooms;
BEGIN
 SELECT * INTO STRICT r FROM app.rooms WHERE id=NEW.room_id AND tenant_id=NEW.tenant_id FOR UPDATE;
 IF NEW.user_id IS NOT NULL THEN
  IF NEW.user_id<>r.owner_user_id THEN RAISE insufficient_privilege; END IF;
 ELSIF r.kind='dm' THEN
  IF r.dm_bot_id<>NEW.bot_id THEN RAISE insufficient_privilege; END IF;
 ELSIF NOT EXISTS(SELECT FROM app.bots WHERE tenant_id=r.tenant_id AND id=NEW.bot_id AND owner_user_id=r.owner_user_id AND state='active')
  OR (SELECT count(*) FROM app.room_members WHERE room_id=r.id AND bot_id IS NOT NULL AND id<>NEW.id)>=6 THEN
  RAISE insufficient_privilege;
 END IF;
 RETURN NEW;
END $$;
CREATE TRIGGER personal_member BEFORE INSERT OR UPDATE OF user_id,bot_id,room_id ON app.room_members
 FOR EACH ROW EXECUTE FUNCTION app.personal_member();
ALTER TABLE app.messages ADD wave_epoch bigint, ADD mentions uuid[] NOT NULL DEFAULT '{}',
 ADD reactions jsonb NOT NULL DEFAULT '[]';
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
 (operation IN ('chat.preferences','group.create','group.react') AND http_status=200 AND message_id IS NULL AND result_ref IS NULL) OR
 (result_ref IS NOT NULL AND (
 (message_id IS NULL AND ((operation='bot.create' AND http_status=201) OR
 (operation IN ('bot.lifecycle','bot.avatar','bot.rename','bot.rename_queued','bot.probe_cancel') AND http_status=200)
 OR (operation='bot.probe' AND http_status=202))) OR
 (operation='message.send' AND http_status=202 AND message_id IS NOT NULL)))))))));


-- 分开校验读取和发言。只有同一真人、同租户的已证实个人域允许取 Main。
CREATE FUNCTION app.personal_room(r app.rooms,u uuid) RETURNS boolean LANGUAGE sql
 SET search_path=pg_catalog,app,pg_temp AS $$
 SELECT r.kind='group' AND r.owner_user_id=u AND r.state='active'
 AND EXISTS(SELECT FROM app.room_members WHERE room_id=r.id AND user_id=u AND state='active')
 AND EXISTS(SELECT FROM app.room_members WHERE room_id=r.id AND bot_id IS NOT NULL)
 AND NOT EXISTS(SELECT FROM app.room_members h LEFT JOIN app.bots b ON b.id=h.bot_id WHERE h.room_id=r.id
  AND (h.state<>'active' OR h.principal_tenant_id<>r.tenant_id OR h.user_id<>u OR h.bot_id IS NOT NULL AND b.owner_user_id IS DISTINCT FROM u))
$$;
CREATE FUNCTION app.create_group(token bytea,k text,label text,ids uuid[]) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,pg_temp AS $$
DECLARE g app.grants:=app.authorize(token,'group.chat',NULL); r app.rooms; prior app.request_receipts;
 members uuid[]; who uuid; target text; result jsonb; d bytea;
BEGIN
 IF cardinality(ids) NOT BETWEEN 1 AND 6 OR label IS NULL OR length(btrim(label)) NOT BETWEEN 1 AND 64 OR label ~ '[[:cntrl:]]'
 THEN RAISE check_violation; END IF;
 SELECT array_agg(DISTINCT x ORDER BY x) INTO members FROM unnest(ids) x;
 IF members IS NULL OR cardinality(members)<>cardinality(ids) THEN RAISE check_violation; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended(g.tenant_id::text,103));
 IF NOT g.actions @> ARRAY['message.send','dm.infer','bot.read'] OR
  (SELECT count(*) FROM app.bots WHERE id=ANY(members) AND owner_user_id=g.principal_id AND tenant_id=g.tenant_id
   AND state='active' AND g.constraints->'group_bots' ? id::text)<>cardinality(members) THEN RAISE insufficient_privilege; END IF;
 target:='personal/'||array_to_string(members,'/');
 d:=sha256(convert_to(jsonb_build_array(target,label)::text,'UTF8'));
 SELECT * INTO prior FROM app.request_receipts WHERE actor_id=g.principal_id AND tenant_id=g.tenant_id
  AND operation='group.create' AND idempotency_key=k;
 IF FOUND AND prior.request_hash<>d THEN RAISE SQLSTATE 'HS001'; END IF;
 SELECT * INTO r FROM app.rooms WHERE tenant_id=g.tenant_id AND creation_key=target FOR UPDATE;
 IF NOT FOUND THEN
  INSERT INTO app.rooms(tenant_id,owner_user_id,kind,title,state,creation_key)
   VALUES(g.tenant_id,g.principal_id,'group',label,'active',target) RETURNING * INTO r;
  INSERT INTO app.room_members(tenant_id,room_id,principal_tenant_id,user_id,role,state)
   VALUES(g.tenant_id,r.id,g.tenant_id,g.principal_id,'owner','active');
  FOREACH who IN ARRAY ids LOOP
   INSERT INTO app.room_members(tenant_id,room_id,principal_tenant_id,bot_id,role,state)
    VALUES(g.tenant_id,r.id,g.tenant_id,who,'bot','active');
  END LOOP;
 END IF;
 IF NOT app.personal_room(r,g.principal_id) OR (SELECT array_agg(bot_id ORDER BY bot_id) FROM app.room_members WHERE room_id=r.id AND bot_id IS NOT NULL)<>members THEN RAISE insufficient_privilege; END IF;
 IF prior.id IS NOT NULL THEN RETURN prior.response; END IF;
 result:=jsonb_build_object('version',1,'room_id',r.id,'title',r.title);
 INSERT INTO app.request_receipts(tenant_id,actor_realm,actor_kind,actor_id,operation,idempotency_key,request_hash,http_status,expires_at,response)
  VALUES(g.tenant_id,'customer','user',g.principal_id,'group.create',k,d,200,now()+interval '1 day',result);
 RETURN result;
END $$;

CREATE FUNCTION app.group_scope(t uuid,room uuid,actor uuid,who uuid) RETURNS jsonb LANGUAGE plpgsql
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE r app.rooms; b app.bots; g app.grants; auth jsonb; base uuid;
BEGIN
 SELECT * INTO r FROM app.rooms WHERE id=room AND tenant_id=t AND kind='group' FOR UPDATE;
 IF NOT FOUND OR NOT app.personal_room(r,actor) THEN RAISE insufficient_privilege; END IF;
 SELECT p.* INTO g FROM app.grants p JOIN app.bots x ON x.id=(p.constraints->>'bot')::uuid
 WHERE p.tenant_id=t AND p.principal_id=actor AND p.revoked_at IS NULL AND p.expires_at>clock_timestamp()
 AND p.actions @> ARRAY['group.chat','bot.read','message.send','dm.infer']
 AND jsonb_typeof(p.constraints->'group_bots')='array' AND p.constraints->'group_bots' ? who::text FOR SHARE OF p;
 IF NOT FOUND THEN RAISE insufficient_privilege; END IF;
 SELECT default_dm_id INTO STRICT base FROM app.bots WHERE id=(g.constraints->>'bot')::uuid;
 auth:=app.dm_scope(t,base,actor);
 IF auth->>'grant' IS DISTINCT FROM g.id::text THEN RAISE insufficient_privilege; END IF;
 SELECT x.* INTO b FROM app.bots x JOIN app.room_members h ON h.bot_id=x.id
 WHERE x.id=who AND x.owner_user_id=actor AND x.tenant_id=t AND x.state='active' AND h.room_id=room
 AND NOT EXISTS(SELECT FROM app.room_members m WHERE m.room_id=room AND m.joined_seq>r.next_message_seq) FOR SHARE OF x,h;
 IF NOT FOUND THEN RAISE insufficient_privilege; END IF;
 RETURN auth||jsonb_build_object('personal_group',true,'room',room,'audience',r.revision,'bot',b.id,'config',b.config_version,'session',b.main_session_id);
END $$;


-- 每次只安排一人。已确认的动作与下一人的事件在同一事务内落库，晚交付不走本入口。
CREATE FUNCTION app.advance_group(room uuid,prior_root uuid,outcome text) RETURNS uuid LANGUAGE plpgsql
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE r app.rooms; w jsonb; m app.messages; g app.grants; b uuid; ev uuid:=uuidv7(); root uuid; auth jsonb;
 data jsonb; pos int; round_no int; total int; closed text; members uuid[]; start_pos int; count_members int;
BEGIN
 SELECT * INTO STRICT r FROM app.rooms WHERE id=room AND kind='group' FOR UPDATE;
 w:=r.wave->'current';
 IF w->>'state' IS DISTINCT FROM 'open' OR (w->>'root')::uuid IS DISTINCT FROM prior_root THEN RETURN NULL; END IF;
 pos:=(w->>'cursor')::int; round_no:=(w->>'round')::int; total:=(w->>'published')::int;
 SELECT * INTO STRICT m FROM app.messages WHERE room_id=room AND id=(w->>'source')::uuid;
 IF prior_root IS NOT NULL THEN
  IF outcome='published' THEN total:=total+1; END IF;
  w:=w||jsonb_build_object('last',outcome,'published',total);
  pos:=pos+1;
  IF outcome IN ('failed','quota','denied','stopped') THEN closed:=outcome;
  ELSIF total>=10 THEN closed:='message_limit';
  ELSIF pos>=jsonb_array_length(w->'order') THEN
   IF total=(w->>'before')::int THEN closed:='quiet';
   ELSIF round_no>=3 THEN closed:='round_limit';
   ELSE
    round_no:=round_no+1; pos:=0;
    w:=w||jsonb_build_object('before',total);
   END IF;
  END IF;
 END IF;
 IF closed IS NULL AND pos=0 THEN
  SELECT array_agg(h.bot_id ORDER BY h.created_at,h.id) INTO members FROM app.room_members h JOIN app.bots x ON x.id=h.bot_id
   WHERE h.room_id=room AND x.state='active' AND h.state='active' AND
    (cardinality(m.mentions)=0 OR h.bot_id=ANY(m.mentions));
  count_members:=cardinality(members);
  IF count_members IS NULL THEN closed:='no_member';
  ELSE
   start_pos:=(round_no-1)%count_members;
   w:=w||jsonb_build_object('order',members[start_pos+1:count_members]||members[1:start_pos]);
  END IF;
 END IF;
 IF closed IS NULL THEN
  b:=(w->'order'->>pos)::uuid;
  BEGIN
   auth:=app.group_scope(r.tenant_id,room,r.owner_user_id,b);
   IF auth->>'revision' IS DISTINCT FROM w->>'grant_revision' OR auth->>'grant' IS DISTINCT FROM w->>'grant'
     OR auth->>'audience' IS DISTINCT FROM w->>'audience' OR m.state<>'published'
     OR m.message_revision<>(w->>'source_revision')::bigint THEN RAISE insufficient_privilege; END IF;
   SELECT * INTO STRICT g FROM app.grants WHERE id=(auth->>'grant')::uuid;
  EXCEPTION WHEN insufficient_privilege OR no_data_found THEN
   IF prior_root IS NULL THEN RAISE; END IF;
   closed:='denied';
  END;
 END IF;
 IF closed IS NOT NULL THEN
  UPDATE app.rooms SET wave=jsonb_set(wave,'{current}',w||jsonb_build_object('state','closed','reason',closed)) WHERE id=room;
  RETURN NULL;
 END IF;
 auth:=auth||jsonb_build_object('source',m.id,'source_revision',m.message_revision,
  'source_hash',encode(sha256(convert_to(m.body,'UTF8')),'hex'),'epoch',r.wave_epoch,'turn',ev);
 INSERT INTO run.root_scopes(tenant_id,origin_event_id,authority_snapshot,token_limit,cost_limit_micro,deadline)
 VALUES(r.tenant_id,ev,auth,4096,(auth->>'cost')::bigint,least(g.expires_at,m.created_at+interval '1 hour')) RETURNING id INTO root;
 data:=jsonb_build_object('schema_version',1,'input',jsonb_build_object('kind','user_input','input',m.id,'mode','direct',
  'message',jsonb_build_object('role','user','content',m.body)));
 INSERT INTO run.events(id,tenant_id,consumer,source,kind,dedupe_key,payload_hash,payload,root_id,bot_tenant_id,bot_id)
 VALUES(ev,r.tenant_id,'runtime','dm','input',m.id||'/'||ev,encode(sha256(convert_to(data::text,'UTF8')),'hex'),data,root,r.tenant_id,b);
 UPDATE app.rooms SET wave=jsonb_set(wave,'{current}',w||jsonb_build_object('cursor',pos,'round',round_no,
  'bot',b,'root',root,'event',ev,'origin_root',coalesce(w->>'origin_root',root::text))) WHERE id=room;
 PERFORM pg_notify('hisuda_ready','');
 RETURN ev;
END $$;

-- 结构化提及按稳定成员解析。无结构化 ID 时只认完整且无歧义的登记名。
CREATE FUNCTION app.accept_message(token bytea,room uuid,k text,txt text,account text,cap int,parent uuid,targets uuid[]) RETURNS jsonb
 LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE g app.grants:=app.authorize(token,'message.send',NULL); t uuid:=g.tenant_id; u uuid:=g.principal_id;
 r app.rooms; prior app.request_receipts; m app.messages; v bigint; n bigint; ev uuid; d bytea; result jsonb; ids uuid[]; total int; first_bot uuid;
BEGIN
 SELECT * INTO r FROM app.rooms WHERE id=room AND tenant_id=t AND kind='group' FOR UPDATE;
 IF NOT FOUND THEN
  IF targets IS NOT NULL THEN RAISE insufficient_privilege; END IF;
  RETURN app.accept_message(token,room,k,txt,account,cap,parent);
 END IF;
 IF NOT app.personal_room(r,u) OR NOT 'group.chat'=ANY(g.actions) OR account IS DISTINCT FROM g.constraints->>'account'
 OR txt IS NULL OR btrim(txt)='' OR octet_length(txt)>1024 OR cap IS NULL OR cap NOT BETWEEN 1 AND 4096 THEN RAISE insufficient_privilege; END IF;
 IF parent IS NOT NULL AND NOT EXISTS(SELECT FROM app.messages x JOIN app.room_members h ON h.room_id=x.room_id AND h.user_id=u
   WHERE x.id=parent AND x.room_id=room AND x.seq>=h.joined_seq AND x.state='published')
 THEN RAISE no_data_found; END IF;
 SELECT coalesce(array_agg(DISTINCT x ORDER BY x),'{}') INTO ids FROM unnest(targets) x;
 d:=sha256(convert_to(jsonb_build_array(room,txt,parent,ids)::text,'UTF8'));
 SELECT * INTO prior FROM app.request_receipts WHERE actor_id=u AND operation='message.send' AND idempotency_key=k;
 IF FOUND THEN
  IF prior.request_hash<>d THEN RAISE SQLSTATE 'HS001'; END IF;
  RETURN prior.response;
 END IF;
 IF EXISTS(SELECT FROM unnest(ids) x WHERE NOT EXISTS(SELECT FROM app.room_members h JOIN app.bots b ON b.id=h.bot_id
   WHERE h.room_id=room AND h.bot_id=x AND b.state='active' AND g.constraints->'group_bots' ? x::text)) THEN RAISE insufficient_privilege; END IF;
 IF cardinality(ids)=0 AND txt !~* '@(all|everyone)\M' THEN
  SELECT coalesce(array_agg(b.id ORDER BY b.id),'{}'),count(DISTINCT lower(b.name)) INTO ids,total
  FROM app.room_members h JOIN app.bots b ON b.id=h.bot_id
  WHERE h.room_id=room AND b.state='active' AND lower(b.name)=ANY(regexp_split_to_array(lower(txt),'[[:space:]@,，。！？、]+'));
  IF cardinality(ids)<>total THEN ids:='{}'; END IF;
 END IF;
 INSERT INTO run.dispatch_scopes(tenant_id,consumer,last_human_at) VALUES(t,'runtime',clock_timestamp())
 ON CONFLICT(tenant_id,consumer) DO UPDATE SET last_human_at=excluded.last_human_at;
 IF (SELECT count(*) FROM run.events WHERE tenant_id=t AND consumer='runtime' AND state IN ('ready','claimed','parked'))>=cap
 THEN RAISE SQLSTATE 'HS004'; END IF;
 n:=r.next_message_seq;
 INSERT INTO app.messages(tenant_id,room_id,seq,sender_kind,sender_id,client_key,request_hash,body,state,reply_to_id,wave_epoch,mentions)
 VALUES(t,room,n,'user',u,k,d,txt,'published',parent,r.wave_epoch+1,ids) RETURNING * INTO m;
 v:=app.visible(m,'message.published');
 UPDATE app.rooms SET next_message_seq=n+1,wave_epoch=r.wave_epoch+1,
  wave=jsonb_build_object('retiring',CASE WHEN wave#>>'{current,state}'='open' THEN (wave->'current')||'{"state":"retiring"}' END,
  'current',jsonb_build_object('policy',1,'source',m.id,'source_revision',m.message_revision,'epoch',r.wave_epoch+1,'audience',r.revision,
   'grant',g.id,'grant_revision',g.revision,'round',1,'cursor',0,'published',0,'before',0,'state','open')) WHERE id=room;
 ev:=app.advance_group(room,NULL,'start');
 IF ev IS NULL THEN RAISE insufficient_privilege; END IF;
 SELECT bot_id INTO STRICT first_bot FROM run.events WHERE id=ev;
 result:=jsonb_build_object('version',1,'message_id',m.id,'room_seq',n,'visible_seq',v,'state','accepted',
 'request_id',ev,'status_url','/api/rooms/'||room||'/messages/'||m.id);
 INSERT INTO app.request_receipts(tenant_id,actor_realm,actor_kind,actor_id,operation,idempotency_key,request_hash,http_status,result_ref,expires_at,response,message_id)
 VALUES(t,'customer','user',u,'message.send',k,d,202,first_bot,now()+interval '1 day',result,m.id);
 RETURN result;
END $$;

CREATE OR REPLACE FUNCTION app.public_view(m app.messages) RETURNS jsonb LANGUAGE sql STABLE AS $$
 SELECT jsonb_build_object('id',m.id,'room_id',m.room_id,'room_seq',m.seq,'sender_kind',m.sender_kind,
 'sender_id',m.sender_id,'body',m.body,'state',m.state,'message_revision',m.message_revision,
 'created_at',m.created_at,'reply_to_id',m.reply_to_id)||CASE WHEN m.file_share IS NOT NULL AND m.state='published' THEN jsonb_build_object('file_share',m.file_share) ELSE '{}'::jsonb END
 ||CASE WHEN m.state='published' AND m.reactions<>'[]' THEN jsonb_build_object('reactions',m.reactions) ELSE '{}'::jsonb END
 ||CASE WHEN m.state='published' AND cardinality(m.mentions)>0 THEN jsonb_build_object('mentions',m.mentions) ELSE '{}'::jsonb END
$$;

-- 反应是设置目标状态，重放不做 toggle，不占消息序号。
CREATE FUNCTION app.react(token bytea,room uuid,k text,msg uuid,emoji text,enabled boolean) RETURNS jsonb
 LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,pg_temp AS $$
DECLARE g app.grants:=app.authorize(token,'group.chat',NULL); m app.messages; prior app.request_receipts;
 d bytea:=sha256(convert_to(jsonb_build_array(room,msg,emoji,enabled)::text,'UTF8'));
 item jsonb:=jsonb_build_object('actor',g.principal_id,'emoji',emoji); next_items jsonb; result jsonb;
BEGIN
 IF emoji NOT IN ('👍','❤️','🎉','😂','😮','😢') OR enabled IS NULL THEN RAISE check_violation; END IF;
 SELECT x.* INTO STRICT m FROM app.rooms r JOIN app.messages x ON x.room_id=r.id
 JOIN app.room_members h ON h.room_id=r.id AND h.user_id=g.principal_id AND x.seq>=h.joined_seq
 WHERE x.id=msg AND r.id=room AND r.tenant_id=g.tenant_id AND x.state='published'
 AND 'bot.read'=ANY(g.actions) AND app.personal_room(r,g.principal_id) FOR UPDATE OF r,x;
 SELECT * INTO prior FROM app.request_receipts WHERE actor_id=g.principal_id AND operation='group.react' AND idempotency_key=k;
 IF FOUND THEN
  IF prior.request_hash<>d THEN RAISE SQLSTATE 'HS001'; END IF;
  RETURN prior.response;
 END IF;
 IF enabled IS DISTINCT FROM (m.reactions @> jsonb_build_array(item)) THEN
  IF enabled THEN next_items:=m.reactions||jsonb_build_array(item);
  ELSE SELECT coalesce(jsonb_agg(x),'[]') INTO next_items FROM jsonb_array_elements(m.reactions) x WHERE x<>item;
  END IF;
  UPDATE app.messages SET reactions=next_items,message_revision=message_revision+1 WHERE id=m.id RETURNING * INTO m;
  PERFORM app.visible(m,'message.published');
 END IF;
 result:=app.public_view(m);
 INSERT INTO app.request_receipts(tenant_id,actor_realm,actor_kind,actor_id,operation,idempotency_key,request_hash,http_status,expires_at,response)
 VALUES(g.tenant_id,'customer','user',g.principal_id,'group.react',k,d,200,now()+interval '1 day',result);
 RETURN result;
END $$;
CREATE OR REPLACE FUNCTION app.room_feed(token bytea,room uuid,marker text,seen bigint DEFAULT NULL,after_seq bigint DEFAULT NULL)
 RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,pg_temp AS $$
DECLARE g app.grants:=app.authorize(token,'bot.read',NULL); h app.room_members; s app.visible_streams;
 who bytea; n bigint; high bigint; rows jsonb; start_at bigint;
BEGIN
 SELECT m.* INTO STRICT h FROM app.room_members m JOIN app.rooms r ON r.id=m.room_id

 WHERE r.tenant_id=g.tenant_id AND r.owner_user_id=g.principal_id AND m.user_id=g.principal_id
 AND r.id=room AND m.state='active' AND r.state='active' AND ((r.kind='dm' AND EXISTS(SELECT FROM app.bots b WHERE b.id=r.dm_bot_id AND b.default_dm_id=r.id
    AND b.state IN ('active','paused','archived'))) OR app.personal_room(r,g.principal_id)) FOR SHARE OF r,h;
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
CREATE OR REPLACE FUNCTION app.read_message(token bytea,room uuid,msg uuid) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,pg_temp AS $$
DECLARE g app.grants:=app.authorize(token,'bot.read',NULL); result jsonb;
BEGIN
 SELECT app.public_view(m) INTO STRICT result FROM app.messages m JOIN app.room_members h ON h.room_id=m.room_id
 JOIN app.rooms r ON r.id=h.room_id
 WHERE m.tenant_id=g.tenant_id AND h.user_id=g.principal_id AND h.state='active' AND r.owner_user_id=h.user_id
 AND ((r.kind='dm' AND EXISTS(SELECT FROM app.bots b WHERE b.default_dm_id=r.id AND b.id=r.dm_bot_id AND b.state IN ('active','paused','archived'))) OR app.personal_room(r,g.principal_id)) AND r.state='active' AND m.room_id=room AND m.id=msg AND m.seq>=h.joined_seq FOR SHARE OF r,h,m;
 RETURN result;
END $$;

-- 只取本 Bot 本人域内已发布且仍获准的对话。引用、他人 Main、旧令牌和执行结果均不提供权限。
CREATE FUNCTION app.group_material(turn uuid,a jsonb) RETURNS jsonb LANGUAGE plpgsql
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE m app.messages; refs jsonb; prior jsonb; recent jsonb; late boolean;
BEGIN
 SELECT * INTO STRICT m FROM app.messages WHERE id=(a->>'source')::uuid AND room_id=(a->>'room')::uuid
  AND sender_id=(a->>'owner')::uuid AND state='published';
 IF EXISTS(SELECT FROM app.room_members WHERE room_id=m.room_id AND joined_seq>m.seq) THEN RAISE insufficient_privilege; END IF;
 SELECT EXISTS(SELECT FROM run.tasks WHERE root_id=turn) INTO late;
 IF NOT late THEN
  SELECT coalesce(jsonb_agg(x ORDER BY x.seq),'[]') INTO recent FROM (
   SELECT id,seq,sender_id,left(body,128) AS text,message_revision FROM app.messages
   WHERE room_id=m.room_id AND state='published' AND id<>m.id AND file_share IS NULL ORDER BY seq DESC LIMIT 24 FOR SHARE) x;
  SELECT coalesce(jsonb_agg(x ORDER BY x.id),'[]') INTO prior FROM (
   SELECT y.id,y.room_id,q.id AS question,left(q.body,96) AS input,left(y.body,128) AS answer,y.message_revision
   FROM app.publications p JOIN app.messages y ON y.id=p.message_id JOIN app.messages q ON q.id=y.reply_to_id
   JOIN app.rooms r ON r.id=y.room_id JOIN app.room_members h ON h.room_id=r.id AND h.bot_id=y.sender_id
   JOIN app.room_members u ON u.room_id=r.id AND u.user_id=r.owner_user_id
   JOIN run.history_entries z ON z.session_id=(a->>'session')::uuid AND z.entry_key='input/'||q.id AND z.redacted_at IS NULL
   WHERE y.room_id<>m.room_id AND y.tenant_id=m.tenant_id AND y.sender_id=(a->>'bot')::uuid AND y.sender_kind='bot'
    AND q.sender_id=m.sender_id AND q.room_id=r.id AND r.owner_user_id=m.sender_id AND r.state='active'
    AND h.state='active' AND u.state='active' AND greatest(h.joined_seq,u.joined_seq)<=q.seq
    AND ((r.kind='dm' AND r.dm_bot_id=y.sender_id) OR app.personal_room(r,m.sender_id))
    AND y.state='published' AND q.state='published' AND y.file_share IS NULL AND q.file_share IS NULL
    AND p.permit#>>'{request_source_manifest,session}'=a->>'session'
    AND p.permit#>>'{request_source_manifest,source_revision}'=q.message_revision::text
    AND p.permit#>>'{request_source_manifest,audience}'=r.revision::text
    AND p.permit#>>'{request_source_manifest,grant}'=a->>'grant'
    AND p.permit#>>'{request_source_manifest,revision}'=a->>'revision'
    AND p.permit#>>'{request_source_manifest,security}'=a->>'security'
    AND p.permit#>>'{request_source_manifest,data}'=a->>'data'
    AND p.permit#>>'{request_source_manifest,policy}'=a->>'policy'
    AND z.body#>>'{message,content}'=q.body
   ORDER BY y.id DESC LIMIT 3 FOR SHARE OF q,y,z) x;
 END IF;
 refs:=jsonb_build_array(jsonb_build_array(m.id,m.seq,m.message_revision,m.reply_to_id,NULL));
 RETURN jsonb_build_object('ids',jsonb_build_array(m.id),'refs',refs,'inputs',jsonb_build_array(
   jsonb_build_object('id',m.id,'seq',m.seq,'revision',m.message_revision,'text',m.body,'parent',m.reply_to_id)),
   'recent',recent,'prior',prior,'author',a->'owner','task_index',app.task_index(a));
END $$;

CREATE FUNCTION app.turn_scope(t uuid,root uuid,a jsonb) RETURNS jsonb LANGUAGE plpgsql
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE scope jsonb; r app.rooms;
BEGIN
 IF NOT a ? 'personal_group' THEN RETURN app.dm_scope(t,(a->>'room')::uuid,(a->>'owner')::uuid); END IF;
 scope:=app.group_scope(t,(a->>'room')::uuid,(a->>'owner')::uuid,(a->>'bot')::uuid);
 SELECT * INTO STRICT r FROM app.rooms WHERE id=(a->>'room')::uuid;
 IF NOT EXISTS(SELECT FROM run.tasks WHERE root_id=root AND authority_ref=a AND tenant_id=t) AND
   (r.wave_epoch IS DISTINCT FROM (a->>'epoch')::bigint OR r.wave#>>'{current,state}' IS DISTINCT FROM 'open'
    OR r.wave#>>'{current,event}' IS DISTINCT FROM a->>'turn' OR r.wave#>>'{current,root}' IS DISTINCT FROM root::text)
 THEN RAISE insufficient_privilege; END IF;
 RETURN scope||jsonb_build_object('epoch',a->'epoch','turn',a->'turn');
END $$;


-- 既有工作授权不扩展给同群 Bot。每个成员沿用原聊天 Run、预算、Effect 及回复入口。
CREATE OR REPLACE FUNCTION app.work_allowed(root uuid) RETURNS boolean LANGUAGE sql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
 SELECT EXISTS(SELECT FROM run.root_scopes g JOIN app.grants p ON p.tenant_id=g.tenant_id
 AND p.id=(g.authority_snapshot->>'grant')::uuid WHERE g.id=root AND p.revision=(g.authority_snapshot->>'revision')::bigint
 AND p.revoked_at IS NULL AND p.expires_at>clock_timestamp() AND 'task.work'=ANY(p.actions)
 AND (NOT g.authority_snapshot ? 'personal_group' OR (g.authority_snapshot->>'bot'=p.constraints->>'bot' AND 'task.action'=ANY(p.actions)))
 AND p.constraints->>'work_hash'=g.authority_snapshot->>'source_hash')
$$;
CREATE OR REPLACE FUNCTION app.can_decide(root uuid) RETURNS boolean LANGUAGE sql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
 SELECT EXISTS(SELECT FROM run.root_scopes r JOIN app.grants g ON g.id=(r.authority_snapshot->>'grant')::uuid
  WHERE r.id=root AND r.tenant_id=g.tenant_id AND g.principal_id::text=r.authority_snapshot->>'owner'
   AND g.revision::text=r.authority_snapshot->>'revision' AND g.revoked_at IS NULL AND g.expires_at>clock_timestamp()
   AND 'task.action'=ANY(g.actions) AND (NOT r.authority_snapshot ? 'personal_group' OR r.authority_snapshot->>'bot'=g.constraints->>'bot') AND NOT EXISTS(SELECT FROM run.tasks WHERE root_id=r.id)
   AND app.current_share((r.authority_snapshot->>'room')::uuid,g.id) IS NULL)
$$;
CREATE OR REPLACE FUNCTION app.turn_material(turn uuid,a jsonb) RETURNS jsonb LANGUAGE plpgsql
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE i app.dm_inputs; m app.messages; refs jsonb:='[]'; ids jsonb:='[]'; data jsonb:='[]'; prefix jsonb; current_id uuid;
BEGIN
 IF a ? 'personal_group' THEN RETURN app.group_material(turn,a); END IF;
 IF EXISTS(SELECT FROM app.room_members WHERE room_id=(a->>'room')::uuid AND state='active'
  AND user_id IS DISTINCT FROM (a->>'owner')::uuid AND bot_id IS DISTINCT FROM (a->>'bot')::uuid)
 THEN RAISE insufficient_privilege; END IF;
 current_id:=app.current_share((a->>'room')::uuid,(a->>'grant')::uuid);
 FOR i IN SELECT d.* FROM app.dm_inputs d WHERE d.source_id IN (
  SELECT source_id FROM app.turn_sources WHERE turn_id=turn UNION SELECT source_id FROM app.dm_inputs WHERE origin=turn) ORDER BY room_seq
 LOOP
  SELECT x.* INTO STRICT m FROM app.messages x JOIN run.root_scopes g ON g.id=i.origin AND g.tenant_id=x.tenant_id
   WHERE x.id=i.source_id AND x.room_id=(a->>'room')::uuid AND x.sender_id=(a->>'owner')::uuid AND x.sender_kind='user'
   AND x.seq=i.room_seq AND x.state='published' AND g.authority_snapshot=a-ARRAY['source','source_hash','source_revision']
     ||jsonb_build_object('source',x.id,'source_revision',x.message_revision,'source_hash',encode(sha256(convert_to(x.body,'UTF8')),'hex'))
   AND NOT EXISTS(SELECT FROM app.room_members WHERE room_id=x.room_id AND state='active' AND joined_seq>x.seq)
   AND NOT EXISTS(SELECT FROM run.history_entries WHERE session_id=(a->>'session')::uuid AND entry_key='input/'||x.id
     AND (redacted_at IS NOT NULL OR body#>>'{message,content}'<>x.body))
   FOR SHARE OF x;
  IF i.share_id IS NOT NULL AND i.share_id IS DISTINCT FROM current_id THEN RAISE insufficient_privilege; END IF;
  SELECT jsonb_build_object('id',b.id,'revision',b.message_revision,'text',left(b.body,128),'complete',length(b.body)<=128)
   INTO prefix FROM app.messages b JOIN app.publications p ON p.message_id=b.id
   WHERE b.room_id=m.room_id AND b.reply_to_id=m.id AND b.sender_id=i.bot_id AND b.state='interrupted'
   AND (p.permit->'request_source_manifest')-ARRAY['source','source_revision','source_hash']=a-ARRAY['source','source_revision','source_hash']
   ORDER BY b.seq DESC LIMIT 1 FOR SHARE OF b;
  ids:=ids||to_jsonb(m.id);
  refs:=refs||jsonb_build_array(jsonb_build_array(m.id,m.seq,m.message_revision,m.reply_to_id,i.share_id));
  data:=data||jsonb_strip_nulls(jsonb_build_object('id',m.id,'seq',m.seq,'revision',m.message_revision,'parent',m.reply_to_id,
    'text',m.body,'interrupted',prefix,'attachment',i.share_id));
 END LOOP;
 IF NOT ids ? (a->>'source') THEN RAISE insufficient_privilege; END IF;
 RETURN jsonb_build_object('ids',ids,'refs',refs,'inputs',data,'author',a->'owner','task_index',app.task_index(a));
END $$;
CREATE OR REPLACE FUNCTION app.dm_manifest(root uuid,sid uuid,spec jsonb) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE a jsonb; t uuid; m app.messages; perm jsonb; src text; audience text; fingerprint text; work jsonb:='{}'; w jsonb; history jsonb:='[]'; material jsonb; content text; idx text; extra text; decision boolean; silent boolean:=false; delegates jsonb; candidates jsonb;
 prompt text:=app.frame_prompt();
BEGIN
 SELECT tenant_id,authority_snapshot INTO STRICT t,a FROM run.root_scopes WHERE id=root;
 perm:=app.turn_scope(t,root,a);
 IF perm IS DISTINCT FROM a-ARRAY['source','source_revision','source_hash'] OR sid IS DISTINCT FROM (a->>'session')::uuid
 THEN RAISE insufficient_privilege; END IF;
 SELECT * INTO STRICT m FROM app.messages WHERE tenant_id=t AND id=(a->>'source')::uuid AND room_id=(a->>'room')::uuid
 AND sender_kind='user' AND sender_id=(a->>'owner')::uuid AND state='published' AND message_revision=(a->>'source_revision')::bigint
 AND encode(sha256(convert_to(body,'UTF8')),'hex')=a->>'source_hash' FOR SHARE;
 -- 领取前仅核主体和当前来源，任务改口失效仍由入场后的恢复路径判定。
 IF spec IS NULL AND NOT EXISTS(SELECT FROM run.runs WHERE root_id=root AND session_id=sid AND state='active') THEN
  RETURN jsonb_build_object('request_source_manifest',a,'body',m.body);
 END IF;
 src:=m.id||'/'||m.message_revision;
 audience:=m.room_id||'/'||(a->>'audience');
 material:=app.turn_material(root,a);
 decision:=app.can_decide(root);
 IF decision THEN
  -- 只对已成功、已密封且带动作的原调用恢复当时所见的索引。正文、成员、授权和引用仍按当前事实验证。
  -- 状态竞态逐项目标裁决。不能把另一个同名任务补成候选。
  IF EXISTS(SELECT FROM run.effects x JOIN run.effects y ON y.args_ref->>'model'=x.id::text AND y.root_id=x.root_id
    WHERE x.kind='model' AND x.state='succeeded' AND x.root_id=root AND x.session_id=sid
    AND x.request_id=(spec->>'RequestID')::uuid AND x.args_ref->'spec'=spec AND x.receipt->>'finish'='tool_calls'
    AND y.kind='tool' AND y.action='SendMessage' AND y.state='prepared' AND y.args_ref#>>'{call,Name}'='TaskAction'
    AND ((y.args_ref#>>'{call,Arguments}')::jsonb->'actions')<>'[]') THEN
   material:=jsonb_set(material,'{task_index}',(spec#>>'{Messages,-1,content}')::jsonb->'task_index');
  END IF;
  SELECT coalesce(g.constraints->>'reply_policy'='on_completion',false),
   coalesce((SELECT jsonb_agg(b.id ORDER BY b.id) FROM app.bots b WHERE b.tenant_id=g.tenant_id
     AND b.owner_user_id=g.principal_id AND b.state='active' AND b.id::text<>a->>'bot'
     AND g.constraints->'delegate_bots' ? b.id::text),'[]') INTO STRICT silent,delegates
    FROM app.grants g WHERE g.id=(a->>'grant')::uuid;
  SELECT coalesce(jsonb_agg(x->'id'),'[]') INTO candidates FROM jsonb_array_elements(material#>'{task_index,items}') x
    WHERE material#>>'{task_index,complete}'='true';
  IF delegates<>'[]' THEN material:=material||jsonb_build_object('delegate_bots',delegates); END IF;
  prompt:='Use TaskAction alone for actions. For chat only, stream LF NDJSON: each record has v=1, capability=SendMessage, stream_key=STREAM_KEY. op=open with content_kind=text, then op=append with segment_seq from 1 and text, then op=seal with last_segment_seq and answered input IDs.';
 END IF;
 idx:=jsonb_build_object('task_index',material->'task_index')::text;
 content:=(material-ARRAY['refs','ids'])::text;
 fingerprint:=encode(sha256(convert_to(jsonb_build_array(a,CASE WHEN NOT decision AND app.work_allowed(root) AND NOT EXISTS(SELECT FROM run.tasks WHERE root_id=root AND wait_generation>0) THEN material-'task_index' ELSE material END)::text,'UTF8')),'hex');
 IF spec IS NOT NULL THEN
  work:=app.task_context(root);
  extra:=work->>'context'||chr(10)||idx;
  IF work ? 'resume' OR work ? 'target' AND jsonb_array_length(material->'ids')=1 THEN content:=m.body;
  ELSIF work ? 'target' THEN content:=(material-ARRAY['refs','ids','task_index'])::text; END IF;
  IF spec->>'WindowRef'<>'' THEN
   w:=app.history_window(root,sid);
   IF w IS NULL OR spec->>'WindowRef' IS DISTINCT FROM w->>'digest' OR work ?| ARRAY['work','resume','planning']
    OR spec->>'OutputMode' NOT IN ('publish_complete','publish_frames','context.compact') THEN RAISE insufficient_privilege; END IF;
   history:=(w->'prefix')||(w->'messages');
   fingerprint:=encode(sha256(convert_to(fingerprint||(w->>'digest'),'UTF8')),'hex');
  END IF;
 END IF;
 IF spec IS NOT NULL AND (
 spec->>'Account' IS DISTINCT FROM a->>'account' OR spec->>'Purpose' IS DISTINCT FROM 'dm.reply'
 OR coalesce(spec->>'OutputMode','') NOT IN ('publish_complete','publish_frames','task_act','task_plan','context.compact') OR (spec->>'OutputMode'='task_plan')<>(work ? 'planning') OR (spec->>'OutputMode'='task_act')<>(work ? 'work') OR (work ? 'resume' AND spec->>'OutputMode'<>'publish_complete')
 OR spec->>'SourceSnapshotRef' IS DISTINCT FROM src OR spec->>'RequestSourceManifestRef' IS DISTINCT FROM fingerprint
 OR spec->>'AudienceScopeRef' IS DISTINCT FROM audience OR spec->>'ReleaseManifestRef' IS DISTINCT FROM fingerprint
 OR spec->'InputIDs' IS DISTINCT FROM material->'ids'
 OR CASE WHEN spec->>'OutputMode'='context.compact' THEN
   w IS NULL OR spec->'ToolSpecs' IS DISTINCT FROM 'null'::jsonb
   OR coalesce((spec->>'ClosedPairs')::int,0) NOT BETWEEN 1 AND jsonb_array_length(w->'refs')
   OR spec->'Messages' IS DISTINCT FROM app.archive_input(w,(spec->>'ClosedPairs')::int)||jsonb_build_array(jsonb_build_object('role','user','content',idx))
 WHEN work ? 'planning' THEN
   spec->'Messages' IS DISTINCT FROM jsonb_build_array(jsonb_build_object('role','user','content',m.body))
   OR jsonb_array_length(spec->'ToolSpecs') IS DISTINCT FROM 1 OR spec#>>'{ToolSpecs,0,Name}' IS DISTINCT FROM 'UpdateTaskPlan'
   OR spec#>>'{ToolSpecs,0,Executor}' IS DISTINCT FROM 'runtime' OR spec#>>'{ToolSpecs,0,Version}' IS DISTINCT FROM '1'
 WHEN work ? 'work' THEN
   spec->'Messages' IS DISTINCT FROM jsonb_build_array(jsonb_build_object('role','user','content',m.body))
   OR jsonb_array_length(spec->'ToolSpecs') IS DISTINCT FROM 1 OR spec#>>'{ToolSpecs,0,Name}' IS DISTINCT FROM 'multiply_integers'
   OR spec#>>'{ToolSpecs,0,Executor}' IS DISTINCT FROM 'runtime'
 WHEN spec->>'OutputMode'='publish_frames' THEN
    CASE WHEN decision THEN jsonb_array_length(spec->'ToolSpecs') IS DISTINCT FROM 1
       OR spec#>>'{ToolSpecs,0,Name}' IS DISTINCT FROM 'TaskAction'
       OR spec#>>'{ToolSpecs,0,Target}' IS DISTINCT FROM audience
       OR spec#>>'{ToolSpecs,0,Executor}' IS DISTINCT FROM 'product'
    ELSE spec->'ToolSpecs' IS DISTINCT FROM 'null'::jsonb END OR spec->>'ResponseSchema' IS DISTINCT FROM replace(spec->>'RequestID','-','')
    OR spec->'Messages' IS DISTINCT FROM history||jsonb_build_array(jsonb_build_object('role','system','content',
      replace(prompt,'STREAM_KEY',spec->>'ResponseSchema')),jsonb_build_object('role','user','content',content))
 ELSE spec->'Messages' IS DISTINCT FROM history||CASE WHEN work ? 'resume' OR work ? 'target' THEN
 jsonb_build_array(jsonb_build_object('role','user','content',content),jsonb_build_object('role','user','content',extra))
 ELSE jsonb_build_array(jsonb_build_object('role','user','content',content)) END
 OR jsonb_array_length(spec->'ToolSpecs') IS DISTINCT FROM 1 OR spec#>>'{ToolSpecs,0,Name}' IS DISTINCT FROM (CASE WHEN decision THEN 'TaskAction' ELSE 'SendMessage' END)
 OR spec#>>'{ToolSpecs,0,Target}' IS DISTINCT FROM audience OR spec#>>'{ToolSpecs,0,Executor}' IS DISTINCT FROM 'product' END)
 THEN RAISE insufficient_privilege; END IF;
 IF spec->>'OutputMode'='publish_complete' AND EXISTS(
  SELECT FROM run.effects WHERE root_id=root AND args_ref#>>'{spec,OutputMode}'='publish_frames')
 AND NOT EXISTS(SELECT FROM run.effects f JOIN run.effects parent ON parent.id=(f.args_ref->>'model')::uuid
 WHERE f.root_id=root AND f.kind='product' AND f.receipt->>'reason'='need_tools' AND parent.state='succeeded'
 AND EXISTS(SELECT FROM app.grants WHERE id=(a->>'grant')::uuid AND 'dm.act'=ANY(actions))
 AND parent.receipt->>'act'='true' AND parent.receipt->>'finish'='stop')
 THEN RAISE insufficient_privilege; END IF;
 RETURN jsonb_build_object('decision',decision,'silent',silent,'delegates',delegates,'candidates',candidates)||
 CASE WHEN spec IS NULL THEN jsonb_build_object('index_text',idx,'turn_text',content,'batch_text',
  (material-ARRAY['refs','ids','task_index'])::text) ELSE '{}'::jsonb END||
 jsonb_build_object('sources',material->'ids','source_refs',material->'refs','read_scope',src,'audience_scope',audience,'request_source_manifest',a,
 'release_manifest',fingerprint,'body',m.body,'prompt',prompt,'file_share',app.current_share(m.room_id,(a->>'grant')::uuid),'act',EXISTS(SELECT FROM app.grants WHERE id=(a->>'grant')::uuid AND 'dm.act'=ANY(actions)));
END $$;
CREATE OR REPLACE FUNCTION app.verify_turn(root uuid,sid uuid,spec jsonb) RETURNS void LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE r run.root_scopes; auth jsonb; material jsonb;
BEGIN
 SELECT * INTO STRICT r FROM run.root_scopes WHERE id=root;
 auth:=r.authority_snapshot;
 IF auth->>'session' IS DISTINCT FROM sid::text OR app.turn_scope(r.tenant_id,root,auth)
   IS DISTINCT FROM auth-ARRAY['source','source_revision','source_hash'] OR NOT EXISTS(
   SELECT FROM app.grants WHERE id=(auth->>'grant')::uuid AND 'task.action'=ANY(actions))
 THEN RAISE insufficient_privilege; END IF;
 material:=app.turn_material(root,auth);
 IF material->'ids' IS DISTINCT FROM spec->'InputIDs' THEN RAISE insufficient_privilege; END IF;
END $$;
CREATE OR REPLACE FUNCTION app.publish(a run.runs,req uuid,cid text,txt text,worker uuid,expected bigint)
 RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE f run.effects; m run.effects; permit jsonb; room uuid; n bigint; v bigint; msg app.messages;
 result jsonb; args jsonb; src uuid; attachment uuid; target run.tasks; answered jsonb; change_id uuid; batch jsonb; quiet boolean:=false;
BEGIN
 SELECT * INTO STRICT m FROM run.effects WHERE root_id=a.root_id AND session_id=a.session_id AND request_id=req
 AND tenant_id=a.tenant_id AND kind='model' AND state='succeeded' AND receipt->>'finish'='tool_calls';
 SELECT * INTO STRICT f FROM run.effects WHERE root_id=a.root_id AND session_id=a.session_id AND request_id=req
 AND tenant_id=a.tenant_id AND call_id=cid AND kind='tool' AND executor='product' AND action='SendMessage'
 AND args_ref->>'model'=m.id::text FOR UPDATE;
 IF f.state='succeeded' THEN RETURN run.send_receipt(a.id,worker,a.claim_generation,req,cid); END IF;
 permit:=app.dm_manifest(a.root_id,a.session_id,m.args_ref->'spec')-'body';
 room:=(permit#>>'{request_source_manifest,room}')::uuid;
 src:=(permit#>>'{request_source_manifest,source}')::uuid;
 answered:=permit->'sources';
 IF txt IS NULL OR NOT (f.args_ref#>>'{call,Arguments}' IS JSON OBJECT WITH UNIQUE KEYS) THEN RAISE check_violation; END IF;
 args:=(f.args_ref#>>'{call,Arguments}')::jsonb;
 IF f.args_ref#>>'{call,Name}'='TaskAction' THEN
  IF txt IS DISTINCT FROM args->>'reply' OR NOT app.can_decide(a.root_id) THEN RAISE check_violation; END IF;
  IF args->'actions'<>'[]' THEN
   batch:=app.submit_actions(a,m,permit,args);
   txt:=batch->>'reply';
   -- 分项失败时只发送服务端状态，其他问题保留为未答。
   IF batch->>'confirmed'='false' AND jsonb_array_length(answered)>1 THEN
    SELECT jsonb_agg(x ORDER BY ord) INTO answered FROM jsonb_array_elements(answered) WITH ORDINALITY v(x,ord)
     WHERE EXISTS(SELECT FROM jsonb_array_elements(batch->'items') i WHERE i->'source'=x);
   END IF;
   quiet:=(batch->>'silent')::boolean;
  END IF;
 ELSE
 IF jsonb_array_length(answered)>1 THEN
  IF jsonb_typeof(args->'answered') IS DISTINCT FROM 'array' OR jsonb_array_length(args->'answered')=0
   OR NOT answered @> (args->'answered') OR (SELECT count(DISTINCT id) FROM jsonb_array_elements_text(args->'answered') id)<>jsonb_array_length(args->'answered')
  THEN RAISE insufficient_privilege; END IF;
  answered:=args->'answered';
  args:=args-'answered';
  IF args ? 'amend' THEN
   change_id:=(args->>'amend_source')::uuid;
   IF (args->>'amend')::boolean IS DISTINCT FROM (change_id IS NOT NULL)
    OR change_id IS NOT NULL AND NOT answered ? change_id::text THEN RAISE insufficient_privilege; END IF;
   args:=args-'amend_source';
  END IF;
 ELSE change_id:=src;
 END IF;
 IF args ? 'attachment' THEN
  attachment:=(args->>'attachment')::uuid;
  IF attachment IS NOT NULL AND (permit->>'file_share' IS DISTINCT FROM attachment::text
   OR m.args_ref#>>'{spec,ToolSpecs,0,InputSchema}' IS NULL
   OR (m.args_ref#>>'{spec,ToolSpecs,0,InputSchema}')::jsonb#>>'{properties,attachment,enum,0}' IS DISTINCT FROM attachment::text)
  THEN RAISE insufficient_privilege; END IF;
  args:=args-'attachment';
 END IF;
 IF args ? 'amend' THEN
  target:=app.work_target(a.root_id);
  IF target.id IS NULL OR jsonb_typeof(args->'amend') IS DISTINCT FROM 'boolean' THEN RAISE insufficient_privilege; END IF;
  IF args->'amend'='true' THEN
   PERFORM run.apply_task_input(a,target.id,change_id,(target.checkpoint->>'constraint_revision')::bigint);
  END IF;
  args:=args-'amend';
 END IF;
 IF args IS DISTINCT FROM jsonb_build_object('body',txt) THEN RAISE check_violation; END IF;
 END IF;
 IF txt IS NULL OR btrim(txt)='' OR octet_length(txt)>32768 THEN RAISE check_violation; END IF;
 IF f.state<>'prepared' OR f.revision IS DISTINCT FROM expected OR f.cancel_requested_at IS NOT NULL
 OR f.dispatch_generation<>0 OR f.dispatch_evidence->>'reconciliation_only' IS DISTINCT FROM 'false'
 THEN RAISE SQLSTATE 'HS003'; END IF;
 UPDATE run.effects SET state='dispatching',dispatch_owner=worker,dispatch_until=least(a.claim_until,clock_timestamp()+interval '5 seconds'),
 dispatch_generation=dispatch_generation+1,revision=revision+1,
 dispatch_evidence=jsonb_set(dispatch_evidence,'{events}',jsonb_build_array(jsonb_build_object(
 'phase','authorized','generation',1,'run',a.id,'at',clock_timestamp()))) WHERE id=f.id;
 IF permit->'request_source_manifest' ? 'personal_group' AND a.task_id IS NULL AND batch IS NULL
    AND txt ~ '^[[:space:]（(]*[Pp][Aa][Ss][Ss][[:space:]）。.)]*$' THEN
  result:=jsonb_build_object('schema_version',1,'answered',answered,'silent',true,'pass',true);
 ELSIF quiet THEN
  result:=jsonb_build_object('schema_version',1,'answered',answered,'silent',true,'policy','on_completion','items',batch->'items');
 ELSE
 UPDATE app.rooms SET next_message_seq=next_message_seq+1 WHERE id=room RETURNING next_message_seq-1 INTO STRICT n;
 INSERT INTO app.messages(tenant_id,room_id,seq,sender_kind,sender_id,client_key,request_hash,body,state,effect_id,originating_run_id,reply_to_id,file_share)
 VALUES(a.tenant_id,room,n,'bot',(permit#>>'{request_source_manifest,bot}')::uuid,f.operation_key,decode(f.intent_hash,'hex'),
 txt,'published',f.id,f.originating_run_id,src,attachment) RETURNING * INTO msg;
 v:=app.visible(msg,'message.published');
 result:=jsonb_build_object('schema_version',1,'answered',answered,'message_id',msg.id,'room_seq',n,'visible_seq',v,'message_revision',msg.message_revision)||CASE WHEN attachment IS NULL THEN '{}'::jsonb ELSE jsonb_build_object('file_share',attachment) END;
 IF batch IS NOT NULL THEN result:=result||jsonb_build_object('items',batch->'items'); END IF;
 INSERT INTO app.publications(tenant_id,room_id,message_id,effect_id,model_id,stream_key,permit,receipts)
 VALUES(a.tenant_id,room,msg.id,f.id,m.id,f.operation_key,permit||jsonb_build_object('publication_effect_id',f.id,
 'initiating_request_id',req,'model_request_id',req),result);
 END IF;
 PERFORM app.open_action_plan((item->>'task_id')::uuid) FROM jsonb_array_elements(batch->'items') item
  WHERE item->>'status'='accepted';
 UPDATE run.effects SET state='succeeded',dispatch_owner=NULL,dispatch_until=NULL,receipt=result,revision=revision+1
 WHERE id=f.id AND state='dispatching' AND dispatch_owner=worker AND dispatch_generation=1
 AND revision=expected+1 AND dispatch_until>clock_timestamp() AND cancel_requested_at IS NULL;
 IF NOT FOUND THEN RAISE SQLSTATE 'HS003'; END IF;
 IF change_id IS NOT NULL THEN
  UPDATE app.dm_inputs i SET action_id=e.id FROM run.events e WHERE e.kind='requirements_changed'
   AND e.source='task' AND e.tenant_id=i.tenant_id AND i.source_id=change_id AND e.dedupe_key=change_id::text;
 END IF;
 RETURN result;
END $$;

-- 失败不冒充 Pass。终态只收束当前根，放弃陈旧占位，未知效果交原回执核查。
CREATE FUNCTION app.reap_groups() RETURNS void LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE r app.rooms;
BEGIN
 FOR r IN SELECT q.* FROM app.rooms q JOIN run.events e ON e.id=(q.wave#>>'{current,event}')::uuid
  WHERE q.kind='group' AND q.wave#>>'{current,state}'='open' AND (e.state='dead' OR
    e.state='done' AND NOT EXISTS(SELECT FROM run.runs s WHERE s.root_id=e.root_id AND s.state='active' AND s.claim_until>clock_timestamp()))
  LIMIT 16 FOR UPDATE OF q SKIP LOCKED LOOP
  PERFORM app.advance_group(r.id,(r.wave#>>'{current,root}')::uuid,'failed');
 END LOOP;
 UPDATE app.rooms r SET wave=wave-'retiring' WHERE kind='group' AND wave#>>'{retiring,state}'='retiring' AND
  NOT EXISTS(SELECT FROM run.events e WHERE e.id=(r.wave#>>'{retiring,event}')::uuid AND e.state IN ('ready','claimed','parked'))
  AND NOT EXISTS(SELECT FROM run.runs s WHERE s.root_id=(r.wave#>>'{retiring,root}')::uuid AND s.state='active');
END $$;
REVOKE EXECUTE ON FUNCTION app.personal_member(),app.personal_room(app.rooms,uuid),app.create_group(bytea,text,text,uuid[]),
 app.group_scope(uuid,uuid,uuid,uuid),app.advance_group(uuid,uuid,text),app.accept_message(bytea,uuid,text,text,text,int,uuid,uuid[]),
 app.react(bytea,uuid,text,uuid,text,boolean),app.group_material(uuid,jsonb),app.turn_scope(uuid,uuid,jsonb),app.reap_groups() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.create_group(bytea,text,text,uuid[]),app.accept_message(bytea,uuid,text,text,text,int,uuid,uuid[]),
 app.react(bytea,uuid,text,uuid,text,boolean),app.reap_groups() TO hisuda_api;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.write_fact(s run.sessions, rid uuid, root uuid, ev uuid, k text, payload jsonb)
 RETURNS bigint LANGUAGE plpgsql SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE parent uuid; kind text:=payload->>'kind'; head bigint;
 req uuid:=(payload->>'request')::uuid; callkey text:=payload->>'call'; wm jsonb; field text; ids jsonb;
BEGIN
 wm:=s.input_watermarks;
 IF kind='user_input' THEN
  -- 群成员事件有独立去重键。同一 Main 多轮仅记录一次原始输入。
  IF ev IS NOT NULL AND k='input/'||(payload->>'input')||'/'||ev
   AND EXISTS(SELECT FROM run.root_scopes g WHERE g.id=root AND g.origin_event_id=ev
    AND g.authority_snapshot->>'turn'=ev::text AND g.authority_snapshot->>'source'=payload->>'input'
    AND g.authority_snapshot->>'session'=s.id::text) THEN
   k:='input/'||(payload->>'input');
   IF EXISTS(SELECT FROM run.history_entries h WHERE h.session_id=s.id AND h.entry_key=k AND h.redacted_at IS NULL AND h.body=payload)
    THEN RETURN s.next_seq; END IF;
  END IF;
  IF k IS DISTINCT FROM 'input/'||(payload->>'input') OR payload->>'mode' NOT IN ('direct','steer','follow')
  OR length(payload->>'input') NOT BETWEEN 1 AND 128 OR octet_length(payload->'message'->>'content') NOT BETWEEN 1 AND 1024
  THEN RAISE check_violation; END IF;
  wm:=jsonb_set(wm,'{received}',to_jsonb((wm->>'received')::bigint+1));
 ELSIF kind='control' THEN
  ids:=payload->'inputs'; field:='projected';
  IF jsonb_typeof(ids) IS DISTINCT FROM 'array' OR jsonb_array_length(ids)=0 OR EXISTS(
   SELECT FROM jsonb_array_elements_text(ids) x WHERE NOT EXISTS(SELECT FROM run.history_entries h
   WHERE h.session_id=s.id AND h.entry_key='input/'||x AND h.entry_kind='user_input')) THEN RAISE check_violation; END IF;
 ELSE
  SELECT id,body->'inputs' INTO STRICT parent,ids FROM run.history_entries
   WHERE session_id=s.id AND request_id=req AND entry_kind='control';
  IF kind='model_response' AND payload->>'state'='completed' THEN
   -- 私聊模型结束不等于已答。帧只认最终发布，工具路径由 send_message 核销。
   IF s.scope_ref->>'purpose'='personal' THEN
    SELECT coalesce(receipt#>'{frames,seal,answered}',
     CASE WHEN jsonb_array_length(args_ref->'sources')=1 THEN args_ref->'sources' ELSE '[]'::jsonb END) INTO ids
     FROM run.effects f WHERE f.root_id=root AND f.request_id=req AND f.session_id=s.id AND f.kind='product'
     AND state='succeeded' AND action='SendMessage' AND receipt->>'message_id' IS NOT NULL;
    IF FOUND AND jsonb_array_length(ids)>0 THEN field:='processed'; END IF;
   ELSE field:='processed'; END IF;
  END IF;
  IF kind='tool_result' THEN
   SELECT id INTO STRICT parent FROM run.history_entries WHERE session_id=s.id AND request_id=req
    AND entry_kind='tool_call' AND call_id=callkey;
  END IF;
 END IF;
 IF field IS NOT NULL THEN
  wm:=jsonb_set(wm,ARRAY[field],(SELECT jsonb_agg(DISTINCT x ORDER BY x) FROM jsonb_array_elements((wm->field)||ids) x));
 END IF;
 INSERT INTO run.history_entries(tenant_id,session_id,seq,entry_key,parent_entry_id,entry_kind,request_id,call_id,body,body_hash,root_id,run_id,source_event_id)
 VALUES(s.tenant_id,s.id,s.next_seq,k,parent,kind,req,callkey,payload,encode(sha256(convert_to(payload::text,'UTF8')),'hex'),root,rid,ev);
 UPDATE run.sessions SET revision=revision+1,next_seq=next_seq+1,updated_at=clock_timestamp(),
 input_watermarks=wm,context_projection=jsonb_build_object('schema_version',1,'through_seq',s.next_seq)
 WHERE id=s.id RETURNING next_seq INTO head;
 RETURN head;
END $$;
CREATE OR REPLACE FUNCTION run.admit_dm(ev uuid,worker uuid,gen bigint,account text)
 RETURNS TABLE(rid uuid,root uuid,run_gen bigint,head bigint,sid uuid,manifest jsonb)
 LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE e run.events; s run.sessions; a run.runs; t run.tasks; f run.effects; extra uuid; q run.events;
BEGIN
 SELECT * INTO STRICT e FROM run.events WHERE id=ev AND source='dm' AND consumer='runtime' AND state='claimed'
 AND claim_owner=worker AND claim_generation=gen AND claim_until>clock_timestamp();
 s:=run.input_session(ev);
 BEGIN
  manifest:=app.dm_manifest(e.root_id,s.id,NULL);
  IF manifest#>>'{request_source_manifest,account}' IS DISTINCT FROM account
  OR e.kind<>'task_resume' AND ((manifest#>>'{request_source_manifest,source}')||coalesce('/'||(manifest#>>'{request_source_manifest,turn}'),'') IS DISTINCT FROM e.dedupe_key
  OR manifest->>'body' IS DISTINCT FROM e.payload#>>'{input,message,content}') THEN RAISE insufficient_privilege; END IF;
 EXCEPTION WHEN insufficient_privilege OR no_data_found THEN
  UPDATE run.events SET state='dead',last_error='dm_authority_changed',claim_owner=NULL,claim_until=NULL
   WHERE id=ev AND state='claimed' AND claim_owner=worker AND claim_generation=gen AND claim_until>clock_timestamp();
  UPDATE run.tasks SET state='cancelled',cancel_epoch=cancel_epoch+1,revision=revision+1,updated_at=clock_timestamp()
  WHERE id=e.task_id AND state='ready';
  RETURN;
 END;
 IF e.kind='task_resume' THEN
  SELECT * INTO STRICT t FROM run.tasks WHERE id=e.task_id AND root_id=e.root_id;
  IF t.pause_requested_at IS NOT NULL OR app.pending_input(t) THEN
   UPDATE run.events SET state='ready',claim_owner=NULL,claim_until=NULL,available_at=clock_timestamp()+interval '250 ms',
    last_error='input_pending' WHERE id=ev AND claim_owner=worker AND claim_generation=gen;
   RETURN;
  END IF;
 END IF;
 sid:=s.id;
 SELECT x.* INTO STRICT rid,root,run_gen,head FROM run.admit(ev,worker,gen,s.next_seq,NULL,0,NULL) x;
 SELECT * INTO STRICT a FROM run.runs WHERE id=rid;
 IF e.kind='task_resume' THEN
  UPDATE run.tasks SET state='running',wait_spec=CASE WHEN wait_generation<>0 THEN wait_spec END,checkpoint=checkpoint||jsonb_build_object('observation_through',observation_seq-1,
    'through_seq',s.next_seq-1,'input_watermarks',s.input_watermarks),revision=revision+1,updated_at=clock_timestamp()
   WHERE id=e.task_id AND root_id=a.root_id AND session_id=s.id AND state='ready' AND pause_requested_at IS NULL
   AND wait_generation=(e.payload->>'generation')::bigint AND deadline>clock_timestamp() RETURNING * INTO STRICT t;
  UPDATE run.runs SET task_id=t.id WHERE id=a.id;
 ELSIF app.work_allowed(a.root_id) AND NOT app.can_decide(a.root_id) AND NOT app.plan_allowed(a.root_id) THEN
  t:=run.ensure_work(a);
 END IF;
 IF e.payload ? 'approval' THEN
  SELECT * INTO STRICT f FROM run.effects WHERE task_id=t.id AND current_approval_id=(e.payload->>'approval')::uuid
   AND state='prepared' AND id=(t.wait_spec->>'effect')::uuid FOR UPDATE;
  IF e.payload->>'decision'='denied' THEN
   UPDATE run.effects SET state='cancelled',receipt='{"schema_version":1,"proof":"unsent","reason":"denied"}',
    revision=revision+1 WHERE id=f.id;
   PERFORM run.write_fact(s,rid,t.root_id,NULL,'tool_result/'||replace(f.request_id::text,'-','')||'/'||f.call_id,
    jsonb_build_object('kind','tool_result','call',f.call_id,'request',replace(f.request_id::text,'-',''),
     'message',jsonb_build_object('role','tool','tool_call_id',f.call_id,'content','{"status":"Denied","code":"approval_denied"}')));
   PERFORM run.step_lease(rid,worker,run_gen,'cancelled');
   RETURN;
  END IF;
  UPDATE run.tasks SET wait_spec=NULL WHERE id=t.id;
  manifest:=app.dm_manifest(a.root_id,a.session_id,NULL)||jsonb_build_object('work',true,'approved_call',f.args_ref->'call',
    'approved_request',replace(f.request_id::text,'-',''));
  RETURN NEXT; RETURN;
 END IF;
 IF e.kind='input' AND NOT manifest->'request_source_manifest' ? 'personal_group' THEN
  FOREACH extra IN ARRAY app.bind_turn(a.root_id) LOOP
   SELECT * INTO STRICT q FROM run.events WHERE id=extra AND tenant_id=a.tenant_id AND bot_id=s.bot_id AND state='done';
   SELECT * INTO STRICT s FROM run.sessions WHERE id=a.session_id AND next_seq=head;
   -- 新增输入仍属原受理事件。历史条目归本轮，跨根关系由 turn_sources 保存。
   head:=run.write_fact(s,rid,a.root_id,NULL,'input/'||q.dedupe_key,q.payload->'input');
   UPDATE run.runs SET event_refs=array_append(event_refs,extra) WHERE id=rid;
  END LOOP;
 END IF;
 BEGIN
  manifest:=app.dm_manifest(a.root_id,a.session_id,NULL)||app.task_context(a.root_id);
 EXCEPTION WHEN no_data_found OR insufficient_privilege THEN
  PERFORM run.step_lease(rid,worker,run_gen,'failed');
  RETURN;
 END;
 RETURN NEXT;
END $$;

SET LOCAL ROLE hisuda_owner;
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;
-- +goose StatementEnd

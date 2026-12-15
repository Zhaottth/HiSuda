-- +goose Up
-- +goose StatementBegin
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.schema_ready() RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,pg_temp AS $$
 SELECT (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS NOT DISTINCT FROM ARRAY[0,1,2,3,4,5,6,7,8,9,10,11,12,13,14]::bigint[]
$$;
SET LOCAL ROLE hisuda_owner;
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;
ALTER TABLE app.tenant_members ADD primary_bot_id uuid, ADD reduce_motion boolean NOT NULL DEFAULT false,
 ADD FOREIGN KEY(tenant_id,primary_bot_id) REFERENCES app.bots(tenant_id,id);
ALTER TABLE app.request_receipts ALTER result_ref DROP NOT NULL,DROP CONSTRAINT request_receipts_check,
 ADD CHECK(response IS NOT NULL AND (
 (operation='chat.preferences' AND http_status=200 AND message_id IS NULL AND result_ref IS NULL) OR
 (result_ref IS NOT NULL AND (
 (message_id IS NULL AND ((operation='bot.create' AND http_status=201) OR
 (operation IN ('bot.rename','bot.rename_queued','bot.probe_cancel') AND http_status=200)
 OR (operation='bot.probe' AND http_status=202))) OR
 (operation='message.send' AND http_status=202 AND message_id IS NOT NULL)))));
CREATE FUNCTION app.preferences(token bytea,k text,expected bigint,target uuid,reduced boolean) RETURNS jsonb
 LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,pg_temp AS $$
DECLARE g app.grants; m app.tenant_members; prior app.request_receipts; result jsonb;
 d bytea:=sha256(convert_to(jsonb_build_array(expected,target,reduced)::text,'UTF8'));
BEGIN
 -- Serialize a member's edits across logins before authorize takes its shared row lock.
 IF k IS NOT NULL THEN
  PERFORM pg_advisory_xact_lock(hashtextextended(a.tenant_id::text||a.user_id::text,108))
   FROM app.auth_sessions a WHERE a.token_hash=token;
 END IF;
 g:=app.authorize(token,'bot.read',target);
 SELECT * INTO STRICT m FROM app.tenant_members WHERE tenant_id=g.tenant_id AND user_id=g.principal_id;
 IF k IS NOT NULL THEN
  IF num_nonnulls(target,reduced)<>1 OR expected IS NULL THEN RAISE check_violation; END IF;
  SELECT * INTO prior FROM app.request_receipts WHERE actor_id=m.user_id AND operation='chat.preferences' AND idempotency_key=k;
  IF FOUND THEN
   IF prior.request_hash<>d THEN RAISE SQLSTATE 'HS001'; END IF;
   RETURN prior.response;
  END IF;
  UPDATE app.tenant_members SET primary_bot_id=coalesce(target,primary_bot_id),reduce_motion=coalesce(reduced,reduce_motion),
   revision=revision+1,updated_at=clock_timestamp()
   WHERE user_id=m.user_id AND tenant_id=m.tenant_id AND revision=expected RETURNING * INTO m;
  IF NOT FOUND THEN RAISE SQLSTATE 'HS001'; END IF;
 END IF;
 IF m.primary_bot_id IS NOT NULL AND NOT EXISTS(SELECT FROM app.bots b JOIN app.rooms r ON b.default_dm_id=r.id
  JOIN app.room_members h ON h.room_id=r.id AND h.user_id=m.user_id AND h.state='active'
  WHERE b.id=m.primary_bot_id AND b.owner_user_id=m.user_id AND b.state='active' AND r.state='active')
 THEN m.primary_bot_id:=NULL; END IF;
 result:=jsonb_build_object('version',m.revision,'primary_bot_id',m.primary_bot_id,'reduce_motion',m.reduce_motion);
 IF k IS NOT NULL THEN
 INSERT INTO app.request_receipts(tenant_id,actor_realm,actor_kind,actor_id,operation,idempotency_key,request_hash,
 http_status,expires_at,response) VALUES(m.tenant_id,'customer','user',m.user_id,'chat.preferences',k,d,200,now()+interval '1 day',result);
 END IF;
 RETURN result;
END $$;
GRANT EXECUTE ON FUNCTION app.preferences(bytea,text,bigint,uuid,boolean) TO hisuda_api;
DROP FUNCTION app.accept_message(bytea,uuid,text,text,text,int);
CREATE OR REPLACE FUNCTION app.accept_message(token bytea,room uuid,k text,txt text,account text,cap int,parent uuid) RETURNS jsonb
 LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE g app.grants:=app.authorize(token,'message.send',NULL); t uuid:=g.tenant_id; u uuid:=g.principal_id;
 auth jsonb; prior app.request_receipts; m app.messages; v bigint; n bigint; ev uuid:=uuidv7(); root uuid;
 d bytea:=sha256(convert_to((CASE WHEN parent IS NULL THEN jsonb_build_array(room,txt) ELSE jsonb_build_array(room,txt,parent) END)::text,'UTF8')); data jsonb; result jsonb;
BEGIN
 IF txt IS NULL OR btrim(txt)='' OR octet_length(txt)>1024 OR cap IS NULL OR cap NOT BETWEEN 1 AND 4096 THEN RAISE check_violation; END IF;
 auth:=app.dm_scope(t,room,u);
 IF parent IS NOT NULL THEN
  PERFORM FROM app.messages x JOIN app.room_members h ON h.room_id=x.room_id AND h.user_id=u
   WHERE x.tenant_id=t AND x.room_id=room AND x.id=parent AND x.seq>=h.joined_seq AND x.state='published' FOR SHARE OF x;
  IF NOT FOUND THEN RAISE no_data_found; END IF;
 END IF;
 SELECT * INTO prior FROM app.request_receipts WHERE actor_id=u AND operation='message.send' AND idempotency_key=k;
 IF FOUND THEN
  IF prior.request_hash<>d THEN RAISE SQLSTATE 'HS001'; END IF;
  RETURN prior.response;
 END IF;
 IF auth->>'account' IS DISTINCT FROM account THEN RAISE insufficient_privilege; END IF;
 INSERT INTO run.dispatch_scopes(tenant_id,consumer,last_human_at) VALUES(t,'runtime',clock_timestamp())
 ON CONFLICT(tenant_id,consumer) DO UPDATE SET last_human_at=excluded.last_human_at;
 IF (SELECT count(*) FROM run.events WHERE tenant_id=t AND consumer='runtime' AND state IN ('ready','claimed','parked'))>=cap
 THEN RAISE SQLSTATE 'HS004'; END IF;
 UPDATE app.rooms SET next_message_seq=next_message_seq+1 WHERE id=room RETURNING next_message_seq-1 INTO STRICT n;
 INSERT INTO app.messages(tenant_id,room_id,seq,sender_kind,sender_id,client_key,request_hash,body,state,reply_to_id)
 VALUES(t,room,n,'user',u,k,d,txt,'published',parent) RETURNING * INTO m;
 v:=app.visible(m,'message.published');
 auth:=auth||jsonb_build_object('source',m.id,'source_revision',m.message_revision,'source_hash',encode(sha256(convert_to(txt,'UTF8')),'hex'));
 INSERT INTO run.root_scopes(tenant_id,origin_event_id,authority_snapshot,token_limit,cost_limit_micro,deadline)
 VALUES(t,ev,auth,4096,(auth->>'cost')::bigint,least(g.expires_at,clock_timestamp()+interval '1 hour')) RETURNING id INTO root;
 data:=jsonb_build_object('schema_version',1,'input',jsonb_build_object('kind','user_input','input',m.id,'mode','direct',
 'message',jsonb_build_object('role','user','content',txt)));
 INSERT INTO run.events(id,tenant_id,consumer,source,kind,dedupe_key,payload_hash,payload,root_id,bot_tenant_id,bot_id)
 VALUES(ev,t,'runtime','dm','input',m.id::text,encode(sha256(convert_to(data::text,'UTF8')),'hex'),data,root,t,(auth->>'bot')::uuid);
 result:=jsonb_build_object('version',1,'message_id',m.id,'room_seq',n,'visible_seq',v,'state','accepted',
 'request_id',ev,'status_url','/api/rooms/'||room||'/messages/'||m.id);
 INSERT INTO app.request_receipts(tenant_id,actor_realm,actor_kind,actor_id,operation,idempotency_key,request_hash,http_status,result_ref,expires_at,response,message_id)
 VALUES(t,'customer','user',u,'message.send',k,d,202,(auth->>'bot')::uuid,now()+interval '1 day',result,m.id);
 PERFORM pg_notify('hisuda_ready','');
 RETURN result;
END $$;
GRANT EXECUTE ON FUNCTION app.accept_message(bytea,uuid,text,text,text,int,uuid) TO hisuda_api;
DROP FUNCTION app.room_feed(bytea,uuid,text,bigint);
CREATE OR REPLACE FUNCTION app.room_feed(token bytea,room uuid,marker text,seen bigint DEFAULT NULL,after_seq bigint DEFAULT NULL)
 RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,pg_temp AS $$
DECLARE g app.grants:=app.authorize(token,'bot.read',NULL); h app.room_members; s app.visible_streams;
 who bytea; n bigint; high bigint; rows jsonb; start_at bigint;
BEGIN
 SELECT m.* INTO STRICT h FROM app.room_members m JOIN app.rooms r ON r.id=m.room_id
 JOIN app.bots b ON b.id=r.dm_bot_id AND b.default_dm_id=r.id
 WHERE r.tenant_id=g.tenant_id AND r.owner_user_id=g.principal_id AND m.user_id=g.principal_id
 AND r.id=room AND m.state='active' AND r.state='active' AND b.state='active' FOR SHARE OF r,b;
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
  RETURN jsonb_build_object('room_id',room,'room_watermark',(SELECT next_message_seq-1 FROM app.rooms WHERE id=room),'messages',rows,'cursor',app.dm_cursor(s,who,high),'visible_seq',high,'last_read_seq',h.last_read_seq);
 END IF;
 SELECT coalesce(jsonb_agg(jsonb_build_object('id',app.dm_cursor(s,who,x.seq),'seq',x.seq,
 'event',CASE WHEN x.allowed THEN x.event_type ELSE 'cursor' END,
 'data',CASE WHEN x.allowed THEN x.payload ELSE '{}'::jsonb END) ORDER BY x.seq),'[]') INTO rows
 FROM (SELECT e.*,m.seq>=h.joined_seq AND e.redacted_at IS NULL AS allowed FROM app.visible_events e
 JOIN app.messages m ON m.id=e.event_key WHERE e.stream_id=room AND e.seq>n AND e.seq<=high ORDER BY e.seq LIMIT 16) x;
 IF jsonb_array_length(rows)<>least(16,high-n) THEN RAISE SQLSTATE 'HS010'; END IF;
 RETURN jsonb_build_object('events',rows,'high',high);
END $$;
GRANT EXECUTE ON FUNCTION app.room_feed(bytea,uuid,text,bigint,bigint) TO hisuda_api;
-- +goose StatementEnd

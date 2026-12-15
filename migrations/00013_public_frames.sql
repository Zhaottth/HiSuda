-- +goose Up
-- +goose StatementBegin
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.schema_ready() RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,pg_temp AS $$
 SELECT (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS NOT DISTINCT FROM ARRAY[0,1,2,3,4,5,6,7,8,9,10,11,12,13]::bigint[]
$$;
SET LOCAL ROLE hisuda_owner;
DROP INDEX run.dm_request;
CREATE UNIQUE INDEX dm_request_mode ON run.effects(tenant_id,root_id,(args_ref#>>'{spec,OutputMode}'))
 WHERE kind='model' AND args_ref#>>'{spec,Purpose}'='dm.reply';
CREATE FUNCTION app.frame_prompt() RETURNS text LANGUAGE sql IMMUTABLE AS $p$
 SELECT $text$Your entire output must be UTF-8 NDJSON. Emit exactly one JSON object per line. Each line MUST end in a literal LF, including the final seal line. Never use markdown fences or surrounding prose. Use these records in order. Replace the text examples with your actual reply, split naturally into several short append records. Number them from 1 and set last_segment_seq to the final number. Preserve stream_key exactly. No other tools are available.
{"v":1,"capability":"SendMessage","op":"open","stream_key":"STREAM_KEY","content_kind":"text"}
{"v":1,"capability":"SendMessage","op":"append","stream_key":"STREAM_KEY","segment_seq":1,"text":"First part. "}
{"v":1,"capability":"SendMessage","op":"append","stream_key":"STREAM_KEY","segment_seq":2,"text":"Second part."}
{"v":1,"capability":"SendMessage","op":"seal","stream_key":"STREAM_KEY","last_segment_seq":2}
$text$::text
$p$;
CREATE OR REPLACE FUNCTION app.dm_manifest(root uuid,sid uuid,spec jsonb) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE a jsonb; t uuid; m app.messages; perm jsonb; src text; audience text; fingerprint text;
BEGIN
 SELECT tenant_id,authority_snapshot INTO STRICT t,a FROM run.root_scopes WHERE id=root;
 perm:=app.dm_scope(t,(a->>'room')::uuid,(a->>'owner')::uuid);
 IF perm IS DISTINCT FROM a-ARRAY['source','source_revision','source_hash'] OR sid IS DISTINCT FROM (a->>'session')::uuid
 THEN RAISE insufficient_privilege; END IF;
 SELECT * INTO STRICT m FROM app.messages WHERE tenant_id=t AND id=(a->>'source')::uuid AND room_id=(a->>'room')::uuid
 AND sender_kind='user' AND sender_id=(a->>'owner')::uuid AND state='published' AND message_revision=(a->>'source_revision')::bigint
 AND encode(sha256(convert_to(body,'UTF8')),'hex')=a->>'source_hash' FOR SHARE;
 src:=m.id||'/'||m.message_revision;
 audience:=m.room_id||'/'||(a->>'audience');
 fingerprint:=encode(sha256(convert_to(a::text,'UTF8')),'hex');
 IF spec IS NOT NULL AND (
 spec->>'Account' IS DISTINCT FROM a->>'account' OR spec->>'Purpose' IS DISTINCT FROM 'dm.reply'
 OR coalesce(spec->>'OutputMode','') NOT IN ('publish_complete','publish_frames')
 OR spec->>'SourceSnapshotRef' IS DISTINCT FROM src OR spec->>'RequestSourceManifestRef' IS DISTINCT FROM fingerprint
 OR spec->>'AudienceScopeRef' IS DISTINCT FROM audience OR spec->>'ReleaseManifestRef' IS DISTINCT FROM fingerprint
 OR spec->'InputIDs' IS DISTINCT FROM jsonb_build_array(m.id)
 OR CASE WHEN spec->>'OutputMode'='publish_frames' THEN
    spec->'ToolSpecs' IS DISTINCT FROM 'null'::jsonb OR spec->>'ResponseSchema' IS DISTINCT FROM replace(spec->>'RequestID','-','')
    OR spec->'Messages' IS DISTINCT FROM jsonb_build_array(jsonb_build_object('role','system','content',
      replace(app.frame_prompt(),'STREAM_KEY',spec->>'ResponseSchema')),jsonb_build_object('role','user','content',m.body))
 ELSE spec->'Messages' IS DISTINCT FROM jsonb_build_array(jsonb_build_object('role','user','content',m.body))
 OR jsonb_array_length(spec->'ToolSpecs') IS DISTINCT FROM 1 OR spec#>>'{ToolSpecs,0,Name}' IS DISTINCT FROM 'SendMessage'
 OR spec#>>'{ToolSpecs,0,Target}' IS DISTINCT FROM audience OR spec#>>'{ToolSpecs,0,Executor}' IS DISTINCT FROM 'product' END)
 THEN RAISE insufficient_privilege; END IF;
 IF spec->>'OutputMode'='publish_complete' AND EXISTS(
  SELECT FROM run.effects WHERE root_id=root AND args_ref#>>'{spec,OutputMode}'='publish_frames')
 AND NOT EXISTS(SELECT FROM run.effects f JOIN run.effects parent ON parent.id=(f.args_ref->>'model')::uuid
 WHERE f.root_id=root AND f.kind='product' AND f.receipt->>'reason'='need_tools' AND parent.state='succeeded'
 AND EXISTS(SELECT FROM app.grants WHERE id=(a->>'grant')::uuid AND 'dm.act'=ANY(actions))
 AND parent.receipt->>'act'='true' AND parent.receipt->>'finish'='stop')
 THEN RAISE insufficient_privilege; END IF;
 RETURN jsonb_build_object('read_scope',src,'audience_scope',audience,'request_source_manifest',a,
 'release_manifest',fingerprint,'body',m.body,'prompt',app.frame_prompt(),'act',EXISTS(SELECT FROM app.grants WHERE id=(a->>'grant')::uuid AND 'dm.act'=ANY(actions)));
END $$;

-- Bind exactly one product effect before the first provider byte. The model
-- never receives the identity of the author, grant or destination.
CREATE FUNCTION app.bind_frames() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE args jsonb; d text; key text:=NEW.args_ref#>>'{spec,ResponseSchema}'; cleanup_id uuid:=uuidv7();
BEGIN
 args:=(app.dm_manifest(NEW.root_id,NEW.session_id,NEW.args_ref->'spec')-ARRAY['body','prompt'])||
 jsonb_build_object('schema_version',1,'model',NEW.id,'stream_key',key);
 d:=encode(sha256(convert_to(args::text,'UTF8')),'hex');
 INSERT INTO run.events(id,tenant_id,consumer,source,kind,dedupe_key,payload_hash,payload,root_id,state,available_at)
 VALUES(cleanup_id,NEW.tenant_id,'product','dm_cleanup','expire',key,d,args,NEW.root_id,'parked',NEW.dispatch_until);
 INSERT INTO run.effects(tenant_id,executor,kind,operation_key,intent_hash,root_id,session_id,request_id,
 originating_run_id,action,args_ref,args_hash,replay_policy,state,dispatch_owner,dispatch_generation,dispatch_until,source_event_id)
 VALUES(NEW.tenant_id,'product','product','frames/'||key,d,NEW.root_id,NEW.session_id,NEW.request_id,
 NEW.originating_run_id,'SendMessage',args,d,'query','dispatching',NEW.dispatch_owner,NEW.dispatch_generation,NEW.dispatch_until,cleanup_id);
 RETURN NEW;
END $$;
CREATE TRIGGER bind_frames AFTER UPDATE OF state ON run.effects FOR EACH ROW
 WHEN (NEW.kind='model' AND NEW.state='dispatching' AND NEW.args_ref#>>'{spec,OutputMode}'='publish_frames')
 EXECUTE FUNCTION app.bind_frames();

CREATE FUNCTION app.close_frames(f run.effects,why text,proof jsonb DEFAULT NULL) RETURNS void
 LANGUAGE plpgsql SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE p app.publications; m app.messages; result jsonb; n bigint; ok boolean:=false;
BEGIN
 IF f.state<>'dispatching' THEN RETURN; END IF;
 SELECT * INTO p FROM app.publications WHERE effect_id=f.id FOR UPDATE;
 IF FOUND THEN
  SELECT * INTO STRICT m FROM app.messages WHERE id=p.message_id AND state='streaming' FOR UPDATE;
  ok:=coalesce(why='stop' AND p.receipts ? 'seal' AND proof->>'finish'='stop' AND proof->>'state'='completed'
   AND proof->>'request'=p.stream_key AND proof->>'segments'=p.last_segment::text
   AND proof->>'digest'=encode(sha256(convert_to(m.body,'UTF8')),'hex')
   AND f.dispatch_until>clock_timestamp() AND f.cancel_requested_at IS NULL,false);
  IF m.seq IS NULL THEN
   DELETE FROM app.publications WHERE effect_id=f.id;
   DELETE FROM app.messages WHERE id=m.id;
   IF ok THEN why:='quiet'; END IF;
  ELSE
   UPDATE app.messages SET state=CASE WHEN ok THEN 'published' ELSE 'interrupted' END,
   stream_meta=stream_meta||jsonb_build_object('reason',why),message_revision=message_revision+1 WHERE id=m.id RETURNING * INTO m;
   n:=app.visible(m,'message.'||m.state);
  END IF;
 END IF;
 result:=jsonb_build_object('schema_version',1,'reason',why,'message_id',CASE WHEN n IS NOT NULL THEN m.id END,
 'visible_seq',n,'message_revision',m.message_revision,'last_segment_seq',p.last_segment,'frames',p.receipts);
 IF why='need_tools' THEN result:=result||jsonb_build_object('need_tools',proof->>'digest'); END IF;
 UPDATE run.effects SET state=CASE WHEN ok THEN 'succeeded' ELSE 'failed' END,receipt=result,
 dispatch_owner=NULL,dispatch_until=NULL,revision=revision+1 WHERE id=f.id AND state='dispatching'
 AND dispatch_generation=f.dispatch_generation AND dispatch_owner=f.dispatch_owner AND revision=f.revision;
 IF NOT FOUND THEN RAISE SQLSTATE 'HS003'; END IF;
 UPDATE run.events SET state='done',revision=revision+1 WHERE id=f.source_event_id AND state='parked';
END $$;

CREATE FUNCTION app.frame_commit(a run.runs,req uuid,frame_data jsonb,expected bigint) RETURNS jsonb
 LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE f run.effects; model run.effects; p app.publications; m app.messages; k text:=frame_data->>'op';
 key text:=frame_data->>'stream_key'; idx text:=k; n bigint; v bigint; ack jsonb; room uuid; txt text:=frame_data->>'text';
 d text:=encode(sha256(convert_to(frame_data::text,'UTF8')),'hex');
BEGIN
 SELECT * INTO STRICT model FROM run.effects WHERE kind='model' AND request_id=req AND originating_run_id=a.id
 AND state='dispatching' AND root_id=a.root_id AND dispatch_owner=a.claim_owner AND dispatch_until>clock_timestamp();
 PERFORM app.dm_manifest(a.root_id,a.session_id,model.args_ref->'spec');
 SELECT * INTO STRICT f FROM run.effects WHERE originating_run_id=a.id AND request_id=req AND kind='product'
 AND operation_key='frames/'||key AND args_ref->>'model'=model.id::text AND dispatch_owner=a.claim_owner
 AND dispatch_generation=model.dispatch_generation AND dispatch_until>clock_timestamp()
 AND cancel_requested_at IS NULL AND state='dispatching' FOR UPDATE;
 room:=(f.args_ref#>>'{request_source_manifest,room}')::uuid;
 SELECT * INTO p FROM app.publications WHERE effect_id=f.id FOR UPDATE;
 IF k='append' THEN idx:='part/'||(frame_data->>'segment_seq'); END IF;
 IF p.receipts ? idx THEN
  IF p.receipts->idx->>'digest'<>d THEN RAISE SQLSTATE 'HS001'; END IF;
  RETURN p.receipts->idx;
 END IF;
 IF expected IS DISTINCT FROM f.revision OR p.receipts ? 'seal' OR frame_data->>'v' IS DISTINCT FROM '1'
 OR frame_data->>'capability' IS DISTINCT FROM 'SendMessage' THEN RAISE SQLSTATE 'HS003'; END IF;
 IF k='need_tools' AND coalesce(p.last_segment,0)=0 THEN
  PERFORM app.close_frames(f,'need_tools',jsonb_build_object('digest',d));
  RETURN jsonb_build_object('digest',d);
 ELSIF k='open' AND p.message_id IS NULL AND frame_data->>'content_kind'='text' THEN
  INSERT INTO app.messages(tenant_id,room_id,sender_kind,sender_id,client_key,request_hash,body,state,effect_id,originating_run_id,reply_to_id,stream_meta)
  VALUES(a.tenant_id,room,'bot',(f.args_ref#>>'{request_source_manifest,bot}')::uuid,f.operation_key,decode(f.intent_hash,'hex'),'','streaming',
   f.id,a.id,(f.args_ref#>>'{request_source_manifest,source}')::uuid,jsonb_build_object('model_request_id',req,'stream_key',key)) RETURNING * INTO m;
  INSERT INTO app.publications(tenant_id,room_id,message_id,effect_id,model_id,stream_key,permit)
  VALUES(a.tenant_id,room,m.id,f.id,model.id,key,f.args_ref||jsonb_build_object('publication_effect_id',f.id,
  'initiating_request_id',req,'model_request_id',req)) RETURNING * INTO p;
 ELSIF k='append' AND (frame_data->>'segment_seq')::int=p.last_segment+1 AND p.last_segment<128 AND txt<>'' THEN
  IF p.last_segment=0 THEN
   UPDATE app.rooms SET next_message_seq=next_message_seq+1 WHERE id=room RETURNING next_message_seq-1 INTO STRICT n;
  END IF;
  UPDATE app.messages SET body=body||txt,seq=coalesce(seq,n),message_revision=message_revision+1
   WHERE id=p.message_id AND state='streaming' AND octet_length(body||txt)<=16384 RETURNING * INTO STRICT m;
  v:=app.visible(m,'message.append');
  p.last_segment:=p.last_segment+1;
 ELSIF k='seal' AND (frame_data->>'last_segment_seq')::int=p.last_segment THEN
  SELECT * INTO STRICT m FROM app.messages WHERE id=p.message_id;
 ELSE RAISE SQLSTATE 'HS001'; END IF;
 ack:=jsonb_build_object('digest',d,'message_id',m.id,'message_revision',m.message_revision,'visible_seq',v,'revision',expected+1);
 UPDATE app.publications SET last_segment=p.last_segment,receipts=receipts||jsonb_build_object(idx,ack) WHERE effect_id=f.id;
 UPDATE run.effects SET revision=revision+1 WHERE id=f.id AND revision=expected AND dispatch_until>clock_timestamp();
 IF NOT FOUND THEN RAISE SQLSTATE 'HS003'; END IF;
 RETURN ack;
END $$;
GRANT EXECUTE ON FUNCTION app.frame_commit(run.runs,uuid,jsonb,bigint) TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE FUNCTION run.frame(rid uuid,worker uuid,gen bigint,req uuid,frame_data jsonb,expected bigint)
 RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE a run.runs:=run.fence(rid,worker,gen);
BEGIN
 RETURN app.frame_commit(a,req,frame_data,expected);
END $$;
GRANT EXECUTE ON FUNCTION run.frame(uuid,uuid,bigint,uuid,jsonb,bigint) TO hisuda_runtime;
SET LOCAL ROLE hisuda_owner;

-- Model observation and message finalization share a transaction. No seal
-- alone, or late evidence on a fenced run, can make a prefix final.
CREATE FUNCTION app.finish_generation() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE f run.effects; why text:='provider_interrupted';
BEGIN
 SELECT * INTO f FROM run.effects WHERE root_id=NEW.root_id AND request_id=NEW.request_id
 AND action='SendMessage' AND kind='product' AND state='dispatching' AND dispatch_owner=OLD.dispatch_owner
 AND dispatch_generation=OLD.dispatch_generation FOR UPDATE;
 IF NOT FOUND THEN RETURN NEW; END IF;
 IF NEW.state='succeeded' AND NEW.receipt ? 'digest' THEN
  BEGIN
   PERFORM app.dm_manifest(NEW.root_id,NEW.session_id,NEW.args_ref->'spec');
   why:='stop';
  EXCEPTION WHEN insufficient_privilege OR no_data_found THEN why:='revoked'; END;
 END IF;
 PERFORM app.close_frames(f,why,NEW.receipt);
 RETURN NEW;
END $$;
CREATE TRIGGER finish_generation AFTER UPDATE OF state ON run.effects FOR EACH ROW
 WHEN (NEW.kind='model' AND OLD.state='dispatching' AND NEW.state<>'dispatching'
 AND NEW.args_ref#>>'{spec,OutputMode}'='publish_frames') EXECUTE FUNCTION app.finish_generation();

CREATE FUNCTION app.interrupt_frames() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE f run.effects;
BEGIN
 FOR f IN SELECT x.* FROM run.effects x WHERE x.tenant_id=NEW.tenant_id AND x.action='SendMessage'
 AND x.kind='product' AND x.state='dispatching' AND x.args_ref#>>'{request_source_manifest,room}'=NEW.room_id::text
 ORDER BY x.id FOR UPDATE LOOP
  UPDATE app.messages SET stream_meta=stream_meta||jsonb_build_object('interrupted_by',NEW.id) WHERE effect_id=f.id;
  PERFORM app.close_frames(f,'user_interruption');
  PERFORM pg_notify('hisuda_stop','');
 END LOOP;
 RETURN NEW;
END $$;
CREATE TRIGGER interrupt_frames AFTER INSERT ON app.messages FOR EACH ROW
 WHEN (NEW.sender_kind='user') EXECUTE FUNCTION app.interrupt_frames();

-- Bounded expiry scan. Never request new generation to restore a lost socket.
CREATE FUNCTION app.reap_frames() RETURNS int LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE due run.effects; f run.effects; n int:=0;
BEGIN
 IF NOT app.customer_ready() THEN RAISE insufficient_privilege; END IF;
 FOR due IN SELECT x.* FROM run.effects x JOIN run.runs r ON r.id=x.originating_run_id
 WHERE x.action='SendMessage' AND x.kind='product' AND x.state='dispatching'
 AND (x.dispatch_until<=clock_timestamp() OR r.claim_until<=clock_timestamp() OR r.state<>'active')
 ORDER BY x.id LIMIT 8 LOOP
  PERFORM FROM app.rooms WHERE id=(due.args_ref#>>'{request_source_manifest,room}')::uuid FOR UPDATE;
  PERFORM FROM run.root_scopes WHERE id=due.root_id FOR UPDATE;
  PERFORM app.lock_budget(due.tenant_id);
  PERFORM FROM run.runs WHERE id=due.originating_run_id AND (claim_until<=clock_timestamp() OR state<>'active'
    OR due.dispatch_until<=clock_timestamp()) FOR UPDATE;
  IF NOT FOUND THEN CONTINUE; END IF;
  SELECT * INTO f FROM run.effects WHERE id=due.id AND state='dispatching' AND revision=due.revision FOR UPDATE;
  IF NOT FOUND THEN CONTINUE; END IF;
  PERFORM app.close_frames(f,'expired');
  UPDATE run.effects SET state='unknown',dispatch_owner=NULL,dispatch_until=NULL,revision=revision+1,
   next_check_at=clock_timestamp() WHERE id=(f.args_ref->>'model')::uuid AND state='dispatching';
  n:=n+1;
 END LOOP;
 RETURN n;
END $$;
GRANT EXECUTE ON FUNCTION app.reap_frames() TO hisuda_api;

SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.running(rid uuid,worker uuid,gen bigint) RETURNS boolean
 LANGUAGE sql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
 SELECT EXISTS(SELECT FROM run.run_session(rid) s JOIN run.runs r ON r.session_id=s.id
 JOIN run.root_scopes g ON g.id=r.root_id JOIN run.bot_leases b ON b.bot_id=s.bot_id
 WHERE r.id=rid AND r.claim_owner=worker AND r.claim_generation=gen AND r.state='active'
 AND NOT EXISTS(SELECT FROM run.effects x WHERE x.originating_run_id=r.id AND x.action='SendMessage'
 AND x.kind='product' AND x.receipt->>'reason'='user_interruption')
 AND g.state='active' AND r.root_cancel_epoch=g.cancel_epoch AND s.writer_owner=rid AND b.owner_run_id=rid
 AND s.writer_epoch=r.session_writer_epoch AND b.epoch=r.bot_lease_epoch
 AND least(r.claim_until,b.expires_at,s.writer_until,g.deadline)>clock_timestamp())
$$;
SET LOCAL ROLE hisuda_owner;
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;

-- Cursor signatures bind this login, member, room and redaction generation.
CREATE FUNCTION app.dm_cursor(s app.visible_streams,principal bytea,n bigint) RETURNS text
 LANGUAGE sql IMMUTABLE AS $$
 SELECT n||'.'||s.redaction_epoch||'.'||encode(sha256(s.signing_key||principal||uuid_send(s.resource_id)||
 int8send(n)||int8send(s.redaction_epoch)||s.signing_key),'hex')
$$;
CREATE FUNCTION app.room_feed(token bytea,room uuid,marker text,seen bigint DEFAULT NULL)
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
 IF n IS NULL THEN
  SELECT coalesce(jsonb_agg(app.public_view(x) ORDER BY x.seq),'[]') INTO rows FROM
   (SELECT * FROM app.messages WHERE room_id=room AND seq>=h.joined_seq ORDER BY seq DESC LIMIT 64) x;
  RETURN jsonb_build_object('messages',rows,'cursor',app.dm_cursor(s,who,high),'visible_seq',high,'last_read_seq',h.last_read_seq);
 END IF;
 SELECT coalesce(jsonb_agg(jsonb_build_object('id',app.dm_cursor(s,who,x.seq),'seq',x.seq,
 'event',CASE WHEN x.allowed THEN x.event_type ELSE 'cursor' END,
 'data',CASE WHEN x.allowed THEN x.payload ELSE '{}'::jsonb END) ORDER BY x.seq),'[]') INTO rows
 FROM (SELECT e.*,m.seq>=h.joined_seq AND e.redacted_at IS NULL AS allowed FROM app.visible_events e
 JOIN app.messages m ON m.id=e.event_key WHERE e.stream_id=room AND e.seq>n AND e.seq<=high ORDER BY e.seq LIMIT 16) x;
 IF jsonb_array_length(rows)<>least(16,high-n) THEN RAISE SQLSTATE 'HS010'; END IF;
 RETURN jsonb_build_object('events',rows,'high',high);
END $$;
GRANT EXECUTE ON FUNCTION app.room_feed(bytea,uuid,text,bigint) TO hisuda_api;
-- +goose StatementEnd

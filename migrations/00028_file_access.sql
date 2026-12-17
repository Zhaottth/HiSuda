-- +goose Up
-- +goose StatementBegin
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.schema_ready() RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,pg_temp AS $$
 SELECT (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS NOT DISTINCT FROM ARRAY[0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28]::bigint[]
$$;
SET LOCAL ROLE hisuda_owner;
-- Explicit room release. A grant only authorizes a version for this owner
-- and the selected private audience. Publishing still needs SendMessage.
CREATE TABLE app.file_shares(
 id uuid PRIMARY KEY DEFAULT uuidv7(),tenant_id uuid NOT NULL,version_id uuid NOT NULL,room_id uuid NOT NULL,
 grant_id uuid NOT NULL,grant_revision bigint NOT NULL,audience bigint NOT NULL,acl_epoch bigint NOT NULL,
 revoked_at timestamptz, UNIQUE(tenant_id,room_id,id),
 FOREIGN KEY(tenant_id,grant_id) REFERENCES app.grants(tenant_id,id),
 FOREIGN KEY(tenant_id,version_id) REFERENCES app.file_versions(tenant_id,id),
 FOREIGN KEY(tenant_id,room_id) REFERENCES app.rooms(tenant_id,id)
);
CREATE UNIQUE INDEX one_active_release ON app.file_shares(room_id) WHERE revoked_at IS NULL;
CREATE TABLE app.file_tickets(
 proof bytea PRIMARY KEY CHECK(length(proof)=32),tenant_id uuid NOT NULL,version_id uuid NOT NULL,
 login bytea NOT NULL,acl_epoch bigint NOT NULL,data_epoch bigint NOT NULL,grant_revision bigint NOT NULL,purpose text NOT NULL CHECK(purpose IN ('download','preview')),
 share_id uuid REFERENCES app.file_shares(id),expires_at timestamptz NOT NULL,consumed_at timestamptz,
 FOREIGN KEY(tenant_id,version_id) REFERENCES app.file_versions(tenant_id,id)
);
ALTER TABLE app.file_shares ENABLE ROW LEVEL SECURITY;
ALTER TABLE app.file_shares FORCE ROW LEVEL SECURITY;
CREATE POLICY share_owner ON app.file_shares TO hisuda_owner USING(true);
ALTER TABLE app.file_tickets ENABLE ROW LEVEL SECURITY;
ALTER TABLE app.file_tickets FORCE ROW LEVEL SECURITY;
CREATE POLICY ticket_owner ON app.file_tickets TO hisuda_owner USING(true);
ALTER TABLE app.messages ADD COLUMN file_share uuid,ADD FOREIGN KEY(tenant_id,room_id,file_share)
 REFERENCES app.file_shares(tenant_id,room_id,id),ADD CHECK(file_share IS NULL OR sender_kind='bot');

CREATE FUNCTION app.current_share(room uuid,gid uuid) RETURNS uuid LANGUAGE sql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
 SELECT h.id FROM app.file_shares h JOIN app.grants g ON g.id=h.grant_id AND g.revision=h.grant_revision
 JOIN app.rooms r ON r.id=h.room_id AND r.revision=h.audience AND r.owner_user_id=g.principal_id
 JOIN app.file_versions v ON v.id=h.version_id AND v.state='committed' AND v.scan_state='clean'
 JOIN app.files f ON f.id=v.file_id AND f.classification='formal' AND f.state='active' AND f.owner_user_id=g.principal_id
 WHERE h.room_id=room AND h.grant_id=gid AND g.revoked_at IS NULL AND h.revoked_at IS NULL AND h.acl_epoch=f.acl_epoch
 AND r.kind='dm' AND r.state='active' AND g.actions @> ARRAY['files.share','files.read']
 AND NOT EXISTS(SELECT FROM app.room_members m WHERE m.room_id=room AND m.state='active'
    AND m.user_id IS DISTINCT FROM g.principal_id AND m.bot_id IS DISTINCT FROM r.dm_bot_id)
 FOR SHARE OF h,f,v
$$;

CREATE FUNCTION app.file_list(token bytea) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,pg_temp AS $$
DECLARE g app.grants:=app.authorize(token,'files.read',NULL); rows jsonb;
BEGIN
 SELECT coalesce(jsonb_agg(x),'[]') INTO rows FROM (
 SELECT f.id file_id,f.name,v.id version_id,v.version,v.bytes,v.media_type,v.sha256,
  v.version=f.current_version AS current_version,h.room_id
 FROM app.files f JOIN app.file_versions v ON v.file_id=f.id AND v.state='committed'
 LEFT JOIN app.file_shares h ON h.version_id=v.id AND h.revoked_at IS NULL AND h.grant_revision=g.revision
 WHERE f.owner_user_id=g.principal_id AND f.tenant_id=g.tenant_id AND f.classification='formal' AND f.state='active'
 ORDER BY v.created_at DESC LIMIT 100) x;
 RETURN jsonb_build_object('files',rows,'write','files.write'=ANY(g.actions),'share_room',
  CASE WHEN 'files.share'=ANY(g.actions) THEN (SELECT default_dm_id FROM app.bots WHERE tenant_id=g.tenant_id
   AND owner_user_id=g.principal_id AND state='active' AND id=(g.constraints->>'bot')::uuid) END);
END $$;

CREATE FUNCTION app.file_access(token bytea,op text,k text,fid uuid,ver bigint,room uuid,shared uuid,proof bytea,purpose text)
 RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE g app.grants; f app.files; v app.file_versions; h app.file_shares; rec app.request_receipts; previous bytea;
 result jsonb; permit jsonb; audience_version bigint;
BEGIN
 IF op IS NULL OR op NOT IN ('share','revoke','delete','ticket','read') THEN RAISE check_violation; END IF;
 g:=app.authorize(token,CASE WHEN op='delete' THEN 'files.write' WHEN op IN ('share','revoke') THEN 'files.share' ELSE 'files.read' END,NULL);
 IF op='share' THEN
  permit:=app.dm_scope(g.tenant_id,room,g.principal_id);
  IF permit->>'grant' IS DISTINCT FROM g.id::text OR NOT 'files.read'=ANY(g.actions) THEN RAISE insufficient_privilege; END IF;
  audience_version:=(permit->>'audience')::bigint;
 END IF;
 IF shared IS NOT NULL THEN
  IF op NOT IN ('ticket','read') THEN RAISE check_violation; END IF;
  SELECT * INTO STRICT h FROM app.file_shares WHERE id=shared AND tenant_id=g.tenant_id AND grant_id=g.id;
  PERFORM app.dm_scope(g.tenant_id,h.room_id,g.principal_id);
  IF app.current_share(h.room_id,g.id) IS DISTINCT FROM shared OR NOT EXISTS(
   SELECT FROM app.messages WHERE room_id=h.room_id AND file_share=shared AND state='published')
  THEN RAISE insufficient_privilege; END IF;
  SELECT file_id,version INTO STRICT fid,ver FROM app.file_versions WHERE id=h.version_id;
 END IF;
 SELECT * INTO STRICT f FROM app.files WHERE tenant_id=g.tenant_id AND owner_user_id=g.principal_id
  AND id=fid AND classification='formal' FOR UPDATE;
 SELECT * INTO STRICT v FROM app.file_versions WHERE file_id=f.id AND version=ver FOR UPDATE;
 IF op IN ('share','revoke','delete') THEN
  IF k IS NULL OR k !~ '^[A-Za-z0-9._-]{1,128}$' THEN RAISE check_violation; END IF;
  previous:=sha256(convert_to(jsonb_build_array(v.id,room)::text,'UTF8'));
  SELECT * INTO rec FROM app.request_receipts WHERE tenant_id=g.tenant_id AND actor_id=g.principal_id AND operation='files.'||op AND idempotency_key=k;
  IF FOUND THEN
   IF rec.request_hash<>previous THEN RAISE SQLSTATE 'HS001'; END IF;
   RETURN rec.response;
  END IF;
 END IF;
 IF f.state<>'active' OR v.state<>'committed' OR v.scan_state<>'clean' THEN RAISE no_data_found; END IF;
 IF op IN ('ticket','read') THEN
  IF proof IS NULL OR length(proof)<>32 OR purpose NOT IN ('download','preview') OR purpose IS NULL THEN RAISE check_violation; END IF;
  IF op='ticket' THEN
   IF (SELECT count(*) FROM app.file_tickets WHERE login=token AND expires_at>clock_timestamp() AND consumed_at IS NULL)>=16 THEN RAISE SQLSTATE 'HS004'; END IF;
   INSERT INTO app.file_tickets(proof,tenant_id,version_id,login,acl_epoch,data_epoch,grant_revision,purpose,share_id,expires_at)
    VALUES(proof,g.tenant_id,v.id,token,f.acl_epoch,f.data_epoch,g.revision,purpose,shared,least(clock_timestamp()+interval '30 seconds',g.expires_at));
  ELSE
   UPDATE app.file_tickets x SET consumed_at=clock_timestamp() WHERE x.proof=file_access.proof AND login=token AND version_id=v.id
    AND x.purpose=file_access.purpose AND x.share_id IS NOT DISTINCT FROM shared AND acl_epoch=f.acl_epoch AND data_epoch=f.data_epoch
    AND x.grant_revision=g.revision AND x.consumed_at IS NULL AND x.expires_at>clock_timestamp();
   IF NOT FOUND THEN RAISE insufficient_privilege; END IF;
  END IF;
  RETURN jsonb_build_object('version_id',v.id,'sha256',v.sha256,'bytes',v.bytes,'media_type',v.media_type,'name',f.name);
 END IF;
 UPDATE app.file_shares SET revoked_at=clock_timestamp() WHERE version_id IN (SELECT id FROM app.file_versions WHERE file_id=f.id) AND revoked_at IS NULL;
 UPDATE app.files SET acl_epoch=acl_epoch+1 WHERE id=f.id RETURNING * INTO f;
 IF op='share' THEN
  INSERT INTO app.file_shares(tenant_id,room_id,grant_id,grant_revision,version_id,acl_epoch,audience)
   VALUES(f.tenant_id,room,g.id,g.revision,v.id,f.acl_epoch,audience_version) RETURNING * INTO h;
  IF app.current_share(room,g.id) IS DISTINCT FROM h.id THEN RAISE insufficient_privilege; END IF;
 ELSIF op='delete' THEN
  UPDATE app.file_versions SET state='deleted' WHERE id=v.id;
  UPDATE app.files SET current_version=CASE WHEN current_version=ver THEN NULL ELSE current_version END,
   data_epoch=data_epoch+1 WHERE id=f.id;
 END IF;
 result:=jsonb_build_object('version_id',v.id,'operation',op,'share_id',h.id);
 INSERT INTO app.request_receipts(tenant_id,actor_realm,actor_kind,actor_id,operation,idempotency_key,request_hash,http_status,file_version_id,expires_at,response)
 VALUES(g.tenant_id,'customer','user',g.principal_id,'files.'||op,k,previous,200,v.id,clock_timestamp()+interval '1 day',result);
 RETURN result;
END $$;
GRANT EXECUTE ON FUNCTION app.file_list(bytea),app.file_access(bytea,text,text,uuid,bigint,uuid,uuid,bytea,text) TO hisuda_api;
CREATE OR REPLACE FUNCTION app.public_view(m app.messages) RETURNS jsonb LANGUAGE sql STABLE AS $$
 SELECT jsonb_build_object('id',m.id,'room_id',m.room_id,'room_seq',m.seq,'sender_kind',m.sender_kind,
 'sender_id',m.sender_id,'body',m.body,'state',m.state,'message_revision',m.message_revision,
 'created_at',m.created_at,'reply_to_id',m.reply_to_id)||CASE WHEN m.file_share IS NOT NULL AND m.state='published' THEN jsonb_build_object('file_share',m.file_share) ELSE '{}'::jsonb END
$$;
CREATE OR REPLACE FUNCTION app.dm_manifest(root uuid,sid uuid,spec jsonb) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE a jsonb; t uuid; m app.messages; perm jsonb; src text; audience text; fingerprint text; work jsonb:='{}'; w jsonb; history jsonb:='[]';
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
 IF spec IS NOT NULL THEN
  work:=app.task_context(root);
  IF spec->>'WindowRef'<>'' THEN
   w:=app.history_window(root,sid);
   IF w IS NULL OR spec->>'WindowRef' IS DISTINCT FROM w->>'digest' OR work ?| ARRAY['work','resume','planning']
    OR spec->>'OutputMode' NOT IN ('publish_complete','context.compact') THEN RAISE insufficient_privilege; END IF;
   history:=(w->'prefix')||(w->'messages');
   fingerprint:=encode(sha256(convert_to(fingerprint||(w->>'digest'),'UTF8')),'hex');
  END IF;
 END IF;
 IF spec IS NOT NULL AND (
 spec->>'Account' IS DISTINCT FROM a->>'account' OR spec->>'Purpose' IS DISTINCT FROM 'dm.reply'
 OR coalesce(spec->>'OutputMode','') NOT IN ('publish_complete','publish_frames','task_act','task_plan','context.compact') OR (spec->>'OutputMode'='task_plan')<>(work ? 'planning') OR (spec->>'OutputMode'='task_act')<>(work ? 'work') OR (work ? 'resume' AND spec->>'OutputMode'<>'publish_complete')
 OR spec->>'SourceSnapshotRef' IS DISTINCT FROM src OR spec->>'RequestSourceManifestRef' IS DISTINCT FROM fingerprint
 OR spec->>'AudienceScopeRef' IS DISTINCT FROM audience OR spec->>'ReleaseManifestRef' IS DISTINCT FROM fingerprint
 OR spec->'InputIDs' IS DISTINCT FROM jsonb_build_array(m.id)
 OR CASE WHEN spec->>'OutputMode'='context.compact' THEN
   w IS NULL OR spec->'ToolSpecs' IS DISTINCT FROM 'null'::jsonb
   OR coalesce((spec->>'ClosedPairs')::int,0) NOT BETWEEN 1 AND jsonb_array_length(w->'refs')
   OR spec->'Messages' IS DISTINCT FROM app.archive_input(w,(spec->>'ClosedPairs')::int)
 WHEN work ? 'planning' THEN
   spec->'Messages' IS DISTINCT FROM jsonb_build_array(jsonb_build_object('role','user','content',m.body))
   OR jsonb_array_length(spec->'ToolSpecs') IS DISTINCT FROM 1 OR spec#>>'{ToolSpecs,0,Name}' IS DISTINCT FROM 'UpdateTaskPlan'
   OR spec#>>'{ToolSpecs,0,Executor}' IS DISTINCT FROM 'runtime' OR spec#>>'{ToolSpecs,0,Version}' IS DISTINCT FROM '1'
 WHEN work ? 'work' THEN
   spec->'Messages' IS DISTINCT FROM jsonb_build_array(jsonb_build_object('role','user','content',m.body))
   OR jsonb_array_length(spec->'ToolSpecs') IS DISTINCT FROM 1 OR spec#>>'{ToolSpecs,0,Name}' IS DISTINCT FROM 'multiply_integers'
   OR spec#>>'{ToolSpecs,0,Executor}' IS DISTINCT FROM 'runtime'
 WHEN spec->>'OutputMode'='publish_frames' THEN
    spec->'ToolSpecs' IS DISTINCT FROM 'null'::jsonb OR spec->>'ResponseSchema' IS DISTINCT FROM replace(spec->>'RequestID','-','')
    OR spec->'Messages' IS DISTINCT FROM jsonb_build_array(jsonb_build_object('role','system','content',
      replace(app.frame_prompt(),'STREAM_KEY',spec->>'ResponseSchema')),jsonb_build_object('role','user','content',m.body))
 ELSE spec->'Messages' IS DISTINCT FROM history||CASE WHEN work ? 'resume' OR work ? 'target' THEN
 jsonb_build_array(jsonb_build_object('role','user','content',m.body),jsonb_build_object('role','user','content',work->>'context'))
 ELSE jsonb_build_array(jsonb_build_object('role','user','content',m.body)) END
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
 'release_manifest',fingerprint,'body',m.body,'prompt',app.frame_prompt(),'file_share',app.current_share(m.room_id,(a->>'grant')::uuid),'act',EXISTS(SELECT FROM app.grants WHERE id=(a->>'grant')::uuid AND 'dm.act'=ANY(actions)));
END $$;





CREATE OR REPLACE FUNCTION app.publish(a run.runs,req uuid,cid text,txt text,worker uuid,expected bigint)
 RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE f run.effects; m run.effects; permit jsonb; room uuid; n bigint; v bigint; msg app.messages;
 result jsonb; args jsonb; src uuid; attachment uuid; target run.tasks;
BEGIN
 SELECT * INTO STRICT m FROM run.effects WHERE root_id=a.root_id AND session_id=a.session_id AND request_id=req
 AND tenant_id=a.tenant_id AND kind='model' AND state='succeeded' AND receipt->>'finish'='tool_calls';
 permit:=app.dm_manifest(a.root_id,a.session_id,m.args_ref->'spec')-'body';
 room:=(permit#>>'{request_source_manifest,room}')::uuid;
 src:=(permit#>>'{request_source_manifest,source}')::uuid;
 SELECT * INTO STRICT f FROM run.effects WHERE root_id=a.root_id AND session_id=a.session_id AND request_id=req
 AND tenant_id=a.tenant_id AND call_id=cid AND kind='tool' AND executor='product' AND action='SendMessage'
 AND args_ref->>'model'=m.id::text FOR UPDATE;
 args:=(f.args_ref#>>'{call,Arguments}')::jsonb;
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
   PERFORM run.apply_task_input(a,target.id,src,(target.checkpoint->>'constraint_revision')::bigint);
  END IF;
  args:=args-'amend';
 END IF;
 IF txt IS NULL OR btrim(txt)='' OR octet_length(txt)>32768 OR args IS DISTINCT FROM jsonb_build_object('body',txt)
 THEN RAISE check_violation; END IF;
 IF f.state='succeeded' THEN RETURN f.receipt; END IF;
 IF f.state<>'prepared' OR f.revision IS DISTINCT FROM expected OR f.cancel_requested_at IS NOT NULL
 OR f.dispatch_generation<>0 OR f.dispatch_evidence->>'reconciliation_only' IS DISTINCT FROM 'false'
 THEN RAISE SQLSTATE 'HS003'; END IF;
 UPDATE run.effects SET state='dispatching',dispatch_owner=worker,dispatch_until=least(a.claim_until,clock_timestamp()+interval '5 seconds'),
 dispatch_generation=dispatch_generation+1,revision=revision+1,
 dispatch_evidence=jsonb_set(dispatch_evidence,'{events}',jsonb_build_array(jsonb_build_object(
 'phase','authorized','generation',1,'run',a.id,'at',clock_timestamp()))) WHERE id=f.id;
 UPDATE app.rooms SET next_message_seq=next_message_seq+1 WHERE id=room RETURNING next_message_seq-1 INTO STRICT n;
 INSERT INTO app.messages(tenant_id,room_id,seq,sender_kind,sender_id,client_key,request_hash,body,state,effect_id,originating_run_id,reply_to_id,file_share)
 VALUES(a.tenant_id,room,n,'bot',(permit#>>'{request_source_manifest,bot}')::uuid,f.operation_key,decode(f.intent_hash,'hex'),
 txt,'published',f.id,f.originating_run_id,src,attachment) RETURNING * INTO msg;
 v:=app.visible(msg,'message.published');
 result:=jsonb_build_object('schema_version',1,'message_id',msg.id,'room_seq',n,'visible_seq',v,'message_revision',msg.message_revision)||CASE WHEN attachment IS NULL THEN '{}'::jsonb ELSE jsonb_build_object('file_share',attachment) END;
 INSERT INTO app.publications(tenant_id,room_id,message_id,effect_id,model_id,stream_key,permit,receipts)
 VALUES(a.tenant_id,room,msg.id,f.id,m.id,f.operation_key,permit||jsonb_build_object('publication_effect_id',f.id,
 'initiating_request_id',req,'model_request_id',req),result);
 UPDATE run.effects SET state='succeeded',dispatch_owner=NULL,dispatch_until=NULL,receipt=result,revision=revision+1
 WHERE id=f.id AND state='dispatching' AND dispatch_owner=worker AND dispatch_generation=1
 AND revision=expected+1 AND dispatch_until>clock_timestamp() AND cancel_requested_at IS NULL;
 IF NOT FOUND THEN RAISE SQLSTATE 'HS003'; END IF;
 RETURN result;
END $$;


SET LOCAL ROLE hisuda_owner;
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;
-- +goose StatementEnd

-- +goose Up
-- +goose StatementBegin
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.schema_ready() RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,pg_temp AS $$
 SELECT (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS NOT DISTINCT FROM ARRAY(SELECT generate_series(0,46)::bigint)
$$;
SET LOCAL ROLE hisuda_owner;

-- 群原话只引用当前成员可见的正式消息。旧的私聊引用与外键保留。
ALTER TABLE app.context_blocks ALTER COLUMN source_id DROP NOT NULL,
 ADD COLUMN group_source_id uuid, ADD CHECK(num_nonnulls(source_id,group_source_id)=1),
 ADD FOREIGN KEY(tenant_id,group_source_id) REFERENCES app.messages(tenant_id,id);

CREATE OR REPLACE FUNCTION app.context_page(a run.runs,ref uuid,rev bigint,parts uuid[],pos int,lim int)
 RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE t run.tasks; g app.grants; f app.files; v app.file_versions; src jsonb; m app.messages; i app.dm_inputs;
 auth jsonb; refs jsonb; meta jsonb; manifest jsonb:='[]'; h text; piece text; jsonl text:='';
 full_text text:=''; brief jsonb; attachment jsonb; n int:=0; start_at int; part app.context_blocks;
 latest text; total int; next_part int:=0; budget int; selected jsonb:='[]'; later uuid; previous uuid;
BEGIN
 SELECT * INTO STRICT t FROM run.tasks WHERE id=a.task_id AND tenant_id=a.tenant_id AND root_id=a.root_id
  AND session_id=a.session_id AND kind='work' AND state='running' AND deadline>clock_timestamp()
  AND pause_requested_at IS NULL AND cancel_epoch=0 FOR UPDATE;
 auth:=t.authority_ref;
 IF NOT app.work_allowed(t.root_id) OR t.owner_bot_id IS DISTINCT FROM (auth->>'bot')::uuid
  OR NOT EXISTS(SELECT FROM run.root_scopes WHERE id=t.root_id AND authority_snapshot=auth AND state='active')
 THEN RAISE insufficient_privilege; END IF;
 PERFORM app.dm_manifest(t.root_id,t.session_id,NULL);
 SELECT * INTO STRICT g FROM app.grants WHERE id=(auth->>'grant')::uuid AND tenant_id=t.tenant_id
  AND revision=(auth->>'revision')::bigint AND 'files.task'=ANY(actions) AND revoked_at IS NULL
  AND expires_at>clock_timestamp() FOR SHARE;
 SELECT * INTO STRICT f FROM app.files WHERE task_id=t.id AND tenant_id=t.tenant_id AND root_id=t.root_id
  AND media_type='application/x-ndjson' AND owner_user_id=g.principal_id AND classification='intermediate'
  AND state='active' AND retention_until>clock_timestamp() AND data_epoch=(t.checkpoint->>'constraint_revision')::bigint FOR UPDATE;
 IF ref IS NULL THEN
  IF rev IS DISTINCT FROM 0 OR pos IS DISTINCT FROM 0 OR cardinality(parts)>0 THEN RAISE check_violation; END IF;
 ELSIF ref<>f.id OR rev IS DISTINCT FROM f.current_version OR rev IS DISTINCT FROM f.data_epoch THEN
  RAISE SQLSTATE 'HS010';
 END IF;
 IF pos IS NULL OR pos<0 OR lim IS NULL OR lim<1 OR cardinality(parts)>32 OR array_position(parts,NULL) IS NOT NULL
 THEN RAISE check_violation; END IF;
 budget:=least(lim,coalesce((g.constraints->>'handoff_read_tokens')::int,0),2048);
 IF budget<=0 THEN RAISE insufficient_privilege; END IF;
 refs:=jsonb_build_array(t.goal)||t.constraints;
 IF EXISTS(SELECT FROM unnest(parts) u WHERE NOT EXISTS(SELECT FROM jsonb_array_elements(refs) x WHERE x->>'source'=u::text))
 THEN RAISE insufficient_privilege; END IF;
 FOR src IN SELECT value FROM jsonb_array_elements(refs) LOOP
  n:=n+1;
  IF auth ? 'personal_group' THEN
   IF n<>1 OR src->>'source' IS DISTINCT FROM auth->>'source' THEN RAISE insufficient_privilege; END IF;
   SELECT x.id,x.room_id,x.seq INTO STRICT i.source_id,i.room_id,i.room_seq
    FROM app.messages x JOIN run.events e ON e.id=(auth->>'turn')::uuid AND e.root_id=t.root_id
    WHERE x.id=(src->>'source')::uuid AND x.room_id=(auth->>'room')::uuid AND x.file_share IS NULL
     AND e.bot_id=t.owner_bot_id AND e.payload#>>'{input,input}'=x.id::text AND e.state='done';
  ELSE
  SELECT d.* INTO STRICT i FROM app.dm_inputs d JOIN run.root_scopes r ON r.id=d.origin
   WHERE d.source_id=(src->>'source')::uuid AND d.bot_id=t.owner_bot_id AND d.room_id=(auth->>'room')::uuid
    AND r.authority_snapshot-ARRAY['source','source_revision','source_hash']=auth-ARRAY['source','source_revision','source_hash'];
  END IF;
  SELECT x.* INTO STRICT m FROM app.messages x JOIN run.history_entries he ON he.session_id=t.session_id
    AND he.entry_key='input/'||x.id AND he.redacted_at IS NULL AND he.body#>>'{message,content}'=x.body
    AND he.body_hash=encode(sha256(convert_to(he.body::text,'UTF8')),'hex')
   WHERE x.id=i.source_id AND x.sender_kind='user' AND x.sender_id=g.principal_id AND x.room_id=i.room_id
    AND x.state='published' AND x.message_revision=(src->>'revision')::bigint AND x.seq=i.room_seq
    AND encode(sha256(convert_to(x.body,'UTF8')),'hex')=src->>'digest'
    AND NOT EXISTS(SELECT FROM app.room_members WHERE room_id=x.room_id AND state='active' AND joined_seq>x.seq)
   FOR SHARE OF x,he;
  attachment:=NULL;
  IF i.share_id IS NOT NULL THEN
   SELECT jsonb_build_object('version_id',y.id,'version',y.version,'sha256',y.sha256,'bytes',jsonb_build_array(0,y.bytes))
    INTO STRICT attachment FROM app.file_shares x JOIN app.file_versions y ON y.id=x.version_id
    WHERE x.id=i.share_id AND x.id=app.current_share(i.room_id,g.id);
  END IF;
  latest:=m.body;
  IF f.current_version IS NOT DISTINCT FROM f.data_epoch THEN CONTINUE; END IF;
  -- 只有显式引用且已提交的改口才标替代。独立补充不推断冲突。
  SELECT x.id INTO later FROM app.messages x JOIN jsonb_array_elements(refs) r ON r->>'source'=x.id::text
   WHERE x.reply_to_id=m.id AND x.seq>m.seq AND x.room_id=m.room_id ORDER BY x.seq LIMIT 1;
  SELECT x.id INTO previous FROM app.messages x JOIN jsonb_array_elements(refs) r ON r->>'source'=x.id::text
   WHERE x.id=m.reply_to_id AND x.seq<m.seq AND x.room_id=m.room_id;
  FOR start_at IN 0..length(m.body)-1 BY 96 LOOP
   meta:=jsonb_strip_nulls(jsonb_build_object('source',m.id,'revision',m.message_revision,'author',m.sender_id,
    'room_seq',m.seq,'delta',n,'parent',m.reply_to_id,'supersedes',previous,'superseded_by',later,
    'status',CASE WHEN later IS NULL THEN 'active' ELSE 'superseded' END,'sha256',src->'digest',
    'chars',jsonb_build_array(start_at,least(start_at+96,length(m.body))),'attachment',attachment));
   piece:=(meta||jsonb_build_object('text',substr(m.body,start_at+1,96)))::text||chr(10);
   h:=encode(sha256(convert_to(piece,'UTF8')),'hex');
   INSERT INTO app.context_blocks(tenant_id,file_id,digest,source_id,metadata,group_source_id)
   VALUES(t.tenant_id,f.id,h,CASE WHEN NOT auth ? 'personal_group' THEN m.id END,meta,
          CASE WHEN auth ? 'personal_group' THEN m.id END) ON CONFLICT DO NOTHING;
   manifest:=manifest||to_jsonb(h);
   full_text:=full_text||piece;
  END LOOP;
 END LOOP;
 IF f.current_version IS DISTINCT FROM f.data_epoch THEN
  -- 仅切换逻辑块目录，不在事务中做网络或磁盘 I/O。
  IF ref IS NOT NULL OR n<>f.data_epoch OR full_text='' THEN RAISE SQLSTATE 'HS010'; END IF;
  INSERT INTO app.file_versions(tenant_id,file_id,version,object_key,sha256,bytes,media_type,state,scan_state,source_ref,created_by)
   VALUES(t.tenant_id,f.id,f.data_epoch,uuidv7(),encode(sha256(convert_to(full_text,'UTF8')),'hex'),octet_length(full_text),
    f.media_type,'committed','clean',jsonb_build_object('task',t.id,'bot',t.owner_bot_id,'scope',t.request_hash,
     'acl',f.acl_epoch,'through',i.room_seq,'parts',manifest),g.principal_id) RETURNING * INTO v;
  UPDATE app.files SET current_version=v.version WHERE id=f.id AND data_epoch=v.version;
 ELSE
  SELECT * INTO STRICT v FROM app.file_versions WHERE file_id=f.id AND version=f.current_version AND state='committed'
   AND scan_state='clean' AND source_ref->>'scope'=t.request_hash AND (source_ref->>'acl')::bigint=f.acl_epoch FOR SHARE;
  manifest:=v.source_ref->'parts';
 END IF;
 total:=jsonb_array_length(manifest);
 IF total IS NULL OR total=0 OR EXISTS(
  SELECT FROM jsonb_array_elements_text(manifest) x WHERE NOT EXISTS(
   SELECT FROM app.context_blocks WHERE file_id=f.id AND digest=x))
 THEN RAISE SQLSTATE 'HS011'; END IF;
 IF pos>=total THEN RAISE SQLSTATE 'HS010'; END IF;
 IF ref IS NULL THEN
  brief:=jsonb_build_object('task',t.id,'goal',t.goal->'source','latest',i.source_id,'through',i.room_seq,
   'parts',total,'requirements',n,'delivery',CASE WHEN auth ? 'personal_group' THEN 'group' ELSE 'private' END,'verify_all',true);
  IF n>1 AND octet_length(latest)<=256 THEN brief:=brief||jsonb_build_object('correction',latest); END IF;
 ELSE
  FOR k IN pos..total-1 LOOP
   SELECT * INTO part FROM app.context_blocks WHERE file_id=f.id AND digest=manifest->>k;
   IF NOT FOUND THEN RAISE SQLSTATE 'HS011'; END IF;
   IF cardinality(parts)>0 AND NOT coalesce(part.source_id,part.group_source_id)=ANY(parts) THEN CONTINUE; END IF;
   SELECT (part.metadata||jsonb_build_object('text',substr(body,(part.metadata#>>'{chars,0}')::int+1,96)))::text||chr(10)
    INTO STRICT piece FROM app.messages WHERE id=coalesce(part.source_id,part.group_source_id);
   IF encode(sha256(convert_to(piece,'UTF8')),'hex')<>part.digest THEN RAISE SQLSTATE 'HS011'; END IF;
   IF octet_length(jsonl)+octet_length(piece)>budget THEN
    IF jsonl='' THEN RAISE SQLSTATE 'HS005'; END IF;
    next_part:=k; EXIT;
   END IF;
   jsonl:=jsonl||piece;
   selected:=selected||to_jsonb(part.digest);
   -- 读取仅记录可审计的片段，不推进采用水位。
   INSERT INTO app.context_reads VALUES(t.tenant_id,v.id,a.id,a.claim_owner,a.claim_generation,k,octet_length(piece),NULL)
    ON CONFLICT DO NOTHING;
  END LOOP;
  IF jsonl='' THEN RAISE SQLSTATE 'HS010'; END IF;
 END IF;
 IF brief IS NOT NULL AND octet_length(brief::text)>budget THEN RAISE SQLSTATE 'HS005'; END IF;
 IF least(t.deadline,g.expires_at,a.claim_until,f.retention_until)<=clock_timestamp() THEN RAISE SQLSTATE 'HS002'; END IF;
 RETURN jsonb_build_object('ref',f.id,'revision',v.version,'sha256',v.sha256,'brief',brief,
  'jsonl',jsonl,'checksums',selected,'next',next_part,'complete',ref IS NOT NULL AND next_part=0,
  'estimated_tokens',octet_length(jsonl)+coalesce(octet_length(brief::text),0));
END $$;

SET LOCAL ROLE hisuda_execution;

CREATE OR REPLACE FUNCTION run.fence(rid uuid, worker uuid, gen bigint) RETURNS run.runs
LANGUAGE plpgsql SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE s run.sessions; g run.root_scopes; a run.runs;
BEGIN
 IF EXISTS(SELECT FROM run.runs WHERE id=rid AND mode='work') THEN
  SELECT * INTO STRICT a FROM run.runs WHERE id=rid;
  -- 与聊天及取消一致，先锁房间，再锁根、预算和任务。
  PERFORM FROM app.rooms WHERE tenant_id=a.tenant_id AND id=(SELECT (authority_snapshot->>'room')::uuid
   FROM run.root_scopes WHERE id=a.root_id) FOR UPDATE;
  PERFORM FROM run.root_scopes WHERE id=a.root_id FOR UPDATE;
  PERFORM app.lock_budget(a.tenant_id);
  PERFORM FROM run.tasks WHERE root_id=a.root_id ORDER BY id FOR UPDATE;
  SELECT * INTO STRICT a FROM run.runs WHERE id=rid FOR UPDATE;
  IF NOT run.child_live(rid,worker,gen) THEN RAISE SQLSTATE 'HS002'; END IF;
  RETURN a;
 END IF;
 s:=run.run_session(rid);
 SELECT * INTO STRICT a FROM run.runs WHERE id=rid AND session_id=s.id;
 IF s.scope_ref->>'purpose'='personal' THEN
  SELECT (authority_snapshot->>'room')::uuid INTO STRICT s.room_id FROM run.root_scopes WHERE id=a.root_id;
 END IF;
 g:=run.lock_scope(s,a.root_id);
 SELECT r.* INTO a FROM run.runs r JOIN run.bot_leases b ON b.owner_run_id=r.id
 JOIN run.sessions v ON v.writer_owner=r.id AND v.bot_id=b.bot_id AND v.id=r.session_id
 WHERE r.id=rid AND r.state='active' AND r.claim_owner=worker AND r.claim_generation=gen
 AND g.state='active' AND g.cancel_epoch=r.root_cancel_epoch
 AND b.epoch=r.bot_lease_epoch AND v.writer_epoch=r.session_writer_epoch
 AND least(b.expires_at,v.writer_until,r.claim_until,g.deadline)>clock_timestamp() FOR UPDATE OF r;
 IF NOT FOUND THEN RAISE SQLSTATE 'HS002'; END IF;
 RETURN a;
END $$;

SET LOCAL ROLE hisuda_owner;
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;
-- +goose StatementEnd

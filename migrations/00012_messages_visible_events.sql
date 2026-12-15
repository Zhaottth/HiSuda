-- +goose Up
-- +goose StatementBegin
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.schema_ready() RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,pg_temp AS $$
 SELECT (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS NOT DISTINCT FROM ARRAY[0,1,2,3,4,5,6,7,8,9,10,11,12]::bigint[]
$$;
SET LOCAL ROLE hisuda_owner;

ALTER TABLE app.publications ADD FOREIGN KEY(tenant_id,room_id,message_id)
 REFERENCES app.messages(tenant_id,room_id,id);
CREATE UNIQUE INDEX dm_request ON run.effects(tenant_id,root_id) WHERE kind='model' AND args_ref#>>'{spec,Purpose}'='dm.reply';

CREATE OR REPLACE FUNCTION app.authorize(token bytea,act text,target uuid) RETURNS app.grants
 LANGUAGE plpgsql SET search_path=pg_catalog,app,pg_temp AS $$
DECLARE s app.auth_sessions; g app.grants;
BEGIN
 IF NOT app.customer_ready() THEN RAISE insufficient_privilege; END IF;
 SELECT a.* INTO s FROM app.auth_sessions a JOIN app.users u ON u.id=a.user_id
 JOIN app.identities i ON (i.id,i.user_id)=(a.identity_id,u.id)
 JOIN app.tenants t ON t.id=a.tenant_id AND t.owner_user_id=u.id
 JOIN app.tenant_members m ON m.tenant_id=t.id AND m.user_id=u.id
 WHERE a.token_hash=token AND a.audience='customer' AND a.expires_at>clock_timestamp() AND a.revoked_at IS NULL
 AND u.security_epoch=a.security_epoch AND u.realm='customer' AND t.settings @> '{"development":false}'
 AND t.kind='personal' AND m.role='owner' AND i.state='active' AND u.state='active' AND t.state='active' AND m.state='active'
 FOR SHARE OF a,u,i,t,m;
 IF NOT FOUND THEN RAISE invalid_password; END IF;
 SELECT p.* INTO g FROM app.grants p JOIN app.tenants t ON t.id=p.tenant_id
 WHERE p.tenant_id=s.tenant_id AND p.principal_id=s.user_id AND p.revoked_at IS NULL
 AND (p.expires_at IS NULL OR p.expires_at>clock_timestamp()) AND p.policy_epoch=t.policy_epoch AND p.data_epoch=t.data_epoch
 AND act=ANY(p.actions) AND (p.constraints @> '{"schema_version":1,"execution":false,"cost":0}'
 OR (p.constraints @> '{"schema_version":1,"execution":true}' AND p.expires_at IS NOT NULL
 AND p.actions @> ARRAY['message.send','dm.infer'] AND p.constraints ? 'bot')) FOR SHARE OF p;
 IF NOT FOUND THEN RAISE insufficient_privilege; END IF;
 IF target IS NOT NULL THEN
  PERFORM FROM app.bots b JOIN app.rooms r ON r.id=b.default_dm_id AND r.dm_bot_id=b.id AND r.tenant_id=b.tenant_id
  JOIN app.room_members m ON m.room_id=r.id AND m.user_id=b.owner_user_id AND m.state='active'
  WHERE b.id=target AND b.tenant_id=s.tenant_id AND b.owner_user_id=s.user_id AND b.state='active'
  AND r.kind='dm' AND r.state='active' AND r.owner_user_id=s.user_id FOR SHARE OF r,m;
  IF NOT FOUND THEN RAISE no_data_found; END IF;
 END IF;
 RETURN g;
END $$;

-- Only this owner's current default DM. Runtime works from durable authority,
-- independent of the browser connection. The room serializes audience changes.
CREATE FUNCTION app.dm_scope(t uuid,room uuid,actor uuid) RETURNS jsonb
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
 AND kind='dm' AND state='active' AND dm_bot_id=(g.constraints->>'bot')::uuid FOR UPDATE;
 IF NOT FOUND THEN RAISE insufficient_privilege; END IF;
 SELECT x.* INTO b FROM app.bots x JOIN app.room_members h ON h.room_id=room AND h.user_id=actor
 JOIN app.room_members c ON c.room_id=room AND c.bot_id=x.id
 WHERE x.id=r.dm_bot_id AND x.tenant_id=t AND x.owner_user_id=actor AND x.default_dm_id=room
 AND x.state='active' AND h.state='active' AND c.state='active' AND h.joined_seq<=r.next_message_seq
 AND c.joined_seq<=r.next_message_seq FOR SHARE OF x,h,c;
 IF NOT FOUND THEN RAISE insufficient_privilege; END IF;
 RETURN jsonb_build_object('schema_version',1,'purpose','dm.reply','development',false,'owner',actor,
 'grant',g.id,'revision',g.revision,'security',epoch,'policy',g.policy_epoch,'data',g.data_epoch,
 'bot',b.id,'session',b.main_session_id,'config',b.config_version,'room',room,'audience',r.revision,
 'account',g.constraints->>'account','cost',(g.constraints->>'cost')::bigint);
END $$;

CREATE FUNCTION app.public_view(m app.messages) RETURNS jsonb LANGUAGE sql STABLE AS $$
 SELECT jsonb_build_object('id',m.id,'room_id',m.room_id,'room_seq',m.seq,'sender_kind',m.sender_kind,
 'sender_id',m.sender_id,'body',m.body,'state',m.state,'message_revision',m.message_revision,
 'created_at',m.created_at,'reply_to_id',m.reply_to_id)
$$;
CREATE FUNCTION app.visible(m app.messages,event_name text) RETURNS bigint LANGUAGE plpgsql
 SET search_path=pg_catalog,app,pg_temp AS $$
DECLARE n bigint;
BEGIN
 UPDATE app.visible_streams SET next_seq=next_seq+1 WHERE tenant_id=m.tenant_id
 AND resource_id=m.room_id AND visible_streams.kind='room' RETURNING next_seq-1 INTO STRICT n;
 INSERT INTO app.visible_events(tenant_id,stream_kind,stream_id,seq,event_key,event_type,resource_revision,payload)
 VALUES(m.tenant_id,'room',m.room_id,n,m.id,event_name,m.message_revision,app.public_view(m));
 RETURN n;
END $$;

CREATE FUNCTION app.accept_message(token bytea,room uuid,k text,txt text,account text,cap int) RETURNS jsonb
 LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE g app.grants:=app.authorize(token,'message.send',NULL); t uuid:=g.tenant_id; u uuid:=g.principal_id;
 auth jsonb; prior app.request_receipts; m app.messages; v bigint; n bigint; ev uuid:=uuidv7(); root uuid;
 d bytea:=sha256(convert_to(jsonb_build_array(room,txt)::text,'UTF8')); data jsonb; result jsonb;
BEGIN
 IF txt IS NULL OR btrim(txt)='' OR octet_length(txt)>1024 OR cap IS NULL OR cap NOT BETWEEN 1 AND 4096 THEN RAISE check_violation; END IF;
 auth:=app.dm_scope(t,room,u);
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
 INSERT INTO app.messages(tenant_id,room_id,seq,sender_kind,sender_id,client_key,request_hash,body,state)
 VALUES(t,room,n,'user',u,k,d,txt,'published') RETURNING * INTO m;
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

CREATE FUNCTION app.read_message(token bytea,room uuid,msg uuid) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,pg_temp AS $$
DECLARE g app.grants:=app.authorize(token,'bot.read',NULL); result jsonb;
BEGIN
 SELECT app.public_view(m) INTO STRICT result FROM app.messages m JOIN app.room_members h ON h.room_id=m.room_id
 JOIN app.rooms r ON r.id=h.room_id JOIN app.bots b ON b.default_dm_id=r.id AND b.id=r.dm_bot_id
 WHERE m.tenant_id=g.tenant_id AND h.user_id=g.principal_id AND h.state='active' AND r.owner_user_id=h.user_id
 AND b.state='active' AND r.state='active' AND m.room_id=room AND m.id=msg AND m.seq>=h.joined_seq FOR SHARE OF r,h,b,m;
 RETURN result;
END $$;
GRANT EXECUTE ON FUNCTION app.accept_message(bytea,uuid,text,text,text,int),app.read_message(bytea,uuid,uuid) TO hisuda_api;

-- Build the release proof from the original input. No model supplied source
-- list, continuation, hidden Main history or cross-room cache is eligible.
CREATE FUNCTION app.dm_manifest(root uuid,sid uuid,spec jsonb) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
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
 OR spec->>'OutputMode' IS DISTINCT FROM 'publish_complete'
 OR spec->>'SourceSnapshotRef' IS DISTINCT FROM src OR spec->>'RequestSourceManifestRef' IS DISTINCT FROM fingerprint
 OR spec->>'AudienceScopeRef' IS DISTINCT FROM audience OR spec->>'ReleaseManifestRef' IS DISTINCT FROM fingerprint
 OR spec->'InputIDs' IS DISTINCT FROM jsonb_build_array(m.id)
 OR spec->'Messages' IS DISTINCT FROM jsonb_build_array(jsonb_build_object('role','user','content',m.body))
 OR jsonb_array_length(spec->'ToolSpecs') IS DISTINCT FROM 1 OR spec#>>'{ToolSpecs,0,Name}' IS DISTINCT FROM 'SendMessage'
 OR spec#>>'{ToolSpecs,0,Target}' IS DISTINCT FROM audience OR spec#>>'{ToolSpecs,0,Executor}' IS DISTINCT FROM 'product')
 THEN RAISE insufficient_privilege; END IF;
 RETURN jsonb_build_object('read_scope',src,'audience_scope',audience,'request_source_manifest',a,
 'release_manifest',fingerprint,'body',m.body);
END $$;
GRANT EXECUTE ON FUNCTION app.dm_manifest(uuid,uuid,jsonb) TO hisuda_execution;

CREATE OR REPLACE FUNCTION app.reserve_model(f run.effects) RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE
 g run.root_scopes; en app.entitlements; q app.quota_periods; a app.ledger_accounts; h app.reservations;
 s jsonb:=f.args_ref->'spec'; price jsonb; bound int; amount bigint; held bigint; used bigint; tokens bigint;
 expiry timestamptz; now_at timestamptz:=clock_timestamp();
BEGIN
 IF session_user<>'hisuda_runtime' OR f.state<>'prepared' OR f.kind<>'model'
 OR s->>'ModelConfigVersion' IS DISTINCT FROM (CASE WHEN jsonb_typeof(s->'ToolSpecs')='array' AND s->'ToolSpecs'<>'[]'::jsonb
 AND s->>'Purpose'='dm.reply' THEN 'openai-astra-chat-low-v1+responses-send-v1'
 WHEN jsonb_typeof(s->'ToolSpecs')='array' AND s->'ToolSpecs'<>'[]'::jsonb THEN 'openai-astra-chat-low-v1+responses-multiply-v1' ELSE 'openai-astra-chat-low-v1' END)
 OR (s->>'ModelRef',s->>'Purpose',s->>'OutputLimit')
 IS DISTINCT FROM ('gpt-6.3-astra'::text,(SELECT CASE WHEN authority_snapshot->>'purpose'='dm.reply' THEN 'dm.reply' ELSE 'dev_chat' END FROM run.root_scopes WHERE id=f.root_id),'512'::text)
 OR (s->>'RequestID')::uuid IS DISTINCT FROM f.request_id OR (s->>'RootID')::uuid IS DISTINCT FROM f.root_id
 OR coalesce(s->>'Account','') !~ '^[a-f0-9]{64}$' OR jsonb_typeof(s->'Messages') IS DISTINCT FROM 'array'
 THEN RAISE SQLSTATE 'HS005'; END IF;
 SELECT * INTO STRICT g FROM run.root_scopes WHERE tenant_id=f.tenant_id AND id=f.root_id AND state='active' AND deadline>now_at;
 IF s->>'Purpose'='dm.reply' THEN
  PERFORM app.dm_manifest(f.root_id,f.session_id,s);
 END IF;
 SELECT * INTO STRICT en FROM app.entitlements WHERE tenant_id=f.tenant_id AND grant_key='dev-model' AND state='active'
 AND effective_from<=now_at AND effective_until>now_at AND source_kind=CASE WHEN s->>'Purpose'='dm.reply' THEN 'dm_test' ELSE 'dev' END;
 SELECT * INTO STRICT a FROM app.ledger_accounts WHERE tenant_id=f.tenant_id AND owner_id=en.beneficiary_id AND kind='payer' AND unit=g.cost_unit;
 SELECT * INTO STRICT q FROM app.quota_periods WHERE tenant_id=f.tenant_id AND beneficiary_id=en.beneficiary_id
 AND quota_key='advanced.week' AND unit='tokens' AND period_start<=now_at AND period_end>now_at AND effective_policy_digest=en.policy_digest;
 price:=en.benefits_snapshot;
 -- Conservative input envelope in bytes, plus framing and full output. Never use it as measured usage.
 bound:=octet_length((s->'Messages')::text)+coalesce(octet_length((s->'ToolSpecs')::text),0)+256;
 amount:=bound*(price->>'input')::bigint+512*(price->>'output')::bigint;
 expiry:=least(g.deadline,en.effective_until,q.period_end,(s->>'Deadline')::timestamptz);
 IF expiry<=now_at OR amount IS NULL OR amount<=0 OR g.cost_limit_micro<=0 OR
 (g.payer_account_id IS NOT NULL AND g.payer_account_id<>a.id) OR
 (s->>'Deadline') IS NULL OR (s->>'Deadline')::timestamptz>expiry THEN RAISE SQLSTATE 'HS005'; END IF;
 SELECT * INTO h FROM app.reservations WHERE tenant_id=f.tenant_id AND effect_id=f.id;
 IF FOUND THEN
  IF h.request_hash<>f.intent_hash OR h.state<>'open' OR h.expires_at<=now_at OR h.payer_account_id<>a.id OR h.quota_period_id<>q.id
   OR h.price_ref<>price->>'price' THEN RAISE SQLSTATE 'HS005'; END IF;
  RETURN h.id;
 END IF;
 SELECT coalesce(sum(reserved_amount),0) INTO held FROM app.reservations
 WHERE tenant_id=f.tenant_id AND payer_account_id=a.id AND state IN ('open','disputed');
 SELECT coalesce(sum(CASE WHEN state='settled' THEN consumed_amount ELSE reserved_amount END),0),
 coalesce(sum(CASE WHEN state='settled' THEN (SELECT (v.measurement->>'Input')::bigint+(v.measurement->>'Output')::bigint
 FROM app.usage u JOIN app.usage_revisions v ON v.usage_id=u.id AND v.revision=u.current_revision
 WHERE u.effect_id=reservations.effect_id) ELSE reserved_tokens END),0)
 INTO used,tokens FROM app.reservations WHERE tenant_id=f.tenant_id AND root_id=f.root_id AND state<>'released';
 IF held+amount>a.balance_micro OR used+amount>g.cost_limit_micro OR tokens+bound+512>g.token_limit
 OR q.used_units+q.reserved_units+bound+512>q.limit_units THEN RAISE SQLSTATE 'HS005'; END IF;
 UPDATE run.root_scopes SET payer_account_id=a.id WHERE id=g.id AND payer_account_id IS NULL;
 INSERT INTO app.reservations(tenant_id,payer_account_id,root_id,effect_id,request_key,request_hash,unit,
 reserved_amount,reserved_tokens,price_ref,limit_snapshot,state,expires_at,quota_period_id)
 VALUES(f.tenant_id,a.id,g.id,f.id,f.operation_key,f.intent_hash,g.cost_unit,amount,bound+512,price->>'price',
 jsonb_build_object('price',price,'account',s->>'Account','purpose',s->>'Purpose','config',s->>'ModelConfigVersion',
 'cost_limit_micro',g.cost_limit_micro,'token_limit',g.token_limit,'quota_allocations',jsonb_build_array(jsonb_build_object(
 'quota_period_id',q.id,'reserved_units',bound+512,'unit',q.unit,'quota_key',q.quota_key))),'open',expiry,q.id) RETURNING id INTO h.id;
 UPDATE app.quota_periods SET reserved_units=reserved_units+bound+512 WHERE id=q.id;
 RETURN h.id;
END $$;

SET LOCAL ROLE hisuda_execution;
-- Isolate controlled CLI work while sharing the single fair picker.
CREATE OR REPLACE FUNCTION run.pick(wanted uuid,worker uuid,p jsonb)
 RETURNS TABLE(event_id uuid,generation bigint,reason text)
 LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE s run.sessions; lane text; scope run.dispatch_scopes; e run.events;
 cap int:=(p->>'Capacity')::int; instant timestamptz:=clock_timestamp(); active boolean; demand int;
 used int; back int; reserved int; borrowed timestamptz; frontier numeric; rejoin boolean;
BEGIN
 IF cap IS NULL OR cap NOT BETWEEN 0 AND 256 OR worker IS NULL THEN RAISE check_violation; END IF;
 IF session_user='hisuda_api' AND wanted IS NULL AND run.schema_ready() THEN
  lane:='product';
 ELSIF session_user='hisuda_runtime' THEN
  lane:='runtime';
  IF p @> '{"DM":true}' THEN
   IF wanted IS NOT NULL OR NOT run.schema_ready() OR current_database()<>'hisuda_test' THEN RAISE insufficient_privilege; END IF;
  ELSE s:=run.dev_main(); END IF;
 ELSE RAISE insufficient_privilege; END IF;
 -- Same-run steering transfers no second admission.
 IF lane='runtime' AND EXISTS(SELECT FROM run.events q JOIN run.runs a ON a.root_id=q.root_id
 WHERE q.id=wanted AND q.bot_id=s.bot_id AND q.state='ready' AND q.consumer=lane AND a.state='active'
 AND a.claim_owner=worker AND a.claim_until>instant AND a.session_id=s.id) THEN
  UPDATE run.events SET state='claimed',claim_owner=worker,claim_generation=claim_generation+1,
   claim_until=instant+interval '5 seconds',attempts=attempts+1 WHERE id=wanted AND state='ready'
   RETURNING id,claim_generation INTO event_id,generation;
  IF FOUND THEN reason:='attached';RETURN NEXT; RETURN; END IF;
 END IF;
 IF wanted IS NOT NULL AND NOT EXISTS(SELECT FROM run.events WHERE id=wanted AND bot_id=s.bot_id AND consumer=lane AND source='dev_chat') THEN RAISE insufficient_privilege; END IF;
 -- Serialize only the short pool accounting step. No model work runs under this lock.
 PERFORM pg_advisory_xact_lock(70401);
 instant:=clock_timestamp();
 SELECT count(*),count(*) FILTER(WHERE NOT foreground) INTO used,back FROM run.occupancy;
 SELECT min(d.virtual_finish) INTO frontier FROM run.dispatch_scopes d WHERE d.consumer=lane
 AND d.last_served_at>instant-interval '1 minute';
 frontier:=coalesce(frontier,0);
 reason:='execution_capacity';generation:=0;event_id:=wanted;
 IF used<cap THEN
 FOR scope IN SELECT d.* FROM run.dispatch_scopes d WHERE d.consumer=lane
 AND EXISTS(SELECT FROM run.events q WHERE q.tenant_id=d.tenant_id AND q.consumer=d.consumer
 AND (lane<>'runtime' OR (q.source='dm')=(p @> '{"DM":true}')) AND q.available_at<=instant
 AND (q.state='ready' OR (q.state='claimed' AND q.claim_until<=instant)))
 ORDER BY CASE WHEN coalesce(last_served_at<instant-interval '1 minute',d.created_at>(SELECT min(ds.last_served_at) FROM run.dispatch_scopes ds WHERE ds.consumer=lane)) THEN greatest(virtual_finish,frontier) ELSE virtual_finish END,
 last_served_at NULLS FIRST,d.tenant_id FOR UPDATE SKIP LOCKED LIMIT 64 LOOP
  SELECT count(*) INTO scope.active_admissions FROM run.occupancy WHERE tenant_id=scope.tenant_id AND consumer=lane;
  IF scope.active_admissions>=scope.admission_limit THEN reason:='tenant_capacity';CONTINUE; END IF;
  SELECT count(DISTINCT bot_id) INTO demand FROM (
    SELECT bot_id FROM run.occupancy WHERE foreground AND tenant_id=scope.tenant_id
    UNION ALL SELECT bot_id FROM run.events WHERE tenant_id=scope.tenant_id AND foreground AND consumer=lane
    AND state='ready' AND available_at<=instant AND (deadline IS NULL OR deadline>instant)) z;
  active:=demand>0 OR coalesce(scope.last_human_at>instant-make_interval(secs=>(p->>'Active')::int),false);
  reserved:=least(cap,(p->>'Max')::int,greatest((p->>'Min')::int,demand));
  FOR e IN SELECT q.* FROM run.events q WHERE q.consumer=lane
   AND (lane<>'runtime' OR (q.source='dm')=(p @> '{"DM":true}')) AND q.tenant_id=scope.tenant_id AND q.available_at<=instant
   AND (q.state='ready' OR (q.state='claimed' AND q.claim_until<=instant))
   ORDER BY (NOT q.foreground AND back+1>cap-reserved AND (active OR (cap>1 AND NOT (p->>'Borrow')::boolean)
     OR q.bounded_step_ms IS NULL OR q.bounded_step_ms>(p->>'BorrowMS')::int)),
     EXISTS(SELECT FROM run.occupancy o WHERE o.bot_id=q.bot_id),
     greatest(0,q.priority-floor(extract(epoch FROM instant-q.created_at)/(p->>'Aging')::int)
      - CASE WHEN q.deadline<=instant+interval '5 seconds' THEN 2 ELSE 0 END),
      q.deadline NULLS LAST,q.created_at,q.id FOR UPDATE SKIP LOCKED LIMIT 64 LOOP
   IF e.deadline<=instant OR e.created_at+make_interval(secs=>(p->>'Wait')::int)<=instant OR
   EXISTS(SELECT FROM run.root_scopes WHERE id=e.root_id AND (state<>'active' OR deadline<=instant)) THEN
    UPDATE run.events SET state='dead',claim_owner=NULL,claim_until=NULL,last_error='deadline_or_closed' WHERE id=e.id;
    CONTINUE;
   END IF;
   IF lane='runtime' AND (EXISTS(SELECT FROM run.occupancy WHERE bot_id=e.bot_id AND consumer=lane) OR EXISTS(SELECT FROM run.bot_leases WHERE bot_id=e.bot_id AND expires_at>instant)) THEN
    reason:='bot_busy';CONTINUE;
   END IF;
   borrowed:=NULL;
   IF NOT e.foreground AND back+1>cap-reserved THEN
    IF active OR (cap>1 AND NOT (p->>'Borrow')::boolean) OR e.bounded_step_ms IS NULL OR e.bounded_step_ms>(p->>'BorrowMS')::int THEN
     reason:='foreground_reserve';CONTINUE;
    END IF;
    borrowed:=instant+e.bounded_step_ms*interval '1 millisecond';
   END IF;
   IF wanted IS NOT NULL AND e.id<>wanted THEN
    reason:='fair_turn';RETURN NEXT;RETURN;
   END IF;
   UPDATE run.events SET state='claimed',claim_owner=worker,claim_generation=claim_generation+1,
    claim_until=instant+interval '5 seconds',attempts=attempts+1,revision=revision+1,borrowed_until=borrowed,
    policy_version=scope.policy_version,last_error=NULL WHERE id=e.id RETURNING id,claim_generation INTO event_id,generation;
   rejoin:=coalesce(scope.last_served_at<instant-interval '1 minute',
    scope.created_at>(SELECT min(last_served_at) FROM run.dispatch_scopes WHERE consumer=lane));
   UPDATE run.dispatch_scopes SET active_admissions=scope.active_admissions+1,
    virtual_finish=(CASE WHEN rejoin THEN greatest(virtual_finish,frontier) ELSE virtual_finish END)+1.0/weight,
    last_served_at=instant,revision=revision+1 WHERE tenant_id=e.tenant_id AND consumer=lane;
   reason:='claimed';RETURN NEXT;RETURN;
  END LOOP;
 END LOOP;
 END IF;
 IF wanted IS NOT NULL THEN UPDATE run.events SET last_error=reason WHERE id=wanted AND state='ready'; END IF;
 RETURN NEXT;
END $$;

CREATE FUNCTION run.input_session(ev uuid) RETURNS run.sessions LANGUAGE plpgsql
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE s run.sessions;
BEGIN
 SELECT v.* INTO s FROM run.events e JOIN run.root_scopes g ON g.id=e.root_id AND g.origin_event_id=e.id
 JOIN run.sessions v ON v.id=(g.authority_snapshot->>'session')::uuid AND v.bot_id=e.bot_id AND v.tenant_id=e.tenant_id
 WHERE e.id=ev AND e.source='dm' AND e.consumer='runtime' AND v.state='active' AND v.kind='main'
 AND v.scope_ref->>'purpose'='personal' AND g.authority_snapshot->>'purpose'='dm.reply';
 IF FOUND THEN RETURN s; END IF;
 RETURN run.dev_main();
END $$;

CREATE OR REPLACE FUNCTION run.admit(ev uuid, worker uuid, gen bigint, expected bigint, current_run uuid, current_gen bigint, pending text)
RETURNS TABLE(rid uuid,root uuid,run_gen bigint,head bigint)
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE s run.sessions:=run.input_session(ev); g run.root_scopes; e run.events; b run.bot_leases; a run.runs;
 expiry timestamptz; h run.history_entries; data jsonb; resume boolean:=ev IS NULL;
BEGIN
 IF resume THEN
  SELECT * INTO STRICT h FROM run.history_entries WHERE session_id=s.id AND entry_key='input/'||pending
  AND NOT (s.input_watermarks->'processed' ? pending);
  ev:=h.source_event_id;
  IF ev IS NULL THEN
   -- A v2 input predates events. Bind a recovery event without rewriting its history.
   data:=jsonb_build_object('schema_version',1,'legacy',h.id);
   SELECT id INTO ev FROM run.events WHERE tenant_id=s.tenant_id AND source='legacy' AND dedupe_key=pending;
   IF NOT FOUND THEN
    ev:=uuidv7();
    INSERT INTO run.root_scopes(tenant_id,origin_event_id,authority_snapshot,token_limit,deadline)
    VALUES(s.tenant_id,ev,'{"schema_version":1,"development":true}',4096,clock_timestamp()+interval '1 hour') RETURNING id INTO root;
    INSERT INTO run.dispatch_scopes(tenant_id,consumer) VALUES(s.tenant_id,'runtime') ON CONFLICT DO NOTHING;
    INSERT INTO run.events(id,tenant_id,consumer,source,kind,dedupe_key,payload_hash,payload,root_id,bot_tenant_id,bot_id,state)
    VALUES(ev,s.tenant_id,'runtime','legacy','resume',pending,encode(sha256(convert_to(data::text,'UTF8')),'hex'),data,root,s.bot_tenant_id,s.bot_id,'done');
   END IF;
  END IF;
 END IF;
 SELECT * INTO STRICT e FROM run.events WHERE id=ev AND tenant_id=s.tenant_id AND bot_id=s.bot_id AND consumer='runtime';
 root:=e.root_id;
 IF current_run IS NULL THEN
  g:=run.lock_scope(s,root);
  IF g.state<>'active' OR g.deadline<=clock_timestamp() THEN RAISE SQLSTATE 'HS002'; END IF;
  SELECT * INTO STRICT s FROM run.sessions WHERE id=s.id;
  IF s.next_seq<>expected THEN RAISE SQLSTATE 'HS002'; END IF;
  IF s.writer_until>clock_timestamp() THEN RAISE lock_not_available; END IF;
  IF resume AND s.input_watermarks->'processed' ? pending THEN RAISE SQLSTATE 'HS002'; END IF;
  expiry:=least(clock_timestamp()+interval '15 seconds',g.deadline);
  rid:=uuidv7();
  INSERT INTO run.bot_leases(bot_tenant_id,bot_id,owner_run_id,epoch,expires_at)
  VALUES(s.bot_tenant_id,s.bot_id,rid,1,expiry) ON CONFLICT(bot_id) DO UPDATE
  SET owner_run_id=excluded.owner_run_id,epoch=run.bot_leases.epoch+1,expires_at=expiry,revision=run.bot_leases.revision+1
  WHERE run.bot_leases.expires_at IS NULL OR run.bot_leases.expires_at<=clock_timestamp() RETURNING * INTO b;
  IF NOT FOUND THEN RAISE lock_not_available; END IF;
  UPDATE run.sessions SET writer_epoch=writer_epoch+1,writer_owner=rid,writer_until=expiry,revision=revision+1 WHERE id=s.id RETURNING * INTO s;
  UPDATE run.runs SET state='interrupted',ended_at=clock_timestamp(),revision=revision+1
  WHERE session_id=s.id AND state='active' AND claim_until<=clock_timestamp();
  run_gen:=b.epoch;
  INSERT INTO run.runs(id,tenant_id,root_id,session_id,event_refs,claim_owner,claim_generation,claim_until,
  session_writer_epoch,bot_lease_epoch,root_cancel_epoch,checkpoint)
  VALUES(rid,s.tenant_id,root,s.id,ARRAY[ev],worker,run_gen,expiry,s.writer_epoch,b.epoch,g.cancel_epoch,'{"schema_version":1}');
 ELSE
  a:=run.fence(current_run,worker,current_gen);
  IF a.root_id<>root OR resume THEN RAISE SQLSTATE 'HS002'; END IF;
  SELECT * INTO STRICT s FROM run.sessions WHERE id=s.id AND next_seq=expected;
  rid:=a.id; run_gen:=a.claim_generation;
  UPDATE run.runs SET event_refs=array_append(event_refs,ev) WHERE id=a.id;
 END IF;
 head:=s.next_seq;
 IF NOT resume THEN
  head:=run.write_fact(s,rid,root,ev,'input/'||e.dedupe_key,e.payload->'input');
  UPDATE run.events SET state='done',claim_owner=NULL,claim_until=NULL,revision=revision+1
  WHERE id=ev AND state='claimed' AND claim_owner=worker AND claim_generation=gen AND claim_until>clock_timestamp();
  IF NOT FOUND THEN RAISE SQLSTATE 'HS002'; END IF;
 END IF;
 RETURN NEXT;
END $$;
CREATE OR REPLACE FUNCTION run.admit_checked(ev uuid,worker uuid,gen bigint,expected bigint,current_run uuid,
 current_gen bigint,pending text,capacity integer)
RETURNS TABLE(rid uuid,root uuid,run_gen bigint,head bigint)
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE s run.sessions:=run.input_session(ev);
BEGIN
 IF s.scope_ref->>'purpose'<>'dev_chat' THEN RAISE insufficient_privilege; END IF;
 IF capacity IS NULL OR capacity NOT BETWEEN 1 AND 256 THEN RAISE lock_not_available; END IF;
 SELECT x.* INTO STRICT rid,root,run_gen,head FROM run.admit(ev,worker,gen,expected,current_run,current_gen,pending) x;
 IF current_run IS NULL THEN
  PERFORM pg_advisory_xact_lock(70401);
  IF (SELECT count(*) FROM run.occupancy)>capacity THEN RAISE lock_not_available; END IF;
  UPDATE run.dispatch_scopes SET active_admissions=(SELECT count(*) FROM run.occupancy WHERE consumer='runtime' AND tenant_id=s.tenant_id)
  WHERE tenant_id=s.tenant_id AND consumer='runtime';
 END IF;
 RETURN NEXT;
END $$;

CREATE FUNCTION run.admit_dm(ev uuid,worker uuid,gen bigint,account text)
 RETURNS TABLE(rid uuid,root uuid,run_gen bigint,head bigint,sid uuid,manifest jsonb)
 LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE e run.events; s run.sessions;
BEGIN
 SELECT * INTO STRICT e FROM run.events WHERE id=ev AND source='dm' AND consumer='runtime' AND state='claimed'
 AND claim_owner=worker AND claim_generation=gen AND claim_until>clock_timestamp();
 s:=run.input_session(ev);
 BEGIN
  manifest:=app.dm_manifest(e.root_id,s.id,NULL);
  IF manifest#>>'{request_source_manifest,account}' IS DISTINCT FROM account
  OR manifest#>>'{request_source_manifest,source}' IS DISTINCT FROM e.dedupe_key
  OR manifest->>'body' IS DISTINCT FROM e.payload#>>'{input,message,content}' THEN RAISE insufficient_privilege; END IF;
 EXCEPTION WHEN insufficient_privilege OR no_data_found THEN
  UPDATE run.events SET state='dead',last_error='dm_authority_changed',claim_owner=NULL,claim_until=NULL
   WHERE id=ev AND state='claimed' AND claim_owner=worker AND claim_generation=gen AND claim_until>clock_timestamp();
  RETURN;
 END;
 sid:=s.id;
 SELECT x.* INTO STRICT rid,root,run_gen,head FROM run.admit(ev,worker,gen,s.next_seq,NULL,0,NULL) x;
 RETURN NEXT;
END $$;
GRANT EXECUTE ON FUNCTION run.admit_dm(uuid,uuid,bigint,text) TO hisuda_runtime;

CREATE FUNCTION run.run_session(rid uuid) RETURNS run.sessions LANGUAGE plpgsql
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE s run.sessions;
BEGIN
 SELECT v.* INTO s FROM run.runs r JOIN run.sessions v ON v.id=r.session_id
 JOIN run.root_scopes g ON g.id=r.root_id AND g.tenant_id=v.tenant_id
 WHERE r.id=rid AND v.scope_ref->>'purpose'='personal' AND g.authority_snapshot->>'purpose'='dm.reply'
 AND v.id=(g.authority_snapshot->>'session')::uuid AND run.schema_ready();
 IF FOUND THEN RETURN s; END IF;
 RETURN run.dev_main();
END $$;
CREATE OR REPLACE FUNCTION run.fence(rid uuid, worker uuid, gen bigint) RETURNS run.runs
LANGUAGE plpgsql SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE s run.sessions:=run.run_session(rid); g run.root_scopes; a run.runs;
BEGIN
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
CREATE OR REPLACE FUNCTION run.running(rid uuid,worker uuid,gen bigint) RETURNS boolean
 LANGUAGE sql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
 SELECT EXISTS(SELECT FROM run.run_session(rid) s JOIN run.runs r ON r.session_id=s.id
 JOIN run.root_scopes g ON g.id=r.root_id JOIN run.bot_leases b ON b.bot_id=s.bot_id
 WHERE r.id=rid AND r.claim_owner=worker AND r.claim_generation=gen AND r.state='active'
 AND g.state='active' AND r.root_cancel_epoch=g.cancel_epoch AND s.writer_owner=rid AND b.owner_run_id=rid
 AND s.writer_epoch=r.session_writer_epoch AND b.epoch=r.bot_lease_epoch
 AND least(r.claim_until,b.expires_at,s.writer_until,g.deadline)>clock_timestamp())
$$;
CREATE OR REPLACE FUNCTION run.late_fact(op text,attempt bigint,rid uuid,worker uuid,proof jsonb) RETURNS boolean
 LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE s run.sessions:=run.run_session(rid); observation jsonb;
BEGIN
 observation:=jsonb_build_object('phase','late','generation',attempt,'run',rid,'proof',proof);
 UPDATE run.effects f SET dispatch_evidence=jsonb_set(dispatch_evidence,'{events}',(dispatch_evidence->'events')||observation)
 WHERE f.session_id=s.id AND f.operation_key=op AND f.executor='runtime'
 AND f.dispatch_evidence->'events' @> jsonb_build_array(jsonb_build_object('run',rid,'generation',attempt,'phase','authorized'))
 AND EXISTS(SELECT FROM run.runs WHERE id=rid AND session_id=s.id AND claim_owner=worker)
 AND NOT (f.dispatch_evidence->'events' @> jsonb_build_array(observation));
 RETURN FOUND;
END $$;
SET LOCAL ROLE hisuda_owner;

-- Seal one product intent with the real model call. Ordinary assistant text
-- cannot enter this path. The terminal result is paired only once below.
CREATE FUNCTION app.seal_send() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE m run.effects; c jsonb:=NEW.body#>'{message,call}'; d text; args jsonb;
BEGIN
 SELECT * INTO m FROM run.effects WHERE kind='model' AND root_id=NEW.root_id AND session_id=NEW.session_id
 AND request_id=NEW.request_id AND originating_run_id=NEW.run_id AND args_ref#>>'{spec,Purpose}'='dm.reply';
 IF NOT FOUND THEN RETURN NEW; END IF;
 IF m.state<>'succeeded' OR m.receipt->>'finish' IS DISTINCT FROM 'tool_calls'
 OR c->>'Name' IS DISTINCT FROM 'SendMessage' OR c->>'ID' IS DISTINCT FROM NEW.call_id THEN RAISE check_violation; END IF;
 args:=jsonb_build_object('schema_version',1,'model',m.id,'call',c);
 d:=encode(sha256(convert_to(args::text,'UTF8')),'hex');
 INSERT INTO run.effects(tenant_id,executor,kind,operation_key,intent_hash,root_id,session_id,request_id,call_id,
 originating_run_id,action,tool_name,tool_version,args_ref,args_hash,replay_policy)
 VALUES(m.tenant_id,'product','tool','send/'||m.request_id||'/'||NEW.call_id,d,m.root_id,m.session_id,
 m.request_id,NEW.call_id,m.originating_run_id,'SendMessage','SendMessage','1',args,d,'query');
 RETURN NEW;
END $$;
CREATE TRIGGER seal_send AFTER INSERT ON run.history_entries FOR EACH ROW
 WHEN (NEW.entry_kind='tool_call') EXECUTE FUNCTION app.seal_send();

CREATE FUNCTION app.publish(a run.runs,req uuid,cid text,txt text,worker uuid,expected bigint)
 RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE f run.effects; m run.effects; permit jsonb; room uuid; n bigint; v bigint; msg app.messages;
 result jsonb; args jsonb; src uuid;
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
 INSERT INTO app.messages(tenant_id,room_id,seq,sender_kind,sender_id,client_key,request_hash,body,state,effect_id,originating_run_id,reply_to_id)
 VALUES(a.tenant_id,room,n,'bot',(permit#>>'{request_source_manifest,bot}')::uuid,f.operation_key,decode(f.intent_hash,'hex'),
 txt,'published',f.id,f.originating_run_id,src) RETURNING * INTO msg;
 v:=app.visible(msg,'message.published');
 result:=jsonb_build_object('schema_version',1,'message_id',msg.id,'room_seq',n,'visible_seq',v,'message_revision',msg.message_revision);
 INSERT INTO app.publications(tenant_id,room_id,message_id,effect_id,model_id,stream_key,permit,receipts)
 VALUES(a.tenant_id,room,msg.id,f.id,m.id,f.operation_key,permit||jsonb_build_object('publication_effect_id',f.id,
 'initiating_request_id',req,'model_request_id',req),result);
 UPDATE run.effects SET state='succeeded',dispatch_owner=NULL,dispatch_until=NULL,receipt=result,revision=revision+1
 WHERE id=f.id AND state='dispatching' AND dispatch_owner=worker AND dispatch_generation=1
 AND revision=expected+1 AND dispatch_until>clock_timestamp() AND cancel_requested_at IS NULL;
 IF NOT FOUND THEN RAISE SQLSTATE 'HS003'; END IF;
 RETURN result;
END $$;
GRANT EXECUTE ON FUNCTION app.publish(run.runs,uuid,text,text,uuid,bigint) TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE FUNCTION run.send_message(rid uuid,worker uuid,gen bigint,req uuid,cid text,txt text,head bigint)
 RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
<<receipt_value>>
DECLARE a run.runs:=run.fence(rid,worker,gen); s run.sessions; receipt jsonb;
 key text:='tool_result/'||replace(req::text,'-','')||'/'||cid; input text;
BEGIN
 SELECT * INTO STRICT s FROM run.sessions WHERE id=a.session_id AND scope_ref->>'purpose'='personal';
 BEGIN
  receipt:=app.publish(a,req,cid,txt,worker,1);
 EXCEPTION WHEN insufficient_privilege OR no_data_found OR check_violation THEN
  receipt:='{"schema_version":1,"code":"send_denied"}';
  UPDATE run.effects SET state='failed',receipt=receipt_value.receipt,revision=revision+1
   WHERE root_id=a.root_id AND session_id=a.session_id AND request_id=req AND call_id=cid
   AND executor='product' AND action='SendMessage' AND state='prepared' AND dispatch_generation=0;
  IF NOT FOUND THEN RAISE; END IF;
 END;
 IF EXISTS(SELECT FROM run.history_entries WHERE session_id=s.id AND entry_key=key AND root_id=a.root_id)
 THEN RETURN receipt; END IF;
 IF s.next_seq<>head THEN RAISE SQLSTATE 'HS002'; END IF;
 PERFORM run.write_fact(s,rid,a.root_id,NULL,key,jsonb_build_object('kind','tool_result','request',replace(req::text,'-',''),
 'call',cid,'message',jsonb_build_object('role','tool','tool_call_id',cid,'content',receipt::text)));
 SELECT authority_snapshot->>'source' INTO STRICT input FROM run.root_scopes WHERE id=a.root_id;
 UPDATE run.sessions SET input_watermarks=jsonb_set(input_watermarks,'{processed}',(input_watermarks->'processed')||to_jsonb(input)) WHERE id=s.id;
 RETURN receipt;
END $$;
-- A lost acknowledgement permits a scoped query only.
CREATE FUNCTION run.send_receipt(rid uuid,worker uuid,gen bigint,req uuid,cid text)
 RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE f run.effects; spec jsonb;
BEGIN
 SELECT x.* INTO STRICT f FROM run.effects x JOIN run.runs a ON a.id=x.originating_run_id
 WHERE a.id=rid AND a.claim_owner=worker AND a.claim_generation=gen AND x.request_id=req
 AND x.call_id=cid AND x.executor='product' AND x.action='SendMessage' AND x.state='succeeded';
 SELECT args_ref->'spec' INTO STRICT spec FROM run.effects WHERE id=(f.args_ref->>'model')::uuid AND kind='model';
 PERFORM app.dm_manifest(f.root_id,f.session_id,spec);
 RETURN f.receipt;
END $$;
GRANT EXECUTE ON FUNCTION run.send_receipt(uuid,uuid,bigint,uuid,text) TO hisuda_runtime;
GRANT EXECUTE ON FUNCTION run.send_message(uuid,uuid,bigint,uuid,text,text,bigint) TO hisuda_runtime;
SET LOCAL ROLE hisuda_owner;
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;
-- +goose StatementEnd

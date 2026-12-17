-- +goose Up
-- +goose StatementBegin
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.schema_ready() RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,pg_temp AS $$
 SELECT (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS NOT DISTINCT FROM ARRAY(SELECT generate_series(0,36)::bigint)
$$;
SET LOCAL ROLE hisuda_owner;
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;

-- 旧接口允许直接指定用户、Effect 和观察结果，撤权后只走 product。
REVOKE EXECUTE ON FUNCTION app.claim_personal_box(uuid,uuid,uuid,int,int,int),
 app.update_box_state(uuid,bigint,text,text,text,uuid) FROM hisuda_runtime,hisuda_api;
-- 先建立新约束。旧库如已有冲突必须先对账，禁止任选一台继续。
CREATE UNIQUE INDEX personal_computer_live ON app.boxes(owner_account_id)
 WHERE scope_kind='personal' AND box_kind='computer' AND observed_state<>'destroyed';
DROP INDEX app.boxes_personal_computer_once;
ALTER TABLE app.boxes ADD COLUMN active_effect uuid,
 ADD FOREIGN KEY (tenant_id,active_effect) REFERENCES run.effects(tenant_id,id);
ALTER TABLE app.resource_reservations
 ADD FOREIGN KEY (tenant_id,resource_ref) REFERENCES app.boxes(tenant_id,id),
 ADD FOREIGN KEY (tenant_id,effect_id) REFERENCES run.effects(tenant_id,id) NOT VALID;
-- 35 允许孤立的合成预留。历史只读，不能据其释放生产资源。
CREATE INDEX box_resource_holds ON app.resource_reservations(tenant_id,resource_ref) WHERE state<>'released';

CREATE FUNCTION app.box_authority(tok bytea, bot uuid, req jsonb) RETURNS app.grants
 LANGUAGE plpgsql SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE a text:=req->>'action'; g app.grants; f app.files; t run.tasks;
BEGIN
 IF bot IS NULL OR a IS NULL OR a NOT IN ('open','connect','destroy','shell','pty','input','resize','poll','kill','mount','save','probe')
 THEN RAISE check_violation; END IF;
 g:=app.authorize(tok,CASE WHEN a IN ('open','connect','destroy','probe') THEN 'box.control' ELSE 'box.work' END,bot);
 IF current_database()<>'hisuda_test' OR NOT coalesce((g.constraints->'box_bots') ? bot::text,false)
 OR NOT g.constraints @> '{"box_profile":"headless","box_cost":0}' THEN RAISE insufficient_privilege; END IF;
 IF a IN ('save','mount') THEN
  IF NOT g.actions @> ARRAY['files.read','files.write','box.files'] THEN RAISE insufficient_privilege; END IF;
  IF a='mount' THEN
   SELECT x.* INTO STRICT f FROM app.files x JOIN app.file_versions v ON (v.tenant_id,v.file_id)=(x.tenant_id,x.id)
    WHERE v.id=(req->>'version_id')::uuid AND x.owner_user_id=g.principal_id AND x.tenant_id=g.tenant_id
    AND x.state='active' AND v.state='committed' AND v.scan_state='clean' AND v.object_key=v.id
    AND v.sha256=req->>'sha256' AND x.task_id IS NOT DISTINCT FROM (req->>'task_id')::uuid FOR SHARE OF x,v;
  END IF;
  IF req ? 'task_id' THEN
   t:=app.check_file_task(g,(req->>'task_id')::uuid);
   IF t.owner_bot_id IS DISTINCT FROM bot THEN RAISE insufficient_privilege; END IF;
  END IF;
 END IF;
 RETURN g;
END $$;

CREATE FUNCTION app.box_submit(tok bytea, bot uuid, k text, req jsonb, capacity int) RETURNS uuid
 LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE g app.grants:=app.box_authority(tok,bot,req); f run.effects; b app.boxes; sid uuid;
 ev uuid:=uuidv7(); eid uuid:=uuidv7(); data jsonb; proof text; op text:='box/'||g.principal_id||'/'||k;
BEGIN
 IF k IS NULL OR k !~ '^[A-Za-z0-9._-]{1,128}$' OR capacity NOT BETWEEN 1 AND 4096 THEN RAISE check_violation; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended(g.principal_id::text,1602));
 SELECT * INTO f FROM run.effects WHERE tenant_id=g.tenant_id AND operation_key=op;
 IF FOUND THEN
  IF f.args_ref->'request' IS DISTINCT FROM req OR f.args_ref->>'bot' IS DISTINCT FROM bot::text THEN RAISE SQLSTATE 'HS001'; END IF;
  RETURN f.id;
 END IF;
 SELECT * INTO b FROM app.boxes WHERE owner_account_id=g.principal_id AND scope_kind='personal' AND box_kind='computer'
 ORDER BY (observed_state<>'destroyed') DESC,last_seen_at DESC NULLS LAST,id DESC LIMIT 1 FOR UPDATE;
 IF b.id IS NOT NULL AND (b.tenant_id<>g.tenant_id OR b.active_effect IS NOT NULL OR b.observed_state NOT IN ('running','destroyed'))
 THEN RAISE SQLSTATE 'HS001'; END IF;
 IF req->>'action'<>'open' AND (b.observed_state IS DISTINCT FROM 'running' OR b.id IS DISTINCT FROM (req->>'box_id')::uuid
  OR b.generation IS DISTINCT FROM (req->>'generation')::bigint) THEN RAISE SQLSTATE 'HS001'; END IF;
 IF req->>'action' IN ('input','resize','poll','kill') AND NOT EXISTS(SELECT FROM run.effects x
  WHERE x.tenant_id=g.tenant_id AND x.action='box' AND x.executor='product' AND x.state='succeeded'
  AND x.args_ref->>'bot'=bot::text AND x.receipt->>'box_id'=b.id::text AND (x.receipt->>'generation')::bigint=b.generation
  AND x.args_ref#>>'{request,action}' IN ('shell','pty') AND x.receipt#>>'{process,handle_id}'=req->>'handle_id')
 THEN RAISE insufficient_privilege; END IF;
 IF (SELECT count(*) FROM run.events WHERE tenant_id=g.tenant_id AND consumer='product' AND state IN ('ready','claimed'))>=capacity
 THEN RAISE SQLSTATE 'HS004'; END IF;
 SELECT id INTO STRICT sid FROM app.auth_sessions WHERE token_hash=tok AND tenant_id=g.tenant_id;
 data:=jsonb_build_object('schema_version',1,'actor',g.principal_id,'session',sid,'bot',bot,'request',req,
 'policy',g.policy_epoch,'grant',g.id,'revision',g.revision,'generation',coalesce(b.generation,1),'effect',eid);
 proof:=encode(sha256(convert_to(data::text,'UTF8')),'hex');
 INSERT INTO run.dispatch_scopes(tenant_id,consumer) VALUES(g.tenant_id,'product') ON CONFLICT DO NOTHING;
 INSERT INTO run.events(id,tenant_id,consumer,source,kind,dedupe_key,payload_hash,payload,deadline)
 VALUES(ev,g.tenant_id,'product','box','box',k,proof,data,clock_timestamp()+interval '2 minutes');
 INSERT INTO run.effects(id,tenant_id,executor,kind,operation_key,intent_hash,action,args_ref,args_hash,source_event_id,replay_policy)
 VALUES(eid,g.tenant_id,'product','product',op,proof,'box',data,proof,ev,'query');
 RETURN eid;
END $$;

CREATE FUNCTION app.box_status(tok bytea,eid uuid) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE f run.effects; g app.grants;
BEGIN
 SELECT * INTO STRICT f FROM run.effects WHERE id=eid AND action='box' AND executor='product';
 g:=app.box_authority(tok,(f.args_ref->>'bot')::uuid,f.args_ref->'request');
 IF g.tenant_id<>f.tenant_id OR g.principal_id::text<>f.args_ref->>'actor' THEN RAISE insufficient_privilege; END IF;
 RETURN jsonb_build_object('effect_id',eid,'state',f.state,'result',f.receipt);
END $$;

-- 在同一短事务内复核派发权、账户锁和代次，创建前持有三种容量。
CREATE FUNCTION app.start_box(ev uuid,worker uuid,gen bigint,enabled boolean) RETURNS jsonb
 LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE e run.events; f run.effects; b app.boxes; g app.grants; tok bytea; req jsonb; a text; want boolean:=false;
 u uuid; allowed boolean:=false; why text:='authority'; expiry timestamptz;
BEGIN
 IF NOT app.customer_ready() OR worker IS NULL OR gen IS NULL THEN RAISE insufficient_privilege; END IF;
 SELECT * INTO e FROM run.events WHERE id=ev AND consumer='product' AND source='box';
 IF NOT FOUND THEN RETURN NULL; END IF;
 req:=e.payload->'request'; a:=req->>'action'; u:=(e.payload->>'actor')::uuid;
 SELECT token_hash INTO tok FROM app.auth_sessions WHERE id=(e.payload->>'session')::uuid AND tenant_id=e.tenant_id;
 BEGIN
  g:=app.box_authority(tok,(e.payload->>'bot')::uuid,req);
  allowed:=g.id::text=e.payload->>'grant' AND g.revision::text=e.payload->>'revision' AND g.principal_id=u
   AND (enabled OR a IN ('destroy','kill','poll'));
 EXCEPTION WHEN invalid_password OR insufficient_privilege OR no_data_found THEN allowed:=false;
 END;
 PERFORM pg_advisory_xact_lock(hashtextextended(u::text,1602));
 PERFORM FROM run.dispatch_scopes WHERE tenant_id=e.tenant_id AND consumer='product' FOR UPDATE;
 SELECT * INTO f FROM run.effects WHERE tenant_id=e.tenant_id AND source_event_id=e.id AND action='box' AND state='prepared'
  AND executor='product' AND dispatch_generation=0 AND cancel_requested_at IS NULL AND intent_hash=e.payload_hash
  AND args_ref=e.payload AND dispatch_evidence @> '{"reconciliation_only":false}' FOR UPDATE;
 IF NOT FOUND THEN RETURN '{}'; END IF;
 SELECT * INTO b FROM app.boxes WHERE owner_account_id=u AND scope_kind='personal' AND box_kind='computer'
 ORDER BY (observed_state<>'destroyed') DESC,last_seen_at DESC NULLS LAST,id DESC LIMIT 1 FOR UPDATE;
 IF allowed THEN
  why:='box_busy_or_stale';
  want:=a='open' AND (b.id IS NULL OR b.observed_state='destroyed');
  allowed:=coalesce(b.generation,1)=(e.payload->>'generation')::bigint AND b.active_effect IS NULL
   AND (b.id IS NULL OR (b.tenant_id=e.tenant_id AND b.profile='headless'))
   AND (want OR (b.observed_state='running' AND b.provider_id IS NOT NULL AND (a='open' OR
     (b.id=(req->>'box_id')::uuid AND b.generation=(req->>'generation')::bigint))))
   AND (want OR a IN ('destroy','poll','kill') OR b.lease_until>clock_timestamp());
 END IF;
 expiry:=least(e.deadline,clock_timestamp()+interval '25 seconds',g.expires_at);
 allowed:=allowed IS TRUE AND expiry>clock_timestamp();
 UPDATE run.events SET state=CASE WHEN allowed THEN 'done' ELSE 'dead' END,claim_owner=NULL,claim_until=NULL,revision=revision+1
 WHERE id=ev AND state='claimed' AND claim_owner=worker AND claim_generation=gen AND claim_until>clock_timestamp()
 AND consumer='product' AND payload_hash=e.payload_hash;
 IF NOT FOUND THEN RETURN '{}'; END IF;
 IF NOT allowed THEN
  UPDATE run.effects SET state='cancelled',receipt=jsonb_build_object('schema_version',1,'reason',why),revision=revision+1 WHERE id=f.id;
  PERFORM app.sync_product(e.tenant_id);
  RETURN '{}';
 END IF;
 IF b.id IS NULL THEN
  INSERT INTO app.boxes(tenant_id,owner_user_id,scope_kind,box_kind,owner_account_id,profile)
  VALUES(g.tenant_id,u,'personal','computer',u,'headless') RETURNING * INTO b;
 END IF;
 UPDATE app.boxes SET active_effect=f.id,provider_id=CASE WHEN want THEN NULL ELSE provider_id END,
  desired_state=CASE WHEN a='destroy' THEN 'destroyed' ELSE 'running' END,
  observed_state=CASE WHEN want THEN 'creating' ELSE observed_state END,
  lease_until=CASE WHEN want THEN clock_timestamp()+interval '15 minutes' ELSE lease_until END
  WHERE id=b.id RETURNING * INTO b;
 IF want THEN
  INSERT INTO app.resource_reservations(tenant_id,effect_id,resource_kind,resource_ref,units,state,expires_at)
  SELECT b.tenant_id,f.id,k,b.id,n,'reserved',b.lease_until FROM
   (VALUES('box_instance',1),('cpu_millicores',b.cpu_millicores),('memory_mib',b.memory_mib)) s(k,n);
 END IF;
 UPDATE run.effects SET state='dispatching',dispatch_generation=1,revision=revision+1,dispatch_owner=worker,dispatch_until=expiry,
  dispatch_evidence=jsonb_set(dispatch_evidence,'{events}',jsonb_build_array(jsonb_build_object('phase','authorized',
   'owner',worker,'generation',1,'box',b.id,'create',want,'request_started_at',clock_timestamp()))) WHERE id=f.id;
 PERFORM app.sync_product(e.tenant_id);
 RETURN jsonb_build_object('tenant',b.tenant_id,'resource',b.id,'generation',b.generation,'policy',g.policy_epoch,
 'operation',ev,'effect',f.id,'dispatch',1,'provider',b.provider_id,'request',req,'expires',floor(extract(epoch from expiry))::bigint);
END $$;

-- 回执丢失只查原操作。查询权与派发权分开，旧进程不能覆盖新观察。
CREATE FUNCTION app.box_due() RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE f run.effects; b app.boxes;
BEGIN
 IF NOT app.customer_ready() THEN RAISE insufficient_privilege; END IF;
 SELECT x.* INTO f FROM run.effects x WHERE x.action='box' AND x.executor='product'
 AND ((x.state='dispatching' AND x.dispatch_until<=clock_timestamp()) OR (x.state='unknown' AND x.next_check_at<=clock_timestamp()))
 ORDER BY coalesce(x.next_check_at,x.dispatch_until) LIMIT 1 FOR UPDATE SKIP LOCKED;
 IF NOT FOUND THEN RETURN NULL; END IF;
 SELECT * INTO STRICT b FROM app.boxes WHERE tenant_id=f.tenant_id AND active_effect=f.id FOR UPDATE;
 UPDATE run.effects SET state='unknown',dispatch_until=NULL,dispatch_owner=NULL,revision=revision+1,
  next_check_at=clock_timestamp()+interval '5 seconds' WHERE id=f.id;
 IF f.args_ref#>>'{request,action}' IN ('open','destroy') THEN
  UPDATE app.boxes SET observed_state='unknown' WHERE id=b.id;
  UPDATE app.resource_reservations SET state='unknown' WHERE tenant_id=b.tenant_id AND resource_ref=b.id AND state<>'released';
 END IF;
 RETURN jsonb_build_object('tenant',b.tenant_id,'resource',b.id,'generation',b.generation,'policy',f.args_ref->'policy',
 'operation',f.source_event_id,'effect',f.id,'dispatch',f.dispatch_generation,'provider',b.provider_id,'request',f.args_ref->'request',
 'expires',floor(extract(epoch from clock_timestamp()))::bigint+10,'query',true);
END $$;

CREATE FUNCTION app.box_file_token(eid uuid, worker uuid, gen bigint) RETURNS bytea LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE f run.effects; tok bytea; g app.grants;
BEGIN
 SELECT * INTO STRICT f FROM run.effects WHERE id=eid AND action='box' AND executor='product'
 AND dispatch_generation=gen AND ((state='dispatching' AND dispatch_owner=worker AND dispatch_until>clock_timestamp())
 OR (state='unknown' AND worker IS NULL)) AND args_ref#>>'{request,action}' IN ('mount','save');
 SELECT token_hash INTO STRICT tok FROM app.auth_sessions WHERE id=(f.args_ref->>'session')::uuid AND tenant_id=f.tenant_id;
 g:=app.box_authority(tok,(f.args_ref->>'bot')::uuid,f.args_ref->'request');
 IF g.id::text<>f.args_ref->>'grant' OR g.revision::text<>f.args_ref->>'revision' THEN RAISE insufficient_privilege; END IF;
 RETURN tok;
END $$;

CREATE FUNCTION app.finish_box(eid uuid,worker uuid,gen bigint,box uuid,epoch bigint,provider text,outcome text,result jsonb)
 RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE f run.effects; b app.boxes; a text; creating boolean; ended boolean; state_next text; t uuid;
BEGIN
 IF NOT app.customer_ready() OR outcome NOT IN ('unknown','failed','succeeded') OR outcome IS NULL THEN RAISE insufficient_privilege; END IF;
 SELECT tenant_id INTO STRICT t FROM run.effects WHERE id=eid AND executor='product' AND action='box';
 PERFORM FROM run.dispatch_scopes WHERE tenant_id=t AND consumer='product' FOR UPDATE;
 SELECT * INTO STRICT f FROM run.effects WHERE id=eid AND tenant_id=t FOR UPDATE;
 IF gen IS DISTINCT FROM f.dispatch_generation OR NOT ((worker IS NULL AND f.state='unknown')
 OR (worker IS NOT NULL AND f.state='dispatching' AND f.dispatch_owner=worker AND f.dispatch_until>clock_timestamp())) THEN RETURN false; END IF;
 SELECT * INTO b FROM app.boxes WHERE id=box AND tenant_id=t AND generation=epoch AND active_effect=eid FOR UPDATE;
 IF NOT FOUND THEN RETURN false; END IF;
 a:=f.args_ref#>>'{request,action}';
 creating:=(f.dispatch_evidence#>>'{events,0,create}')::boolean;
 ended:=a='destroy' AND outcome='succeeded';
 IF outcome='succeeded' AND (provider IS NULL OR provider !~ '^[A-Za-z0-9_-]{1,128}$' OR
  (NOT creating AND provider IS DISTINCT FROM b.provider_id)) THEN RAISE check_violation; END IF;
 IF (creating OR a='destroy') AND outcome<>'succeeded' THEN outcome:='unknown'; END IF;
 state_next:=CASE WHEN ended THEN 'destroyed' WHEN outcome='unknown' AND (creating OR a='destroy') THEN 'unknown' ELSE 'running' END;
 UPDATE app.boxes SET observed_state=state_next,provider_id=CASE WHEN creating AND outcome='succeeded' THEN provider ELSE provider_id END,
  generation=CASE WHEN ended THEN generation+1 ELSE generation END,active_effect=CASE WHEN outcome='unknown' THEN f.id END,
  last_seen_at=clock_timestamp() WHERE id=b.id;
 UPDATE app.resource_reservations SET state=CASE WHEN ended THEN 'released' WHEN state_next='unknown' THEN 'unknown' ELSE 'active' END,
  observed_ref=coalesce(provider,observed_ref) WHERE tenant_id=t AND resource_ref=b.id AND state<>'released';
 UPDATE run.effects SET state=outcome,revision=revision+1,dispatch_owner=NULL,dispatch_until=NULL,
  receipt=CASE WHEN outcome<>'unknown' THEN coalesce(result,'{}')||jsonb_build_object('schema_version',1,'box_id',box,
   'generation',epoch,'observed',state_next,'created',creating,'cost_micro',0) END,
  next_check_at=CASE WHEN outcome='unknown' THEN clock_timestamp()+interval '5 seconds' END,
  dispatch_evidence=CASE WHEN worker IS NULL AND outcome='unknown' THEN dispatch_evidence ELSE
   jsonb_set(dispatch_evidence,'{events}',(dispatch_evidence->'events')||jsonb_build_object(
    'phase',CASE WHEN worker IS NULL THEN 'query' ELSE 'receipt' END,'generation',gen,'outcome',outcome)) END
  WHERE id=f.id;
 PERFORM app.sync_product(t);
 RETURN true;
END $$;

REVOKE EXECUTE ON FUNCTION app.box_authority(bytea,uuid,jsonb),app.box_submit(bytea,uuid,text,jsonb,int),
 app.box_status(bytea,uuid),app.start_box(uuid,uuid,bigint,boolean),app.box_due(),app.box_file_token(uuid,uuid,bigint),
 app.finish_box(uuid,uuid,bigint,uuid,bigint,text,text,jsonb) FROM PUBLIC,hisuda_runtime,hisuda_api;
GRANT EXECUTE ON FUNCTION app.box_submit(bytea,uuid,text,jsonb,int),app.box_status(bytea,uuid),
 app.start_box(uuid,uuid,bigint,boolean),app.box_due(),app.box_file_token(uuid,uuid,bigint),
 app.finish_box(uuid,uuid,bigint,uuid,bigint,text,text,jsonb) TO hisuda_api;
-- +goose StatementEnd

-- +goose Up
-- +goose StatementBegin
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.schema_ready() RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,pg_temp AS $$
 SELECT (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS NOT DISTINCT FROM ARRAY(SELECT generate_series(0,100)::bigint)
$$;
SET LOCAL ROLE hisuda_owner;
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;

-- 本批只接通隔离节点。复用原设备、已受理任务、白名单、根预算和结算触发器。
CREATE TABLE app.sky_sessions(
 id uuid PRIMARY KEY DEFAULT uuidv7(),device uuid NOT NULL REFERENCES app.devices(id),actor uuid NOT NULL REFERENCES app.auth_sessions(id),
 task uuid NOT NULL REFERENCES run.tasks(id),task_revision bigint NOT NULL,plan uuid NOT NULL REFERENCES app.entitlements(id),
 grant_revision bigint NOT NULL,epoch bigint NOT NULL,scope text NOT NULL CHECK(scope IN ('view','control')),
 state text NOT NULL CHECK(state IN ('active','paused','stopped')),revision bigint NOT NULL DEFAULT 1,
 request_key text NOT NULL,consent jsonb NOT NULL,started timestamptz NOT NULL DEFAULT clock_timestamp(),expires timestamptz NOT NULL,
 model_effect uuid REFERENCES run.effects(id),last_frame text,attempts bigint NOT NULL DEFAULT 0,
 UNIQUE(actor,request_key));
CREATE UNIQUE INDEX one_sky ON app.sky_sessions(device) WHERE state='active';
ALTER TABLE app.sky_sessions ENABLE ROW LEVEL SECURITY;
ALTER TABLE app.sky_sessions FORCE ROW LEVEL SECURITY;
CREATE POLICY sky_owner ON app.sky_sessions TO hisuda_owner USING(true);

CREATE FUNCTION app.sky_view(s app.sky_sessions) RETURNS jsonb LANGUAGE sql SET search_path=pg_catalog,app,pg_temp AS $$
 SELECT jsonb_build_object('id',s.id,'epoch',s.epoch,'revision',s.revision,'state',s.state,'expires',s.expires,
  'scope',s.scope,'device_id',s.device,'mode','keyframe','attempts',s.attempts,'surface','X11:18',
  'reserved',coalesce(sum(h.reserved_tokens) FILTER(WHERE h.state IN ('open','disputed')),0),
  'used',coalesce(sum((r.measurement->>'Input')::int+(r.measurement->>'Output')::int),0),
  'cost_micro',coalesce(sum(h.consumed_amount),0),'unknown',count(*) FILTER(WHERE h.state='disputed'))
 FROM app.reservations h LEFT JOIN app.usage u ON u.effect_id=h.effect_id
 LEFT JOIN app.usage_revisions r ON r.usage_id=u.id AND r.revision=u.current_revision
 WHERE h.limit_snapshot->>'session_id'=s.id::text
$$;
CREATE FUNCTION app.sky_hold(s app.sky_sessions) RETURNS uuid LANGUAGE plpgsql
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE a app.ledger_accounts; q app.quota_periods; rt run.root_scopes; e app.entitlements; card jsonb;
 fee bigint; cap bigint; held bigint; used bigint; tokens bigint; eid uuid:=uuidv7(); req uuid:=uuidv7(); args jsonb; h text;
BEGIN
 SELECT * INTO STRICT e FROM app.entitlements WHERE id=s.plan;
 SELECT * INTO STRICT rt FROM run.root_scopes WHERE id=(SELECT root_id FROM run.tasks WHERE id=s.task) FOR UPDATE;
 card:=e.benefits_snapshot->'skydive';cap:=(card->>'max_tokens')::bigint;
 fee:=cap*greatest((card->>'input')::bigint,(card->>'output')::bigint);
 SELECT * INTO STRICT a FROM app.ledger_accounts WHERE tenant_id=e.tenant_id AND kind='payer' AND owner_id=e.beneficiary_id FOR UPDATE;
 SELECT * INTO STRICT q FROM app.quota_periods WHERE tenant_id=e.tenant_id AND beneficiary_id=e.beneficiary_id
 AND quota_key='advanced.week' AND period_start<=now() AND period_end>now() FOR UPDATE;
 SELECT coalesce(sum(reserved_amount),0) INTO held FROM app.reservations WHERE payer_account_id=a.id AND state IN ('open','disputed');
 SELECT coalesce(sum(CASE WHEN state='settled' THEN consumed_amount ELSE reserved_amount END),0),coalesce(sum(reserved_tokens),0)
 INTO used,tokens FROM app.reservations WHERE root_id=rt.id AND state<>'released';
 IF rt.cancel_epoch<>0 OR rt.deadline<=clock_timestamp() OR cap<1024 OR cap>8192 OR fee+held>a.balance_micro
  OR used+fee>rt.cost_limit_micro OR tokens+cap>rt.token_limit OR q.used_units+q.reserved_units+cap>q.limit_units
  OR (rt.payer_account_id IS NOT NULL AND rt.payer_account_id<>a.id) THEN RAISE SQLSTATE 'HS005'; END IF;
 args:=jsonb_build_object('session',s.id,'task',s.task,'revision',s.task_revision,'epoch',s.epoch,'purpose','skydive','profile',card->>'profile');
 h:=encode(sha256(convert_to(args::text,'UTF8')),'hex');
 INSERT INTO run.effects(id,tenant_id,executor,kind,operation_key,intent_hash,root_id,request_id,action,args_ref,args_hash,replay_policy)
 VALUES(eid,e.tenant_id,'runtime','model','skydive/'||eid,h,rt.id,req,'skydive',args,h,'verify');
 INSERT INTO app.reservations(tenant_id,payer_account_id,root_id,effect_id,request_key,request_hash,unit,
 reserved_amount,reserved_tokens,price_ref,limit_snapshot,state,expires_at,quota_period_id)
 VALUES(e.tenant_id,a.id,rt.id,eid,'skydive/'||eid,h,rt.cost_unit,fee,cap,card->>'price',
 jsonb_build_object('purpose','skydive','account','local:sky','price',card,'session_id',s.id,'session_start',s.started,
 'entitlement_id',e.id,'config',card->>'profile','quota_allocations',jsonb_build_array(jsonb_build_object(
 'quota_period_id',q.id,'reserved_units',cap,'unit',q.unit,'quota_key',q.quota_key))),'open',least(rt.deadline,q.period_end,s.expires),q.id);
 UPDATE app.quota_periods SET reserved_units=reserved_units+cap WHERE id=q.id;
 RETURN eid;
END $$;
CREATE FUNCTION app.sky_revoke() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE s app.sky_sessions; h app.reservations;
BEGIN
 FOR s IN UPDATE app.sky_sessions SET state='paused',revision=revision+1 WHERE device=NEW.id AND state='active'
  AND epoch<>NEW.control_epoch RETURNING *
 LOOP
  -- 仅未派发的窗口释放。已发送的只查原操作，绝不按断线归零。
  UPDATE run.effects SET state='cancelled',revision=revision+1,receipt='{"reason":"before_dispatch"}'
   WHERE id=s.model_effect AND state='prepared';
  IF FOUND THEN
   UPDATE app.reservations SET state='released' WHERE effect_id=s.model_effect AND state='open' RETURNING * INTO STRICT h;
   UPDATE app.quota_periods SET reserved_units=reserved_units-h.reserved_tokens WHERE id=h.quota_period_id;
  END IF;
 END LOOP;
 RETURN NEW;
END $$;
CREATE TRIGGER sky_fence AFTER UPDATE OF control_epoch ON app.devices FOR EACH ROW
 WHEN(OLD.control_epoch<>NEW.control_epoch) EXECUTE FUNCTION app.sky_revoke();

CREATE FUNCTION app.sky(tok bytea,op text,k text,p jsonb,enabled boolean) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE g app.grants; d app.devices; sid uuid; s app.sky_sessions; e app.entitlements; t run.tasks; av jsonb; sky jsonb;
 b app.boxes; ts timestamptz; card jsonb; dev uuid; eid uuid; prev text; grant_data jsonb;
BEGIN
 g:=app.authorize(tok,'bot.read',NULL);
 SELECT id INTO STRICT sid FROM app.auth_sessions WHERE token_hash=tok;
 IF op='start' THEN dev:=(p->>'device_id')::uuid;
 ELSE
  SELECT device INTO STRICT dev FROM app.sky_sessions WHERE id=(p->>'id')::uuid AND actor=sid;
 END IF;
 IF op NOT IN ('get','stop','pause') THEN PERFORM app.lock_budget(g.tenant_id); END IF;
 SELECT * INTO STRICT d FROM app.devices WHERE id=dev AND owner_user_id=g.principal_id AND tenant_id=g.tenant_id FOR UPDATE;
 IF op<>'start' THEN
  SELECT * INTO STRICT s FROM app.sky_sessions WHERE id=(p->>'id')::uuid AND actor=sid FOR UPDATE;
  IF op='get' THEN RETURN app.sky_view(s); END IF;
  IF op IN ('stop','pause') THEN
   IF s.state='active' AND d.control_epoch=s.epoch THEN
    UPDATE app.devices SET control_epoch=control_epoch+1,screen_generation=screen_generation+1,mode='stopped',
     control_holder=NULL,control_until=NULL WHERE id=dev;
   END IF;
   IF op='stop' THEN UPDATE app.sky_sessions SET state='stopped',revision=revision+1 WHERE id=s.id AND state<>'stopped'; END IF;
   SELECT * INTO STRICT s FROM app.sky_sessions WHERE id=s.id;
   RETURN app.sky_view(s);
  END IF;
 END IF;
 ts:=clock_timestamp();
 e:=app.current_plan(g.tenant_id,g.principal_id,ts);
 av:=app.quota_view(e,ts);sky:=app.skydive_view(e,av,NULL,ts);card:=e.benefits_snapshot->'skydive';
 IF sky->'entitled' IS DISTINCT FROM 'true'::jsonb THEN RAISE SQLSTATE 'HS171'; END IF;
 IF NOT enabled OR current_database()<>'hisuda_test' OR av IS NULL OR card->>'model'<>'qwen3.8-27b' OR card->>'profile'<>'skydive.local'
 THEN RAISE SQLSTATE 'HS173'; END IF;
 IF NOT g.actions @> ARRAY['desktop.open','desktop.sky','device.view'] OR d.kind<>'cloud_desktop' OR d.state<>'active'
 OR d.mode IN ('human','login','transferring') THEN RAISE insufficient_privilege; END IF;
 IF op='start' THEN
  IF NOT (p @> '{"surface":"X11:18","audio":false,"consent":true}' AND p->>'scope' IN ('view','control')) THEN RAISE insufficient_privilege; END IF;
  SELECT * INTO s FROM app.sky_sessions WHERE actor=sid AND request_key=k;
  IF FOUND THEN
   IF s.consent<>p THEN RAISE SQLSTATE 'HS001'; END IF;
   RETURN app.sky_view(s);
  END IF;
  IF d.control_epoch<>(p->>'control_epoch')::bigint OR d.mode='sky' THEN RAISE SQLSTATE 'HS001'; END IF;
  s.task:=(p->>'task_id')::uuid;s.task_revision:=(p->>'task_revision')::bigint;s.scope:=p->>'scope';
 ELSE
  IF s.state='stopped' OR s.expires<=ts OR s.plan<>e.id OR s.grant_revision<>g.revision
   OR (p->>'revision')::bigint IS DISTINCT FROM s.revision OR
   (op='resume' AND (s.state<>'paused' OR d.mode='sky' OR p->'consent' IS DISTINCT FROM 'true'::jsonb)) OR
   (op<>'resume' AND (s.state<>'active' OR d.mode<>'sky' OR d.control_epoch<>s.epoch OR d.control_holder IS DISTINCT FROM sid))
   THEN RAISE SQLSTATE 'HS001'; END IF;
 END IF;
 IF s.scope='control' AND NOT 'device.control'=ANY(g.actions) THEN RAISE insufficient_privilege; END IF;
 SELECT * INTO STRICT t FROM run.tasks WHERE id=s.task AND tenant_id=g.tenant_id AND owner_bot_id=d.desktop_bot
 AND revision=s.task_revision AND cancel_epoch=0 AND state IN ('running','waiting') AND deadline>ts
 AND authority_ref->>'grant'=g.id::text AND authority_ref->>'revision'=g.revision::text AND NOT app.pending_input(run.tasks);
 SELECT * INTO STRICT b FROM app.boxes WHERE id=d.box_id AND generation=d.box_generation AND active_effect IS NULL
 AND observed_state='running' AND lease_until>ts AND owner_account_id=g.principal_id;
 IF op IN ('start','resume') THEN
  IF sky->>'reason'='skydive_budget_exhausted' THEN RAISE SQLSTATE 'HS005'; END IF;
  IF op='start' THEN
   INSERT INTO app.sky_sessions(device,actor,task,task_revision,plan,grant_revision,epoch,scope,state,request_key,consent,expires)
    VALUES(dev,sid,t.id,t.revision,e.id,g.revision,d.control_epoch+1,s.scope,'active',k,p,least(t.deadline,e.effective_until,g.expires_at,
    b.lease_until,ts+make_interval(secs=>(card->>'session_seconds')::int))) RETURNING * INTO s;
  ELSE
   IF EXISTS(SELECT FROM app.reservations WHERE effect_id=s.model_effect AND state IN ('open','disputed')) THEN RAISE SQLSTATE 'HS001'; END IF;
   UPDATE app.sky_sessions SET state='active',epoch=d.control_epoch+1,revision=revision+1,last_frame=NULL WHERE id=s.id RETURNING * INTO s;
  END IF;
  UPDATE app.devices SET mode='sky',control_holder=sid,control_until=s.expires,control_epoch=s.epoch,screen_generation=screen_generation+1 WHERE id=dev;
  eid:=app.sky_hold(s);
  UPDATE app.sky_sessions SET model_effect=eid WHERE id=s.id RETURNING * INTO s;
  RETURN app.sky_view(s);
 END IF;
 IF op NOT IN ('check','observe','dispatch','trial') OR (op='trial' AND s.scope<>'control')
  OR NOT EXISTS(SELECT FROM app.reservations WHERE effect_id=s.model_effect AND state IN ('open','settled') AND expires_at>ts)
  OR av->>'mode'<>'FULL' THEN RAISE insufficient_privilege; END IF;
 IF op='dispatch' THEN
  IF s.last_frame=p->>'frame' THEN RAISE SQLSTATE 'HS001'; END IF;
  IF NOT EXISTS(SELECT FROM run.effects WHERE id=s.model_effect AND state='prepared') THEN
   IF sky->>'reason'='skydive_budget_exhausted' OR (app.sky_view(s)->>'used')::bigint+(card->>'max_tokens')::bigint>(card->>'session_tokens')::bigint
   THEN RAISE SQLSTATE 'HS005'; END IF;
   IF NOT EXISTS(SELECT FROM app.reservations WHERE effect_id=s.model_effect AND state='settled') THEN RAISE SQLSTATE 'HS001'; END IF;
   s.model_effect:=app.sky_hold(s);
  END IF;
  UPDATE run.effects SET state='dispatching',dispatch_owner=s.id,dispatch_generation=1,dispatch_until=s.expires,revision=revision+1 WHERE id=s.model_effect AND state='prepared';
  IF NOT FOUND THEN RAISE SQLSTATE 'HS001'; END IF;
  UPDATE app.sky_sessions SET attempts=attempts+1,last_frame=p->>'frame',model_effect=s.model_effect WHERE id=s.id RETURNING * INTO s;
 END IF;
 grant_data:=app.desktop_access(tok,dev,s.epoch,'view',0);
 RETURN grant_data||jsonb_build_object('id',s.id,'device',dev,'root',t.root_id,'task',s.task,'model_effect',s.model_effect,
  'deadline',s.expires,'attempts',s.attempts,'scope',s.scope,'revision',s.revision);
END $$;
CREATE FUNCTION app.sky_receipt(eid uuid,session_id uuid,p jsonb) RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
BEGIN
 UPDATE run.effects SET state=CASE WHEN p#>>'{usage,State}'='confirmed' THEN 'succeeded' ELSE 'unknown' END,
  receipt=p||jsonb_build_object('request',replace(request_id::text,'-','')),dispatch_owner=NULL,dispatch_until=NULL,revision=revision+1
 WHERE id=eid AND action='skydive' AND state='dispatching' AND dispatch_owner=session_id;
 RETURN FOUND;
END $$;
REVOKE ALL ON FUNCTION app.sky_view(app.sky_sessions),app.sky_hold(app.sky_sessions),app.sky_revoke(),
 app.sky(bytea,text,text,jsonb,boolean),app.sky_receipt(uuid,uuid,jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.sky(bytea,text,text,jsonb,boolean),app.sky_receipt(uuid,uuid,jsonb) TO hisuda_api;
-- +goose StatementEnd

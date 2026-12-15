-- +goose Up
-- +goose StatementBegin
DO $$ BEGIN
 IF EXISTS(SELECT FROM app.usage) THEN RAISE EXCEPTION 'unmapped usage'; END IF;
END $$;
ALTER TABLE app.usage ALTER request_id TYPE uuid USING NULL::uuid;
ALTER TABLE run.root_scopes ADD payer_account_id uuid,
 ADD FOREIGN KEY(tenant_id,payer_account_id,cost_unit) REFERENCES app.ledger_accounts(tenant_id,id,unit);
CREATE UNIQUE INDEX usage_request ON app.usage(tenant_id,request_id);

CREATE FUNCTION app.check_journal() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,pg_temp AS $$
BEGIN
 IF (SELECT sum(amount_micro) FROM app.ledger_entries WHERE transaction_id=NEW.transaction_id AND unit=NEW.unit)<>0
 THEN RAISE check_violation; END IF;
 RETURN NULL;
END $$;
CREATE CONSTRAINT TRIGGER balanced AFTER INSERT ON app.ledger_entries
 DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION app.check_journal();

-- The synthetic grant is journalled too. There is no customer money in this database.
DO $$
DECLARE t app.tenants; a uuid; c uuid; j uuid; start_at timestamptz:=clock_timestamp();
 policy jsonb:='{"schema_version":1,"price":"astra-dev-1","input":8,"output":40,"weekly":1000000}';
 digest text:=encode(sha256(convert_to(policy::text,'UTF8')),'hex');
BEGIN
 SELECT * INTO STRICT t FROM app.tenants WHERE settings @> '{"development":true}';
 INSERT INTO app.entitlements(tenant_id,beneficiary_kind,beneficiary_id,source_kind,grant_key,benefits_snapshot,
 policy_digest,effective_from,effective_until,state,granted_by)
 VALUES(t.id,'user',t.owner_user_id,'dev','dev-model',policy,digest,start_at,start_at+interval '7 days','active','migration');
 INSERT INTO app.quota_periods(tenant_id,beneficiary_kind,beneficiary_id,quota_key,unit,period_start,period_end,effective_policy_digest,limit_units)
 VALUES(t.id,'user',t.owner_user_id,'advanced.week','tokens',start_at,start_at+interval '7 days',digest,(policy->>'weekly')::bigint);
 INSERT INTO app.ledger_accounts(tenant_id,owner_kind,owner_id,unit,kind,balance_micro)
 VALUES(t.id,'user',t.owner_user_id,'development','payer',10000000) RETURNING id INTO a;
 INSERT INTO app.ledger_accounts(tenant_id,owner_kind,owner_id,unit,kind,balance_micro)
 VALUES(t.id,'tenant',t.id,'development','clearing',-10000000) RETURNING id INTO c;
 INSERT INTO app.ledger_transactions(tenant_id,business_key,kind) VALUES(t.id,'dev/'||t.id,'grant') RETURNING id INTO j;
 INSERT INTO app.ledger_entries VALUES(t.id,j,1,a,'development',10000000),(t.id,j,2,c,'development',-10000000);
END $$;
SET CONSTRAINTS ALL IMMEDIATE;
SET CONSTRAINTS ALL DEFERRED;

CREATE FUNCTION app.lock_budget(t uuid) RETURNS void LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,pg_temp AS $$
BEGIN
 PERFORM FROM app.entitlements WHERE tenant_id=t AND grant_key='dev-model' FOR SHARE;
 PERFORM FROM app.ledger_accounts WHERE tenant_id=t ORDER BY id FOR UPDATE;
 PERFORM FROM app.quota_periods WHERE tenant_id=t ORDER BY id FOR UPDATE;
END $$;
GRANT EXECUTE ON FUNCTION app.lock_budget(uuid) TO hisuda_execution;

CREATE FUNCTION app.reserve_model(f run.effects) RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE
 g run.root_scopes; en app.entitlements; q app.quota_periods; a app.ledger_accounts; h app.reservations;
 s jsonb:=f.args_ref->'spec'; price jsonb; bound int; amount bigint; held bigint; used bigint; tokens bigint;
 expiry timestamptz; now_at timestamptz:=clock_timestamp();
BEGIN
 IF session_user<>'hisuda_runtime' OR f.state<>'prepared' OR f.kind<>'model'
 OR s->>'ModelConfigVersion' IS DISTINCT FROM (CASE WHEN jsonb_typeof(s->'ToolSpecs')='array' AND s->'ToolSpecs'<>'[]'::jsonb
 THEN 'openai-astra-chat-low-v1+responses-multiply-v1' ELSE 'openai-astra-chat-low-v1' END)
 OR (s->>'ModelRef',s->>'Purpose',s->>'OutputLimit')
 IS DISTINCT FROM ('gpt-6.3-astra'::text,'dev_chat'::text,'512'::text)
 OR (s->>'RequestID')::uuid IS DISTINCT FROM f.request_id OR (s->>'RootID')::uuid IS DISTINCT FROM f.root_id
 OR coalesce(s->>'Account','') !~ '^[a-f0-9]{64}$' OR jsonb_typeof(s->'Messages') IS DISTINCT FROM 'array'
 THEN RAISE SQLSTATE 'HS005'; END IF;
 SELECT * INTO STRICT g FROM run.root_scopes WHERE tenant_id=f.tenant_id AND id=f.root_id AND state='active' AND deadline>now_at;
 SELECT * INTO STRICT en FROM app.entitlements WHERE tenant_id=f.tenant_id AND grant_key='dev-model' AND state='active'
 AND effective_from<=now_at AND effective_until>now_at AND source_kind='dev';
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
GRANT EXECUTE ON FUNCTION app.reserve_model(run.effects) TO hisuda_execution;

-- Only persisted evidence can be used by reconciliation. No caller supplies an amount.
CREATE FUNCTION app.settle_model(eid uuid) RETURNS text LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE f run.effects; h app.reservations; u app.usage; v app.usage_revisions; p jsonb; m jsonb;
 status text:='unknown'; ref text; dig text; amount bigint; qty bigint; payment bigint; delta bigint;
 clearing uuid; journal uuid; previous uuid; rev bigint; oldqty bigint:=0;
BEGIN
 SELECT * INTO STRICT f FROM run.effects WHERE id=eid AND kind='model' AND executor='runtime';
 IF f.state IN ('dispatching','prepared') THEN RETURN 'pending'; END IF;
 PERFORM app.lock_budget(f.tenant_id);
 SELECT * INTO h FROM app.reservations WHERE tenant_id=f.tenant_id AND effect_id=eid FOR UPDATE;
 IF NOT FOUND THEN RETURN 'unmetered_legacy'; END IF;
 p:=f.receipt;
 IF p#>>'{usage,State}' IS DISTINCT FROM 'confirmed' THEN
  SELECT item->'proof' INTO p FROM jsonb_array_elements(f.dispatch_evidence->'events') item
  WHERE item->>'phase'='late' AND item#>>'{proof,usage,State}'='confirmed'
   AND item#>>'{proof,request}'=replace(f.request_id::text,'-','') ORDER BY (item->>'generation')::bigint DESC LIMIT 1;
 END IF;
 m:=coalesce(p->'usage','{"State":"unknown"}');
 IF m->>'State'='confirmed' AND p->>'request'=replace(f.request_id::text,'-','') AND length(p->>'provider') BETWEEN 1 AND 256
 AND m->>'Input' ~ '^[0-9]{1,9}$' AND m->>'Output' ~ '^[0-9]{1,9}$'
 AND (m->>'CachedInput')::bigint BETWEEN 0 AND (m->>'Input')::bigint THEN
  qty:=(m->>'Input')::bigint+(m->>'Output')::bigint;
  amount:=(m->>'Input')::bigint*(h.limit_snapshot#>>'{price,input}')::bigint+
          (m->>'Output')::bigint*(h.limit_snapshot#>>'{price,output}')::bigint;
  IF qty>0 AND qty<=h.reserved_tokens AND amount<=h.reserved_amount AND (m->>'Output')::int<=512 THEN status:='confirmed'; END IF;
 END IF;
 IF status='unknown' THEN ref:='unconfirmed/'||eid; m:='{"State":"unknown"}';
 ELSE ref:=p->>'provider'; END IF;
 dig:=encode(sha256(convert_to(m::text,'UTF8')),'hex');
 SELECT * INTO u FROM app.usage WHERE tenant_id=f.tenant_id AND effect_id=eid;
 IF FOUND THEN
  SELECT * INTO v FROM app.usage_revisions WHERE usage_id=u.id AND source_receipt_ref=ref;
  IF FOUND THEN
   IF v.receipt_hash<>dig THEN RAISE SQLSTATE 'HS001'; END IF;
   RETURN u.state;
  END IF;
  IF status='unknown' THEN RETURN u.state; END IF;
  IF h.state='settled' THEN
   SELECT (measurement->>'Input')::bigint+(measurement->>'Output')::bigint INTO STRICT oldqty
   FROM app.usage_revisions WHERE usage_id=u.id AND revision=u.current_revision;
  END IF;
  rev:=u.current_revision+1;
  UPDATE app.usage SET current_revision=rev,state='reconciled' WHERE id=u.id;
 ELSE
  rev:=1;
  INSERT INTO app.usage(tenant_id,payer_account_id,root_id,effect_id,request_id,purpose,supplier,supplier_account,usage_key,current_revision,state)
  VALUES(f.tenant_id,h.payer_account_id,f.root_id,f.id,f.request_id,h.limit_snapshot->>'purpose','openai',
   h.limit_snapshot->>'account',h.request_key,rev,status) RETURNING id INTO u.id;
 END IF;
 INSERT INTO app.usage_revisions(tenant_id,usage_id,revision,measurement,source_receipt_ref,receipt_hash,confidence,supersedes)
 VALUES(f.tenant_id,u.id,rev,m,ref,dig,status,nullif(rev-1,0));
 IF status='unknown' THEN
  UPDATE app.reservations SET state='disputed' WHERE id=h.id;
  RETURN status;
 END IF;
 payment:=amount-h.consumed_amount;
 delta:=qty-oldqty;
 SELECT id INTO STRICT clearing FROM app.ledger_accounts WHERE tenant_id=f.tenant_id AND unit=h.unit AND kind='clearing';
 SELECT id INTO previous FROM app.ledger_transactions WHERE usage_id=u.id ORDER BY created_at DESC LIMIT 1;
 INSERT INTO app.ledger_transactions(tenant_id,business_key,kind,usage_id,related_transaction_id)
 VALUES(f.tenant_id,'model/'||u.id||'/'||rev,'usage',u.id,previous) RETURNING id INTO journal;
 INSERT INTO app.ledger_entries VALUES(f.tenant_id,journal,1,h.payer_account_id,h.unit,-payment),
 (f.tenant_id,journal,2,clearing,h.unit,payment);
 UPDATE app.ledger_accounts SET balance_micro=balance_micro+CASE WHEN id=clearing THEN payment ELSE -payment END
 WHERE id IN (clearing,h.payer_account_id);
 UPDATE app.quota_periods SET reserved_units=reserved_units-CASE WHEN h.state='settled' THEN 0 ELSE h.reserved_tokens END,
 used_units=used_units+delta,measurement_watermark=measurement_watermark+1 WHERE id=h.quota_period_id;
 UPDATE app.reservations SET state='settled',consumed_amount=amount WHERE id=h.id;
 RETURN CASE WHEN rev=1 THEN status ELSE 'reconciled' END;
END $$;

CREATE FUNCTION app.observe_model() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
BEGIN
 PERFORM app.settle_model(NEW.id);
 RETURN NULL;
END $$;
CREATE TRIGGER bill_model AFTER UPDATE OF state ON run.effects FOR EACH ROW
 WHEN (NEW.kind='model' AND OLD.state='dispatching' AND NEW.state IN ('unknown','succeeded','failed','cancelled'))
 EXECUTE FUNCTION app.observe_model();

CREATE FUNCTION app.reconcile_model(req uuid) RETURNS text LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE f run.effects;
BEGIN
 IF session_user<>'hisuda_api' OR current_database()<>'hisuda_test' THEN RAISE insufficient_privilege; END IF;
 SELECT e.* INTO STRICT f FROM run.effects e JOIN app.tenants t ON e.tenant_id=t.id
 WHERE e.request_id=req AND e.kind='model' AND t.settings @> '{"development":true}';
 RETURN app.settle_model(f.id);
END $$;
GRANT EXECUTE ON FUNCTION app.reconcile_model(uuid) TO hisuda_api;

GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE FUNCTION run.schema_ready() RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,pg_temp AS $$
 SELECT (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS NOT DISTINCT FROM ARRAY[0,1,2,3,4,5,6,7,8,9]::bigint[]
$$;
CREATE OR REPLACE FUNCTION run.dev_main() RETURNS run.sessions LANGUAGE plpgsql
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE s run.sessions; t app.tenants;
BEGIN
 IF session_user<>'hisuda_runtime' OR current_database()<>'hisuda_test'
 OR NOT run.schema_ready() THEN RAISE EXCEPTION 'invalid development schema'; END IF;
 SELECT * INTO STRICT t FROM app.tenants WHERE state='active' AND kind='personal'
 AND settings @> '{"development":true}' FOR SHARE;
 PERFORM set_config('hisuda.tenant_id',t.id::text,true),set_config('hisuda.actor',t.owner_user_id::text,true),
 set_config('hisuda.scope','dev_chat',true);
 SELECT ss.* INTO STRICT s FROM run.sessions ss
 JOIN app.bots b ON (ss.tenant_id,ss.bot_id,ss.id)=(b.tenant_id,b.id,b.main_session_id)
 JOIN app.tenant_members m ON (b.tenant_id,b.owner_user_id)=(m.tenant_id,m.user_id)
 JOIN app.users u ON u.id=m.user_id
 WHERE b.name=coalesce(nullif(current_setting('hisuda.dev_bot',true),''),'hisuda') AND ss.tenant_id=t.id AND ss.kind='main' AND ss.state='active' AND b.state='active'
 AND m.role='owner' AND m.state='active' AND u.id=t.owner_user_id AND u.realm='customer' AND u.state='active'
 AND ss.config_version=b.config_version AND ss.scope_ref=jsonb_build_object('schema_version',1,'owner',u.id,'purpose','dev_chat')
 FOR SHARE OF b,m,u;
 RETURN s;
END $$;
CREATE OR REPLACE FUNCTION run.lock_scope(s run.sessions, root uuid) RETURNS run.root_scopes
LANGUAGE plpgsql SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE g run.root_scopes;
BEGIN
 IF s.room_id IS NOT NULL THEN
  PERFORM FROM app.rooms WHERE tenant_id=s.tenant_id AND id=s.room_id FOR UPDATE;
  IF NOT FOUND THEN RAISE insufficient_privilege; END IF;
 END IF;
 SELECT * INTO STRICT g FROM run.root_scopes WHERE tenant_id=s.tenant_id AND id=root FOR UPDATE;
 PERFORM app.lock_budget(s.tenant_id);
 PERFORM FROM run.dispatch_scopes WHERE tenant_id=s.tenant_id AND consumer='runtime' FOR UPDATE;
 PERFORM FROM run.bot_leases WHERE bot_id=s.bot_id FOR UPDATE;
 PERFORM FROM run.sessions WHERE id=s.id FOR UPDATE;
 RETURN g;
END $$;
CREATE OR REPLACE FUNCTION run.begin_attempt(rid uuid,worker uuid,gen bigint,op text,rev bigint,p jsonb)
RETURNS bigint LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE a run.runs:=run.fence(rid,worker,gen); f run.effects;
BEGIN
 SELECT * INTO STRICT f FROM run.effects WHERE operation_key=op AND tenant_id=a.tenant_id
 AND root_id=a.root_id AND session_id=a.session_id AND state='prepared' AND revision=rev FOR UPDATE;
 IF f.kind='model' THEN
  IF run.model_slot(rid,worker,gen,p) IS NOT TRUE THEN RETURN 0; END IF;
  PERFORM app.reserve_model(f);
 END IF;
 UPDATE run.root_scopes SET steps_used=steps_used+1 WHERE id=a.root_id AND steps_used<max_steps;
 IF NOT FOUND THEN RAISE SQLSTATE 'HS005'; END IF;
 RETURN run.dispatch_effect(rid,worker,gen,op,rev);
END $$;
SET LOCAL ROLE hisuda_owner;
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;
-- +goose StatementEnd

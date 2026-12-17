-- +goose Up
-- +goose StatementBegin
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.schema_ready() RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,pg_temp AS $$
 SELECT (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS NOT DISTINCT FROM ARRAY[0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31,32,33,34,35]::bigint[]
$$;
SET LOCAL ROLE hisuda_owner;
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;

-- 个人云电脑唯一绑定稳定客户账号，组织资源按租户核权。
CREATE TABLE app.boxes(
 id uuid PRIMARY KEY DEFAULT uuidv7(),
 tenant_id uuid NOT NULL,
 owner_user_id uuid NOT NULL,
 scope_kind text NOT NULL CHECK(scope_kind IN ('personal','organization')),
 box_kind text NOT NULL CHECK(box_kind IN ('computer','android')),
 owner_account_id uuid REFERENCES app.users(id),
 profile text NOT NULL DEFAULT 'headless',
 provider_id text UNIQUE,
 node_ref text,
 generation bigint NOT NULL DEFAULT 1 CHECK(generation>0),
 desired_state text NOT NULL DEFAULT 'stopped' CHECK(desired_state IN ('running','stopped','destroyed')),
 observed_state text NOT NULL DEFAULT 'unknown' CHECK(observed_state IN ('creating','running','paused','stopped','destroyed','unknown')),
 cpu_millicores int NOT NULL DEFAULT 1000 CHECK(cpu_millicores>0),
 memory_mib int NOT NULL DEFAULT 1024 CHECK(memory_mib>=128 AND memory_mib%128=0),
 lease_until timestamptz,
 last_seen_at timestamptz,
 traffic_credential_id uuid,
 input_hold boolean NOT NULL DEFAULT false,
 UNIQUE(tenant_id,id),
 FOREIGN KEY(tenant_id,owner_user_id) REFERENCES app.tenant_members(tenant_id,user_id),
 CHECK((scope_kind='personal')=(owner_account_id IS NOT NULL)),
 CHECK(scope_kind<>'personal' OR owner_account_id=owner_user_id)
);
CREATE UNIQUE INDEX boxes_personal_computer_once ON app.boxes(owner_account_id)
 WHERE scope_kind='personal' AND box_kind='computer' AND desired_state<>'destroyed';
ALTER TABLE app.boxes ENABLE ROW LEVEL SECURITY;
ALTER TABLE app.boxes FORCE ROW LEVEL SECURITY;
CREATE POLICY boxes_owner ON app.boxes TO hisuda_owner USING(true);

-- 资源容量预留：与费用预留关联同一 Effect，失联未确认释放仍占容量。
CREATE TABLE app.resource_reservations(
 id uuid PRIMARY KEY DEFAULT uuidv7(),
 tenant_id uuid NOT NULL,
 effect_id uuid NOT NULL,
 resource_kind text NOT NULL CHECK(resource_kind IN ('box_instance','cpu_millicores','memory_mib')),
 resource_ref uuid REFERENCES app.boxes(id),
 units bigint NOT NULL CHECK(units>0),
 state text NOT NULL CHECK(state IN ('reserved','active','released','unknown')),
 expires_at timestamptz NOT NULL,
 observed_ref text,
 UNIQUE(effect_id,resource_kind),
 FOREIGN KEY(tenant_id) REFERENCES app.tenants(id)
);
ALTER TABLE app.resource_reservations ENABLE ROW LEVEL SECURITY;
ALTER TABLE app.resource_reservations FORCE ROW LEVEL SECURITY;
CREATE POLICY resource_res_owner ON app.resource_reservations TO hisuda_owner USING(true);

-- 按稳定个人账户串行裁决首次启动，最多一台可运行个人云电脑。
CREATE FUNCTION app.claim_personal_box(
 p_tenant uuid,
 p_user uuid,
 p_effect uuid,
 p_cpu int,
 p_mem int,
 p_ttl_sec int
) RETURNS TABLE(box_id uuid, generation bigint, provider_id text, state text, reused boolean)
 LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,pg_temp AS $$
DECLARE b app.boxes;
BEGIN
 IF p_cpu IS NULL OR p_cpu <= 0 OR p_mem IS NULL OR p_mem < 128 OR p_mem % 128 <> 0 OR p_ttl_sec <= 0 THEN
  RAISE check_violation;
 END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended(p_user::text, 1602));
 SELECT * INTO b FROM app.boxes
  WHERE owner_account_id=p_user AND scope_kind='personal' AND box_kind='computer' AND desired_state<>'destroyed'
  FOR UPDATE;
 IF NOT FOUND THEN
  INSERT INTO app.boxes(tenant_id,owner_user_id,scope_kind,box_kind,owner_account_id,desired_state,observed_state,cpu_millicores,memory_mib,lease_until)
  VALUES(p_tenant,p_user,'personal','computer',p_user,'running','creating',p_cpu,p_mem,clock_timestamp()+make_interval(secs=>p_ttl_sec))
  RETURNING * INTO b;
  INSERT INTO app.resource_reservations(tenant_id,effect_id,resource_kind,resource_ref,units,state,expires_at)
  VALUES(p_tenant,p_effect,'box_instance',b.id,1,'reserved',b.lease_until)
  ON CONFLICT(effect_id,resource_kind) DO NOTHING;
  RETURN QUERY SELECT b.id, b.generation, coalesce(b.provider_id,''), b.observed_state, false;
  RETURN;
 END IF;
 IF b.tenant_id<>p_tenant THEN
  RAISE insufficient_privilege;
 END IF;
 RETURN QUERY SELECT b.id, b.generation, coalesce(b.provider_id,''), b.observed_state, true;
END $$;

CREATE FUNCTION app.update_box_state(
 p_box uuid,
 p_expected_gen bigint,
 p_provider_id text,
 p_desired text,
 p_observed text,
 p_effect uuid
) RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,pg_temp AS $$
DECLARE updated int;
BEGIN
 UPDATE app.boxes SET
  provider_id=coalesce(nullif(p_provider_id,''),provider_id),
  desired_state=coalesce(nullif(p_desired,''),desired_state),
  observed_state=coalesce(nullif(p_observed,''),observed_state),
  generation=CASE WHEN p_observed='destroyed' THEN generation+1 ELSE generation END,
  last_seen_at=clock_timestamp()
  WHERE id=p_box AND generation=p_expected_gen;
 GET DIAGNOSTICS updated=ROW_COUNT;
 IF updated=0 THEN
  RETURN false;
 END IF;
 IF p_effect IS NOT NULL THEN
  UPDATE app.resource_reservations SET
   state=CASE
    WHEN p_observed='running' THEN 'active'
    WHEN p_observed='destroyed' THEN 'released'
    WHEN p_observed='unknown' THEN 'unknown'
    ELSE state
   END,
   observed_ref=coalesce(nullif(p_provider_id,''),observed_ref)
   WHERE effect_id=p_effect;
 END IF;
 RETURN true;
END $$;

REVOKE EXECUTE ON FUNCTION app.claim_personal_box(uuid,uuid,uuid,int,int,int),
 app.update_box_state(uuid,bigint,text,text,text,uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.claim_personal_box(uuid,uuid,uuid,int,int,int),
 app.update_box_state(uuid,bigint,text,text,text,uuid) TO hisuda_runtime, hisuda_api;
-- +goose StatementEnd

-- +goose Up

-- +goose StatementBegin

REVOKE ALL ON SCHEMA public FROM PUBLIC;

ALTER DEFAULT PRIVILEGES REVOKE EXECUTE ON FUNCTIONS FROM PUBLIC;

CREATE SCHEMA app;

CREATE SCHEMA run;

CREATE TABLE app.auth_sessions (
    id uuid DEFAULT uuidv7() NOT NULL,
    user_id uuid NOT NULL,
    identity_id uuid NOT NULL,
    tenant_id uuid NOT NULL,
    audience text NOT NULL,
    token_hash bytea NOT NULL,
    refresh_family uuid DEFAULT uuidv7() NOT NULL,
    security_epoch bigint NOT NULL,
    expires_at timestamp with time zone NOT NULL,
    revoked_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT clock_timestamp() NOT NULL,
    updated_at timestamp with time zone DEFAULT clock_timestamp() NOT NULL,
    revision bigint DEFAULT 1 NOT NULL,
    CONSTRAINT auth_sessions_audience_check CHECK ((audience = ANY (ARRAY['customer'::text, 'staff'::text]))),
    CONSTRAINT auth_sessions_revision_check CHECK ((revision > 0)),
    CONSTRAINT auth_sessions_token_hash_check CHECK ((length(token_hash) = 32))
);

ALTER TABLE ONLY app.auth_sessions FORCE ROW LEVEL SECURITY;

CREATE TABLE app.messages (
    id uuid DEFAULT uuidv7() NOT NULL,
    tenant_id uuid NOT NULL,
    room_id uuid NOT NULL,
    seq bigint,
    sender_kind text NOT NULL,
    sender_id uuid NOT NULL,
    client_key text NOT NULL,
    request_hash bytea NOT NULL,
    body text NOT NULL,
    state text NOT NULL,
    message_revision bigint DEFAULT 1 NOT NULL,
    effect_id uuid,
    originating_run_id uuid,
    reply_to_id uuid,
    created_at timestamp with time zone DEFAULT clock_timestamp() NOT NULL,
    stream_meta jsonb,
    CONSTRAINT messages_check CHECK ((((sender_kind = 'user'::text) AND (effect_id IS NULL) AND (originating_run_id IS NULL)) OR ((sender_kind = 'bot'::text) AND (effect_id IS NOT NULL) AND (originating_run_id IS NOT NULL)))),
    CONSTRAINT messages_check1 CHECK (((octet_length(body) <= 32768) AND (((seq IS NULL) AND (state = 'streaming'::text) AND (body = ''::text) AND (stream_meta IS NOT NULL) AND (sender_kind = 'bot'::text)) OR ((seq IS NOT NULL) AND ((body <> ''::text) = (state <> 'redacted'::text)))))),
    CONSTRAINT messages_message_revision_check CHECK ((message_revision > 0)),
    CONSTRAINT messages_request_hash_check CHECK ((length(request_hash) = 32)),
    CONSTRAINT messages_seq_check CHECK ((seq > 0)),
    CONSTRAINT messages_state_check CHECK ((state = ANY (ARRAY['streaming'::text, 'published'::text, 'interrupted'::text, 'redacted'::text])))
);

ALTER TABLE ONLY app.messages FORCE ROW LEVEL SECURITY;

CREATE TABLE run.effects (
    id uuid DEFAULT uuidv7() NOT NULL,
    tenant_id uuid NOT NULL,
    executor text NOT NULL,
    kind text NOT NULL,
    operation_key text NOT NULL,
    intent_hash text NOT NULL,
    root_id uuid,
    session_id uuid,
    request_id bigint,
    call_id text,
    originating_run_id uuid,
    action text NOT NULL,
    tool_name text,
    tool_version text,
    args_ref jsonb NOT NULL,
    args_hash text NOT NULL,
    state text DEFAULT 'prepared'::text NOT NULL,
    source_event_id uuid,
    dispatch_evidence jsonb DEFAULT '{"events": [], "schema_version": 1, "reconciliation_only": false}'::jsonb NOT NULL,
    dispatch_owner uuid,
    dispatch_generation bigint DEFAULT 0 NOT NULL,
    dispatch_until timestamp with time zone,
    external_ref text,
    continuation_state jsonb,
    receipt jsonb,
    replay_policy text NOT NULL,
    next_check_at timestamp with time zone,
    cancel_requested_at timestamp with time zone,
    revision bigint DEFAULT 1 NOT NULL,
    created_at timestamp with time zone DEFAULT clock_timestamp() NOT NULL,
    updated_at timestamp with time zone DEFAULT clock_timestamp() NOT NULL,
    CONSTRAINT effects_action_check CHECK (((length(action) >= 1) AND (length(action) <= 128))),
    CONSTRAINT effects_args_ref_check CHECK (((jsonb_typeof(args_ref) = 'object'::text) AND (octet_length((args_ref)::text) <= 16777216))),
    CONSTRAINT effects_call_id_check CHECK (((length(call_id) >= 1) AND (length(call_id) <= 512))),
    CONSTRAINT effects_check CHECK ((args_hash = encode(sha256(convert_to((args_ref)::text, 'UTF8'::name)), 'hex'::text))),
    CONSTRAINT effects_check1 CHECK (((kind <> 'model'::text) OR ((executor = 'runtime'::text) AND (root_id IS NOT NULL) AND (request_id IS NOT NULL) AND (call_id IS NULL)))),
    CONSTRAINT effects_check2 CHECK (((kind <> 'product'::text) OR (executor = 'product'::text))),
    CONSTRAINT effects_check3 CHECK (((kind <> 'tool'::text) OR ((root_id IS NOT NULL) AND (session_id IS NOT NULL) AND (request_id IS NOT NULL) AND (call_id IS NOT NULL) AND (tool_name IS NOT NULL) AND (tool_version IS NOT NULL)))),
    CONSTRAINT effects_check4 CHECK (((dispatch_owner IS NULL) = (dispatch_until IS NULL))),
    CONSTRAINT effects_check5 CHECK (((dispatch_owner IS NULL) OR (dispatch_generation > 0))),
    CONSTRAINT effects_check6 CHECK (((state <> 'dispatching'::text) OR (dispatch_owner IS NOT NULL))),
    CONSTRAINT effects_check7 CHECK (((state <> 'pending'::text) OR ((external_ref IS NOT NULL) AND (next_check_at IS NOT NULL)))),
    CONSTRAINT effects_check8 CHECK (((state <> ALL (ARRAY['succeeded'::text, 'failed'::text, 'cancelled'::text])) OR ((receipt IS NOT NULL) AND (dispatch_owner IS NULL)))),
    CONSTRAINT effects_continuation_state_check CHECK ((octet_length((continuation_state)::text) <= 4096)),
    CONSTRAINT effects_dispatch_evidence_check CHECK (((dispatch_evidence @> '{"schema_version": 1}'::jsonb) AND (jsonb_typeof((dispatch_evidence -> 'events'::text)) = 'array'::text) AND (jsonb_array_length((dispatch_evidence -> 'events'::text)) <= 1024) AND (octet_length((dispatch_evidence)::text) <= 33554432))),
    CONSTRAINT effects_dispatch_generation_check CHECK ((dispatch_generation >= 0)),
    CONSTRAINT effects_executor_check CHECK ((executor = ANY (ARRAY['runtime'::text, 'product'::text]))),
    CONSTRAINT effects_external_ref_check CHECK (((length(external_ref) >= 1) AND (length(external_ref) <= 512))),
    CONSTRAINT effects_intent_hash_check CHECK ((intent_hash ~ '^[0-9a-f]{64}$'::text)),
    CONSTRAINT effects_kind_check CHECK ((kind = ANY (ARRAY['model'::text, 'tool'::text, 'product'::text]))),
    CONSTRAINT effects_operation_key_check CHECK (((length(operation_key) >= 1) AND (length(operation_key) <= 768))),
    CONSTRAINT effects_receipt_check CHECK (((jsonb_typeof(receipt) = 'object'::text) AND (octet_length((receipt)::text) <= 16777216))),
    CONSTRAINT effects_replay_policy_check CHECK ((replay_policy = ANY (ARRAY['verify'::text, 'query'::text]))),
    CONSTRAINT effects_request_id_check CHECK ((request_id > 0)),
    CONSTRAINT effects_revision_check CHECK ((revision > 0)),
    CONSTRAINT effects_state_check CHECK ((state = ANY (ARRAY['prepared'::text, 'dispatching'::text, 'pending'::text, 'unknown'::text, 'succeeded'::text, 'failed'::text, 'cancelled'::text])))
);

ALTER TABLE ONLY run.effects FORCE ROW LEVEL SECURITY;

CREATE FUNCTION app.immutable_fact() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN RAISE check_violation; END $$;

CREATE FUNCTION app.member_revision() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'app', 'pg_temp'
    AS $$
BEGIN
 UPDATE app.rooms SET revision=revision+1 WHERE id IN (OLD.room_id,NEW.room_id);
 RETURN NULL;
END $$;

CREATE TABLE app.ledger_accounts (
    id uuid DEFAULT uuidv7() NOT NULL,
    tenant_id uuid NOT NULL,
    owner_kind text NOT NULL,
    owner_id uuid NOT NULL,
    unit text NOT NULL,
    kind text NOT NULL,
    balance_micro bigint DEFAULT 0 NOT NULL,
    CONSTRAINT ledger_accounts_check CHECK (((kind = 'clearing'::text) OR (balance_micro >= 0)))
);

ALTER TABLE ONLY app.ledger_accounts FORCE ROW LEVEL SECURITY;

CREATE FUNCTION app.room_stream() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'app', 'pg_temp'
    AS $$
BEGIN
 INSERT INTO app.visible_streams(tenant_id,kind,resource_id) VALUES(NEW.tenant_id,'room',NEW.id);
 RETURN NEW;
END $$;

CREATE TABLE run.runs (
    id uuid DEFAULT uuidv7() NOT NULL,
    tenant_id uuid NOT NULL,
    root_id uuid NOT NULL,
    session_id uuid NOT NULL,
    mode text DEFAULT 'act'::text NOT NULL,
    active_request_id uuid,
    event_refs uuid[] NOT NULL,
    state text DEFAULT 'active'::text NOT NULL,
    phase text DEFAULT 'admitted'::text NOT NULL,
    claim_owner uuid DEFAULT gen_random_uuid() NOT NULL,
    claim_generation bigint NOT NULL,
    claim_until timestamp with time zone NOT NULL,
    session_writer_epoch bigint NOT NULL,
    bot_lease_epoch bigint NOT NULL,
    root_cancel_epoch bigint NOT NULL,
    checkpoint jsonb NOT NULL,
    started_at timestamp with time zone DEFAULT clock_timestamp() NOT NULL,
    ended_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    revision bigint DEFAULT 1 NOT NULL,
    task_id uuid,
    CONSTRAINT runs_bot_lease_epoch_check CHECK ((bot_lease_epoch > 0)),
    CONSTRAINT runs_check CHECK (((state = 'active'::text) = (ended_at IS NULL))),
    CONSTRAINT runs_checkpoint_check CHECK (((checkpoint @> '{"schema_version": 1}'::jsonb) AND (octet_length((checkpoint)::text) <= 1024))),
    CONSTRAINT runs_claim_generation_check CHECK ((claim_generation > 0)),
    CONSTRAINT runs_event_refs_check CHECK ((cardinality(event_refs) > 0)),
    CONSTRAINT runs_mode_check CHECK ((mode = 'act'::text)),
    CONSTRAINT runs_phase_check CHECK ((phase = ANY (ARRAY['admitted'::text, 'request'::text, 'tools'::text, 'answered'::text, 'stopped'::text, 'failed'::text]))),
    CONSTRAINT runs_root_cancel_epoch_check CHECK ((root_cancel_epoch >= 0)),
    CONSTRAINT runs_session_writer_epoch_check CHECK ((session_writer_epoch > 0)),
    CONSTRAINT runs_state_check CHECK ((state = ANY (ARRAY['active'::text, 'yielded'::text, 'succeeded'::text, 'failed'::text, 'cancelled'::text, 'interrupted'::text])))
);

ALTER TABLE ONLY run.runs FORCE ROW LEVEL SECURITY;

CREATE FUNCTION run.preserve_main() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO 'pg_catalog', 'app', 'run', 'pg_temp'
    AS $$
BEGIN
    IF OLD.kind='main' AND (TG_OP='DELETE' OR
        (NEW.tenant_id,NEW.id,NEW.bot_tenant_id,NEW.bot_id,NEW.kind)
        IS DISTINCT FROM (OLD.tenant_id,OLD.id,OLD.bot_tenant_id,OLD.bot_id,OLD.kind)) THEN
        RAISE check_violation USING MESSAGE='Immutable Main identity';
    END IF;
    IF TG_OP='DELETE' THEN
        RETURN OLD;
    END IF;
    RETURN NEW;
END $$;

CREATE TABLE app.auth_challenges (
    id uuid DEFAULT uuidv7() NOT NULL,
    user_id uuid,
    purpose text NOT NULL,
    channel text NOT NULL,
    target_lookup_hash bytea NOT NULL,
    proof_hash bytea NOT NULL,
    flow_metadata jsonb NOT NULL,
    expires_at timestamp with time zone NOT NULL,
    attempts integer DEFAULT 0 NOT NULL,
    state text DEFAULT 'issued'::text NOT NULL,
    consumed_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT clock_timestamp() NOT NULL,
    updated_at timestamp with time zone DEFAULT clock_timestamp() NOT NULL,
    revision bigint DEFAULT 1 NOT NULL,
    CONSTRAINT auth_challenges_attempts_check CHECK ((attempts = ANY (ARRAY[0, 1]))),
    CONSTRAINT auth_challenges_channel_check CHECK ((channel = 'password'::text)),
    CONSTRAINT auth_challenges_check CHECK ((((state = 'issued'::text) = (consumed_at IS NULL)) AND ((state = 'issued'::text) = (attempts = 0)))),
    CONSTRAINT auth_challenges_proof_hash_check CHECK ((length(proof_hash) = 32)),
    CONSTRAINT auth_challenges_purpose_check CHECK ((purpose = 'login'::text)),
    CONSTRAINT auth_challenges_revision_check CHECK ((revision > 0)),
    CONSTRAINT auth_challenges_state_check CHECK ((state = ANY (ARRAY['issued'::text, 'consumed'::text, 'failed'::text])))
);

ALTER TABLE ONLY app.auth_challenges FORCE ROW LEVEL SECURITY;

CREATE TABLE app.bots (
    id uuid DEFAULT uuidv7() NOT NULL,
    tenant_id uuid NOT NULL,
    owner_user_id uuid NOT NULL,
    name text NOT NULL,
    persona text NOT NULL,
    avatar text NOT NULL,
    state text DEFAULT 'provisioning'::text NOT NULL,
    config_version bigint DEFAULT 1 NOT NULL,
    lifecycle_epoch bigint DEFAULT 1 NOT NULL,
    default_dm_id uuid,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    revision bigint DEFAULT 1 NOT NULL,
    main_session_id uuid,
    CONSTRAINT active_dm CHECK (((state = 'active'::text) = (default_dm_id IS NOT NULL))),
    CONSTRAINT bot_main_state CHECK ((((state = 'provisioning'::text) AND (main_session_id IS NULL)) OR ((state = 'active'::text) AND (main_session_id IS NOT NULL)))),
    CONSTRAINT bots_check CHECK (((id <> tenant_id) AND (id <> owner_user_id))),
    CONSTRAINT bots_config_version_check CHECK ((config_version > 0)),
    CONSTRAINT bots_lifecycle_epoch_check CHECK ((lifecycle_epoch > 0)),
    CONSTRAINT bots_name_check CHECK ((btrim(name) <> ''::text)),
    CONSTRAINT bots_revision_check CHECK ((revision > 0))
);

ALTER TABLE ONLY app.bots FORCE ROW LEVEL SECURITY;

CREATE TABLE app.credentials (
    id uuid NOT NULL,
    tenant_id uuid NOT NULL,
    owner_user_id uuid NOT NULL,
    purpose text NOT NULL,
    provider text NOT NULL,
    endpoint text NOT NULL,
    account text NOT NULL,
    material_kind text NOT NULL,
    ciphertext bytea NOT NULL,
    wrapped_dek bytea NOT NULL,
    nonce bytea NOT NULL,
    key_version integer NOT NULL,
    aad bytea NOT NULL,
    state text NOT NULL,
    expires_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT clock_timestamp() NOT NULL,
    updated_at timestamp with time zone DEFAULT clock_timestamp() NOT NULL,
    revision bigint DEFAULT 1 NOT NULL,
    CONSTRAINT credentials_account_check CHECK ((account ~ '^[a-f0-9]{64}$'::text)),
    CONSTRAINT credentials_key_version_check CHECK ((key_version > 0)),
    CONSTRAINT credentials_material_kind_check CHECK ((material_kind = 'encrypted_secret'::text)),
    CONSTRAINT credentials_nonce_check CHECK ((length(nonce) = 12)),
    CONSTRAINT credentials_provider_check CHECK ((provider = 'tokenhub'::text)),
    CONSTRAINT credentials_purpose_check CHECK ((purpose = 'model.responses'::text)),
    CONSTRAINT credentials_revision_check CHECK ((revision > 0)),
    CONSTRAINT credentials_state_check CHECK ((state = ANY (ARRAY['active'::text, 'revoked'::text]))),
    CONSTRAINT credentials_wrapped_dek_check CHECK ((length(wrapped_dek) = 60))
);

ALTER TABLE ONLY app.credentials FORCE ROW LEVEL SECURITY;

CREATE TABLE app.entitlements (
    id uuid DEFAULT uuidv7() NOT NULL,
    tenant_id uuid NOT NULL,
    beneficiary_kind text NOT NULL,
    beneficiary_id uuid NOT NULL,
    source_kind text NOT NULL,
    source_ref text,
    grant_key text NOT NULL,
    plan_ref text,
    benefits_snapshot jsonb NOT NULL,
    policy_digest text NOT NULL,
    effective_from timestamp with time zone NOT NULL,
    effective_until timestamp with time zone,
    state text NOT NULL,
    granted_by text NOT NULL,
    revoked_at timestamp with time zone,
    CONSTRAINT entitlements_check CHECK ((effective_until > effective_from)),
    CONSTRAINT entitlements_check1 CHECK (((state = 'revoked'::text) = (revoked_at IS NOT NULL))),
    CONSTRAINT entitlements_source_kind_check CHECK (((source_kind = 'dev'::text) OR ((source_kind = 'dm_test'::text) AND (current_database() = 'hisuda_test'::name)))),
    CONSTRAINT entitlements_state_check CHECK ((state = ANY (ARRAY['active'::text, 'revoked'::text, 'expired'::text])))
);

ALTER TABLE ONLY app.entitlements FORCE ROW LEVEL SECURITY;

CREATE TABLE app.grants (
    id uuid DEFAULT uuidv7() NOT NULL,
    tenant_id uuid NOT NULL,
    principal_kind text NOT NULL,
    principal_id uuid NOT NULL,
    resource_kind text NOT NULL,
    resource_id uuid NOT NULL,
    actions text[] NOT NULL,
    constraints jsonb NOT NULL,
    data_release_scope text NOT NULL,
    policy_epoch bigint NOT NULL,
    data_epoch bigint NOT NULL,
    expires_at timestamp with time zone,
    revoked_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT clock_timestamp() NOT NULL,
    updated_at timestamp with time zone DEFAULT clock_timestamp() NOT NULL,
    revision bigint DEFAULT 1 NOT NULL,
    CONSTRAINT grants_check CHECK ((resource_id = tenant_id)),
    CONSTRAINT grants_data_release_scope_check CHECK ((data_release_scope = 'owner'::text)),
    CONSTRAINT grants_principal_kind_check CHECK ((principal_kind = 'user'::text)),
    CONSTRAINT grants_resource_kind_check CHECK ((resource_kind = 'personal'::text)),
    CONSTRAINT grants_revision_check CHECK ((revision > 0))
);

ALTER TABLE ONLY app.grants FORCE ROW LEVEL SECURITY;

CREATE TABLE app.identities (
    id uuid DEFAULT uuidv7() NOT NULL,
    user_id uuid NOT NULL,
    realm text NOT NULL,
    provider text NOT NULL,
    issuer text NOT NULL,
    subject text NOT NULL,
    address_lookup_hash bytea NOT NULL,
    verified_at timestamp with time zone,
    state text NOT NULL,
    created_at timestamp with time zone DEFAULT clock_timestamp() NOT NULL,
    updated_at timestamp with time zone DEFAULT clock_timestamp() NOT NULL,
    revision bigint DEFAULT 1 NOT NULL,
    CONSTRAINT identities_check CHECK (((subject = encode(address_lookup_hash, 'hex'::text)) AND (length(address_lookup_hash) = 32))),
    CONSTRAINT identities_issuer_check CHECK ((issuer = 'hisuda'::text)),
    CONSTRAINT identities_provider_check CHECK ((provider = 'password'::text)),
    CONSTRAINT identities_realm_check CHECK ((realm = 'customer'::text)),
    CONSTRAINT identities_revision_check CHECK ((revision > 0)),
    CONSTRAINT identities_state_check CHECK ((state = ANY (ARRAY['active'::text, 'disabled'::text])))
);

ALTER TABLE ONLY app.identities FORCE ROW LEVEL SECURITY;

CREATE TABLE app.ledger_entries (
    tenant_id uuid NOT NULL,
    transaction_id uuid NOT NULL,
    line_no integer NOT NULL,
    account_id uuid NOT NULL,
    unit text NOT NULL,
    amount_micro bigint NOT NULL,
    CONSTRAINT ledger_entries_line_no_check CHECK ((line_no > 0))
);

ALTER TABLE ONLY app.ledger_entries FORCE ROW LEVEL SECURITY;

CREATE TABLE app.ledger_transactions (
    id uuid DEFAULT uuidv7() NOT NULL,
    tenant_id uuid NOT NULL,
    business_key text NOT NULL,
    kind text NOT NULL,
    related_transaction_id uuid,
    usage_id uuid,
    order_id uuid,
    created_at timestamp with time zone DEFAULT clock_timestamp() NOT NULL
);

ALTER TABLE ONLY app.ledger_transactions FORCE ROW LEVEL SECURITY;

CREATE TABLE app.publications (
    tenant_id uuid NOT NULL,
    room_id uuid NOT NULL,
    message_id uuid NOT NULL,
    effect_id uuid NOT NULL,
    model_id uuid NOT NULL,
    stream_key text NOT NULL,
    permit jsonb NOT NULL,
    receipts jsonb DEFAULT '{}'::jsonb NOT NULL,
    last_segment bigint DEFAULT 0 NOT NULL
);

ALTER TABLE ONLY app.publications FORCE ROW LEVEL SECURITY;

CREATE TABLE app.quota_periods (
    id uuid DEFAULT uuidv7() NOT NULL,
    tenant_id uuid NOT NULL,
    beneficiary_kind text NOT NULL,
    beneficiary_id uuid NOT NULL,
    quota_key text NOT NULL,
    unit text NOT NULL,
    period_start timestamp with time zone NOT NULL,
    period_end timestamp with time zone NOT NULL,
    effective_policy_digest text NOT NULL,
    limit_units bigint NOT NULL,
    reserved_units bigint DEFAULT 0 NOT NULL,
    used_units bigint DEFAULT 0 NOT NULL,
    measurement_watermark bigint DEFAULT 0 NOT NULL,
    CONSTRAINT quota_periods_check CHECK ((period_end > period_start)),
    CONSTRAINT quota_periods_limit_units_check CHECK ((limit_units >= 0)),
    CONSTRAINT quota_periods_measurement_watermark_check CHECK ((measurement_watermark >= 0)),
    CONSTRAINT quota_periods_reserved_units_check CHECK ((reserved_units >= 0)),
    CONSTRAINT quota_periods_used_units_check CHECK ((used_units >= 0))
);

ALTER TABLE ONLY app.quota_periods FORCE ROW LEVEL SECURITY;

CREATE TABLE app.request_receipts (
    id uuid DEFAULT uuidv7() NOT NULL,
    tenant_id uuid NOT NULL,
    actor_realm text NOT NULL,
    actor_kind text NOT NULL,
    actor_id uuid NOT NULL,
    operation text NOT NULL,
    idempotency_key text NOT NULL,
    request_hash bytea NOT NULL,
    http_status integer NOT NULL,
    result_ref uuid NOT NULL,
    created_at timestamp with time zone DEFAULT clock_timestamp() NOT NULL,
    expires_at timestamp with time zone NOT NULL,
    response jsonb,
    message_id uuid,
    CONSTRAINT request_receipts_actor_kind_check CHECK ((actor_kind = 'user'::text)),
    CONSTRAINT request_receipts_actor_realm_check CHECK ((actor_realm = 'customer'::text)),
    CONSTRAINT request_receipts_check CHECK (((((((operation = 'bot.create'::text) AND (http_status = 201)) OR ((operation = ANY (ARRAY['bot.rename'::text, 'bot.rename_queued'::text])) AND (http_status = 200)) OR ((operation = 'bot.probe'::text) AND (http_status = 202))) AND (message_id IS NULL)) OR ((operation = 'message.send'::text) AND (http_status = 202) AND (message_id IS NOT NULL))) AND (response IS NOT NULL))),
    CONSTRAINT request_receipts_idempotency_key_check CHECK (((length(idempotency_key) >= 1) AND (length(idempotency_key) <= 128)))
);

ALTER TABLE ONLY app.request_receipts FORCE ROW LEVEL SECURITY;

CREATE TABLE app.reservations (
    id uuid DEFAULT uuidv7() NOT NULL,
    tenant_id uuid NOT NULL,
    payer_account_id uuid NOT NULL,
    root_id uuid NOT NULL,
    effect_id uuid NOT NULL,
    request_key text NOT NULL,
    request_hash text NOT NULL,
    unit text NOT NULL,
    reserved_amount bigint NOT NULL,
    consumed_amount bigint DEFAULT 0 NOT NULL,
    reserved_tokens bigint NOT NULL,
    price_ref text NOT NULL,
    limit_snapshot jsonb NOT NULL,
    state text NOT NULL,
    expires_at timestamp with time zone NOT NULL,
    quota_period_id uuid NOT NULL,
    created_at timestamp with time zone DEFAULT clock_timestamp() NOT NULL,
    CONSTRAINT reservations_check CHECK (((consumed_amount >= 0) AND (consumed_amount <= reserved_amount))),
    CONSTRAINT reservations_reserved_amount_check CHECK ((reserved_amount >= 0)),
    CONSTRAINT reservations_reserved_tokens_check CHECK ((reserved_tokens > 0)),
    CONSTRAINT reservations_state_check CHECK ((state = ANY (ARRAY['open'::text, 'settled'::text, 'released'::text, 'disputed'::text])))
);

ALTER TABLE ONLY app.reservations FORCE ROW LEVEL SECURITY;

CREATE TABLE app.room_members (
    id uuid DEFAULT uuidv7() NOT NULL,
    tenant_id uuid NOT NULL,
    room_id uuid NOT NULL,
    principal_tenant_id uuid NOT NULL,
    user_id uuid,
    bot_id uuid,
    role text NOT NULL,
    state text NOT NULL,
    joined_seq bigint DEFAULT 1 NOT NULL,
    last_read_seq bigint DEFAULT 0 NOT NULL,
    settings jsonb DEFAULT '{"schema_version": 1}'::jsonb NOT NULL,
    created_at timestamp with time zone DEFAULT clock_timestamp() NOT NULL,
    updated_at timestamp with time zone DEFAULT clock_timestamp() NOT NULL,
    revision bigint DEFAULT 1 NOT NULL,
    CONSTRAINT room_members_check CHECK ((principal_tenant_id = tenant_id)),
    CONSTRAINT room_members_check1 CHECK (((num_nonnulls(user_id, bot_id) = 1) AND ((role = 'owner'::text) = (user_id IS NOT NULL)))),
    CONSTRAINT room_members_revision_check CHECK ((revision > 0)),
    CONSTRAINT room_members_role_check CHECK ((role = ANY (ARRAY['owner'::text, 'bot'::text]))),
    CONSTRAINT room_members_state_check CHECK ((state = 'active'::text))
);

ALTER TABLE ONLY app.room_members FORCE ROW LEVEL SECURITY;

CREATE TABLE app.rooms (
    id uuid DEFAULT uuidv7() NOT NULL,
    tenant_id uuid NOT NULL,
    owner_user_id uuid NOT NULL,
    kind text NOT NULL,
    title text NOT NULL,
    state text NOT NULL,
    dm_bot_id uuid NOT NULL,
    creation_key text NOT NULL,
    next_message_seq bigint DEFAULT 1 NOT NULL,
    wave_epoch bigint DEFAULT 0 NOT NULL,
    created_at timestamp with time zone DEFAULT clock_timestamp() NOT NULL,
    updated_at timestamp with time zone DEFAULT clock_timestamp() NOT NULL,
    revision bigint DEFAULT 1 NOT NULL,
    CONSTRAINT rooms_kind_check CHECK ((kind = 'dm'::text)),
    CONSTRAINT rooms_revision_check CHECK ((revision > 0)),
    CONSTRAINT rooms_state_check CHECK ((state = 'active'::text))
);

ALTER TABLE ONLY app.rooms FORCE ROW LEVEL SECURITY;

CREATE TABLE app.sdk_dispatches (
    tenant_id uuid NOT NULL,
    effect_id uuid NOT NULL,
    generation bigint NOT NULL,
    created_at timestamp with time zone DEFAULT clock_timestamp() NOT NULL,
    CONSTRAINT sdk_dispatches_generation_check CHECK ((generation > 0))
);

ALTER TABLE ONLY app.sdk_dispatches FORCE ROW LEVEL SECURITY;

CREATE TABLE app.tenant_members (
    tenant_id uuid NOT NULL,
    user_id uuid NOT NULL,
    role text NOT NULL,
    state text NOT NULL,
    joined_at timestamp with time zone DEFAULT now() NOT NULL,
    revoked_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    revision bigint DEFAULT 1 NOT NULL,
    CONSTRAINT tenant_members_check CHECK ((tenant_id <> user_id)),
    CONSTRAINT tenant_members_check1 CHECK (((state = 'revoked'::text) = (revoked_at IS NOT NULL))),
    CONSTRAINT tenant_members_revision_check CHECK ((revision > 0)),
    CONSTRAINT tenant_members_role_check CHECK ((role = ANY (ARRAY['owner'::text, 'member'::text]))),
    CONSTRAINT tenant_members_state_check CHECK ((state = ANY (ARRAY['active'::text, 'revoked'::text])))
);

ALTER TABLE ONLY app.tenant_members FORCE ROW LEVEL SECURITY;

CREATE TABLE app.tenants (
    id uuid DEFAULT uuidv7() NOT NULL,
    kind text NOT NULL,
    owner_user_id uuid NOT NULL,
    name text NOT NULL,
    state text NOT NULL,
    policy_epoch bigint DEFAULT 1 NOT NULL,
    data_epoch bigint DEFAULT 1 NOT NULL,
    settings jsonb DEFAULT '{"development": false, "schema_version": 1}'::jsonb NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    revision bigint DEFAULT 1 NOT NULL,
    CONSTRAINT tenants_check CHECK ((owner_user_id <> id)),
    CONSTRAINT tenants_data_epoch_check CHECK ((data_epoch > 0)),
    CONSTRAINT tenants_kind_check CHECK ((kind = ANY (ARRAY['personal'::text, 'organization'::text, 'platform'::text]))),
    CONSTRAINT tenants_name_check CHECK ((btrim(name) <> ''::text)),
    CONSTRAINT tenants_policy_epoch_check CHECK ((policy_epoch > 0)),
    CONSTRAINT tenants_revision_check CHECK ((revision > 0)),
    CONSTRAINT tenants_settings_check CHECK ((settings = ANY (ARRAY['{"development": false, "schema_version": 1}'::jsonb, '{"development": true, "schema_version": 1}'::jsonb]))),
    CONSTRAINT tenants_state_check CHECK ((state = ANY (ARRAY['active'::text, 'suspended'::text, 'deleting'::text, 'deleted'::text])))
);

ALTER TABLE ONLY app.tenants FORCE ROW LEVEL SECURITY;

CREATE TABLE app.usage (
    id uuid DEFAULT uuidv7() NOT NULL,
    tenant_id uuid NOT NULL,
    payer_account_id uuid NOT NULL,
    root_id uuid NOT NULL,
    effect_id uuid NOT NULL,
    request_id bigint NOT NULL,
    purpose text NOT NULL,
    supplier text NOT NULL,
    supplier_account text NOT NULL,
    usage_key text NOT NULL,
    current_revision bigint NOT NULL,
    state text NOT NULL,
    CONSTRAINT usage_current_revision_check CHECK ((current_revision > 0)),
    CONSTRAINT usage_state_check CHECK ((state = ANY (ARRAY['estimated'::text, 'confirmed'::text, 'unknown'::text, 'reconciled'::text])))
);

ALTER TABLE ONLY app.usage FORCE ROW LEVEL SECURITY;

CREATE TABLE app.usage_revisions (
    tenant_id uuid NOT NULL,
    usage_id uuid NOT NULL,
    revision bigint NOT NULL,
    measurement jsonb NOT NULL,
    source_receipt_ref text NOT NULL,
    receipt_hash text NOT NULL,
    confidence text NOT NULL,
    observed_at timestamp with time zone DEFAULT clock_timestamp() NOT NULL,
    supersedes bigint,
    CONSTRAINT usage_revisions_check CHECK (((revision > 0) AND (NOT (supersedes IS DISTINCT FROM NULLIF((revision - 1), 0))))),
    CONSTRAINT usage_revisions_confidence_check CHECK ((confidence = ANY (ARRAY['estimated'::text, 'confirmed'::text, 'unknown'::text, 'reconciled'::text])))
);

ALTER TABLE ONLY app.usage_revisions FORCE ROW LEVEL SECURITY;

CREATE TABLE app.users (
    id uuid DEFAULT uuidv7() NOT NULL,
    realm text NOT NULL,
    display_name text NOT NULL,
    locale text NOT NULL,
    timezone text NOT NULL,
    state text NOT NULL,
    password_hash text,
    security_epoch bigint DEFAULT 1 NOT NULL,
    deletion_requested_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    revision bigint DEFAULT 1 NOT NULL,
    CONSTRAINT users_display_name_check CHECK ((btrim(display_name) <> ''::text)),
    CONSTRAINT users_realm_check CHECK ((realm = ANY (ARRAY['customer'::text, 'staff'::text]))),
    CONSTRAINT users_revision_check CHECK ((revision > 0)),
    CONSTRAINT users_security_epoch_check CHECK ((security_epoch > 0)),
    CONSTRAINT users_state_check CHECK ((state = ANY (ARRAY['active'::text, 'suspended'::text, 'deleting'::text, 'deleted'::text])))
);

ALTER TABLE ONLY app.users FORCE ROW LEVEL SECURITY;

CREATE TABLE app.visible_events (
    tenant_id uuid NOT NULL,
    stream_kind text NOT NULL,
    stream_id uuid NOT NULL,
    seq bigint NOT NULL,
    event_key uuid NOT NULL,
    event_type text NOT NULL,
    resource_revision bigint NOT NULL,
    payload jsonb NOT NULL,
    created_at timestamp with time zone DEFAULT clock_timestamp() NOT NULL,
    redacted_at timestamp with time zone,
    CONSTRAINT visible_events_event_type_check CHECK ((event_type = ANY (ARRAY['message.published'::text, 'message.append'::text, 'message.interrupted'::text, 'message.redacted'::text]))),
    CONSTRAINT visible_events_seq_check CHECK ((seq > 0))
);

ALTER TABLE ONLY app.visible_events FORCE ROW LEVEL SECURITY;

CREATE TABLE app.visible_streams (
    tenant_id uuid NOT NULL,
    kind text NOT NULL,
    resource_id uuid NOT NULL,
    next_seq bigint DEFAULT 1 NOT NULL,
    redaction_epoch bigint DEFAULT 0 NOT NULL,
    signing_key bytea DEFAULT sha256((uuid_send(gen_random_uuid()) || uuid_send(gen_random_uuid()))) NOT NULL,
    CONSTRAINT visible_streams_kind_check CHECK ((kind = 'room'::text)),
    CONSTRAINT visible_streams_next_seq_check CHECK ((next_seq > 0))
);

ALTER TABLE ONLY app.visible_streams FORCE ROW LEVEL SECURITY;

CREATE TABLE run.bot_leases (
    bot_tenant_id uuid NOT NULL,
    bot_id uuid NOT NULL,
    owner_run_id uuid,
    epoch bigint DEFAULT 0 NOT NULL,
    expires_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    revision bigint DEFAULT 1 NOT NULL,
    CONSTRAINT bot_leases_check CHECK (((expires_at IS NULL) = (owner_run_id IS NULL))),
    CONSTRAINT bot_leases_epoch_check CHECK ((epoch >= 0))
);

ALTER TABLE ONLY run.bot_leases FORCE ROW LEVEL SECURITY;

CREATE TABLE run.dispatch_scopes (
    tenant_id uuid NOT NULL,
    consumer text NOT NULL,
    virtual_finish numeric(28,6) DEFAULT 0 NOT NULL,
    weight integer DEFAULT 1 NOT NULL,
    active_admissions integer DEFAULT 0 NOT NULL,
    policy_version bigint DEFAULT 1 NOT NULL,
    last_served_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    revision bigint DEFAULT 1 NOT NULL,
    admission_limit integer DEFAULT 1 NOT NULL,
    virtual_start numeric(28,6) DEFAULT 0 NOT NULL,
    CONSTRAINT dispatch_scopes_active_admissions_check CHECK ((active_admissions >= 0)),
    CONSTRAINT dispatch_scopes_admission_limit_check CHECK (((admission_limit >= 1) AND (admission_limit <= 256))),
    CONSTRAINT dispatch_scopes_consumer_check CHECK ((consumer = ANY (ARRAY['runtime'::text, 'product'::text]))),
    CONSTRAINT dispatch_scopes_policy_version_check CHECK ((policy_version > 0)),
    CONSTRAINT dispatch_scopes_weight_check CHECK ((weight > 0)),
    CONSTRAINT dispatch_scopes_weight_check1 CHECK ((weight <= 10000))
);

ALTER TABLE ONLY run.dispatch_scopes FORCE ROW LEVEL SECURITY;

CREATE TABLE run.events (
    id uuid DEFAULT uuidv7() NOT NULL,
    tenant_id uuid NOT NULL,
    consumer text NOT NULL,
    source text NOT NULL,
    kind text NOT NULL,
    dedupe_key text NOT NULL,
    payload_hash text NOT NULL,
    payload jsonb NOT NULL,
    root_id uuid,
    bot_tenant_id uuid,
    bot_id uuid,
    priority integer DEFAULT 0 NOT NULL,
    available_at timestamp with time zone DEFAULT now() NOT NULL,
    deadline timestamp with time zone,
    state text DEFAULT 'ready'::text NOT NULL,
    claim_owner uuid,
    claim_generation bigint DEFAULT 0 NOT NULL,
    claim_until timestamp with time zone,
    attempts integer DEFAULT 0 NOT NULL,
    last_error text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    revision bigint DEFAULT 1 NOT NULL,
    CONSTRAINT events_attempts_check CHECK ((attempts >= 0)),
    CONSTRAINT events_check CHECK ((payload_hash = encode(sha256(convert_to((payload)::text, 'UTF8'::name)), 'hex'::text))),
    CONSTRAINT events_check1 CHECK ((bot_tenant_id = tenant_id)),
    CONSTRAINT events_check2 CHECK ((((state = 'claimed'::text) = (claim_owner IS NOT NULL)) AND ((state = 'claimed'::text) = (claim_until IS NOT NULL)))),
    CONSTRAINT events_check3 CHECK (((consumer <> 'runtime'::text) OR ((bot_id IS NOT NULL) AND ((state <> 'done'::text) OR (root_id IS NOT NULL))))),
    CONSTRAINT events_claim_generation_check CHECK ((claim_generation >= 0)),
    CONSTRAINT events_consumer_check CHECK ((consumer = ANY (ARRAY['runtime'::text, 'product'::text]))),
    CONSTRAINT events_dedupe_key_check CHECK (((length(dedupe_key) >= 1) AND (length(dedupe_key) <= 128))),
    CONSTRAINT events_payload_check CHECK (((payload @> '{"schema_version": 1}'::jsonb) AND (octet_length((payload)::text) <= 8388608))),
    CONSTRAINT events_state_check CHECK ((state = ANY (ARRAY['ready'::text, 'claimed'::text, 'parked'::text, 'done'::text, 'dead'::text])))
);

ALTER TABLE ONLY run.events FORCE ROW LEVEL SECURITY;

CREATE TABLE run.history_entries (
    id uuid DEFAULT uuidv7() NOT NULL,
    tenant_id uuid NOT NULL,
    session_id uuid NOT NULL,
    seq bigint NOT NULL,
    entry_key text NOT NULL,
    parent_entry_id uuid,
    entry_kind text NOT NULL,
    request_id uuid,
    call_id text,
    body jsonb NOT NULL,
    body_hash text NOT NULL,
    schema_version integer DEFAULT 1 NOT NULL,
    visibility text DEFAULT 'private'::text NOT NULL,
    redaction_epoch bigint DEFAULT 0 NOT NULL,
    redacted_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    root_id uuid,
    run_id uuid,
    source_event_id uuid,
    source_message_ref uuid,
    CONSTRAINT history_entries_body_check CHECK (((jsonb_typeof(body) = 'object'::text) AND (octet_length((body)::text) <= 16777216))),
    CONSTRAINT history_entries_body_hash_check CHECK ((body_hash ~ '^[a-f0-9]{64}$'::text)),
    CONSTRAINT history_entries_call_id_check CHECK (((length(call_id) >= 1) AND (length(call_id) <= 512))),
    CONSTRAINT history_entries_check CHECK (((body ? 'kind'::text) AND (NOT ((body ->> 'kind'::text) IS DISTINCT FROM entry_kind)))),
    CONSTRAINT history_entries_check1 CHECK (((entry_kind = ANY (ARRAY['tool_call'::text, 'tool_result'::text])) = (call_id IS NOT NULL))),
    CONSTRAINT history_entries_check2 CHECK (((entry_kind = ANY (ARRAY['tool_call'::text, 'tool_result'::text, 'model'::text])) = (request_id IS NOT NULL))),
    CONSTRAINT history_entries_check3 CHECK (((root_id IS NULL) = (run_id IS NULL))),
    CONSTRAINT history_entries_entry_key_check CHECK (((length(entry_key) >= 1) AND (length(entry_key) <= 768))),
    CONSTRAINT history_entries_entry_kind_check CHECK ((entry_kind = ANY (ARRAY['input'::text, 'model'::text, 'tool_call'::text, 'tool_result'::text, 'observation'::text]))),
    CONSTRAINT history_entries_redaction_epoch_check CHECK ((redaction_epoch >= 0)),
    CONSTRAINT history_entries_schema_version_check CHECK ((schema_version = 1)),
    CONSTRAINT history_entries_seq_check CHECK ((seq > 0)),
    CONSTRAINT history_entries_visibility_check CHECK ((visibility = 'private'::text))
);

ALTER TABLE ONLY run.history_entries FORCE ROW LEVEL SECURITY;

CREATE TABLE run.root_scopes (
    id uuid DEFAULT uuidv7() NOT NULL,
    tenant_id uuid NOT NULL,
    origin_event_id uuid,
    authority_snapshot jsonb NOT NULL,
    max_children integer DEFAULT 0 NOT NULL,
    children_created integer DEFAULT 0 NOT NULL,
    token_limit bigint NOT NULL,
    cost_limit_micro bigint DEFAULT 10000000 NOT NULL,
    cost_unit text DEFAULT 'development'::text NOT NULL,
    deadline timestamp with time zone NOT NULL,
    cancel_epoch bigint DEFAULT 0 NOT NULL,
    wake_limit integer DEFAULT 0 NOT NULL,
    wake_count integer DEFAULT 0 NOT NULL,
    state text DEFAULT 'active'::text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    revision bigint DEFAULT 1 NOT NULL,
    CONSTRAINT root_scopes_authority_snapshot_check CHECK (((octet_length((authority_snapshot)::text) <= 2048) AND ((authority_snapshot @> '{"development": true, "schema_version": 1}'::jsonb) OR (authority_snapshot @> '{"purpose": "dm.reply", "development": false, "schema_version": 1}'::jsonb)))),
    CONSTRAINT root_scopes_cancel_epoch_check CHECK ((cancel_epoch >= 0)),
    CONSTRAINT root_scopes_check CHECK (((children_created >= 0) AND (children_created <= max_children))),
    CONSTRAINT root_scopes_check1 CHECK (((wake_count >= 0) AND (wake_count <= wake_limit))),
    CONSTRAINT root_scopes_cost_limit_micro_check CHECK ((cost_limit_micro >= 0)),
    CONSTRAINT root_scopes_cost_unit_check CHECK ((cost_unit = 'development'::text)),
    CONSTRAINT root_scopes_max_children_check CHECK (((max_children >= 0) AND (max_children <= 8))),
    CONSTRAINT root_scopes_state_check CHECK ((state = ANY (ARRAY['active'::text, 'cancelled'::text, 'closed'::text]))),
    CONSTRAINT root_scopes_token_limit_check CHECK ((token_limit > 0)),
    CONSTRAINT root_scopes_wake_limit_check CHECK ((wake_limit >= 0))
);

ALTER TABLE ONLY run.root_scopes FORCE ROW LEVEL SECURITY;

CREATE TABLE run.sessions (
    id uuid DEFAULT uuidv7() NOT NULL,
    tenant_id uuid NOT NULL,
    bot_tenant_id uuid NOT NULL,
    bot_id uuid NOT NULL,
    kind text DEFAULT 'main'::text NOT NULL,
    state text DEFAULT 'active'::text NOT NULL,
    next_seq bigint DEFAULT 1 NOT NULL,
    context_epoch bigint DEFAULT 1 NOT NULL,
    history_epoch bigint DEFAULT 1 NOT NULL,
    config_version bigint NOT NULL,
    context_projection jsonb DEFAULT '{"through_seq": 0, "schema_version": 1}'::jsonb NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    revision bigint DEFAULT 1 NOT NULL,
    writer_owner uuid,
    writer_epoch bigint DEFAULT 0 NOT NULL,
    writer_until timestamp with time zone,
    CONSTRAINT sessions_check CHECK ((bot_tenant_id = tenant_id)),
    CONSTRAINT sessions_check1 CHECK ((context_projection = jsonb_build_object('schema_version', 1, 'through_seq', (next_seq - 1)))),
    CONSTRAINT sessions_check2 CHECK (((writer_until IS NULL) = (writer_owner IS NULL))),
    CONSTRAINT sessions_config_version_check CHECK ((config_version > 0)),
    CONSTRAINT sessions_context_epoch_check CHECK ((context_epoch > 0)),
    CONSTRAINT sessions_history_epoch_check CHECK ((history_epoch > 0)),
    CONSTRAINT sessions_kind_check CHECK ((kind = 'main'::text)),
    CONSTRAINT sessions_next_seq_check CHECK ((next_seq > 0)),
    CONSTRAINT sessions_revision_check CHECK ((revision > 0)),
    CONSTRAINT sessions_state_check CHECK ((state = 'active'::text)),
    CONSTRAINT sessions_writer_epoch_check CHECK ((writer_epoch >= 0))
);

ALTER TABLE ONLY run.sessions FORCE ROW LEVEL SECURITY;

CREATE TABLE run.tasks (
    id uuid DEFAULT uuidv7() NOT NULL,
    tenant_id uuid NOT NULL,
    root_id uuid NOT NULL,
    parent_id uuid,
    owner_bot_tenant_id uuid NOT NULL,
    owner_bot_id uuid NOT NULL,
    session_id uuid NOT NULL,
    kind text NOT NULL,
    goal jsonb NOT NULL,
    constraints jsonb NOT NULL,
    authority_ref jsonb NOT NULL,
    state text NOT NULL,
    wait_spec jsonb,
    wait_generation bigint DEFAULT 0 NOT NULL,
    checkpoint jsonb NOT NULL,
    pause_requested_at timestamp with time zone,
    result_refs jsonb DEFAULT '[]'::jsonb NOT NULL,
    spawn_key text,
    request_hash text NOT NULL,
    cancel_epoch bigint DEFAULT 0 NOT NULL,
    deadline timestamp with time zone NOT NULL,
    revision bigint DEFAULT 1 NOT NULL,
    observation_seq bigint DEFAULT 1 NOT NULL,
    created_at timestamp with time zone DEFAULT clock_timestamp() NOT NULL,
    updated_at timestamp with time zone DEFAULT clock_timestamp() NOT NULL,
    next_check_at timestamp with time zone,
    CONSTRAINT tasks_cancel_epoch_check CHECK ((cancel_epoch >= 0)),
    CONSTRAINT tasks_check CHECK ((owner_bot_tenant_id = tenant_id)),
    CONSTRAINT tasks_check1 CHECK (((state <> ALL (ARRAY['waiting'::text, 'ready'::text])) OR (wait_spec IS NOT NULL))),
    CONSTRAINT tasks_checkpoint_check CHECK (((checkpoint @> '{"schema_version": 1}'::jsonb) AND (octet_length((checkpoint)::text) <= 8192))),
    CONSTRAINT tasks_kind_check CHECK ((kind = ANY (ARRAY['work'::text, 'child'::text, 'delegated'::text]))),
    CONSTRAINT tasks_request_hash_check CHECK ((request_hash ~ '^[a-f0-9]{64}$'::text)),
    CONSTRAINT tasks_state_check CHECK ((state = ANY (ARRAY['ready'::text, 'running'::text, 'waiting'::text, 'succeeded'::text, 'failed'::text, 'cancelled'::text]))),
    CONSTRAINT tasks_wait_generation_check CHECK ((wait_generation >= 0)),
    CONSTRAINT tasks_wait_spec_check CHECK (((wait_spec IS NULL) OR ((wait_spec @> '{"type": "effects"}'::jsonb) AND ((wait_spec ->> 'predicate'::text) = ANY (ARRAY['any'::text, 'all'::text])) AND ((jsonb_array_length((wait_spec -> 'effects'::text)) >= 1) AND (jsonb_array_length((wait_spec -> 'effects'::text)) <= 8)) AND (wait_spec ?& ARRAY['predicate'::text, 'effects'::text, 'consumed'::text, 'deadline'::text, 'check_by'::text]))))
);

ALTER TABLE ONLY run.tasks FORCE ROW LEVEL SECURITY;

ALTER TABLE ONLY app.auth_challenges
    ADD CONSTRAINT auth_challenges_pkey PRIMARY KEY (id);

ALTER TABLE ONLY app.auth_sessions
    ADD CONSTRAINT auth_sessions_pkey PRIMARY KEY (id);

ALTER TABLE ONLY app.auth_sessions
    ADD CONSTRAINT auth_sessions_tenant_id_id_key UNIQUE (tenant_id, id);

ALTER TABLE ONLY app.auth_sessions
    ADD CONSTRAINT auth_sessions_token_hash_key UNIQUE (token_hash);

ALTER TABLE ONLY app.bots
    ADD CONSTRAINT bots_pkey PRIMARY KEY (id);

ALTER TABLE ONLY app.bots
    ADD CONSTRAINT bots_tenant_id_id_key UNIQUE (tenant_id, id);

ALTER TABLE ONLY app.credentials
    ADD CONSTRAINT credentials_pkey PRIMARY KEY (id);

ALTER TABLE ONLY app.credentials
    ADD CONSTRAINT credentials_tenant_id_id_key UNIQUE (tenant_id, id);

ALTER TABLE ONLY app.entitlements
    ADD CONSTRAINT entitlements_pkey PRIMARY KEY (id);

ALTER TABLE ONLY app.entitlements
    ADD CONSTRAINT entitlements_tenant_id_grant_key_key UNIQUE (tenant_id, grant_key);

ALTER TABLE ONLY app.grants
    ADD CONSTRAINT grants_pkey PRIMARY KEY (id);

ALTER TABLE ONLY app.grants
    ADD CONSTRAINT grants_tenant_id_id_key UNIQUE (tenant_id, id);

ALTER TABLE ONLY app.grants
    ADD CONSTRAINT grants_tenant_id_principal_id_resource_id_key UNIQUE (tenant_id, principal_id, resource_id);

ALTER TABLE ONLY app.identities
    ADD CONSTRAINT identities_pkey PRIMARY KEY (id);

ALTER TABLE ONLY app.identities
    ADD CONSTRAINT identities_realm_provider_address_lookup_hash_key UNIQUE (realm, provider, address_lookup_hash);

ALTER TABLE ONLY app.identities
    ADD CONSTRAINT identities_realm_provider_issuer_subject_key UNIQUE (realm, provider, issuer, subject);

ALTER TABLE ONLY app.identities
    ADD CONSTRAINT identities_user_id_id_key UNIQUE (user_id, id);

ALTER TABLE ONLY app.ledger_accounts
    ADD CONSTRAINT ledger_accounts_owner_kind_owner_id_unit_kind_key UNIQUE (owner_kind, owner_id, unit, kind);

ALTER TABLE ONLY app.ledger_accounts
    ADD CONSTRAINT ledger_accounts_pkey PRIMARY KEY (id);

ALTER TABLE ONLY app.ledger_accounts
    ADD CONSTRAINT ledger_accounts_tenant_id_id_key UNIQUE (tenant_id, id);

ALTER TABLE ONLY app.ledger_accounts
    ADD CONSTRAINT ledger_accounts_tenant_id_id_unit_key UNIQUE (tenant_id, id, unit);

ALTER TABLE ONLY app.ledger_entries
    ADD CONSTRAINT ledger_entries_pkey PRIMARY KEY (transaction_id, line_no);

ALTER TABLE ONLY app.ledger_transactions
    ADD CONSTRAINT ledger_transactions_business_key_key UNIQUE (business_key);

ALTER TABLE ONLY app.ledger_transactions
    ADD CONSTRAINT ledger_transactions_pkey PRIMARY KEY (id);

ALTER TABLE ONLY app.ledger_transactions
    ADD CONSTRAINT ledger_transactions_tenant_id_id_key UNIQUE (tenant_id, id);

ALTER TABLE ONLY app.messages
    ADD CONSTRAINT messages_effect_id_key UNIQUE (effect_id);

ALTER TABLE ONLY app.messages
    ADD CONSTRAINT messages_pkey PRIMARY KEY (id);

ALTER TABLE ONLY app.messages
    ADD CONSTRAINT messages_room_id_seq_key UNIQUE (room_id, seq);

ALTER TABLE ONLY app.messages
    ADD CONSTRAINT messages_tenant_id_id_key UNIQUE (tenant_id, id);

ALTER TABLE ONLY app.messages
    ADD CONSTRAINT messages_tenant_id_room_id_id_key UNIQUE (tenant_id, room_id, id);

ALTER TABLE ONLY app.messages
    ADD CONSTRAINT messages_tenant_id_sender_kind_sender_id_client_key_key UNIQUE (tenant_id, sender_kind, sender_id, client_key);

ALTER TABLE ONLY app.publications
    ADD CONSTRAINT publications_effect_id_key UNIQUE (effect_id);

ALTER TABLE ONLY app.publications
    ADD CONSTRAINT publications_model_id_key UNIQUE (model_id);

ALTER TABLE ONLY app.publications
    ADD CONSTRAINT publications_pkey PRIMARY KEY (message_id);

ALTER TABLE ONLY app.quota_periods
    ADD CONSTRAINT quota_periods_pkey PRIMARY KEY (id);

ALTER TABLE ONLY app.quota_periods
    ADD CONSTRAINT quota_periods_tenant_id_beneficiary_kind_beneficiary_id_quo_key UNIQUE (tenant_id, beneficiary_kind, beneficiary_id, quota_key, unit, period_start, period_end);

ALTER TABLE ONLY app.quota_periods
    ADD CONSTRAINT quota_periods_tenant_id_id_key UNIQUE (tenant_id, id);

ALTER TABLE ONLY app.request_receipts
    ADD CONSTRAINT request_receipts_actor_realm_actor_kind_actor_id_operation__key UNIQUE (actor_realm, actor_kind, actor_id, operation, idempotency_key);

ALTER TABLE ONLY app.request_receipts
    ADD CONSTRAINT request_receipts_pkey PRIMARY KEY (id);

ALTER TABLE ONLY app.request_receipts
    ADD CONSTRAINT request_receipts_tenant_id_id_key UNIQUE (tenant_id, id);

ALTER TABLE ONLY app.reservations
    ADD CONSTRAINT reservations_pkey PRIMARY KEY (id);

ALTER TABLE ONLY app.reservations
    ADD CONSTRAINT reservations_tenant_id_effect_id_unit_key UNIQUE (tenant_id, effect_id, unit);

ALTER TABLE ONLY app.reservations
    ADD CONSTRAINT reservations_tenant_id_request_key_unit_key UNIQUE (tenant_id, request_key, unit);

ALTER TABLE ONLY app.room_members
    ADD CONSTRAINT room_members_pkey PRIMARY KEY (id);

ALTER TABLE ONLY app.room_members
    ADD CONSTRAINT room_members_room_id_bot_id_key UNIQUE (room_id, bot_id);

ALTER TABLE ONLY app.room_members
    ADD CONSTRAINT room_members_room_id_role_key UNIQUE (room_id, role);

ALTER TABLE ONLY app.room_members
    ADD CONSTRAINT room_members_room_id_user_id_key UNIQUE (room_id, user_id);

ALTER TABLE ONLY app.room_members
    ADD CONSTRAINT room_members_tenant_id_id_key UNIQUE (tenant_id, id);

ALTER TABLE ONLY app.rooms
    ADD CONSTRAINT rooms_pkey PRIMARY KEY (id);

ALTER TABLE ONLY app.rooms
    ADD CONSTRAINT rooms_tenant_id_creation_key_key UNIQUE (tenant_id, creation_key);

ALTER TABLE ONLY app.rooms
    ADD CONSTRAINT rooms_tenant_id_dm_bot_id_id_key UNIQUE (tenant_id, dm_bot_id, id);

ALTER TABLE ONLY app.rooms
    ADD CONSTRAINT rooms_tenant_id_id_key UNIQUE (tenant_id, id);

ALTER TABLE ONLY app.sdk_dispatches
    ADD CONSTRAINT sdk_dispatches_pkey PRIMARY KEY (effect_id);

ALTER TABLE ONLY app.tenant_members
    ADD CONSTRAINT tenant_members_pkey PRIMARY KEY (tenant_id, user_id);

ALTER TABLE ONLY app.tenants
    ADD CONSTRAINT tenants_pkey PRIMARY KEY (id);

ALTER TABLE ONLY app.usage
    ADD CONSTRAINT usage_pkey PRIMARY KEY (id);

ALTER TABLE ONLY app.usage_revisions
    ADD CONSTRAINT usage_revisions_pkey PRIMARY KEY (usage_id, revision);

ALTER TABLE ONLY app.usage_revisions
    ADD CONSTRAINT usage_revisions_usage_id_source_receipt_ref_key UNIQUE (usage_id, source_receipt_ref);

ALTER TABLE ONLY app.usage
    ADD CONSTRAINT usage_tenant_id_effect_id_key UNIQUE (tenant_id, effect_id);

ALTER TABLE ONLY app.usage
    ADD CONSTRAINT usage_tenant_id_id_key UNIQUE (tenant_id, id);

ALTER TABLE ONLY app.usage
    ADD CONSTRAINT usage_tenant_id_supplier_supplier_account_usage_key_purpose_key UNIQUE (tenant_id, supplier, supplier_account, usage_key, purpose);

ALTER TABLE ONLY app.users
    ADD CONSTRAINT users_pkey PRIMARY KEY (id);

ALTER TABLE ONLY app.visible_events
    ADD CONSTRAINT visible_events_pkey PRIMARY KEY (tenant_id, stream_kind, stream_id, seq);

ALTER TABLE ONLY app.visible_events
    ADD CONSTRAINT visible_events_tenant_id_stream_kind_stream_id_event_key_re_key UNIQUE (tenant_id, stream_kind, stream_id, event_key, resource_revision);

ALTER TABLE ONLY app.visible_streams
    ADD CONSTRAINT visible_streams_pkey PRIMARY KEY (tenant_id, kind, resource_id);

ALTER TABLE ONLY run.bot_leases
    ADD CONSTRAINT bot_leases_pkey PRIMARY KEY (bot_id);

ALTER TABLE ONLY run.dispatch_scopes
    ADD CONSTRAINT dispatch_scopes_pkey PRIMARY KEY (tenant_id, consumer);

ALTER TABLE ONLY run.effects
    ADD CONSTRAINT effects_pkey PRIMARY KEY (id);

ALTER TABLE ONLY run.effects
    ADD CONSTRAINT effects_tenant_id_id_key UNIQUE (tenant_id, id);

ALTER TABLE ONLY run.effects
    ADD CONSTRAINT effects_tenant_id_operation_key_key UNIQUE (tenant_id, operation_key);

ALTER TABLE ONLY run.effects
    ADD CONSTRAINT effects_tenant_id_root_id_id_key UNIQUE (tenant_id, root_id, id);

ALTER TABLE ONLY run.events
    ADD CONSTRAINT events_pkey PRIMARY KEY (id);

ALTER TABLE ONLY run.events
    ADD CONSTRAINT events_tenant_id_id_key UNIQUE (tenant_id, id);

ALTER TABLE ONLY run.events
    ADD CONSTRAINT events_tenant_id_root_id_id_key UNIQUE (tenant_id, root_id, id);

ALTER TABLE ONLY run.events
    ADD CONSTRAINT events_tenant_id_source_dedupe_key_key UNIQUE (tenant_id, source, dedupe_key);

ALTER TABLE ONLY run.history_entries
    ADD CONSTRAINT history_entries_id_key UNIQUE (id);

ALTER TABLE ONLY run.history_entries
    ADD CONSTRAINT history_entries_pkey PRIMARY KEY (session_id, seq);

ALTER TABLE ONLY run.history_entries
    ADD CONSTRAINT history_entries_session_id_entry_key_key UNIQUE (session_id, entry_key);

ALTER TABLE ONLY run.history_entries
    ADD CONSTRAINT history_entries_session_id_id_key UNIQUE (session_id, id);

ALTER TABLE ONLY run.history_entries
    ADD CONSTRAINT history_entries_session_id_source_event_id_key UNIQUE (session_id, source_event_id);

ALTER TABLE ONLY run.history_entries
    ADD CONSTRAINT history_entries_session_id_source_message_ref_key UNIQUE (session_id, source_message_ref);

ALTER TABLE ONLY run.root_scopes
    ADD CONSTRAINT root_scopes_pkey PRIMARY KEY (id);

ALTER TABLE ONLY run.root_scopes
    ADD CONSTRAINT root_scopes_tenant_id_id_key UNIQUE (tenant_id, id);

ALTER TABLE ONLY run.root_scopes
    ADD CONSTRAINT root_scopes_tenant_id_origin_event_id_key UNIQUE (tenant_id, origin_event_id);

ALTER TABLE ONLY run.runs
    ADD CONSTRAINT runs_pkey PRIMARY KEY (id);

ALTER TABLE ONLY run.runs
    ADD CONSTRAINT runs_tenant_id_id_key UNIQUE (tenant_id, id);

ALTER TABLE ONLY run.runs
    ADD CONSTRAINT runs_tenant_id_root_id_claim_generation_key UNIQUE (tenant_id, root_id, claim_generation);

ALTER TABLE ONLY run.runs
    ADD CONSTRAINT runs_tenant_id_root_id_id_key UNIQUE (tenant_id, root_id, id);

ALTER TABLE ONLY run.runs
    ADD CONSTRAINT runs_tenant_id_session_id_id_key UNIQUE (tenant_id, session_id, id);

ALTER TABLE ONLY run.sessions
    ADD CONSTRAINT sessions_pkey PRIMARY KEY (id);

ALTER TABLE ONLY run.sessions
    ADD CONSTRAINT sessions_tenant_id_bot_id_id_key UNIQUE (tenant_id, bot_id, id);

ALTER TABLE ONLY run.sessions
    ADD CONSTRAINT sessions_tenant_id_id_key UNIQUE (tenant_id, id);

ALTER TABLE ONLY run.tasks
    ADD CONSTRAINT tasks_pkey PRIMARY KEY (id);

ALTER TABLE ONLY run.tasks
    ADD CONSTRAINT tasks_tenant_id_root_id_id_key UNIQUE (tenant_id, root_id, id);

ALTER TABLE ONLY run.tasks
    ADD CONSTRAINT tasks_tenant_id_root_id_session_id_id_key UNIQUE (tenant_id, root_id, session_id, id);

CREATE INDEX account_journal ON app.ledger_entries USING btree (account_id);

CREATE INDEX bots_membership ON app.bots USING btree (tenant_id, owner_user_id);

CREATE INDEX bots_owner_state ON app.bots USING btree (owner_user_id, state);

CREATE INDEX challenge_expiry ON app.auth_challenges USING btree (expires_at);

CREATE INDEX entitlement_lookup ON app.entitlements USING btree (tenant_id, beneficiary_id, state, effective_until);

CREATE INDEX login_rate ON app.auth_challenges USING btree (target_lookup_hash, purpose, created_at);

CREATE UNIQUE INDEX one_default_dm ON app.rooms USING btree (dm_bot_id) WHERE (kind = 'dm'::text);

CREATE INDEX payer_holds ON app.reservations USING btree (tenant_id, payer_account_id, state);

CREATE INDEX root_holds ON app.reservations USING btree (tenant_id, root_id, state);

CREATE INDEX session_expiry ON app.auth_sessions USING btree (expires_at);

CREATE INDEX session_family ON app.auth_sessions USING btree (refresh_family);

CREATE INDEX tenant_members_user_state ON app.tenant_members USING btree (user_id, state);

CREATE INDEX tenants_owner ON app.tenants USING btree (owner_user_id);

CREATE INDEX user_sessions ON app.auth_sessions USING btree (user_id, revoked_at);

CREATE UNIQUE INDEX active_writer ON run.runs USING btree (session_id) WHERE (state = 'active'::text);

CREATE INDEX effect_expiry ON run.effects USING btree (session_id, dispatch_until) WHERE (state = 'dispatching'::text);

CREATE INDEX effect_reconcile_due ON run.effects USING btree (executor, next_check_at) WHERE (state = ANY (ARRAY['unknown'::text, 'pending'::text]));

CREATE UNIQUE INDEX effect_request ON run.effects USING btree (session_id, root_id, request_id, call_id) NULLS NOT DISTINCT WHERE (executor = 'runtime'::text);

CREATE INDEX event_due ON run.events USING btree (consumer, tenant_id, priority, available_at, id) WHERE (state = 'ready'::text);

CREATE INDEX event_expiry ON run.events USING btree (consumer, claim_until) WHERE (state = 'claimed'::text);

CREATE INDEX event_parked ON run.events USING btree (tenant_id, root_id) WHERE (state = 'parked'::text);

CREATE INDEX history_by_root ON run.history_entries USING btree (tenant_id, root_id, seq);

CREATE UNIQUE INDEX history_one_protocol_tool_result ON run.history_entries USING btree (session_id, request_id, call_id) WHERE (entry_kind = 'tool_result'::text);

CREATE UNIQUE INDEX history_one_tool_call ON run.history_entries USING btree (session_id, request_id, call_id) WHERE (entry_kind = 'tool_call'::text);

CREATE INDEX history_parent ON run.history_entries USING btree (session_id, parent_entry_id);

CREATE INDEX product_expiry ON run.effects USING btree (dispatch_until) WHERE ((kind = 'product'::text) AND (state = 'dispatching'::text));

CREATE UNIQUE INDEX product_handoff ON run.effects USING btree (tenant_id, source_event_id) WHERE (kind = 'product'::text);

CREATE INDEX publication_due ON run.events USING btree (available_at) WHERE ((source = 'publication'::text) AND (state = 'ready'::text));

CREATE UNIQUE INDEX sessions_one_main ON run.sessions USING btree (bot_id) WHERE (kind = 'main'::text);

CREATE INDEX task_due ON run.tasks USING btree (next_check_at, id) WHERE (next_check_at IS NOT NULL);

CREATE INDEX task_parent ON run.tasks USING btree (tenant_id, root_id, parent_id);

CREATE INDEX task_runs ON run.runs USING btree (tenant_id, root_id, task_id) WHERE (task_id IS NOT NULL);

CREATE UNIQUE INDEX task_spawn ON run.tasks USING btree (tenant_id, root_id, spawn_key) WHERE (spawn_key IS NOT NULL);

CREATE TRIGGER audience_change AFTER INSERT OR DELETE OR UPDATE OF state, user_id, bot_id, joined_seq, settings ON app.room_members FOR EACH ROW EXECUTE FUNCTION app.member_revision();

CREATE TRIGGER immutable BEFORE UPDATE ON app.entitlements FOR EACH ROW WHEN ((((to_jsonb(old.*) - 'state'::text) - 'revoked_at'::text) IS DISTINCT FROM ((to_jsonb(new.*) - 'state'::text) - 'revoked_at'::text))) EXECUTE FUNCTION app.immutable_fact();

CREATE TRIGGER immutable BEFORE DELETE OR UPDATE ON app.ledger_entries FOR EACH ROW EXECUTE FUNCTION app.immutable_fact();

CREATE TRIGGER immutable BEFORE DELETE OR UPDATE ON app.ledger_transactions FOR EACH ROW EXECUTE FUNCTION app.immutable_fact();

CREATE TRIGGER immutable BEFORE DELETE OR UPDATE ON app.request_receipts FOR EACH ROW EXECUTE FUNCTION app.immutable_fact();

CREATE TRIGGER immutable BEFORE UPDATE ON app.reservations FOR EACH ROW WHEN ((((to_jsonb(old.*) - 'state'::text) - 'consumed_amount'::text) IS DISTINCT FROM ((to_jsonb(new.*) - 'state'::text) - 'consumed_amount'::text))) EXECUTE FUNCTION app.immutable_fact();

CREATE TRIGGER immutable BEFORE DELETE OR UPDATE ON app.usage_revisions FOR EACH ROW EXECUTE FUNCTION app.immutable_fact();

CREATE TRIGGER room_stream AFTER INSERT ON app.rooms FOR EACH ROW EXECUTE FUNCTION app.room_stream();

CREATE TRIGGER preserve_main BEFORE DELETE OR UPDATE OF id, tenant_id, bot_tenant_id, bot_id, kind ON run.sessions FOR EACH ROW EXECUTE FUNCTION run.preserve_main();

ALTER TABLE ONLY app.auth_challenges
    ADD CONSTRAINT auth_challenges_user_id_fkey FOREIGN KEY (user_id) REFERENCES app.users(id);

ALTER TABLE ONLY app.auth_sessions
    ADD CONSTRAINT auth_sessions_tenant_id_user_id_fkey FOREIGN KEY (tenant_id, user_id) REFERENCES app.tenant_members(tenant_id, user_id);

ALTER TABLE ONLY app.auth_sessions
    ADD CONSTRAINT auth_sessions_user_id_identity_id_fkey FOREIGN KEY (user_id, identity_id) REFERENCES app.identities(user_id, id);

ALTER TABLE ONLY app.bots
    ADD CONSTRAINT bots_tenant_id_id_default_dm_id_fkey FOREIGN KEY (tenant_id, id, default_dm_id) REFERENCES app.rooms(tenant_id, dm_bot_id, id);

ALTER TABLE ONLY app.bots
    ADD CONSTRAINT bots_tenant_id_id_main_session_id_fkey FOREIGN KEY (tenant_id, id, main_session_id) REFERENCES run.sessions(tenant_id, bot_id, id);

ALTER TABLE ONLY app.bots
    ADD CONSTRAINT bots_tenant_id_owner_user_id_fkey FOREIGN KEY (tenant_id, owner_user_id) REFERENCES app.tenant_members(tenant_id, user_id);

ALTER TABLE ONLY app.credentials
    ADD CONSTRAINT credentials_tenant_id_owner_user_id_fkey FOREIGN KEY (tenant_id, owner_user_id) REFERENCES app.tenant_members(tenant_id, user_id);

ALTER TABLE ONLY app.entitlements
    ADD CONSTRAINT entitlements_tenant_id_beneficiary_id_fkey FOREIGN KEY (tenant_id, beneficiary_id) REFERENCES app.tenant_members(tenant_id, user_id);

ALTER TABLE ONLY app.entitlements
    ADD CONSTRAINT entitlements_tenant_id_fkey FOREIGN KEY (tenant_id) REFERENCES app.tenants(id);

ALTER TABLE ONLY app.grants
    ADD CONSTRAINT grants_tenant_id_principal_id_fkey FOREIGN KEY (tenant_id, principal_id) REFERENCES app.tenant_members(tenant_id, user_id);

ALTER TABLE ONLY app.identities
    ADD CONSTRAINT identities_user_id_fkey FOREIGN KEY (user_id) REFERENCES app.users(id);

ALTER TABLE ONLY app.ledger_accounts
    ADD CONSTRAINT ledger_accounts_tenant_id_fkey FOREIGN KEY (tenant_id) REFERENCES app.tenants(id);

ALTER TABLE ONLY app.ledger_entries
    ADD CONSTRAINT ledger_entries_tenant_id_account_id_unit_fkey FOREIGN KEY (tenant_id, account_id, unit) REFERENCES app.ledger_accounts(tenant_id, id, unit);

ALTER TABLE ONLY app.ledger_entries
    ADD CONSTRAINT ledger_entries_tenant_id_transaction_id_fkey FOREIGN KEY (tenant_id, transaction_id) REFERENCES app.ledger_transactions(tenant_id, id);

ALTER TABLE ONLY app.ledger_transactions
    ADD CONSTRAINT ledger_transactions_tenant_id_fkey FOREIGN KEY (tenant_id) REFERENCES app.tenants(id);

ALTER TABLE ONLY app.ledger_transactions
    ADD CONSTRAINT ledger_transactions_tenant_id_related_transaction_id_fkey FOREIGN KEY (tenant_id, related_transaction_id) REFERENCES app.ledger_transactions(tenant_id, id);

ALTER TABLE ONLY app.ledger_transactions
    ADD CONSTRAINT ledger_transactions_tenant_id_usage_id_fkey FOREIGN KEY (tenant_id, usage_id) REFERENCES app.usage(tenant_id, id);

ALTER TABLE ONLY app.messages
    ADD CONSTRAINT messages_tenant_id_effect_id_fkey FOREIGN KEY (tenant_id, effect_id) REFERENCES run.effects(tenant_id, id);

ALTER TABLE ONLY app.messages
    ADD CONSTRAINT messages_tenant_id_originating_run_id_fkey FOREIGN KEY (tenant_id, originating_run_id) REFERENCES run.runs(tenant_id, id);

ALTER TABLE ONLY app.messages
    ADD CONSTRAINT messages_tenant_id_room_id_fkey FOREIGN KEY (tenant_id, room_id) REFERENCES app.rooms(tenant_id, id);

ALTER TABLE ONLY app.messages
    ADD CONSTRAINT messages_tenant_id_room_id_reply_to_id_fkey FOREIGN KEY (tenant_id, room_id, reply_to_id) REFERENCES app.messages(tenant_id, room_id, id);

ALTER TABLE ONLY app.publications
    ADD CONSTRAINT publications_tenant_id_effect_id_fkey FOREIGN KEY (tenant_id, effect_id) REFERENCES run.effects(tenant_id, id);

ALTER TABLE ONLY app.publications
    ADD CONSTRAINT publications_tenant_id_model_id_fkey FOREIGN KEY (tenant_id, model_id) REFERENCES run.effects(tenant_id, id);

ALTER TABLE ONLY app.publications
    ADD CONSTRAINT publications_tenant_id_room_id_fkey FOREIGN KEY (tenant_id, room_id) REFERENCES app.rooms(tenant_id, id);

ALTER TABLE ONLY app.quota_periods
    ADD CONSTRAINT quota_periods_tenant_id_beneficiary_id_fkey FOREIGN KEY (tenant_id, beneficiary_id) REFERENCES app.tenant_members(tenant_id, user_id);

ALTER TABLE ONLY app.quota_periods
    ADD CONSTRAINT quota_periods_tenant_id_fkey FOREIGN KEY (tenant_id) REFERENCES app.tenants(id);

ALTER TABLE ONLY app.request_receipts
    ADD CONSTRAINT request_receipts_tenant_id_actor_id_fkey FOREIGN KEY (tenant_id, actor_id) REFERENCES app.tenant_members(tenant_id, user_id);

ALTER TABLE ONLY app.request_receipts
    ADD CONSTRAINT request_receipts_tenant_id_message_id_fkey FOREIGN KEY (tenant_id, message_id) REFERENCES app.messages(tenant_id, id);

ALTER TABLE ONLY app.request_receipts
    ADD CONSTRAINT request_receipts_tenant_id_result_ref_fkey FOREIGN KEY (tenant_id, result_ref) REFERENCES app.bots(tenant_id, id);

ALTER TABLE ONLY app.reservations
    ADD CONSTRAINT reservations_tenant_id_payer_account_id_unit_fkey FOREIGN KEY (tenant_id, payer_account_id, unit) REFERENCES app.ledger_accounts(tenant_id, id, unit);

ALTER TABLE ONLY app.reservations
    ADD CONSTRAINT reservations_tenant_id_quota_period_id_fkey FOREIGN KEY (tenant_id, quota_period_id) REFERENCES app.quota_periods(tenant_id, id);

ALTER TABLE ONLY app.reservations
    ADD CONSTRAINT reservations_tenant_id_root_id_effect_id_fkey FOREIGN KEY (tenant_id, root_id, effect_id) REFERENCES run.effects(tenant_id, root_id, id);

ALTER TABLE ONLY app.room_members
    ADD CONSTRAINT room_members_principal_tenant_id_bot_id_fkey FOREIGN KEY (principal_tenant_id, bot_id) REFERENCES app.bots(tenant_id, id);

ALTER TABLE ONLY app.room_members
    ADD CONSTRAINT room_members_principal_tenant_id_user_id_fkey FOREIGN KEY (principal_tenant_id, user_id) REFERENCES app.tenant_members(tenant_id, user_id);

ALTER TABLE ONLY app.room_members
    ADD CONSTRAINT room_members_tenant_id_room_id_fkey FOREIGN KEY (tenant_id, room_id) REFERENCES app.rooms(tenant_id, id);

ALTER TABLE ONLY app.rooms
    ADD CONSTRAINT rooms_tenant_id_dm_bot_id_fkey FOREIGN KEY (tenant_id, dm_bot_id) REFERENCES app.bots(tenant_id, id);

ALTER TABLE ONLY app.rooms
    ADD CONSTRAINT rooms_tenant_id_owner_user_id_fkey FOREIGN KEY (tenant_id, owner_user_id) REFERENCES app.tenant_members(tenant_id, user_id);

ALTER TABLE ONLY app.sdk_dispatches
    ADD CONSTRAINT sdk_dispatches_tenant_id_effect_id_fkey FOREIGN KEY (tenant_id, effect_id) REFERENCES run.effects(tenant_id, id);

ALTER TABLE ONLY app.tenant_members
    ADD CONSTRAINT tenant_members_tenant_id_fkey FOREIGN KEY (tenant_id) REFERENCES app.tenants(id);

ALTER TABLE ONLY app.tenant_members
    ADD CONSTRAINT tenant_members_user_id_fkey FOREIGN KEY (user_id) REFERENCES app.users(id);

ALTER TABLE ONLY app.tenants
    ADD CONSTRAINT tenants_owner_user_id_fkey FOREIGN KEY (owner_user_id) REFERENCES app.users(id);

ALTER TABLE ONLY app.usage
    ADD CONSTRAINT usage_id_current_revision_fkey FOREIGN KEY (id, current_revision) REFERENCES app.usage_revisions(usage_id, revision) DEFERRABLE INITIALLY DEFERRED;

ALTER TABLE ONLY app.usage_revisions
    ADD CONSTRAINT usage_revisions_tenant_id_usage_id_fkey FOREIGN KEY (tenant_id, usage_id) REFERENCES app.usage(tenant_id, id);

ALTER TABLE ONLY app.usage_revisions
    ADD CONSTRAINT usage_revisions_usage_id_supersedes_fkey FOREIGN KEY (usage_id, supersedes) REFERENCES app.usage_revisions(usage_id, revision);

ALTER TABLE ONLY app.usage
    ADD CONSTRAINT usage_tenant_id_payer_account_id_fkey FOREIGN KEY (tenant_id, payer_account_id) REFERENCES app.ledger_accounts(tenant_id, id);

ALTER TABLE ONLY app.usage
    ADD CONSTRAINT usage_tenant_id_root_id_effect_id_fkey FOREIGN KEY (tenant_id, root_id, effect_id) REFERENCES run.effects(tenant_id, root_id, id);

ALTER TABLE ONLY app.visible_events
    ADD CONSTRAINT visible_events_tenant_id_stream_id_event_key_fkey FOREIGN KEY (tenant_id, stream_id, event_key) REFERENCES app.messages(tenant_id, room_id, id);

ALTER TABLE ONLY app.visible_events
    ADD CONSTRAINT visible_events_tenant_id_stream_kind_stream_id_fkey FOREIGN KEY (tenant_id, stream_kind, stream_id) REFERENCES app.visible_streams(tenant_id, kind, resource_id);

ALTER TABLE ONLY app.visible_streams
    ADD CONSTRAINT visible_streams_tenant_id_resource_id_fkey FOREIGN KEY (tenant_id, resource_id) REFERENCES app.rooms(tenant_id, id);

ALTER TABLE ONLY run.bot_leases
    ADD CONSTRAINT bot_leases_bot_tenant_id_bot_id_fkey FOREIGN KEY (bot_tenant_id, bot_id) REFERENCES app.bots(tenant_id, id);

ALTER TABLE ONLY run.bot_leases
    ADD CONSTRAINT bot_leases_bot_tenant_id_owner_run_id_fkey FOREIGN KEY (bot_tenant_id, owner_run_id) REFERENCES run.runs(tenant_id, id) DEFERRABLE INITIALLY DEFERRED;

ALTER TABLE ONLY run.dispatch_scopes
    ADD CONSTRAINT dispatch_scopes_tenant_id_fkey FOREIGN KEY (tenant_id) REFERENCES app.tenants(id);

ALTER TABLE ONLY run.effects
    ADD CONSTRAINT effects_tenant_id_fkey FOREIGN KEY (tenant_id) REFERENCES app.tenants(id);

ALTER TABLE ONLY run.effects
    ADD CONSTRAINT effects_tenant_id_originating_run_id_fkey FOREIGN KEY (tenant_id, originating_run_id) REFERENCES run.runs(tenant_id, id);

ALTER TABLE ONLY run.effects
    ADD CONSTRAINT effects_tenant_id_root_id_fkey FOREIGN KEY (tenant_id, root_id) REFERENCES run.root_scopes(tenant_id, id);

ALTER TABLE ONLY run.effects
    ADD CONSTRAINT effects_tenant_id_root_id_originating_run_id_fkey FOREIGN KEY (tenant_id, root_id, originating_run_id) REFERENCES run.runs(tenant_id, root_id, id);

ALTER TABLE ONLY run.effects
    ADD CONSTRAINT effects_tenant_id_root_id_source_event_id_fkey FOREIGN KEY (tenant_id, root_id, source_event_id) REFERENCES run.events(tenant_id, root_id, id);

ALTER TABLE ONLY run.effects
    ADD CONSTRAINT effects_tenant_id_session_id_fkey FOREIGN KEY (tenant_id, session_id) REFERENCES run.sessions(tenant_id, id);

ALTER TABLE ONLY run.effects
    ADD CONSTRAINT effects_tenant_id_session_id_originating_run_id_fkey FOREIGN KEY (tenant_id, session_id, originating_run_id) REFERENCES run.runs(tenant_id, session_id, id);

ALTER TABLE ONLY run.effects
    ADD CONSTRAINT effects_tenant_id_source_event_id_fkey FOREIGN KEY (tenant_id, source_event_id) REFERENCES run.events(tenant_id, id);

ALTER TABLE ONLY run.events
    ADD CONSTRAINT events_bot_tenant_id_bot_id_fkey FOREIGN KEY (bot_tenant_id, bot_id) REFERENCES app.bots(tenant_id, id) MATCH FULL;

ALTER TABLE ONLY run.events
    ADD CONSTRAINT events_tenant_id_fkey FOREIGN KEY (tenant_id) REFERENCES app.tenants(id);

ALTER TABLE ONLY run.events
    ADD CONSTRAINT events_tenant_id_root_id_fkey FOREIGN KEY (tenant_id, root_id) REFERENCES run.root_scopes(tenant_id, id);

ALTER TABLE ONLY run.history_entries
    ADD CONSTRAINT history_entries_session_id_parent_entry_id_fkey FOREIGN KEY (session_id, parent_entry_id) REFERENCES run.history_entries(session_id, id);

ALTER TABLE ONLY run.history_entries
    ADD CONSTRAINT history_entries_tenant_id_root_id_run_id_fkey FOREIGN KEY (tenant_id, root_id, run_id) REFERENCES run.runs(tenant_id, root_id, id);

ALTER TABLE ONLY run.history_entries
    ADD CONSTRAINT history_entries_tenant_id_root_id_source_event_id_fkey FOREIGN KEY (tenant_id, root_id, source_event_id) REFERENCES run.events(tenant_id, root_id, id) DEFERRABLE INITIALLY DEFERRED;

ALTER TABLE ONLY run.history_entries
    ADD CONSTRAINT history_entries_tenant_id_session_id_fkey FOREIGN KEY (tenant_id, session_id) REFERENCES run.sessions(tenant_id, id);

ALTER TABLE ONLY run.history_entries
    ADD CONSTRAINT history_entries_tenant_id_session_id_run_id_fkey FOREIGN KEY (tenant_id, session_id, run_id) REFERENCES run.runs(tenant_id, session_id, id);

ALTER TABLE ONLY run.history_entries
    ADD CONSTRAINT history_entries_tenant_id_source_message_ref_fkey FOREIGN KEY (tenant_id, source_message_ref) REFERENCES app.messages(tenant_id, id);

ALTER TABLE ONLY run.root_scopes
    ADD CONSTRAINT root_scopes_tenant_id_fkey FOREIGN KEY (tenant_id) REFERENCES app.tenants(id);

ALTER TABLE ONLY run.root_scopes
    ADD CONSTRAINT root_scopes_tenant_id_id_origin_event_id_fkey FOREIGN KEY (tenant_id, id, origin_event_id) REFERENCES run.events(tenant_id, root_id, id) DEFERRABLE INITIALLY DEFERRED;

ALTER TABLE ONLY run.runs
    ADD CONSTRAINT runs_session_id_active_request_id_fkey FOREIGN KEY (session_id, active_request_id) REFERENCES run.history_entries(session_id, id);

ALTER TABLE ONLY run.runs
    ADD CONSTRAINT runs_tenant_id_root_id_fkey FOREIGN KEY (tenant_id, root_id) REFERENCES run.root_scopes(tenant_id, id);

ALTER TABLE ONLY run.runs
    ADD CONSTRAINT runs_tenant_id_root_id_session_id_task_id_fkey FOREIGN KEY (tenant_id, root_id, session_id, task_id) REFERENCES run.tasks(tenant_id, root_id, session_id, id);

ALTER TABLE ONLY run.runs
    ADD CONSTRAINT runs_tenant_id_session_id_fkey FOREIGN KEY (tenant_id, session_id) REFERENCES run.sessions(tenant_id, id);

ALTER TABLE ONLY run.sessions
    ADD CONSTRAINT sessions_bot_tenant_id_bot_id_fkey FOREIGN KEY (bot_tenant_id, bot_id) REFERENCES app.bots(tenant_id, id);

ALTER TABLE ONLY run.sessions
    ADD CONSTRAINT sessions_tenant_id_id_writer_owner_fkey FOREIGN KEY (tenant_id, id, writer_owner) REFERENCES run.runs(tenant_id, session_id, id) DEFERRABLE INITIALLY DEFERRED;

ALTER TABLE ONLY run.tasks
    ADD CONSTRAINT tasks_owner_bot_tenant_id_owner_bot_id_fkey FOREIGN KEY (owner_bot_tenant_id, owner_bot_id) REFERENCES app.bots(tenant_id, id);

ALTER TABLE ONLY run.tasks
    ADD CONSTRAINT tasks_tenant_id_root_id_fkey FOREIGN KEY (tenant_id, root_id) REFERENCES run.root_scopes(tenant_id, id);

ALTER TABLE ONLY run.tasks
    ADD CONSTRAINT tasks_tenant_id_root_id_parent_id_fkey FOREIGN KEY (tenant_id, root_id, parent_id) REFERENCES run.tasks(tenant_id, root_id, id);

ALTER TABLE ONLY run.tasks
    ADD CONSTRAINT tasks_tenant_id_session_id_fkey FOREIGN KEY (tenant_id, session_id) REFERENCES run.sessions(tenant_id, id);

ALTER TABLE app.auth_challenges ENABLE ROW LEVEL SECURITY;

ALTER TABLE app.auth_sessions ENABLE ROW LEVEL SECURITY;

CREATE POLICY bootstrap ON app.auth_challenges TO hisuda_owner USING (true);

CREATE POLICY bootstrap ON app.auth_sessions TO hisuda_owner USING (true);

CREATE POLICY bootstrap ON app.bots TO hisuda_owner USING (true);

CREATE POLICY bootstrap ON app.credentials TO hisuda_owner USING (true);

CREATE POLICY bootstrap ON app.entitlements TO hisuda_owner USING (true);

CREATE POLICY bootstrap ON app.grants TO hisuda_owner USING (true);

CREATE POLICY bootstrap ON app.identities TO hisuda_owner USING (true);

CREATE POLICY bootstrap ON app.ledger_accounts TO hisuda_owner USING (true);

CREATE POLICY bootstrap ON app.ledger_entries TO hisuda_owner USING (true);

CREATE POLICY bootstrap ON app.ledger_transactions TO hisuda_owner USING (true);

CREATE POLICY bootstrap ON app.messages TO hisuda_owner USING (true);

CREATE POLICY bootstrap ON app.publications TO hisuda_owner USING (true);

CREATE POLICY bootstrap ON app.quota_periods TO hisuda_owner USING (true);

CREATE POLICY bootstrap ON app.request_receipts TO hisuda_owner USING (true);

CREATE POLICY bootstrap ON app.reservations TO hisuda_owner USING (true);

CREATE POLICY bootstrap ON app.room_members TO hisuda_owner USING (true);

CREATE POLICY bootstrap ON app.rooms TO hisuda_owner USING (true);

CREATE POLICY bootstrap ON app.sdk_dispatches TO hisuda_owner USING (true);

CREATE POLICY bootstrap ON app.tenant_members TO hisuda_owner USING (true);

CREATE POLICY bootstrap ON app.tenants TO hisuda_owner USING (true);

CREATE POLICY bootstrap ON app.usage TO hisuda_owner USING (true);

CREATE POLICY bootstrap ON app.usage_revisions TO hisuda_owner USING (true);

CREATE POLICY bootstrap ON app.users TO hisuda_owner USING (true);

CREATE POLICY bootstrap ON app.visible_events TO hisuda_owner USING (true);

CREATE POLICY bootstrap ON app.visible_streams TO hisuda_owner USING (true);

ALTER TABLE app.bots ENABLE ROW LEVEL SECURITY;

ALTER TABLE app.credentials ENABLE ROW LEVEL SECURITY;

ALTER TABLE app.entitlements ENABLE ROW LEVEL SECURITY;

ALTER TABLE app.grants ENABLE ROW LEVEL SECURITY;

ALTER TABLE app.identities ENABLE ROW LEVEL SECURITY;

ALTER TABLE app.ledger_accounts ENABLE ROW LEVEL SECURITY;

ALTER TABLE app.ledger_entries ENABLE ROW LEVEL SECURITY;

ALTER TABLE app.ledger_transactions ENABLE ROW LEVEL SECURITY;

ALTER TABLE app.messages ENABLE ROW LEVEL SECURITY;

ALTER TABLE app.publications ENABLE ROW LEVEL SECURITY;

ALTER TABLE app.quota_periods ENABLE ROW LEVEL SECURITY;

ALTER TABLE app.request_receipts ENABLE ROW LEVEL SECURITY;

ALTER TABLE app.reservations ENABLE ROW LEVEL SECURITY;

ALTER TABLE app.room_members ENABLE ROW LEVEL SECURITY;

ALTER TABLE app.rooms ENABLE ROW LEVEL SECURITY;

ALTER TABLE app.sdk_dispatches ENABLE ROW LEVEL SECURITY;

ALTER TABLE app.tenant_members ENABLE ROW LEVEL SECURITY;

ALTER TABLE app.tenants ENABLE ROW LEVEL SECURITY;

ALTER TABLE app.usage ENABLE ROW LEVEL SECURITY;

ALTER TABLE app.usage_revisions ENABLE ROW LEVEL SECURITY;

ALTER TABLE app.users ENABLE ROW LEVEL SECURITY;

ALTER TABLE app.visible_events ENABLE ROW LEVEL SECURITY;

ALTER TABLE app.visible_streams ENABLE ROW LEVEL SECURITY;

CREATE POLICY bootstrap ON run.bot_leases TO hisuda_owner USING (true);

CREATE POLICY bootstrap ON run.dispatch_scopes TO hisuda_owner USING (true);

CREATE POLICY bootstrap ON run.effects TO hisuda_owner USING (true);

CREATE POLICY bootstrap ON run.events TO hisuda_owner USING (true);

CREATE POLICY bootstrap ON run.history_entries TO hisuda_owner USING (true);

CREATE POLICY bootstrap ON run.root_scopes TO hisuda_owner USING (true);

CREATE POLICY bootstrap ON run.runs TO hisuda_owner USING (true);

CREATE POLICY bootstrap ON run.sessions TO hisuda_owner USING (true);

CREATE POLICY bootstrap ON run.tasks TO hisuda_owner USING (true);

ALTER TABLE run.bot_leases ENABLE ROW LEVEL SECURITY;

ALTER TABLE run.dispatch_scopes ENABLE ROW LEVEL SECURITY;

ALTER TABLE run.effects ENABLE ROW LEVEL SECURITY;

ALTER TABLE run.events ENABLE ROW LEVEL SECURITY;

ALTER TABLE run.history_entries ENABLE ROW LEVEL SECURITY;

ALTER TABLE run.root_scopes ENABLE ROW LEVEL SECURITY;

ALTER TABLE run.runs ENABLE ROW LEVEL SECURITY;

ALTER TABLE run.sessions ENABLE ROW LEVEL SECURITY;

ALTER TABLE run.tasks ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON SCHEMA app, run FROM PUBLIC;
REVOKE ALL ON ALL TABLES IN SCHEMA app, run FROM PUBLIC;
REVOKE EXECUTE ON ALL FUNCTIONS IN SCHEMA app, run FROM PUBLIC;
GRANT USAGE ON SCHEMA app, run TO hisuda_runtime, hisuda_api, hisuda_execution;

-- The only development identity is provisioned explicitly after the baseline.
CREATE UNIQUE INDEX development_tenant ON app.tenants ((settings->>'development'))
 WHERE settings @> '{"development":true}';
CREATE POLICY development ON app.tenants FOR SELECT TO hisuda_runtime, hisuda_api
 USING (session_user IN ('hisuda_runtime','hisuda_api') AND current_database()='hisuda_test'
 AND state='active' AND settings @> '{"development":true}');
GRANT SELECT(id) ON app.tenants TO hisuda_runtime,hisuda_api;
CREATE POLICY scoped_bots ON app.bots FOR SELECT TO hisuda_runtime, hisuda_api
 USING (tenant_id::text=current_setting('hisuda.tenant_id',true)
 AND tenant_id IN (SELECT id FROM app.tenants) AND state='active');
GRANT SELECT(id,tenant_id,state) ON app.bots TO hisuda_runtime,hisuda_api;
-- +goose StatementEnd

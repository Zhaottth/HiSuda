-- +goose Up
-- +goose StatementBegin
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.schema_ready() RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,pg_temp AS $$
 SELECT (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS NOT DISTINCT FROM ARRAY(SELECT generate_series(0,102)::bigint)
$$;
SET LOCAL ROLE hisuda_owner;
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;

-- 一次一段。断线、过期或效果不明只能查原回执，不重放最后一段。
CREATE TABLE app.sky_segments(
 session_id uuid REFERENCES app.sky_sessions(id), k text NOT NULL, epoch bigint NOT NULL,
 kind text NOT NULL, seq bigint NOT NULL, expires timestamptz NOT NULL, proof jsonb,
 PRIMARY KEY(session_id,k));
ALTER TABLE app.sky_segments ENABLE ROW LEVEL SECURITY;
ALTER TABLE app.sky_segments FORCE ROW LEVEL SECURITY;
CREATE POLICY segment_owner ON app.sky_segments TO hisuda_owner USING(true);
CREATE UNIQUE INDEX sky_inflight ON app.sky_segments(session_id) WHERE proof IS NULL;
ALTER TABLE app.sky_sessions ADD COLUMN segment bigint NOT NULL DEFAULT 0;
CREATE FUNCTION app.sky_confirm(sid uuid,key text,result jsonb) RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER
 SET search_path=pg_catalog,app,pg_temp AS $$
DECLARE s app.sky_sessions; x app.sky_segments;
BEGIN
 SELECT * INTO STRICT s FROM app.sky_sessions WHERE id=sid FOR UPDATE;
 UPDATE app.sky_segments SET proof=result WHERE session_id=sid AND k=key AND proof IS NULL RETURNING * INTO STRICT x;
 IF s.epoch<>x.epoch OR s.state<>'active' OR clock_timestamp()>=least(s.expires,x.expires)
   OR result->'ok' IS DISTINCT FROM 'true'::jsonb THEN RETURN false; END IF;
 UPDATE app.sky_sessions SET segment=CASE WHEN x.kind='grid' THEN (x.seq+8)%24 ELSE 0 END WHERE id=sid;
 RETURN true;
END $$;
REVOKE ALL ON FUNCTION app.sky_confirm(uuid,text,jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.sky_confirm(uuid,text,jsonb) TO hisuda_api;

DO $patch$
DECLARE src text;
BEGIN
 src:=pg_get_functiondef('app.sky_hold(app.sky_sessions)'::regprocedure);
 EXECUTE replace(src,'sum(reserved_tokens)', $q$sum(CASE WHEN state='settled' THEN coalesce(
  (SELECT (v.measurement->>'Input')::bigint+(v.measurement->>'Output')::bigint
   FROM app.usage u JOIN app.usage_revisions v ON v.usage_id=u.id AND v.revision=u.current_revision
   WHERE u.effect_id=reservations.effect_id),reserved_tokens) ELSE reserved_tokens END)$q$);
 src:=pg_get_functiondef('app.sky(bytea,text,text,jsonb,boolean)'::regprocedure);
 src:=replace(src,'IF op=''dispatch'' THEN',$q$
 IF op='trial' THEN
  IF NOT 'desktop.trial'=ANY(g.actions) OR NOT (p->>'kind' IN ('grid','single','challenge','prediction','overlap','interrupt'))
    OR p->>'kind'='overlap' AND NOT 'desktop.dual_lab'=ANY(g.actions)
    OR k IS NULL OR k !~ '^[0-9A-Za-z._-]{1,128}$' THEN RAISE insufficient_privilege; END IF;
  IF (p->>'seq')::bigint IS DISTINCT FROM s.segment OR s.segment<>0 AND p->>'kind'<>'grid'
   OR EXISTS(SELECT FROM app.sky_segments x WHERE x.session_id=s.id AND (x.k=sky.k OR x.proof IS NULL OR x.proof->'ok' IS DISTINCT FROM 'true'::jsonb))
   THEN RAISE SQLSTATE 'HS001'; END IF;
  INSERT INTO app.sky_segments VALUES(s.id,k,s.epoch,p->>'kind',s.segment,ts+interval '600 milliseconds',NULL);
 END IF;
 IF op='dispatch' THEN$q$);
 src:=replace(src,'IF s.last_frame=p->>''frame'' THEN',$q$IF s.last_frame=p->>'frame' OR k='' OR EXISTS(SELECT FROM app.sky_segments x WHERE x.session_id=s.id AND x.k=sky.k) THEN$q$);
 src:=replace(src,'UPDATE run.effects SET state=''dispatching''',$q$
  INSERT INTO app.sky_segments VALUES(s.id,k,s.epoch,'model',s.attempts,s.expires,'{"ok":true}');
  UPDATE run.effects SET state='dispatching'$q$);
 src:=replace(src,'last_frame=NULL','last_frame=NULL,segment=0');
 src:=replace(src,'IF op NOT IN (''check''',$q$
 IF op IN ('trial','observe') AND EXISTS(SELECT FROM app.reservations WHERE effect_id=s.model_effect AND state='settled')
 AND (sky->>'reason'='skydive_budget_exhausted' OR (app.sky_view(s)->>'used')::bigint+(card->>'max_tokens')::bigint>(card->>'session_tokens')::bigint)
 THEN RAISE SQLSTATE 'HS005'; END IF;
 IF op NOT IN ('check'$q$);
 EXECUTE src;
 src:=pg_get_functiondef('app.box_authority(bytea,uuid,jsonb)'::regprocedure);
 EXECUTE replace(src,'box_id=b.id AND state=''active''','box_id=b.id AND box_generation=b.generation');
 src:=pg_get_functiondef('app.desktop_transfer(bytea,uuid,bigint,text,text,boolean)'::regprocedure);
 src:=replace(src,'IF op IN (''take'',''login'') AND d.control_until','IF op IN (''take'',''login'') AND d.mode<>''sky'' AND d.control_until');
 EXECUTE replace(src,'OR d.control_until>clock_timestamp() AND d.control_holder','OR d.mode<>''sky'' AND d.control_until>clock_timestamp() AND d.control_holder');
END $patch$;
-- +goose StatementEnd

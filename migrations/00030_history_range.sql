-- +goose Up
-- +goose StatementBegin
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.schema_ready() RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,pg_temp AS $$
 SELECT (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS NOT DISTINCT FROM ARRAY[0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30]::bigint[]
$$;
SET LOCAL ROLE hisuda_owner;
-- Filter one authorized public page. Pagination advances past all scanned
-- rows, including pages with no matches. No access to private history.
CREATE FUNCTION app.search_messages(token bytea,room uuid,term text,marker text,after_seq bigint)
 RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,pg_temp AS $$
DECLARE page jsonb; hits jsonb; through bigint;
BEGIN
 IF term IS NULL OR btrim(term)='' OR octet_length(term)>256 OR (marker IS NULL)<>(after_seq IS NULL)
  OR after_seq<1 THEN RAISE check_violation; END IF;
 page:=app.room_feed(token,room,marker,NULL,after_seq);
 SELECT coalesce(jsonb_agg(item ORDER BY pos) FILTER (WHERE item->>'state' IN ('published','interrupted')
   AND strpos(lower(item->>'body'),lower(term))>0),'[]'),max((item->>'room_seq')::bigint)
 INTO hits,through FROM jsonb_array_elements(page->'messages') WITH ORDINALITY AS p(item,pos);
 RETURN jsonb_build_object('room_id',room,'messages',hits,'cursor',page->'cursor',
   'through',coalesce(through,after_seq,0),'room_watermark',page->'room_watermark');
END $$;
REVOKE EXECUTE ON FUNCTION app.search_messages(bytea,uuid,text,text,bigint) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.search_messages(bytea,uuid,text,text,bigint) TO hisuda_api;

SET LOCAL ROLE hisuda_execution;
DROP FUNCTION run.read_main();
CREATE FUNCTION run.read_range(after_seq bigint,expected_head bigint) RETURNS TABLE(n bigint,p bigint,k text,data jsonb,valid boolean,watermarks jsonb,head bigint)
 LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE s run.sessions;
BEGIN
 s:=run.dev_main();
 IF after_seq IS NULL OR after_seq<0 OR after_seq>=s.next_seq OR s.next_seq IS DISTINCT FROM expected_head
 THEN RAISE SQLSTATE 'HS002'; END IF;
 RETURN QUERY SELECT h.seq,coalesce(parent.seq,0),h.entry_key,h.body,
 h.body_hash=encode(sha256(convert_to(h.body::text,'UTF8')),'hex') AND h.redacted_at IS NULL
 AND h.redaction_epoch=0 AND h.schema_version=1 AND h.visibility='private'
 AND h.request_id IS NOT DISTINCT FROM (h.body->>'request')::uuid
 AND h.call_id IS NOT DISTINCT FROM h.body->>'call',
 s.input_watermarks,s.next_seq
 FROM run.history_entries h LEFT JOIN run.history_entries parent
 ON parent.session_id=h.session_id AND parent.id=h.parent_entry_id
 WHERE h.tenant_id=s.tenant_id AND h.session_id=s.id AND h.seq>after_seq ORDER BY h.seq LIMIT 64;
END $$;
REVOKE EXECUTE ON FUNCTION run.read_range(bigint,bigint) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION run.read_range(bigint,bigint) TO hisuda_runtime;
SET LOCAL ROLE hisuda_owner;
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;
-- +goose StatementEnd

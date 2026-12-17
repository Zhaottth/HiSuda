-- +goose Up
-- +goose StatementBegin
GRANT CREATE ON SCHEMA run TO hisuda_execution;
SET LOCAL ROLE hisuda_execution;
CREATE OR REPLACE FUNCTION run.schema_ready() RETURNS boolean LANGUAGE sql STABLE
 SET search_path=pg_catalog,pg_temp AS $$
 SELECT (SELECT array_agg(version_id ORDER BY id) FROM public.goose_db_version WHERE is_applied)
 IS NOT DISTINCT FROM ARRAY(SELECT generate_series(0,69)::bigint)
$$;
SET LOCAL ROLE hisuda_owner;
REVOKE CREATE ON SCHEMA run FROM hisuda_execution;

CREATE OR REPLACE FUNCTION app.turn_material(turn uuid,a jsonb) RETURNS jsonb LANGUAGE plpgsql
 SET search_path=pg_catalog,app,run,pg_temp AS $$
DECLARE material jsonb:=app.turn_material_v62(turn,a); choices jsonb; history jsonb; targets jsonb; last_group uuid; change jsonb;
BEGIN
 IF a ? 'personal_group' OR jsonb_array_length(material->'ids')<>1 THEN RETURN material; END IF;
 -- 复用已验证的同一私聊窗口，只从前两轮本人输入补充提名，历史不授予执行权。
 IF EXISTS(SELECT FROM app.grants WHERE id=(a->>'grant')::uuid AND actions @> ARRAY['dm.history','group.chat']) THEN
  history:=app.history_window(turn,(a->>'session')::uuid);
  SELECT (p.receipts->>'group_room_id')::uuid INTO last_group FROM app.publications p
   WHERE p.message_id=(history#>>'{refs,-1,6}')::uuid AND p.room_id=(a->>'room')::uuid;
 END IF;
 SELECT jsonb_object_agg(b.id,b.name) INTO choices
 FROM app.dm_inputs i JOIN app.messages m ON m.id=i.source_id AND m.room_id=i.room_id
 JOIN app.grants g ON g.id=(a->>'grant')::uuid AND g.tenant_id=i.tenant_id AND g.principal_id=m.sender_id
 JOIN app.bots b ON b.tenant_id=g.tenant_id AND b.owner_user_id=g.principal_id AND b.state='active'
 WHERE i.origin=turn AND i.source_id=(a->>'source')::uuid AND i.bot_id=(a->>'bot')::uuid
 AND m.state='published' AND m.sender_kind='user' AND m.sender_id::text=a->>'owner'
 AND g.actions @> ARRAY['group.chat','message.send','bot.read','dm.infer']
 AND g.revision::text=a->>'revision' AND g.revoked_at IS NULL AND g.expires_at>clock_timestamp()
 AND jsonb_typeof(g.constraints->'group_bots')='array' AND g.constraints->'group_bots' ? i.bot_id::text
 AND g.constraints->'group_bots' ? b.id::text
 AND (b.id=i.bot_id OR ((strpos(lower(m.body),lower(b.name))>0 OR
    strpos(lower(coalesce(history#>>'{messages,-2,content}','')),lower(b.name))>0 OR
    strpos(lower(coalesce(history#>>'{messages,-4,content}','')),lower(b.name))>0) AND NOT EXISTS(
  SELECT FROM app.bots n WHERE n.tenant_id=b.tenant_id AND n.owner_user_id=b.owner_user_id
   AND n.state='active' AND n.id<>b.id AND lower(n.name)=lower(b.name))));
 IF choices IS NOT NULL THEN material:=material||jsonb_build_object('group_options',choices,'group_self',a->'bot'); END IF;
 -- 只暴露当前点名的唯一群，或紧接上次本人建群的回执。发言者必须是本群成员。
 IF choices IS NOT NULL THEN
  WITH eligible AS (
   SELECT r.id,r.title,m.body FROM app.rooms r JOIN app.grants g ON g.tenant_id=r.tenant_id
    JOIN app.messages m ON m.id=(a->>'source')::uuid AND m.room_id=(a->>'room')::uuid AND m.sender_id=g.principal_id
   WHERE g.id=(a->>'grant')::uuid AND 'group.post'=ANY(g.actions)
    AND r.kind='group' AND app.personal_room(r,g.principal_id)
    AND EXISTS(SELECT FROM app.room_members h WHERE h.room_id=r.id AND h.bot_id=(a->>'bot')::uuid)
    AND NOT EXISTS(SELECT FROM app.room_members h LEFT JOIN app.bots b ON b.id=h.bot_id
      WHERE h.room_id=r.id AND h.bot_id IS NOT NULL AND (b.state IS DISTINCT FROM 'active'
       OR b.tenant_id IS DISTINCT FROM r.tenant_id OR NOT (g.constraints->'group_bots' ? h.bot_id::text)))
  ), named AS (SELECT * FROM eligible WHERE strpos(lower(body),lower(title))>0)
  SELECT jsonb_object_agg(id,title) INTO targets FROM eligible
   WHERE id IN (SELECT id FROM named) OR (id=last_group AND NOT EXISTS(SELECT FROM named))
   HAVING count(*)=1;
  IF targets IS NOT NULL THEN material:=material||jsonb_build_object('group_targets',targets); END IF;
 END IF;
 -- 私聊只按本条消息中的完整名称定位。重名、多个目标、未入群、无管理权均不给工具。
 IF choices IS NOT NULL THEN
  WITH named AS (
   SELECT r.id,m.body FROM app.rooms r JOIN app.messages m ON m.tenant_id=r.tenant_id AND m.sender_id=r.owner_user_id
   WHERE m.id=(a->>'source')::uuid AND m.room_id=(a->>'room')::uuid AND r.kind='group'
    AND r.state='active' AND strpos(lower(m.body),lower(r.title))>0
  ), candidates AS (
   SELECT n.id AS room,b.id AS bot,b.name FROM named n JOIN app.bots b ON b.owner_user_id=(a->>'owner')::uuid
    JOIN app.grants g ON g.id=(a->>'grant')::uuid AND g.tenant_id=b.tenant_id
   WHERE (SELECT count(*) FROM named)=1 AND 'group.manage'=ANY(g.actions)
    AND b.state='active' AND b.id<>(a->>'bot')::uuid AND strpos(lower(n.body),lower(b.name))>0
  )
  -- 当前点名成员时不引入前两轮的其他搭档，历史压缩前后保持本轮候选一致。
  SELECT jsonb_build_object('group_options',jsonb_build_object(a->>'bot',choices->(a->>'bot'),b.bot::text,b.name),
   'member_group',jsonb_build_object('id',r.id,'title',r.title,'revision',coalesce(c.expected_revision,r.revision)),
   'member_options',jsonb_build_object(coalesce(c.operation,CASE WHEN h.bot_id IS NULL THEN 'add' ELSE 'remove' END)||':'||b.bot,b.name))
  INTO change FROM candidates b JOIN app.rooms r ON r.id=b.room JOIN app.grants g ON g.id=(a->>'grant')::uuid
  LEFT JOIN app.room_members h ON h.room_id=r.id AND h.bot_id=b.bot
  -- 同一输入查询成功回执时，仅在原变更产生的版本还原当时的候选。
  LEFT JOIN app.group_changes c ON c.tenant_id=g.tenant_id AND c.owner_id=g.principal_id AND c.room_id=r.id
   AND c.request_key='dm/'||(a->>'source') AND c.bot_id=b.bot AND c.response->>'revision'=r.revision::text
  WHERE (SELECT count(*) FROM candidates)=1 AND choices ? b.bot::text AND app.personal_room(r,g.principal_id)
   AND EXISTS(SELECT FROM app.room_members s WHERE s.room_id=r.id AND s.bot_id=(a->>'bot')::uuid AND s.state='active')
   AND (h.bot_id IS NOT NULL OR (SELECT count(*) FROM app.room_members z WHERE z.room_id=r.id AND z.bot_id IS NOT NULL)<6)
   AND NOT EXISTS(SELECT FROM app.room_members s LEFT JOIN app.bots x ON x.id=s.bot_id
    WHERE s.room_id=r.id AND s.bot_id IS NOT NULL AND (x.state IS DISTINCT FROM 'active'
     OR x.tenant_id IS DISTINCT FROM r.tenant_id OR NOT (g.constraints->'group_bots' ? s.bot_id::text)));
  IF change IS NOT NULL THEN material:=material||change; END IF;
 END IF;
 RETURN material;
END $$;

-- +goose StatementEnd

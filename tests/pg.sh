#!/usr/bin/env bash
# Run a command against a fresh, disposable PG18 instance. No ambient credentials.
set -euo pipefail
umask 077
unset HISUDA_LIVE HISUDA_OPENAI_TEST_KEY HISUDA_DEV_TOOLS HISUDA_MIGRATION_PASSWORD HISUDA_RUNTIME_PASSWORD HISUDA_API_PASSWORD
unset PGPASSWORD PGSERVICE PGOPTIONS PGHOSTADDR PGPASSFILE PGSSLMODE
export PGHOST=127.0.0.1 PGPORT=57362 PGDATABASE=postgres PGUSER=hisuda_admin
[[ $(postgres --version) = *' 18.'* ]]
dir=$(mktemp -d /tmp/hisuda-test.XXXXXXXXXX)
cleanup() {
  if [[ -s $dir/data/postmaster.pid ]]; then pg_ctl -D "$dir/data" -m fast -w stop || return 1; fi
  [[ $dir == /tmp/hisuda-test.* && ! -L $dir && $(realpath "$dir") == "$dir" ]] && rm -rf -- "$dir"
}
trap cleanup EXIT
PGPASSWORD=$(openssl rand -hex 24)
export PGPASSWORD
echo "$PGPASSWORD" >"$dir/initial"
initdb --auth=scram-sha-256 -D "$dir/data" -U "$PGUSER" --pwfile="$dir/initial" --no-locale -E UTF8 >/dev/null
pg_ctl -D "$dir/data" -o "-p $PGPORT -k $dir -h 127.0.0.1 -c log_min_error_statement=panic -c log_min_messages=panic" -l "$dir/log" -w start
psql -Xq -f deploy/bootstrap.sql
for role in migrator api runtime; do
  secret=$(openssl rand -hex 24)
  echo "ALTER ROLE hisuda_$role PASSWORD '$secret'" | psql -Xq -v ON_ERROR_STOP=1
  printf '127.0.0.1:%s:hisuda_test:hisuda_%s:%s\n' "$PGPORT" "$role" "$secret" >"$dir/$role"
done
unset PGPASSWORD secret PGUSER
export PGDATABASE=hisuda_test HISUDA_TEST_DIR="$dir"
export hisuda_test_database_url="postgresql://hisuda_runtime@127.0.0.1:$PGPORT/hisuda_test"
owner() {
  PGPASSFILE="$dir/migrator" PGOPTIONS='-c role=hisuda_owner' psql -Xq -v ON_ERROR_STOP=1 -U hisuda_migrator "$@"
}
migrate() {
  HISUDA_MIGRATION_PASSWORD=$(cut -d: -f5 "$dir/migrator") "$@" migrate --config deploy/dev.toml
}
go build -mod=readonly -o "$dir/hisuda" ./cmd/hisuda
owner -c "comment on database hisuda_test is null"
if migrate "$dir/hisuda" 2>"$dir/target"; then exit 1; fi
grep -q database_identity_rejected "$dir/target"
owner -c "comment on database hisuda_test is 'hisuda v2 isolated test'"
owner -c 'create table public.unrecognized(id int)'
if migrate "$dir/hisuda" 2>"$dir/rejected"; then exit 1; fi
grep -q unknown_database "$dir/rejected"
[[ $(owner -Atc "select to_regclass('public.goose_db_version') is null") == t ]]
owner -c 'drop table public.unrecognized'
if [[ ${1:-} == rollback ]]; then
  owner -c "revoke create on database hisuda_test from hisuda_owner"
  if migrate "$dir/hisuda" 2>"$dir/failure"; then exit 1; fi
  grep -q 42501 "$dir/failure"
  [[ $(owner -Atc "select to_regnamespace('app') is null and not exists(select from public.goose_db_version where version_id>0)") == t ]]
  echo "DDL rejected, no schema or applied version"
  exit 0
fi
if [[ ${1:-} =~ ^history(3[0-9]|4[0-9]|50|51|52|53|54|55|56|57|58|59|61|62|63|64|65|66|67|68|69|70|71|72|73|74|77|87|95)$ ]]; then
  # 对旧库写真实回执，旧清单必须逐字一致。
  mkdir -p "$dir/base/migrations"
  git archive bc13c37 go.mod go.sum cmd internal tests/live deploy/dev.toml | tar -C "$dir/base" -xf -
  cp migrations/000{0[1-9],[12][0-9],30}_*.sql "$dir/base/migrations/"
  previous=30
  expected=00c8e2f6f495f0cfa51c453090126305f8ce0a1587a7b117752c6cf7ef0ef5c2
  if (( ${1#history} >= 31 )); then
    previous=31
    expected=2d32dd7459ab36f743dde33884f846c5109f632e87064c6c4ed46cf35177b7b9
    cp migrations/00031_task_stop.sql "$dir/base/migrations/"
  fi
  if (( ${1#history} >= 32 )); then
    previous=32
    expected=a100c7f0af82843af26eb4cbe5c104a523b130678531b26d53e1a8e2aae19dc1
    cp migrations/00032_task_context.sql "$dir/base/migrations/"
  fi
  if (( ${1#history} >= 33 )); then
    previous=33
    expected=5b4d776728d4c65655cd2ab347a2a304336691b4daaf273b9fae1874fa1493c5
    cp migrations/00033_task_action.sql "$dir/base/migrations/"
  fi
  if (( ${1#history} >= 34 )); then
    previous=34
    cp migrations/00034_devices.sql "$dir/base/migrations/"
    expected=e9a188b06bbe5f76f9650418e4239a15203206fdfd1ad5c1e5ff6081db411acf
  fi
  if (( ${1#history} >= 35 )); then
    previous=35
    cp migrations/00035_boxes.sql "$dir/base/migrations/"
    expected=881d17ac4093d07c5ff05b1a8341e4d26da0e37b31d0dc671f24b1716d44e32f
  fi
  if (( ${1#history} >= 36 )); then
    previous=36
    expected=23f0bf9e8dd13cf2709567214de4dafb7bca81f73941cc6a668196a2ad353d9e
    cp migrations/00036_box_fences.sql "$dir/base/migrations/"
  fi
  if (( ${1#history} >= 37 )); then
    previous=37
    expected=56c1c327a23645d319b389ddcbd2ad32a579326c42a2917bfa56fb9a328b4b82
    cp migrations/00037_box_files.sql "$dir/base/migrations/"
  fi
  if (( ${1#history} >= 38 )); then
    previous=38
    expected=662018d9582fcdf05895ffe9df03b3bbb9949aa36b41193ed3ea5f807a573021
    cp migrations/00038_box_workspace.sql "$dir/base/migrations/"
  fi
  if (( ${1#history} >= 39 )); then
    previous=39
    expected=8254709c40bf7c3775f6985013ed8098bffd15b0b8daf9c3dd878843f4ead0cf
    cp migrations/00039_office.sql "$dir/base/migrations/"
  fi
  if (( ${1#history} >= 40 )); then
    previous=40
    expected=cde78fd513fdd7538a92fb51f100cfc6dc40edc13cda01d90fec98c56589c498
    cp migrations/00040_bot_lifecycle.sql "$dir/base/migrations/"
  fi
  if (( ${1#history} >= 41 )); then
    previous=41
    expected=1c5c14e0df554ea1720dddb1a15a8ec93f9bfe568ac4813b75ff0d02649e1131
    cp migrations/00041_bot_fences.sql "$dir/base/migrations/"
  fi
  if (( ${1#history} >= 42 )); then
    previous=42
    expected=8f396c6c7377c6dcf8e50dfddeedc7f34e9b4ad009a072d2476689900e518d06
    cp migrations/00042_personal_groups.sql "$dir/base/migrations/"
  fi
  if (( ${1#history} >= 43 )); then
    previous=43
    expected=d0eac4aafb6e9a245c2b37670c4a00c7c7b9e23ab83e6a872936e5aafd805a2d
    cp migrations/00043_group_delivery.sql "$dir/base/migrations/"
  fi
  if (( ${1#history} >= 44 )); then
    previous=44
    expected=bf07af1c320be21869bc03b5f6352f8cc27db18336736eb0b1f242eda5b01423
    cp migrations/00044_child_work.sql "$dir/base/migrations/"
  fi
  if (( ${1#history} >= 45 )); then
    previous=45
    expected=89c3237e2f9659a69095a1424e7490a4cfc8dd2a9e279def2ee350b784c83d1c
    cp migrations/00045_worker_gate_rls.sql "$dir/base/migrations/"
  fi
  if (( ${1#history} >= 46 )); then
    previous=46
    expected=c73a5248120e36d86661bf40da0db6c73968a541caa29d76408dd24cd2fb0550
    cp migrations/00046_group_worker_context.sql "$dir/base/migrations/"
  fi
  if (( ${1#history} >= 47 )); then
    previous=47
    expected=5d6df284845bdf15a44248119fb8caf087e43c4e241ca6bcfa28b5aa510360bf
    cp migrations/00047_automation.sql "$dir/base/migrations/"
  fi
  if (( ${1#history} >= 48 )); then
    previous=48
    expected=9ab92ccf367d581bc78076dafda90691707f8f75305d70f581cff74c081009f2
    cp migrations/00048_child_reconciliation.sql "$dir/base/migrations/"
  fi
  if (( ${1#history} >= 49 )); then
    previous=49
    expected=4b4ad69b712b52c059b83660b1eaf35fca90e8d7263b6c9fc5360d8520b43038
    cp migrations/00049_work_parts.sql "$dir/base/migrations/"
  fi
  if (( ${1#history} >= 50 )); then
    previous=50
    expected=9de860bf7a4935f520948ace0225fd37f19085d0e6bc4a42bbb4ad61101b8a6f
    cp migrations/00050_child_capacity_return.sql "$dir/base/migrations/"
  fi
  if (( ${1#history} >= 51 )); then
    previous=51
    expected=aee9fd78977a785a72873ea55f835e43ef260942e0323a307898280c6fedfcf8
    cp migrations/00051_child_delivery.sql "$dir/base/migrations/"
  fi
  if (( ${1#history} >= 52 )); then
    previous=52
    expected=9a9a5ac6f956a7a1e7b1df9142af2dcc8816751de42efb61342a05957660495e
    cp migrations/00052_child_control.sql "$dir/base/migrations/"
  fi
  if (( ${1#history} >= 53 )); then
    previous=53
    expected=cd9c2994e414c71879778648fd6c4e57420d37b3b57a6d75fa5458cd348da3d0
    cp migrations/00053_child_legacy_control.sql "$dir/base/migrations/"
  fi
  if (( ${1#history} >= 54 )); then
    previous=54
    expected=1d2857686533bda578500764c382761d7c958a2a2e42cbc50f094953836c914e
    cp migrations/00054_bot_delegation.sql "$dir/base/migrations/"
  fi
  if (( ${1#history} >= 55 )); then
    previous=55
    expected=a8a2ff65298c5a8314af87871af50868cbe16ff353f253202e80436e6fa7fbbc
    cp migrations/00055_chat_text.sql "$dir/base/migrations/"
  fi
  if (( ${1#history} >= 56 )); then
    previous=56
    expected=0799a475af0810763e91228eb90dddf5163ea9d11854f95f06cc4511f3b4991e
    cp migrations/00056_recipient_dm.sql "$dir/base/migrations/"
  fi
  if (( ${1#history} >= 57 )); then
    previous=57
    expected=32081bd1a687d1df967c5b5935be5eff96f25c067221740f93f0acc34e209cc3
    cp migrations/00057_pricing_entitlements.sql "$dir/base/migrations/"
  fi
  if (( ${1#history} >= 58 )); then
    previous=58
    expected=a841edc7cc147045a3d5996995ae0a421500a51d00742ae77213f4d9054f7850
    cp migrations/00058_pricing_fences.sql "$dir/base/migrations/"
  fi
  if (( ${1#history} >= 59 )); then
    previous=59
    expected=755bba50ce12d1a187d5245863e2d8561dbacc1600e6ec2ab69b4c4301d337f9
    cp migrations/00059_pricing_recheck.sql "$dir/base/migrations/"
  fi
  # 60 已在隔离库发现权限缺项。只从补齐行级策略的 61 读取旧回执。
  if (( ${1#history} >= 61 )); then
    previous=61
    expected=5e8eb1a255d3c9a2e35c9a1e1d84477cf622d3376ddfe4f693e76f1770486373
    cp migrations/00060_group_inbox.sql migrations/00061_group_fences.sql "$dir/base/migrations/"
  fi
  if (( ${1#history} >= 62 )); then
    previous=62
    expected=f993fbf01439c2d7598a7a7695fa49828c5609bc25cfcbc7a9ff2546d3d95f9f
    cp migrations/00062_group_plan_and_routes.sql "$dir/base/migrations/"
  fi
  if (( ${1#history} >= 63 )); then
    previous=63
    expected=2998f346eb36d9142a5794f6f5b7ef82eb72823b9fe9576bc01ccd580eeecc06
    cp migrations/00063_group_requests_and_delivery.sql "$dir/base/migrations/"
  fi
  if (( ${1#history} >= 64 )); then
    previous=64
    expected=61b939304c9b0380ae9bead874308c52a680ec0ed50a2bb90a71fb2a92b55fdc
    cp migrations/00064_message_reactions.sql "$dir/base/migrations/"
  fi
  if (( ${1#history} >= 65 )); then
    previous=65
    expected=d6ff4aa2a5f34245e1efd2b826dd095f9137f1fef3f76d313bdaf3d6af6d3fd0
    cp migrations/00065_personal_group_posts.sql "$dir/base/migrations/"
  fi
  if (( ${1#history} >= 66 )); then
    previous=66
    expected=91bd216408cc23d45c9a9c9851092575e0b8bc48c3a8d730bccca24b624901fe
    cp migrations/00066_english_model_instructions.sql "$dir/base/migrations/"
  fi
  if (( ${1#history} >= 67 )); then
    previous=67
    expected=da13f750b6aa114d9547325780aa542ee315b28b15c05e4c38eae6449e39a3d6
    cp migrations/00067_group_members.sql "$dir/base/migrations/"
  fi
  if (( ${1#history} >= 68 )); then
    previous=68
    expected=4e42338e0edfd796c65369e36b67d0e147ade380dbeccb62faecd38c1bf4bc31
    cp migrations/00068_private_group_members.sql "$dir/base/migrations/"
  fi
  if (( ${1#history} >= 69 )); then
    previous=69
    expected=15fd1a13e7f706d9be2d00ac2912828f41cfa9aa4f0268bcfae387490737133e
    cp migrations/00069_private_member_context.sql "$dir/base/migrations/"
  fi
  if (( ${1#history} >= 70 )); then
    previous=70
    expected=75f5cb0671894c8d75df2ec5da53f9213e86b6d165c3f39615ea19a5e848adfa
    cp migrations/00070_group_followups_and_titles.sql "$dir/base/migrations/"
  fi
  if (( ${1#history} >= 71 )); then
    previous=71
    expected=30354f95d967ca0abd4d97701bb9e49c8c5c0ab4c06ef5d04ceea542951de9b4
    cp migrations/00071_group_task_prior.sql "$dir/base/migrations/"
  fi
  if (( ${1#history} >= 72 )); then
    previous=72
    expected=190c1220d4be2c762af50cdf80d1630483e7835422951dd1ee6945b74a7d77e6
    cp migrations/00072_group_identity_and_management.sql "$dir/base/migrations/"
  fi
  if (( ${1#history} >= 73 )); then
    previous=73
    expected=b47d6c344e53fe470e9a1045e575f492eded96ab839b280010ac5c8495f7ad09
    cp migrations/00073_skills.sql "$dir/base/migrations/"
  fi
  if (( ${1#history} >= 74 )); then
    previous=74
    expected=3ee184d7a99869d9729b1e9ba496b17193ca4d0f07b79d11c07b2493f2b033c8
    cp migrations/00074_skills.sql "$dir/base/migrations/"
  fi
  if (( ${1#history} >= 77 )); then
    previous=77
    expected=16fc79fd407a8d8e35b4fbb15dc58335d17bfaf71a50ee38af2cd20c7803667f
    cp migrations/0007{5,6,7}_*.sql "$dir/base/migrations/"
  fi
  if (( 10#${1#history} >= 87 )); then
    previous=87
    expected=30083425f7038452de64d40cf8e34b3ca20a1b28fc7688a7f7e1b0448261f76c
    cp migrations/000{78,79,8[0-7]}_*.sql "$dir/base/migrations/"
  fi
  if (( 10#${1#history} >= 95 )); then
    previous=95
    expected=8edd66b7377ce1628e73bb6547a93dde0adc1794cf59e9d3df5a8eaa63e56418
    cp migrations/000{88,89,9[0-5]}_*.sql "$dir/base/migrations/"
  fi
  awk -v v="$previous" '!/^[[:space:]]*\{"[0-9][0-9][0-9][0-9][0-9]_/ || substr($1,3,5)+0<=v' migrations/migrate.go >"$dir/base/migrations/migrate.go"
  (cd "$dir/base"
   echo "$expected  migrations/migrate.go" | sha256sum -c -
   go build -mod=readonly -o "$dir/previous" ./cmd/hisuda
   [[ $(migrate "$dir/previous") == "hisuda_test applied=$previous" ]]
   [[ $(migrate "$dir/previous") == 'hisuda_test applied=0' ]]
   # 32 起要求多来源合同。由本树支持该合同的客户对旧库走既有控件。
   if [[ $previous -ge 32 ]]; then cd "$OLDPWD"; fi
   HISUDA_RUNTIME_PASSWORD=$(cut -d: -f5 "$dir/runtime") HISUDA_API_PASSWORD=$(cut -d: -f5 "$dir/api") \
     go test -count=1 -v -run '^TestPlanControls$' ./tests/live)
  receipt_query="select payload_hash from run.events where source='task_control' and kind='cancel' and state='done'"
  control_receipt=$(owner -Atc "$receipt_query")
  [[ $control_receipt =~ ^[0-9a-f]{64}$ ]]
  echo "verified Goose $previous, repeat 0"
  shift
elif [[ ${1:-} =~ ^(plans|previous|billing|identity|product|messages|frames|chat|predictions|waiting|reentry|approvals)$ ]]; then
  case $1 in
    plans) ref=4b841c6; version=25 ;;
    previous) ref=6b48f46; version=8 ;;
    billing) ref=cafc343; version=9 ;;
    identity) ref=5b3c050; version=10 ;;
    product) ref=5d4c660; version=11 ;;
    messages) ref=0718d27; version=12 ;;
    frames) ref=3a938cb; version=13 ;;
    approvals) ref=965eb3c; version=22 ;;
    reentry) ref=35012e5; version=20 ;;
    waiting) ref=5b93c14; version=18 ;;
    predictions) ref=18b06e8; version=16 ;;
    chat) ref=485fe37; version=15 ;;
  esac
  mkdir "$dir/base"
  git archive "$ref" | tar -C "$dir/base" -xf -
  (cd "$dir/base" && go build -mod=readonly -o "$dir/previous" ./cmd/hisuda)
  [[ $(cd "$dir/base" && migrate "$dir/previous") == "hisuda_test applied=$version" ]]
  shift
elif [[ ${1:-} == history ]]; then
  mkdir "$dir/v2"
  git archive 692d626 | tar -C "$dir/v2" -xf -
  (cd "$dir/v2" && go build -mod=readonly -o "$dir/previous" ./cmd/hisuda)
  [[ $(cd "$dir/v2" && migrate "$dir/previous") == 'hisuda_test applied=2' ]]
  (cd "$dir/v2" && HISUDA_RUNTIME_PASSWORD=$(cut -d: -f5 "$dir/runtime") go test -count=1 -run '^TestT0602$' ./internal/runtime)
  before=$(owner -Atc "select string_agg(body_hash,',' order by seq) from run.history_entries")
  shift
elif [[ ${1:-} == upgrade ]]; then
  mkdir "$dir/v1"
  git archive 18be170 | tar -C "$dir/v1" -xf -
  (cd "$dir/v1" && go build -mod=readonly -o "$dir/baseline" ./cmd/hisuda)
  [[ $(cd "$dir/v1" && migrate "$dir/baseline") == 'hisuda_test applied=1' ]]
  shift
fi
migrate "$dir/hisuda" >"$dir/first" &
a=$!
migrate "$dir/hisuda" >"$dir/second" &
b=$!
wait "$a"
wait "$b"
cat "$dir/first" "$dir/second"
[[ $(grep -h -c 'applied=0$' "$dir/first" "$dir/second" | sort | paste -sd, -) == 0,1 ]]
[[ $(migrate go run ./cmd/hisuda) == 'hisuda_test applied=0' ]]
if [[ -n ${control_receipt:-} ]]; then
  [[ $(owner -Atc "$receipt_query") == "$control_receipt" ]]
  echo "Goose $previous task control receipt unchanged"
fi
owner <<'SQL'
BEGIN;
DO $$
DECLARE u uuid; t uuid; other uuid;
BEGIN
 INSERT INTO app.users(realm,display_name,locale,timezone,state) VALUES('customer','test','en','UTC','active') RETURNING id INTO u;
 INSERT INTO app.tenants(kind,owner_user_id,name,state) VALUES('personal',u,'one','active') RETURNING id INTO t;
 INSERT INTO app.tenants(kind,owner_user_id,name,state) VALUES('personal',u,'two','active') RETURNING id INTO other;
 INSERT INTO app.tenant_members(tenant_id,user_id,role,state) VALUES(t,u,'owner','active');
 BEGIN
  INSERT INTO app.bots(tenant_id,owner_user_id,name,persona,avatar) VALUES(other,u,'test','','');
  RAISE EXCEPTION 'cross-tenant bot';
 EXCEPTION WHEN foreign_key_violation THEN NULL;
 END;
END $$;
ROLLBACK;
SQL
for role in api runtime; do
  PGPASSFILE="$dir/$role" psql "${hisuda_test_database_url/hisuda_runtime/hisuda_$role}" -X -v ON_ERROR_STOP=1 -f tests/sql/t06_01.sql
done
export HISUDA_RUNTIME_PASSWORD HISUDA_API_PASSWORD
HISUDA_RUNTIME_PASSWORD=$(cut -d: -f5 "$dir/runtime")
HISUDA_API_PASSWORD=$(cut -d: -f5 "$dir/api")
go test -v -count=1 -run '^TestT0601$' ./internal/runtime
if [[ -n ${before:-} ]]; then
  [[ $(owner -Atc "select string_agg(body_hash,',' order by seq) from run.history_entries") == "$before" ]]
  echo "v2 history unchanged"
fi
# No pending input must never trigger an empty model request.
if "$dir/hisuda" chat --config deploy/dev.toml --resume </dev/null 2>"$dir/nothing"; then exit 1; fi
grep -qx nothing_pending "$dir/nothing"
if [[ ${1:-} == live ]]; then
  [[ $2 =~ ^T(07\.0[234]|08\.0[23]|09\.0[1234]|10\.01|12\.02|13\.01)$ ]]
  # Only the selected test process receives the credential via the parent pipe.
  (IFS= read -r key
   export HISUDA_OPENAI_TEST_KEY=${key%$(printf "\\r")} HISUDA_LIVE="$2"
   unset key
   shift 2
   exec "$@")
elif (($#)); then "$@"; fi
owner -c 'alter table app.bots add column unexpected int'
if migrate "$dir/hisuda" 2>"$dir/drift"; then exit 1; fi
grep -q schema_drift "$dir/drift"
owner -c 'alter table app.bots drop column unexpected; insert into public.goose_db_version(version_id,is_applied) values(999,true)'
if migrate "$dir/hisuda" 2>"$dir/version"; then exit 1; fi
grep -q unsupported_database_version "$dir/version"
echo 'drift and unknown version rejected'

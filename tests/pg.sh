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
if [[ ${1:-} =~ ^(previous|billing|identity|product|messages|frames|chat|predictions|waiting|reentry|approvals)$ ]]; then
  case $1 in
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
  [[ $2 =~ ^T(07\.0[234]|08\.02|09\.0[1234]|10\.01)$ ]]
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

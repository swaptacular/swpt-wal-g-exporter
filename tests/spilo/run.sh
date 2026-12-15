#!/usr/bin/env bash
# Runs only against a fresh Compose project. No external database, bucket or key.
set -Eeuo pipefail
cd "$(dirname "$0")"
export TEST_IMAGE=${1:?supply local image}
export COMPOSE_PROJECT_NAME="walgtest$(openssl rand -hex 5)"
export CERTS DB_PASSWORD S3_PASSWORD BACKUP_KEY
CERTS=$(mktemp -d)
DB_PASSWORD=$(openssl rand -hex 18)
S3_PASSWORD=$(openssl rand -hex 18)
BACKUP_KEY=$(openssl rand -hex 32)
if [[ ${GITHUB_ACTIONS:-} == true ]]; then
    for secret in "$DB_PASSWORD" "$S3_PASSWORD" "$BACKUP_KEY"; do echo "::add-mask::$secret"; done
fi
dc() { docker compose -f compose.yaml "$@"; }
db() { dc exec -T -u postgres db "$@"; }
sql() { db psql -X -v ON_ERROR_STOP=1 -At -d postgres -c "$1"; }
cleanup() {
    set +e
    if (( $1 )); then
        dc ps -a
        dc logs --tail 35 db minio candidate legacy
    fi
    dc down -v --remove-orphans --timeout 5
    rm -rf "$CERTS"
}
trap 'cleanup $?' EXIT
trap 'echo "Failed at line $LINENO" >&2' ERR
wait_for() {
    local deadline=$((SECONDS + $1))
    shift
    until "$@"; do
        if (( SECONDS >= deadline )); then echo "Timed out waiting for $1" >&2; return 1; fi
        sleep 2
    done
}
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj '/CN=minio' \
    -addext 'subjectAltName=DNS:minio' -keyout "$CERTS/private.key" \
    -out "$CERTS/public.crt" 2>/dev/null
chmod 644 "$CERTS/public.crt"
dc pull --quiet db minio legacy
dc up -d minio
make_bucket() {
    dc exec -T minio sh -ec '
        mc --insecure alias set local https://minio:9000 "$MINIO_ROOT_USER" "$MINIO_ROOT_PASSWORD" >/dev/null
        mc --insecure mb --ignore-existing local/backups
    '
}
wait_for 45 make_bucket
dc up -d db
primary() { [[ $(sql 'select not pg_is_in_recovery()' 2>/dev/null) == t ]]; }
wait_for 150 primary
sql 'show server_version'
sql 'show archive_command'
envdir=/run/etc/wal-e.d/env
db envdir "$envdir" wal-g --version
db test -s "$envdir/WALG_LIBSODIUM_KEY"
# Let Spilo finish its automatic start-up backup before forcing a fresh full one.
initial_backup() {
    db envdir "$envdir" wal-g backup-list --json | grep -q 'base_'
}
wait_for 150 initial_backup
sql 'create table probe as select n, md5(n::text) as payload from generate_series(1,10000) n'
db envdir "$envdir" bash -ec '/scripts/postgres_backup.sh "$PGDATA"'
echo "Checking decryption of the fresh backup"
db envdir "$envdir" env WALG_DOWNLOAD_FILE_RETRIES=1 timeout 60s wal-g backup-fetch /tmp/restored LATEST
db test -s /tmp/restored/PG_VERSION
# A different, well-formed 32-byte key must fail to restore the same backup.
# WAL-G halves concurrent workers and backs off before checking the retry
# budget. Use a single worker here to force an immediate, explicit error.
status=0
failure=$(db envdir "$envdir" env WALG_LIBSODIUM_KEY="$(openssl rand -hex 32)" \
    WALG_DOWNLOAD_CONCURRENCY=1 WALG_DOWNLOAD_FILE_RETRIES=0 timeout -k 3s 30s wal-g backup-fetch /tmp/wrong-key LATEST 2>&1) || status=$?
if (( status == 0 || status == 124 || status == 137 )) || \
    ! grep -Eiq 'corrupted chunk|decrypt|authentication failed|corrupted libsodium' <<<"$failure"; then
    echo "Expected a libsodium decryption failure, got exit status $status" >&2
    tail -n 10 <<<"$failure" >&2
    exit 1
fi
echo "Verified that the backup requires its encryption key"
sql 'insert into probe select n, md5(n::text) from generate_series(10001,20000) n'
segment=$(sql 'select pg_walfile_name(pg_current_wal_insert_lsn())')
sql 'select pg_switch_wal()'
archived() { [[ $(sql "select last_archived_wal >= '$segment' from pg_stat_archiver") == t ]]; }
wait_for 90 archived
echo "Archived $segment"
db envdir "$envdir" env WALG_DOWNLOAD_FILE_RETRIES=1 timeout 60s wal-g wal-fetch "$segment" /tmp/fetched-wal
db test -s /tmp/fetched-wal
dc up -d --no-deps candidate legacy
export NEW_URL="http://$(dc port db 9351)/metrics"
export OLD_URL="http://$(dc port db 9352)/metrics"
python3 -u check.py

#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
image=${1:?supply an image name}
tmp=$(mktemp -d)
container=
cleanup() {
    if [[ -n "$container" ]]; then
        if [[ "$1" != 0 ]]; then docker logs "$container" >&2 || true; fi
        docker rm -f "$container" >/dev/null || true
    fi
    rm -rf "$tmp"
}
trap 'cleanup $?' EXIT
chmod 755 "$tmp"
mock="$PWD/mock-wal-g:/usr/local/bin/wal-g:ro"

# Exercise the real CLI and local storage with no database or cloud credentials.
docker run --rm --network none -e WALG_ENV_DIR= --entrypoint sh "$image" -ec '
    test "$(id -u)" != 0
    test "$(id -un)" = exporter
    test -s /etc/ssl/certs/ca-certificates.crt
    wal-g --version
    export WALG_FILE_PREFIX=/tmp/archive
    mkdir "$WALG_FILE_PREFIX"
    wal-g-timeout st check read
'

# An empty volume must not start a permanently misconfigured exporter.
if docker run --rm --network none -e WALG_ENV_WAIT_SECONDS=0 \
    -v "$tmp:/run/etc/wal-e.d/env:ro" "$image" >"$tmp.log" 2>&1; then
    echo "Missing envdir was accepted" >&2
    exit 1
fi
grep -q 'Timed out waiting' "$tmp.log"
rm -f "$tmp.log"

# Populate the envdir after startup, as Spilo does. A missing WAL segment
# must produce a failed integrity metric even though storage is accessible.
container=$(docker run -d -p 127.0.0.1::9351 -e PGHOST=127.0.0.1 \
    -v "$tmp:/run/etc/wal-e.d/env:ro" -v "$mock" "$image" \
    -backup-list.scrape-interval=2s -wal-verify.scrape-interval=2s)
sleep 1
printf '/tmp/archive\n' >"$tmp/WALG_FILE_PREFIX"
chmod 644 "$tmp/WALG_FILE_PREFIX"
address=$(docker port "$container" 9351/tcp)
for attempt in {1..25}; do
    metrics=$(curl -fs --max-time 2 "http://$address/metrics" || true)
    if grep -q '^walg_wal_verify_status{operation="integrity"} 0$' <<<"$metrics"; then break; fi
    sleep 1
done
grep -q '^walg_storage_up 1$' <<<"$metrics"
grep -q '^walg_backups{backup_type="full"} 1$' <<<"$metrics"
grep -q '^walg_wal_verify_status{operation="integrity"} 0$' <<<"$metrics"
grep -q '^walg_wal_integrity_status{.*timeline_id="1".*} 0$' <<<"$metrics"
grep -q '^walg_scrape_errors_total 0$' <<<"$metrics"

# Spilo can finish writing its encryption settings after the first poll.
# The same exporter must recover on a later check without a restart.
started=$(docker inspect -f '{{.State.StartedAt}}' "$container")
printf 'test-key\n' >"$tmp/WALG_LIBSODIUM_KEY"
printf 'hex\n' >"$tmp/WALG_LIBSODIUM_KEY_TRANSFORM"
chmod 644 "$tmp/WALG_LIBSODIUM_KEY" "$tmp/WALG_LIBSODIUM_KEY_TRANSFORM"
for attempt in {1..20}; do
    metrics=$(curl -fs --max-time 2 "http://$address/metrics" || true)
    if grep -q '^walg_wal_verify_status{operation="integrity"} 1$' <<<"$metrics"; then break; fi
    sleep 1
done
grep -q '^walg_wal_verify_status{operation="integrity"} 1$' <<<"$metrics"
grep -q '^walg_wal_integrity_status{.*timeline_id="1".*} 1$' <<<"$metrics"
grep -q '^walg_scrape_errors_total 0$' <<<"$metrics"
test "$started" = "$(docker inspect -f '{{.State.StartedAt}}' "$container")"
echo "Verified recovery after late Spilo encryption settings"

# A hung probe should return GNU timeout's exit status well before the mock exits.
status=0
docker run --rm --network none -v "$mock" -e WALG_ENV_DIR= -e HANG=yes \
    -e WALG_FILE_PREFIX=/tmp/archive -e PGHOST=127.0.0.1 \
    --entrypoint wal-g-timeout "$image" st check read || status=$?
test "$status" -eq 124
echo "Image smoke tests passed"

# swpt-wal-g-exporter

Container image for the [official WAL-G PostgreSQL Prometheus exporter](https://github.com/wal-g/wal-g/tree/v3.0.10/cmd/pg/exporter), compatible with Spilo.
The image includes the unmodified Go exporter and PostgreSQL WAL-G CLI from **v3.0.10**.
The exporter serves cached metrics on `:9351/metrics`. It does not schedule backups.

## Build and test

Run on a native Linux amd64 or arm64 Docker host with Bash and curl.

```sh
docker build -t swpt-wal-g-exporter:local .
bash tests/smoke.sh swpt-wal-g-exporter:local
```

The build verifies the pinned upstream archives and runs WAL-G's exporter integration tests.
The smoke tests exercise the real CLI against local file storage, then use a mock CLI for
delayed Spilo setup, recovery from missing encryption settings, a WAL gap and a stalled storage probe. No production credentials are needed.

### Spilo integration test

On Linux amd64 with Docker Compose v2, cgroup v2, Python 3 and OpenSSL, run the
same test that gates multi-platform publishing in GitHub Actions:

```sh
bash tests/spilo/run.sh swpt-wal-g-exporter:local
```

The test creates a disposable Compose project with fresh database credentials,
a private test key and a TLS certificate for MinIO. It needs no production
secrets. Spilo 17 (4.0-p2) runs Patroni and supplies the shared `/run/etc`
volume. Both exporters use the database's network namespace and bind their
metrics ports to loopback on the Docker host. The test removes the project
and its data volumes on exit.

* Wait for Spilo's initial backup, load test data and run its own backup script.
  Fetch the full backup with the correct libsodium key and reject a wrong key.
  Generate more data, force a WAL switch and fetch the archived segment.
* Check the official exporter's WAL integrity and timeline status. Compare its
  full backup count and latest start time with the legacy 0.3.1 exporter.
* Compare container CPU and memory over one minute and sample idle PostgreSQL
  transactions. Both exporters use **accelerated five-second intervals**. These
  measurements include subprocesses and describe the CI workload only. The
  legacy exporter sleeps after each cycle, so the exact cycle counts can differ.
* Stop MinIO, require the storage probe to fail, restart it, then create and
  discover another backup. Check for idle transactions with the new exporter alone.

This checks retrieval and decryption. Starting a separate PostgreSQL server
from the fetched files and replaying WAL remains a separate restore drill.

## Run with Spilo

Mount Spilo's WAL-G environment directory read-only at `/run/etc/wal-e.d/env`.
The entrypoint waits up to 180 seconds for a readable, nonempty `WALG_*_PREFIX`
or `WALE_*_PREFIX` file. Set
`WALG_ENV_DIR` to change the path or set it to the empty string to pass
WAL-G settings directly. Set `WALG_ENV_WAIT_SECONDS` to change the wait.
The wrapper loads the directory with `envdir` for every WAL-G command. If Spilo
writes the encryption key after the prefix, the first check may fail. Subsequent
polls pick up the completed configuration without restarting the sidecar.
The parent exporter process does not need to hold the encryption key.

* Supply libpq connection variables for WAL verification, including `PGHOST`,
  `PGPORT`, `PGUSER` and credentials from a Secret. Mount any required CA files.
* Keep the default `exporter` user (`65532:65532`). WAL-G needs a matching
  `/etc/passwd` entry. Use a shared group for read access to Spilo files and
  keep credentials private.
* Use a primary instance or filter results by primary in Prometheus. The exporter
  does not implement Patroni leader election or gate collection on the pod role.
* Use a writable `/tmp` if the root filesystem is read-only.

| Check | Default interval | Override flag | Command timeout |
| --- | --- | --- | --- |
| Backup list | 10m | `-backup-list.scrape-interval` | 60s |
| WAL integrity and timeline | 5m | `-wal-verify.scrape-interval` | 60s |
| Storage read access | 5m | `-storage-check.scrape-interval` | 7s |

Pass flags as container arguments, e.g. `-backup-list.scrape-interval=15m`.
Use positive durations. The wrapper sends SIGTERM at the deadline and SIGKILL
two seconds later if needed. The storage deadline fits inside the upstream 10s limit.
The wrapper path is fixed to keep deadlines in effect.

## Monitoring

Update alerts before switching from the Python exporter. Metric names and labels differ.
Use the latest `walg_backup_finish_timestamp` for completed backup age, and handle
zero backups separately with `walg_backups{backup_type="full"}`. Monitor
`walg_wal_verify_status{operation="integrity"}` (1 OK, 0 failure, 2 warning, -1 unknown)
and `walg_wal_integrity_status` (0 indicates a gap on a timeline).
Watch `walg_storage_up` and increases in `walg_errors_total` too. A successful
Prometheus scrape can return previous values after a failed command.

## Publishing

Pull requests and manual workflow runs build and test both architectures.
Pushes to `main` and `v*` tags also publish tested platform images and a combined
manifest to `ghcr.io/swaptacular/swpt-wal-g-exporter:sha-<full-commit-sha>`.
A version tag push also publishes the matching image tag. The workflow uses
GitHub's built-in token. The publish job summary gives the immutable digest.
New GHCR packages may require package visibility or pull permissions to be configured
before a cluster can pull them.

When upgrading WAL-G, update the source commit, release URL and all three SHA-256
checksums in the Dockerfile together. Review upstream metrics and run both architecture
tests before deploying. The MIT license here covers the packaging. WAL-G retains
its [upstream license](https://github.com/wal-g/wal-g/tree/v3.0.10).

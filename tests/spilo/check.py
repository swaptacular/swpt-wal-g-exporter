"""Check real Prometheus responses, PostgreSQL sessions and cgroup v2 counters."""
import os
import pathlib
import re
import subprocess
import time
import urllib.error
import urllib.request


def command(*args):
    return subprocess.check_output(args, text=True).strip()


def compose(*args):
    return command("docker", "compose", "-f", "compose.yaml", *args)


def metrics(service="candidate"):
    url = os.environ["NEW_URL" if service == "candidate" else "OLD_URL"]
    with urllib.request.urlopen(url, timeout=3) as response:
        return {key: float(value) for key, value in re.findall(
            r'^(walg_\w+(?:\{.*\})?) ([^\s]+)', response.read().decode(), re.M)}


def wait_for(predicate, seconds=100, service="candidate"):
    deadline = time.monotonic() + seconds
    last = None
    while time.monotonic() < deadline:
        try:
            last = metrics(service)
            if predicate(last):
                return last
        except (urllib.error.URLError, OSError) as exc:
            last = exc
        time.sleep(2)
    raise RuntimeError(f"{service} did not reach expected state: {last}")


def sql(query):
    return compose("exec", "-T", "-u", "postgres", "db", "psql",
                   "-XAt", "-d", "postgres", "-c", query)


def healthy(m):
    return (m.get("walg_storage_up") == 1
            and m.get('walg_backups{backup_type="full"}', 0) >= 2
            and m.get('walg_wal_verify_status{operation="integrity"}') == 1
            and m.get('walg_wal_verify_status{operation="timeline"}') == 1
            and any(k.startswith("walg_wal_integrity_status{") for k in m)
            and all(v == 1 for k, v in m.items() if k.startswith("walg_wal_integrity_status{")))


def cgroup(service):
    cid = compose("ps", "-q", service)
    pid = command("docker", "inspect", "-f", "{{.State.Pid}}", cid)
    path = pathlib.Path(f"/proc/{pid}/cgroup").read_text().strip().split("0::")[-1]
    assert cid in path, f"Expected a dedicated cgroup v2 directory, got {path}"
    return pathlib.Path("/sys/fs/cgroup") / path.lstrip("/")


def counter(path, key):
    return int(dict(line.split() for line in path.read_text().splitlines())[key])


def compare(duration=60):
    groups = {name: cgroup(name) for name in ("candidate", "legacy")}
    start = time.monotonic()
    cpu = {name: counter(group / "cpu.stat", "usage_usec") for name, group in groups.items()}
    memory = {name: [] for name in groups}
    sessions = []
    while time.monotonic() - start < duration:
        for name, group in groups.items():
            current = int((group / "memory.current").read_text())
            inactive = counter(group / "memory.stat", "inactive_file")
            memory[name].append((current - inactive) / 2**20)
        sessions.append(sql("select application_name from pg_stat_activity "
                            "where state = 'idle in transaction' and datname = 'postgres'"))
        time.sleep(0.75)
    elapsed = time.monotonic() - start
    for name, group in groups.items():
        usage = counter(group / "cpu.stat", "usage_usec") - cpu[name]
        mem = memory[name]
        print(f"{name}: {elapsed:.1f}s, mean CPU {usage / elapsed / 1000:.2f}m, "
              f"working set mean {sum(mem)/len(mem):.2f} MiB, sampled max {max(mem):.2f} MiB, "
              f"idle-in-transaction samples {sum(name in x for x in sessions)}/{len(sessions)}")
    assert not any("candidate" in s for s in sessions), "candidate left a transaction open"


def main():
    m = wait_for(healthy)
    old = wait_for(lambda x: x.get("walg_basebackup_count", 0) >= 2, service="legacy")
    count = m['walg_backups{backup_type="full"}']
    print("Backups:", count, "legacy:", old["walg_basebackup_count"])
    assert count == old["walg_basebackup_count"]
    newest = max(v for k, v in m.items() if k.startswith("walg_backup_start_timestamp{"))
    assert abs(newest - old["walg_newest_basebackup"]) < 2
    print("Backup timestamp, WAL integrity and timeline verified")
    compare()
    compose("stop", "-t", "5", "legacy")
    # Keep collecting across an outage and require a new successful storage probe.
    compose("stop", "-t", "5", "minio")
    wait_for(lambda x: x.get("walg_storage_up") == 0, seconds=180)
    print("MinIO outage detected")
    compose("start", "minio")
    wait_for(healthy, seconds=180)
    # Requiring a new backup prevents stale success metrics from passing the test.
    compose("exec", "-T", "-u", "postgres", "db", "envdir", "/run/etc/wal-e.d/env",
            "bash", "-ec", '/scripts/postgres_backup.sh "$PGDATA"')
    wait_for(lambda x: healthy(x) and x['walg_backups{backup_type="full"}'] > count)
    print("MinIO recovery and discovery of a new backup verified")
    for _ in range(12):
        assert sql("select count(*) from pg_stat_activity where datname = 'postgres' "
                   "and state = 'idle in transaction'") == "0"
        time.sleep(1)
    print("No idle transactions after recovery with the candidate alone")


if __name__ == "__main__":
    main()

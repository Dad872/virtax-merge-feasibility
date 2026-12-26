"""Managed, local-only Redis and PostgreSQL workloads for the live join."""
import hashlib
import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import time

DATA = Path("/srv/pgdata")
PG = "/usr/lib/postgresql/15/bin/postgres"
PGSOCK = "/run/pg-join"
CONTROL = "/run/pg-join/control.sock"
REDIS = "/run/redis-join/redis.sock"
NULL = subprocess.DEVNULL
TRIAL = int(os.environ.get("DB_TRIAL", "0"))
ROWS = {0: 7, 1: 5, 2: 11, 3: 13}[TRIAL]
KEY = f"live:{TRIAL}"
LATE_KEY = "during-export"


def digest(*fields):
    return hashlib.sha256(json.dumps(fields).encode()).hexdigest()


def redis(*args):
    return subprocess.check_output(
        ["redis-cli", "--raw", "-s", REDIS, *args], timeout=4, text=True
    ).strip()


def pg_connect():
    import psycopg2
    return psycopg2.connect(host=PGSOCK, user="postgres", dbname="postgres", connect_timeout=3)


def visible_rows():
    connection = pg_connect()
    try:
        with connection.cursor() as cur:
            cur.execute("SELECT count(*) FROM work")
            return cur.fetchone()[0]
    finally:
        connection.close()


def launch_redis(seed):
    command = [
        "setpriv", "--reuid=redis", "--regid=redis", "--init-groups",
        "redis-server", "--port", "0", "--unixsocket", REDIS,
        "--unixsocketperm", "700", "--daemonize", "no", "--save", "",
        "--appendonly", "no", "--dir", "/srv/redis-join", "--logfile", "",
    ]
    process = subprocess.Popen(command, stdin=NULL, stdout=NULL, stderr=NULL, start_new_session=True)
    for _ in range(60):
        if process.poll() is not None:
            raise RuntimeError("Redis exited")
        if Path(REDIS).exists():
            break
        time.sleep(.1)
    else:
        raise RuntimeError("Redis socket unavailable")
    if redis("SET", KEY, seed) != "OK" or redis("RPUSH", "queue", "one", "two", "three") != "3":
        raise RuntimeError("Redis load failed")
    if redis("SET", "counter", str(40 + TRIAL)) != "OK":
        raise RuntimeError("Redis counter unavailable")


def redis_state(challenge):
    info = {}
    for line in redis("INFO").splitlines():
        if ":" in line:
            key, value = line.split(":", 1)
            info[key] = value
    if redis("CONFIG", "GET", "appendonly").splitlines() != ["appendonly", "no"]:
        raise RuntimeError("Redis AOF enabled")
    if redis("CONFIG", "GET", "save").strip() != "save":
        raise RuntimeError("Redis snapshots enabled")
    if any(Path("/srv/redis-join").iterdir()):
        raise RuntimeError("unexpected Redis persistence files")
    value = redis("GET", KEY)
    items = redis("LRANGE", "queue", "0", "-1").splitlines()
    if len(value) != 64 or items != ["one", "two", "three"]:
        raise RuntimeError("Redis data mismatch")
    counter = int(redis("GET", "counter"))
    if counter != 40 + TRIAL:
        raise RuntimeError("Redis counter changed")
    keys = sorted(redis("KEYS", "*").splitlines())
    if set(keys) - {KEY, "queue", "counter", LATE_KEY}:
        raise RuntimeError("unmanaged Redis key")
    late = redis("GET", LATE_KEY)
    if late and late != "landed":
        raise RuntimeError("unexpected late value")
    # Observe the server command count without changing any data keys.
    print(info["process_id"], digest(challenge, info["run_id"], keys, value, items, counter, late),
          int(info["total_commands_processed"]))
    print(f"Redis: {len(keys)} keys, late_write={int(bool(late))}, persistence disabled", file=sys.stderr)


def serve_postgres():
    seed = sys.stdin.buffer.read(32).hex()
    if len(seed) != 64:
        raise ValueError("missing test input")
    with open(os.devnull, "rb") as empty:
        os.dup2(empty.fileno(), 0)
    server = subprocess.Popen([
        "setpriv", "--reuid=postgres", "--regid=postgres", "--init-groups", PG,
        "-D", str(DATA), "-k", PGSOCK, "-c", "listen_addresses=",
        "-c", "shared_buffers=16MB", "-c", "max_connections=12",
        "-c", "autovacuum=off", "-c", "checkpoint_timeout=1h",
        "-c", "jit=off", "-c", "dynamic_shared_memory_type=sysv",
    ], stdin=NULL, stdout=NULL, stderr=NULL)
    for _ in range(80):
        if server.poll() is not None:
            raise RuntimeError("PostgreSQL exited")
        try:
            connection = pg_connect()
            break
        except Exception:
            time.sleep(.1)
    else:
        raise RuntimeError("PostgreSQL socket unavailable")
    cursor = connection.cursor()
    cursor.execute("CREATE TABLE work (n int PRIMARY KEY, value text)")
    connection.commit()
    connection.autocommit = True
    cursor.execute("CHECKPOINT")
    connection.autocommit = False
    cursor.execute("INSERT INTO work SELECT i, %s || i FROM generate_series(1, %s) i", (seed, ROWS))
    counter = 0
    with socket.socket(socket.AF_UNIX) as control:
        control.bind(CONTROL)
        control.listen()
        while True:
            conn, _ = control.accept()
            with conn:
                request = conn.recv(128).decode()
                if request == "commit":
                    connection.commit()
                    conn.sendall(b"committed")
                    continue
                cursor.execute("SELECT pg_backend_pid(), txid_current(), count(*), "
                               "string_agg(value, ',' ORDER BY n) FROM work")
                backend, txid, count, values = cursor.fetchone()
                if count != ROWS:
                    raise RuntimeError("transaction rows lost")
                counter += 1
                reply = [backend, txid, count, digest(request, values), counter]
                conn.sendall(json.dumps(reply).encode())


def talk(request):
    with socket.socket(socket.AF_UNIX) as control:
        control.settimeout(5)
        control.connect(CONTROL)
        control.sendall(request.encode())
        return control.recv(1024).decode()


def launch_postgres(seed):
    # The supervisor and both ends of the local database session belong to the
    # same process tree. Its IPC namespace does not include the guest's init.
    process = subprocess.Popen(
        ["unshare", "--ipc", "--fork", "--kill-child", sys.executable, __file__, "serve"],
        stdin=subprocess.PIPE, stdout=NULL, stderr=NULL, start_new_session=True)
    process.stdin.write(bytes.fromhex(seed))
    process.stdin.close()
    for _ in range(100):
        if process.poll() is not None:
            raise RuntimeError("transaction supervisor exited")
        if Path(CONTROL).exists():
            break
        time.sleep(.1)
    else:
        raise RuntimeError("transaction control socket unavailable")
    Path("/run/pg-join.pid").write_text(str(process.pid))


def postgres_state(challenge):
    backend, txid, rows, proof, counter = json.loads(talk(challenge))
    if rows != ROWS or visible_rows() != 0:
        raise RuntimeError("transaction isolation mismatch")
    root = int(Path("/run/pg-join.pid").read_text())
    print(root, digest(backend, txid, proof), counter)
    print(f"PostgreSQL backend={backend} txid={txid} session_rows={ROWS} independent_rows=0", file=sys.stderr)


def main():
    command = sys.argv[1]
    if command == "serve":
        serve_postgres()
    elif command == "launch":
        seed = sys.stdin.buffer.read(32)
        if len(seed) != 32:
            raise ValueError("missing test input")
        {"left": launch_redis, "right": launch_postgres}[sys.argv[2]](seed.hex())
    elif command == "ask":
        {"left": redis_state, "right": postgres_state}[sys.argv[2]](sys.argv[3])
    elif command == "commit":
        if talk("commit") != "committed" or visible_rows() != ROWS:
            raise RuntimeError("commit not visible")
        print(f"Committed {ROWS} rows on the candidate")
    else:
        raise ValueError("unsupported application command")


if __name__ == "__main__":
    main()

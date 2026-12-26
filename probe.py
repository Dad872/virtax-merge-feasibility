"""A local-only process with a memory-only nonce and an advancing counter."""
import hashlib
import hmac
import os
import secrets
import socket
import subprocess
import sys

path = "/run/merge-" + sys.argv[1] + ".sock"
if sys.argv[2] == "launch":
    # Feed the child through a pipe, keeping the seed out of argv and files.
    seed = sys.stdin.buffer.read(32)
    if len(seed) != 32:
        raise SystemExit("missing independent seed")
    process = subprocess.Popen(
        [sys.executable, __file__, sys.argv[1], "serve"],
        stdin=subprocess.PIPE, stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL, start_new_session=True,
    )
    process.stdin.write(seed)
    process.stdin.close()
elif sys.argv[2] == "serve":
    seed = sys.stdin.buffer.read(32)
    if len(seed) != 32:
        raise SystemExit("missing independent seed")
    nonce = hashlib.sha256(seed + secrets.token_bytes(32)).digest()
    del seed
    with open(os.devnull, "rb") as empty:
        os.dup2(empty.fileno(), 0)
    counter = 0
    with socket.socket(socket.AF_UNIX) as server:
        server.bind(path)
        server.listen()
        server.settimeout(0.05)
        while True:
            counter += 1
            try:
                conn, _ = server.accept()
            except socket.timeout:
                continue
            with conn:
                proof = hmac.new(nonce, conn.recv(128), hashlib.sha256).hexdigest()
                conn.sendall(f"{os.getpid()} {proof} {counter}\n".encode())
else:
    with socket.socket(socket.AF_UNIX) as client:
        client.settimeout(3)
        client.connect(path)
        client.sendall(sys.argv[3].encode())
        print(client.recv(256).decode().strip())

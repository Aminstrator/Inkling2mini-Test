#!/usr/bin/env python3
"""
ssh_deploy.py — paramiko-based remote deployment runner (used from the sandbox).

No OpenSSH client exists in this sandbox and no root to install one; paramiko
provides SSH exec + SFTP, which covers command execution and file transfer
(scp/rsync equivalents). Outbound SSH verified working (banner handshake OK).

Usage:
  python3 ssh_deploy.py --target "user@host[:port]" [--key PATH] upload
  python3 ssh_deploy.py --target "user@host[:port]" [--key PATH] exec "bash /workspace/ciru/ciru-deploy/preflight_check.sh"
  python3 ssh_deploy.py --target "user@host[:port]" [--key PATH] deploy    # upload package + run full sequence
  python3 ssh_deploy.py --target "user@host[:port]" [--key PATH] fetch <remote_path> <local_path>
"""
import argparse
import os
import stat as statmod
import sys
import time

import paramiko

DEFAULT_KEY = "/home/z/my-project/.ssh/ciru_ecohash_ed25519"
LOCAL_PKG_DIR = "/home/z/my-project/download/ciru-inkling2-ecohash"
REMOTE_PKG_DIR = "/workspace/ciru/ciru-deploy"
DEPLOY_SEQUENCE = [
    ("preflight", "bash preflight_check.sh"),
    ("setup", "bash setup_environment.sh"),
    ("download", "bash download_models.sh"),
    ("prepare", "bash prepare_ciru.sh"),
]


def parse_target(t: str):
    creds, _, port = t.rpartition(":")
    user, _, host = creds.partition("@")
    if not host:
        user, host = "", t
    return user or "root", host, int(port or 22)


def connect(args):
    user, host, port = parse_target(args.target)
    key_path = args.key or DEFAULT_KEY
    print(f"[ssh] connecting {user}@{host}:{port} with key {key_path}")
    client = paramiko.SSHClient()
    client.set_missing_host_key_policy(paramiko.AutoAddPolicy())
    pkey = paramiko.Ed25519Key.from_private_key_file(key_path)
    client.connect(host, port=port, username=user, pkey=pkey,
                   timeout=30, banner_timeout=30, auth_timeout=30)
    print("[ssh] connected")
    return client


def sftp_upload_dir(sftp, local_dir, remote_dir):
    _mkdirs(sftp, remote_dir)
    for root, dirs, files in os.walk(local_dir):
        rel = os.path.relpath(root, local_dir)
        rdir = remote_dir if rel == "." else f"{remote_dir}/{rel.replace(os.sep, '/')}"
        _mkdirs(sftp, rdir)
        for f in files:
            lp, rp = os.path.join(root, f), f"{rdir}/{f}"
            size = os.path.getsize(lp)
            t0 = time.time()
            sftp.put(lp, rp)
            dt = time.time() - t0
            print(f"  up {rp}  ({size/1e6:.2f} MB, {dt:.1f}s)" if size > 1e5 else f"  up {rp}")
    print(f"[sftp] package uploaded -> {remote_dir}")


def _mkdirs(sftp, path):
    parts = path.strip("/").split("/")
    cur = ""
    for p in parts:
        cur += "/" + p
        try:
            sftp.stat(cur)
        except FileNotFoundError:
            sftp.mkdir(cur)


def run(client, cmd, timeout=3600):
    print(f"[exec] {cmd}")
    transport = client.get_transport()
    chan = transport.open_session()
    chan.settimeout(timeout)
    chan.exec_command(cmd)
    out, err = b"", b""
    while True:
        while chan.recv_ready():
            data = chan.recv(4096)
            sys.stdout.write(data.decode(errors="replace"))
            out += data
        while chan.recv_stderr_ready():
            data = chan.recv_stderr(4096)
            sys.stdout.write(data.decode(errors="replace"))
            err += data
        if chan.exit_status_ready() and not chan.recv_ready() and not chan.recv_stderr_ready():
            break
        time.sleep(0.1)
    code = chan.recv_exit_status()
    print(f"[exec] exit={code}")
    return code, out.decode(errors="replace")


def fetch(client, remote, local):
    sftp = client.open_sftp()
    sftp.get(remote, local)
    print(f"[sftp] fetched {remote} -> {local}")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--target", required=True, help="user@host[:port] (as given by EcoHash)")
    ap.add_argument("--key", default=None, help=f"private key path (default {DEFAULT_KEY})")
    ap.add_argument("--remote-dir", default=REMOTE_PKG_DIR)
    ap.add_argument("action", choices=["upload", "exec", "deploy", "fetch"])
    ap.add_argument("extra", nargs="*", default=[])
    args = ap.parse_args()

    client = connect(args)
    try:
        if args.action == "upload":
            sftp_upload_dir(client.open_sftp(), LOCAL_PKG_DIR, args.remote_dir)
        elif args.action == "exec":
            code, _ = run(client, " ".join(args.extra) or "true")
            sys.exit(code)
        elif args.action == "fetch":
            fetch(client, args.extra[0], args.extra[1])
        elif args.action == "deploy":
            sftp_upload_dir(client.open_sftp(), LOCAL_PKG_DIR, args.remote_dir)
            failures = []
            for name, cmd in DEPLOY_SEQUENCE:
                code, _ = run(client, f"cd {args.remote_dir} && {cmd}")
                if code != 0:
                    failures.append((name, code))
                    print(f"[deploy] stage '{name}' failed with exit {code} — stopping for diagnosis.")
                    break
            if not failures:
                print("[deploy] preparation complete. Launch stage is deliberately manual:")
                print(f"    cd {args.remote_dir} && nohup bash launch_512k.sh > launch.out 2>&1 &")
                print("  then run verify: cd", args.remote_dir, "&& bash verify_server.sh")
                print("  then benchmark: cd", args.remote_dir, "&& bash benchmark_512k.sh")
            sys.exit(1 if failures else 0)
    finally:
        client.close()


if __name__ == "__main__":
    main()

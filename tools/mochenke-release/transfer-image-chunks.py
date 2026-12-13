#!/usr/bin/env python3
"""Resumable chunk transfer of a compressed Docker image archive."""

from __future__ import annotations

import argparse
import hashlib
import json
import subprocess
import tempfile
from pathlib import Path


def run(command: list[str], *, input_bytes: bytes | None = None, timeout: int | None = None) -> subprocess.CompletedProcess[bytes]:
    return subprocess.run(command, input=input_bytes, capture_output=True, timeout=timeout)


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def remote_ssh(args: argparse.Namespace, script: str) -> subprocess.CompletedProcess[bytes]:
    return run(
        [
            "ssh",
            "-o",
            "BatchMode=yes",
            "-o",
            "ConnectTimeout=15",
            "-o",
            "ServerAliveInterval=30",
            "-o",
            "ServerAliveCountMax=6",
            "-i",
            args.ssh_key,
            args.ssh_target,
            script,
        ]
    )


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--archive", required=True)
    parser.add_argument("--ssh-key", required=True)
    parser.add_argument("--ssh-target", required=True)
    parser.add_argument("--remote-dir", default="/root/mochenke-r17-image-transfer")
    parser.add_argument("--chunk-mib", type=int, default=4)
    args = parser.parse_args()

    archive = Path(args.archive)
    if not archive.is_file():
        raise RuntimeError(f"archive not found: {archive}")
    archive_hash = sha256_file(archive)
    archive_size = archive.stat().st_size
    chunk_size = args.chunk_mib * 1024 * 1024
    chunks_dir = Path(tempfile.mkdtemp(prefix="mochenke-image-chunks-"))
    chunk_count = (archive_size + chunk_size - 1) // chunk_size
    chunks: list[Path] = []
    with archive.open("rb") as source:
        for index in range(chunk_count):
            chunk = chunks_dir / f"chunk-{index:04d}"
            with chunk.open("wb") as output:
                remaining = chunk_size
                while remaining > 0:
                    data = source.read(min(1024 * 1024, remaining))
                    if not data:
                        break
                    output.write(data)
                    remaining -= len(data)
            chunks.append(chunk)

    make_dir = remote_ssh(args, f"install -d -m 700 {args.remote_dir} {args.remote_dir}/chunks")
    if make_dir.returncode != 0:
        raise RuntimeError(make_dir.stderr.decode(errors="replace"))

    for index, chunk in enumerate(chunks):
        local_hash = sha256_file(chunk)
        remote_path = f"{args.remote_dir}/chunks/chunk-{index:04d}"
        remote_hash = remote_ssh(args, f"sha256sum {remote_path} 2>/dev/null | awk '{{print $1}}'")
        if remote_hash.returncode == 0 and remote_hash.stdout.decode().strip() == local_hash:
            print(f"chunk {index + 1}/{chunk_count} already verified", flush=True)
            continue
        for attempt in range(1, 4):
            copy = run(
                [
                    "scp",
                    "-q",
                    "-o",
                    "BatchMode=yes",
                    "-o",
                    "ConnectTimeout=15",
                    "-o",
                    "ServerAliveInterval=30",
                    "-o",
                    "ServerAliveCountMax=6",
                    "-i",
                    args.ssh_key,
                    str(chunk),
                    f"{args.ssh_target}:{remote_path}",
                ],
                timeout=900,
            )
            if copy.returncode != 0:
                print(f"chunk {index + 1}/{chunk_count} attempt {attempt} failed; retrying", flush=True)
                continue
            verify = remote_ssh(args, f"sha256sum {remote_path} | awk '{{print $1}}'")
            if verify.returncode == 0 and verify.stdout.decode().strip() == local_hash:
                print(f"chunk {index + 1}/{chunk_count} verified", flush=True)
                break
        else:
            raise RuntimeError(f"failed to transfer chunk {index}")

    assemble_script = (
        "set -eu; "
        f"cd {args.remote_dir}; "
        "cat chunks/chunk-* > image.tar.gz; "
        f"actual=$(sha256sum image.tar.gz | awk '{{print $1}}'); "
        f"test \"$actual\" = \"{archive_hash}\"; "
        f"test \"$(stat -c %s image.tar.gz)\" = \"{archive_size}\"; "
        "docker load < image.tar.gz"
    )
    assemble = remote_ssh(args, assemble_script)
    if assemble.returncode != 0:
        raise RuntimeError(
            json.dumps(
                {
                    "status": "failed",
                    "remote_stdout": assemble.stdout.decode(errors="replace")[-1000:],
                    "remote_stderr": assemble.stderr.decode(errors="replace")[-1000:],
                }
            )
        )

    cleanup = remote_ssh(
        args,
        f"cd {args.remote_dir}; rm -f image.tar.gz; rm -rf chunks",
    )
    if cleanup.returncode != 0:
        raise RuntimeError("image loaded but remote temporary chunk cleanup failed")
    print(
        json.dumps(
            {
                "status": "passed",
                "archive_size": archive_size,
                "archive_sha256": archive_hash,
                "chunks": chunk_count,
                "remote_result": assemble.stdout.decode(errors="replace")[-1000:],
            },
            ensure_ascii=False,
        )
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

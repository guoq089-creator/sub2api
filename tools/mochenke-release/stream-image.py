#!/usr/bin/env python3
"""Stream a local Docker image to a remote Docker daemon without a tar file."""

from __future__ import annotations

import argparse
import gzip
import hashlib
import json
import subprocess
import sys


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--image", required=True)
    parser.add_argument("--ssh-key", required=True)
    parser.add_argument("--ssh-target", required=True)
    args = parser.parse_args()

    save = subprocess.Popen(
        ["docker", "save", args.image],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    load = subprocess.Popen(
        [
            "ssh",
            "-o",
            "BatchMode=yes",
            "-o",
            "ConnectTimeout=15",
            "-i",
            args.ssh_key,
            args.ssh_target,
            "docker load",
        ],
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    assert save.stdout is not None
    assert save.stderr is not None
    assert load.stdin is not None
    assert load.stdout is not None
    assert load.stderr is not None

    digest = hashlib.sha256()
    compressed_bytes = 0
    try:
        with gzip.GzipFile(fileobj=load.stdin, mode="wb", compresslevel=1) as compressor:
            while True:
                chunk = save.stdout.read(1024 * 1024)
                if not chunk:
                    break
                digest.update(chunk)
                compressor.write(chunk)
                compressed_bytes += len(chunk)
        load.stdin.close()
    except BrokenPipeError:
        pass

    save_code = save.wait()
    remote_stdout = load.stdout.read().decode("utf-8", errors="replace").strip()
    remote_stderr = load.stderr.read().decode("utf-8", errors="replace").strip()
    load_code = load.wait()
    if save_code != 0 or load_code != 0:
        print(
            json.dumps(
                {
                    "status": "failed",
                    "docker_save_exit": save_code,
                    "docker_load_exit": load_code,
                    "remote_stdout": remote_stdout[-1000:],
                    "remote_stderr": remote_stderr[-1000:],
                },
                ensure_ascii=False,
            )
        )
        return 1

    print(
        json.dumps(
            {
                "status": "passed",
                "image": args.image,
                "archive_sha256": digest.hexdigest(),
                "uncompressed_bytes": compressed_bytes,
                "remote_result": remote_stdout[-1000:],
            },
            ensure_ascii=False,
        )
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

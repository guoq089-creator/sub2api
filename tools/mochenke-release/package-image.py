#!/usr/bin/env python3
"""Create a deterministic gzip archive of a local Docker image."""

from __future__ import annotations

import argparse
import gzip
import hashlib
import json
import subprocess
from pathlib import Path


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--image", required=True)
    parser.add_argument("--output", required=True)
    args = parser.parse_args()
    output = Path(args.output)
    output.parent.mkdir(parents=True, exist_ok=True)
    temporary = output.with_suffix(output.suffix + ".tmp")

    docker_save = subprocess.Popen(
        ["docker", "save", args.image],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    assert docker_save.stdout is not None
    assert docker_save.stderr is not None
    raw_hash = hashlib.sha256()
    raw_size = 0
    compressed_hash = hashlib.sha256()
    compressed_size = 0
    with temporary.open("w+b") as raw_output:
        with gzip.GzipFile(
            filename="",
            mode="wb",
            compresslevel=1,
            fileobj=raw_output,
            mtime=0,
        ) as compressed:
            while True:
                chunk = docker_save.stdout.read(1024 * 1024)
                if not chunk:
                    break
                raw_hash.update(chunk)
                raw_size += len(chunk)
                compressed.write(chunk)
        raw_output.flush()
        compressed_size = raw_output.tell()
        raw_output.seek(0)
        while True:
            chunk = raw_output.read(1024 * 1024)
            if not chunk:
                break
            compressed_hash.update(chunk)

    code = docker_save.wait()
    if code != 0:
        temporary.unlink(missing_ok=True)
        raise RuntimeError(f"docker save failed with exit {code}: {docker_save.stderr.read().decode(errors='replace')}")
    temporary.replace(output)
    metadata = {
        "image": args.image,
        "archive": str(output),
        "compressed_size": compressed_size,
        "compressed_sha256": compressed_hash.hexdigest(),
        "docker_save_size": raw_size,
        "docker_save_sha256": raw_hash.hexdigest(),
    }
    print(json.dumps(metadata, ensure_ascii=False, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

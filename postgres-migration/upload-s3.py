#!/usr/bin/env python3
import os
import sys

import boto3
from botocore.config import Config


def main() -> int:
    if len(sys.argv) != 3:
        print("usage: upload-s3.py <object-key> <expected-size>", file=sys.stderr)
        return 2

    key, expected_size = sys.argv[1:]
    expected_size = int(expected_size)
    bucket = os.environ["BACKUP_S3_BUCKET"]
    endpoint = os.environ.get("BACKUP_S3_ENDPOINT_URL") or None
    force_path_style = os.environ.get("BACKUP_S3_FORCE_PATH_STYLE", "1") == "1"
    client = boto3.client(
        "s3",
        endpoint_url=endpoint,
        region_name=os.environ.get("BACKUP_S3_REGION", "us-east-1"),
        aws_access_key_id=os.environ["BACKUP_S3_ACCESS_KEY"],
        aws_secret_access_key=os.environ["BACKUP_S3_SECRET_KEY"],
        config=Config(
            signature_version="s3v4",
            s3={
                "addressing_style": (
                    "path" if force_path_style else "virtual"
                )
            }
        ),
    )
    client.upload_fileobj(
        sys.stdin.buffer,
        bucket,
        key,
        ExtraArgs={"ContentType": "application/octet-stream"},
    )
    actual_size = client.head_object(Bucket=bucket, Key=key)["ContentLength"]
    if actual_size != expected_size:
        raise RuntimeError(
            f"uploaded object size mismatch: expected {expected_size}, "
            f"got {actual_size}"
        )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

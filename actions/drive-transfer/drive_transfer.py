#!/usr/bin/env python3
"""Fetch files from Google Drive, or upload to it, with rclone.

Everything comes from environment variables (see action.yml), so no secret is
ever on a command line. The credentials are written to a private temporary
folder that is deleted before this script exits.
"""

import hashlib
import json
import os
import signal
import subprocess
import sys
import tempfile
from contextlib import contextmanager
from pathlib import Path, PurePosixPath

REMOTE = "gd:"
COMMON = ["--drive-skip-gdocs"]


class TransferError(Exception):
    pass


def rclone(config, *args):
    binary = os.environ.get("RCLONE_BIN", "rclone")
    command = [binary, *args, "--config", str(config)]
    if subprocess.run(command, check=False).returncode != 0:
        raise TransferError(f"rclone {args[0]} failed")


def folder_flag(folder_id):
    return f"--drive-root-folder-id={folder_id}"


def safe_destination(base, dest):
    """Join a manifest path to the destination folder without leaving it."""
    parts = PurePosixPath(dest).parts
    if not parts or dest.startswith(("/", "\\")) or ".." in parts or ":" in dest or "\\" in dest:
        raise TransferError(f"dest must be a relative path inside the destination folder: {dest!r}")
    return base.joinpath(*parts)


def read_manifest(path, default_folder, base):
    try:
        data = json.loads(Path(path).read_text(encoding="utf-8"))
    except (OSError, ValueError) as error:
        raise TransferError(f"cannot read the manifest {path}: {error}") from error
    folder = data.get("folder_id") or default_folder
    files = data.get("files")
    if not isinstance(files, list) or not files:
        raise TransferError('the manifest needs a non-empty "files" list')
    entries = []
    for entry in files:
        file_id, name = entry.get("id"), entry.get("name")
        if bool(file_id) == bool(name):
            raise TransferError(f'each file needs exactly one of "id" or "name": {entry}')
        if file_id and not entry.get("dest"):
            raise TransferError(f'a file named by "id" needs a "dest": {entry}')
        if name and not folder:
            raise TransferError(f'a file named by "name" needs a folder id: {name}')
        dest = entry.get("dest") or PurePosixPath(name).name
        entries.append({**entry, "folder": folder, "target": safe_destination(base, dest)})
    return entries


def digest(path, algorithm):
    hasher = hashlib.new(algorithm)
    with open(path, "rb") as handle:
        for block in iter(lambda: handle.read(1 << 20), b""):
            hasher.update(block)
    return hasher.hexdigest()


def mismatch(path, entry):
    """Why the file differs from what the manifest declares, or None."""
    if "size" in entry and path.stat().st_size != entry["size"]:
        return f"size is {path.stat().st_size}, expected {entry['size']}"
    for algorithm in ("md5", "sha256"):
        if algorithm in entry and digest(path, algorithm) != entry[algorithm].lower():
            return f"{algorithm} does not match"
    return None


def already_there(entry):
    target = entry["target"]
    declared = "md5" in entry or "sha256" in entry
    return declared and target.is_file() and mismatch(target, entry) is None


def fetch_entry(transfer, config, entry):
    target = entry["target"]
    if already_there(entry):
        print(f"Already there: {target}")
        return
    target.parent.mkdir(parents=True, exist_ok=True)
    if entry.get("id"):
        transfer(config, "backend", "copyid", REMOTE, entry["id"], str(target), *COMMON)
    else:
        transfer(config, "copyto", REMOTE + entry["name"], str(target), folder_flag(entry["folder"]),
                 "--checksum", *COMMON)
    if not target.is_file():
        raise TransferError(f"nothing was downloaded to {target}")
    problem = mismatch(target, entry)
    if problem:
        target.unlink()
        raise TransferError(f"{target}: {problem}")
    print(f"Fetched: {target} ({target.stat().st_size} bytes)")


def credentials(env, directory):
    """Write the rclone config into `directory` and return its path."""
    lines = ["[gd]", "type = drive", "scope = drive"]
    token = env.get("DT_OAUTH_TOKEN", "").strip()
    account = env.get("DT_SERVICE_ACCOUNT_JSON", "").strip()
    try:
        if token:
            lines.append("token = " + json.dumps(json.loads(token), separators=(",", ":")))
            for key, name in (("client_id", "DT_OAUTH_CLIENT_ID"), ("client_secret", "DT_OAUTH_CLIENT_SECRET")):
                if env.get(name):
                    lines.append(f"{key} = {env[name].strip()}")
        elif account:
            json.loads(account)
            key_file = directory / "service-account.json"
            write_private(key_file, account)
            lines.append(f"service_account_file = {key_file}")
        else:
            raise TransferError("give oauth-token or service-account-json")
    except ValueError:
        # The message must not quote the secret.
        raise TransferError("the credentials are not valid JSON") from None
    config = directory / "rclone.conf"
    write_private(config, "\n".join(lines) + "\n")
    return config


def write_private(path, text):
    descriptor = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(descriptor, "w", encoding="utf-8") as handle:
        handle.write(text)


@contextmanager
def rclone_config(env):
    with tempfile.TemporaryDirectory(dir=env.get("RUNNER_TEMP") or None) as directory:
        yield credentials(env, Path(directory))


def fetch(env, transfer, dry_run):
    base = Path(os.path.expanduser(env.get("DT_DESTINATION") or "."))
    manifest, folder = env.get("DT_MANIFEST"), env.get("DT_FOLDER_ID")
    if manifest:
        entries = read_manifest(manifest, folder, base)
        if dry_run:
            for entry in entries:
                print(f"Would fetch {entry.get('name') or 'id ' + entry['id']} to {entry['target']}")
            return len(entries)
        with rclone_config(env) as config:
            for entry in entries:
                fetch_entry(transfer, config, entry)
        return len(entries)
    if not folder:
        raise TransferError("fetch needs a manifest or a folder-id")
    if dry_run:
        print(f"Would fetch the folder {folder} to {base}")
        return 0
    base.mkdir(parents=True, exist_ok=True)
    with rclone_config(env) as config:
        transfer(config, "copy", REMOTE, str(base), folder_flag(folder), "--checksum", *COMMON)
        transfer(config, "check", REMOTE, str(base), folder_flag(folder), "--one-way", *COMMON)
    return sum(1 for path in base.rglob("*") if path.is_file())


def upload(env, transfer, dry_run):
    source = Path(os.path.expanduser(env.get("DT_SOURCE") or ""))
    folder = env.get("DT_DESTINATION_FOLDER_ID")
    if not env.get("DT_SOURCE") or not folder:
        raise TransferError("upload needs source and destination-folder-id")
    if not source.exists():
        raise TransferError(f"nothing to upload: {source} does not exist")
    files = [source] if source.is_file() else [p for p in source.rglob("*") if p.is_file()]
    if not files:
        raise TransferError(f"nothing to upload: {source} is empty")
    if dry_run:
        for path in files:
            print(f"Would upload {path} ({path.stat().st_size} bytes) to folder {folder}")
        return len(files)
    with rclone_config(env) as config:
        transfer(config, "copy", str(source), REMOTE, folder_flag(folder), "--checksum", *COMMON)
        # Compares size and checksum of every uploaded file with the local one.
        transfer(config, "check", str(source), REMOTE, folder_flag(folder), "--one-way", *COMMON)
    print(f"Uploaded {len(files)} file(s) to folder {folder}")
    return len(files)


def run(env, transfer=rclone):
    mode = env.get("DT_MODE")
    if mode not in ("fetch", "upload"):
        raise TransferError(f"mode must be fetch or upload, not {mode!r}")
    dry_run = env.get("DT_DRY_RUN", "").lower() == "true"
    return (fetch if mode == "fetch" else upload)(env, transfer, dry_run)


def main():
    # A cancelled job sends SIGTERM; exit normally so the credentials are deleted.
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(143))
    try:
        count = run(os.environ)
    except TransferError as error:
        print(f"::error::{error}")
        return 1
    output = os.environ.get("GITHUB_OUTPUT")
    if output:
        with open(output, "a", encoding="utf-8") as handle:
            handle.write(f"files={count}\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())

#!/usr/bin/env python3
"""k2_backup.py

Purpose: Write one encrypted, consistent backup of the K2 volume, or check a decrypted copy
Scope: The k2-backup CronJob (run) and the restore test on an admin's own machine (check)
Overview: "run" copies every SQLite database through SQLite's backup API while the daemon keeps
    writing, runs PRAGMA integrity_check on each copy, and streams the copies plus all other files
    through tar, gzip and age to a .partial file. The file is renamed only when every step has
    succeeded, and old archives are removed only after that. Any error exits non-zero.
    "check" reads a decrypted archive on stdin, extracts it to a private temporary folder, runs
    integrity_check on its databases, lists the main files by name and size only, and deletes the
    folder. With a folder argument it checks that folder and deletes nothing.
Dependencies: Python 3 standard library; the age binary on PATH (run only)
Interfaces: k2_backup.py run | age -d ... | k2_backup.py check | k2_backup.py check DIR. Environment for run: AGE_RECIPIENT (public
    key, required), KEEP (default 14), SOURCE (/data), DEST (/backup), SCRATCH (/scratch)
Related: Dockerfile, ../backup.yaml, ../README.md
"""

import os
import re
import shutil
import sqlite3
import stat
import subprocess
import sys
import tarfile
import tempfile
import time
from datetime import datetime, timezone
from hashlib import sha256
from pathlib import Path

SQLITE_HEADER = b"SQLite format 3\x00"
MAIN_DATABASE = ".k2/k2.db"
MAIN_FILES = [
    MAIN_DATABASE,
    ".k2/daemon.token",
    ".claude/.credentials.json",
    "work/golden-datasets.env",
    "work/golden-rules",
]
# Content that can be downloaded again: these paths, and these folder names at any depth.
SKIP_PATHS = {".cache", ".npm", ".local/share/uv"}
SKIP_NAMES = {".venv", "node_modules", "lost+found"}
SIDECARS = ("-wal", "-shm", "-journal")
ARCHIVE = re.compile(r"k2-\d{8}T\d{6}Z\.tar\.gz\.age")


class BackupError(Exception):
    """A condition that must fail the job."""


def log(message):
    print(message, flush=True)


def walk(root):
    """Yield (relative path, lstat) for everything to back up; unreadable folders raise."""

    def fail(error):
        if not isinstance(error, FileNotFoundError):
            raise error

    for folder, dirs, files in os.walk(root, onerror=fail):
        base = Path(folder).relative_to(root)
        dirs[:] = sorted(
            d for d in dirs if d not in SKIP_NAMES and (base / d).as_posix() not in SKIP_PATHS
        )
        for name in dirs + sorted(files):
            try:
                yield base / name, os.lstat(Path(folder) / name)
            except FileNotFoundError:
                log(f"gone while reading: {base / name}")


def is_sqlite(path):
    with open(path, "rb") as f:
        return f.read(16) == SQLITE_HEADER


def integrity_check(path):
    db = sqlite3.connect(path)
    try:
        rows = [row[0] for row in db.execute("PRAGMA integrity_check")]
    except sqlite3.DatabaseError as error:
        rows = [str(error)]
    finally:
        db.close()
    if rows != ["ok"]:
        raise BackupError(f"integrity_check failed for {path}: {rows[:3]}")


def copy_database(source, target):
    """Copy a database in one read transaction, so a concurrent writer can't tear the copy."""
    wal = Path(f"{source}-wal")

    def attempt(options):
        target.unlink(missing_ok=True)
        src = sqlite3.connect(f"{source.absolute().as_uri()}?{options}", uri=True, timeout=30)
        try:
            dst = sqlite3.connect(target)
            try:
                src.backup(dst)
            finally:
                dst.close()
        finally:
            src.close()

    def unopened_state():
        """Stat of a database nobody has open (no write-ahead log), else None."""
        if wal.exists() and wal.stat().st_size > 0:
            return None
        s = source.stat()
        return s.st_ino, s.st_size, s.st_mtime_ns

    for _ in range(5):
        try:
            return attempt("mode=ro")
        except sqlite3.OperationalError as error:
            last = error
        # A closed WAL-mode database can't be opened from a read-only mount in the normal way.
        # immutable=1 reads the file as it is; the copy counts only if nothing changed meanwhile.
        before = unopened_state()
        if before is not None:
            attempt("mode=ro&immutable=1")
            if unopened_state() == before:
                return
        time.sleep(1)
    raise BackupError(f"could not copy {source}: {last}")


class ExactReader:
    """Read exactly `size` bytes: later growth is cut off, a file that shrank is zero-filled."""

    def __init__(self, f, size):
        self.f, self.left, self.short = f, size, False

    def read(self, n=-1):
        n = self.left if n < 0 else min(n, self.left)
        data = self.f.read(n)
        if len(data) < n:
            self.short = True
            data += b"\0" * (n - len(data))
        self.left -= n
        return data


def add_file(tar, name, content, info):
    tar.inodes.clear()  # store hard links as files
    entry = tar.gettarinfo(arcname=name, fileobj=content)
    entry.mode, entry.mtime = stat.S_IMODE(info.st_mode), int(info.st_mtime)
    entry.uid, entry.gid, entry.uname, entry.gname = info.st_uid, info.st_gid, "", ""
    reader = ExactReader(content, entry.size)
    tar.addfile(entry, reader)
    if reader.short:
        log(f"WARNING: shrank while reading, end is zero-filled: {name}")


def write_tar(source, scratch, stream):
    databases = files = 0
    entries = list(walk(source))
    regular = {p.as_posix() for p, info in entries if stat.S_ISREG(info.st_mode)}
    with tarfile.open(fileobj=stream, mode="w|gz", format=tarfile.PAX_FORMAT) as tar:
        for path, info in entries:
            name, full = path.as_posix(), source / path
            if stat.S_ISDIR(info.st_mode) or stat.S_ISLNK(info.st_mode):
                try:
                    tar.add(full, arcname=name, recursive=False)
                except FileNotFoundError:
                    log(f"gone while reading: {name}")
                continue
            if not stat.S_ISREG(info.st_mode):
                continue  # sockets, pipes
            owner = next((name[: -len(s)] for s in SIDECARS if name.endswith(s)), None)
            if owner in regular:
                try:
                    if is_sqlite(source / owner):
                        continue  # its content is in the database copy
                except FileNotFoundError:
                    pass
                else:
                    if name.endswith("-wal"):
                        raise BackupError(f"{owner} has a write-ahead log but isn't readable SQLite")
            try:
                database = is_sqlite(full)
                if database:
                    copy = scratch / "copy.db"
                    copy_database(full, copy)
                    integrity_check(copy)
                    with open(copy, "rb") as f:
                        add_file(tar, name, f, info)
                    copy.unlink()
                    databases += 1
                else:
                    with open(full, "rb") as f:
                        add_file(tar, name, f, info)
                    files += 1
            except FileNotFoundError:
                if name == MAIN_DATABASE:
                    raise
                log(f"gone while reading: {name}")
    return databases, files


def run():
    source = Path(os.environ.get("SOURCE", "/data"))
    dest = Path(os.environ.get("DEST", "/backup")) / "archives"
    scratch = Path(os.environ.get("SCRATCH", "/scratch"))
    keep = int(os.environ.get("KEEP", "14"))
    recipient = os.environ.get("AGE_RECIPIENT", "").strip()
    if not re.fullmatch(r"age1[0-9a-z]{50,}", recipient):
        raise BackupError("AGE_RECIPIENT isn't an age public key: put yours in apps/k2/backup.yaml")
    if keep < 1:
        raise BackupError("KEEP must be 1 or more")
    if not is_sqlite(source / MAIN_DATABASE):
        raise BackupError(f"{MAIN_DATABASE} isn't a SQLite database: wrong or empty volume?")

    os.umask(0o077)
    dest.mkdir(mode=0o700, exist_ok=True)
    for old in dest.glob("*.partial"):
        if time.time() - old.stat().st_mtime > 86400:
            old.unlink()

    name = datetime.now(timezone.utc).strftime("k2-%Y%m%dT%H%M%SZ.tar.gz.age")
    partial, final = dest / f"{name}.partial", dest / name
    try:
        with open(partial, "xb") as out:
            age = subprocess.Popen(["age", "-r", recipient], stdin=subprocess.PIPE, stdout=out)
            try:
                databases, files = write_tar(source, scratch, age.stdin)
                age.stdin.close()
            except BaseException:
                age.kill()
                age.wait()
                raise
            if age.wait() != 0:
                raise BackupError(f"age exited with {age.returncode}")
            os.fsync(out.fileno())
        digest = sha256()
        with open(partial, "rb") as f:
            if not f.read(21) == b"age-encryption.org/v1":
                raise BackupError("the archive has no age header")
            f.seek(0)
            while block := f.read(1 << 20):
                digest.update(block)
        final.with_name(f"{name}.sha256").write_text(f"{digest.hexdigest()}  {name}\n")
        os.replace(partial, final)
    except BaseException:
        partial.unlink(missing_ok=True)
        raise

    log(f"wrote {name}: {final.stat().st_size} bytes, {databases} databases, {files} other files")
    archives = sorted(p for p in dest.iterdir() if ARCHIVE.fullmatch(p.name))
    for old in archives[:-keep]:
        old.unlink()
        old.with_name(f"{old.name}.sha256").unlink(missing_ok=True)
        log(f"removed {old.name}")
    log(f"OK: {min(len(archives), keep)} archives kept (limit {keep})")


def check(folder):
    root, databases = Path(folder), 0
    for path, info in walk(root):
        if stat.S_ISREG(info.st_mode) and is_sqlite(root / path):
            integrity_check(root / path)
            databases += 1
            log(f"integrity ok: {path}")
    for name in MAIN_FILES:
        path = root / name
        size = f"{path.stat().st_size} bytes" if path.is_file() else "folder"
        log(f"{'found  ' if path.exists() else 'MISSING'} {name}" + (f" ({size})" if path.exists() else ""))
    if not (root / MAIN_DATABASE).is_file():
        raise BackupError(f"{MAIN_DATABASE} is missing")
    log(f"OK: {databases} databases passed integrity_check")


def make_writable(folder):
    """SQLite must write next to a database to open it, and rmtree needs writable folders."""
    os.chmod(folder, 0o700)
    for base, dirs, files in os.walk(folder):
        for name in dirs + files:
            path = os.path.join(base, name)
            if not os.path.islink(path):
                os.chmod(path, 0o700 if name in dirs else 0o600)


def extract_and_check(stream):
    folder = tempfile.mkdtemp(prefix="k2-restore-test-")  # mode 0700
    try:
        options = {"filter": "tar"} if hasattr(tarfile, "tar_filter") else {}
        with tarfile.open(fileobj=stream, mode="r|gz") as tar:
            tar.extractall(folder, **options)
        make_writable(folder)
        check(folder)
    finally:
        make_writable(folder)
        shutil.rmtree(folder)
        log(f"deleted the decrypted copy: {folder}")


def main():
    if sys.argv[1:] == ["run"]:
        run()
    elif sys.argv[1:] == ["check"] and not sys.stdin.isatty():
        extract_and_check(sys.stdin.buffer)
    elif len(sys.argv) == 3 and sys.argv[1] == "check":
        check(sys.argv[2])
    else:
        sys.exit("usage: k2_backup.py run | age -d -i KEY ARCHIVE | k2_backup.py check | k2_backup.py check DIR")


if __name__ == "__main__":
    try:
        main()
    except Exception as error:  # every failure must reach the job's exit code
        log(f"BACKUP FAILED: {type(error).__name__}: {error}")
        sys.exit(1)

"""assemble.py
Purpose: Assemble the k2-agents and k2-backup images as OCI folders, without a container, root or Docker
Scope: linux/amd64. Called by build.sh, which sets the versions, checksums and tags as environment variables
Overview: Downloads each binary and checks it against its pinned checksum, pulls the base images by digest
    with skopeo, and lays out each image's files in <out>/<image>.files. Then it applies the image's
    Dockerfile to the base: "COPY . /" becomes one new layer, the other instructions go in the config. An
    instruction it doesn't know stops the build. File owners and times are fixed, so the same inputs give
    the same digests.
Dependencies: skopeo
Usage: ./build.sh <new or empty folder>
Related: build.sh, push.sh, Dockerfile, backup/Dockerfile, README.md
"""

import base64
import gzip
import hashlib
import io
import json
import os
import pathlib
import re
import shlex
import subprocess
import sys
import tarfile
import urllib.request
from concurrent.futures import ThreadPoolExecutor

HERE = pathlib.Path(__file__).resolve().parent
OUT = pathlib.Path(sys.argv[1])
PIN = os.environ
RECIPES = {"k2-agents": HERE / "Dockerfile", "k2-backup": HERE / "backup/Dockerfile"}
TAGS = {"k2-agents": PIN["AGENTS_TAG"], "k2-backup": PIN["BACKUP_TAG"], "uv": "img"}


def parse(path):
    """A Dockerfile's (instruction, argument) pairs, with the pins filled in."""
    text = re.sub(r"\\\n", " ", re.sub(r"(?m)^\s*#.*\n", "", path.read_text()))
    text = re.sub(r"\$\{(\w+)\}", lambda m: PIN[m[1]], text)
    return [line.split(None, 1) for line in text.splitlines() if line.strip()]


def download(url, algorithm, digest):
    with urllib.request.urlopen(url, timeout=60) as response:
        data = response.read()
    if hashlib.new(algorithm, data).hexdigest() != digest:
        sys.exit(f"Checksum mismatch: {url}")
    return data


def pull(ref, name):
    """Pull the amd64 image of a <name>:<tag>@<digest> reference. skopeo wants the digest without the tag."""
    ref = re.sub(r":[\w.-]+@", "@", ref)
    if "@sha256:" not in ref:
        sys.exit(f"Not pinned by digest: {ref}")
    subprocess.run(
        ["skopeo", "copy", "--quiet", "--override-os", "linux", "--override-arch", "amd64"]
        + [f"docker://{ref}", f"oci:{OUT / name}:{TAGS[name]}"],
        check=True,
    )


def blob(name, digest):
    return OUT / name / "blobs/sha256" / digest.removeprefix("sha256:")


def load(name):
    """An image's index and manifest."""
    index = json.loads((OUT / name / "index.json").read_text())
    return index, json.loads(blob(name, index["manifests"][0]["digest"]).read_text())


def read(name, path):
    """The newest version of one file in an image."""
    for layer in reversed(load(name)[1]["layers"]):
        with tarfile.open(blob(name, layer["digest"])) as archive:
            for member in archive:
                if member.name.removeprefix("./") == path and member.isfile():
                    return archive.extractfile(member).read()
    sys.exit(f"{path} isn't in {name}")


def member(archive, path):
    with tarfile.open(fileobj=io.BytesIO(archive)) as opened:
        return opened.extractfile(path).read()


def stage(name, files):
    """Write path -> (content, mode) under <out>/<name>.files. Content None is a folder."""
    root = OUT / f"{name}.files"
    for path, (content, mode) in files.items():
        target = root / path
        target.parent.mkdir(parents=True, exist_ok=True)
        if content is None:
            target.mkdir()
        else:
            target.write_bytes(content)
        target.chmod(mode)
    return root


def make_layer(root, keep):
    """A tar of the staged files, owned by root. Folders that the base already has are left alone."""

    def fixed(info):
        info.uid = info.gid = info.mtime = 0
        info.uname = info.gname = ""
        return info

    raw = io.BytesIO()
    with tarfile.open(fileobj=raw, mode="w", format=tarfile.PAX_FORMAT) as archive:
        for path in sorted(root.rglob("*")):
            name = str(path.relative_to(root))
            if path.is_file() or name in keep:
                archive.add(path, name, recursive=False, filter=fixed)
    return raw.getvalue()


def assemble(name, files):
    def put(data, kind):
        digest = hashlib.sha256(data).hexdigest()
        blob(name, digest).write_bytes(data)
        return {"mediaType": f"application/vnd.oci.image.{kind}", "digest": f"sha256:{digest}", "size": len(data)}

    root = stage(name, files)
    index, manifest = load(name)
    image = json.loads(blob(name, manifest["config"]["digest"]).read_text())
    if (image["os"], image["architecture"]) != ("linux", "amd64"):
        sys.exit(f"The base of {name} isn't linux/amd64")
    config = image["config"]
    for instruction, value in parse(RECIPES[name]):
        if instruction in ("FROM", "ARG"):
            continue
        if instruction == "COPY" and value == ". /":
            layer = make_layer(root, {path for path, (content, _) in files.items() if content is None})
            image["rootfs"]["diff_ids"].append("sha256:" + hashlib.sha256(layer).hexdigest())
            manifest["layers"].append(put(gzip.compress(layer, 1, mtime=0), "layer.v1.tar+gzip"))
            image.setdefault("history", []).append({"created_by": "COPY . / (apps/k2/assemble.py)"})
        elif instruction == "ENV":
            new = dict(pair.split("=", 1) for pair in shlex.split(value))
            old = [pair for pair in config.get("Env", []) if pair.split("=")[0] not in new]
            config["Env"] = old + [f"{key}={val}" for key, val in new.items()]
        elif instruction == "LABEL":
            config.setdefault("Labels", {}).update(pair.split("=", 1) for pair in shlex.split(value))
        elif instruction == "VOLUME":
            config["Volumes"] = {path: {} for path in json.loads(value)}
        elif instruction == "EXPOSE":
            config["ExposedPorts"] = {f"{value}/tcp": {}}
        elif instruction == "WORKDIR":
            config["WorkingDir"] = value
        elif instruction == "USER":
            config["User"] = value
        elif instruction == "ENTRYPOINT":
            config["Entrypoint"] = json.loads(value)
            config.pop("Cmd", None)
        elif instruction == "CMD":
            config["Cmd"] = json.loads(value)
        else:
            sys.exit(f"{RECIPES[name]}: assemble.py can't do: {instruction} {value}")
    manifest["config"] = put(json.dumps(image).encode(), "config.v1+json")
    index["manifests"][0].update(put(json.dumps(manifest).encode(), "manifest.v1+json"))
    (OUT / name / "index.json").write_text(json.dumps(index))
    print(f"{name}:{TAGS[name]} {index['manifests'][0]['digest']}")


def main():
    OUT.mkdir(parents=True, exist_ok=True)
    if any(OUT.iterdir()):
        sys.exit(f"{OUT} isn't empty")

    k2, claude, age, tini = (PIN[f"{tool}_VERSION"] for tool in ("K2", "CLAUDE_CODE", "AGE", "TINI"))
    npm = "https://registry.npmjs.org/@anthropic-ai/claude-code-linux-x64/-"
    claude_sha512 = base64.b64decode(PIN["CLAUDE_CODE_INTEGRITY"].removeprefix("sha512-")).hex()
    downloads = [
        (f"https://github.com/AlakazamLabs/K5/releases/download/{k2}/k2-daemon-linux-x86_64", "sha256", PIN["K2_DAEMON_SHA256"]),
        (f"{npm}/claude-code-linux-x64-{claude}.tgz", "sha512", claude_sha512),
        (f"https://github.com/FiloSottile/age/releases/download/{age}/age-{age}-linux-amd64.tar.gz", "sha256", PIN["AGE_SHA256"]),
        (f"https://github.com/krallin/tini/releases/download/{tini}/tini-static-amd64", "sha256", PIN["TINI_SHA256"]),
    ]
    bases = {name: dict(parse(recipe))["FROM"] for name, recipe in RECIPES.items()}
    with ThreadPoolExecutor() as pool:
        pulls = [pool.submit(pull, ref, name) for name, ref in {**bases, "uv": PIN["UV_IMAGE"]}.items()]
        daemon, claude_tgz, age_tgz, tini_bin = pool.map(lambda args: download(*args), downloads)
        for job in pulls:
            job.result()

    user = b"k2:x:10000:0::/var/lib/k2:/usr/sbin/nologin\n"
    agents = {
        "usr/bin/k2-daemon": (daemon, 0o755),
        "usr/bin/tini": (tini_bin, 0o755),
        "usr/local/bin/claude": (member(claude_tgz, "package/claude"), 0o755),
        "usr/local/bin/uv": (read("uv", "uv"), 0o755),
        "usr/local/bin/uvx": (read("uv", "uvx"), 0o755),
        "etc/passwd": (read("k2-agents", "etc/passwd") + user, 0o644),
        "var/lib/k2": (None, 0o770),  # root:root; the daemon runs with gid 0, so it can write here
    }
    backup = {
        "usr/local/bin/age": (member(age_tgz, "age/age"), 0o755),
        "usr/local/lib/k2_backup.py": ((HERE / "backup/k2_backup.py").read_bytes(), 0o644),
    }
    with ThreadPoolExecutor() as pool:
        list(pool.map(assemble, ("k2-agents", "k2-backup"), (agents, backup)))
    print(f"Assembled in {OUT}. Nothing was pushed.")


main()

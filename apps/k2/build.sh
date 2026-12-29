#!/bin/bash
# build.sh
# Purpose: Assemble the k2-agents and k2-backup images in a local folder, without Docker or root
# Scope: cr.priv.mlops-club.org/k2/{k2-agents,k2-backup}, linux/amd64 only. Pushes nothing (push.sh does)
# Overview: Pins every version and the checksum of every downloaded binary, derives the tags, and runs
#     assemble.py. amd64 only: every pod that runs these images is pinned to cluster-node-2, where the
#     data is (README.md, Architecture). K2 is published as K5 by AlakazamLabs; the release asset is still
#     named k2-daemon. The backup image is tagged <BACKUP_REVISION>-age<age>: raise BACKUP_REVISION with
#     every change to backup/ and set the same tag in backup.yaml and backup-reader.yaml.
# Dependencies: skopeo, python3 (standard library), network access to docker.io, ghcr.io, github.com
#     and registry.npmjs.org, about 1.5 GB of free disk
# Usage: ./apps/k2/build.sh <new or empty folder>
# Related: assemble.py, push.sh, Dockerfile, backup/Dockerfile, manifest.yaml, backup.yaml, README.md

set -euo pipefail

out="${1:?Usage: build.sh <new or empty folder>}"
script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

set -a # assemble.py reads the pins from the environment

K2_VERSION="v0.47.6"
CLAUDE_CODE_VERSION="2.1.308"
UV_VERSION="0.13.6"
AGE_VERSION="v1.4.0"
TINI_VERSION="v0.19.0"
BACKUP_REVISION="1"

# github.com/AlakazamLabs/K5 release ${K2_VERSION}: k2-daemon-linux-x86_64
K2_DAEMON_SHA256="441d0cf8ec11d8875b0256930b68ef601e9b7b2346e8a2b68f88d96348bfead5"
# npm @anthropic-ai/claude-code-linux-x64@${CLAUDE_CODE_VERSION} dist.integrity
CLAUDE_CODE_INTEGRITY="sha512-ffUryevpH7POStPJ/xpUI5R1ozYbH9o/Dbh/xPSmyVJehELnRMZmRnejdQmq0TejOW/SbNnJFhCGMgwIsOqFTQ=="
# ghcr.io/astral-sh/uv:${UV_VERSION} multi-arch index digest (static musl uv + uvx)
UV_IMAGE="ghcr.io/astral-sh/uv:${UV_VERSION}@sha256:af22a52f5eafef3d78e551599d405c02df61919d18028f0cea8eda93bc9986d0"
# github.com/FiloSottile/age release ${AGE_VERSION}: age-${AGE_VERSION}-linux-amd64.tar.gz
AGE_SHA256="63d2f666efd5456eff86c956449ecb322f2b6eb6c5a5af4714ebb318650867cd"
# github.com/krallin/tini release ${TINI_VERSION}: tini-static-amd64
TINI_SHA256="c5b0666b4cb676901f90dfcb37106783c5fe2077b04590973b885950611b30ee"

AGENTS_TAG="${K2_VERSION#v}-cc${CLAUDE_CODE_VERSION}-uv${UV_VERSION}"
BACKUP_TAG="${BACKUP_REVISION}-age${AGE_VERSION#v}"

set +a

exec python3 -I "${script_dir}/assemble.py" "${out}"

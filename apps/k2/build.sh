#!/bin/bash
# build.sh
# Purpose: Build and push the multi-arch k2-agents and k2-backup images to Harbor
# Scope: cr.priv.mlops-club.org/k2/{k2-agents,k2-backup}, platforms linux/amd64 and linux/arm64
# Overview: Pins the K2, Claude Code and uv versions plus the checksum of every downloaded binary,
#     derives the tag <k2>-cc<claude>-uv<uv>, and runs one docker buildx build for both platforms
#     with --push, so the tag is a multi-arch index. K2 is published as K5 by AlakazamLabs; the
#     release asset is still named k2-daemon. The second build is the backup job's image (python and
#     age, backup/Dockerfile), tagged <BACKUP_REVISION>-age<age>: raise BACKUP_REVISION with every
#     change to backup/ and set the same tag in backup.yaml. Bumping a version means updating its checksums
#     here: the k2-daemon sha256 from the release's asset digests (gh release view --json assets),
#     the Claude Code npm integrity (npm view @anthropic-ai/claude-code-linux-<arch>@<v> dist.integrity),
#     the ghcr.io/astral-sh/uv index digest (docker buildx imagetools inspect ghcr.io/astral-sh/uv:<v>),
#     and the age sha256 from its release's asset digests.
# Dependencies: docker buildx with a builder that can build linux/amd64 and linux/arm64,
#     docker login to cr.priv.mlops-club.org
# Usage: ./apps/k2/build.sh
#     BUILDX_BUILDER=multi ./apps/k2/build.sh
# Related: Dockerfile, backup/Dockerfile, manifest.yaml, backup.yaml, README.md

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

IMAGE_REPO="cr.priv.mlops-club.org/k2/k2-agents"
BACKUP_IMAGE_REPO="cr.priv.mlops-club.org/k2/k2-backup"

K2_VERSION="v0.47.6"
CLAUDE_CODE_VERSION="2.1.308"
UV_VERSION="0.13.6"
AGE_VERSION="v1.4.0"
BACKUP_REVISION="1"

# github.com/AlakazamLabs/K5 release ${K2_VERSION}: k2-daemon-linux-{x86_64,aarch64}
K2_DAEMON_SHA256_AMD64="441d0cf8ec11d8875b0256930b68ef601e9b7b2346e8a2b68f88d96348bfead5"
K2_DAEMON_SHA256_ARM64="9bf7ae4023477de30de11294c631969d8c98f26608bcf72af6340b00b7dfb46b"
# npm @anthropic-ai/claude-code-linux-{x64,arm64}@${CLAUDE_CODE_VERSION} dist.integrity
CLAUDE_CODE_INTEGRITY_AMD64="sha512-ffUryevpH7POStPJ/xpUI5R1ozYbH9o/Dbh/xPSmyVJehELnRMZmRnejdQmq0TejOW/SbNnJFhCGMgwIsOqFTQ=="
CLAUDE_CODE_INTEGRITY_ARM64="sha512-xtT2Cd7n+yZN9PiWbWHaZf9w25YflV+7VOX5IBPB/IWErKZFhsst2/Ay1tSgq/Mzp1vp56xwFRqPa6UAI9BZIw=="
# ghcr.io/astral-sh/uv:${UV_VERSION} multi-arch index digest (static musl uv + uvx)
UV_IMAGE="ghcr.io/astral-sh/uv:${UV_VERSION}@sha256:af22a52f5eafef3d78e551599d405c02df61919d18028f0cea8eda93bc9986d0"
# github.com/FiloSottile/age release ${AGE_VERSION}: age-${AGE_VERSION}-linux-{amd64,arm64}.tar.gz
AGE_SHA256_AMD64="63d2f666efd5456eff86c956449ecb322f2b6eb6c5a5af4714ebb318650867cd"
AGE_SHA256_ARM64="2d6f8a8c3eb30f365103993601a71fce71e57eeccf6a4c43c42192f899eab436"

TAG="${K2_VERSION#v}-cc${CLAUDE_CODE_VERSION}-uv${UV_VERSION}"
BACKUP_TAG="${BACKUP_REVISION}-age${AGE_VERSION#v}"

builder_args=()
if [[ -n "${BUILDX_BUILDER:-}" ]]; then
  builder_args=(--builder "${BUILDX_BUILDER}")
fi

docker buildx build "${builder_args[@]}" \
  --platform linux/amd64,linux/arm64 \
  --build-arg K2_VERSION="${K2_VERSION}" \
  --build-arg CLAUDE_CODE_VERSION="${CLAUDE_CODE_VERSION}" \
  --build-arg UV_VERSION="${UV_VERSION}" \
  --build-arg K2_DAEMON_SHA256_AMD64="${K2_DAEMON_SHA256_AMD64}" \
  --build-arg K2_DAEMON_SHA256_ARM64="${K2_DAEMON_SHA256_ARM64}" \
  --build-arg CLAUDE_CODE_INTEGRITY_AMD64="${CLAUDE_CODE_INTEGRITY_AMD64}" \
  --build-arg CLAUDE_CODE_INTEGRITY_ARM64="${CLAUDE_CODE_INTEGRITY_ARM64}" \
  --build-arg UV_IMAGE="${UV_IMAGE}" \
  --push \
  -t "${IMAGE_REPO}:${TAG}" \
  "${SCRIPT_DIR}"

echo "Pushed ${IMAGE_REPO}:${TAG}"
docker buildx imagetools inspect "${IMAGE_REPO}:${TAG}"

docker buildx build "${builder_args[@]}" \
  --platform linux/amd64,linux/arm64 \
  --build-arg AGE_VERSION="${AGE_VERSION}" \
  --build-arg AGE_SHA256_AMD64="${AGE_SHA256_AMD64}" \
  --build-arg AGE_SHA256_ARM64="${AGE_SHA256_ARM64}" \
  --push \
  -t "${BACKUP_IMAGE_REPO}:${BACKUP_TAG}" \
  "${SCRIPT_DIR}/backup"

echo "Pushed ${BACKUP_IMAGE_REPO}:${BACKUP_TAG}"
docker buildx imagetools inspect "${BACKUP_IMAGE_REPO}:${BACKUP_TAG}"

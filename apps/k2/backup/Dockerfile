# syntax=docker/dockerfile:1.7
# Dockerfile
# Purpose: Build the k2-backup image (Python + age + k2_backup.py) for linux/amd64 and linux/arm64
# Scope: The image run by the k2-backup CronJob in namespace k2 (../backup.yaml)
# Overview: A fetch stage downloads the age release archive for TARGETARCH and verifies its sha256. The
#     runtime stage is the Python slim image pinned by index digest, plus the age binary and the
#     backup script, run as uid 10000 like the K2 daemon so it can read the daemon's private files.
# Dependencies: docker buildx (BuildKit), network access to docker.io and github.com
# Exports: cr.priv.mlops-club.org/k2/k2-backup:<revision>-age<age> (tag scheme in ../build.sh)
# Interfaces: Build args AGE_VERSION, AGE_SHA256_AMD64, AGE_SHA256_ARM64 (all required)
# Related: k2_backup.py, ../build.sh, ../backup.yaml, ../README.md

ARG PYTHON_IMAGE=python:3.13-slim-bookworm@sha256:e7eb637a371cde6969075753238611dfda78dc9eeea4b5790708ebf4f1addee7

FROM --platform=$BUILDPLATFORM ${PYTHON_IMAGE} AS fetch
ARG TARGETARCH
ARG AGE_VERSION
ARG AGE_SHA256_AMD64
ARG AGE_SHA256_ARM64
WORKDIR /fetch
RUN set -eux; \
    case "$TARGETARCH" in \
      amd64) sha="$AGE_SHA256_AMD64" ;; \
      arm64) sha="$AGE_SHA256_ARM64" ;; \
      *) echo "unsupported TARGETARCH: $TARGETARCH" >&2; exit 1 ;; \
    esac; \
    : "${AGE_VERSION:?}" "${sha:?missing age checksum for $TARGETARCH}"; \
    python3 -c 'import sys, urllib.request; urllib.request.urlretrieve(sys.argv[1], "age.tgz")' \
      "https://github.com/FiloSottile/age/releases/download/${AGE_VERSION}/age-${AGE_VERSION}-linux-${TARGETARCH}.tar.gz"; \
    echo "${sha}  age.tgz" | sha256sum -c -; \
    tar xzf age.tgz; \
    install -D -m 0755 age/age /out/age

FROM ${PYTHON_IMAGE}
COPY --from=fetch /out/age /usr/local/bin/age
COPY --chmod=0644 k2_backup.py /usr/local/lib/k2_backup.py
USER 10000:0
ENTRYPOINT ["python3", "-I", "/usr/local/lib/k2_backup.py"]
CMD ["run"]

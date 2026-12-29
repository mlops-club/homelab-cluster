# Dockerfile
# Purpose: Recipe of the k2-agents image (K2 daemon + Claude Code CLI + uv), linux/amd64
# Scope: The image run by the k2 StatefulSet in namespace k2 (manifest.yaml)
# Overview: The base is buildpack-deps:noble-scm: Ubuntu 24.04 with ca-certificates, curl, git and libssl3.
#     It is larger than ubuntu:24.04 (about 89 MB compressed) and also brings python3, perl, ssh, gpg, wget,
#     Mercurial and Subversion. In return nothing has to be installed, so no step runs in a container.
#     The build context is the folder of checked files that assemble.py prepares: k2-daemon and tini in
#     /usr/bin, claude, uv and uvx in /usr/local/bin, /etc/passwd with user k2 (uid 10000, gid 0), and
#     the home and data volume /var/lib/k2. tini is PID 1 and runs k2-daemon.
# Exports: cr.priv.mlops-club.org/k2/k2-agents:<k2>-cc<claude>-uv<uv> (tag scheme in build.sh)
# Interfaces: Build args K2_VERSION, CLAUDE_CODE_VERSION, UV_VERSION (labels only)
# Implementation: assemble.py reads this file and refuses instructions it doesn't know, RUN included.
# Related: build.sh, assemble.py, manifest.yaml, README.md

FROM docker.io/library/buildpack-deps:noble-scm@sha256:d7b746095ec84f1113d5015af81d200d0cd383fa70b65417fb088f3e70f68377
ARG K2_VERSION
ARG CLAUDE_CODE_VERSION
ARG UV_VERSION
COPY . /
# DISABLE_AUTOUPDATER: the image tag pins the Claude Code version; it never updates itself on the volume.
ENV HOME=/var/lib/k2 \
    K2_ROLE=all \
    K2_LISTEN=lan \
    K2_DAEMON_PORT=7420 \
    DISABLE_AUTOUPDATER=1 \
    UV_CACHE_DIR=/var/lib/k2/.cache/uv
LABEL dev.k2.version=${K2_VERSION} \
      dev.k2.claude-code.version=${CLAUDE_CODE_VERSION} \
      dev.k2.uv.version=${UV_VERSION}
VOLUME ["/var/lib/k2"]
WORKDIR /var/lib/k2
USER 10000:0
EXPOSE 7420
ENTRYPOINT ["/usr/bin/tini", "--"]
CMD ["/usr/bin/k2-daemon"]

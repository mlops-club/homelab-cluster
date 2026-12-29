# Dockerfile
# Purpose: Recipe of the k2-backup image (Python + age + k2_backup.py), linux/amd64
# Scope: The image run by the k2-backup CronJob in namespace k2 (../backup.yaml)
# Overview: The Python slim image pinned by index digest, plus the age binary and the backup script, run as
#     uid 10000 like the K2 daemon so it can read the daemon's private files. The build context is the
#     folder of checked files that ../assemble.py prepares.
# Exports: cr.priv.mlops-club.org/k2/k2-backup:<revision>-age<age> (tag scheme in ../build.sh)
# Implementation: ../assemble.py reads this file and refuses instructions it doesn't know, RUN included.
# Related: k2_backup.py, ../assemble.py, ../build.sh, ../backup.yaml, ../README.md

FROM docker.io/library/python:3.13-slim-bookworm@sha256:e7eb637a371cde6969075753238611dfda78dc9eeea4b5790708ebf4f1addee7
COPY . /
USER 10000:0
ENTRYPOINT ["python3", "-I", "/usr/local/lib/k2_backup.py"]
CMD ["run"]

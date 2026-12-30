# Dockerfile
# Purpose: Recipe of the food-tracker backup image (Postgres client tools + age + backup.sh), linux/amd64
# Scope: The image run by CronJob backup in namespace food-tracker (../backup.yaml)
# Overview: The same Postgres image as the database, pinned by digest, so pg_dump matches the server, plus the
#     age binary checked by sha256. Runs as uid 999 (postgres).
# Exports: cr.priv.mlops-club.org/food-tracker/backup:<revision>-pg<postgres>-age<age>. Raise the revision with
#     every change here and set the same tag in ../backup.yaml.
# Usage: docker build --platform linux/amd64 -t <tag> apps/food-tracker/backup
# Related: backup.sh, ../backup.yaml, ../manifest.yaml, ../README.md

FROM docker.io/library/postgres:17.12-bookworm@sha256:b05ed042e6779f57c6a9b67eb475035c254a7ac8b6dfb1280491aa5bd83da3b8
ADD https://github.com/FiloSottile/age/releases/download/v1.4.0/age-v1.4.0-linux-amd64.tar.gz /tmp/age.tar.gz
RUN echo "63d2f666efd5456eff86c956449ecb322f2b6eb6c5a5af4714ebb318650867cd  /tmp/age.tar.gz" | sha256sum -c - \
    && tar -xzf /tmp/age.tar.gz -C /usr/local/bin --strip-components=1 --no-same-owner age/age \
    && rm /tmp/age.tar.gz && age --version
COPY --chmod=0755 backup.sh /usr/local/bin/backup.sh
USER 999:999
ENTRYPOINT ["/usr/local/bin/backup.sh"]

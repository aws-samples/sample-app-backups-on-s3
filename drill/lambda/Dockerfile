# drill/lambda/Dockerfile: the restore drill as a Lambda container image.
#
# Build from the repository root, so the image can copy tracks/:
#
#   docker build --platform linux/amd64 -f drill/lambda/Dockerfile -t restore-drill .
#
# The image holds the three restore-verify.sh scripts, a small Python handler,
# and the tools the scripts call: bash, jq, sqlite3, the AWS CLI, restic and
# rclone. restic and rclone are pinned to exact releases and checked against the
# SHA-256 of the official linux amd64 asset before they are installed. The
# checksums below are for amd64, so build and deploy for x86_64.
#
# To move to a newer release, change the version and the checksum together. Take
# the checksum from that release's SHA256SUMS file.
#
# Postgres: the image has no psql or pg_restore, because a Lambda function has no
# scratch Postgres server to restore into. Verify Postgres dumps from a host that
# has one (see drill/README.md).
# Pinned by digest (the multi-architecture index of python:3.13, amd64 used here).
# To pick up a newer base image, pull public.ecr.aws/lambda/python:3.13, read its
# digest with 'docker images --digests', and replace the value below.
FROM public.ecr.aws/lambda/python:3.13@sha256:1ae1785fba0a82fc8e5d05128e9ac9a5c9a098ab4996bdb3f2326724947f3dd1

ARG RESTIC_VERSION=0.20.0
ARG RESTIC_SHA256=0ccd9fa7885074a24603b051e01bf9bd8b5e45d6a1791e9d9887e9e9372107f7
ARG RCLONE_VERSION=1.76.0
ARG RCLONE_SHA256=b00f00b3266c3764413afe599d3ec316f6f43b3e0ea8a0bc1d186d2133e46df7
# AWS CLI v1 from PyPI. Its version and every dependency are pinned, with hashes,
# in drill/lambda/awscli-requirements.txt. The scripts only use `aws s3api` and `aws sns`.

# The microdnf packages below are not version-pinned: they come from the base image's
# own repository, and rebuilding the image picks up their security updates.
RUN microdnf install -y jq sqlite unzip bzip2 tar gzip findutils which \
 && microdnf clean all

RUN set -eux; \
    curl -fsSLo /tmp/restic.bz2 \
      "https://github.com/restic/restic/releases/download/v${RESTIC_VERSION}/restic_${RESTIC_VERSION}_linux_amd64.bz2"; \
    echo "${RESTIC_SHA256}  /tmp/restic.bz2" | sha256sum -c -; \
    bunzip2 -c /tmp/restic.bz2 > /usr/local/bin/restic; \
    chmod 0755 /usr/local/bin/restic; \
    curl -fsSLo /tmp/rclone.zip \
      "https://github.com/rclone/rclone/releases/download/v${RCLONE_VERSION}/rclone-v${RCLONE_VERSION}-linux-amd64.zip"; \
    echo "${RCLONE_SHA256}  /tmp/rclone.zip" | sha256sum -c -; \
    unzip -q /tmp/rclone.zip -d /tmp/rclone-unpacked; \
    install -m 0755 "/tmp/rclone-unpacked/rclone-v${RCLONE_VERSION}-linux-amd64/rclone" /usr/local/bin/rclone; \
    rm -rf /tmp/restic.bz2 /tmp/rclone.zip /tmp/rclone-unpacked; \
    restic version; rclone version | head -1

COPY drill/lambda/awscli-requirements.txt /tmp/awscli-requirements.txt
RUN set -eux; \
    python3 -m venv /opt/awscli; \
    /opt/awscli/bin/pip install --no-cache-dir --require-hashes -r /tmp/awscli-requirements.txt; \
    ln -s /opt/awscli/bin/aws /usr/local/bin/aws; \
    rm /tmp/awscli-requirements.txt; \
    aws --version

COPY tracks/ ${LAMBDA_TASK_ROOT}/tracks/
COPY drill/lambda/run-drill.sh ${LAMBDA_TASK_ROOT}/run-drill.sh
COPY drill/lambda/handler.py ${LAMBDA_TASK_ROOT}/handler.py

CMD ["handler.handler"]

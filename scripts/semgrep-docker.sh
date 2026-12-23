#!/usr/bin/env bash
# Run the pinned Semgrep image on the working tree: scripts/semgrep-docker.sh scan --config semgrep/ src
# This is the one place the image is pinned (tag AND digest). `yarn semgrep` and `yarn semgrep:ci` (the SAST
# gate of gates.yml) both go through it; bumping the engine means editing IMAGE below and nothing else.
#
# -u: on a ROOTLESS Docker daemon (the hardened org runner pcgio-org-ci) the host user is root inside the
# container, so the container user must be 0:0 to write the bind mount (semgrep.sarif). On a rootful daemon
# it must be the host uid:gid, so the files the scan writes stay owned by the caller.
# SEMGREP_DOCKER_USER overrides the detection, e.g. SEMGREP_DOCKER_USER=0:0.
set -euo pipefail

IMAGE='semgrep/semgrep:1.190.0@sha256:7addb2e70ff1a67e571b3b5ace219c6148b3cb0ba533008a6e1cf5d6ef164402'

if [ -n "${SEMGREP_DOCKER_USER:-}" ]; then user="$SEMGREP_DOCKER_USER"
elif docker info --format '{{.SecurityOptions}}' 2>/dev/null | grep -q 'name=rootless'; then user='0:0'
else user="$(id -u):$(id -g)"; fi

exec docker run --rm --network none -e HOME=/tmp -u "$user" -v "$PWD":/src -w /src "$IMAGE" semgrep "$@"

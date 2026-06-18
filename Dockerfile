# syntax=docker/dockerfile:1
# Offline by construction: skillward runs this image with --network=none, so rules and DBs are baked at build time.
# Tool pins live here; Renovate proposes bumps and the smoke test gates them.

# ── version pins ────────────────────────────────────────────────────────────────
# renovate: datasource=crate depName=cc-audit
ARG CC_AUDIT_VERSION=3.2.14
# renovate: datasource=crate depName=ramparts
ARG RAMPARTS_VERSION=0.8.1
# renovate: datasource=github-releases depName=garagon/aguara extractVersion=^v(?<version>.+)$
ARG AGUARA_VERSION=0.22.1
# renovate: datasource=github-releases depName=gitleaks/gitleaks extractVersion=^v(?<version>.+)$
ARG GITLEAKS_VERSION=8.30.1
# renovate: datasource=github-releases depName=aquasecurity/trivy extractVersion=^v(?<version>.+)$
ARG TRIVY_VERSION=0.71.0
# renovate: datasource=pypi depName=semgrep
ARG SEMGREP_VERSION=1.165.0
# renovate: datasource=pypi depName=cisco-ai-skill-scanner
ARG CISCO_VERSION=2.0.11
# renovate: datasource=pypi depName=agent-audit
ARG AGENT_AUDIT_VERSION=0.18.2
# renovate: datasource=pypi depName=PyJWT
ARG PYJWT_VERSION=2.13.0
# No SkillSpector releases: review every commit bump.
# renovate: datasource=github-commits depName=NVIDIA/SkillSpector
ARG SKILLSPECTOR_REF=32bd3c6d06121c1879a4474519ccf5156289eed1
# semgrep registry packs are not cacheable offline (semgrep#3147); vendor reviewed commits.
# renovate: datasource=github-commits depName=semgrep/semgrep-rules
ARG SEMGREP_RULES_REF=d4143379ff1307c410b4672a501f056be363ddd3

# ── Rust scanners: cc-audit, ramparts (built from crates.io source) ─────────────
FROM rust:1.96-bookworm@sha256:19817ead3289c8c631c73df281e18b59b172f6a31f4f563290f69cddd06c30e9 AS rust-builder
ARG CC_AUDIT_VERSION
ARG RAMPARTS_VERSION
RUN cargo install cc-audit --version "${CC_AUDIT_VERSION}" --locked --root /out \
 && cargo install ramparts --version "${RAMPARTS_VERSION}" --locked --root /out

# ── Go scanners: aguara, gitleaks (built from source) ───────────────────────────
FROM golang:1.25-bookworm@sha256:bbb255b0e131db500cf0520adc97441d2260cf629c7fa7e39e025ddf53995a24 AS go-builder
ARG AGUARA_VERSION
ARG GITLEAKS_VERSION
ENV GOBIN=/out/bin
RUN go install "github.com/garagon/aguara/cmd/aguara@v${AGUARA_VERSION}" \
 && go install "github.com/zricethezav/gitleaks/v8@v${GITLEAKS_VERSION}"

# ── trivy: pinned release binary + checksum (more reproducible than a source build) ──
FROM debian:bookworm-slim@sha256:96e378d7e6531ac9a15ad505478fcc2e69f371b10f5cdf87857c4b8188404716 AS trivy-builder
ARG TRIVY_VERSION
# pipefail so the checksum verification below fails the build, not just the pipe tail.
SHELL ["/bin/bash", "-o", "pipefail", "-c"]
# hadolint ignore=DL3008
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates curl tar \
 && rm -rf /var/lib/apt/lists/*
WORKDIR /dl
# Verify the tarball against published checksums before extracting (no `curl | sh`).
RUN arch="$(dpkg --print-architecture)" \
 && case "${arch}" in amd64) tarch=Linux-64bit ;; arm64) tarch=Linux-ARM64 ;; *) echo "unsupported arch ${arch}" >&2; exit 1 ;; esac \
 && file="trivy_${TRIVY_VERSION}_${tarch}.tar.gz" \
 && base="https://github.com/aquasecurity/trivy/releases/download/v${TRIVY_VERSION}" \
 && curl -fsSL -o "${file}" "${base}/${file}" \
 && curl -fsSL -o checksums.txt "${base}/trivy_${TRIVY_VERSION}_checksums.txt" \
 && grep "${file}" checksums.txt | sha256sum -c - \
 && tar -xzf "${file}" trivy \
 && install -D -m 0755 trivy /out/trivy

# ── rule + DB vendoring: trivy DB, semgrep rules (network on at build) ──────────
FROM debian:bookworm-slim@sha256:96e378d7e6531ac9a15ad505478fcc2e69f371b10f5cdf87857c4b8188404716 AS data-builder
ARG SEMGREP_RULES_REF
# hadolint ignore=DL3008
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates git \
 && rm -rf /var/lib/apt/lists/*
COPY --from=trivy-builder /out/trivy /usr/local/bin/trivy
# Bake the trivy vuln DB so scans run with --skip-db-update --offline-scan.
RUN trivy fs --download-db-only --cache-dir /opt/trivy-cache
# Vendor the pinned rule source so --config is local, never the unreachable registry.
RUN git init /opt/semgrep-rules \
 && git -C /opt/semgrep-rules remote add origin https://github.com/semgrep/semgrep-rules \
 && git -C /opt/semgrep-rules fetch --depth 1 origin "${SEMGREP_RULES_REF}" \
 && git -C /opt/semgrep-rules checkout --detach FETCH_HEAD \
 && rm -rf /opt/semgrep-rules/.git

# ── final runtime: Python tools + every binary + baked data, non-root ───────────
FROM python:3.12-slim-bookworm@sha256:76d4b7b6305788c6b4c6a19d6a22a3921bf802e9af4d5e1e5bd771208dba74bf AS runtime
# Re-declare the global ARGs this stage consumes (not visible until re-declared).
ARG SEMGREP_VERSION
ARG CISCO_VERSION
ARG AGENT_AUDIT_VERSION
ARG PYJWT_VERSION
ARG SKILLSPECTOR_REF
ARG REVISION=""
ARG CREATED=""
ARG VERSION=""

# git lets some scanners walk a tree; scan-time has no network (--network=none).
# apt-get upgrade patches base CVEs between Renovate digest bumps; DL3005 is the intent here.
# hadolint ignore=DL3005,DL3008
RUN apt-get update && apt-get upgrade -y \
 && apt-get install -y --no-install-recommends ca-certificates git \
 && rm -rf /var/lib/apt/lists/*

# Isolated venvs — cisco and agent-audit pin conflicting rich majors, so one shared env can't resolve.
ENV PIPX_HOME=/opt/pipx \
    PIPX_BIN_DIR=/usr/local/bin
# hadolint ignore=DL3013
RUN pip install --no-cache-dir pipx \
 && pipx install "semgrep==${SEMGREP_VERSION}" \
 && pipx install "cisco-ai-skill-scanner==${CISCO_VERSION}" \
 && pipx install "agent-audit==${AGENT_AUDIT_VERSION}" \
 && pipx install "git+https://github.com/NVIDIA/SkillSpector@${SKILLSPECTOR_REF}" \
 && pipx runpip semgrep install --no-cache-dir --upgrade "PyJWT==${PYJWT_VERSION}" \
 && pipx runpip skillspector install --no-cache-dir --upgrade "PyJWT==${PYJWT_VERSION}"

COPY --from=rust-builder /out/bin/cc-audit /usr/local/bin/cc-audit
COPY --from=rust-builder /out/bin/ramparts /usr/local/bin/ramparts
COPY --from=go-builder /out/bin/aguara /usr/local/bin/aguara
COPY --from=go-builder /out/bin/gitleaks /usr/local/bin/gitleaks
COPY --from=trivy-builder /out/trivy /usr/local/bin/trivy

COPY --from=data-builder /opt/trivy-cache /opt/trivy-cache
COPY --from=data-builder /opt/semgrep-rules /rules/llm-security

# Read-only rootfs at scan time: cc-audit needs a config in CWD (/); HOME=/tmp lets semgrep write ~/.semgrep.
RUN groupadd --gid 10001 scanner \
 && useradd --create-home --uid 10000 --gid 10001 scanner \
 && cc-audit init /.cc-audit.yaml
USER scanner
ENV HOME=/tmp \
    TRIVY_CACHE_DIR=/opt/trivy-cache \
    SEMGREP_SEND_METRICS=off \
    PYTHONUNBUFFERED=1

# No ENTRYPOINT: skillward invokes each scanner by name with its own argv.
LABEL org.opencontainers.image.title="skillward-bundle" \
      org.opencontainers.image.description="skillward scanner bundle — nine deterministic skill scanners" \
      org.opencontainers.image.source="https://gitlab.com/coroboros/security/infrastructure/skillward-bundle" \
      org.opencontainers.image.version="${VERSION}" \
      org.opencontainers.image.licenses="Apache-2.0" \
      org.opencontainers.image.authors="Coroboros <ob@coroboros.com>" \
      org.opencontainers.image.vendor="Coroboros" \
      org.opencontainers.image.revision="${REVISION}" \
      org.opencontainers.image.created="${CREATED}"

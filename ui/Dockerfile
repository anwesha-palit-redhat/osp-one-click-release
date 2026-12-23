# Build context is the repository root; build with -f ui/Dockerfile .
#
# Stage 1 — compile the server.
FROM registry.access.redhat.com/ubi9/go-toolset:1.22 AS build
WORKDIR /src
COPY ui/go.mod ui/go.sum* ./
RUN go mod download
COPY ui/ ./
RUN CGO_ENABLED=0 go build -o /tmp/release-ui .

# Stage 2 — runtime with every tool the release scripts shell out to.
FROM registry.access.redhat.com/ubi9/ubi:latest

ARG OC_VERSION=4.19.9
ARG GH_VERSION=2.63.2

RUN dnf -y install --setopt=install_weak_deps=False \
      bash git jq python3 python3-pip skopeo tar gzip ca-certificates \
 && dnf clean all && rm -rf /var/cache/dnf

# oc / kubectl — the scripts reach Konflux with --server/--token, so no
# kubeconfig is needed, only the binary.
RUN curl -sSL "https://mirror.openshift.com/pub/openshift-v4/clients/ocp/${OC_VERSION}/openshift-client-linux.tar.gz" \
      -o /tmp/oc.tgz \
 && tar -xzf /tmp/oc.tgz -C /usr/local/bin oc kubectl \
 && rm -f /tmp/oc.tgz

# gh — used for PR creation, merge and workflow dispatch.
RUN curl -sSL "https://github.com/cli/cli/releases/download/v${GH_VERSION}/gh_${GH_VERSION}_linux_amd64.tar.gz" \
      -o /tmp/gh.tgz \
 && tar -xzf /tmp/gh.tgz -C /tmp \
 && mv "/tmp/gh_${GH_VERSION}_linux_amd64/bin/gh" /usr/local/bin/gh \
 && rm -rf /tmp/gh.tgz "/tmp/gh_${GH_VERSION}_linux_amd64"

# The release scripts, unmodified.
WORKDIR /app/repo
COPY release-scripts/ ./release-scripts/
COPY jira-scripts/ ./jira-scripts/

COPY --from=build /tmp/release-ui /usr/local/bin/release-ui

# OpenShift assigns a random UID in the root group; these must be group-writable.
RUN mkdir -p /data/reports /.cache /.config \
 && chgrp -R 0 /app /data /.cache /.config \
 && chmod -R g=u /app /data /.cache /.config

ENV OCR_REPO_ROOT=/app/repo \
    OCR_REPORT_ROOT=/data/reports \
    HOME=/app \
    PORT=8080

EXPOSE 8080
USER 1001
ENTRYPOINT ["/usr/local/bin/release-ui"]

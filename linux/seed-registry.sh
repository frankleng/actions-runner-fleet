#!/usr/bin/env bash
# Receive docker save on stdin. Use a fresh volume per image revision.
set -euo pipefail
image=127.0.0.1:5271/fleet/jammy:v1
registry=registry:3@sha256:b16f50434f3fc0f545c4b340b166b0d80f229c027859729bff1407396d006586
if [[ "${1:-}" != --loaded ]]; then docker load; fi
docker run --rm --entrypoint bash "$image" -ec 'test -f /opt/edgecode-jammy-v1; aarch64-linux-gnu-g++ --version; test -f /usr/lib/aarch64-linux-gnu/libssl.a; test -f /usr/lib/x86_64-linux-gnu/libssl.a'
args=(--memory 512m --memory-swap 512m --cpus 1 --publish 127.0.0.1:5271:5000 --volume runnerctl-jammy-v1:/var/lib/registry)
id=$(docker run -d --name runnerctl-registry-seed "${args[@]}" "$registry")
trap 'docker rm -f "$id" >/dev/null' EXIT
curl -fsS --retry 6 --retry-all-errors http://127.0.0.1:5271/v2/
docker push "$image"
docker rm -f "$id"
trap - EXIT
config="$HOME/.config/runnerctl/registry.yml"
mkdir -p "$(dirname "$config")"
cat > "$config" <<'CONFIG'
version: 0.1
log:
  level: warn
storage:
  filesystem:
    rootdirectory: /var/lib/registry
  maintenance:
    readonly:
      enabled: true
http:
  addr: :5000
CONFIG
docker run -d --name runnerctl-registry --restart unless-stopped "${args[@]}" \
  -v "$config:/etc/distribution/config.yml:ro" "$registry"
curl -fsS --retry 6 --retry-all-errors http://127.0.0.1:5271/v2/
docker pull "$image"

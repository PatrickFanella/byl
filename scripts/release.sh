#!/usr/bin/env bash
set -euo pipefail
revision=$(git rev-parse HEAD)
[[ $revision =~ ^[0-9a-f]{40}$ ]]
deploy=${DEPLOY:-false}
scratch=$(mktemp -d)
cleanup() { rm -rf "$scratch"; }
trap cleanup EXIT

# The receiver deploys only Gitea's current main. When a newer main arrives
# during this run, that run deploys it, so this one stops without failing.
exec 3>&1
superseded() {
  if [[ ! -e $scratch/superseded ]]; then
    touch "$scratch/superseded"
    echo "::notice::$revision is no longer the current main; the CI run for the newer main deploys it." >&3
    if [[ -n ${GITHUB_OUTPUT:-} ]]; then echo "superseded=true" >> "$GITHUB_OUTPUT"; fi
  fi
  exit 0
}

# Runs one receiver command; stdin and stdout pass through.
remote() {
  local status=0
  ssh -F "$scratch/ssh_config" byl-deploy "$1" 2> "$scratch/ssh.err" || status=$?
  cat "$scratch/ssh.err" >&2
  if ((status != 0)) && grep -q 'no longer the current main' "$scratch/ssh.err"; then superseded; fi
  return "$status"
}

if [[ $deploy == true ]]; then
  : "${HOMELAB_DEPLOY_KEY:?missing app-specific deploy key}"
  : "${HOMELAB_KNOWN_HOSTS:?missing pinned host key}"
  : "${DEPLOY_TARGET:?missing DEPLOY_TARGET secret (user@host)}"
  [[ $DEPLOY_TARGET == ?*@?* ]] || { echo "DEPLOY_TARGET must be user@host" >&2; exit 1; }
  umask 077
  printf '%s\n' "$HOMELAB_DEPLOY_KEY" > "$scratch/key"
  printf '%s\n' "$HOMELAB_KNOWN_HOSTS" > "$scratch/known_hosts"
  cat > "$scratch/ssh_config" <<EOF
Host byl-deploy
  HostName ${DEPLOY_TARGET#*@}
  User ${DEPLOY_TARGET%@*}
  IdentityFile $scratch/key
  UserKnownHostsFile $scratch/known_hosts
  StrictHostKeyChecking yes
  IdentitiesOnly yes
  BatchMode yes
  ConnectTimeout 15
  ControlMaster no
  ControlPath none
EOF
  unset HOMELAB_DEPLOY_KEY HOMELAB_KNOWN_HOSTS
fi

for service in api web; do
  image="fleet-deploy/byl/$service:$revision"
  if [[ $deploy == true ]]; then
    remote "artifact $revision $service" > "$scratch/artifact.json"
    if python3 -c 'import json,sys; sys.exit(0 if json.load(open(sys.argv[1]))["available"] else 1)' "$scratch/artifact.json"; then
      echo "Reusing accepted $service image for $revision"
      continue
    fi
  fi
  if [[ $service == api ]]; then
    docker build --build-arg "REVISION=$revision" -t "$image" backend
  else
    docker build --build-arg "REVISION=$revision" \
      --build-arg "VITE_GOOGLE_CLIENT_ID=${VITE_GOOGLE_CLIENT_ID:-}" \
      -f web/Dockerfile -t "$image" .
  fi
  bash scripts/smoke-release.sh "$service" "$image" "$revision"
  if [[ $deploy == true ]]; then
    # remote runs in a subshell here, so its exit only ends the pipeline.
    status=0
    docker save "$image" | remote "receive $revision $service" || status=$?
    if [[ -e $scratch/superseded ]]; then exit 0; fi
    ((status == 0)) || exit "$status"
  fi
done

if [[ $deploy == true ]]; then
  remote "deploy $revision"
  python3 scripts/verify_release.py "$revision"
fi

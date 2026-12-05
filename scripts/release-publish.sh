#!/usr/bin/env bash
# Publishes the already-bumped package to npm and the official MCP Registry.
# Invoked by semantic-release (see .releaserc.json) with the new version as $1.
# Run only in CI: relies on OIDC (id-token: write) for both registries — no tokens.
set -euo pipefail

VERSION="${1:?usage: release-publish.sh <version>}"

# npm: Trusted Publishing (OIDC) authenticates the publish; provenance is
# attached automatically. Requires npm >= 11.5.1 (the workflow upgrades it).
#
# Idempotent: if this version is already on npm (the registry step failed
# after a successful publish, and the script is run again), keep going.
# Any other npm failure is still fatal.
npm_log="$(mktemp)"
mcp_log="$(mktemp)"
trap 'rm -f "$npm_log" "$mcp_log" server.tmp' EXIT

if ! npm publish --access public 2>&1 | tee "$npm_log"; then
  if grep -Eq 'EPUBLISHCONFLICT|E409|cannot publish over the previously published version' "$npm_log"; then
    echo "recapfy-mcp@${VERSION} is already on npm; continuing."
  else
    echo "error: npm publish failed." >&2
    exit 1
  fi
fi

# npm publish returns before the version is readable. The MCP Registry fetches
# this URL and answers HTTP 400 while it is still 404 ("version was not found
# ... Wait and retry"). Poll every 15s for up to 10 minutes.
# NPM_POLL_INTERVAL and NPM_POLL_TIMEOUT (seconds) override those defaults
# for tests; CI leaves them unset.
poll_interval="${NPM_POLL_INTERVAL:-15}"
poll_timeout="${NPM_POLL_TIMEOUT:-600}"
npm_url="https://registry.npmjs.org/recapfy-mcp/${VERSION}"
poll_start=$SECONDS
max_checks=$((poll_timeout / poll_interval + 1))
checks=0
last_status="none"

while true; do
  checks=$((checks + 1))
  last_status="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 30 --header 'Cache-Control: no-cache' "$npm_url" || true)"
  if [[ -z "$last_status" ]]; then
    last_status="000"
  fi
  if [[ "$last_status" == "200" ]]; then
    echo "npm registry returned 200 for recapfy-mcp@${VERSION} (${npm_url})"
    break
  fi
  elapsed=$((SECONDS - poll_start))
  if (( checks >= max_checks || elapsed >= poll_timeout )); then
    echo "error: ${npm_url} did not return HTTP 200 within ${poll_timeout}s (${checks} checks, last status ${last_status}). npm accepted recapfy-mcp@${VERSION}, but the version never became visible. MCP Registry publish was not attempted." >&2
    exit 1
  fi
  echo "npm registry returned ${last_status} for recapfy-mcp@${VERSION}; waiting ${poll_interval}s (${checks}/${max_checks})..."
  sleep "$poll_interval"
done

# Stamp server.json to the just-published version so the MCP Registry record
# always matches the npm package, then publish it.
jq --arg v "$VERSION" '.version = $v | .packages[0].version = $v' server.json > server.tmp
mv server.tmp server.json

# MCP Registry: GitHub OIDC, no secret. Login again before a retry so a long
# backoff cannot outlive the registry session.
mcp-publisher login github-oidc

# Retry only the transient "npm version not visible yet" 400. Five attempts,
# exponential backoff starting at 15s (MCP_PUBLISH_ATTEMPTS / MCP_PUBLISH_BACKOFF
# override those defaults for tests). A duplicate version means the registry
# already has this release, which is success on a re-run.
mcp_attempts="${MCP_PUBLISH_ATTEMPTS:-5}"
mcp_delay="${MCP_PUBLISH_BACKOFF:-15}"
for ((attempt = 1; attempt <= mcp_attempts; attempt++)); do
  if (( attempt > 1 )); then
    mcp-publisher login github-oidc
  fi
  if mcp-publisher publish 2>&1 | tee "$mcp_log"; then
    exit 0
  fi
  if grep -Eq 'cannot publish duplicate version|already exists' "$mcp_log"; then
    echo "MCP Registry already has this server version; treating publish as success."
    exit 0
  fi
  if grep -F 'was not found (status: 404)' "$mcp_log" >/dev/null || grep -F 'Wait and retry' "$mcp_log" >/dev/null; then
    if (( attempt == mcp_attempts )); then
      echo "error: MCP Registry still does not see recapfy-mcp@${VERSION} after ${mcp_attempts} attempts." >&2
      exit 1
    fi
    echo "MCP Registry has not observed recapfy-mcp@${VERSION} yet (attempt ${attempt}/${mcp_attempts}); retrying in ${mcp_delay}s..." >&2
    sleep "$mcp_delay"
    mcp_delay=$((mcp_delay * 2))
    continue
  fi
  echo "error: MCP Registry publish failed with a non-retryable error (attempt ${attempt}/${mcp_attempts})." >&2
  exit 1
done

echo "error: MCP Registry publish did not succeed." >&2
exit 1

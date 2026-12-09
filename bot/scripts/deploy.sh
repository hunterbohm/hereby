#!/usr/bin/env bash
# Deploy the meeting bot Worker + Container with traceable OCI image labels,
# active-call protection, and Cloudflare rollout verification.
#
# Usage:
#   bot/scripts/deploy.sh test|production [commit] [--source-dir DIR] [--skip-active-check] [--allow-dirty]
#
# Required env: CLOUDFLARE_API_TOKEN, CLOUDFLARE_ACCOUNT_ID
# Exit 75: production has an active bot in a call; nothing was deployed.
set -euo pipefail

scripts_dir=$(cd "$(dirname "$0")" && pwd -P)
repo_dir=$(cd "$scripts_dir/../.." && pwd -P)

env_name=${1:-}
shift || true

commit=""
skip_active=0
allow_dirty=0
while [ $# -gt 0 ]; do
	case $1 in
	--source-dir)
		[ $# -ge 2 ] || { echo "deploy.sh: --source-dir requires a path" >&2; exit 2; }
		repo_dir=$(cd "$2" && pwd -P)
		shift
		;;
	--skip-active-check) skip_active=1 ;;
	--allow-dirty) allow_dirty=1 ;;
	*)
		if [ -z "$commit" ]; then
			commit=$1
		else
			echo "usage: deploy.sh test|production [commit] [--source-dir DIR] [--skip-active-check] [--allow-dirty]" >&2
			exit 2
		fi
		;;
	esac
	shift
done

bot_dir="$repo_dir/bot"

case $env_name in
production) worker=hermes-meet-bot app=hermes-meet-bot-meetbot env_flag=() ;;
test) worker=hermes-meet-bot-test app=hermes-meet-bot-test-meetbot env_flag=(--env test) ;;
*)
	echo "usage: deploy.sh test|production [commit] [--skip-active-check] [--allow-dirty]" >&2
	exit 2
	;;
esac

[ -n "${CLOUDFLARE_API_TOKEN:-}" ] && [ -n "${CLOUDFLARE_ACCOUNT_ID:-}" ] || {
	echo "deploy.sh: CLOUDFLARE_API_TOKEN and CLOUDFLARE_ACCOUNT_ID are required" >&2
	exit 2
}

if [ -z "$commit" ]; then
	commit=$(git -C "$repo_dir" rev-parse HEAD)
fi
[[ $commit =~ ^[0-9a-f]{40}$ ]] || {
	echo "deploy.sh: expected 40-char commit SHA, got: $commit" >&2
	exit 2
}

if [ "$allow_dirty" -eq 0 ] && [ -n "$(git -C "$repo_dir" status --porcelain --untracked-files=no)" ]; then
	echo "deploy.sh: checkout has uncommitted changes; pass --allow-dirty for local dev" >&2
	exit 2
fi

if [ "$env_name" = production ] && [ "$skip_active" -eq 0 ]; then
	set +e
	node "$scripts_dir/cf-container.mjs" active "$app"
	rc=$?
	set -e
	if [ "$rc" -eq 75 ]; then
		echo "deploy.sh: a bot is currently in a call; refusing to deploy production now"
		exit 75
	elif [ "$rc" -ne 0 ]; then
		exit "$rc"
	fi
fi

# Verify test config stays isolated from production container app.
if [ "$env_name" = test ]; then
	grep -q '"hermes-meet-bot-test-meetbot"' "$bot_dir/wrangler.jsonc" || {
		echo "deploy.sh: wrangler.jsonc missing hermes-meet-bot-test-meetbot test config" >&2
		exit 2
	}
fi

# Stamp each built image with commit + timestamp so every deploy triggers a traceable rollout.
tmp_dir=$(mktemp -d)
trap 'rm -rf "$tmp_dir"' EXIT
built=$(date -u +%Y-%m-%dT%H:%M:%SZ)
cat >"$tmp_dir/docker-bin" <<EOF
#!/bin/sh
if [ "\$1" = build ]; then
  shift
  exec docker build --label org.opencontainers.image.revision=$commit --label org.opencontainers.image.created=$built "\$@"
fi
exec docker "\$@"
EOF
chmod 700 "$tmp_dir/docker-bin"

node "$scripts_dir/cf-container.mjs" settle "$app"

cd "$bot_dir"
if [ ! -d node_modules/wrangler ]; then
	npm ci --ignore-scripts --no-audit --no-fund
fi

WRANGLER_DOCKER_BIN="$tmp_dir/docker-bin" WRANGLER_SEND_METRICS=false \
	npx --no-install wrangler deploy --config "$bot_dir/wrangler.jsonc" \
	${env_flag[@]+"${env_flag[@]}"} --tag "$commit" --env-file /dev/null

node "$scripts_dir/cf-container.mjs" rolled "$app" "$built"
echo "deployed $commit to $worker"

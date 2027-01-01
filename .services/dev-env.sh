#!/usr/bin/env bash

gen_secret() {
  local path="$1" value
  shift
  if [[ ! -s "$path" ]]; then
    value=$("$@") && (umask 077; printf '%s' "$value" > "$path")
  fi
}

random_hex() (
  set -o pipefail
  od --address-radix=n --format=x1 --read-bytes=64 /dev/urandom | tr --delete ' \n'
)

load_sower_dev_env() {
  local root="$1" digest slot sockets
  digest=$(printf '%s' "$root" | sha256sum) || return
  digest=${digest:0:16}
  slot=$((16#${digest:0:8} % 7000))
  # Worktree paths can exceed the Unix socket path limit.
  sockets="/tmp/sower-dev-$UID-$digest"
  mkdir --parents --mode=700 "$sockets" || return

  SOWER_DEV_PORT=$((10000 + slot))
  ERL_EPMD_PORT=$((24000 + slot))
  if [[ -d "$root/.git" ]]; then
    SOWER_DEV_PORT=7150
    ERL_EPMD_PORT=4369
  fi
  export SOWER_DEV_PORT ERL_EPMD_PORT
  export SOWER_DEV_URL="http://127.0.0.1:$SOWER_DEV_PORT"
  export SOWER_DEV_DEBUGGER_PORT=$((17000 + slot))
  export AGENT_BROWSER_SESSION="sower-$digest"

  export PGDATA="$root/.services/postgres/data"
  export PGDATABASE=sower_dev PGUSER=postgres PGPORT=5432
  export PGHOST="$sockets"
  export PC_SOCKET_PATH="$sockets/process-compose.sock"
  export PC_LOG_FILE="$sockets/process-compose.log"
  export PC_CONFIG_FILES="$root/.services/process-compose/process-compose.yaml"

  export SOWER_CONFIG_FILE="$root/dev-client.json"
  export SOWER_SERVER_CONFIG_FILE="$root/dev-server.json"
  export SOWER_BUILD_CLI="$root/bin/sower-build"
  # shellcheck disable=SC2089
  ERL_AFLAGS="-kernel shell_history enabled -kernel shell_history_file_bytes 1024000 -kernel shell_history_path '\"$root/.erlang-history\"'"
  # shellcheck disable=SC2090
  export ERL_AFLAGS
  export MIX_OS_DEPS_COMPILE_PARTITION_COUNT=$((($(nproc) + 1) / 2))
  export GOCACHE="$root/.gocache"

  gen_secret "$root/.dev-cookie" random_hex &&
    gen_secret "$root/.dev-secret-key-base" random_hex &&
    gen_secret "$root/.dev-login-token" random_hex &&
    gen_secret "$root/.dev-cloak-ecto" elixir "$root/bin/gen-encryption-key.exs" &&
    gen_secret "$root/.dev-s3-key-id" random_hex &&
    gen_secret "$root/.dev-s3-secret-key" random_hex &&
    gen_secret "$root/.dev-api-token" random_hex || return

  RELEASE_COOKIE=$(<"$root/.dev-cookie")
  SOWER_DEV_LOGIN_TOKEN=$(<"$root/.dev-login-token")
  export RELEASE_COOKIE SOWER_DEV_LOGIN_TOKEN

  if [[ -f "$root/.secret.envrc" ]]; then
    source "$root/.secret.envrc"
  fi
}

load_sower_dev_env "$1"

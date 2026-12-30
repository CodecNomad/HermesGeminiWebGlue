#!/usr/bin/env bash
# Self-contained setup, TUI and launcher for Hermes + Gemini-Web2API inside an SBX.
# Run this inside an existing Docker-enabled Docker Sandbox. No host sbx CLI is needed.
set -uo pipefail
umask 077

INNER_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd -P)"
ROOT="$(cd -- "$INNER_DIR/.." >/dev/null 2>&1 && pwd -P)"
SETUP_DIR="$ROOT/setup"
W2_DIR="$SETUP_DIR/Gemini-Web2API"
W2_DATA="$W2_DIR/data"
W2_STATE_DIR="$W2_DIR/state"
W2_STATE_FILE="$W2_STATE_DIR/state.env"
W2_COMPOSE_FILE="$W2_DIR/compose.yaml"
W2_COMPOSE_ENV="$W2_DIR/.env"
W2_USER_ENV="$W2_DATA/.env"
HERMES_DIR="$SETUP_DIR/hermes"
HERMES_APP="$HERMES_DIR/app"
HERMES_INSTALL_HOME="$HERMES_DIR/install-home"
HERMES_DATA_HOME="$HERMES_DIR/home"
HERMES_STATE_DIR="$HERMES_DIR/state"
HERMES_SELECTED_FILE="$HERMES_STATE_DIR/selected_profile"
HERMES_BOOTSTRAP_HOME="$SETUP_DIR/.bootstrap-home"
READY_MARKER="$SETUP_DIR/.initialized"
LOCK_DIR="$SETUP_DIR/.lock"
HERMES_INSTALLER_URL="https://hermesagent.com/install.sh"
WEB2API_TAG="ghcr.io/mag1cfall/gemini-web2api:latest"
WEB2API_REPO="ghcr.io/mag1cfall/gemini-web2api"

COOKIE_FILE="$ROOT/cookies.json"
STATE_LOADED=0
W2_PORT=8007
W2_API_KEY=""
W2_IMAGE=""
W2_MODEL=""
W2_ACCOUNT_ID=""
PROJECT_NAME=""
HERMES_BIN=""
HERMES_REAL_HOME="${HOME:-/root}"
SERVICE_STARTED=0
LOCK_HELD=0
SELECTED_PROFILE="default"
CURRENT_MODE=""
INTERRUPTED=0

if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
  C_RESET=$'\033[0m'; C_BOLD=$'\033[1m'; C_DIM=$'\033[2m'
  C_RED=$'\033[31m'; C_GREEN=$'\033[32m'; C_YELLOW=$'\033[33m'; C_CYAN=$'\033[36m'
else
  C_RESET=""; C_BOLD=""; C_DIM=""; C_RED=""; C_GREEN=""; C_YELLOW=""; C_CYAN=""
fi

die()  { printf '%serror:%s %s\n' "$C_RED" "$C_RESET" "$*" >&2; exit 1; }
warn() { printf '%swarning:%s %s\n' "$C_YELLOW" "$C_RESET" "$*" >&2; }
note() { printf '%s==>%s %s\n' "$C_CYAN" "$C_RESET" "$*"; }
have() { command -v "$1" >/dev/null 2>&1; }

need_tty() {
  [ -t 0 ] && [ -t 1 ] || die "$1 requires an interactive terminal"
}

usage() {
  cat <<'EOF'
Usage: ./lib/start_hermes.sh [command] [options]

Commands:
  (none)                  Open the menu (runs first-time setup if needed)
  setup                   Set up or repair Hermes + Web2API without opening the menu
  launch [options]        Launch Hermes directly
  cleanup                 Stop the managed Web2API container
  status                  Show setup, service and profile status

Launch options:
  --profile NAME          Hermes profile (default: the selected profile)
  -r, --resume SESSION    Resume a session by ID/title, or 'latest'
  -c, --continue TITLE    Resume a session by title

This script runs inside a Docker-enabled SBX. First setup expects cookies.json
beside it (a Gemini browser cookie JSON export), unless an account was already
imported under setup/Gemini-Web2API/data/auth.
EOF
}

require_cmd() {
  have "$1" || die "missing required command '$1' inside the SBX"
}

require_docker() {
  require_cmd docker
  docker info >/dev/null 2>&1 || die "the Docker daemon is not available inside this SBX"
  docker compose version >/dev/null 2>&1 || die "Docker Compose v2 is not available inside this SBX"
}

ensure_layout() {
  mkdir -p "$W2_DATA" "$W2_STATE_DIR" "$HERMES_DIR" "$HERMES_APP" \
           "$HERMES_INSTALL_HOME" "$HERMES_DATA_HOME" "$HERMES_STATE_DIR"
  chmod 700 "$SETUP_DIR" "$W2_DIR" "$W2_DATA" "$W2_STATE_DIR" \
            "$HERMES_DIR" "$HERMES_DATA_HOME" "$HERMES_STATE_DIR" 2>/dev/null || true
}

random_hex() {
  local n="${1:-32}"
  od -An -N"$n" -tx1 /dev/urandom | tr -d ' \n'
}

project_name() {
  local hash
  hash="$(printf '%s' "$ROOT" | cksum | awk '{print $1}')"
  printf 'hermes-w2-%s' "${hash:0:10}"
}

load_state() {
  W2_PORT=8007; W2_API_KEY=""; W2_IMAGE=""; W2_MODEL=""; W2_ACCOUNT_ID=""
  if [ -f "$W2_STATE_FILE" ]; then
    # shellcheck disable=SC1090
    . "$W2_STATE_FILE"
  fi
  STATE_LOADED=1
}

save_state() {
  mkdir -p "$W2_STATE_DIR"
  {
    printf 'W2_PORT=%q\n' "$W2_PORT"
    printf 'W2_API_KEY=%q\n' "$W2_API_KEY"
    printf 'W2_IMAGE=%q\n' "$W2_IMAGE"
    printf 'W2_MODEL=%q\n' "$W2_MODEL"
    printf 'W2_ACCOUNT_ID=%q\n' "$W2_ACCOUNT_ID"
  } >"$W2_STATE_FILE.tmp" && mv "$W2_STATE_FILE.tmp" "$W2_STATE_FILE"
  chmod 600 "$W2_STATE_FILE"
}

port_in_use() {
  (exec 3<>"/dev/tcp/127.0.0.1/$1") >/dev/null 2>&1
}

choose_port() {
  local p
  for p in $(seq 8007 8030); do
    if ! port_in_use "$p"; then printf '%s' "$p"; return 0; fi
  done
  return 1
}

ensure_state() {
  [ "$STATE_LOADED" -eq 1 ] || load_state
  case "$W2_PORT" in
    ''|*[!0-9]*) W2_PORT=8007 ;;
  esac
  if [ "$W2_PORT" -lt 1 ] || [ "$W2_PORT" -gt 65535 ]; then
    W2_PORT=8007
  fi
  if [ ! -f "$W2_STATE_FILE" ]; then
    W2_PORT="$(choose_port)" || die "no free loopback port between 8007 and 8030"
  fi
  [ -n "$W2_API_KEY" ] || W2_API_KEY="$(random_hex 32)"
  [ -n "$W2_IMAGE" ] || W2_IMAGE=""
  save_state
}

state_ready() {
  [ -f "$W2_STATE_FILE" ] && [ -f "$W2_COMPOSE_FILE" ]
}

write_compose_files() {
  ensure_layout
  cat >"$W2_COMPOSE_FILE" <<'YAML'
services:
  web2api:
    image: ${W2_IMAGE}
    init: true
    restart: "no"
    pull_policy: never
    ports:
      - "127.0.0.1:${W2_PORT}:8007"
    environment:
      LISTEN_ADDR: "0.0.0.0:8007"
      PROXY_API_KEY: "${W2_API_KEY}"
      OPEN_UI: "false"
    volumes:
      - type: bind
        source: ./data
        target: /data
YAML

  cat >"$W2_COMPOSE_ENV" <<EOF
W2_IMAGE=$W2_IMAGE
W2_PORT=$W2_PORT
W2_API_KEY=$W2_API_KEY
EOF
  chmod 600 "$W2_COMPOSE_ENV" 2>/dev/null || true

  if [ ! -f "$W2_USER_ENV" ]; then
    cat >"$W2_USER_ENV" <<'EOF'
# Optional Gemini-Web2API settings. The managed launcher supplies the listen
# address, API key and UI setting through the container environment.
# Useful examples:
# PROXY=socks5://127.0.0.1:1080
# LOG_LEVEL=info
# GEMINI_SAVE_HISTORY=false
# REQUEST_BODY_LOG=false
EOF
    chmod 600 "$W2_USER_ENV" 2>/dev/null || true
  fi
}

compose() {
  [ -n "$PROJECT_NAME" ] || PROJECT_NAME="$(project_name)"
  docker compose --project-directory "$W2_DIR" -p "$PROJECT_NAME" \
    --env-file "$W2_COMPOSE_ENV" -f "$W2_COMPOSE_FILE" "$@"
}

resolve_image_digest() {
  local ref="$1"
  docker image inspect --format '{{range .RepoDigests}}{{println .}}{{end}}' "$ref" 2>/dev/null \
    | grep -E "^${WEB2API_REPO}@sha256:[0-9a-f]{64}$" | sed -n '1p'
}

update_web2api_image() {
  local ref
  require_docker || return 1
  stop_web2api >/dev/null 2>&1 || true
  note "Pulling $WEB2API_TAG"
  if ! docker pull "$WEB2API_TAG"; then
    warn "could not pull $WEB2API_TAG"
    return 1
  fi
  ref="$(resolve_image_digest "$WEB2API_TAG")"
  if [ -z "$ref" ]; then
    warn "could not resolve an image digest; using the mutable tag"
    ref="$WEB2API_TAG"
  fi
  load_state
  W2_IMAGE="$ref"
  save_state
  write_compose_files
  note "Web2API image set to $W2_IMAGE"
}

ensure_web2api_image() {
  load_state
  if [ -z "$W2_IMAGE" ]; then
    update_web2api_image || die "could not obtain the Web2API image"
  elif ! docker image inspect "$W2_IMAGE" >/dev/null 2>&1; then
    note "Pulling missing Web2API image"
    docker pull "$W2_IMAGE" || die "could not pull Web2API image $W2_IMAGE"
  fi
  write_compose_files
}

list_accounts() {
  local d
  [ -d "$W2_DATA/auth" ] || return 0
  for d in "$W2_DATA/auth"/*; do
    [ -d "$d" ] && [ -f "$d/storage-state.json" ] || continue
    printf '%s\n' "${d##*/}"
  done | LC_ALL=C sort
}

account_count() {
  list_accounts | grep -c . || true
}

valid_account_id() {
  [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$ ]]
}

import_cookies_with() {
  local id="$1" authuser="$2" rc
  [ -f "$COOKIE_FILE" ] || die "missing $COOKIE_FILE; put a Gemini browser cookie JSON export there"
  valid_account_id "$id" || die "invalid account id '$id' (letters, digits, dot, underscore, hyphen; max 64)"
  [[ "$authuser" =~ ^[0-9]+$ ]] || die "authuser must be a non-negative integer"

  require_docker
  ensure_state
  ensure_web2api_image
  stop_web2api

  note "Importing account '$id' from cookies.json (Google authuser $authuser)"
  note "The cookie file is mounted read-only; Web2API validates it and stores the account under data/auth."
  compose run --rm --no-deps \
    -v "$COOKIE_FILE:/import/cookies.json:ro" \
    web2api gemini-web2api setup --cookie-file /import/cookies.json --id "$id" --authuser "$authuser"
  rc=$?
  if [ "$rc" -ne 0 ]; then
    printf '%s\n' "Cookie import failed. Check the cookie export format, Google account index, proxy settings and network access." >&2
    return "$rc"
  fi
  if [ ! -f "$W2_DATA/auth/$id/storage-state.json" ]; then
    printf '%s\n' "Web2API reported success but data/auth/$id/storage-state.json was not created." >&2
    return 1
  fi
  if [ -z "$W2_ACCOUNT_ID" ] || [ "$(account_count)" -eq 1 ]; then
    W2_ACCOUNT_ID="$id"
    save_state
  fi
  return 0
}

import_cookies_interactive() {
  local default_id id authuser existing confirm
  need_tty "cookie import"
  [ -f "$COOKIE_FILE" ] || die "missing $COOKIE_FILE; put your Gemini browser cookie export there first"
  default_id="${W2_ACCOUNT_ID:-default}"
  read -r -p "Account id [$default_id]: " id || id=""
  id="${id:-$default_id}"
  valid_account_id "$id" || die "invalid account id '$id'"
  existing=0
  [ -f "$W2_DATA/auth/$id/storage-state.json" ] && existing=1
  if [ "$existing" -eq 1 ]; then
    warn "Account '$id' already exists. Replacing it discards its current rotated session."
    read -r -p "Replace account '$id' using the current cookies.json? [y/N] " confirm || confirm="n"
    case "$confirm" in y|Y|yes|YES) ;; *) printf 'Cancelled.\n'; return 1 ;; esac
  fi
  printf '%s\n' "Use account index 0 for a single Google account; use 1, 2, ... for extra accounts in the same export."
  read -r -p "Google account index in cookies.json [0]: " authuser || authuser=""
  authuser="${authuser:-0}"
  import_cookies_with "$id" "$authuser"
}

remove_account_interactive() {
  local accounts=() a id confirm
  mapfile -t accounts < <(list_accounts)
  [ "${#accounts[@]}" -gt 0 ] || { printf 'No imported accounts.\n'; return 0; }
  printf 'Imported accounts:\n'
  for a in "${accounts[@]}"; do printf '  %s\n' "$a"; done
  read -r -p "Account id to remove (blank to cancel): " id || id=""
  [ -n "$id" ] || return 0
  valid_account_id "$id" || { warn "invalid account id"; return 1; }
  [ -f "$W2_DATA/auth/$id/storage-state.json" ] || { warn "no such account: $id"; return 1; }
  read -r -p "Remove account '$id' and its stored session? [y/N] " confirm || confirm="n"
  case "$confirm" in y|Y|yes|YES) ;; *) printf 'Cancelled.\n'; return 0 ;; esac
  require_docker
  ensure_state
  stop_web2api
  rm -rf -- "$W2_DATA/auth/$id"
  if [ "$W2_ACCOUNT_ID" = "$id" ]; then
    W2_ACCOUNT_ID="$(list_accounts | sed -n '1p')"
    save_state
  fi
  note "Removed account '$id'"
}

service_running() {
  state_ready || return 1
  compose ps --status running --services 2>/dev/null | grep -x 'web2api' >/dev/null
}

wait_for_web2api() {
  local url="http://127.0.0.1:${W2_PORT}/v1/models" i=0
  while [ "$i" -lt 120 ]; do
    if curl -fsS --max-time 3 -H "Authorization: Bearer ${W2_API_KEY}" "$url" >/dev/null 2>&1; then
      return 0
    fi
    if ! service_running; then
      printf '%s\n' "Web2API container stopped before becoming ready." >&2
      show_web2api_logs
      return 1
    fi
    sleep 1
    i=$((i + 1))
  done
  printf '%s\n' "Timed out waiting for Web2API at $url" >&2
  show_web2api_logs
  return 1
}

start_web2api() {
  require_docker
  ensure_state
  ensure_web2api_image
  [ "$(account_count)" -gt 0 ] || { warn "no Web2API account has been imported"; return 1; }

  compose down >/dev/null 2>&1 || true
  SERVICE_STARTED=0
  note "Starting Gemini-Web2API on 127.0.0.1:$W2_PORT"
  if ! compose up -d; then
    show_web2api_logs
    return 1
  fi
  SERVICE_STARTED=1
  if ! wait_for_web2api; then
    stop_web2api
    return 1
  fi
  return 0
}

stop_web2api() {
  if state_ready && have docker && docker info >/dev/null 2>&1; then
    compose down >/dev/null 2>&1 || true
  fi
  SERVICE_STARTED=0
  return 0
}

show_web2api_logs() {
  local dir latest printed=0
  if state_ready && have docker && docker info >/dev/null 2>&1 \
     && compose ps --status running --services 2>/dev/null | grep -qx 'web2api'; then
    printf '\n--- recent Web2API container logs ---\n'
    compose logs --tail=60 web2api 2>/dev/null || true
    printed=1
  fi
  for dir in "$W2_DATA/data/logs" "$W2_DATA/logs"; do
    [ -d "$dir" ] || continue
    while IFS= read -r latest; do
      [ -n "$latest" ] || continue
      printf '\n--- recent Web2API file log (%s) ---\n' "$latest"
      tail -n 60 "$latest" || true
      printed=1
    done < <(find "$dir" -maxdepth 1 -type f -name '*.log' -size +0c 2>/dev/null | sort)
  done
  [ "$printed" -eq 1 ] || printf 'No Web2API log is available yet.\n'
}

fetch_models() {
  curl -fsS --max-time 15 -H "Authorization: Bearer ${W2_API_KEY}" \
    "http://127.0.0.1:${W2_PORT}/v1/models" 2>/dev/null \
    | grep -oE '"id"[[:space:]]*:[[:space:]]*"[^"]+"' \
    | sed -E 's/^"id"[[:space:]]*:[[:space:]]*"//; s/"$//' \
    | LC_ALL=C sort -u
}

default_model_from_catalog() {
  local models=() m base pref
  mapfile -t models < <(fetch_models)
  [ "${#models[@]}" -gt 0 ] || return 1
  for pref in gemini-4-hydrogen gemini-auto gemini-4-carbon gemini-3.5-flash-lite; do
    for m in "${models[@]}"; do
      base="${m#models/}"; base="${base#google/}"
      [ "$base" = "$pref" ] && { printf '%s' "$m"; return 0; }
    done
  done
  for m in "${models[@]}"; do
    base="${m#models/}"; base="${base#google/}"
    case "$base" in
      *image*|*video*|*gif*|*music*|*canvas*|*deep-research*|*guided-learning*|*task*|gem-*|predefined-gems) continue ;;
    esac
    printf '%s' "$m"; return 0
  done
  printf '%s' "${models[0]}"
}

discover_hermes_bin() {
  local c
  for c in "$HERMES_APP/.hermes/bin/hermes" "$HERMES_APP/bin/hermes" "$HERMES_DATA_HOME/bin/hermes"; do
    if [ -x "$c" ]; then HERMES_BIN="$c"; return 0; fi
  done
  c="$(find "$HERMES_APP" -maxdepth 5 -type f -path '*/bin/hermes' -perm -u+x 2>/dev/null | head -n 1 || true)"
  [ -n "$c" ] && HERMES_BIN="$c" && return 0
  return 1
}

has_libatomic() {
  local cache=""
  if have ldconfig || [ -x /sbin/ldconfig ]; then
    if have ldconfig; then
      cache="$(ldconfig -p 2>/dev/null || true)"
    else
      cache="$(/sbin/ldconfig -p 2>/dev/null || true)"
    fi
    case "$cache" in
      *"libatomic.so.1"*) return 0 ;;
    esac
  fi
  [ -n "$(find /lib /usr/lib /usr/local/lib -name 'libatomic.so.1*' -print -quit 2>/dev/null)" ]
}

ensure_libatomic() {
  has_libatomic && return 0
  note "Installing libatomic1 inside the SBX (required by Hermes's Node runtime)"
  if ! have apt-get; then
    warn "libatomic.so.1 is missing and apt-get is unavailable; install libatomic1 in the SBX and retry"
    return 1
  fi
  if [ "$(id -u)" -ne 0 ]; then
    if ! have sudo; then
      warn "libatomic.so.1 is missing and sudo is unavailable; install libatomic1 in the SBX and retry"
      return 1
    fi
    if ! sudo -n env DEBIAN_FRONTEND=noninteractive apt-get update; then
      warn "apt-get update failed; allow this SBX to reach deb.debian.org and security.debian.org or install libatomic1 manually"
      return 1
    fi
    if ! sudo -n env DEBIAN_FRONTEND=noninteractive apt-get install -y libatomic1; then
      warn "could not install libatomic1"
      return 1
    fi
  else
    if ! DEBIAN_FRONTEND=noninteractive apt-get update; then
      warn "apt-get update failed; allow this SBX to reach deb.debian.org and security.debian.org"
      return 1
    fi
    if ! DEBIAN_FRONTEND=noninteractive apt-get install -y libatomic1; then
      warn "could not install libatomic1"
      return 1
    fi
  fi
  has_libatomic || { warn "libatomic.so.1 is still missing after installing libatomic1"; return 1; }
}

install_hermes() {
  local installer="$HERMES_DIR/state/install.sh" rc
  require_cmd curl
  require_cmd git
  ensure_libatomic || die "missing libatomic.so.1 required by Hermes's Node runtime; allow Debian package mirrors or install libatomic1 in the SBX"
  mkdir -p "$HERMES_INSTALL_HOME" "$HERMES_DATA_HOME" "$HERMES_APP" "$HERMES_DIR/state"
  note "Downloading the official Hermes Agent installer"
  curl -fsSL --max-time 60 "$HERMES_INSTALLER_URL" -o "$installer.tmp" || die "could not download Hermes installer"
  mv "$installer.tmp" "$installer"
  chmod 700 "$installer"
  note "Installing Hermes Agent under setup/hermes (this can take a while)"
  # HOME and XDG directories are isolated for the installer so its shell-rc
  # and PATH edits do not touch the real account. Hermes itself later runs
  # with the real HOME while keeping HERMES_HOME under setup/hermes/home.
  HOME="$HERMES_INSTALL_HOME" HERMES_HOME="$HERMES_DATA_HOME" \
    XDG_CONFIG_HOME="$HERMES_INSTALL_HOME/.config" \
    XDG_DATA_HOME="$HERMES_INSTALL_HOME/.local/share" \
    XDG_CACHE_HOME="$HERMES_INSTALL_HOME/.cache" \
    bash "$installer" --channel stable --dir "$HERMES_APP" --hermes-home "$HERMES_DATA_HOME" \
      --skip-setup --no-gateway-service --skip-browser --skip-computer-use
  rc=$?
  rm -f "$installer"
  [ "$rc" -eq 0 ] || die "Hermes installer failed (exit $rc)"
  discover_hermes_bin || die "Hermes installed but its executable could not be found under setup/hermes"
  # Keep the generated command wrapper out of the host shell; the launcher uses $HERMES_BIN directly.
  [ -f "$HERMES_DATA_HOME/config.yaml" ] || die "Hermes installer did not create config.yaml"
  chmod 600 "$HERMES_DATA_HOME/.env" 2>/dev/null || true
  note "Hermes installed at $HERMES_BIN"
}

ensure_hermes_installed() {
  if ! discover_hermes_bin || [ ! -f "$HERMES_DATA_HOME/config.yaml" ]; then
    install_hermes
  fi
  [ -x "$HERMES_BIN" ] || die "Hermes executable is not available"
}

hermes_cli() {
  HOME="$HERMES_REAL_HOME" HERMES_HOME="$HERMES_DATA_HOME" "$HERMES_BIN" "$@"
}

hermes_config_set() {
  local profile="$1" key="$2" value="$3"
  hermes_cli -p "$profile" config set "$key" "$value"
}

apply_default_profile() {
  local model="$1" profile="default" rc=0
  [ -n "$model" ] || die "no model selected for the default profile"
  ensure_hermes_installed
  note "Configuring Hermes profile 'default' -> http://127.0.0.1:${W2_PORT}/v1 ($model)"
  hermes_config_set "$profile" model.provider custom || rc=1
  hermes_config_set "$profile" model.base_url "http://127.0.0.1:${W2_PORT}/v1" || rc=1
  hermes_config_set "$profile" model.api_key "$W2_API_KEY" || rc=1
  hermes_config_set "$profile" model.default "$model" || rc=1
  [ "$rc" -eq 0 ] || die "could not write the managed Hermes default profile"
}

save_selected_profile() {
  local p="$1"
  mkdir -p "$HERMES_STATE_DIR"
  printf '%s\n' "$p" >"$HERMES_SELECTED_FILE.tmp" && mv "$HERMES_SELECTED_FILE.tmp" "$HERMES_SELECTED_FILE"
}

load_selected_profile() {
  SELECTED_PROFILE="default"
  if [ -f "$HERMES_SELECTED_FILE" ]; then
    IFS= read -r SELECTED_PROFILE <"$HERMES_SELECTED_FILE" || true
  fi
  valid_profile_name "$SELECTED_PROFILE" || SELECTED_PROFILE="default"
  if [ "$SELECTED_PROFILE" != "default" ] && [ ! -d "$HERMES_DATA_HOME/profiles/$SELECTED_PROFILE" ]; then
    SELECTED_PROFILE="default"
  fi
}

valid_profile_name() {
  [[ "$1" =~ ^[a-z0-9][a-z0-9_-]{0,31}$ ]] || return 1
  case "$1" in
    hermes|test|tmp|root|sudo) return 1 ;;
  esac
  return 0
}

validate_selector() {
  local flag="$1" value="$2"
  [ -n "$value" ] || die "$flag needs a non-empty value"
  case "$value" in
    -*) die "$flag value must not start with '-'" ;;
  esac
  case "$value" in
    *$'\n'*|*$'\r'*) die "$flag value must be a single line" ;;
  esac
}

list_custom_profiles() {
  [ -d "$HERMES_DATA_HOME/profiles" ] || return 0
  find "$HERMES_DATA_HOME/profiles" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' 2>/dev/null \
    | grep -E '^[a-z0-9][a-z0-9_-]{0,31}$' | LC_ALL=C sort
}

list_all_profiles() {
  printf 'default\n'
  list_custom_profiles
}

profile_exists() {
  [ "$1" = "default" ] || [ -d "$HERMES_DATA_HOME/profiles/$1" ]
}

choose_model_for_setup() {
  local models=() candidate existing m i
  mapfile -t models < <(fetch_models)
  [ "${#models[@]}" -gt 0 ] || die "Web2API is running but returned no models"

  if [ -n "$W2_MODEL" ]; then
    for m in "${models[@]}"; do
      [ "$m" = "$W2_MODEL" ] && { printf '%s' "$W2_MODEL"; return 0; }
    done
  fi

  candidate="$(default_model_from_catalog || true)"
  [ -n "$candidate" ] || candidate="${models[0]}"
  printf '%s' "$candidate"
}

print_model_summary() {
  local model="$1"
  note "Default Web2API model: $model"
}

run_setup() {
  local had_accounts=0 model rc
  ensure_layout
  ensure_state
  require_docker

  had_accounts="$(account_count)"
  if [ "$had_accounts" -eq 0 ] && [ ! -f "$COOKIE_FILE" ]; then
    die "first setup needs cookies.json (a Gemini browser cookie JSON export) at $COOKIE_FILE"
  fi

  ensure_web2api_image

  if [ "${had_accounts:-0}" -eq 0 ]; then
    import_cookies_interactive || die "account import did not complete"
  fi

  ensure_hermes_installed
  start_web2api || die "Web2API did not become ready"
  model="$(choose_model_for_setup)" || { stop_web2api; die "could not choose a Web2API model"; }
  apply_default_profile "$model" || { stop_web2api; die "could not configure Hermes"; }
  stop_web2api
  load_state
  W2_MODEL="$model"
  save_state
  print_model_summary "$model"

  # Seed the managed default config once. It is idempotent and always ends in setup/.
  mkdir -p "$W2_DATA/auth"
  printf '%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >"$READY_MARKER"
  chmod 600 "$READY_MARKER" 2>/dev/null || true
  note "Setup complete."
  note "Open the menu with ./lib/start_hermes.sh, or launch Hermes with ./lib/start_hermes.sh launch."
}

# Run a Hermes profile while keeping Web2API up for exactly the duration of that command.
run_with_web2api() {
  start_web2api || return 1
  "$@"
  local rc=$?
  stop_web2api
  return "$rc"
}

terminal_breadcrumb_path() {
  local profile="$1" home dev raw safe
  if [ "$profile" = "default" ]; then home="$HERMES_DATA_HOME"; else home="$HERMES_DATA_HOME/profiles/$profile"; fi
  dev="$(readlink -f /proc/$$/fd/0 2>/dev/null || true)"
  case "$dev" in
    /dev/*) ;;
    *) dev="$(readlink -f /proc/$$/fd/1 2>/dev/null || true)" ;;
  esac
  case "$dev" in
    /dev/*) ;;
    *) return 1 ;;
  esac
  raw="${dev#/}"
  safe="$(printf '%s' "$raw" | sed 's/[^A-Za-z0-9._-]/-/g' | cut -c1-120)"
  [ -n "$safe" ] || return 1
  printf '%s/terminal-sessions/tty-%s' "$home" "$safe"
}

hermes_session_has_messages() {
  local profile="$1" session_id="$2" home db py count
  if [ "$profile" = "default" ]; then home="$HERMES_DATA_HOME"; else home="$HERMES_DATA_HOME/profiles/$profile"; fi
  db="$home/state.db"
  [ -f "$db" ] || return 0
  py="$(find "$HERMES_DATA_HOME/tools" -maxdepth 3 -path '*/bin/python3' -print -quit 2>/dev/null || true)"
  [ -n "$py" ] || return 0
  count="$("$py" -I - "$db" "$session_id" 2>/dev/null <<'PY' || true
import sqlite3, sys
try:
    with sqlite3.connect("file:" + sys.argv[1] + "?mode=ro", uri=True) as conn:
        row = conn.execute("SELECT message_count FROM sessions WHERE id = ?", (sys.argv[2],)).fetchone()
    print(int(row[0]) if row and row[0] is not None else 0)
except Exception:
    print("error")
PY
)"
  case "$count" in
    0) return 1 ;;
    ''|*[!0-9]*) return 0 ;;
    *) return 0 ;;
  esac
}

print_resume_hint() {
  local profile="$1" crumb json session_id host_cmd inner_cmd
  crumb="$(terminal_breadcrumb_path "$profile" 2>/dev/null || true)"
  [ -n "$crumb" ] && [ -f "$crumb" ] || return 0
  json="$(cat "$crumb" 2>/dev/null || true)"
  session_id="$(printf '%s' "$json" | sed -n 's/.*"session_id"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1)"
  [ -n "$session_id" ] || return 0
  case "$session_id" in
    *[!A-Za-z0-9._:-]*) return 0 ;;
  esac
  hermes_session_has_messages "$profile" "$session_id" || return 0
  if [ "$profile" = "default" ]; then
    host_cmd="./start.sh connect"
    inner_cmd="./lib/start_hermes.sh launch"
  else
    host_cmd="./start.sh connect --profile $profile"
    inner_cmd="./lib/start_hermes.sh launch --profile $profile"
  fi
  printf '\n'
  note "To resume this session through the wrapper:"
  printf '  Host:        %s --resume %s\n' "$host_cmd" "$session_id"
  printf '  Inside SBX:  %s --resume %s\n' "$inner_cmd" "$session_id"
  printf '  Most recent: %s --resume latest\n' "$host_cmd"
}

launch_hermes() {
  local profile="$1" resume_select="${2:-}" continue_select="${3:-}" rc
  local -a extra=()
  profile="${profile:-$SELECTED_PROFILE}"
  valid_profile_name "$profile" || { printf 'invalid profile name: %s\n' "$profile" >&2; return 64; }
  load_state

  # A mounted setup/ directory can outlive an SBX, while sandbox-local packages,
  # images and containers do not. Report 78 so the host can run setup again.
  if [ ! -f "$READY_MARKER" ] || [ -z "$W2_MODEL" ] || [ "$(account_count)" -eq 0 ]; then
    printf '%s\n' "Setup is incomplete. Run ./lib/start_hermes.sh setup." >&2
    return 78
  fi
  if ! have docker || ! docker info >/dev/null 2>&1 || ! docker compose version >/dev/null 2>&1; then
    printf '%s\n' "Docker and Docker Compose are not ready in this SBX. Run setup." >&2
    return 78
  fi
  if ! discover_hermes_bin || [ ! -f "$HERMES_DATA_HOME/config.yaml" ] || [ ! -f "$W2_COMPOSE_FILE" ]; then
    printf '%s\n' "Hermes or Web2API is not installed in this SBX. Run setup." >&2
    return 78
  fi
  if [ -z "$W2_IMAGE" ] || ! docker image inspect "$W2_IMAGE" >/dev/null 2>&1; then
    printf '%s\n' "The pinned Web2API image is missing in this SBX. Run setup." >&2
    return 78
  fi
  profile_exists "$profile" || { printf "Hermes profile '%s' does not exist.\n" "$profile" >&2; return 64; }

  [ -n "$resume_select" ] && extra+=(--resume "$resume_select")
  [ -n "$continue_select" ] && extra+=(--continue "$continue_select")
  start_web2api || return 1
  if [ -n "$resume_select" ] || [ -n "$continue_select" ]; then
    note "Launching Hermes profile '$profile' and resuming a session (Web2API stays up until Hermes exits)"
    HOME="$HERMES_REAL_HOME" HERMES_HOME="$HERMES_DATA_HOME" "$HERMES_BIN" -p "$profile" "${extra[@]}"
  else
    note "Launching Hermes profile '$profile' (Web2API stays up until Hermes exits)"
    HOME="$HERMES_REAL_HOME" HERMES_HOME="$HERMES_DATA_HOME" "$HERMES_BIN" -p "$profile"
  fi
  rc=$?
  stop_web2api
  if [ "$rc" -eq 0 ]; then print_resume_hint "$profile"; fi
  return "$rc"
}

configure_profile_interactive() {
  local profile="$1"
  need_tty "profile configuration"
  ensure_hermes_installed
  note "Opening Hermes's model/provider wizard for profile '$profile'"
  note "Web2API will be running while the wizard is open."
  start_web2api || return 1
  HOME="$HERMES_REAL_HOME" HERMES_HOME="$HERMES_DATA_HOME" "$HERMES_BIN" -p "$profile" model
  local rc=$?
  stop_web2api
  return "$rc"
}

create_profile_interactive() {
  local name answer rc
  need_tty "profile creation"
  ensure_hermes_installed
  read -r -p "New custom profile name (lowercase letters, digits, _ or -): " name || name=""
  valid_profile_name "$name" || { warn "invalid profile name"; pause; return 1; }
  [ "$name" != "default" ] || { warn "that name is reserved"; pause; return 1; }
  if profile_exists "$name"; then warn "profile '$name' already exists"; pause; return 1; fi
  note "Creating Hermes profile '$name' from the managed default"
  HOME="$HERMES_REAL_HOME" HERMES_HOME="$HERMES_DATA_HOME" "$HERMES_BIN" \
    -p default profile create "$name" --clone-from default --no-alias
  rc=$?
  if [ "$rc" -ne 0 ] || [ ! -d "$HERMES_DATA_HOME/profiles/$name" ]; then
    warn "Hermes could not create the profile"
    pause
    return 1
  fi
  save_selected_profile "$name"
  load_selected_profile
  read -r -p "Configure this profile's model/provider now? [Y/n] " answer || answer="y"
  case "${answer:-y}" in
    n|N|no|NO) ;;
    *)
      configure_profile_interactive "$name" || {
        warn "Profile created, but its model/provider was not changed."
        pause
        return 1
      } ;;
  esac
  note "Custom profile '$name' is ready."
  pause
}

delete_profile_interactive() {
  local profile="$1" confirm rc
  if [ "$profile" = "default" ]; then
    warn "The managed default profile cannot be deleted. Use maintenance to reapply its settings."
    pause
    return 0
  fi
  read -r -p "Delete profile '$profile' with its memories, sessions and settings? [y/N] " confirm || confirm="n"
  case "$confirm" in y|Y|yes|YES) ;; *) return 0 ;; esac
  ensure_hermes_installed
  stop_web2api
  HOME="$HERMES_REAL_HOME" HERMES_HOME="$HERMES_DATA_HOME" "$HERMES_BIN" -p default profile delete "$profile" --yes
  rc=$?
  if [ "$rc" -ne 0 ]; then warn "Hermes could not delete profile '$profile'"; pause; return 1; fi
  save_selected_profile default
  load_selected_profile
  note "Deleted profile '$profile'"
  pause
}

# ------------------------------- TUI ---------------------------------------

tui_clear() { printf '\033[H\033[2J'; }

pause() {
  [ -t 0 ] || return 0
  printf '\nPress Enter to continue...'
  IFS= read -r _ || true
}

menu_result=""
tui_menu() {
  local title="$1"; shift
  local items=("$@") selected=0 count key seq i header=""
  count="${#items[@]}"
  if [ -f "$READY_MARKER" ]; then
    # Query Docker once per menu, not on every arrow key.
    header="$(tui_header)"
  fi
  while true; do
    tui_clear
    if [ -n "$header" ]; then
      printf '%s\n\n' "$header"
    else
      printf '%sHermes + Gemini-Web2API%s\n' "$C_BOLD" "$C_RESET"
    fi
    printf '%s%s%s\n\n' "$C_DIM" "$title" "$C_RESET"
    for ((i = 0; i < count; i++)); do
      if [ "$i" -eq "$selected" ]; then
        printf '%s> %s%s\n' "$C_CYAN" "${items[$i]}" "$C_RESET"
      else
        printf '  %s\n' "${items[$i]}"
      fi
    done
    printf '\n%sUp/Down or j/k, Enter to select, q to go back.%s' "$C_DIM" "$C_RESET"
    INTERRUPTED=0
    if ! IFS= read -rsn1 key; then
      if [ "$CURRENT_MODE" = "tui" ] && [ "$INTERRUPTED" -eq 1 ]; then
        INTERRUPTED=0
        continue
      fi
      menu_result=-1
      return 0
    fi
    case "$key" in
      ''|$'\r'|$'\n') menu_result="$selected"; return 0 ;;
      q|Q) menu_result=-1; return 0 ;;
      k|K) selected=$((selected - 1)); [ "$selected" -lt 0 ] && selected=$((count - 1)) ;;
      j|J) selected=$((selected + 1)); [ "$selected" -ge "$count" ] && selected=0 ;;
      $'\033')
        IFS= read -rsn2 -t 0.05 seq || seq=""
        case "$seq" in
          '[A') selected=$((selected - 1)); [ "$selected" -lt 0 ] && selected=$((count - 1)) ;;
          '[B') selected=$((selected + 1)); [ "$selected" -ge "$count" ] && selected=0 ;;
        esac ;;
    esac
  done
}

tui_header() {
  local running accounts
  load_selected_profile
  accounts="$(account_count)"
  if service_running; then running="running"; else running="stopped (starts with Hermes)"; fi
  printf '%sHermes + Gemini-Web2API%s\n' "$C_BOLD" "$C_RESET"
  printf '%sProfile:%s %s   %sWeb2API:%s %s   %sAccounts:%s %s\n\n' \
    "$C_DIM" "$C_RESET" "$SELECTED_PROFILE" "$C_DIM" "$C_RESET" "$running" \
    "$C_DIM" "$C_RESET" "$accounts"
}

run_isolated() {
  local rc
  (
    trap 'stop_web2api >/dev/null 2>&1 || true' EXIT
    "$@"
  )
  rc=$?
  # The child may have changed state.env; force the next action to reload it.
  STATE_LOADED=0
  return "$rc"
}

tui_launch() {
  local rc
  load_selected_profile
  run_isolated launch_hermes "$SELECTED_PROFILE"
  rc=$?
  if [ "$rc" -eq 78 ]; then
    warn "Setup is incomplete for this SBX. Run ./lib/start_hermes.sh setup, then launch again."
    pause
  elif [ "$rc" -ne 0 ] && [ "$rc" -ne 129 ] && [ "$rc" -ne 130 ] && [ "$rc" -ne 143 ]; then
    warn "Hermes exited with status $rc"
    pause
  fi
}

tui_web2api() {
  local status
  load_state
  if service_running; then status="running"; else status="stopped"; fi
  printf 'Web2API container: %s\n' "$status"
  printf 'Listen address:    127.0.0.1:%s (inside this SBX only)\n' "$W2_PORT"
  printf 'Image:             %s\n' "${W2_IMAGE:-<not pulled>}"
  show_web2api_logs
  pause
}

tui_switch_profile() {
  local profiles=() i
  mapfile -t profiles < <(list_all_profiles)
  [ "${#profiles[@]}" -gt 0 ] || profiles=(default)
  tui_menu "Switch profile (current: $SELECTED_PROFILE)" "${profiles[@]}"
  [ "$menu_result" -ge 0 ] || return 0
  SELECTED_PROFILE="${profiles[$menu_result]}"
  save_selected_profile "$SELECTED_PROFILE"
}

tui_accounts() {
  local choice accounts
  while true; do
    tui_menu "Accounts and cookies" \
      "List imported accounts" \
      "Import / replace an account from cookies.json" \
      "Remove an imported account" \
      "Back"
    choice="$menu_result"
    case "$choice" in
      0)
        accounts="$(list_accounts)"
        if [ -z "$accounts" ]; then printf 'No imported accounts.\n'; else printf 'Imported accounts:\n%s\n' "$accounts"; fi
        pause ;;
      1) run_isolated import_cookies_interactive; pause ;;
      2) run_isolated remove_account_interactive; pause ;;
      -1|3) return 0 ;;
    esac
  done
}

tui_update_hermes() {
  stop_web2api
  install_hermes
  load_state
  if [ -n "$W2_MODEL" ]; then
    start_web2api && apply_default_profile "$W2_MODEL"
    stop_web2api
  fi
}

tui_reapply_default() {
  [ -f "$READY_MARKER" ] || { warn "Run setup first"; return 1; }
  load_state
  [ -n "$W2_MODEL" ] || { warn "No saved default model"; return 1; }
  start_web2api || return 1
  local rc=0
  apply_default_profile "$W2_MODEL" || rc=$?
  stop_web2api
  return "$rc"
}

tui_maintenance() {
  local choice
  while true; do
    tui_menu "Maintenance" \
      "Update Web2API image (pull latest and pin digest)" \
      "Update Hermes Agent" \
      "Edit optional Web2API settings (data/.env)" \
      "Reapply managed default profile settings" \
      "Back"
    choice="$menu_result"
    case "$choice" in
      0)
        run_isolated update_web2api_image
        pause ;;
      1)
        run_isolated tui_update_hermes
        pause ;;
      2)
        local editor="${EDITOR:-}"
        if [ -z "$editor" ]; then
          for editor in nano vi vim; do have "$editor" && break; done
        fi
        if [ -n "$editor" ] && have "$editor"; then
          "$editor" "$W2_USER_ENV" || true
        else
          printf 'No editor found. Edit this file from a shell: %s\n' "$W2_USER_ENV"
          pause
        fi ;;
      3)
        run_isolated tui_reapply_default
        pause ;;
      -1|4) return 0 ;;
    esac
  done
}

tui_main() {
  local choice items saved_selected
  need_tty "the TUI"
  while true; do
    load_selected_profile
    saved_selected="$SELECTED_PROFILE"
    items=("Launch Hermes (profile: $saved_selected)" "Switch profile" "Create custom profile" \
      "Configure selected profile model" "Delete custom profile" \
      "Accounts and cookies" "Web2API status and logs" "Maintenance" "Quit")
    tui_menu "Main menu" "${items[@]}"
    choice="$menu_result"
    case "$choice" in
      0) tui_launch ;;
      1) tui_switch_profile ;;
      2) run_isolated create_profile_interactive ;;
      3)
        load_selected_profile
        if [ "$SELECTED_PROFILE" = "default" ]; then
          warn "The default profile is managed. Switch to a custom profile or use Maintenance to reapply default settings."
          pause
        else
          run_isolated configure_profile_interactive "$SELECTED_PROFILE"
          pause
        fi ;;
      4)
        load_selected_profile
        run_isolated delete_profile_interactive "$SELECTED_PROFILE" ;;
      5) tui_accounts ;;
      6) tui_web2api ;;
      7) tui_maintenance ;;
      -1|8)
        printf '\nGoodbye.\n'
        return 0 ;;
    esac
  done
}

# ----------------------------- lifecycle -----------------------------------

release_lock() {
  if [ "$LOCK_HELD" -eq 1 ]; then
    rm -rf -- "$LOCK_DIR" 2>/dev/null || true
    LOCK_HELD=0
  fi
}

acquire_lock() {
  local attempt pid
  mkdir -p "$SETUP_DIR" 2>/dev/null || true
  for attempt in 1 2; do
    if mkdir "$LOCK_DIR" 2>/dev/null; then
      printf '%s\n' "$$" >"$LOCK_DIR/pid"
      LOCK_HELD=1
      return 0
    fi
    pid=""
    if [ -f "$LOCK_DIR/pid" ]; then IFS= read -r pid <"$LOCK_DIR/pid" || true; fi
    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
      die "another Hermes launcher process is already using this setup (pid $pid)"
    fi
    rm -rf -- "$LOCK_DIR" 2>/dev/null || true
  done
  die "could not acquire setup lock at $LOCK_DIR"
}

on_exit() {
  local rc=$?
  if [ "$SERVICE_STARTED" -eq 1 ]; then
    stop_web2api >/dev/null 2>&1 || true
  fi
  release_lock
  exit "$rc"
}

on_int() {
  INTERRUPTED=1
  if [ "$CURRENT_MODE" = "tui" ]; then
    # Interrupting a child Hermes/wizard session should return to the TUI.
    stop_web2api >/dev/null 2>&1 || true
  else
    exit 130
  fi
}

print_status() {
  local docker_ok="no" initialized="no"
  load_state
  load_selected_profile
  if [ -f "$READY_MARKER" ]; then initialized="yes"; fi
  if have docker && docker info >/dev/null 2>&1; then docker_ok="yes"; fi
  printf 'Workspace:        %s\n' "$ROOT"
  printf 'Setup complete:   %s\n' "$initialized"
  printf 'Docker:           %s\n' "$docker_ok"
  printf 'Web2API image:    %s\n' "${W2_IMAGE:-<not pulled>}"
  printf 'Web2API port:     %s (loopback inside this SBX)\n' "${W2_PORT:-8007}"
  printf 'Web2API model:    %s\n' "${W2_MODEL:-<not selected>}"
  if [ "$docker_ok" = yes ] && [ -f "$W2_COMPOSE_FILE" ]; then
    if service_running; then printf 'Web2API container: running\n'; else printf 'Web2API container: stopped\n'; fi
  else
    printf 'Web2API container: unknown\n'
  fi
  printf 'Imported accounts: %s\n' "$(account_count)"
  printf 'Hermes binary:    %s\n' "${HERMES_BIN:-$(discover_hermes_bin 2>/dev/null && printf '%s' "$HERMES_BIN" || printf '<not installed>')}"
  printf 'Selected profile: %s\n' "$SELECTED_PROFILE"
  printf 'Profiles:         %s\n' "$(list_all_profiles | tr '\n' ' ')"
}

main() {
  local command="" profile="" resume_select="" continue_select=""
  trap on_exit EXIT
  trap on_int INT
  trap 'exit 143' TERM
  trap 'exit 129' HUP

  while [ "$#" -gt 0 ]; do
    case "$1" in
      -h|--help) usage; exit 0 ;;
      setup|launch|cleanup|status) [ -z "$command" ] || die "unexpected argument: $1"; command="$1"; shift ;;
      --profile)
        [ "$#" -ge 2 ] || die "--profile needs a value"
        profile="$2"; shift 2 ;;
      --profile=*) profile="${1#*=}"; shift ;;
      -r|--resume)
        [ "$#" -ge 2 ] || die "$1 needs a session ID, title, or 'latest'"
        resume_select="$2"; shift 2 ;;
      --resume=*) resume_select="${1#*=}"; shift ;;
      -c|--continue)
        [ "$#" -ge 2 ] || die "$1 needs a session title"
        continue_select="$2"; shift 2 ;;
      --continue=*) continue_select="${1#*=}"; shift ;;
      -*) die "unknown option: $1" ;;
      *)
        if [ "$command" = "launch" ] && [ -z "$profile" ]; then profile="$1"; shift
        else die "unexpected argument: $1"; fi ;;
    esac
  done
  command="${command:-tui}"
  if [ -n "$profile" ]; then
    [ "$command" = "launch" ] || die "--profile is only valid with launch"
    valid_profile_name "$profile" || die "invalid profile name: $profile"
  fi
  if [ -n "$resume_select" ] && [ -n "$continue_select" ]; then
    die "use only one of --resume and --continue"
  fi
  if [ -n "$resume_select" ] || [ -n "$continue_select" ]; then
    [ "$command" = "launch" ] || die "--resume and --continue are only valid with launch"
    [ -n "$resume_select" ] && validate_selector --resume "$resume_select"
    [ -n "$continue_select" ] && validate_selector --continue "$continue_select"
  fi

  if [ "$command" = "status" ]; then
    print_status
    exit 0
  fi

  mkdir -p "$SETUP_DIR" 2>/dev/null || die "cannot create $SETUP_DIR"
  acquire_lock

  case "$command" in
    cleanup)
      load_state
      if [ -f "$W2_COMPOSE_FILE" ] && have docker && docker info >/dev/null 2>&1; then
        require_docker
        compose down >/dev/null 2>&1 || true
      fi
      SERVICE_STARTED=0
      note "Web2API is stopped."
      ;;
    setup)
      need_tty "setup"
      require_cmd curl
      run_setup
      ;;
    launch)
      need_tty "launch"
      load_state
      load_selected_profile
      launch_hermes "${profile:-$SELECTED_PROFILE}" "$resume_select" "$continue_select"
      exit $?
      ;;
    tui)
      need_tty "the TUI"
      require_cmd curl
      require_docker
      load_state
      local need_setup=0
      [ -f "$READY_MARKER" ] || need_setup=1
      [ -n "$W2_MODEL" ] || need_setup=1
      [ "$(account_count)" -gt 0 ] || need_setup=1
      if ! discover_hermes_bin || [ ! -f "$HERMES_DATA_HOME/config.yaml" ]; then
        need_setup=1
      fi
      if [ ! -f "$W2_COMPOSE_FILE" ] || [ -z "$W2_IMAGE" ] \
         || ! docker image inspect "$W2_IMAGE" >/dev/null 2>&1; then
        need_setup=1
      fi
      if [ "$need_setup" -eq 1 ]; then
        note "First-time setup or repair needed"
        run_setup
      fi
      load_state
      load_selected_profile
      CURRENT_MODE="tui"
      tui_main
      ;;
  esac
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  main "$@"
fi

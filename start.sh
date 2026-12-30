#!/usr/bin/env bash
# Host-side entry point for Hermes + Gemini-Web2API in a local Docker Sandbox.
# All provisioning lives in lib/start_hermes.sh, which this script runs inside the SBX.
set -uo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd -P)"
INNER_SCRIPT="$SCRIPT_DIR/lib/start_hermes.sh"

COMMAND=""
PROFILE=""
RESUME=""
CONTINUE_NAME=""
SANDBOX_NAME=""
ALLOW_NETWORK=0
ASSUME_YES=0

# These are scoped to this sandbox only. Nothing here enables allow-all.
NETWORK_RULES_VERSION="2"
NETWORK_RULES=(
  "hermesagent.com,**.hermesagent.com"
  "github.com,**.github.com,raw.githubusercontent.com,**.githubusercontent.com"
  "ghcr.io,**.ghcr.io,pkg-containers.githubusercontent.com"
  "pypi.org,**.pypi.org,files.pythonhosted.org,registry.npmjs.org,nodejs.org,**.nodejs.org,astral.sh,releases.astral.sh,**.astral.sh"
  "deb.debian.org,security.debian.org"
  "google.com,**.google.com,**.googleapis.com,**.googleusercontent.com,**.gstatic.com,**.gvt1.com,**.gvt2.com"
)

usage() {
  cat <<'EOF'
Usage: ./start.sh [options] [command] [profile]

Runs Hermes + Gemini-Web2API in a local Docker Sandbox that mounts this folder.
With no command, it creates/reconnects to the SBX and opens Hermes.

Commands:
  connect [profile]   Create/provision if needed, then open Hermes (default)
  launch [profile]    Alias for connect (open Hermes in the SBX)
  create              Create the SBX if needed (no setup, no Hermes)
  setup               Create/provision or reconfigure without launching Hermes
  shell               Open a shell in the SBX
  status              Show the SBX summary and whether initial setup finished
  stop                Stop the SBX
  rm | remove         Remove the SBX (workspace files are kept)

Options:
  -n, --name NAME       Sandbox name (default: derived from this folder)
      --profile NAME    Hermes profile for connect/launch
  -r, --resume SESSION  Resume a session by ID/title, or 'latest'
  -c, --continue TITLE  Resume a session by title
      --allow-network   Add the required per-sandbox network rules without asking
  -y, --yes             Do not prompt for rm
  -h, --help            Show this help

Examples:
  ./start.sh                  # first run or reconnect, then open Hermes
  ./start.sh --allow-network  # skip the network-rule question
  ./start.sh connect --resume latest
  ./start.sh connect --profile work --continue "my task"
  ./start.sh status

The SBX mounts the folder containing start.sh. Re-running connect reuses it.
Keep lib/start_hermes.sh beside this script; it runs automatically inside the SBX.
EOF
}

die() { printf 'error: %s\n' "$*" >&2; exit 1; }
note() { printf '==> %s\n' "$*"; }
have() { command -v "$1" >/dev/null 2>&1; }

make_default_name() {
  local base hash
  base="$(basename "$SCRIPT_DIR" | tr '[:upper:]' '[:lower:]' | LC_ALL=C sed -E 's/[^a-z0-9]+/-/g; s/^-+//; s/-+$//' | cut -c1-20)"
  [ -n "$base" ] || base="project"
  hash="$(cksum <<<"$SCRIPT_DIR" | awk '{print $1}')"
  printf 'hermes-%s-%s' "$base" "${hash:0:8}"
}

validate_name() {
  local n="$1"
  [ "${#n}" -ge 2 ] && [ "${#n}" -le 63 ] || die "sandbox name must be 2-63 characters"
  [[ "$n" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]] || die "invalid sandbox name: $n"
  [ "$n" != "default" ] || die "'default' is reserved by sbx"
  case "$n" in
    *..*|*.-*|*-.*) die "invalid sandbox name: $n" ;;
  esac
}

validate_profile() {
  local p="$1"
  [[ "$p" =~ ^[a-z0-9][a-z0-9_-]{0,31}$ ]] || die "invalid profile name: $p (use lowercase letters, digits, _ or -)"
  case "$p" in
    hermes|test|tmp|root|sudo)
      die "invalid profile name: $p is reserved by Hermes" ;;
  esac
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

need_tty() {
  [ -t 0 ] && [ -t 1 ] || die "$1 needs an interactive terminal"
}

parse_args() {
  while [ "$#" -gt 0 ]; do
    case "$1" in
      -n|--name)
        [ "$#" -ge 2 ] || die "$1 needs a value"
        SANDBOX_NAME="$2"; shift 2 ;;
      --name=*)
        SANDBOX_NAME="${1#*=}"; shift ;;
      --profile)
        [ "$#" -ge 2 ] || die "--profile needs a value"
        PROFILE="$2"; shift 2 ;;
      --profile=*)
        PROFILE="${1#*=}"; shift ;;
      -r|--resume)
        [ "$#" -ge 2 ] || die "$1 needs a session ID, title, or 'latest'"
        RESUME="$2"; shift 2 ;;
      --resume=*)
        RESUME="${1#*=}"; shift ;;
      -c|--continue)
        [ "$#" -ge 2 ] || die "$1 needs a session title"
        CONTINUE_NAME="$2"; shift 2 ;;
      --continue=*)
        CONTINUE_NAME="${1#*=}"; shift ;;
      --allow-network)
        ALLOW_NETWORK=1; shift ;;
      -y|--yes)
        ASSUME_YES=1; shift ;;
      -h|--help)
        usage; exit 0 ;;
      --)
        shift
        [ "$#" -gt 0 ] || break
        if [ -z "$COMMAND" ]; then COMMAND="$1"; else die "unexpected argument: $1"; fi
        shift
        [ "$#" -le 1 ] || die "unexpected argument: $2"
        if [ "$#" -eq 1 ]; then PROFILE="$1"; fi
        break ;;
      -*)
        die "unknown option: $1 (try --help)" ;;
      *)
        if [ -z "$COMMAND" ]; then
          COMMAND="$1"
        elif [ -z "$PROFILE" ]; then
          PROFILE="$1"
        else
          die "unexpected argument: $1"
        fi
        shift ;;
    esac
  done
  COMMAND="${COMMAND:-connect}"
  if [ -n "$PROFILE" ]; then
    validate_profile "$PROFILE"
    case "$COMMAND" in
      connect|launch) ;;
      *) die "a profile argument is only valid with connect/launch" ;;
    esac
  fi
  if [ -n "$RESUME" ] && [ -n "$CONTINUE_NAME" ]; then
    die "use only one of --resume and --continue"
  fi
  if [ -n "$RESUME" ] || [ -n "$CONTINUE_NAME" ]; then
    case "$COMMAND" in
      connect|launch) ;;
      *) die "--resume and --continue are only valid with connect/launch" ;;
    esac
    [ -n "$RESUME" ] && validate_selector --resume "$RESUME"
    [ -n "$CONTINUE_NAME" ] && validate_selector --continue "$CONTINUE_NAME"
  fi
}

sandbox_exists() {
  local names
  names="$(sbx ls -q 2>/dev/null)" || return 1
  case $'\n'"$names"$'\n' in
    *$'\n'"$SANDBOX_NAME"$'\n'*) return 0 ;;
    *) return 1 ;;
  esac
}

verify_workspace() {
  local info
  info="$(sbx inspect "$SANDBOX_NAME" 2>/dev/null)" || die "could not inspect sandbox '$SANDBOX_NAME'"
  case "$info" in
    *"$SCRIPT_DIR"*) ;;
    *) die "sandbox '$SANDBOX_NAME' exists but does not use workspace $SCRIPT_DIR; choose another --name" ;;
  esac
}

ensure_sandbox() {
  NEW_SANDBOX=0
  if sandbox_exists; then
    verify_workspace
    return 0
  fi
  note "Creating sandbox '$SANDBOX_NAME' with workspace $SCRIPT_DIR"
  if ! sbx create --name "$SANDBOX_NAME" shell "$SCRIPT_DIR"; then
    # Another invocation may have created it between the check and create.
    sandbox_exists || die "could not create sandbox '$SANDBOX_NAME'"
    verify_workspace
    return 0
  fi
  NEW_SANDBOX=1
}

run_inner() {
  sbx exec -it -w "$SCRIPT_DIR" "$SANDBOX_NAME" bash ./lib/start_hermes.sh "$@"
}

run_launch() {
  local -a args=(launch)
  [ -n "$PROFILE" ] && args+=(--profile "$PROFILE")
  [ -n "$RESUME" ] && args+=(--resume "$RESUME")
  [ -n "$CONTINUE_NAME" ] && args+=(--continue "$CONTINUE_NAME")
  run_inner "${args[@]}"
}

network_was_asked() {
  local version=""
  if [ -f "$SCRIPT_DIR/setup/.sbx-network-asked" ]; then
    IFS= read -r version <"$SCRIPT_DIR/setup/.sbx-network-asked" || true
  fi
  [ "$version" = "$NETWORK_RULES_VERSION" ]
}

mark_network_asked() {
  mkdir -p "$SCRIPT_DIR/setup" 2>/dev/null || true
  printf '%s\n' "$NETWORK_RULES_VERSION" >"$SCRIPT_DIR/setup/.sbx-network-asked" 2>/dev/null || true
}

apply_network_rules() {
  local rule failed=0
  note "Adding per-sandbox network rules for Hermes, package mirrors, GHCR and Gemini"
  for rule in "${NETWORK_RULES[@]}"; do
    if ! sbx policy allow network --sandbox "$SANDBOX_NAME" "$rule" >/dev/null 2>&1; then
      failed=1
    fi
  done
  if [ "$failed" -eq 1 ]; then
    printf '%s\n' "note: some network rules could not be added (they may already exist, or policy may deny them)." >&2
    printf '%s\n' "      If setup reports a blocked host, inspect 'sbx policy ls $SANDBOX_NAME'." >&2
  fi
  mark_network_asked
}

ensure_network_offer() {
  local answer
  if [ "$ALLOW_NETWORK" -eq 1 ]; then
    apply_network_rules
    return 0
  fi
  if [ "$NEW_SANDBOX" -eq 0 ] && network_was_asked; then
    return 0
  fi
  # For a newly created sandbox, ask again: per-sandbox rules do not survive
  # removing and recreating the sandbox.

  if [ ! -t 0 ]; then
    printf '%s\n' "note: skipping optional network-rule prompt (not a terminal). Use --allow-network if setup is blocked." >&2
    return 0
  fi

  printf '\n'
  printf '%s\n' "Hermes and Gemini-Web2API need outbound access to GitHub/package hosts, GHCR,"
  printf '%s\n' "hermesagent.com, Debian package mirrors, and Google sign-in/Gemini hosts."
  printf '%s\n' "This adds allow rules ONLY to sandbox '$SANDBOX_NAME' (not globally, no allow-all)."
  read -r -p "Add these per-sandbox network rules now? [Y/n] " answer || answer="n"
  case "${answer:-y}" in
    y|Y|yes|YES) apply_network_rules ;;
    *)
      mark_network_asked
      printf '%s\n' "Leaving network policy unchanged."
      printf '%s\n' "You can apply the rules later with: ./start.sh --allow-network connect"
      ;;
  esac
}

setup_complete() {
  [ -f "$SCRIPT_DIR/setup/.initialized" ]
}

do_setup() {
  local rc
  run_inner setup
  rc=$?
  if [ "$rc" -ne 0 ]; then
    printf 'error: setup failed (exit %s)\n' "$rc" >&2
    exit "$rc"
  fi
}

cmd_connect() {
  local rc
  ensure_sandbox
  ensure_network_offer
  if [ ! -f "$INNER_SCRIPT" ]; then
    die "missing $INNER_SCRIPT (keep start.sh and lib/start_hermes.sh together)"
  fi

  # A freshly created SBX has no local images or packages even when setup/
  # survived on the host, so provision it again in that case.
  if [ "$NEW_SANDBOX" -eq 1 ] || ! setup_complete; then
    note "Setting up the SBX (first run or freshly created sandbox)"
    do_setup
  fi

  note "Connecting to Hermes in sandbox '$SANDBOX_NAME'"
  run_launch
  rc=$?

  if [ "$rc" -eq 78 ]; then
    note "Setup is incomplete; running setup and retrying once"
    do_setup
    run_launch
    rc=$?
  fi

  if [ "$rc" -eq 129 ] || [ "$rc" -eq 130 ] || [ "$rc" -eq 137 ] || [ "$rc" -eq 143 ]; then
    # Best effort: the inner script normally cleans up in its EXIT trap, but a
    # dropped attach can prevent that trap from finishing.
    sbx exec -w "$SCRIPT_DIR" "$SANDBOX_NAME" bash ./lib/start_hermes.sh cleanup >/dev/null 2>&1 || true
  fi
  return "$rc"
}

cmd_create() {
  ensure_sandbox
  ensure_network_offer
  if [ "$NEW_SANDBOX" -eq 1 ]; then
    note "Created sandbox '$SANDBOX_NAME'. Run ./start.sh setup or ./start.sh connect next."
  else
    note "Sandbox '$SANDBOX_NAME' already exists. Run ./start.sh connect to open Hermes."
  fi
}

cmd_setup() {
  ensure_sandbox
  ensure_network_offer
  do_setup
  note "Setup finished. Run ./start.sh connect to open Hermes."
}

cmd_shell() {
  need_tty "shell"
  ensure_sandbox
  note "Opening a shell in '$SANDBOX_NAME' at $SCRIPT_DIR"
  sbx exec -it -w "$SCRIPT_DIR" "$SANDBOX_NAME" bash
}

cmd_status() {
  if ! sandbox_exists; then
    printf "Sandbox: %s (not created)\n" "$SANDBOX_NAME"
    printf 'Workspace: %s\n' "$SCRIPT_DIR"
    printf 'Next step: ./start.sh connect\n'
    return 0
  fi
  verify_workspace
  printf 'Sandbox: %s\n' "$SANDBOX_NAME"
  printf 'Workspace: %s\n' "$SCRIPT_DIR"
  if setup_complete; then
    printf 'Initial setup: complete\n'
    printf 'Next step: ./start.sh connect\n'
  else
    printf 'Initial setup: not complete\n'
    printf 'Next step: ./start.sh setup (or ./start.sh connect to set up and open Hermes)\n'
  fi
  printf '\n'
  sbx inspect "$SANDBOX_NAME" || return 1
}

cmd_stop() {
  sandbox_exists || { printf "Sandbox '%s' does not exist.\n" "$SANDBOX_NAME"; return 0; }
  verify_workspace
  sbx stop "$SANDBOX_NAME" || return 1
  note "Stopped sandbox '$SANDBOX_NAME'. Run ./start.sh connect to resume."
}

cmd_rm() {
  local answer
  sandbox_exists || { printf "Sandbox '%s' does not exist.\n" "$SANDBOX_NAME"; return 0; }
  verify_workspace
  if [ "$ASSUME_YES" -ne 1 ]; then
    need_tty "rm"
    printf '%s\n' "Removing '$SANDBOX_NAME' deletes its private Docker images, containers and OS packages."
    printf '%s\n' "Workspace files, including setup/, cookies.json and Hermes profiles, are kept."
    read -r -p "Remove sandbox '$SANDBOX_NAME'? [y/N] " answer || answer="n"
    case "$answer" in y|Y|yes|YES) ;; *) printf 'Cancelled.\n'; return 0 ;; esac
  fi
  # We already performed our own confirmation; avoid a second prompt from sbx.
  sbx rm --force "$SANDBOX_NAME" || return 1
  note "Removed sandbox '$SANDBOX_NAME'. Workspace files were kept."
}

main() {
  parse_args "$@"
  [ -n "$SANDBOX_NAME" ] || SANDBOX_NAME="$(make_default_name)"
  validate_name "$SANDBOX_NAME"
  have sbx || die "the 'sbx' CLI is not installed or not on PATH (inside an existing SBX, run ./lib/start_hermes.sh directly)"
  [ -f "$INNER_SCRIPT" ] || die "missing $INNER_SCRIPT (keep start.sh and lib/start_hermes.sh together)"
  [ -d "$SCRIPT_DIR" ] || die "workspace does not exist: $SCRIPT_DIR"

  case "$COMMAND" in
    connect|launch)
      need_tty "$COMMAND"
      cmd_connect ;;
    create) cmd_create ;;
    setup)
      need_tty "setup"
      cmd_setup ;;
    shell) cmd_shell ;;
    status) cmd_status ;;
    stop) cmd_stop ;;
    rm|remove) cmd_rm ;;
    *) die "unknown command: $COMMAND (try --help)" ;;
  esac
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  main "$@"
fi

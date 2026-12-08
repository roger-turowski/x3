#!/usr/bin/env bash
# install-tailscale.sh — install the Tailscale client and connect to a tailnet,
# or remove it with --uninstall.
#
# Supported distros: Arch Linux, Debian, Ubuntu, openSUSE Tumbleweed,
#                   openSUSE Leap, Fedora (graceful fallback on unknown).
#
# Usage:
#   install-tailscale.sh [FLAGS]
#
# Flags:
#   --dry-run    Detect and print the plan, then exit without changes.
#   --uninstall  Stop and disable tailscaled, then remove the package.
#                Tailnet state (/var/lib/tailscale) is left untouched —
#                no 'tailscale logout', no purge of configs.
#   --check      Read-only report: installed version, tailscaled service state,
#                'tailscale status', node-key expiry fields. Touches nothing —
#                no install, no service changes, no log writes, no confirmation
#                prompt. Takes precedence over all other modes. Exits 0.
#   --yes        Skip all confirmation prompts (unattended / fleet use).
#                With TAILSCALE_AUTHKEY set, connects without interaction;
#                without it, the connect step is skipped and logged.
#   --help       Print this usage block and exit 0.
#
# Environment:
#   TAILSCALE_AUTHKEY  Pre-auth key. If set, 'tailscale up' uses it instead
#                      of the interactive browser flow. Redacted in the log.
#
# Behaviour:
#   Detects the distro via /etc/os-release, prints the detected install path
#   (native package manager vs. Tailscale's official installer), asks for
#   confirmation (unless --yes), then installs, enables tailscaled, and
#   connects (auth key if provided, else interactive 'tailscale up').
#   Idempotent: a second run on an already-installed host detects the existing
#   package/binary, skips the install, skips 'tailscale up' when the node is
#   already connected (a single-use auth key is not burned), and exits 0.
#   --uninstall on a host without Tailscale is a logged no-op that exits 0.
#   Non-interactive stdin without --yes aborts before any changes (exit 3).
#
# Log:
#   /var/log/tailscale-install.log  (appended; timestamped; needs sudo)
#   (--check writes nothing, not even the log.)
#
# Exit codes:
#   0    success (install done, skip, no-op uninstall, --dry-run, --check, --help)
#   1    environment error (running as root, /etc/os-release missing)
#   2    usage error (unrecognised flag)
#   3    aborted at the confirmation prompt, or non-interactive stdin without --yes
#   10   a command failed during install/uninstall (trap $?)
#   130  interrupted (SIGINT/SIGTERM)
set -Eeuo pipefail

LOG_FILE="/var/log/tailscale-install.log"
MUTATED=false   # flips true once the first change is committed; drives the partial-state warning

usage() { sed -n '2,/^set -/p' "$0" | grep '^#' | sed 's/^#[[:space:]]\?//'; }

DRY_RUN=false
UNINSTALL=false
CHECK=false
YES=false
for arg in "$@"; do
    case "$arg" in
        --dry-run)   DRY_RUN=true ;;
        --uninstall) UNINSTALL=true ;;
        --check)     CHECK=true ;;
        --yes|-y)    YES=true ;;
        --help|-h)   usage; exit 0 ;;
        *) echo "install-tailscale.sh: unrecognised flag '$arg'" >&2; usage >&2; exit 2 ;;
    esac
done

# --- --check mode: strictly read-only -------------------------------------------------------------------------------
# Deliberately placed before the logging helpers, ERR trap, root check, and
# os-release sourcing: it must not write to /var/log/tailscale-install.log,
# must not require /etc/os-release, and must never change anything.
if $CHECK; then
    echo "=== Tailscale check (read-only) ==="
    if command -v tailscale &>/dev/null; then
        echo "Installed:  yes ($(command -v tailscale))"
        ver=$(tailscale version 2>/dev/null | head -n1 || true)
        echo "Version:    ${ver:-unknown}"

        # Service state: is-active is queryable without root on systemd hosts.
        svc=$(systemctl is-active tailscaled.service 2>/dev/null || true)
        if [[ -n $svc ]]; then
            echo "Service:    tailscaled.service is $svc"
        fi

        # Status: try unprivileged first, fall back to sudo (may prompt).
        if status_out=$(tailscale status 2>/dev/null); then
            :
        else
            status_out=$(sudo tailscale status 2>&1) || true
        fi
        echo "--- tailscale status ---"
        echo "${status_out:-<unavailable>}"

        # Node-key expiry: the CLI exposes it inconsistently across versions,
        # so scan the JSON payload for any field whose name contains 'expir'
        # rather than assuming one fixed schema.
        if json=$(tailscale status --json 2>/dev/null) && [[ -n $json ]]; then
            if command -v jq &>/dev/null; then
                expiry=$(printf '%s' "$json" | jq -r '
                    [paths(scalars) as $p
                     | select(($p[-1] | tostring) | test("expir"; "i"))
                     | "\($p | map(tostring) | join(".")) = \(getpath($p))"
                    ] | .[]' 2>/dev/null || true)
                if [[ -n $expiry ]]; then
                    echo "Key expiry: $(printf '%s' "$expiry" | paste -sd'; ' -)"
                else
                    echo "Key expiry: no expiry field in this CLI's JSON output; check the admin console"
                fi
            else
                echo "Key expiry: install 'jq' (or check the admin console) to read node-key expiry"
            fi
        fi
    else
        echo "Installed:  no ('tailscale' not found in PATH)"
    fi
    exit 0
fi

# --- logging & error handling -------------------------------------------------------------------------------
log() {  # timestamped line -> terminal + log file
    local line
    line="[$(date '+%Y-%m-%d %H:%M:%S')] $*"
    echo "$line"
    echo "$line" | sudo tee -a "$LOG_FILE" >/dev/null
}

run() {  # log the command, then execute it
    log "+ $*"
    "$@"
}

on_error() {
    local exit_code=$? line_no=${1:-?}
    log "ERROR: command failed (exit $exit_code) at line $line_no — see above for last command run"
    # Normalise unexpected codes to 10 so config management sees one failure code.
    if [[ $exit_code -ge 10 ]]; then exit_code=10; fi
    exit "$exit_code"
}

on_exit() {
    local code=$?
    if [[ $code -ne 0 && $MUTATED == true ]]; then
        log "Exited with code $code after changes began; host may be in a partial state. The script is idempotent — re-run to converge."
    fi
}

trap 'on_error $LINENO' ERR
trap on_exit EXIT
trap 'exit 130' INT TERM

if [[ ${EUID} -eq 0 ]]; then
    echo "Run as a regular user; sudo will be prompted for where needed." >&2
    exit 1
fi

# --- detect distro -----------------------------------------------------------------------------
if [[ ! -r /etc/os-release ]]; then
    echo "Error: /etc/os-release not found; cannot detect distribution." >&2
    exit 1
fi
# shellcheck source=/dev/null
. /etc/os-release   # provides ID, ID_LIKE, VERSION_ID, PRETTY_NAME, ...

OFFICIAL_INSTALLER="curl -fsSL https://tailscale.com/install.sh"

# --- detection helpers ---------------------------------------------------------------------------
pkg_installed() {
    # Binary presence is ground truth regardless of how it got there
    # (pacman/apt/dnf/zypper, static-binary fallback, or manual install).
    command -v tailscale &>/dev/null && return 0
    case "${1:-}" in
        pacman) pacman -Qi tailscale &>/dev/null ;;
        dnf)    dnf -q list installed tailscale &>/dev/null ;;
        zypper) zypper --non-interactive info tailscale &>/dev/null ;;
        apt)    dpkg -s tailscale &>/dev/null ;;
    esac
}

pkg_available() {
    case "${1:-}" in
        dnf)    dnf -q list available tailscale &>/dev/null ;;
        zypper) zypper --non-interactive info tailscale &>/dev/null ;;
        apt)    apt-cache show tailscale &>/dev/null ;;
        *)      return 1 ;;
    esac
}

# --- detect package manager -----------------------------------------------------------------------------------
MANAGER=""
for m in pacman dnf zypper apt; do
    if command -v "$m" >/dev/null 2>&1; then
        MANAGER="$m"
        break
    fi
done

DISTRO_FAMILY="${ID:-unknown}"
[[ -n ${ID_LIKE:-} && "$DISTRO_FAMILY" == "unknown" ]] && DISTRO_FAMILY="$ID_LIKE"

ALREADY_INSTALLED=false
if [[ -n $MANAGER ]] && pkg_installed "$MANAGER"; then
    ALREADY_INSTALLED=true
fi

# --- build the plan (install or uninstall) -------------------------------------------------------------------------------
PLAN_SUMMARY=""
PLAN_BLOCK=$(cat <<EOF
=== Detected $([[ $UNINSTALL == true ]] && echo "uninstall" || echo "install") plan ===
  Distro:     ${PRETTY_NAME:-$DISTRO_FAMILY} (ID: ${ID:-?})
  Manager:    ${MANAGER:-none found}
EOF
)

if $UNINSTALL; then
    PLAN_BLOCK+="
  Steps:"
    case "$MANAGER" in
        pacman) PLAN_BLOCK+="
    - sudo systemctl disable --now tailscaled.service
    - sudo pacman -Rs tailscale   (removes package + orphaned deps; keeps state)" ;;
        apt)    PLAN_BLOCK+="
    - sudo systemctl disable --now tailscaled.service
    - sudo apt-get remove -y tailscale   (remove, not purge; config kept)" ;;
        dnf)    PLAN_BLOCK+="
    - sudo systemctl disable --now tailscaled.service
    - sudo dnf remove -y tailscale" ;;
        zypper) PLAN_BLOCK+="
    - sudo systemctl disable --now tailscaled.service
    - sudo zypper --non-interactive remove tailscale" ;;
        "")     PLAN_BLOCK+="
    - (no package manager found — cannot remove; binary left in place)" ;;
    esac
    PLAN_BLOCK+="
  Preserved:  tailnet state (/var/lib/tailscale) is NOT touched; no logout"
    PLAN_SUMMARY="uninstall requested on ${PRETTY_NAME:-$DISTRO_FAMILY}: manager=${MANAGER:-none} already_installed=$ALREADY_INSTALLED"

    if ! $ALREADY_INSTALLED; then
        echo "$PLAN_BLOCK"
        echo "tailscale does not appear to be installed; nothing to do."
        log "Uninstall requested but tailscale not installed; no-op."
        exit 0
    fi
else
    PLAN_METHOD=""
    PLAN_DETAIL=""
    case "$MANAGER" in
        pacman)
            PLAN_METHOD="native"
            PLAN_DETAIL="pacman -S --needed tailscale  (official Arch 'extra' repo)"
            ;;
        apt)
            if pkg_available apt; then
                PLAN_METHOD="native"
                PLAN_DETAIL="apt-get install tailscale  (${DISTRO_FAMILY} repos)"
            else
                PLAN_METHOD="official-installer"
                PLAN_DETAIL="$OFFICIAL_INSTALLER | sudo sh  (adds Tailscale apt repo)"
            fi
            ;;
        dnf)
            if pkg_available dnf; then
                PLAN_METHOD="native"
                PLAN_DETAIL="dnf install tailscale  (configured Fedora repos)"
            else
                PLAN_METHOD="official-installer"
                PLAN_DETAIL="$OFFICIAL_INSTALLER | sudo sh  (adds Tailscale dnf repo)"
            fi
            ;;
        zypper)
            if pkg_available zypper; then
                PLAN_METHOD="native"
                PLAN_DETAIL="zypper install tailscale  (configured openSUSE repos)"
            else
                PLAN_METHOD="official-installer"
                PLAN_DETAIL="$OFFICIAL_INSTALLER | sudo sh  (zypper repo or static binary)"
            fi
            ;;
        "")
            PLAN_METHOD="official-installer"
            PLAN_DETAIL="$OFFICIAL_INSTALLER | sudo sh  (auto-detects package manager)"
            ;;
    esac
    if $ALREADY_INSTALLED; then
        PLAN_BLOCK+="
  Method:     skip — 'tailscale' already installed"
    else
        PLAN_BLOCK+="
  Method:     $PLAN_METHOD
  Command:    $PLAN_DETAIL"
    fi
    PLAN_BLOCK+="
  Daemon:     systemctl enable --now tailscaled.service
  Connect:    $(if [[ -n ${TAILSCALE_AUTHKEY:-} ]]; then echo "tailscale up --authkey=<redacted> (skipped if already connected)"; else echo "interactive 'tailscale up' (auth URL)"; fi)"
    PLAN_SUMMARY="install plan detected on ${PRETTY_NAME:-$DISTRO_FAMILY}: method=$PLAN_METHOD detail='$PLAN_DETAIL' already_installed=$ALREADY_INSTALLED"
fi

# --- print the plan and confirm -----------------------------------------------------------------------------------
echo "$PLAN_BLOCK"
log "$PLAN_SUMMARY"

PROCEED=true
if $DRY_RUN; then
    PROCEED=false
    echo "(--dry-run: showing plan only)"
    log "Dry run requested; aborting before any changes."
elif $YES; then
    log "--yes: proceeding without confirmation."
elif [[ ! -t 0 ]]; then
    PROCEED=false
    log "stdin is not a terminal and --yes not set; aborting without changes (use --yes for unattended runs)."
else
    read -rp "Proceed with this plan? [Y/n] " reply
    if [[ ${reply,,} == n* ]]; then
        PROCEED=false
        log "User declined the plan; aborting with no changes."
    else
        log "User confirmed the plan."
    fi
fi

if ! $PROCEED; then
    echo "Aborted; nothing was changed."
    if [[ $DRY_RUN == false ]]; then exit 3; fi
    exit 0
fi

# --- execute -------------------------------------------------------------------------------------------------
MUTATED=true   # from here on, failures may leave a partial state; on_exit will note it
if $UNINSTALL; then
    log "Disabling and stopping tailscaled..."
    run sudo systemctl disable --now tailscaled.service
    case "$MANAGER" in
        pacman) run sudo pacman -Rs --noconfirm tailscale ;;
        apt)    run sudo apt-get remove -y tailscale ;;
        dnf)    run sudo dnf remove -y tailscale ;;
        zypper) run sudo zypper --non-interactive remove tailscale ;;
        "")     log "No package manager available; binary left in place." ;;
    esac
    log "Uninstall complete; tailnet state preserved (reinstall resumes the same node identity if state was kept)."
else
    if ! $ALREADY_INSTALLED; then
        case "$PLAN_METHOD" in
            native)
                case "$MANAGER" in
                    pacman) run sudo pacman -S --needed tailscale ;;
                    apt)    run sudo apt-get update
                            run sudo apt-get install -y tailscale ;;
                    dnf)    run sudo dnf install -y tailscale ;;
                    zypper) run sudo zypper --non-interactive install tailscale ;;
                esac
                ;;
            official-installer)
                log "+ $OFFICIAL_INSTALLER | sudo sh"
                run sudo sh -c "$OFFICIAL_INSTALLER | sh"
                ;;
        esac
    fi

    # --- daemon -----------------------------------------------------------------------------------------------------
    log "Enabling and starting tailscaled..."
    run sudo systemctl enable --now tailscaled.service

    # --- connect ---------------------------------------------------------------------------------------------------------
    # Second run must be a clean no-op: if the node is already connected, never
    # run 'tailscale up' again — re-running it with a single-use auth key would
    # fail and turn the no-op into an error.
    backend=$(tailscale status --backend 2>/dev/null || sudo tailscale status --backend 2>/dev/null || echo unknown)
    if [[ -n ${TAILSCALE_AUTHKEY:-} ]]; then
        if [[ $backend == "Running" ]]; then
            log "Already connected to the tailnet (backend state: Running); skipping 'tailscale up' (no-op)."
            log "=== tailscale status ==="
            tailscale status | sudo tee -a "$LOG_FILE" >/dev/null
            tailscale status
        else
            log "Connecting with TAILSCALE_AUTHKEY (redacted)..."
            log "+ sudo tailscale up --authkey=********"   # deliberately NOT run(): keeps the key out of the log
            sudo tailscale up --authkey="$TAILSCALE_AUTHKEY"
            log "=== tailscale status ==="
            tailscale status | sudo tee -a "$LOG_FILE" >/dev/null
            tailscale status
        fi
    elif $YES; then
        log "Connect skipped: --yes set but TAILSCALE_AUTHKEY not provided. Run 'sudo tailscale up' later."
    elif [[ ! -t 0 ]]; then
        log "Connect skipped: non-interactive stdin and no TAILSCALE_AUTHKEY. Run 'sudo tailscale up' later."
    else
        echo
        echo "Ready to connect to your Tailscale network."
        read -rp "Run 'tailscale up' now? [Y/n] " reply
        if [[ ! ${reply,,} =~ ^n ]]; then
            log "Running: sudo tailscale up"
            run sudo tailscale up   # prints the auth URL for browser login
            echo
            log "=== tailscale status ==="
            tailscale status | sudo tee -a "$LOG_FILE" >/dev/null
            tailscale status
        else
            log "Skipped 'tailscale up' at user's choice."
        fi
    fi
fi

log "=== Done ==="

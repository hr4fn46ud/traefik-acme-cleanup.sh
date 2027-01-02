#!/usr/bin/env bash
set -Eeuo pipefail

# Every file created here may contain private keys.
umask 077

readonly VERSION="1.1.2"
readonly PROGRAM_NAME="traefik-acme-cleanup.sh"

# Defaults match a standard Pangolin installation. Environment overrides are
# useful for non-standard deployments and automated tests.
ACME_FILE="${ACME_FILE:-/opt/pangolin/config/letsencrypt/acme.json}"
readonly PRESERVE_FILE="${PRESERVE_FILE:-/opt/pangolin/traefik-admin-preserve.txt}"
readonly TRAEFIK_CONTAINER="${TRAEFIK_CONTAINER:-traefik}"
readonly TRAEFIK_API_BASE="${TRAEFIK_API_URL:-http://127.0.0.1:8080}"
# Certificates with at least one wildcard name (for example "*.example.com")
# are kept by default: wildcard names never appear in Host() rules, and a
# wildcard issued by a DNS-01 resolver may live in the standard store.
# Set to "0" to include wildcard certificates in the orphan analysis.
readonly PROTECT_WILDCARDS="${PROTECT_WILDCARDS:-1}"
# Timestamped backups to keep after successful delete runs. "0" keeps all.
readonly KEEP_BACKUPS="${KEEP_BACKUPS:-0}"
# Refuse to remove more than this share of the store without --force.
readonly MAX_REMOVE_PERCENT="${MAX_REMOVE_PERCENT:-30}"
# Routers requested per API page. Traefik returns only 100 by default.
readonly ROUTERS_PER_PAGE=1000
# Checks for a responding Traefik API after the restart, two seconds apart.
readonly READY_ATTEMPTS=30

usage() {
    cat <<EOF
Usage: $PROGRAM_NAME [OPTIONS]

Remove orphaned certificates from Traefik's standard ACME store in a
Pangolin Docker deployment. Without options the script performs a dry run;
use --delete only after reviewing the reported certificates.

Options:
  -d, --delete     Remove the reviewed orphaned certificates
  -n, --dry-run    Report only, change nothing (default)
      --force      With --delete: ignore MAX_REMOVE_PERCENT and also allow
                   removing ALL certificates
  -h, --help       Show this help and exit
  -V, --version    Show the version and exit

Environment overrides:
  ACME_FILE           ACME store to clean
                      (default: /opt/pangolin/config/letsencrypt/acme.json)
  PRESERVE_FILE       Manually protected domains, required for --delete
                      (default: /opt/pangolin/traefik-admin-preserve.txt)
  TRAEFIK_CONTAINER   Traefik container name (default: traefik)
  TRAEFIK_API_URL     Traefik internal API base URL
                      (default: http://127.0.0.1:8080)
  PROTECT_WILDCARDS   Keep wildcard certificates automatically, 1 or 0
                      (default: 1)
  KEEP_BACKUPS        Timestamped backups to keep, 0 keeps all (default: 0)
  MAX_REMOVE_PERCENT  Largest share of the store, 0 to 100, that --delete
                      may remove without --force (default: 30)
EOF
}

MODE="dry-run"
FORCE=0

for arg in "$@"; do
    case "$arg" in
        --delete|-d) MODE="delete" ;;
        --dry-run|-n) MODE="dry-run" ;;
        --force) FORCE=1 ;;
        --help|-h) usage; exit 0 ;;
        --version|-V) printf '%s %s\n' "$PROGRAM_NAME" "$VERSION"; exit 0 ;;
        *)
            printf 'ERROR: Unknown argument: %s\n\n' "$arg" >&2
            usage >&2
            exit 1
            ;;
    esac
done

if (( FORCE )) && [[ "$MODE" != "delete" ]]; then
    echo "ERROR: --force is only accepted together with --delete." >&2
    exit 1
fi

if [[ ! "$PROTECT_WILDCARDS" =~ ^[01]$ ]]; then
    printf 'ERROR: PROTECT_WILDCARDS must be 0 or 1, got: %s\n' "$PROTECT_WILDCARDS" >&2
    exit 1
fi
if [[ ! "$KEEP_BACKUPS" =~ ^(0|[1-9][0-9]{0,5})$ ]]; then
    printf 'ERROR: KEEP_BACKUPS must be a whole number, got: %s\n' "$KEEP_BACKUPS" >&2
    exit 1
fi
if [[ ! "$MAX_REMOVE_PERCENT" =~ ^(0|[1-9][0-9]?|100)$ ]]; then
    printf 'ERROR: MAX_REMOVE_PERCENT must be 0 to 100, got: %s\n' "$MAX_REMOVE_PERCENT" >&2
    exit 1
fi

WORK_DIR="$(mktemp -d)"
INSTALL_CANDIDATE=""
BACKUP=""
# State flags for the rollback during the critical write phase.
TRAEFIK_STOPPED=0
STORE_REPLACED=0

# Return to the original store and a running Traefik. Called only from the EXIT
# trap, so it covers signals, reported errors and unexpected command failures.
rollback() {
    if (( STORE_REPLACED )); then
        echo "Restoring the backup..." >&2
    fi
    # An interrupted "docker stop" may still be in progress, and a running
    # Traefik would overwrite a restored store. Wait until it is really down.
    docker stop "$TRAEFIK_CONTAINER" >/dev/null 2>&1

    if (( STORE_REPLACED )); then
        INSTALL_CANDIDATE="${ACME_FILE}.tmp.$$"
        if ! cp -a -- "$BACKUP" "$INSTALL_CANDIDATE" \
            || ! mv -f -- "$INSTALL_CANDIDATE" "$ACME_FILE"; then
            printf 'CRITICAL: Backup restoration failed. Backup: %s\n' "$BACKUP" >&2
        fi
    fi

    echo "Starting Traefik..." >&2
    if ! docker start "$TRAEFIK_CONTAINER" >/dev/null 2>&1; then
        echo "CRITICAL: Traefik could not be restarted." >&2
    fi
}

on_exit() {
    local status=$?
    # The terminal may be gone (closed SSH session). Neither a failing message
    # nor a further signal may prevent the rollback.
    set +e
    trap '' INT TERM HUP PIPE
    if (( TRAEFIK_STOPPED )); then
        rollback
    fi
    rm -rf -- "$WORK_DIR"
    if [[ -n "$INSTALL_CANDIDATE" ]]; then
        rm -f -- "$INSTALL_CANDIDATE"
    fi
    exit "$status"
}

signal_handler() {
    printf '\nWARNING: Received SIG%s; exiting safely.\n' "$1" >&2 || true
    exit 1
}

trap on_exit EXIT
trap 'signal_handler INT' INT
trap 'signal_handler TERM' TERM
trap 'signal_handler HUP' HUP

readonly ACTIVE="$WORK_DIR/active-domains.txt"
readonly ACTIVE_JSON="$WORK_DIR/active-domains.json"
readonly NEW_ACME="$WORK_DIR/acme.json.new"
readonly OTHER_NAMES="$WORK_DIR/other-names.txt"
readonly ROUTERS_FILE="$WORK_DIR/routers.json"
readonly TCP_ROUTERS_FILE="$WORK_DIR/tcp-routers.json"
readonly ROUTER_PAGES="$WORK_DIR/router-pages.json"
readonly OVERVIEW_FILE="$WORK_DIR/overview.json"
readonly ORPHANS="$WORK_DIR/orphans.json"
readonly PRESERVED_DOMAINS="$WORK_DIR/preserve-domains.txt"
readonly OVERVIEW_URL="${TRAEFIK_API_BASE%/}/api/overview"

echo "Pangolin / Traefik ACME Cleanup v$VERSION"
echo "========================================"
echo

# Check host-side requirements.
for command_name in docker jq grep sed sort stat wc cp chmod chown date mv tr mktemp readlink rm sleep; do
    if ! command -v "$command_name" >/dev/null 2>&1; then
        echo "ERROR: Required command not found: $command_name" >&2
        exit 1
    fi
done

if [[ ! -f "$ACME_FILE" ]]; then
    printf 'ERROR: ACME store not found:\n       %s\n' "$ACME_FILE" >&2
    exit 1
fi

# Work on the real file. Replacing a symlink would leave the actual store
# untouched, and its backup would only be another link.
ACME_FILE="$(readlink -f -- "$ACME_FILE")"
readonly ACME_FILE

if ! jq empty "$ACME_FILE" 2>/dev/null; then
    echo "ERROR: The existing ACME store is not valid JSON." >&2
    exit 1
fi

if ! jq -e '.letsencrypt.Certificates | arrays' "$ACME_FILE" >/dev/null 2>&1; then
    echo "ERROR: .letsencrypt.Certificates was not found in the ACME store." >&2
    exit 1
fi

# The Traefik API is queried inside the container; no dashboard exposure is
# required. The container image must provide wget.
if ! docker inspect "$TRAEFIK_CONTAINER" >/dev/null 2>&1; then
    printf 'ERROR: Traefik container not found:\n       %s\n' "$TRAEFIK_CONTAINER" >&2
    exit 1
fi

if [[ "$(docker inspect -f '{{.State.Running}}' "$TRAEFIK_CONTAINER")" != "true" ]]; then
    echo "ERROR: The Traefik container is not running." >&2
    exit 1
fi

echo "Reading active Traefik routers..."

api_get() {
    if ! docker exec "$TRAEFIK_CONTAINER" wget -qO- "$1"; then
        echo "ERROR: Unable to query the Traefik API inside the container." >&2
        echo "       Check that the container provides wget and that the internal" >&2
        printf '       API listens on:\n         %s\n' "$1" >&2
        exit 1
    fi
}

api_get "$OVERVIEW_URL" > "$OVERVIEW_FILE"

# Write all routers of one protocol ("http" or "tcp") to a file. The router
# list is paginated. A missing page would make active certificates look
# orphaned, so the result is checked against Traefik's own router total.
fetch_routers() {
    local protocol="$1" target="$2" total count page
    if ! total="$(jq -er --arg protocol "$protocol" \
        '.[$protocol].routers.total | numbers' "$OVERVIEW_FILE" 2>/dev/null)"; then
        printf 'ERROR: The Traefik API did not report a %s router total.\n' "$protocol" >&2
        exit 1
    fi

    : > "$ROUTER_PAGES"
    for (( page = 1; (page - 1) * ROUTERS_PER_PAGE < total; page++ )); do
        api_get "${TRAEFIK_API_BASE%/}/api/$protocol/routers?page=$page&per_page=$ROUTERS_PER_PAGE" \
            >> "$ROUTER_PAGES"
    done

    if ! jq -es 'all(.[]; type == "array")' "$ROUTER_PAGES" >/dev/null 2>&1; then
        echo "ERROR: The Traefik API did not return a JSON array." >&2
        exit 1
    fi
    jq -s 'add // [] | unique_by(.name)' "$ROUTER_PAGES" > "$target"

    count="$(jq 'length' "$target")"
    if (( count != total )); then
        printf 'ERROR: Incomplete %s router list: received %s of %s; cleanup aborted.\n' \
            "$protocol" "$count" "$total" >&2
        echo "       The configuration may just have changed. Please try again." >&2
        exit 1
    fi
}

fetch_routers http "$ROUTERS_FILE"
fetch_routers tcp "$TCP_ROUTERS_FILE"

ROUTER_COUNT="$(jq 'length' "$ROUTERS_FILE")"
readonly ROUTER_COUNT
TCP_ROUTER_COUNT="$(jq 'length' "$TCP_ROUTERS_FILE")"
readonly TCP_ROUTER_COUNT
if (( ROUTER_COUNT == 0 )); then
    echo "ERROR: Traefik reports zero routers; cleanup aborted." >&2
    exit 1
fi

# Extract every quoted name from the given matcher, including matchers with
# multiple arguments. Like Traefik, accept any letter case, whitespace before
# the parenthesis, and both backticks and double quotes.
# shellcheck disable=SC2016
readonly MATCHER_NAMES='
    def matcher_names($matcher):
        (.rule // "")
        | scan("(?i)\\b(?:" + $matcher + ")\\s*\\([^)]*\\)")
        | scan("`[^`]+`|\"[^\"]+\"")
        | .[1:-1];
'

# HostHeader() is an alias of Host() in the Traefik v2 rule syntax.
# HostRegexp() rules are deliberately excluded.
jq -r "$MATCHER_NAMES"'.[] | matcher_names("Host|HostHeader")' "$ROUTERS_FILE" \
    | tr '[:upper:]' '[:lower:]' \
    | sort -u > "$ACTIVE"

TRAEFIK_HOST_COUNT="$(wc -l < "$ACTIVE" | tr -d ' ')"
readonly TRAEFIK_HOST_COUNT
if (( TRAEFIK_HOST_COUNT == 0 )); then
    echo "ERROR: No active Host() domains were detected; cleanup aborted." >&2
    exit 1
fi

# Certificates are also requested for the names in tls.domains and for the
# HostSNI() names of TCP routers. HostSNI(`*`) is a catch-all, not a name.
jq -rs "$MATCHER_NAMES"'
    (.[][] | .tls.domains[]? | .main, .sans[]?),
    (.[1][] | matcher_names("HostSNI"))
    | strings
    | select(. != "" and . != "*")
' "$ROUTERS_FILE" "$TCP_ROUTERS_FILE" \
    | tr '[:upper:]' '[:lower:]' \
    | sort -u > "$OTHER_NAMES"
OTHER_COUNT="$(wc -l < "$OTHER_NAMES" | tr -d ' ')"
readonly OTHER_COUNT

PRESERVE_COUNT=0
if [[ -f "$PRESERVE_FILE" ]]; then
    if ! sed 's/#.*$//;s/^[[:space:]]*//;s/[[:space:]]*$//;/^$/d' "$PRESERVE_FILE" \
        | tr '[:upper:]' '[:lower:]' \
        | sort -u > "$PRESERVED_DOMAINS"; then
        echo "ERROR: The preserve file could not be read." >&2
        exit 1
    fi

    # An entry that is not a DNS name never matches and would protect nothing.
    if INVALID_ENTRIES="$(grep -vE '^(\*\.)?[a-z0-9_-]+(\.[a-z0-9_-]+)*$' "$PRESERVED_DOMAINS")"; then
        printf 'ERROR: Invalid entries in the preserve file:\n%s\n' "$INVALID_ENTRIES" >&2
        echo "       Enter one exact DNS name per line." >&2
        exit 1
    fi
    PRESERVE_COUNT="$(wc -l < "$PRESERVED_DOMAINS" | tr -d ' ')"
elif [[ "$MODE" == "delete" ]]; then
    printf 'ERROR: Preserve file not found; cleanup aborted:\n       %s\n' "$PRESERVE_FILE" >&2
    echo "       Check the path, or create an empty file if nothing needs protection." >&2
    exit 1
else
    : > "$PRESERVED_DOMAINS"
    echo
    printf 'WARNING: Preserve file not found:\n         %s\n' "$PRESERVE_FILE" >&2
    echo "Continuing without manually preserved domains; --delete will refuse." >&2
fi

sort -u -o "$ACTIVE" "$ACTIVE" "$OTHER_NAMES" "$PRESERVED_DOMAINS"

ACTIVE_COUNT="$(wc -l < "$ACTIVE" | tr -d ' ')"
readonly ACTIVE_COUNT

# HostRegexp routers commonly belong to a separate DNS-01 resolver. They are
# displayed for review, but their wildcard names cannot be inferred safely.
REGEXP_ROUTERS="$(
    jq -r '
        .[]
        | select((.rule // "") | test("HostRegexp"; "i"))
        | [.name, .rule, (.tls.certResolver // "none")]
        | @tsv
    ' "$ROUTERS_FILE"
)"

if [[ -n "$REGEXP_ROUTERS" ]]; then
    echo
    echo "HostRegexp routers detected"
    echo "---------------------------"
    echo "$REGEXP_ROUTERS"
    echo
    echo "NOTE: Wildcard certificates are often stored by a separate custom"
    echo "DNS-01 resolver. Additional ACME stores will not be modified."
fi

jq -R . < "$ACTIVE" | jq -s . > "$ACTIVE_JSON"

CERT_COUNT="$(jq '.letsencrypt.Certificates | length' "$ACME_FILE")"
readonly CERT_COUNT

# A certificate is kept when at least one of its main/SAN names is active or
# manually preserved, or - unless wildcard protection is disabled - when it
# contains a wildcard name. The certificates rejected here are reported, and
# exactly those are removed later.
# The dollar-prefixed identifiers below belong to jq, not to the shell.
# shellcheck disable=SC2016
readonly KEEP_FILTER='
    ([.domain.main] + (.domain.sans // []) | map(ascii_downcase)) as $names
    | (($names | map(. as $name | ($active[0] | index($name)) != null)) | any)
      or ($wildcards == "1" and (($names | map(startswith("*."))) | any))
'

# shellcheck disable=SC2016
readonly WILDCARD_FILTER='
    ([.domain.main] + (.domain.sans // []) | map(ascii_downcase))
    | map(startswith("*."))
    | any
'

WILDCARD_COUNT="$(
    jq "[.letsencrypt.Certificates[] | select($WILDCARD_FILTER)] | length" \
        "$ACME_FILE"
)"
readonly WILDCARD_COUNT

jq --slurpfile active "$ACTIVE_JSON" \
    --arg wildcards "$PROTECT_WILDCARDS" \
    "[.letsencrypt.Certificates[] | select(($KEEP_FILTER) | not) | .domain]" \
    "$ACME_FILE" > "$ORPHANS"
ORPHAN_COUNT="$(jq 'length' "$ORPHANS")"
readonly ORPHAN_COUNT

echo
echo "Summary"
echo "-------"
printf "Traefik routers:            %s\n" "$ROUTER_COUNT"
printf "Traefik TCP routers:        %s\n" "$TCP_ROUTER_COUNT"
printf "Active Host() domains:      %s\n" "$TRAEFIK_HOST_COUNT"
printf "TLS and TCP names:          %s\n" "$OTHER_COUNT"
printf "Preserved domains:          %s\n" "$PRESERVE_COUNT"
printf "Effective protected names:  %s\n" "$ACTIVE_COUNT"
if (( PROTECT_WILDCARDS )); then
    printf "Wildcard protection:        on (%s)\n" "$WILDCARD_COUNT"
else
    printf "Wildcard protection:        off (%s)\n" "$WILDCARD_COUNT"
fi
printf "Certificates in store:      %s\n" "$CERT_COUNT"
printf "Orphaned certificates:      %s\n" "$ORPHAN_COUNT"

if (( PRESERVE_COUNT > 0 )); then
    echo
    echo "Manually preserved domains"
    echo "--------------------------"
    cat "$PRESERVED_DOMAINS"
fi

if (( WILDCARD_COUNT > 0 )); then
    echo
    if (( PROTECT_WILDCARDS )); then
        echo "Wildcard certificates (kept automatically)"
        echo "------------------------------------------"
    else
        echo "WARNING: Wildcard protection is disabled; these can be removed:" >&2
        echo "---------------------------------------------------------------" >&2
    fi
    jq -r "[.letsencrypt.Certificates[] | select($WILDCARD_FILTER) | .domain.main] \
| unique | .[]" "$ACME_FILE" | sort
fi

echo
echo "Orphaned certificates"
echo "---------------------"
if (( ORPHAN_COUNT == 0 )); then
    echo "None."
else
    jq -r '
        .[]
        | if ((.sans // []) | length) > 0
          then "\(.main) [SANs: \(.sans | join(", "))]"
          else .main
          end
    ' "$ORPHANS" | sort
fi

OVER_LIMIT=0
if (( ORPHAN_COUNT * 100 > CERT_COUNT * MAX_REMOVE_PERCENT )); then
    OVER_LIMIT=1
fi

if [[ "$MODE" == "dry-run" ]]; then
    echo
    echo "DRY RUN ONLY"
    echo "------------"
    echo "No files were modified."
    if (( ORPHAN_COUNT > 0 )); then
        echo
        echo "After reviewing the list, remove these certificates with:"
        echo "  sudo ./$PROGRAM_NAME --delete"
        if (( OVER_LIMIT )); then
            echo
            echo "NOTE: This is more than $MAX_REMOVE_PERCENT% of the store. --delete will refuse"
            echo "unless MAX_REMOVE_PERCENT is raised or --force is given."
        fi
    fi
    exit 0
fi

if (( ORPHAN_COUNT == 0 )); then
    echo
    echo "Nothing to remove."
    exit 0
fi

# Refuse an empty resulting store. This also catches a broken active-domain
# discovery before it can destroy all certificates. --force is the explicit,
# documented override for administrators who really intend this.
if (( ORPHAN_COUNT >= CERT_COUNT )) && (( ! FORCE )); then
    echo "ERROR: Cleanup would remove all certificates; safety abort." >&2
    echo "       If removing every certificate is intended, use:" >&2
    echo "         sudo ./$PROGRAM_NAME --delete --force" >&2
    exit 1
fi

# A large share of orphans often means incomplete routers, for example when
# Traefik started while Pangolin was unavailable.
if (( OVER_LIMIT )) && (( ! FORCE )); then
    printf 'ERROR: Cleanup would remove %s of %s certificates, more than %s%%; safety abort.\n' \
        "$ORPHAN_COUNT" "$CERT_COUNT" "$MAX_REMOVE_PERCENT" >&2
    echo "       If the list is correct, raise MAX_REMOVE_PERCENT or use --force." >&2
    exit 1
fi

fail() {
    printf '\nERROR: %s\n' "$1" >&2
    exit 1
}

# From here on, every exit runs the rollback until the flags are cleared.
echo
echo "Stopping Traefik..."
trap 'signal_handler PIPE' PIPE
TRAEFIK_STOPPED=1
if ! docker stop "$TRAEFIK_CONTAINER" >/dev/null; then
    fail "Traefik could not be stopped; the ACME store was not changed."
fi

# Traefik may have written the store since the report, so the backup and the
# cleaned copy are created only now that it is stopped.
ORIGINAL_OWNER="$(stat -c '%u:%g' "$ACME_FILE")"
readonly ORIGINAL_OWNER
ORIGINAL_MODE="$(stat -c '%a' "$ACME_FILE")"
readonly ORIGINAL_MODE
TIMESTAMP="$(date +%Y%m%d-%H%M%S)"
readonly TIMESTAMP
BACKUP="${ACME_FILE}.bak-${TIMESTAMP}"
readonly BACKUP

echo
printf 'Creating backup:\n  %s\n' "$BACKUP"
cp -a -- "$ACME_FILE" "$BACKUP"

echo
echo "Generating cleaned ACME store..."
# Remove only what was reported. Certificates issued since then are kept.
# shellcheck disable=SC2016
readonly REPORTED_FILTER='.domain as $domain | any($orphans[0][]; . == $domain)'
BEFORE_COUNT="$(jq '.letsencrypt.Certificates | length' "$BACKUP")"
readonly BEFORE_COUNT
REMOVE_COUNT="$(
    jq --slurpfile orphans "$ORPHANS" \
        "[.letsencrypt.Certificates[] | select($REPORTED_FILTER)] | length" \
        "$BACKUP"
)"
readonly REMOVE_COUNT
readonly EXPECTED_COUNT=$(( BEFORE_COUNT - REMOVE_COUNT ))

jq --slurpfile orphans "$ORPHANS" \
    ".letsencrypt.Certificates |= map(select(($REPORTED_FILTER) | not))" \
    "$BACKUP" > "$NEW_ACME"

NEW_COUNT="$(jq '.letsencrypt.Certificates | length' "$NEW_ACME")"
readonly NEW_COUNT
if (( NEW_COUNT != EXPECTED_COUNT )); then
    fail "Certificate count validation failed. Expected $EXPECTED_COUNT, got $NEW_COUNT."
fi

echo
echo "Validation successful:"
printf "  Before:  %s\n  Remove:  %s\n  After:   %s\n" \
    "$BEFORE_COUNT" "$REMOVE_COUNT" "$NEW_COUNT"

# Prepare permissions before the atomic rename, so a partial copy never becomes
# the live store. The candidate resides on the same filesystem as acme.json.
INSTALL_CANDIDATE="${ACME_FILE}.tmp.$$"
if ! cp -- "$NEW_ACME" "$INSTALL_CANDIDATE" \
    || ! chown "$ORIGINAL_OWNER" "$INSTALL_CANDIDATE" \
    || ! chmod "$ORIGINAL_MODE" "$INSTALL_CANDIDATE"; then
    fail "The cleaned ACME store could not be installed."
fi
# Best-effort durability before the atomic rename. On systems whose sync(1)
# ignores file operands this is a no-op that must not fail the installation.
sync "$INSTALL_CANDIDATE" 2>/dev/null || true
# Set the flag first: restoring an unchanged store is harmless, missing a
# replaced one is not.
STORE_REPLACED=1
if ! mv -f -- "$INSTALL_CANDIDATE" "$ACME_FILE"; then
    fail "The cleaned ACME store could not be installed."
fi
INSTALL_CANDIDATE=""

if ! FINAL_COUNT="$(jq '.letsencrypt.Certificates | length' "$ACME_FILE" 2>/dev/null)"; then
    fail "Final ACME store validation failed."
fi
readonly FINAL_COUNT
if (( FINAL_COUNT != EXPECTED_COUNT )); then
    fail "The final certificate count is incorrect."
fi

echo
echo "Starting Traefik..."
if ! docker start "$TRAEFIK_CONTAINER" >/dev/null; then
    fail "Traefik did not start with the cleaned ACME store."
fi

echo "Waiting for the Traefik API..."
TRAEFIK_READY=0
for (( attempt = 0; attempt < READY_ATTEMPTS; attempt++ )); do
    sleep 2
    if docker exec "$TRAEFIK_CONTAINER" wget -q -T 5 -O- "$OVERVIEW_URL" >/dev/null 2>&1; then
        TRAEFIK_READY=1
        break
    fi
done
if (( ! TRAEFIK_READY )); then
    fail "The Traefik API does not respond after the restart."
fi

# The new store is installed and validated; late interrupts no longer roll back.
TRAEFIK_STOPPED=0
STORE_REPLACED=0

# Optional retention for the timestamped backups; "0" keeps everything.
if (( KEEP_BACKUPS > 0 )); then
    # The timestamp in the name decides. The modification time is copied from
    # the store and may be old. The new backup is never a candidate.
    old_backups=()
    for file in "$ACME_FILE".bak-[0-9]*-[0-9]*; do
        if [[ "$file" != "$BACKUP" && -f "$file" ]]; then
            old_backups+=("$file")
        fi
    done
    prune_count=$(( ${#old_backups[@]} - KEEP_BACKUPS + 1 ))
    if (( prune_count < 0 )); then
        prune_count=0
    fi
    old_backups=("${old_backups[@]:0:prune_count}")
    if (( ${#old_backups[@]} > 0 )); then
        echo
        echo "Pruning old backups (keeping $KEEP_BACKUPS):"
        printf '  %s\n' "${old_backups[@]}"
        rm -f -- "${old_backups[@]}"
    fi
fi

echo
echo "Cleanup complete"
echo "================"
printf "Before:     %s certificates\n" "$BEFORE_COUNT"
printf "Removed:    %s certificates\n" "$REMOVE_COUNT"
printf "Remaining:  %s certificates\n" "$FINAL_COUNT"
printf "\nBackup:\n  %s\n" "$BACKUP"
printf "\nPreserve file:\n  %s\n" "$PRESERVE_FILE"
echo
echo "No additional custom-resolver ACME store was modified."

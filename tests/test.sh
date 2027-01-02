#!/usr/bin/env bash
set -Eeuo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
readonly ROOT_DIR
readonly SCRIPT="$ROOT_DIR/traefik-acme-cleanup.sh"
readonly FIXTURES="$ROOT_DIR/tests/fixtures"
TEST_DIR="$(mktemp -d)"
trap 'rm -rf -- "$TEST_DIR"' EXIT

fail() {
    printf 'FAIL: %s\n' "$1" >&2
    exit 1
}

assert_contains() {
    local file="$1"
    local expected="$2"
    grep -Fq -- "$expected" "$file" \
        || fail "Expected '$expected' in $file"
}

expect_failure() {
    local description="$1"
    shift
    if "$@" > "$TEST_DIR/last-failure.txt" 2>&1; then
        fail "Expected a non-zero exit code: $description"
    fi
}

count_backups() {
    find "$1" -maxdepth 1 -name 'acme.json.bak-*' | wc -l | tr -d ' '
}

mkdir -p "$TEST_DIR/bin"

cat > "$TEST_DIR/bin/docker" <<'EOF'
#!/usr/bin/env bash
set -eu
printf '%s\n' "$*" >> "$DOCKER_LOG"
case "$1" in
    inspect)
        if [[ "${2:-}" == "-f" ]]; then
            cat "$DOCKER_STATE"
        fi
        ;;
    exec)
        # Behave like Traefik: 100 routers per page unless requested otherwise.
        url="${*: -1}"
        case "$url" in
            */api/overview)
                if [[ -n "${API_DOWN_AFTER_START:-}" ]] && grep -q '^start ' "$DOCKER_LOG"; then
                    exit 1
                fi
                jq --arg fake "${FAKE_ROUTER_TOTAL:-}" --slurpfile tcp "$TCP_ROUTERS_FIXTURE" \
                    '{http: {routers: {total: (if $fake == "" then length else ($fake | tonumber) end)}},
                      tcp: {routers: {total: ($tcp[0] | length)}}}' \
                    "$ROUTERS_FIXTURE"
                ;;
            *)
                fixture="$ROUTERS_FIXTURE"
                [[ "$url" == */api/tcp/* ]] && fixture="$TCP_ROUTERS_FIXTURE"
                page=1
                per_page=100
                [[ "$url" =~ [?\&]page=([0-9]+) ]] && page="${BASH_REMATCH[1]}"
                [[ "$url" =~ per_page=([0-9]+) ]] && per_page="${BASH_REMATCH[1]}"
                jq --argjson page "$page" --argjson size "$per_page" \
                    '.[(($page - 1) * $size):($page * $size)]' "$fixture"
                ;;
        esac
        ;;
    stop)
        printf 'false\n' > "$DOCKER_STATE"
        if [[ -n "${STOP_HOOK:-}" ]]; then
            bash -c "$STOP_HOOK"
        fi
        ;;
    start)
        printf 'true\n' > "$DOCKER_STATE"
        ;;
    *) exit 2 ;;
esac
EOF

cat > "$TEST_DIR/bin/sleep" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF

cat > "$TEST_DIR/bin/stat" <<'EOF'
#!/usr/bin/env bash
set -eu
if [[ "$(uname -s)" == "Darwin" ]]; then
    case "$2" in
        %u:%g) exec /usr/bin/stat -f '%u:%g' "$3" ;;
        %a) exec /usr/bin/stat -f '%Lp' "$3" ;;
    esac
fi
exec /usr/bin/stat "$@"
EOF

chmod +x "$TEST_DIR/bin/docker" "$TEST_DIR/bin/sleep" "$TEST_DIR/bin/stat"

export PATH="$TEST_DIR/bin:$PATH"
export DOCKER_LOG="$TEST_DIR/docker.log"
export DOCKER_STATE="$TEST_DIR/docker.state"
export ROUTERS_FIXTURE="$FIXTURES/routers.json"
export TCP_ROUTERS_FIXTURE="$TEST_DIR/tcp-routers.json"
printf '[]\n' > "$TCP_ROUTERS_FIXTURE"
printf 'true\n' > "$DOCKER_STATE"
: > "$DOCKER_LOG"

run_case() {
    local case_name="$1"
    local case_dir="$TEST_DIR/$case_name"
    mkdir -p "$case_dir"
    cp "$FIXTURES/acme.json" "$case_dir/acme.json"
    printf '# Keep while offline\nPRESERVED.EXAMPLE.COM\n' > "$case_dir/preserve.txt"
    printf '%s\n' "$case_dir"
}

# ---------------------------------------------------------------- help/version

bash "$SCRIPT" --help > "$TEST_DIR/help.txt" 2>&1 \
    || fail "--help exited non-zero"
assert_contains "$TEST_DIR/help.txt" "Usage:"
assert_contains "$TEST_DIR/help.txt" "--dry-run"
assert_contains "$TEST_DIR/help.txt" "TRAEFIK_API_URL"

assert_contains <(bash "$SCRIPT" --version) "1.1.2"

# ------------------------------------------------------------ argument parsing

expect_failure "unknown argument" bash "$SCRIPT" --bogus
assert_contains "$TEST_DIR/last-failure.txt" "Unknown argument: --bogus"

expect_failure "--force without --delete" bash "$SCRIPT" --force
assert_contains "$TEST_DIR/last-failure.txt" "--force is only accepted together with --delete"

# ------------------------------------------------------------------ invalid store

case_dir="$(run_case invalid-json)"
printf 'not-json\n' > "$case_dir/acme.json"
expect_failure "invalid ACME store" \
    env ACME_FILE="$case_dir/acme.json" \
        PRESERVE_FILE="$case_dir/preserve.txt" \
        TRAEFIK_CONTAINER="traefik" \
        bash "$SCRIPT" --dry-run
assert_contains "$TEST_DIR/last-failure.txt" "not valid JSON"

# --------------------------------------------------------------------- dry run

: > "$DOCKER_LOG"
printf 'true\n' > "$DOCKER_STATE"
case_dir="$(run_case dry-run)"
ACME_FILE="$case_dir/acme.json" \
PRESERVE_FILE="$case_dir/preserve.txt" \
TRAEFIK_CONTAINER="traefik" \
    bash "$SCRIPT" > "$case_dir/output.txt" 2>&1

assert_contains "$case_dir/output.txt" "Orphaned certificates:      1"
assert_contains "$case_dir/output.txt" "stale.example.com"
assert_contains "$case_dir/output.txt" "DRY RUN ONLY"
assert_contains "$case_dir/output.txt" "Wildcard protection:        on (1)"
assert_contains "$case_dir/output.txt" "*.wildcard.example.com"
[[ "$(jq '.letsencrypt.Certificates | length' "$case_dir/acme.json")" == "5" ]] \
    || fail "Dry run changed the ACME store"
if grep -q '^stop ' "$DOCKER_LOG"; then
    fail "Dry run stopped Traefik"
fi

# ------------------------------------------------ explicit --dry-run flag is equal

: > "$DOCKER_LOG"
printf 'true\n' > "$DOCKER_STATE"
case_dir="$(run_case dry-run-flag)"
ACME_FILE="$case_dir/acme.json" \
PRESERVE_FILE="$case_dir/preserve.txt" \
TRAEFIK_CONTAINER="traefik" \
    bash "$SCRIPT" --dry-run > "$case_dir/output.txt" 2>&1
assert_contains "$case_dir/output.txt" "DRY RUN ONLY"

# ------------------------------------------------------- TRAEFIK_API_URL override

: > "$DOCKER_LOG"
printf 'true\n' > "$DOCKER_STATE"
case_dir="$(run_case api-url)"
ACME_FILE="$case_dir/acme.json" \
PRESERVE_FILE="$case_dir/preserve.txt" \
TRAEFIK_CONTAINER="traefik" \
TRAEFIK_API_URL="http://127.0.0.1:9999" \
    bash "$SCRIPT" > "$case_dir/output.txt" 2>&1
assert_contains "$case_dir/output.txt" "DRY RUN ONLY"
assert_contains "$DOCKER_LOG" "http://127.0.0.1:9999/api/http/routers"
if grep -Fq "127.0.0.1:8080" "$DOCKER_LOG"; then
    fail "Default API URL was used despite TRAEFIK_API_URL override"
fi

# ------------------------------------------------- wildcard protection disabled

: > "$DOCKER_LOG"
printf 'true\n' > "$DOCKER_STATE"
case_dir="$(run_case wildcards-off)"
ACME_FILE="$case_dir/acme.json" \
PRESERVE_FILE="$case_dir/preserve.txt" \
TRAEFIK_CONTAINER="traefik" \
PROTECT_WILDCARDS=0 \
    bash "$SCRIPT" > "$case_dir/output.txt" 2>&1
assert_contains "$case_dir/output.txt" "Orphaned certificates:      2"
assert_contains "$case_dir/output.txt" "*.wildcard.example.com"
assert_contains "$case_dir/output.txt" "Wildcard protection:        off (1)"
assert_contains "$case_dir/output.txt" "DRY RUN ONLY"

# ----------------------------------------------------------------- delete mode

: > "$DOCKER_LOG"
printf 'true\n' > "$DOCKER_STATE"
case_dir="$(run_case delete)"
ACME_FILE="$case_dir/acme.json" \
PRESERVE_FILE="$case_dir/preserve.txt" \
TRAEFIK_CONTAINER="traefik" \
    bash "$SCRIPT" --delete > "$case_dir/output.txt" 2>&1

assert_contains "$case_dir/output.txt" "Cleanup complete"
[[ "$(jq '.letsencrypt.Certificates | length' "$case_dir/acme.json")" == "4" ]] \
    || fail "Delete mode produced the wrong certificate count"
if jq -e '.letsencrypt.Certificates[] | select(.domain.main == "stale.example.com")' \
    "$case_dir/acme.json" >/dev/null; then
    fail "Stale certificate was not removed"
fi
if jq -e '.letsencrypt.Certificates[] | select(.domain.main == "active.example.com")' \
    "$case_dir/acme.json" >/dev/null; then :; else
    fail "Active certificate was removed"
fi
if jq -e '.letsencrypt.Certificates[] | select(.domain.main == "preserved.example.com")' \
    "$case_dir/acme.json" >/dev/null; then :; else
    fail "Preserved certificate was removed"
fi
if jq -e '.letsencrypt.Certificates[] | select(.domain.main == "*.wildcard.example.com")' \
    "$case_dir/acme.json" >/dev/null; then :; else
    fail "Wildcard certificate was removed despite protection"
fi
[[ "$(count_backups "$case_dir")" == "1" ]] \
    || fail "Delete mode did not create exactly one backup"
assert_contains "$DOCKER_LOG" "stop traefik"
assert_contains "$DOCKER_LOG" "start traefik"
[[ "$(cat "$DOCKER_STATE")" == "true" ]] || fail "Traefik was not restarted"

# ------------------------------------------------------------- backup retention

: > "$DOCKER_LOG"
printf 'true\n' > "$DOCKER_STATE"
case_dir="$(run_case retention)"
touch -d '2026-01-01 00:00:00' "$case_dir/acme.json.bak-20260101-000000"
touch -d '2026-01-02 00:00:00' "$case_dir/acme.json.bak-20260102-000000"
touch -d '2026-01-03 00:00:00' "$case_dir/acme.json.bak-20260103-000000"
ACME_FILE="$case_dir/acme.json" \
PRESERVE_FILE="$case_dir/preserve.txt" \
TRAEFIK_CONTAINER="traefik" \
KEEP_BACKUPS=2 \
    bash "$SCRIPT" --delete > "$case_dir/output.txt" 2>&1
assert_contains "$case_dir/output.txt" "Cleanup complete"
assert_contains "$case_dir/output.txt" "Pruning old backups (keeping 2)"
[[ "$(count_backups "$case_dir")" == "2" ]] \
    || fail "Backup retention did not keep exactly two backups"
[[ -f "$case_dir/acme.json.bak-20260103-000000" ]] \
    || fail "Backup retention pruned the wrong files"
[[ ! -f "$case_dir/acme.json.bak-20260101-000000" ]] \
    || fail "Oldest backup was retained"
[[ ! -f "$case_dir/acme.json.bak-20260102-000000" ]] \
    || fail "Second-oldest backup was retained"

# --------------------------------------------------------- remove-all safeguard

: > "$DOCKER_LOG"
printf 'true\n' > "$DOCKER_STATE"
case_dir="$(run_case safety)"
: > "$case_dir/empty-preserve.txt"
cat > "$case_dir/routers.json" <<'EOF'
[{"name":"unknown@docker","rule":"Host(`unknown.example.com`)","tls":{"certResolver":"letsencrypt"}}]
EOF
ROUTERS_FIXTURE="$case_dir/routers.json" \
ACME_FILE="$case_dir/acme.json" \
PRESERVE_FILE="$case_dir/empty-preserve.txt" \
TRAEFIK_CONTAINER="traefik" \
PROTECT_WILDCARDS=0 \
    bash "$SCRIPT" --delete > "$case_dir/output.txt" 2>&1 && \
    fail "All-certificates safety check unexpectedly succeeded"

assert_contains "$case_dir/output.txt" "Cleanup would remove all certificates"
assert_contains "$case_dir/output.txt" "--delete --force"
if grep -q '^stop ' "$DOCKER_LOG"; then
    fail "Safety abort happened after Traefik was stopped"
fi

# --------------------------------------------------- --force overrides safeguard

: > "$DOCKER_LOG"
printf 'true\n' > "$DOCKER_STATE"
case_dir="$(run_case force)"
: > "$case_dir/empty-preserve.txt"
cat > "$case_dir/routers.json" <<'EOF'
[{"name":"unknown@docker","rule":"Host(`unknown.example.com`)","tls":{"certResolver":"letsencrypt"}}]
EOF
ROUTERS_FIXTURE="$case_dir/routers.json" \
ACME_FILE="$case_dir/acme.json" \
PRESERVE_FILE="$case_dir/empty-preserve.txt" \
TRAEFIK_CONTAINER="traefik" \
PROTECT_WILDCARDS=0 \
    bash "$SCRIPT" --delete --force > "$case_dir/output.txt" 2>&1 \
    || fail "--delete --force failed unexpectedly"
assert_contains "$case_dir/output.txt" "Cleanup complete"
[[ "$(jq '.letsencrypt.Certificates | length' "$case_dir/acme.json")" == "0" ]] \
    || fail "--delete --force left certificates behind"
assert_contains "$DOCKER_LOG" "start traefik"
[[ "$(cat "$DOCKER_STATE")" == "true" ]] || fail "Traefik was not restarted"

# -------------------------------------------------------- setting validation

case_dir="$(run_case settings)"
for setting in PROTECT_WILDCARDS=2 PROTECT_WILDCARDS=01 PROTECT_WILDCARDS=true \
    KEEP_BACKUPS=abc KEEP_BACKUPS=-1 MAX_REMOVE_PERCENT=101 MAX_REMOVE_PERCENT=x; do
    expect_failure "$setting" \
        env "$setting" ACME_FILE="$case_dir/acme.json" bash "$SCRIPT"
    assert_contains "$TEST_DIR/last-failure.txt" "ERROR: ${setting%%=*} must be"
done

# --------------------------------------------------------------- router paging

# 1101 routers need two pages; only the last page protects stale.example.com.
: > "$DOCKER_LOG"
case_dir="$(run_case paging)"
jq -n '[range(1100) | {name: "r\(.)@http", rule: "Host(`r\(.).example.com`)"}]
    + [{name: "z@http", rule: "Host(`stale.example.com`,`active.example.com`,`shared.example.com`)"}]' \
    > "$case_dir/routers.json"
ROUTERS_FIXTURE="$case_dir/routers.json" \
ACME_FILE="$case_dir/acme.json" \
PRESERVE_FILE="$case_dir/preserve.txt" \
    bash "$SCRIPT" > "$case_dir/output.txt" 2>&1
assert_contains "$case_dir/output.txt" "Traefik routers:            1101"
assert_contains "$case_dir/output.txt" "Orphaned certificates:      0"

expect_failure "incomplete router list" \
    env FAKE_ROUTER_TOTAL=3 ACME_FILE="$case_dir/acme.json" \
        PRESERVE_FILE="$case_dir/preserve.txt" bash "$SCRIPT" --delete
assert_contains "$TEST_DIR/last-failure.txt" "received 2 of 3"
if grep -q '^stop ' "$DOCKER_LOG"; then
    fail "Traefik was stopped despite an incomplete router list"
fi

# --------------------------------------------------------------- removal limit

# One of five certificates is stale, which is exactly 20 percent.
: > "$DOCKER_LOG"
case_dir="$(run_case limit)"
expect_failure "removal limit" \
    env MAX_REMOVE_PERCENT=19 ACME_FILE="$case_dir/acme.json" \
        PRESERVE_FILE="$case_dir/preserve.txt" bash "$SCRIPT" --delete
assert_contains "$TEST_DIR/last-failure.txt" "would remove 1 of 5 certificates"
if grep -q '^stop ' "$DOCKER_LOG"; then
    fail "Removal limit was checked after Traefik was stopped"
fi
MAX_REMOVE_PERCENT=20 ACME_FILE="$case_dir/acme.json" \
PRESERVE_FILE="$case_dir/preserve.txt" \
    bash "$SCRIPT" --delete > "$case_dir/output.txt" 2>&1 \
    || fail "Removal at the exact limit was refused"

# --------------------------------------- certificate issued just before the stop

case_dir="$(run_case late-certificate)"
# shellcheck disable=SC2016
STOP_HOOK='jq ".letsencrypt.Certificates += [{domain: {main: \"new.example.com\"}}]" \
    "$ACME_FILE" > "$ACME_FILE.x" && mv "$ACME_FILE.x" "$ACME_FILE"' \
ACME_FILE="$case_dir/acme.json" \
PRESERVE_FILE="$case_dir/preserve.txt" \
    bash "$SCRIPT" --delete > "$case_dir/output.txt" 2>&1
[[ "$(jq '.letsencrypt.Certificates | length' "$case_dir/acme.json")" == "5" ]] \
    || fail "Wrong certificate count after a late issuance"
jq -e 'any(.letsencrypt.Certificates[]; .domain.main == "new.example.com")' \
    "$case_dir/acme.json" >/dev/null || fail "Newly issued certificate was lost"
jq -e 'any(.letsencrypt.Certificates[]; .domain.main == "new.example.com")' \
    "$case_dir"/acme.json.bak-* >/dev/null || fail "Backup predates the stop"

# ----------------------------------------------- rollback in the critical phase

expect_rollback() {
    local description="$1"
    [[ "$(cat "$DOCKER_STATE")" == "true" ]] \
        || fail "Traefik stayed stopped: $description"
    cmp -s "$FIXTURES/acme.json" "$case_dir/acme.json" \
        || fail "Store was not restored: $description"
    [[ -z "$(find "$case_dir" -name 'acme.json.tmp.*')" ]] \
        || fail "Temporary store was left behind: $description"
}

# Closed terminal: SIGHUP arrives and every message fails to be written.
case_dir="$(run_case hangup)"
# shellcheck disable=SC2016
STOP_HOOK='[[ -e "$ACME_FILE.hup" ]] || { touch "$ACME_FILE.hup"; kill -HUP "$(ps -o ppid= -p "$PPID" | tr -d " ")"; }' \
ACME_FILE="$case_dir/acme.json" \
PRESERVE_FILE="$case_dir/preserve.txt" \
    bash "$SCRIPT" --delete > "$case_dir/output.txt" 2>/dev/full \
    && fail "Hangup was ignored"
[[ -e "$case_dir/acme.json.hup" ]] || fail "Hangup was not triggered"
expect_rollback "hangup without a terminal"

# A command that fails unexpectedly once Traefik is stopped.
mkdir -p "$TEST_DIR/failing"
cat > "$TEST_DIR/failing/date" <<'EOF'
#!/usr/bin/env bash
exit 5
EOF
chmod +x "$TEST_DIR/failing/date"
case_dir="$(run_case unexpected-error)"
expect_failure "failing command after the stop" \
    env PATH="$TEST_DIR/failing:$PATH" ACME_FILE="$case_dir/acme.json" \
        PRESERVE_FILE="$case_dir/preserve.txt" bash "$SCRIPT" --delete
expect_rollback "unexpected error before the replacement"

# Interrupt after the store was replaced, while waiting for the restart.
mkdir -p "$TEST_DIR/interrupting"
cat > "$TEST_DIR/interrupting/sleep" <<'EOF'
#!/usr/bin/env bash
jq '.letsencrypt.Certificates | length' "$ACME_FILE" > "$ACME_FILE.count"
kill -TERM "$PPID"
EOF
chmod +x "$TEST_DIR/interrupting/sleep"
case_dir="$(run_case late-interrupt)"
expect_failure "interrupt after the replacement" \
    env PATH="$TEST_DIR/interrupting:$PATH" ACME_FILE="$case_dir/acme.json" \
        PRESERVE_FILE="$case_dir/preserve.txt" bash "$SCRIPT" --delete
[[ "$(cat "$case_dir/acme.json.count")" == "4" ]] \
    || fail "Interrupt did not arrive after the replacement"
expect_rollback "interrupt after the replacement"

# --------------------------------------------------- temporary key permissions

mkdir -p "$TEST_DIR/recording"
cat > "$TEST_DIR/recording/chown" <<'EOF'
#!/usr/bin/env bash
ls -l "${@: -1}" | cut -c1-10 > "$ACME_FILE.mode"
EOF
chmod +x "$TEST_DIR/recording/chown"
case_dir="$(run_case permissions)"
(
    umask 022
    PATH="$TEST_DIR/recording:$PATH" ACME_FILE="$case_dir/acme.json" \
    PRESERVE_FILE="$case_dir/preserve.txt" \
        bash "$SCRIPT" --delete > "$case_dir/output.txt" 2>&1
)
[[ "$(cat "$case_dir/acme.json.mode")" == "-rw-------" ]] \
    || fail "Temporary store was readable by other users"

# ------------------------------------------------------- active name discovery

case_dir="$(run_case names)"
jq -n '{letsencrypt: {Certificates: [$ARGS.positional[] | {domain: {main: .}}]}}' --args \
    backtick.example.com quoted.example.com lower.example.com spaced.example.com \
    header.example.com domain-main.example.com domain-san.example.com \
    sni.example.com tcp-domain.example.com regexp.example.com stale.example.com \
    > "$case_dir/acme.json"
cat > "$case_dir/routers.json" <<'EOF'
[
  {"name": "a", "rule": "PathPrefix(`/x`) && (Host(`backtick.example.com`) || Host(\"Quoted.example.com\"))"},
  {"name": "b", "rule": "host(`lower.example.com`) || HOST (`spaced.example.com`)"},
  {"name": "c", "rule": "HostHeader(`header.example.com`)"},
  {"name": "d", "rule": "HostRegexp(`regexp.example.com`)",
   "tls": {"domains": [{"main": "domain-main.example.com", "sans": ["domain-san.example.com"]}]}}
]
EOF
cat > "$case_dir/tcp.json" <<'EOF'
[
  {"name": "t1", "rule": "HostSNI(`sni.example.com`)", "tls": {}},
  {"name": "t2", "rule": "HostSNI(`*`)", "tls": {"domains": [{"main": "tcp-domain.example.com"}]}}
]
EOF
ROUTERS_FIXTURE="$case_dir/routers.json" TCP_ROUTERS_FIXTURE="$case_dir/tcp.json" \
ACME_FILE="$case_dir/acme.json" PRESERVE_FILE="$case_dir/preserve.txt" \
    bash "$SCRIPT" --delete > "$case_dir/output.txt" 2>&1 \
    || fail "Name discovery run failed"
removed="$(jq -r --slurpfile new "$case_dir/acme.json" \
    '[.letsencrypt.Certificates[].domain.main] - [$new[0].letsencrypt.Certificates[].domain.main] | sort | join(" ")' \
    "$case_dir"/acme.json.bak-*)"
[[ "$removed" == "regexp.example.com stale.example.com" ]] \
    || fail "Wrong certificates removed: $removed"

# --------------------------------------------------------------- preserve file

case_dir="$(run_case preserve-comment)"
printf 'preserved.example.com\nstale.example.com # keep this\r\n' > "$case_dir/preserve.txt"
ACME_FILE="$case_dir/acme.json" PRESERVE_FILE="$case_dir/preserve.txt" \
    bash "$SCRIPT" > "$case_dir/output.txt" 2>&1
assert_contains "$case_dir/output.txt" "Orphaned certificates:      0"

printf 'https://stale.example.com/\n' > "$case_dir/preserve.txt"
expect_failure "invalid preserve entry" \
    env ACME_FILE="$case_dir/acme.json" PRESERVE_FILE="$case_dir/preserve.txt" bash "$SCRIPT"
assert_contains "$TEST_DIR/last-failure.txt" "Invalid entries in the preserve file"

: > "$DOCKER_LOG"
expect_failure "delete without a preserve file" \
    env ACME_FILE="$case_dir/acme.json" PRESERVE_FILE="$case_dir/missing.txt" \
        bash "$SCRIPT" --delete --force
assert_contains "$TEST_DIR/last-failure.txt" "Preserve file not found; cleanup aborted"
if grep -q '^stop ' "$DOCKER_LOG"; then
    fail "Traefik was stopped despite a missing preserve file"
fi
ACME_FILE="$case_dir/acme.json" PRESERVE_FILE="$case_dir/missing.txt" \
    bash "$SCRIPT" > "$case_dir/output.txt" 2>&1 \
    || fail "Dry run without a preserve file failed"

# ------------------------------------------ new backup survives with an old mtime

case_dir="$(run_case restored-store)"
touch -d '2026-01-01 00:00:00' "$case_dir/acme.json"
touch "$case_dir/acme.json.bak-20260201-000000" "$case_dir/acme.json.bak-manual"
KEEP_BACKUPS=1 ACME_FILE="$case_dir/acme.json" PRESERVE_FILE="$case_dir/preserve.txt" \
    bash "$SCRIPT" --delete > "$case_dir/output.txt" 2>&1
[[ ! -e "$case_dir/acme.json.bak-20260201-000000" ]] || fail "Old backup was retained"
[[ -e "$case_dir/acme.json.bak-manual" ]] || fail "Manually named backup was pruned"
[[ "$(count_backups "$case_dir")" == "2" ]] || fail "The new backup was pruned"

# -------------------------------------------------------------- symlinked store

case_dir="$(run_case symlink)"
mkdir "$case_dir/real"
mv "$case_dir/acme.json" "$case_dir/real/store.json"
chmod 600 "$case_dir/real/store.json"
ln -s real/store.json "$case_dir/acme.json"
ACME_FILE="$case_dir/acme.json" PRESERVE_FILE="$case_dir/preserve.txt" \
    bash "$SCRIPT" --delete > "$case_dir/output.txt" 2>&1
[[ -L "$case_dir/acme.json" ]] || fail "The symlink was replaced"
[[ "$(jq '.letsencrypt.Certificates | length' "$case_dir/real/store.json")" == "4" ]] \
    || fail "The symlink target was not cleaned"
[[ "$(stat -c '%a' "$case_dir/real/store.json")" == "600" ]] || fail "Store mode changed"
[[ -n "$(find "$case_dir/real" -type f -name 'store.json.bak-*')" ]] \
    || fail "The backup is not a regular file"

# ------------------------------------------------- API unavailable after restart

: > "$DOCKER_LOG"
case_dir="$(run_case api-down)"
expect_failure "API down after the restart" \
    env API_DOWN_AFTER_START=1 ACME_FILE="$case_dir/acme.json" \
        PRESERVE_FILE="$case_dir/preserve.txt" bash "$SCRIPT" --delete
assert_contains "$TEST_DIR/last-failure.txt" "API does not respond after the restart"
expect_rollback "API unavailable after the restart"

echo "PASS: all tests"

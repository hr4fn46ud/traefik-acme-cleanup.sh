# Changelog

All notable changes to this project are documented here.

## [1.1.2] - 2027-01-02

### Fixed

- **Active certificates could be reported as orphaned.** `Host("...")`, other
  letter cases such as `host(...)`, a space before the parenthesis, the v2 alias
  `HostHeader()` and names in `tls.domains` were not recognized. Rules generated
  by Pangolin use backticks and were not affected.
- `KEEP_BACKUPS` could delete the backup just created, for example after a
  restored store. The timestamp in the file name now decides, and backups with
  other names are left alone.
- An inline comment in the preserve file silently disabled its entry. Inline
  comments are now supported and invalid entries abort the run.
- A symlinked `acme.json` was replaced by a file with mode 777, and its backup
  was only a link. The script now works on the link target.

### Changed

- `--delete` aborts if the preserve file does not exist. Create an empty file if
  nothing needs protection.
- TCP routers are evaluated, too: names in `HostSNI()` rules are protected.
- After the restart the script waits for the Traefik API to respond and rolls
  back if it does not.

## [1.1.1] - 2026-12-26

### Fixed

- **Active certificates could be deleted with more than 100 routers.** Traefik's
  API returns 100 routers per page by default and only the first page was read.
  All pages are now read and checked against Traefik's own router total; an
  incomplete list aborts the run.
- Traefik could stay stopped after a closed SSH session or an unexpected
  command failure. Restoring the store and restarting Traefik now happens on
  every exit from the critical phase, even when no terminal is left.
- `PROTECT_WILDCARDS` values such as `2` or `01` were reported as "on" without
  protecting anything. Invalid values for `PROTECT_WILDCARDS` and `KEEP_BACKUPS`
  are now rejected.
- The temporary copy beside `acme.json` was briefly readable by other users.
- Certificates issued between the report and the stop of Traefik were lost. The
  backup and the cleaned store are now created after the stop, and exactly the
  reported certificates are removed.

### Changed

- `--delete` refuses to remove more than 30 percent of the store. Adjust the
  limit with `MAX_REMOVE_PERCENT` or override it with `--force`.
- Traefik is stopped slightly longer, because the backup and the cleaned store
  are created during the stop.

## [1.1.0] - 2026-11-21

### Added

- Automatic protection for wildcard certificates (`PROTECT_WILDCARDS`, default
  enabled): certificates with at least one wildcard name are never removed,
  because wildcard names never appear in `Host()` rules and a DNS-01 wildcard
  may live in the standard store.
- Signal handling for `SIGINT`, `SIGTERM` and `SIGHUP`: an interrupt during
  the critical write phase restores the backup and restarts Traefik instead of
  leaving the deployment stopped.
- Configurable Traefik internal API endpoint via `TRAEFIK_API_URL` (default
  `http://127.0.0.1:8080`).
- Optional backup rotation via `KEEP_BACKUPS`; the default keeps all backups.
- Explicit `--dry-run` flag for clarity in automated pipelines.
- `--force` as a documented override for the remove-all safety abort, only
  accepted together with `--delete`.
- Additional regression tests: help/version output, argument validation,
  invalid store rejection, wildcard protection on and off, API URL override,
  backup retention and `--force` behaviour.
- CI: manual dispatch trigger, run suppression for concurrent pushes, and a
  `bash -n` syntax check step.

### Changed

- The report and the store generation now share a single jq keep-filter, so
  the dry-run list and the deletion can never disagree.
- The candidate store is flushed with `sync` (best effort) before the atomic
  rename.
- The remove-all safety abort prints the exact `--delete --force` command for
  the rare case where removing everything is actually intended.

## [1.0.0] - 2026-09-20

### Added

- Safe-by-default discovery of stale certificates in Traefik's `letsencrypt` ACME store.
- Explicit `--delete` mode with backup, validation, atomic replacement, and rollback.
- Active-domain discovery through Traefik's internal API.
- Manual protection through `traefik-admin-preserve.txt`.
- Reporting for `HostRegexp` routers without modifying separate custom-resolver ACME stores.
- Pangolin-focused installation, recovery, and troubleshooting documentation.

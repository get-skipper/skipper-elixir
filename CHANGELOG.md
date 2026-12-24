# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [1.4.0] – 2026-12-24

### Fixed

- Sync no longer appends to the primary sheet a test ID that is already listed in a reference sheet.

### Added

- The report shows where the skip list came from (`source`), lists suppressed tests with the optional `owner`, `issue` and `reason` columns, and adds `expired_today` and `stale` (`SKIPPER_STALE_DAYS`).
- `SKIPPER_MAX_QUARANTINE_DAYS` / `SKIPPER_MAX_QUARANTINE_FAIL` limit how long a test can be quarantined.
- Sheets reads are retried up to 3 times on 429, 500, 502, 503 and 504, honouring `Retry-After`, otherwise with exponential backoff and jitter; each retry is logged with `SKIPPER_DEBUG`. Writes are never retried.

## [1.3.1] – 2026-12-23

### Changed

- Maintenance release: updated CI actions and `ex_doc`. No library changes.

## [1.3.0] – 2026-12-15

### Added

- `SKIPPER_ACCESS_TOKEN`: a pre-issued OAuth access token (e.g. from GitHub OIDC +
  Workload Identity Federation) replaces the service-account key, so CI needs no stored
  credential. `Skipper.Config.from_env/0` accepts it alone. See the README.

## [1.2.0] – 2026-12-15

### Added

- `skipper_core`: `Skipper.SheetsApi.HTTP.new/2` takes a `:writable` option.

### Security

- Read-only runs request the `spreadsheets.readonly` scope: the full
  `spreadsheets` scope is requested only when `SKIPPER_MODE=sync` (and always by
  `Skipper.Writer.sync/2`). A Viewer share is enough for read-only mode (#3).

## [1.1.0] – 2026-12-15

### Added

- `skipper_core`: `Skipper.Config.cache_key/1`; `Skipper.Resolver.initialize_with/2` takes the cache key.

### Fixed

- A malformed `disabledUntil` no longer disables quarantine for the whole suite:
  the bad row is kept as enabled and an always-printed warning names the sheet
  and row; valid rows still apply (#1).
- The disk cache (`.skipper-cache.json`) is keyed by spreadsheet, sheet and
  reference sheets; a cache for another configuration, or an old file without a
  key, is ignored (#2).
- Sync re-reads the sheet right before writing and recomputes the ids to append
  and the row indexes to delete, so a concurrent change no longer duplicates or
  deletes the wrong row (#5). Run sync from a single job.

## [1.0.0] – 2026-11-11

### Added

- `skipper_core`: resolver (opt-out model, strict `YYYY-MM-DD` dates expiring at
  midnight UTC after the given day), Google Sheets client with service-account
  JWT auth on OTP's `:public_key`/`:httpc`, reference-sheet merge (latest date
  wins), sync writer, disk cache fallback (`SKIPPER_CACHE_TTL`), fail-open
  (`SKIPPER_FAIL_OPEN`) and quarantine report (`skipper-report.json`,
  `GITHUB_STEP_SUMMARY`).
- `skipper_ex_unit`: `Skipper.ExUnit.start/1` and `use Skipper.Case` — disabled
  tests are reported as skipped; covers Wallaby features and Hound tests.
- `skipper_espec`: `Skipper.ESpec.start/1` and `use Skipper.ESpec` — disabled
  examples are reported as pending.

[Unreleased]: https://github.com/get-skipper/skipper-elixir/compare/v1.4.0...HEAD
[1.4.0]: https://github.com/get-skipper/skipper-elixir/compare/v1.3.1...v1.4.0
[1.1.0]: https://github.com/get-skipper/skipper-elixir/compare/v1.0.0...v1.1.0
[1.0.0]: https://github.com/get-skipper/skipper-elixir/releases/tag/v1.0.0

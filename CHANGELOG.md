# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [2.0.1] - 2026-12-30

### Fixed
- **A failed recovery no longer loses the job**: the payload was deleted before the job was pushed, so a Redis error or a crash in between lost it. It is now kept until the push succeeds, and one job that fails no longer stops the rest. A crash right after the push can run a job twice, so tracked jobs should be idempotent.
- `auto_recovery_enabled = false` in `configure` was ignored and recovery still ran.

## [2.0.0] - 2026-11-30

Supports Sidekiq 7.3 and 8.x. This is a major release with breaking changes: Sidekiq 6 users should stay on 1.x by pinning `gem 'sidekiq-assured-jobs', '~> 1.1'`. See "Upgrading from 1.x" in the README.

2.0.0 is the first 2.x release on RubyGems; `2.0.0.beta1` (PR #6) was never published. The changes below are everything since 1.1.1.

### Changed
- **BREAKING**: requires `sidekiq >= 7.3, < 9` (was `>= 6.0, < 7`) and Ruby 3.2+ (was 2.6+).
- **BREAKING**: the `redis` gem is no longer a dependency. Connections come from Sidekiq (redis-client), so commands return integers and `"OK"` instead of booleans.
- **BREAKING**: `redis_options` now builds a dedicated Sidekiq connection pool instead of opening a new `Redis.new` connection per call, and `Sidekiq::AssuredJobs.redis` requires a block.
- The web dashboard is rewritten for the Sidekiq 7.3 / 8 extension API: keyword `register`, no `params`, a helpers module, and the script and stylesheet served as assets (`web/assets/assured_jobs/`) instead of inline `<script>`, `<style>` and `on*` attributes, which Sidekiq's Content-Security-Policy blocks.
- Dashboard markup follows Sidekiq 8's (no Bootstrap) and uses its CSS variables; it still renders on Sidekiq 7.3 in light and dark mode.
- The heartbeat uses `SET ... EX` instead of the deprecated `SETEX`.
- The middleware includes `Sidekiq::ServerMiddleware`.

### Fixed
- **Orphan recovery on Sidekiq 7+**: key lookup called `SCAN` the redis-rb way; redis-client returns an Enumerator, so recovery raised and the error was swallowed. Jobs were never recovered.
- **Wrong instance for a job on Sidekiq 7+**: `SISMEMBER` returns `0`/`1` with redis-client, and `0` is truthy in Ruby, so a job could be attributed to the first instance scanned and a dashboard retry or delete cleaned the wrong tracking set.
- **Unique-jobs locks were never cleared**: the lock was looked up under `unique_digest` and removed with `SidekiqUniqueJobs::Digests.del`, neither of which exists in sidekiq-unique-jobs 7+. It now reads `lock_digest` (falling back to `unique_digest`) and calls `Digests.new.delete_by_digest`, so a recovered job is no longer rejected by its own stale lock.
- Sidekiq 8 job timestamps (epoch milliseconds) are displayed correctly alongside Sidekiq 7's float seconds.
- `GET /orphaned-jobs/stats` was unreachable because the `/orphaned-jobs/:jid` route matched first.
- Retrying from the dashboard pushed the display-only fields (`instance_id`, `orphaned_at`, `orphaned_duration`) into the job payload.
- Job class, arguments and error text are HTML-escaped in the dashboard.
- Startup hooks are installed once; calling `configure` after requiring the gem no longer starts a second heartbeat and recovery thread.
- The row and bulk forms are no longer nested (invalid HTML).

### Added
- CI workflow running the suite on Ruby 3.2 to 4.0 against Sidekiq 7.3, 8.0 and 8.1.
- Specs for instance attribution, multi-batch `SCAN`, unique-jobs lock clearing, custom `redis_options`, CSRF-protected dashboard actions and asset delivery.

## [1.1.1] - 2026-11-11

### Changed
- **Redis key lookup uses `SCAN` instead of `KEYS`**: orphan recovery, the web dashboard and instance lookups now iterate keys incrementally with `SCAN` (batch size 1000). `KEYS` is O(N) and blocks the Redis server for the whole keyspace walk, which on large production instances could stall Redis and cause `Redis::TimeoutError` in unrelated requests.
- Added debug-level logging around each SCAN pass (pattern and number of keys found); scanned keys are de-duplicated since SCAN may return a key more than once.

## [1.1.0] - 2025-01-03

### Added
- **🖥️ Web Dashboard**: Complete web interface for monitoring and managing orphaned jobs
- **📊 Real-time Monitoring**: Live dashboard showing all orphaned jobs with detailed information
- **🔄 Interactive Actions**: Manual retry and delete operations for individual jobs
- **🎯 Bulk Operations**: Select and manage multiple orphaned jobs simultaneously
- **📈 Instance Monitoring**: Visual status tracking of worker instances (alive/dead)
- **🔍 Job Details View**: Comprehensive job information including arguments, errors, and metadata
- **⏱️ Auto-refresh**: Dashboard automatically updates every 30 seconds
- **📱 Responsive Design**: Mobile-friendly interface matching Sidekiq's UI patterns

### Features
- **Orphaned Jobs Tab**: New tab in Sidekiq web interface at `/orphaned-jobs`
- **Job Arguments Display**: Arguments column in main table for better job identification
- **Bulk Selection**: Checkbox interface for selecting multiple jobs
- **Confirmation Dialogs**: Prevent accidental job deletions
- **Instance Health Cards**: Visual display of live vs dead worker instances
- **Job Duration Tracking**: Shows how long jobs have been orphaned
- **Error Information**: Display job errors and failure details
- **Demo Script**: Interactive demo at `examples/web_demo.rb`

### Technical
- **Web Extension**: Seamless integration with `Sidekiq::Web`
- **Helper Methods**: Time formatting, text truncation, CSRF protection
- **Data Access Layer**: Efficient Redis queries for orphaned job data
- **Test Coverage**: Comprehensive test suite for web functionality
- **Unicode Icons**: Replaced FontAwesome with Unicode symbols for better compatibility

### Documentation
- **Web Interface Guide**: Complete documentation of dashboard features
- **Setup Instructions**: Clear integration steps for Rails and standalone apps
- **Demo Instructions**: How to run the interactive demo
- **Feature Overview**: Detailed explanation of all web interface capabilities

## [1.0.0] - 2025-06-20

### Added
- **Initial Release**: First public release of sidekiq-assured-jobs
- **Job Assurance**: Guarantees that critical Sidekiq jobs are never lost due to worker crashes
- **Automatic Recovery**: Detects and re-enqueues orphaned jobs from crashed workers
- **Delayed Recovery System**: Configurable additional recovery passes for enhanced reliability
- **Production Ready**: Designed for high-throughput production environments
- **Zero Configuration**: Works out of the box with sensible defaults
- **Sidekiq Integration**: Uses Sidekiq's existing Redis connection pool
- **Distributed Locking**: Prevents duplicate recovery operations
- **Minimal Overhead**: Lightweight tracking with configurable heartbeat intervals

### Features
- **Job Tracking**: Tracks in-flight jobs in Redis with instance identification
- **Heartbeat System**: Monitors worker instance health with configurable intervals
- **Orphan Recovery**: Automatically re-enqueues jobs from crashed instances
- **Background Recovery Threads**: Automatic spawning of delayed recovery threads after startup
- **Configurable Safety Net**: Multiple recovery passes to catch edge cases and network partition scenarios
- **Selective Tracking**: Only tracks workers that include the AssuredJobs::Worker module
- **SidekiqUniqueJobs Integration**: Automatically handles unique job lock clearing
- **Flexible Redis Configuration**: Uses Sidekiq's Redis by default, supports custom Redis

### Configuration Options
- `ASSURED_JOBS_INSTANCE_ID`: Unique instance identifier (auto-generated if not set)
- `ASSURED_JOBS_NS`: Redis namespace for keys (default: "sidekiq_assured_jobs")
- `ASSURED_JOBS_HEARTBEAT_INTERVAL`: Seconds between heartbeats (default: 15)
- `ASSURED_JOBS_HEARTBEAT_TTL`: Instance timeout threshold (default: 45)
- `ASSURED_JOBS_RECOVERY_LOCK_TTL`: Recovery operation lock duration (default: 300)
- `ASSURED_JOBS_DELAYED_RECOVERY_INTERVAL`: Seconds between delayed recovery passes (default: 300)
- `ASSURED_JOBS_DELAYED_RECOVERY_COUNT`: Number of delayed recovery passes to run (default: 1)

### Dependencies
- Ruby >= 2.6.0
- Sidekiq >= 6.0, < 7
- Redis ~> 4.0

### Breaking Changes from sidekiq-processing-tracker
- **Gem Name**: Changed from `sidekiq-processing-tracker` to `sidekiq-assured-jobs`
- **Module Name**: Changed from `Sidekiq::ProcessingTracker` to `Sidekiq::AssuredJobs`
- **Worker Mixin**: Changed from `ProcessingTracker::Worker` to `AssuredJobs::Worker`
- **Sidekiq Option**: Changed from `processing: true` to `assured_jobs: true`
- **Environment Variables**: All prefixed with `ASSURED_JOBS_` instead of `PROCESSING_`
- **Default Namespace**: Changed from `sidekiq_processing` to `sidekiq_assured_jobs`
- **Logging**: Reduced verbose logging for production use

# Release Notes - Sidekiq Assured Jobs v2.0.0

Sidekiq Assured Jobs 2.0 runs on **Sidekiq 7.3 and 8.x**. It also fixes three bugs that stopped orphan recovery from working at all on Sidekiq 7+.

Still on Sidekiq 6? Stay on 1.x: `gem 'sidekiq-assured-jobs', '~> 1.1'`.

## Install

```ruby
gem 'sidekiq-assured-jobs', '~> 2.0'
```

Requires Sidekiq `>= 7.3, < 9` and Ruby 3.2+. Upgrade the gem in the same deploy as Sidekiq.

## Breaking changes

- Requires Sidekiq 7.3+ and Ruby 3.2+ (was Sidekiq 6 and Ruby 2.6+).
- The `redis` gem is no longer a dependency. Connections come from Sidekiq (redis-client), so commands return integers and `"OK"` instead of booleans.
- `redis_options` builds a dedicated Sidekiq connection pool instead of calling `Redis.new` on every call.
- `Sidekiq::AssuredJobs.redis` requires a block.

Worker code (`include Sidekiq::AssuredJobs::Worker`) and `Sidekiq::AssuredJobs.configure` are unchanged. Redis keys are unchanged, so jobs tracked by 1.x are recovered by 2.x.

## Fixes that matter on Sidekiq 7+

- **Orphaned jobs were never recovered.** Key lookup called `SCAN` the redis-rb way. redis-client returns an Enumerator instead, so recovery raised and the error was swallowed.
- **Jobs were attributed to the wrong instance.** redis-client returns `0`/`1` for `SISMEMBER`, and `0` is truthy in Ruby. A dashboard retry or delete could clean up the wrong instance's tracking set.
- **Unique-jobs locks were never cleared.** The gem used APIs that sidekiq-unique-jobs 7+ removed, so a recovered job was rejected by its own stale lock. It now reads `lock_digest` and calls `Digests.new.delete_by_digest`.

## Dashboard

- Rewritten for the Sidekiq 7.3 / 8 web extension API.
- Script and stylesheet are served as assets, so Sidekiq's Content-Security-Policy no longer blocks them.
- Uses Sidekiq 8's markup and CSS variables. It renders in light and dark mode on 7.3 and 8.
- `GET /orphaned-jobs/stats` is reachable again.
- Retrying a job no longer copies display-only fields into its payload.
- Job class, arguments and error text are HTML-escaped.
- Sidekiq 8 timestamps (epoch milliseconds) display correctly.

## Other changes

- The heartbeat uses `SET ... EX` instead of the deprecated `SETEX`.
- Calling `configure` after requiring the gem no longer starts a second heartbeat and recovery thread.
- CI runs the suite on Ruby 3.2 to 4.0 against Sidekiq 7.3, 8.0 and 8.1.

Full list: [CHANGELOG.md](CHANGELOG.md#200---2026-11-30). Upgrade guide: [README, "Upgrading from 1.x"](README.md#upgrading-from-1x).

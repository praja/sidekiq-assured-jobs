# Release Notes - Sidekiq Assured Jobs v2.0.1

Two bug fixes. Everyone on 2.0.0 should upgrade.

## Install

```ruby
gem 'sidekiq-assured-jobs', '~> 2.0', '>= 2.0.1'
```

Requires Sidekiq `>= 7.3, < 9` and Ruby 3.2+, the same as 2.0.0. There are no breaking changes or new settings.

## Fixes

- **A failed recovery no longer loses the job.** The saved payload was deleted before the job was pushed, so a Redis error or a crash in between lost it. It is now kept until the push succeeds, and one job that fails no longer stops the rest.
- **`auto_recovery_enabled = false` now works.** Setting it in `configure` was ignored, and recovery still ran. If your app sets it to `false`, automatic recovery stops when you upgrade.

## Good to know

Recovery is at-least-once: a crash right after the push can run a job twice, so tracked jobs should be idempotent.

Full list: [CHANGELOG.md](CHANGELOG.md#201---2026-12-30). Coming from 1.x? See [README, "Upgrading from 1.x"](README.md#upgrading-from-1x).

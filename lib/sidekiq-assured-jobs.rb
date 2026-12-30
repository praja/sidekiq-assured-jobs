# frozen_string_literal: true

require "sidekiq"
require "json"
require "logger"
require "securerandom"

require_relative "sidekiq/assured_jobs/version"
require_relative "sidekiq/assured_jobs/middleware"
require_relative "sidekiq/assured_jobs/worker"

# Optionally load web extension if Sidekiq::Web is available
begin
  require "sidekiq/web"
  require_relative "sidekiq/assured_jobs/web"
rescue LoadError
  # Sidekiq::Web not available, skip web extension
end

module Sidekiq
  module AssuredJobs
    class Error < StandardError; end

    class << self
      attr_accessor :instance_id, :namespace, :heartbeat_interval, :heartbeat_ttl, :recovery_lock_ttl, :logger, :delayed_recovery_count, :delayed_recovery_interval, :auto_recovery_enabled
      attr_reader :redis_options

      # Custom Redis options (same shape as `Sidekiq.configure_server { |c| c.redis = {...} }`).
      # Leave unset to share Sidekiq's own connection pool.
      def redis_options=(options)
        @redis_options = options
        @redis_pool = nil
      end

      def configure
        yield self if block_given?
        setup_defaults
        setup_sidekiq_hooks
      end

      # Yields a Sidekiq Redis connection (redis-client based). Sidekiq 7+ no longer
      # uses the `redis` gem, so commands return redis-client values: integers
      # instead of booleans, "OK" instead of true.
      def redis(&block)
        raise ArgumentError, "Sidekiq::AssuredJobs.redis requires a block" unless block

        if redis_options
          # Use a dedicated pool built from the custom Redis configuration
          @redis_pool ||= Sidekiq::RedisConnection.create(redis_options)
          @redis_pool.with(&block)
        else
          # Use Sidekiq's Redis connection pool
          Sidekiq.redis(&block)
        end
      end

      def redis_sync(&block)
        # Synchronous Redis operations using Sidekiq's pool or custom config
        redis(&block)
      end

      # Helper method to add namespace prefix to Redis keys
      def namespaced_key(key)
        "#{namespace}:#{key}"
      end

      # Clear unique-jobs lock for orphaned jobs to allow immediate re-enqueuing
      def clear_unique_jobs_lock(job_data)
        # sidekiq-unique-jobs 7+ stores the digest as `lock_digest`; `unique_digest` is the pre-7 name
        digest = job_data['lock_digest'] || job_data['unique_digest']
        return unless digest

        begin
          # Check if SidekiqUniqueJobs is available
          if defined?(SidekiqUniqueJobs::Digests)
            SidekiqUniqueJobs::Digests.new.delete_by_digest(digest)
            logger.info "AssuredJobs cleared unique-jobs lock for job #{job_data['jid']} with digest #{digest}"
          else
            logger.debug "AssuredJobs: SidekiqUniqueJobs not available, skipping lock cleanup for job #{job_data['jid']}"
          end
        rescue => e
          logger.warn "AssuredJobs failed to clear unique-jobs lock for job #{job_data['jid']}: #{e.message}"
        end
      end

      def reenqueue_orphans!
        with_recovery_lock do
          logger.info "AssuredJobs starting orphan job recovery"

          redis_sync do |conn|
            # Get all job keys and instance keys (using custom namespacing)
            job_keys = scan_keys(conn, namespaced_key("jobs:*"))
            instance_keys = scan_keys(conn, namespaced_key("instance:*"))

            # Extract instance IDs from keys
            live_instances = instance_keys.map { |key| key.split(":").last }.to_set

            recovered = 0

            job_keys.each do |job_key|
              instance_id = job_key.split(":").last
              next if live_instances.include?(instance_id)

              conn.smembers(job_key).each do |jid|
                recovered += 1 if recover_orphan(conn, job_key, instance_id, jid)
              end
            end

            if recovered.positive?
              logger.info "AssuredJobs re-enqueued #{recovered} orphaned jobs"
            else
              logger.info "AssuredJobs re-enqueued no orphaned jobs"
            end
          end
        end
      rescue => e
        logger.error "AssuredJobs orphan recovery failed: #{e.message}"
        logger.error e.backtrace.join("\n")
      end

      # Web interface support methods
      def get_orphaned_jobs_info
        orphaned_jobs = []

        redis_sync do |conn|
          # Get all job keys and instance keys
          job_keys = scan_keys(conn, namespaced_key("jobs:*"))
          instance_keys = scan_keys(conn, namespaced_key("instance:*"))

          # Extract live instance IDs
          live_instances = instance_keys.map { |key| key.split(":").last }.to_set

          job_keys.each do |job_key|
            instance_id = job_key.split(":").last
            unless live_instances.include?(instance_id)
              # Get all job IDs for this dead instance
              job_ids = conn.smembers(job_key)

              job_ids.each do |jid|
                job_payload = orphan_payload(conn, instance_id, jid)

                if job_payload
                  job_data = JSON.parse(job_payload)
                  job_data['instance_id'] = instance_id
                  job_data['orphaned_at'] = get_instance_last_heartbeat(instance_id, conn)
                  job_data['orphaned_duration'] = calculate_orphaned_duration(job_data['orphaned_at'])
                  orphaned_jobs << job_data
                end
              end
            end
          end
        end

        orphaned_jobs.sort_by { |job| job['orphaned_at'] || 0 }.reverse
      end

      def get_instances_status
        instances = {}

        redis_sync do |conn|
          # Get live instances
          instance_keys = scan_keys(conn, namespaced_key("instance:*"))
          instance_keys.each do |key|
            instance_id = key.split(":").last
            heartbeat = conn.get(key)
            instances[instance_id] = {
              status: 'alive',
              last_heartbeat: heartbeat ? Time.at(heartbeat.to_f) : nil
            }
          end

          # Get dead instances with orphaned jobs
          job_keys = scan_keys(conn, namespaced_key("jobs:*"))
          job_keys.each do |job_key|
            instance_id = job_key.split(":").last
            unless instances[instance_id]
              instances[instance_id] = {
                status: 'dead',
                last_heartbeat: get_instance_last_heartbeat(instance_id, conn),
                orphaned_job_count: conn.scard(job_key)
              }
            end
          end
        end

        instances
      end

      def get_orphaned_job_by_jid(jid)
        redis_sync do |conn|
          # Find which instance this job belongs to
          job_key = scan_keys(conn, namespaced_key("jobs:*")).find do |key|
            # redis-client returns 1/0 here, and 0 is truthy in Ruby
            conn.sismember(key, jid) == 1
          end
          instance_id = job_key&.split(":")&.last
          job_payload = instance_id ? orphan_payload(conn, instance_id, jid) : conn.get(namespaced_key("job:#{jid}"))

          if job_payload
            job_data = JSON.parse(job_payload)
            if instance_id
              job_data['instance_id'] = instance_id
              job_data['orphaned_at'] = get_instance_last_heartbeat(instance_id, conn)
              job_data['orphaned_duration'] = calculate_orphaned_duration(job_data['orphaned_at'])
            end

            job_data
          end
        end
      end

      def setup_sidekiq_hooks
        return unless defined?(Sidekiq::VERSION)

        Sidekiq.configure_server do |config|
          # This runs on require and again from `configure`; install the hooks once
          # so a process does not start duplicate heartbeat and recovery threads.
          next if @sidekiq_hooks_installed

          @sidekiq_hooks_installed = true

          config.server_middleware do |chain|
            chain.add AssuredJobs::Middleware
          end

          # Add startup hook for heartbeat and orphan recovery
          config.on(:startup) do
            # Ensure configuration is set up
            setup_defaults unless @instance_id

            logger.info "AssuredJobs starting up on instance #{instance_id}"

            # Start heartbeat system
            setup_heartbeat

            # Run orphan recovery on startup only (if enabled)
            if auto_recovery_enabled
              Thread.new do
                sleep 5 # Give the server a moment to fully start
                begin
                  reenqueue_orphans!
                  spinup_delayed_recovery_thread
                rescue => e
                  logger.error "AssuredJobs startup orphan recovery failed: #{e.message}"
                  logger.error e.backtrace.join("\n")
                end
              end
            else
              logger.info "AssuredJobs auto-recovery is disabled"
            end
          end

          # Add shutdown hook to clean up
          config.on(:shutdown) do
            logger.info "AssuredJobs shutting down instance #{instance_id}"
            begin
              # Stop heartbeat thread
              if @heartbeat_thread&.alive?
                @heartbeat_thread.kill
                @heartbeat_thread = nil
              end

              redis_sync do |conn|
                # Only clean up instance heartbeat - let orphan recovery handle job cleanup
                # This ensures that if there are running jobs during shutdown, they will be
                # detected as orphaned and recovered by the next instance
                conn.del(namespaced_key("instance:#{instance_id}"))

                # Log tracked jobs but don't clean them up - they should be recovered as orphans
                job_tracking_key = namespaced_key("jobs:#{instance_id}")
                tracked_jobs = conn.smembers(job_tracking_key)

                if tracked_jobs.any?
                  logger.warn "AssuredJobs leaving #{tracked_jobs.size} tracked jobs for orphan recovery: #{tracked_jobs.join(', ')}"
                  logger.info "AssuredJobs: These jobs will be recovered by the next instance startup"
                else
                  logger.info "AssuredJobs: No tracked jobs to leave for recovery"
                end
              end
            rescue => e
              logger.error "AssuredJobs shutdown cleanup failed: #{e.message}"
            end
          end
        end
      end

      private

      # Re-enqueues one job of a dead instance. The payload stays in Redis until the
      # push has succeeded, so a failure or crash part-way leaves the job for the next
      # pass. A crash between the push and the cleanup runs the job twice: recovery is
      # at-least-once.
      #
      # The payload is first moved to a key only recovery uses. A worker can pick the
      # job up the moment it is pushed and track it again under `job:<jid>`, and the
      # cleanup must not delete that new entry.
      def recover_orphan(conn, job_key, instance_id, jid)
        payload = orphan_payload(conn, instance_id, jid)
        unless payload
          conn.srem(job_key, jid)
          return false
        end

        claim_key = recovering_key(instance_id, jid)
        conn.multi do |multi|
          multi.set(claim_key, payload)
          multi.del(namespaced_key("job:#{jid}"))
        end

        job_data = JSON.parse(payload)
        # Clear unique-jobs lock before re-enqueuing to avoid lock conflicts
        clear_unique_jobs_lock(job_data)
        Sidekiq::Client.push(job_data)

        conn.multi do |multi|
          multi.srem(job_key, jid)
          multi.del(claim_key)
        end
        logger.info "AssuredJobs re-enqueued job #{jid} (#{job_data['class']})"
        true
      rescue => e
        logger.error "AssuredJobs failed to recover job #{jid}, leaving it for the next pass: #{e.message}"
        false
      end

      def recovering_key(instance_id, jid)
        namespaced_key("recovering:#{instance_id}:#{jid}")
      end

      # A recovery that did not finish leaves the payload under the recovering key
      def orphan_payload(conn, instance_id, jid)
        conn.get(recovering_key(instance_id, jid)) || conn.get(namespaced_key("job:#{jid}"))
      end

      def setup_defaults
        @instance_id ||= ENV.fetch("ASSURED_JOBS_INSTANCE_ID") { SecureRandom.hex(8) }
        @namespace ||= ENV.fetch("ASSURED_JOBS_NS", "sidekiq_assured_jobs")
        @heartbeat_interval ||= ENV.fetch("ASSURED_JOBS_HEARTBEAT_INTERVAL", "15").to_i
        @heartbeat_ttl ||= ENV.fetch("ASSURED_JOBS_HEARTBEAT_TTL", "45").to_i
        @recovery_lock_ttl ||= ENV.fetch("ASSURED_JOBS_RECOVERY_LOCK_TTL", "300").to_i
        @logger ||= Sidekiq.logger
        @delayed_recovery_count ||= ENV.fetch("ASSURED_JOBS_DELAYED_RECOVERY_COUNT", "1").to_i
        @delayed_recovery_interval ||= ENV.fetch("ASSURED_JOBS_DELAYED_RECOVERY_INTERVAL", "300").to_i
        # Not ||=, which would turn an explicit false back into the default
        if @auto_recovery_enabled.nil?
          @auto_recovery_enabled = ENV.fetch("ASSURED_JOBS_AUTO_RECOVERY", "true").downcase == "true"
        end
      end

      # SCAN-based replacement for KEYS. KEYS is O(N) and blocks the single-threaded
      # Redis server while it scans the entire keyspace; on a large production instance
      # this can freeze Redis for hundreds of milliseconds and surface as
      # Redis::TimeoutError in unrelated web requests. SCAN is incremental and safe.
      def scan_keys(conn, pattern)
        logger.debug "AssuredJobs [REDIS-SCAN] Scanning pattern: '#{pattern}' using SCAN command (cursor loop)"
        # redis-client runs the cursor loop itself and returns an Enumerator of keys
        keys = conn.scan("MATCH", pattern, "COUNT", 1000).to_a
        # SCAN may return the same key more than once
        keys.uniq!
        logger.debug "AssuredJobs [REDIS-SCAN] Completed SCAN for '#{pattern}' - found #{keys.size} keys"
        keys
      end

      def setup_heartbeat
        # Initial heartbeat
        send_heartbeat

        # Background heartbeat thread
        @heartbeat_thread = Thread.new do
          loop do
            sleep heartbeat_interval
            begin
              send_heartbeat
            rescue => e
              logger.error "AssuredJobs heartbeat failed: #{e.message}"
            end
          end
        end
      end

      def send_heartbeat
        key = namespaced_key("instance:#{instance_id}")
        redis_sync do |conn|
          conn.set(key, Time.now.to_f.to_s, ex: heartbeat_ttl)
        end
        logger.debug "AssuredJobs heartbeat sent for instance #{instance_id}"
      end

      def spinup_delayed_recovery_thread
        Thread.new do
          @delayed_recovery_count.times do |i|
            sleep @delayed_recovery_interval
            begin
              reenqueue_orphans!
            rescue => e
              logger.error(
                "[AssuredJobs] delayed recovery ##{i+1} failed: #{e.message}"
              )
            end
          end
        end
      end
      def with_recovery_lock
        lock_key = namespaced_key("recovery_lock")
        lock_acquired = redis_sync do |conn|
          conn.set(lock_key, instance_id, nx: true, ex: recovery_lock_ttl)
        end

        if lock_acquired
          logger.info "AssuredJobs recovery lock acquired by instance #{instance_id}"
          begin
            yield
          ensure
            redis_sync { |conn| conn.del(lock_key) }
            logger.info "AssuredJobs recovery lock released by instance #{instance_id}"
          end
        else
          logger.debug "AssuredJobs recovery lock not acquired, another instance is handling recovery"
        end
      end

      def get_instance_last_heartbeat(instance_id, conn = nil)
        operation = proc do |redis_conn|
          key = namespaced_key("instance:#{instance_id}")
          heartbeat = redis_conn.get(key)
          return heartbeat.to_f if heartbeat

          # If no heartbeat found, estimate based on TTL
          Time.now.to_f - heartbeat_ttl
        end

        if conn
          operation.call(conn)
        else
          redis_sync(&operation)
        end
      end

      def calculate_orphaned_duration(orphaned_at)
        return nil unless orphaned_at
        Time.now.to_f - orphaned_at.to_f
      end
    end
  end
end

# Auto-setup defaults and Sidekiq hooks when gem is required
Sidekiq::AssuredJobs.send(:setup_defaults)
Sidekiq::AssuredJobs.setup_sidekiq_hooks

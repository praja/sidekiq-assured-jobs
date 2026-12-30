# frozen_string_literal: true

require "spec_helper"

RSpec.describe Sidekiq::AssuredJobs do
  let(:namespace) { described_class.namespace }
  let(:instance_id) { described_class.instance_id }

  def redis_sync(&block)
    described_class.redis_sync(&block)
  end

  describe ".configure" do
    it "sets up default configuration" do
      expect(described_class.instance_id).to be_a(String)
      expect(described_class.namespace).to eq("sidekiq_assured_jobs")
      expect(described_class.heartbeat_interval).to eq(1) # Set in spec_helper
      expect(described_class.heartbeat_ttl).to eq(3)
      expect(described_class.recovery_lock_ttl).to eq(10)
    end

    it "keeps auto_recovery_enabled off when configured off" do
      described_class.configure { |c| c.auto_recovery_enabled = false }

      expect(described_class.auto_recovery_enabled).to be(false)
    ensure
      described_class.auto_recovery_enabled = true
    end

    it "respects environment variables" do
      # Reset configuration first
      described_class.instance_variable_set(:@namespace, nil)
      described_class.instance_variable_set(:@heartbeat_interval, nil)

      ENV["ASSURED_JOBS_NS"] = "test_namespace"
      ENV["ASSURED_JOBS_HEARTBEAT_INTERVAL"] = "5"

      described_class.configure

      expect(described_class.namespace).to eq("test_namespace")
      expect(described_class.heartbeat_interval).to eq(5)

      # Clean up
      ENV.delete("ASSURED_JOBS_NS")
      ENV.delete("ASSURED_JOBS_HEARTBEAT_INTERVAL")
    end
  end

  describe "heartbeat system" do
    before do
      # Manually start heartbeat for testing since it's normally started by Sidekiq server
      described_class.send(:setup_heartbeat)
    end

    after do
      # Clean up heartbeat thread
      heartbeat_thread = described_class.instance_variable_get(:@heartbeat_thread)
      if heartbeat_thread&.alive?
        heartbeat_thread.kill
        described_class.instance_variable_set(:@heartbeat_thread, nil)
      end
    end

    it "creates heartbeat keys in Redis" do
      sleep 0.1 # Give heartbeat thread a moment

      heartbeat_key = "#{namespace}:instance:#{instance_id}"
      redis_sync do |conn|
        expect(conn.exists(heartbeat_key)).to eq(1)

        # Check that the value is a timestamp
        timestamp = conn.get(heartbeat_key).to_f
        expect(timestamp).to be > (Time.now.to_f - 10)

        # The heartbeat must expire on its own when the instance dies
        expect(conn.ttl(heartbeat_key)).to be_between(1, described_class.heartbeat_ttl)
      end
    end

    it "refreshes heartbeat periodically" do
      heartbeat_key = "#{namespace}:instance:#{instance_id}"

      # Get initial timestamp
      sleep 0.1
      initial_timestamp = redis_sync { |conn| conn.get(heartbeat_key).to_f }

      # Wait for refresh
      sleep 1.5
      new_timestamp = redis_sync { |conn| conn.get(heartbeat_key).to_f }

      expect(new_timestamp).to be > initial_timestamp
    end
  end

  describe ".reenqueue_orphans!" do
    let(:other_instance_id) { "dead_instance_123" }
    let(:job_data) do
      {
        "class" => "TestWorker",
        "args" => ["test_arg"],
        "jid" => "test_jid_123",
        "queue" => "default"
      }
    end

    before do
      # Simulate a dead instance with orphaned jobs
      redis_sync do |conn|
        conn.sadd("#{namespace}:jobs:#{other_instance_id}", job_data["jid"])
        conn.set("#{namespace}:job:#{job_data['jid']}", job_data.to_json)
      end
    end

    it "re-enqueues jobs from dead instances" do
      expect(Sidekiq::Client).to receive(:push).with(job_data)

      described_class.reenqueue_orphans!

      # Check that tracking keys are cleaned up
      redis_sync do |conn|
        expect(conn.exists("#{namespace}:jobs:#{other_instance_id}")).to eq(0)
        expect(conn.exists("#{namespace}:job:#{job_data['jid']}")).to eq(0)
      end
    end

    it "doesn't re-enqueue jobs from live instances" do
      # Create a heartbeat for the "dead" instance to make it live
      redis_sync { |conn| conn.set("#{namespace}:instance:#{other_instance_id}", Time.now.to_f.to_s, ex: 60) }

      expect(Sidekiq::Client).not_to receive(:push)

      described_class.reenqueue_orphans!

      # Job should still be tracked since instance is alive
      redis_sync { |conn| expect(conn.exists("#{namespace}:jobs:#{other_instance_id}")).to eq(1) }
    end

    context "when the push fails" do
      before do
        calls = 0
        allow(Sidekiq::Client).to receive(:push) do |job|
          calls += 1
          raise RedisClient::ConnectionError, "connection lost" if calls == 1

          pushed << job
        end
      end

      let(:pushed) { [] }

      it "keeps the job and recovers it on the next pass" do
        described_class.reenqueue_orphans!
        expect(pushed).to be_empty
        expect(described_class.get_orphaned_jobs_info.map { |job| job["jid"] }).to eq([job_data["jid"]])
        expect(described_class.get_orphaned_job_by_jid(job_data["jid"])).to include(job_data)

        described_class.reenqueue_orphans!
        expect(pushed).to eq([job_data])
        redis_sync { |conn| expect(conn.call("KEYS", "#{namespace}:*")).to be_empty }
      end

      it "still recovers the other jobs" do
        other = job_data.merge("jid" => "test_jid_456")
        redis_sync do |conn|
          conn.sadd("#{namespace}:jobs:#{other_instance_id}", other["jid"])
          conn.set("#{namespace}:job:#{other['jid']}", other.to_json)
        end

        described_class.reenqueue_orphans!

        expect(pushed.size).to eq(1)
        expect(described_class.get_orphaned_jobs_info.size).to eq(1)
      end
    end

    it "leaves the tracking of a job that a live worker picks up as soon as it is pushed" do
      live_key = "#{namespace}:job:#{job_data['jid']}"
      allow(Sidekiq::Client).to receive(:push) do |job|
        redis_sync do |conn|
          conn.sadd("#{namespace}:jobs:live", job["jid"])
          conn.set(live_key, job.to_json)
        end
      end

      described_class.reenqueue_orphans!

      redis_sync { |conn| expect(conn.exists(live_key)).to eq(1) }
    end

    it "uses distributed locking to prevent concurrent recovery" do
      # Simulate another instance holding the lock
      lock_key = "#{namespace}:recovery_lock"
      redis_sync { |conn| conn.set(lock_key, "other_instance", nx: true, ex: 300) }

      expect(Sidekiq::Client).not_to receive(:push)

      described_class.reenqueue_orphans!

      # Job should still be there since recovery was skipped
      redis_sync { |conn| expect(conn.exists("#{namespace}:jobs:#{other_instance_id}")).to eq(1) }
    end

    it "only runs recovery once when called multiple times concurrently" do
      call_count = 0
      allow(Sidekiq::Client).to receive(:push) do |job|
        call_count += 1
        expect(job).to eq(job_data)
      end

      # Run recovery multiple times concurrently
      threads = 3.times.map do
        Thread.new { described_class.reenqueue_orphans! }
      end
      threads.each(&:join)

      # Should only push the job once
      expect(call_count).to eq(1)
    end
  end

  describe "orphan lookups" do
    let(:job_data) { { "class" => "TestWorker", "args" => [], "jid" => "jid_on_second", "queue" => "default" } }

    before do
      redis_sync do |conn|
        # Two dead instances; the job belongs to the second one
        conn.sadd("#{namespace}:jobs:dead_first", "some_other_jid")
        conn.sadd("#{namespace}:jobs:dead_second", job_data["jid"])
        conn.set("#{namespace}:job:#{job_data['jid']}", job_data.to_json)
      end
    end

    it "attributes a job to the instance that was running it" do
      job = described_class.get_orphaned_job_by_jid(job_data["jid"])

      expect(job["instance_id"]).to eq("dead_second")
    end

    it "lists orphaned jobs and dead instances" do
      jobs = described_class.get_orphaned_jobs_info
      instances = described_class.get_instances_status

      expect(jobs.map { |job| job["jid"] }).to eq([job_data["jid"]])
      expect(instances.keys).to contain_exactly("dead_first", "dead_second")
      expect(instances["dead_second"]).to include(status: "dead", orphaned_job_count: 1)
    end

    it "finds every key when the keyspace is larger than one SCAN batch" do
      redis_sync do |conn|
        conn.pipelined do |pipe|
          1500.times { |i| pipe.set("#{namespace}:instance:bulk_#{i}", "1", ex: 60) }
        end
      end

      keys = redis_sync { |conn| described_class.send(:scan_keys, conn, "#{namespace}:instance:*") }

      expect(keys.size).to eq(1500)
    end
  end

  describe ".clear_unique_jobs_lock" do
    let(:digests) { double("digests", delete_by_digest: nil) }

    before do
      stub_const("SidekiqUniqueJobs::Digests", double("Digests class", new: digests))
    end

    it "deletes the lock_digest written by sidekiq-unique-jobs 7+" do
      described_class.clear_unique_jobs_lock("jid" => "abc", "lock_digest" => "uniquejobs:123")

      expect(digests).to have_received(:delete_by_digest).with("uniquejobs:123")
    end

    it "does nothing for jobs without a lock" do
      described_class.clear_unique_jobs_lock("jid" => "abc")

      expect(digests).not_to have_received(:delete_by_digest)
    end
  end

  describe ".redis" do
    it "uses a dedicated pool when redis_options is set" do
      described_class.redis_options = { url: ENV.fetch("REDIS_URL"), size: 1 }

      expect(Sidekiq).not_to receive(:redis)
      expect(described_class.redis { |conn| conn.ping }).to eq("PONG")
    end

    it "requires a block" do
      expect { described_class.redis }.to raise_error(ArgumentError)
    end
  end

  describe ".with_recovery_lock" do
    it "executes block when lock is acquired" do
      executed = false
      
      described_class.send(:with_recovery_lock) do
        executed = true
      end
      
      expect(executed).to be true
    end

    it "skips block when lock is held by another instance" do
      lock_key = "#{namespace}:recovery_lock"
      redis_sync { |conn| conn.set(lock_key, "other_instance", nx: true, ex: 300) }

      executed = false

      described_class.send(:with_recovery_lock) do
        executed = true
      end

      expect(executed).to be false
    end

    it "releases lock after execution" do
      lock_key = "#{namespace}:recovery_lock"
      lock_value_during_execution = nil

      described_class.send(:with_recovery_lock) do
        redis_sync { |conn| lock_value_during_execution = conn.get(lock_key) }
      end

      # Check that lock was held during execution
      expect(lock_value_during_execution).to eq(instance_id)

      # Check that lock is released after execution
      redis_sync { |conn| expect(conn.exists(lock_key)).to eq(0) }
    end

    it "releases lock even if block raises an error" do
      lock_key = "#{namespace}:recovery_lock"

      expect do
        described_class.send(:with_recovery_lock) do
          raise "test error"
        end
      end.to raise_error("test error")

      redis_sync { |conn| expect(conn.exists(lock_key)).to eq(0) }
    end
  end
end

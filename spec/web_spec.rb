# frozen_string_literal: true

require "spec_helper"

# Only run web tests if Sidekiq::Web is available
begin
  require "sidekiq/web"
  require "rack/session"
  require "rack/test"
  require "securerandom"
  
  RSpec.describe Sidekiq::AssuredJobs::Web do
    include Rack::Test::Methods

    let(:namespace) { Sidekiq::AssuredJobs.namespace }
    let(:instance_id) { Sidekiq::AssuredJobs.instance_id }

    # Sidekiq::Web needs a Rack session, as it has when mounted in a Rails app
    def app
      @app ||= Rack::Builder.new do
        use Rack::Session::Cookie, secret: SecureRandom.hex(32)
        run Sidekiq::Web
      end
    end

    def redis_sync(&block)
      Sidekiq::AssuredJobs.redis_sync(&block)
    end

    before do
      # Clear Redis before each test
      redis_sync { |conn| conn.flushdb }

      # Sidekiq 8.1+ rejects state-changing requests that are not same-origin
      header "Sec-Fetch-Site", "same-origin"
    end

    # POST the way the dashboard does. Sidekiq 7.3 and 8.0 check a session CSRF token,
    # which the page embeds through `csrf_tag`; Sidekiq 8.1+ has no token (the tag is empty).
    def post(path, params = {}, *rest)
      get "/orphaned-jobs"
      token = last_response.body[/name='authenticity_token' value='([^']*)'/, 1]
      params = params.merge(authenticity_token: token) if token
      super(path, params, *rest)
    end

    describe "GET /orphaned-jobs" do
      context "when there are no orphaned jobs" do
        it "shows empty state" do
          get "/orphaned-jobs"
          
          expect(last_response).to be_ok
          expect(last_response.body).to include("No Orphaned Jobs!")
        end
      end

      context "when there are orphaned jobs" do
        let(:job_data) do
          {
            "class" => "TestWorker",
            "args" => ["test_arg"],
            "jid" => "test_jid_123",
            "queue" => "default",
            "created_at" => Time.now.to_f,
            "enqueued_at" => Time.now.to_f
          }
        end

        before do
          # Create orphaned job
          redis_sync do |conn|
            dead_instance = "dead_instance_123"
            conn.sadd("#{namespace}:jobs:#{dead_instance}", job_data["jid"])
            conn.set("#{namespace}:job:#{job_data['jid']}", job_data.to_json)
          end
        end

        it "displays orphaned jobs" do
          get "/orphaned-jobs"
          
          expect(last_response).to be_ok
          expect(last_response.body).to include("TestWorker")
          expect(last_response.body).to include("test_jid_123")
          expect(last_response.body).to include("default")
        end

        it "shows instance status" do
          get "/orphaned-jobs"
          
          expect(last_response).to be_ok
          expect(last_response.body).to include("Instance Status")
          expect(last_response.body).to include("DEAD")
        end

        it "loads its script and styles as assets, never inline" do
          get "/orphaned-jobs"

          body = last_response.body
          expect(body).to include("assured_jobs/js/orphaned_jobs.js")
          expect(body).to include("assured_jobs/css/orphaned_jobs.css")
          expect(body).not_to match(/onclick=|onchange=|onsubmit=|<style/)

          get "/assured_jobs/js/orphaned_jobs.js"
          expect(last_response).to be_ok

          get "/assured_jobs/css/orphaned_jobs.css"
          expect(last_response).to be_ok
        end

        it "escapes job data" do
          redis_sync do |conn|
            evil = job_data.merge("jid" => "evil_jid", "class" => "<script>alert(1)</script>")
            conn.sadd("#{namespace}:jobs:dead_instance_123", evil["jid"])
            conn.set("#{namespace}:job:evil_jid", evil.to_json)
          end

          get "/orphaned-jobs"

          expect(last_response.body).not_to include("<script>alert(1)</script>")
          expect(last_response.body).to include("&lt;script&gt;alert(1)&lt;/script&gt;")
        end
      end
    end

    describe "GET /orphaned-jobs/:jid" do
      let(:job_data) do
        {
          "class" => "TestWorker",
          "args" => ["test_arg"],
          "jid" => "test_jid_123",
          "queue" => "default",
          "created_at" => Time.now.to_f,
          "enqueued_at" => Time.now.to_f
        }
      end

      before do
        # Create orphaned job
        redis_sync do |conn|
          dead_instance = "dead_instance_123"
          conn.sadd("#{namespace}:jobs:#{dead_instance}", job_data["jid"])
          conn.set("#{namespace}:job:#{job_data['jid']}", job_data.to_json)
        end
      end

      it "shows job details" do
        get "/orphaned-jobs/test_jid_123"
        
        expect(last_response).to be_ok
        expect(last_response.body).to include("Orphaned Job Details")
        expect(last_response.body).to include("TestWorker")
        expect(last_response.body).to include("test_jid_123")
        expect(last_response.body).to include("test_arg")
      end

      it "returns 404 for non-existent job" do
        get "/orphaned-jobs/non_existent_jid"
        
        expect(last_response.status).to eq(404)
      end

      it "reads Sidekiq 8 millisecond timestamps as well as Sidekiq 7 float seconds" do
        created = Time.utc(2026, 11, 28, 10, 30, 0)
        redis_sync do |conn|
          conn.set("#{namespace}:job:test_jid_123", job_data.merge("created_at" => (created.to_f * 1000).to_i).to_json)
        end

        get "/orphaned-jobs/test_jid_123"

        expect(last_response.body).to include("2026-11-28T10:30:00Z")
      end
    end

    describe "POST /orphaned-jobs/:jid/retry" do
      let(:job_data) do
        {
          "class" => "TestWorker",
          "args" => ["test_arg"],
          "jid" => "test_jid_123",
          "queue" => "default"
        }
      end

      before do
        # Create orphaned job
        redis_sync do |conn|
          dead_instance = "dead_instance_123"
          conn.sadd("#{namespace}:jobs:#{dead_instance}", job_data["jid"])
          conn.set("#{namespace}:job:#{job_data['jid']}", job_data.to_json)
        end
      end

      it "retries the orphaned job" do
        expect(Sidekiq::Client).to receive(:push).with(job_data)
        
        post "/orphaned-jobs/test_jid_123/retry"
        
        expect(last_response.status).to eq(302) # Redirect
        expect(last_response.location).to include("/orphaned-jobs")
        
        # Job should be cleaned up
        redis_sync do |conn|
          expect(conn.exists("#{namespace}:job:test_jid_123")).to eq(0)
          expect(conn.sismember("#{namespace}:jobs:dead_instance_123", "test_jid_123")).to eq(0)
        end
      end

      it "returns error for non-existent job" do
        post "/orphaned-jobs/non_existent_jid/retry"
        
        expect(last_response.status).to eq(400)
      end
    end

    describe "POST /orphaned-jobs/:jid/delete" do
      let(:job_data) do
        {
          "class" => "TestWorker",
          "args" => ["test_arg"],
          "jid" => "test_jid_123",
          "queue" => "default"
        }
      end

      before do
        # Create orphaned job
        redis_sync do |conn|
          dead_instance = "dead_instance_123"
          conn.sadd("#{namespace}:jobs:#{dead_instance}", job_data["jid"])
          conn.set("#{namespace}:job:#{job_data['jid']}", job_data.to_json)
        end
      end

      it "deletes the orphaned job" do
        post "/orphaned-jobs/test_jid_123/delete"
        
        expect(last_response.status).to eq(302) # Redirect
        expect(last_response.location).to include("/orphaned-jobs")
        
        # Job should be cleaned up
        redis_sync do |conn|
          expect(conn.exists("#{namespace}:job:test_jid_123")).to eq(0)
        end
      end

      it "returns error for non-existent job" do
        post "/orphaned-jobs/non_existent_jid/delete"
        
        expect(last_response.status).to eq(400)
      end
    end

    describe "POST /orphaned-jobs/bulk-action" do
      let(:job_data_1) do
        {
          "class" => "TestWorker",
          "args" => ["test_arg_1"],
          "jid" => "test_jid_1",
          "queue" => "default"
        }
      end

      let(:job_data_2) do
        {
          "class" => "TestWorker",
          "args" => ["test_arg_2"],
          "jid" => "test_jid_2",
          "queue" => "default"
        }
      end

      before do
        # Create orphaned jobs
        redis_sync do |conn|
          dead_instance = "dead_instance_123"
          conn.sadd("#{namespace}:jobs:#{dead_instance}", job_data_1["jid"])
          conn.sadd("#{namespace}:jobs:#{dead_instance}", job_data_2["jid"])
          conn.set("#{namespace}:job:#{job_data_1['jid']}", job_data_1.to_json)
          conn.set("#{namespace}:job:#{job_data_2['jid']}", job_data_2.to_json)
        end
      end

      it "retries multiple jobs" do
        expect(Sidekiq::Client).to receive(:push).with(job_data_1)
        expect(Sidekiq::Client).to receive(:push).with(job_data_2)
        
        post "/orphaned-jobs/bulk-action", {
          action: "retry",
          jids: ["test_jid_1", "test_jid_2"]
        }
        
        expect(last_response.status).to eq(302) # Redirect
      end

      it "accepts the dashboard's named submit buttons" do
        post "/orphaned-jobs/bulk-action", { delete: "Delete Selected", jids: ["test_jid_1"] }

        expect(last_response.status).to eq(302)
        redis_sync do |conn|
          expect(conn.exists("#{namespace}:job:test_jid_1")).to eq(0)
          expect(conn.exists("#{namespace}:job:test_jid_2")).to eq(1)
        end
      end

      it "deletes multiple jobs" do
        post "/orphaned-jobs/bulk-action", {
          action: "delete",
          jids: ["test_jid_1", "test_jid_2"]
        }
        
        expect(last_response.status).to eq(302) # Redirect
        
        # Jobs should be cleaned up
        redis_sync do |conn|
          expect(conn.exists("#{namespace}:job:test_jid_1")).to eq(0)
          expect(conn.exists("#{namespace}:job:test_jid_2")).to eq(0)
        end
      end

      it "returns error for invalid action" do
        post "/orphaned-jobs/bulk-action", {
          action: "invalid",
          jids: ["test_jid_1"]
        }
        
        expect(last_response.status).to eq(400)
      end
    end

    describe "GET /orphaned-jobs/stats" do
      it "returns stats in JSON format" do
        get "/orphaned-jobs/stats"
        
        expect(last_response).to be_ok
        expect(last_response.content_type).to include("application/json")
        
        stats = JSON.parse(last_response.body)
        expect(stats).to have_key("total_orphaned_jobs")
        expect(stats).to have_key("dead_instances")
        expect(stats).to have_key("live_instances")
      end
    end
  end

rescue LoadError
  # Sidekiq::Web not available, skip web tests
  puts "Skipping web tests - Sidekiq::Web not available"
end

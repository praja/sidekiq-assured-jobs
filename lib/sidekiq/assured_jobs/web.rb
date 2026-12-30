# frozen_string_literal: true

require 'sidekiq/web'

module Sidekiq
  module AssuredJobs
    # Sidekiq Web extension: adds the "Orphaned Jobs" tab.
    #
    # Written against the extension API shared by Sidekiq 7.3 and 8.x: no `params`
    # (deprecated in 8), a helpers module instead of a helpers block, and assets
    # served from web/assets/assured_jobs so the pages need no inline <script> or
    # <style> (both are blocked by Sidekiq's CSP).
    module Web
      ROOT = File.expand_path('../../../web', __dir__)
      VIEWS = File.join(ROOT, 'views')
      INDEX = 'orphaned-jobs'

      # Keys the dashboard adds to a job payload for display; never pushed back to Sidekiq.
      DISPLAY_KEYS = %w[instance_id orphaned_at orphaned_duration].freeze

      # Sidekiq 8 stores job timestamps as epoch milliseconds, 7.x as float seconds.
      # Anything above this is far too large to be seconds (it is the year 5138).
      MILLISECOND_THRESHOLD = 100_000_000_000

      # Prefixed so they cannot shadow Sidekiq's own helpers (relative_time, truncate, csrf_tag...).
      module Helpers
        def assured_jobs_time(value)
          return nil if value.nil?

          seconds = value.to_f
          seconds /= 1000.0 if seconds > MILLISECOND_THRESHOLD
          Time.at(seconds)
        end

        def assured_jobs_duration(seconds)
          return 'Unknown' unless seconds

          case seconds
          when 0...60
            "#{seconds.to_i}s"
          when 60...3600
            "#{(seconds / 60).to_i}m"
          when 3600...86_400
            "#{(seconds / 3600).to_i}h"
          else
            "#{(seconds / 86_400).to_i}d"
          end
        end

        def assured_jobs_short(text, length)
          text = text.to_s
          text.length > length ? "#{text[0, length]}..." : text
        end

        # Sidekiq 7.3 returns the <link> tag, Sidekiq 8 adds it to <head> itself.
        def assured_jobs_stylesheet
          tag = style_tag('assured_jobs/css/orphaned_jobs.css')
          tag.is_a?(String) ? tag : ''
        end

        def assured_jobs_index_path
          "#{root_path}#{INDEX}"
        end

        # Path variable such as :jid. `route_params(:jid)` is the Sidekiq 8 form;
        # the earliest 7.3 releases only have the argument-less hash form.
        def assured_jobs_route_param(name)
          method(:route_params).arity.zero? ? route_params[name] : route_params(name)
        end

        # Query string or form value (what `url_params` reads on Sidekiq 7.3.x and 8)
        def assured_jobs_form_param(name)
          request.params[name]
        end

        def assured_jobs_fail(status, message)
          throw :halt, [status, { 'content-type' => 'text/plain' }, [message.to_s]]
        end
      end

      class << self
        def template(name)
          @templates ||= {}
          @templates[name] ||= File.read(File.join(VIEWS, "#{name}.erb"))
        end

        def registered(app)
          app.helpers(Helpers)

          app.get "/#{INDEX}" do
            @orphaned_jobs = OrphanedJobsManager.get_orphaned_jobs
            @instances = OrphanedJobsManager.get_instances_info
            @total_count = @orphaned_jobs.size
            erb Web.template(:orphaned_jobs)
          end

          # Declared before the :jid route, which would otherwise capture "stats"
          app.get "/#{INDEX}/stats" do
            json(OrphanedJobsManager.get_stats)
          end

          app.get "/#{INDEX}/:jid" do
            @job = OrphanedJobsManager.get_orphaned_job(assured_jobs_route_param(:jid))
            halt 404 unless @job
            erb Web.template(:orphaned_job)
          end

          app.post "/#{INDEX}/bulk-action" do
            # The dashboard submits a named button (`retry` / `delete`); `action=` is the scripted form.
            action = assured_jobs_form_param('action')
            action ||= 'retry' if assured_jobs_form_param('retry')
            action ||= 'delete' if assured_jobs_form_param('delete')
            jids = Array(assured_jobs_form_param('jids'))

            result = case action
                     when 'retry' then OrphanedJobsManager.bulk_retry_orphaned_jobs(jids)
                     when 'delete' then OrphanedJobsManager.bulk_delete_orphaned_jobs(jids)
                     else assured_jobs_fail(400, "Invalid action: #{action}")
                     end

            assured_jobs_fail(400, result[:error]) unless result[:success]
            redirect assured_jobs_index_path
          end

          app.post "/#{INDEX}/:jid/retry" do
            result = OrphanedJobsManager.retry_orphaned_job(assured_jobs_route_param(:jid))
            assured_jobs_fail(400, result[:error]) unless result[:success]
            redirect assured_jobs_index_path
          end

          app.post "/#{INDEX}/:jid/delete" do
            result = OrphanedJobsManager.delete_orphaned_job(assured_jobs_route_param(:jid))
            assured_jobs_fail(400, result[:error]) unless result[:success]
            redirect assured_jobs_index_path
          end
        end
      end

      # Manager class for handling orphaned jobs operations
      class OrphanedJobsManager
        class << self
          def get_orphaned_jobs
            AssuredJobs.get_orphaned_jobs_info
          end

          def get_orphaned_job(jid)
            AssuredJobs.get_orphaned_job_by_jid(jid)
          end

          def retry_orphaned_job(jid)
            job_data = get_orphaned_job(jid)
            return { success: false, error: 'Job not found' } unless job_data

            # Clear unique-jobs lock if present
            AssuredJobs.clear_unique_jobs_lock(job_data)

            # Re-enqueue the original payload, without the dashboard's display fields
            Sidekiq::Client.push(job_data.except(*DISPLAY_KEYS))

            # Clean up tracking data
            cleanup_job_tracking(jid, job_data['instance_id'])

            { success: true }
          rescue StandardError => e
            { success: false, error: e.message }
          end

          def delete_orphaned_job(jid)
            job_data = get_orphaned_job(jid)
            return { success: false, error: 'Job not found' } unless job_data

            # Clean up tracking data
            cleanup_job_tracking(jid, job_data['instance_id'])

            { success: true }
          rescue StandardError => e
            { success: false, error: e.message }
          end

          def bulk_retry_orphaned_jobs(jids)
            bulk(jids, 'retried') { |jid| retry_orphaned_job(jid) }
          end

          def bulk_delete_orphaned_jobs(jids)
            bulk(jids, 'deleted') { |jid| delete_orphaned_job(jid) }
          end

          def get_instances_info
            AssuredJobs.get_instances_status
          end

          def get_stats
            orphaned_jobs = get_orphaned_jobs
            instances = get_instances_info
            oldest_job = orphaned_jobs.min_by { |job| job['orphaned_at'] || Float::INFINITY }

            {
              total_orphaned_jobs: orphaned_jobs.size,
              dead_instances: instances.count { |_, info| info[:status] == 'dead' },
              live_instances: instances.count { |_, info| info[:status] == 'alive' },
              oldest_orphaned_job: oldest_job && oldest_job['orphaned_duration']
            }
          end

          private

          def bulk(jids, verb)
            errors = []
            success_count = 0

            jids.each do |jid|
              result = yield jid
              if result[:success]
                success_count += 1
              else
                errors << "#{jid}: #{result[:error]}"
              end
            end

            if errors.empty?
              { success: true, message: "Successfully #{verb} #{success_count} jobs" }
            else
              { success: false, error: "#{verb.capitalize} #{success_count} jobs, failed: #{errors.join(', ')}" }
            end
          end

          def cleanup_job_tracking(jid, instance_id)
            AssuredJobs.redis_sync do |conn|
              job_tracking_key = AssuredJobs.send(:namespaced_key, "jobs:#{instance_id}")
              job_data_key = AssuredJobs.send(:namespaced_key, "job:#{jid}")

              conn.multi do |multi|
                multi.srem(job_tracking_key, jid)
                multi.del(job_data_key)
                multi.del(AssuredJobs.send(:recovering_key, instance_id, jid))
              end
            end
          end
        end
      end
    end
  end
end

# Register the tab with the keyword form of `register` that Sidekiq 7.3 introduced.
# `Sidekiq::Web.configure` yields a Web::Config on Sidekiq 8 and the Web class itself
# on late 7.3 releases; earlier 7.3 releases only have `Sidekiq::Web.register`.
assured_jobs_registration = lambda do |target|
  target.register(
    Sidekiq::AssuredJobs::Web,
    name: 'assured_jobs',
    tab: 'Orphaned Jobs',
    index: Sidekiq::AssuredJobs::Web::INDEX,
    root_dir: Sidekiq::AssuredJobs::Web::ROOT,
    asset_paths: %w[css js]
  )
end

if Sidekiq::Web.respond_to?(:configure)
  Sidekiq::Web.configure(&assured_jobs_registration)
else
  assured_jobs_registration.call(Sidekiq::Web)
end

# frozen_string_literal: true

source "https://rubygems.org"

# Specify your gem's dependencies in sidekiq-assured-jobs.gemspec
gemspec

gem "rake", "~> 13.0"

# CI runs the suite against each supported Sidekiq series, e.g. SIDEKIQ_VERSION="~> 7.3.0"
gem "sidekiq", ENV["SIDEKIQ_VERSION"] if ENV["SIDEKIQ_VERSION"]

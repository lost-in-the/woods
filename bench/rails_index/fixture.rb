# frozen_string_literal: true

ENV['RAILS_ENV'] = 'test'
ENV.delete('DATABASE_URL')
require 'logger'
require 'tmpdir'
require 'fileutils'
require 'benchmark'
require 'rails'
require 'active_record/railtie'
require 'action_controller/railtie'
require 'action_mailer/railtie'
require 'active_job/railtie'
require_relative '../../spec/dummy/config/application_config'

module RailsIndexFixture
  class IndexBenchApp < Rails::Application
    config.eager_load = false
    config.logger = Logger.new(IO::NULL)
    config.secret_key_base = 'woods-benchmark-only'
  end

  module_function

  def generate(root, count)
    FileUtils.cp_r(File.expand_path('../../spec/dummy', __dir__), root)
    count.times do |i|
      File.write("#{root}/app/models/item#{i}.rb", <<~RUBY)
        class Item#{i} < ApplicationRecord
          self.table_name = 'items_#{i}'
          belongs_to :post
          has_many :comments, through: :post
          validates :title, presence: true
        end
      RUBY
      write_controller(root, i)
    end
  end

  def write_controller(root, number)
    File.write("#{root}/app/controllers/items#{number}_controller.rb", <<~RUBY)
      class Items#{number}Controller < ApplicationController
        before_action :identify, only: %i[show edit]
        after_action :audit, except: :index
        def index = Item#{number}.all
        def show = Item#{number}.first
        def edit = Item#{number}.last
        private
        def identify = nil
        def audit = nil
      end
    RUBY
  end

  def boot(dir, count)
    root = File.join(dir, 'app_root')
    generate(root, count)
    ENV['WOODS_DUMMY_DB'] = File.join(dir, 'bench.sqlite3')
    IndexBenchApp.config.root = root
    WoodsDummyConfig.apply(IndexBenchApp.config, root)
    IndexBenchApp.initialize!
    schema(count)
    Rails.application.eager_load!
    require 'woods'
    require 'woods/extractor'
    require 'woods/mcp/index_reader'
    require_relative '../../spec/support/index_comparison'
    Woods.configuration = Woods::Configuration.new
    Woods.configuration.concurrent_extraction = ENV['CONCURRENT'] == '1'
    Woods.configuration.precompute_flows = true
  end

  def schema(count)
    ActiveRecord::Base.establish_connection(adapter: 'sqlite3', database: ENV.fetch('WOODS_DUMMY_DB'))
    ActiveRecord::Schema.verbose = false
    ActiveRecord::Schema.define do
      create_table(:posts) { |t| t.string :title }
      create_table(:comments) { |t| t.references :post }
      count.times do |i|
        create_table("items_#{i}") do |t|
          t.references :post, foreign_key: true
          t.string :title
        end
      end
    end
  end
end

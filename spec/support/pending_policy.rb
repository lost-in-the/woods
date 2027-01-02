# frozen_string_literal: true

require_relative 'pending_policy/coverage_collation'

# CI may omit explicitly opt-in lanes, but examples that actually run must not
# silently become pending. Match the specific example AND its capability reason;
# copying a skip message into another test must not bypass this gate.
module PendingPolicy
  ROOT = File.expand_path('../..', __dir__)
  ENTRIES = [
    *COVERAGE_COLLATION,
    *['overestimates by a bounded amount against cl100k_base',
      'never underestimates by more than 5%'].map do |description|
      ['spec/token_estimation_benchmark_spec.rb', "Token estimation accuracy with tiktoken_ruby #{description}",
       'tiktoken_ruby not installed — run: gem install tiktoken_ruby', lambda {
         begin
           require 'tiktoken_ruby'
           false
         rescue LoadError
           true
         end
       }]
    end,
    *['compiles the user pattern with a per-match time limit',
      'compiles the escaped fallback with the same per-match time limit'].map do |description|
      ['spec/mcp/index_reader_spec.rb', "Woods::MCP::IndexReader bounded user search regex #{description}",
       'per-pattern Regexp timeouts need Ruby 3.2+', -> { Gem::Version.new(RUBY_VERSION) < Gem::Version.new('3.2') }]
    end,
    ['spec/extractors/event_extractor_spec.rb',
     'Woods::Extractors::EventExtractor a configured pattern that backtracks catastrophically ' \
     'is skipped for that file after its time limit, keeping the other patterns',
     'per-pattern Regexp timeouts need Ruby 3.2+', -> { Gem::Version.new(RUBY_VERSION) < Gem::Version.new('3.2') }],
    ['spec/mcp/tasks/store_spec.rb',
     'Woods::MCP::Tasks::Store producer identity reads the actual current Linux process identity ' \
     'when procfs is available',
     'procfs is unavailable on this platform', -> { !File.readable?('/proc/sys/kernel/random/boot_id') }],
    ['spec/operator/pipeline_guard_spec.rb',
     'Woods::Operator::PipelineGuard#allow? fails closed (denies) when the state file is unreadable',
     'requires non-root: chmod 0o000 does not stop root from reading', -> { Process.uid.zero? }],
    ['spec/operator/pipeline_guard_spec.rb',
     'Woods::Operator::PipelineGuard#state_status reports :permission_denied for a state file ' \
     'this process cannot read, distinct from :corrupt',
     'requires non-root: chmod 0o000 does not stop root from reading', -> { Process.uid.zero? }],
    ['spec/published_index_unit_read_errors_spec.rb',
     'Reading a listed unit file that cannot be read when the unit file cannot be opened ' \
     'raises IOError from PublishedIndex#unit and IndexReader#find_unit',
     'file permissions do not bind the root user', -> { Process.uid.zero? }],
    ['spec/mcp/tasks/pipeline_tasks_spec.rb',
     'pipeline tools and the Tasks extension when opted-in task storage is read-only ' \
     'fails closed without starting untrackable work',
     'requires non-root: chmod 0o555 does not stop root from writing', -> { Process.uid.zero? }],
    # The refusal can only be observed from a bundle without Active Record
    # (the base Gemfile); the booted Rails rows carry it, so the example
    # skips there and runs in the unit lane (#618).
    ['spec/generators/install_generator_spec.rb',
     'Install generator refuses --legacy-migration before writing anything when Active Record is not available',
     'Active Record is in this bundle; the refusal needs a railties-only bundle',
     -> { Gem.loaded_specs.key?('activerecord') }],
    # The once-owned subclass fixture needs the Rails 7.0 reloader; the 6.0
    # and 6.1 booted rows skip this example (N-ra-2).
    ['spec/integration/watch_daemon_spec.rb',
     'Watch daemon against a booted app the real Rails reloader names a once-owned subclass that an ' \
     'unrelated reload detached and reconciliation pruned (N-ra-2)',
     'once-owned subclass fixture is unsupported before Rails 7.0',
     -> { (spec = Gem.loaded_specs['railties']) && spec.version < Gem::Version.new('7.0') }],
    # `delegated_type` arrived in Rails 6.1; the 6.0 booted row cannot declare
    # one, so the polymorphic inverse_of retention example skips there.
    ['spec/integration/booted_extraction_spec.rb',
     'Booted-app extraction keeps a model that declares delegated_type with inverse_of',
     'delegated_type needs Rails 6.1',
     -> { (spec = Gem.loaded_specs['railties']) && spec.version < Gem::Version.new('6.1') }],
    # `enum ..., instance_methods: false` arrived in Rails 7.1; the 6.0, 6.1
    # and 7.0 booted rows cannot declare one.
    ['spec/integration/scope_owner_forms_spec.rb',
     'Scopes a model unit publishes, against the live class does not verify a dead scope whose name an enum ' \
     'without instance methods answers',
     'instance_methods: false needs Rails 7.1',
     -> { (spec = Gem.loaded_specs['railties']) && spec.version < Gem::Version.new('7.1') }],
    # `draw(:name)` for config/routes/*.rb arrived in Rails 6.1; the 6.0 booted
    # row cannot write a draw file.
    *['tracks draw files, their routes and route lines through edits and removal',
      'locates routes in a draw file while it exists'].map do |description|
      ['spec/integration/incremental_equivalence_spec.rb',
       "Incremental extraction equivalence configuration sources (#678) route files #{description}",
       'draw files need Rails 6.1',
       -> { (spec = Gem.loaded_specs['railties']) && spec.version < Gem::Version.new('6.1') }]
    end,
    # Before Rails 7.2 Active Record's own schema reads lease the model's
    # connection to the calling thread, so the 6.0 to 7.1 booted rows cannot
    # show a one-connection pool going back after a models pass.
    *['leaves no second-database connection leased to the thread that extracted its models',
      'publishes the second database tables and foreign keys from a concurrent run on a one-connection pool']
      .map do |description|
      ['spec/integration/multi_database_extraction_spec.rb', "Booted multi-database extraction #{description}",
       'Active Record before 7.2 leases connections in its own schema reads',
       -> { (spec = Gem.loaded_specs['activerecord']) && spec.version < Gem::Version.new('7.2') }]
    end,
    # The real-git example needs a machine whose git predates 2.31; CI images
    # carry a newer one, where the stubbed-version examples cover the notice.
    ['spec/integration/git_version_notice_spec.rb',
     'Git version notice says so with the real git of a machine older than 2.31',
     'needs a git older than 2.31',
     -> { !Woods::GitVersion.too_old?(Woods::GitVersion.parse(Open3.capture2('git', '--version').first)) }],
    # The examples that read real history skip on a git older than 2.31,
    # which cannot walk it; the skip reason names no version found.
    *['#available? probes once per capture',
      '#enrichment_summary counts every unit with facts as refreshed on a full run, and only noted units otherwise',
      '#commit_table builds the table over the application paths of the graph on a full run',
      '#commit_table keeps a current published table without walking history',
      ' a git too old for the history walk reads history as before on a git that is new enough',
      ' a git too old for the history walk behaves as before when the version cannot be read'].map do |description|
      ['spec/extraction/git_capture_spec.rb', "Woods::Extraction::GitCapture#{description}",
       'needs Git 2.31.0 or newer',
       -> { Woods::GitVersion.too_old?(Woods::GitVersion.parse(Open3.capture2('git', '--version').first)) }]
    end
  ].freeze

  def self.allowed?(example)
    ENTRIES.any? do |file, description, reason, unavailable|
      File.expand_path(example.metadata.fetch(:file_path)) == File.join(ROOT, file) &&
        example.full_description == description &&
        example.execution_result.pending_message == reason && unavailable.call
    end
  end
end

RSpec.configure do |config|
  config.after(:suite) do
    next unless ENV['CI']

    unexpected = RSpec.world.all_examples.select do |example|
      example.execution_result.status == :pending && !PendingPolicy.allowed?(example)
    end
    next if unexpected.empty?

    details = unexpected.map do |example|
      "#{example.location}: #{example.full_description} (#{example.execution_result.pending_message})"
    end
    raise "Unexpected pending examples in CI:\n#{details.join("\n")}"
  end
end

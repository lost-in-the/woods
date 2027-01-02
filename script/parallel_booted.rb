# frozen_string_literal: true

# Plans the booted (one Rails application per process) spec files as separate
# rspec processes, so a CI job runs them several at a time on its cores.
#
# A `:booted_app` spec boots `WoodsDummyApplication` in its process, and
# `Rails::Application` is a singleton, so every file keeps its own process
# except the small compatible pairs in {SHARED_GROUPS}. The two largest files
# are split across balanced line-filtered processes:
# - {HARNESS} (8,300+ lines): split by its two-space top-level declarations into
#   balanced buckets plus one process per `WOODS_DIFF_SEEDS` seed;
# - {BOOTED_EXTRACTION}: its first in-process `RSpec.describe` runs in one
#   process and its trailing subprocess-only `RSpec.describe` groups split across
#   balanced processes.
#
# Every planned job carries a unified elapsed-second weight so separate and
# combined booted runs schedule heaviest-first on the same scale.
require 'etc'
require 'rbconfig'
require_relative 'parallel_tmpdir'

module ParallelBooted # rubocop:disable Metrics/ModuleLength -- co-locates per-file elapsed weights with the planner
  ROOT = File.expand_path('..', __dir__)
  HARNESS = 'spec/integration/incremental_equivalence_spec.rb'
  BOOTED_EXTRACTION = 'spec/integration/booted_extraction_spec.rb'
  SOURCE_INPUT_DRIFT = 'spec/integration/source_input_drift_spec.rb'
  # Compatible pairs that share one rspec process. Keeping Linux-only
  # `writer_fencing_booted_spec.rb` paired with unconditional
  # `concurrent_extraction_pool_spec.rb` avoids `fail_if_no_examples` on macOS.
  SHARED_GROUPS = [
    %w[spec/integration/concurrent_extraction_pool_spec.rb spec/integration/writer_fencing_booted_spec.rb],
    %w[spec/integration/watch_startup_spec.rb spec/integration/managed_watch_spec.rb]
  ].freeze
  # Observed elapsed-second weights (Ruby 3.3 / Rails 7.2 hosted CI baseline)
  # for scheduling heaviest jobs first across separate and unified booted runs.
  FILE_WEIGHTS = {
    'spec/integration/source_input_drift_spec.rb' => 59.0,
    'spec/integration/library_contributors_spec.rb' => 40.0,
    'spec/integration/watch_daemon_spec.rb' => 34.0,
    'spec/extractors/flow_incremental_spec.rb' => 28.0,
    'spec/integration/hook_refresh_spec.rb' => 26.0,
    'spec/integration/concurrent_extraction_pool_spec.rb' => 25.0,
    'spec/integration/source_output_spec.rb' => 24.0,
    'spec/integration/watch_startup_spec.rb' => 20.0,
    'spec/generators/install_generator_spec.rb' => 20.0,
    'spec/integration/multi_database_concurrent_extraction_spec.rb' => 20.0,
    'spec/integration/job_queue_determinism_spec.rb' => 18.0,
    'spec/integration/writer_fencing_booted_spec.rb' => 18.0,
    'spec/integration/managed_watch_spec.rb' => 16.0,
    'spec/integration/managed_watch_boot_inputs_spec.rb' => 16.0,
    'spec/integration/source_manifest_capacity_spec.rb' => 15.0,
    'spec/integration/schema_readability_spec.rb' => 15.0,
    'spec/integration/worktree_seed_task_spec.rb' => 15.0,
    'spec/integration/multi_worktree_spec.rb' => 14.0,
    'spec/integration/assigned_value_classes_spec.rb' => 13.0,
    'spec/integration/autoload_concern_reload_spec.rb' => 11.0,
    'spec/integration/mailer_determinism_spec.rb' => 10.0,
    'spec/integration/declaration_identity_spec.rb' => 9.0,
    'spec/integration/multi_database_extraction_spec.rb' => 8.0,
    'spec/integration/partial_run_source_scopes_spec.rb' => 7.0,
    'spec/integration/lazy_routes_equivalence_spec.rb' => 6.0,
    'spec/integration/flow_action_owner_spec.rb' => 4.0,
    'spec/integration/git_version_notice_spec.rb' => 4.0,
    'spec/integration/validation_options_spec.rb' => 4.0,
    'spec/integration/callback_dispatch_forms_spec.rb' => 3.0,
    'spec/integration/scope_owner_forms_spec.rb' => 3.0,
    'spec/integration/session_controller_identity_spec.rb' => 3.0,
    'spec/integration/prepended_filter_forms_spec.rb' => 3.0,
    'spec/integration/multi_database_schema_comment_spec.rb' => 3.0,
    'spec/integration/multi_database_schema_spec.rb' => 3.0,
    'spec/integration/inflected_naming_spec.rb' => 3.0,
    'spec/integration/lookup_member_rails_macros_spec.rb' => 3.0,
    'spec/integration/pgvector_host_connection_spec.rb' => 2.0
  }.freeze
  DEFAULT_FILE_WEIGHT = 10.0
  BOOTED_SUBPROCESS_BUCKETS = 2
  BOOTED_IN_PROCESS_WEIGHT = 30.0
  BOOTED_SUBPROCESS_GROUP_WEIGHT = 6.0
  SOURCE_INPUT_DRIFT_BUCKETS = 2
  SOURCE_INPUT_DRIFT_SECONDS_PER_LAUNCH = 3.0
  # Measured elapsed seconds (scaled to Rails 7.2 tmpfs baseline) for heavy
  # harness top-level declarations whose runtime density diverges sharply from
  # raw source line count (0.026s/line to 0.197s/line). Unlisted declarations
  # fall back to `lines * HARNESS_SECONDS_PER_LINE`.
  HARNESS_DECLARATION_WEIGHTS = {
    "describe 'configuration sources (#678)' do" => 19.3,
    "describe 'documentation units' do" => 18.1,
    "describe 'component render targets' do" => 17.2,
    "describe 'seeding a worktree index (#854)' do" => 15.2,
    "describe 'unclaimed Ruby under app/ (#672, #673)' do" => 14.8,
    "describe 'test support, route coverage and factory classes' do" => 14.5,
    "describe 'JavaScript modules and the names templates reference them by (#679)' do" => 14.3,
    "describe 'database tables and external consumers (#669, #681)' do" => 13.6,
    "describe 'a constant added or removed under the scope of an untouched reference' do" => 11.5,
    "describe 'rake roots outside lib/tasks' do" => 10.1,
    "describe 'flow artifacts' do" => 9.5,
    "describe 'git enrichment summary' do" => 9.0,
    "describe 'helper call edges' do" => 8.0,
    "describe 'published source references (#475)' do" => 5.8,
    "describe 'standalone application modules (#552)' do" => 5.6,
    "describe 'one unit per class' do" => 4.6,
    "describe 'gap 4 — whole-app unit types' do" => 4.6,
    "describe 'a structural blast radius' do" => 4.3,
    "describe 'caller-dependent partials' do" => 4.2,
    "describe 'method effects (#680)' do" => 4.2
  }.freeze
  # Seconds per source line fallback for harness declarations without a
  # measured weight, keeping harness buckets on the same elapsed-second scale.
  HARNESS_SECONDS_PER_LINE = 0.045
  DEFAULT_BUCKETS = 4
  DEFAULT_DIFF_OPS = 60
  YJIT_MIN_SEED_OPS = 30
  # The harness's randomized example: one process per seed in WOODS_DIFF_SEEDS.
  RANDOMIZED_EXAMPLE = /^\s+it "stays equivalent to a full extraction over #\{DIFF_OPERATION_COUNT\} random operations/
  # A top-level declaration of the harness file: a group, an example, or a
  # loop that declares either, at the file's two-space indentation.
  TOP_LEVEL = /\A {2}(?:describe|context|it|%[iw]\[[^\]]*\]\.each|[A-Z_]+\.each)\b/
  # A group or example declaration at any depth. A loop is not one: RSpec
  # selects by the line an example or group is declared on, and a loop's
  # iterations all declare theirs on the one line inside it.
  DECLARATION = /\A\s+(?:describe|context|it)\b/
  # A top-level `RSpec.describe` block at column 0 (used to split
  # `booted_extraction_spec.rb` without mixing parsers with `HARNESS`).
  TOP_LEVEL_DESCRIBE = /\ARSpec\.describe\b/
  # A two-space top-level `it` example inside `source_input_drift_spec.rb`.
  TOP_LEVEL_EXAMPLE = /\A {2}it\b/
  SOURCE_DRIFT_LAUNCH = /\b(?:launch|command)\(/
  DEFAULT_SEEDS = '1,2,3'
  # Fewer, larger GC cycles for an extraction-heavy process: the booted
  # harness spent a quarter of its wall time marking a large live heap at the
  # defaults (measured 4-10% faster on its slowest examples). Set
  # WOODS_BOOTED_GC_TUNING=0 to run the children at Ruby's defaults.
  GC_TUNING = {
    'RUBY_GC_MALLOC_LIMIT' => '134217728', 'RUBY_GC_MALLOC_LIMIT_MAX' => '1073741824',
    'RUBY_GC_OLDMALLOC_LIMIT' => '134217728', 'RUBY_GC_OLDMALLOC_LIMIT_MAX' => '1073741824',
    'RUBY_GC_HEAP_OLDOBJECT_LIMIT_FACTOR' => '4.0', 'RUBY_GC_HEAP_GROWTH_FACTOR' => '2.0'
  }.freeze

  # One rspec process: its files (each optionally suffixed with `:LINE` filters),
  # the environment it adds, a label for the log, an elapsed-second weight for
  # scheduling, and whether this long-running worker enables YJIT.
  Job = Struct.new(:label, :arguments, :env, :weight, :yjit, keyword_init: true)

  # One top-level declaration of a split spec file: the line that selects it,
  # its scheduling weight, and whether it is the randomized harness example.
  Declaration = Struct.new(:line, :weight, :randomized, keyword_init: true)

  # Plan every process for +files+: shared pairs stay together, the harness
  # is split into +buckets+ line-filtered processes plus one per seed,
  # `booted_extraction_spec.rb` splits its in-process group from its trailing
  # subprocess groups, and every other file runs alone. Order is the schedule:
  # heaviest first, so the long processes start before short ones fill behind.
  #
  # @param files [Array<String>] spec paths relative to the repository root
  # @param buckets [Integer] how many processes the harness's non-randomized
  #   groups are split across
  # @param seeds [String] the WOODS_DIFF_SEEDS the harness runs
  # @param diff_ops [Integer] the WOODS_DIFF_OPS depth (scales seed weight & YJIT)
  # @param harness_source [String] the harness file's text
  # @param booted_extraction_source [String, nil] `booted_extraction_spec.rb` text
  # @return [Array<Job>]
  def self.plan(files, buckets: DEFAULT_BUCKETS, seeds: ENV.fetch('WOODS_DIFF_SEEDS', DEFAULT_SEEDS),
                diff_ops: Integer(ENV.fetch('WOODS_DIFF_OPS', DEFAULT_DIFF_OPS.to_s)),
                harness_source: File.read(File.join(ROOT, HARNESS), encoding: 'UTF-8'),
                booted_extraction_source: nil) # rubocop:disable Metrics/ParameterLists -- explicit DI seams for deterministic planner specs
    validate_positive_integer!('buckets', buckets)
    remaining = normalize_and_validate_files(files)
    jobs = split_special_files!(remaining, buckets: buckets, seeds: seeds, diff_ops: diff_ops,
                                           harness_source: harness_source,
                                           booted_extraction_source: booted_extraction_source)
    jobs.concat(file_jobs(remaining))
    jobs.sort_by.with_index { |job, index| [-job.weight.to_f, index] }
  end

  def self.validate_positive_integer!(name, value)
    return if value.is_a?(Integer) && value.positive?

    raise ArgumentError, "#{name} must be positive (got #{value.inspect})"
  end

  def self.normalize_and_validate_files(files)
    remaining = files.map { |file| file.delete_prefix("#{ROOT}/") }
    unknown = remaining.reject { |file| File.file?(File.join(ROOT, file)) }
    raise ArgumentError, "no such spec file: #{unknown.join(', ')}" unless unknown.empty?

    remaining
  end

  def self.split_special_files!(remaining, buckets:, seeds:, diff_ops:, harness_source:, booted_extraction_source:) # rubocop:disable Metrics/ParameterLists -- forwards planner options to split builders
    jobs = []
    if remaining.delete(HARNESS)
      jobs.concat(harness_jobs(harness_source, buckets: buckets, seeds: seeds, diff_ops: diff_ops))
    end
    if remaining.delete(BOOTED_EXTRACTION)
      source = booted_extraction_source || File.read(File.join(ROOT, BOOTED_EXTRACTION), encoding: 'UTF-8')
      jobs.concat(booted_extraction_jobs(source))
    end
    if remaining.delete(SOURCE_INPUT_DRIFT)
      source = File.read(File.join(ROOT, SOURCE_INPUT_DRIFT), encoding: 'UTF-8')
      jobs.concat(source_input_drift_jobs(source))
    end
    jobs
  end

  # One job per complete shared group among +files+, then one per other file.
  #
  # @return [Array<Job>]
  def self.file_jobs(files)
    remaining = files.dup
    groups = SHARED_GROUPS.select { |group| (group & remaining).size == group.size }
    groups.each { |group| remaining -= group }
    jobs = groups.map do |group|
      weight = group.sum { |file| FILE_WEIGHTS.fetch(file, DEFAULT_FILE_WEIGHT) }
      Job.new(label: label_for(group.first), arguments: group, env: {}, weight: weight, yjit: false)
    end
    jobs + remaining.map do |file|
      Job.new(label: label_for(file), arguments: [file], env: {},
              weight: FILE_WEIGHTS.fetch(file, DEFAULT_FILE_WEIGHT), yjit: false)
    end
  end

  def self.label_for(file)
    File.basename(file, '_spec.rb')
  end

  # Split `booted_extraction_spec.rb` by its column-0 `RSpec.describe` blocks:
  # the first group boots `WoodsDummyApplication` in-process and keeps its own
  # process; the trailing independent subprocess groups split into balanced
  # line-filtered jobs.
  #
  # @param source [String]
  # @param subprocess_buckets [Integer]
  # @return [Array<Job>]
  def self.booted_extraction_jobs(source, subprocess_buckets: BOOTED_SUBPROCESS_BUCKETS)
    describes = top_level_describes(source)
    raise ArgumentError, "#{BOOTED_EXTRACTION} declares no top-level RSpec.describe" if describes.empty?

    primary, *trailing = describes
    jobs = [
      Job.new(label: 'booted_extraction', arguments: ["#{BOOTED_EXTRACTION}:#{primary.line}"],
              env: {}, weight: BOOTED_IN_PROCESS_WEIGHT, yjit: false)
    ]
    return jobs if trailing.empty?

    split(trailing, [subprocess_buckets, trailing.size].min).each_with_index do |bucket, index|
      lines = bucket.map(&:line).sort
      weight = (bucket.size * BOOTED_SUBPROCESS_GROUP_WEIGHT).round(1)
      jobs << Job.new(label: "booted_extraction-sub-#{index + 1}",
                      arguments: ["#{BOOTED_EXTRACTION}:#{lines.join(':')}"],
                      env: {}, weight: weight, yjit: false)
    end
    jobs
  end

  # Split `source_input_drift_spec.rb` into balanced line-filtered jobs weighted
  # by extraction launch count so its 20 fresh-process Rails boots run across
  # two workers instead of one ~60s monolith.
  #
  # @param source [String]
  # @param buckets [Integer]
  # @return [Array<Job>]
  def self.source_input_drift_jobs(source, buckets: SOURCE_INPUT_DRIFT_BUCKETS)
    examples = source_input_drift_examples(source)
    split(examples, [buckets, examples.size].min).each_with_index.map do |bucket, index|
      selected = bucket.map(&:line).sort
      Job.new(label: "source_input_drift-#{index + 1}",
              arguments: ["#{SOURCE_INPUT_DRIFT}:#{selected.join(':')}"],
              env: {}, weight: bucket.sum(&:weight).round(1), yjit: false)
    end
  end

  def self.source_input_drift_examples(source)
    lines = source.lines
    starts = lines.each_index.select { |index| lines[index].match?(TOP_LEVEL_EXAMPLE) }
    raise ArgumentError, "#{SOURCE_INPUT_DRIFT} declares no top-level examples" if starts.empty?

    starts.each_with_index.map do |start, position|
      stop = starts[position + 1] || lines.size
      launches = [lines[start...stop].join.scan(SOURCE_DRIFT_LAUNCH).size, 1].max
      Declaration.new(line: start + 1, weight: (launches * SOURCE_INPUT_DRIFT_SECONDS_PER_LAUNCH).round(1),
                      randomized: false)
    end
  end
  private_class_method :source_input_drift_examples

  # Top-level `RSpec.describe` declarations in +source+ with their line spans.
  #
  # @param source [String]
  # @return [Array<Declaration>]
  def self.top_level_describes(source)
    lines = source.lines
    starts = lines.each_index.select { |index| lines[index].match?(TOP_LEVEL_DESCRIBE) }
    starts.each_with_index.map do |start, position|
      stop = starts[position + 1] || lines.size
      Declaration.new(line: start + 1, weight: stop - start, randomized: false)
    end
  end

  # The harness as several processes: its randomized example once per seed,
  # and every other top-level declaration in one of +buckets+ balanced
  # line-filtered processes.
  #
  # @return [Array<Job>]
  def self.harness_jobs(source, buckets:, seeds:, diff_ops: DEFAULT_DIFF_OPS)
    randomized, ordinary = top_level_declarations(source).partition(&:randomized)
    raise ArgumentError, 'the harness declares no randomized sequences example' if randomized.empty?

    seed_jobs(randomized.first.line, seeds: seeds, diff_ops: diff_ops) +
      ordinary_harness_jobs(ordinary, buckets: buckets)
  end

  def self.seed_jobs(line, seeds:, diff_ops:)
    weight = [(diff_ops / Float(DEFAULT_DIFF_OPS)) * 45.0, 5.0].max.round(1)
    yjit = diff_ops >= YJIT_MIN_SEED_OPS
    seeds.split(',').map do |seed|
      Job.new(label: "harness-seed-#{seed}", arguments: ["#{HARNESS}:#{line}"],
              env: { 'WOODS_DIFF_SEEDS' => seed }, weight: weight, yjit: yjit)
    end
  end

  def self.ordinary_harness_jobs(ordinary, buckets:)
    split(ordinary, [buckets, ordinary.size].min).each_with_index.map do |bucket, index|
      lines = bucket.map(&:line).sort
      weight = bucket.sum(&:weight).round(1)
      Job.new(label: "harness-#{index + 1}", arguments: ["#{HARNESS}:#{lines.join(':')}"], env: {},
              weight: weight, yjit: true)
    end
  end

  # The harness file's top-level declarations with elapsed-second weights that
  # balance the buckets (measured for heavy groups, line-span fallback otherwise).
  # A top-level loop is selected by the first group or example declared inside
  # it, which every iteration shares. The declaration holding the randomized
  # example is selected by that example's own line, so a seed process runs it
  # and nothing else.
  #
  # @param source [String]
  # @return [Array<Declaration>]
  # @raise [ArgumentError] when a top-level loop declares nothing
  def self.top_level_declarations(source)
    lines = source.lines
    starts = lines.each_index.select { |index| lines[index].match?(TOP_LEVEL) }
    starts.each_with_index.map { |start, position| declaration(lines, start, starts[position + 1] || lines.size) }
  end

  # The declaration for the top-level span +start...stop+ (0-based indexes).
  def self.declaration(lines, start, stop)
    randomized = (start...stop).find { |index| lines[index].match?(RANDOMIZED_EXAMPLE) }
    if randomized
      return Declaration.new(line: randomized + 1, weight: (stop - start) * HARNESS_SECONDS_PER_LINE, randomized: true)
    end

    selector = (start...stop).find { |index| lines[index].match?(DECLARATION) }
    raise ArgumentError, "no declaration inside the loop at #{HARNESS}:#{start + 1}" unless selector

    header = lines[start].strip
    weight = HARNESS_DECLARATION_WEIGHTS.fetch(header) { ((stop - start) * HARNESS_SECONDS_PER_LINE).round(2) }
    Declaration.new(line: selector + 1, weight: weight, randomized: false)
  end
  private_class_method :declaration

  # Greedy longest-first balancing of +items+ by weight into +count+ groups.
  # Deterministic for a given input order.
  #
  # @return [Array<Array>]
  def self.split(items, count)
    groups = Array.new(count) { [] }
    totals = Array.new(count, 0.0)
    items.sort_by.with_index { |item, index| [-item.weight, index] }.each do |item|
      target = totals.each_with_index.min_by { |total, index| [total, groups[index].size, index] }.last
      groups[target] << item
      totals[target] += item.weight
    end
    groups.reject(&:empty?)
  end

  # The command for one job: the repository's rspec, optional CLI `--yjit` for
  # long-running workers, no project options file, a progress format, optional
  # seed/JSON report output, and the job's file arguments.
  #
  # @return [Array<String>]
  def self.command(job, seed: nil, report_path: nil)
    yjit = ParallelTmpdir.yjit_flags(enabled: job.yjit == true)
    argv = [RbConfig.ruby, *yjit, File.join(ROOT, 'bin', 'rspec'), '--options', File::NULL, '--require', 'spec_helper',
            '--format', 'progress']
    argv += ['--seed', seed.to_s] if seed
    argv += ['--format', 'json', '--out', report_path] if report_path
    argv + job.arguments
  end

  # The environment a job's process adds: its own, the GC tuning unless
  # opted out, and a private TMPDIR and TEST_ENV_NUMBER so no two processes
  # share a scratch path.
  #
  # @return [Hash{String => String}]
  def self.environment(job, index, tmpdir)
    env = ENV.fetch('WOODS_BOOTED_GC_TUNING', '1') == '0' ? {} : GC_TUNING.dup
    env.merge!('TEST_ENV_NUMBER' => index.to_s, 'TMPDIR' => tmpdir)
    env.merge!(job.env)
  end

  def self.default_jobs
    Integer(ENV.fetch('WOODS_PARALLEL_PROCESSES', Etc.nprocessors.to_s))
  end
end

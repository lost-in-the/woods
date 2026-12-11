# frozen_string_literal: true

# lib/tasks/woods.rake
#
# Rake tasks for codebase indexing.
# These can be run manually or integrated into CI pipelines.
#
# Usage:
#   bundle exec rake woods:extract          # Full extraction
#   bundle exec rake woods:incremental      # Changed files only
#   bundle exec rake "woods:seed[DIR]"      # Seed a worktree index from another checkout
#   bundle exec rake woods:extract_framework # Rails/gem sources only
#   bundle exec rake woods:validate          # Validate index integrity
#   bundle exec rake woods:stats             # Show index statistics
#   bundle exec rake woods:clean             # Remove index
#   bundle exec rake woods:self_analyze      # Analyze gem's own source
#   bundle exec rake woods:flow[EntryPoint]  # Generate execution flow
#   bundle exec rake "woods:diagram[kind,identifier]" # Mermaid for one unit

# Reading Woods JSON artifacts with a bare File.read tags the result with the
# process's default external encoding — US-ASCII under LANG=C, the common
# case in CI and Docker — so a non-ASCII byte (e.g. a git branch name in the
# manifest) raises Encoding::InvalidByteSequenceError. AtomicFile.write is
# binmode, so the read side must go through AtomicFile.read to match.
require 'woods/rake_helpers'

namespace :woods do
  desc 'Full extraction of codebase for indexing'
  task extract: :environment do
    require 'woods/extractor'

    output_dir = ENV.fetch('WOODS_OUTPUT', Woods.configuration.output_dir)

    puts 'Starting full codebase extraction...'
    puts "Output directory: #{output_dir}"
    puts

    extractor = Woods::Extractor.new(output_dir: output_dir)
    results = Woods::RakeHelpers.woods_with_extraction_lock(output_dir) do
      extracted = extractor.extract_all
      extractor.raise_on_publication_failure!
      extracted
    end

    puts
    puts 'Extraction complete!'
    puts '=' * 50
    results.each do |type, units|
      puts "  #{type.to_s.ljust(15)}: #{units.size} units"
    end
    puts '=' * 50
    puts "  Total: #{results.values.sum(&:size)} units"
    skipped = Woods::RakeHelpers.woods_skipped_files_summary(output_dir)
    puts "  #{skipped}" if skipped
    puts "  #{Woods::RakeHelpers.woods_git_enrichment_summary(output_dir)}"
    timings = Woods::Extraction::ExtractorTimings.line(extractor.extractor_timings)
    puts "  #{timings}" if timings
    puts
    puts "Output written to: #{output_dir}"
    schema_warning = Woods::RakeHelpers.woods_schema_readability_warning(output_dir)
    warn schema_warning if schema_warning
  end

  desc 'Scan the forest — full extraction (alias for extract)'
  task scan: :extract

  # `rake -T` shows the first sentence; `rake -D woods:incremental` the rest.
  desc <<~DESC
    Incremental extraction of changed files (by default: since HEAD~1, including uncommitted work).
    Change set, first match wins: CHANGED_FILES (comma-separated paths; git is not consulted),
    then CI_COMMIT_BEFORE_SHA..CI_COMMIT_SHA (GitLab), then origin/$GITHUB_BASE_REF...HEAD (GitHub),
    else `git diff HEAD~1`: the last commit plus the working tree's staged and unstaged changes to
    tracked files, plus any file that no longer matches the published index (an edit that was
    extracted and then reverted, a new file git does not track yet). A changed restart input (Gemfile, Gemfile.lock,
    config/initializers/, db/schema.rb, ...) runs a full extraction, and the task prints each path
    that forced it and whether it came from a commit or the working tree. Set CHANGED_FILES to
    choose the paths yourself.
  DESC
  task incremental: :environment do
    require 'woods/extractor'
    require 'woods/input_rules'

    output_dir = ENV.fetch('WOODS_OUTPUT', Woods.configuration.output_dir)

    # Determine changed files from CI environment or git. A failed range is
    # decided here too — stand down under a covering daemon, or fail loudly —
    # BEFORE the empty-range exit below can mistake it for "nothing changed"
    # (M1).
    changed_files = Woods::RakeHelpers.woods_incremental_changed_paths(output_dir)

    # Filter to paths that imply extraction work. The rule set lives in
    # PathDispatcher alongside the dispatch itself — a second hand-maintained
    # pattern list here would drift, and a path this filter drops never
    # reaches the index however good the dispatch behind it is (#164).
    input_rules = Woods::InputRules.for_index(output_dir, root: Rails.root)
    changed_files = changed_files.reject(&:empty?).reject { |path| input_rules.action(path) == :ignore }
    forcing = changed_files.select { |path| input_rules.action(path) == :full }
    full = forcing.any?

    if changed_files.empty?
      puts 'No relevant files changed. Skipping extraction.'
      exit 0
    end

    case Woods::RakeHelpers.woods_daemon_coverage(output_dir)
    when :running
      puts 'A watch daemon is maintaining this index — skipping.'
      puts 'It reconciles anything changed since the last publish when it starts, so these are covered.'
      puts 'Set WOODS_IGNORE_WATCH=1 to extract anyway.'
      exit 0
    when :degraded
      # Alive but unable to update. Standing down here would exit 0 over work
      # nothing is actually doing.
      puts 'Warning: a watch daemon is alive but degraded — extracting anyway rather than assuming coverage.'
    end

    puts "#{full ? 'Full' : 'Incremental'} extraction for #{changed_files.size} changed files..."
    changed_files.each { |f| puts "  - #{f}" }
    puts
    if full
      # Name what forced the full run and where it came from (#948): the
      # default range reads the working tree, so an uncommitted restart
      # input forces one as surely as a committed one.
      Woods::RakeHelpers.woods_full_run_reason(forcing).each { |line| puts line }
      puts
    end

    extractor = Woods::Extractor.new(output_dir: output_dir)
    affected = Woods::RakeHelpers.woods_with_extraction_lock(output_dir) do
      extracted = if full
                    extractor.extract_all.values.flatten(1).map(&:identifier).uniq
                  else
                    extractor.extract_changed(changed_files)
                  end
      extractor.raise_on_publication_failure!
      extracted
    end

    puts
    radius = extractor.last_blast_radius_size if !full && extractor.respond_to?(:last_blast_radius_size)
    blast = " (blast radius: #{radius} units)" if radius
    puts "Re-extracted #{affected.size} affected units#{blast}."
    puts Woods::RakeHelpers.woods_git_enrichment_summary(output_dir)
    timings = Woods::Extraction::ExtractorTimings.line(extractor.extractor_timings)
    puts timings if timings
    schema_warning = Woods::RakeHelpers.woods_schema_readability_warning(output_dir)
    warn schema_warning if schema_warning
  end

  desc 'Seed this worktree\'s index from another checkout\'s published index, then update it incrementally'
  task :seed, [:from] => :environment do |_task, args|
    require 'woods/worktree_seed'

    source = args[:from]
    if source.nil? || source.empty?
      puts 'Usage: rake "woods:seed[/path/to/other/checkout/tmp/woods]"'
      exit 1
    end

    output_dir = ENV.fetch('WOODS_OUTPUT', Woods.configuration.output_dir)

    unless Woods::RakeHelpers.woods_daemon_coverage(output_dir) == :none
      puts 'A watch daemon is maintaining this index, so it is not seeded over.'
      exit 0
    end

    puts "Seeding #{output_dir} from #{source}..."
    result = Woods::RakeHelpers.woods_with_extraction_lock(output_dir) do
      Woods::WorktreeSeed.new(source_dir: source, output_dir: output_dir, root: Rails.root).call
    end

    case result.mode
    when :seeded
      puts "Seeded and brought up to date with #{result.changed.size} changed paths."
    when :skipped
      puts "Nothing to do: #{result.reason}."
    else
      puts "Not seeded, ran a full extraction instead: #{result.reason}"
    end
  end

  desc 'Consume an encoded hook refresh batch (internal plugin transport)'
  task :hook_refresh, [:batch] do |_task, args|
    require 'woods/hooks/refresh'
    Woods::Hooks::Refresh.new(args[:batch]).call
  end

  desc 'Verify indexed source content without booting Rails (encoded options are optional)'
  task :source_status, [:options] do |_task, args|
    require 'woods/source_inputs/status'
    puts JSON.generate(Woods::SourceInputs::Status.from_transport(args[:options]))
  end

  desc 'Compute, save locally and render an impact report from retained generations'
  task :impact, %i[from to] do |_task, args|
    require 'woods/impact/task'
    Woods::Impact::Task.new(from: args[:from], to: args[:to]).run
  end

  desc 'Mermaid for one unit from the published index (neighbourhood, schema, lifecycle or impact)'
  task :diagram, %i[kind identifier] do |_task, args|
    require 'woods/diagrams/task'
    result = Woods::Diagrams::Task.new(kind: args[:kind], identifier: args[:identifier]).run
    exit 1 unless result.drawn?
  rescue Woods::Diagrams::InvalidRequest, Woods::Diagrams::UnitNotFound => e
    abort e.message
  end

  desc 'Tend the garden — incremental extraction (alias for incremental; see `rake -D woods:incremental`)'
  task tend: :incremental

  desc 'Watch the app and keep the index current (resident daemon)'
  task :watch do
    require 'woods/watch/managed_child'
    managed_child = Woods::Watch::ManagedChild.from_env
    managed_child&.call(:task_loaded, woods_version: Woods::VERSION)
    # Observe inputs before Rails initializes. A snapshot taken in Daemon.new
    # would silently bless edits made while initializers were running.
    require 'woods/watch/boot_snapshot'
    environment = Rake::Task[:environment]
    fresh_environment = !environment.already_invoked && !Rails.application.initialized?
    boot_snapshot = Woods::Watch::BootSnapshot.new(root: Rails.root) if fresh_environment
    environment.invoke
    if managed_child && !Rails.env.development?
      managed_child.call(:terminal, reason: 'unsupported_environment')
      warn 'Managed Woods watching requires the finalized Rails development environment.'
      next
    end
    # Both, and the extractor is not optional. The daemon's default
    # extractor_factory names Woods::Extractor lazily, so omitting this require
    # loaded and started cleanly and then NameError'd on the first real cycle —
    # which the failure posture turns into a permanently degraded daemon rather
    # than a crash. Every spec pre-requires the extractor in its own setup, so
    # the suite stayed green over a broken entry point.
    require 'woods/extractor'
    require 'woods/watch/daemon'

    output_dir = ENV.fetch('WOODS_OUTPUT', Woods.configuration.output_dir)
    managed_child&.call(:identity, root: File.expand_path(Rails.root.to_s), index: File.expand_path(output_dir.to_s))

    poll_interval = begin
      Float(ENV.fetch('WOODS_WATCH_POLL_INTERVAL', Woods::Watch::Watcher::DEFAULT_POLL_INTERVAL))
    rescue ArgumentError, TypeError
      raise ArgumentError, 'WOODS_WATCH_POLL_INTERVAL must be a positive finite number of seconds'
    end

    daemon = Woods::Watch::Daemon.new(
      output_dir: output_dir,
      root: Rails.root,
      debounce: Float(ENV.fetch('WOODS_WATCH_DEBOUNCE', Woods::Watch::Daemon::DEFAULT_DEBOUNCE)),
      full_extraction_threshold: Integer(
        ENV.fetch('WOODS_WATCH_FULL_THRESHOLD', Woods::Watch::Daemon::DEFAULT_FULL_EXTRACTION_THRESHOLD)
      ),
      poll_interval: poll_interval,
      # The documented fix for a container watching a bind mount, where native
      # FS events do not propagate and the daemon would sit silent. Nothing
      # exposed it before, which made the advice unfollowable.
      force_polling: ENV['WOODS_WATCH_POLL'] == '1', # container autodetect also applies; see Watcher.containerized?
      idle_timeout: Woods::RakeHelpers.woods_watch_idle_timeout,
      catch_up: ENV['WOODS_WATCH_CATCH_UP'] != '0',
      boot_snapshot: boot_snapshot,
      lifecycle: managed_child,
      conservative_claims: !managed_child.nil?,
      logger: Rails.logger
    )

    # The trap sets a flag and nothing else. `daemon.stop` reaches
    # `Listen::Listener#stop`, which drives a state machine behind mutexes —
    # and taking a mutex in trap context raises ThreadError on some Ruby
    # versions, turning Ctrl-C into a crash instead of a clean shutdown. A tiny
    # supervisor thread does the real work outside trap context.
    stop_requested = Queue.new
    %w[INT TERM].each { |sig| Signal.trap(sig) { stop_requested.push(sig) } }
    Thread.new do
      stop_requested.pop
      daemon.stop
    end

    puts "Watching #{Rails.root} — index at #{output_dir}"
    puts 'Ctrl-C to stop.'
    puts

    reason = daemon.run
    managed_child&.call(:terminal, reason: reason.to_s)

    if reason == :restart_required
      # Boot-captured state changed; Rails cannot reload it. Exit non-zero so
      # a supervisor (foreman, systemd, `docker compose` restart policy)
      # brings the process back with the new configuration.
      warn 'Restart required — boot-captured configuration changed. Exiting for a supervisor to restart.'
      exit 75 # EX_TEMPFAIL
    end

    if reason == :already_running && managed_child.nil?
      # The daemon's stand-down warning goes to the Rails log, and a raw task
      # has no launcher to explain it, so say who holds the index and what next.
      lease = Woods::Watch::ClaimLease
      owner = lease.owner(output_dir)
      record = begin
        JSON.parse(lease.new(output_dir).snapshot)
      rescue StandardError
        nil
      end
      holder = if owner
                 "#{output_dir} is claimed by pid #{owner['pid']} on host #{owner['host']}"
               else
                 "another watch daemon already maintains #{output_dir}"
               end
      step = record.is_a?(Hash) && record['token'] ? "run: #{lease.recovery_command(output_dir)}" : lease::MANUAL_STEP
      warn "[woods-watch] Standing down: #{holder}. If that watcher no longer exists, #{step}."
    end

    puts 'Watcher stopped.'
  ensure
    managed_child&.close
  end

  desc 'Keep watch over the woods — resident index daemon (alias for watch)'
  task guard: :watch

  desc 'Report whether a watch daemon is maintaining this index (exit 0 if alive)'
  # Deliberately not `=> :environment`. This reads one small JSON file, and the
  # whole point is that a worktree hook can call it before deciding whether to
  # do real work — paying a full Rails boot to find out would cost more than the
  # sync it is trying to avoid. WOODS_OUTPUT covers the non-default layout;
  # otherwise the conventional path is derived without booting.
  task :watch_status do
    require 'woods/watch/status'
    require 'json'

    output_dir = ENV.fetch('WOODS_OUTPUT') { File.join(Woods::RakeHelpers.woods_task_root, 'tmp/woods') }
    status = Woods::Watch::Status.new(output_dir: output_dir)

    # `report`, not `read`: `state` is derived from liveness at read time, so a
    # daemon that died without clearing its record shows `dead` or `stale`
    # rather than the `running` it last wrote. The daemon's own word
    # is kept as `recorded_state`.
    report = status.report
    puts JSON.pretty_generate(report)
    # Exit status is the point: a worktree hook can `rake woods:watch_status ||
    # start_daemon` without parsing anything.
    exit(report['alive'] ? 0 : 1)
  end

  desc 'Re-run named extractors wholesale, e.g. woods:refresh[routes,middleware]'
  task :refresh, [:extractor] => :environment do |_task, args|
    require 'woods/extractor'

    keys = [args[:extractor], *args.extras].compact.map(&:strip).reject(&:empty?)

    if keys.empty?
      puts 'Usage: rake "woods:refresh[routes]"  (comma-separate for several)'
      puts
      puts 'Whole-app extractors — no per-file entry point, so these are the'
      puts 'ones a targeted refresh is normally for:'
      puts "  #{Woods::Extractor::WHOLE_APP_EXTRACTORS.keys.sort.join(', ')}"
      puts
      puts 'Any extractor key is accepted:'
      puts "  #{Woods::Extractor::EXTRACTORS.keys.sort.join(', ')}"
      exit 1
    end

    output_dir = ENV.fetch('WOODS_OUTPUT', Woods.configuration.output_dir)
    extractor = Woods::Extractor.new(output_dir: output_dir)

    # A refresh is a fourth writer against this index, and it rewrites the whole
    # dependency graph. Two writers loading the persisted graph, mutating
    # divergent copies and writing back means the last one silently discards the
    # other's work — and then bumps the generation, telling readers the
    # clobbered state is fresh. Atomic writes do not help: each write is
    # individually intact, the *set* is not. So it serializes like the others.
    begin
      result = Woods::RakeHelpers.woods_with_extraction_lock(output_dir) do
        refreshed = extractor.refresh(*keys)
        extractor.raise_on_publication_failure!
        refreshed
      end
    rescue ArgumentError => e
      puts "ERROR: #{e.message}"
      puts "Known extractors: #{Woods::Extractor::EXTRACTORS.keys.sort.join(', ')}"
      exit 1
    end

    puts "Refreshed: #{result[:types].join(', ')}"
    puts "Warning: ignored unknown extractor(s): #{result[:unknown].join(', ')}" if result[:unknown].any?
    puts "#{result[:touched].size} unit(s) written or removed."
    timings = Woods::Extraction::ExtractorTimings.line(extractor.extractor_timings)
    puts timings if timings
  end

  desc 'Extract only Rails/gem framework sources (run when dependencies change)'
  task extract_framework: :environment do
    require 'woods/extractor'

    output_dir = ENV.fetch('WOODS_OUTPUT', Woods.configuration.output_dir)

    puts 'Extracting Rails and gem framework sources...'
    puts "Rails version: #{Rails.version}"
    puts

    # Back-compat alias for `woods:refresh[rails_source]` (#169). The old body
    # hand-wrote unit JSON with a bare File.write — no AtomicFile, no path
    # normalization, no _index.json, no manifest counts, no PipelineLock, no
    # generation bump — so the units it produced were invisible to
    # generation-keyed readers and went stale forever. Routing through
    # Extractor#refresh sends framework sources through the same write
    # pipeline (and the same writer lock) as every other unit type. This runs
    # regardless of `include_framework_sources` — an explicit invocation is
    # the escape hatch the knob deliberately leaves open.
    extractor = Woods::Extractor.new(output_dir: output_dir)
    result = Woods::RakeHelpers.woods_with_extraction_lock(output_dir) do
      refreshed = extractor.refresh(:rails_source)
      extractor.raise_on_publication_failure!
      refreshed
    end

    puts "Extracted #{result[:touched].size} framework source unit(s)."
    puts "Output: #{Pathname.new(output_dir).join('rails_source')}"
  end

  desc 'Validate extracted index integrity'
  task validate: :environment do
    require 'woods/resilience/index_validator'

    output_dir = Pathname.new(ENV.fetch('WOODS_OUTPUT', Woods.configuration.output_dir))

    unless output_dir.exist?
      puts "ERROR: Index directory does not exist: #{output_dir}"
      exit 1
    end

    manifest_path = Woods::RakeHelpers.woods_payload_dir(output_dir).join('manifest.json')
    unless manifest_path.exist?
      puts 'ERROR: Manifest not found. Run extraction first.'
      exit 1
    end

    manifest = Woods::RakeHelpers.woods_parse_index_json(
      Woods::IndexFile.read(manifest_path.dirname, 'manifest.json'), 'woods:validate', 'manifest.json',
      expect: Hash
    )

    puts 'Validating index...'
    puts "  Extracted at: #{manifest['extracted_at']}"
    puts "  Git SHA: #{manifest['git_sha']}"
    puts

    # One implementation of the check (B-128): the class the worktree
    # integration spec asserts through is the one this task runs.
    report = Woods::Resilience::IndexValidator.new(index_dir: output_dir.to_s, app_root: Rails.root.to_s).validate
    errors = report.errors
    warnings = report.warnings

    if errors.any?
      puts 'ERRORS:'
      errors.each { |e| puts "  ✗ #{e}" }
    end

    if warnings.any?
      puts 'WARNINGS:'
      warnings.each { |w| puts "  ⚠ #{w}" }
    end

    skipped = Woods::RakeHelpers.woods_skipped_files_summary(output_dir)
    puts "INFO:\n  #{skipped}" if skipped

    puts "Incremental: #{report.incremental}" if report.incremental

    if errors.empty? && warnings.empty?
      puts '✓ Index is valid.'
    elsif errors.empty?
      puts "\n✓ Index is valid with #{warnings.size} warning(s)."
    else
      puts "\n✗ Index has #{errors.size} error(s)."
      exit 1
    end
  end

  desc 'Vet the data — validate index integrity (alias for validate)'
  task vet: :validate

  desc 'Pin a retained generation against payload retention'
  task :pin, [:generation] => :environment do |_task, args|
    require 'woods/payload_store'

    output_dir = ENV.fetch('WOODS_OUTPUT', Woods.configuration.output_dir)
    added = Woods::PayloadStore.new(output_dir).pin(args[:generation])
    puts "#{added ? 'Pinned' : 'Already pinned'} generation #{args[:generation]}"
  end

  desc 'Release a persistent generation retention pin'
  task :unpin, [:generation] => :environment do |_task, args|
    require 'woods/payload_store'

    output_dir = ENV.fetch('WOODS_OUTPUT', Woods.configuration.output_dir)
    released = Woods::PayloadStore.new(output_dir).unpin(args[:generation])
    puts "#{released ? 'Unpinned' : 'Already unpinned'} generation #{args[:generation]}"
  end

  desc 'Show index statistics'
  task stats: :environment do
    require 'woods/payload_store'
    require 'woods/git_enrichment_summary'

    output_dir = Pathname.new(ENV.fetch('WOODS_OUTPUT', Woods.configuration.output_dir))

    unless output_dir.exist?
      puts 'Index directory does not exist. Run extraction first.'
      exit 1
    end

    payload_dir = Woods::RakeHelpers.woods_payload_dir(output_dir)
    manifest_text = Woods::IndexFile.read_if_present(payload_dir, 'manifest.json')
    manifest = {}
    if manifest_text
      manifest = Woods::RakeHelpers.woods_parse_index_json(manifest_text, 'woods:stats', 'manifest.json', expect: Hash)
    end

    pins = Woods::PayloadStore.new(output_dir).pins

    puts 'Woods Index Statistics'
    puts '=' * 50
    puts "  Extracted at:  #{manifest['extracted_at'] || 'unknown'}"
    puts "  Rails version: #{manifest['rails_version'] || 'unknown'}"
    puts "  Ruby version:  #{manifest['ruby_version'] || 'unknown'}"
    puts "  Git SHA:       #{manifest['git_sha'] || 'unknown'}"
    puts "  Git branch:    #{manifest['git_branch'] || 'unknown'}"
    puts "  #{Woods::GitEnrichmentSummary.line(Woods::GitEnrichmentSummary.from_manifest(manifest))}"
    puts "  Persistent pins: #{pins.empty? ? 'none' : pins.join(', ')}"
    puts

    puts 'Units by Type'
    puts '-' * 50

    total_size = 0
    total_units = 0
    total_chunks = 0

    counts = manifest['counts'] || {}
    unless counts.is_a?(Hash)
      abort 'woods:stats could not read manifest.json in the index (counts is not a JSON object). ' \
            'Run woods:extract again, then retry.'
    end
    counts.each do |type, count|
      type_dir = payload_dir.join(type)
      next unless Woods::IndexFile.directory(payload_dir, type)

      # lstat: a size is never taken through a link.
      type_size = Dir[type_dir.join('*.json')].sum { |f| File.lstat(f).size }
      total_size += type_size
      total_units += count

      # Count chunks from index
      index_text = Woods::IndexFile.read_if_present(payload_dir, File.join(type, '_index.json'))
      type_chunks = 0
      if index_text
        index = Woods::RakeHelpers.woods_parse_index_json(index_text, 'woods:stats', "#{type}/_index.json",
                                                          expect: Array)
        type_chunks = index.sum { |u| u['chunk_count'] || 0 }
        total_chunks += type_chunks
      end

      puts "  #{type.ljust(15)}: #{count.to_s.rjust(4)} units, #{type_chunks.to_s.rjust(4)} chunks, " \
           "#{(type_size / 1024.0).round(1).to_s.rjust(8)} KB"
    end

    puts '-' * 50
    puts "  #{'Total'.ljust(15)}: #{total_units.to_s.rjust(4)} units, #{total_chunks.to_s.rjust(4)} chunks, " \
         "#{(total_size / 1024.0).round(1).to_s.rjust(8)} KB"
    puts

    # Dependency graph stats
    graph_text = Woods::IndexFile.read_if_present(payload_dir, 'dependency_graph.json')
    if graph_text
      graph = Woods::RakeHelpers.woods_parse_index_json(graph_text, 'woods:stats', 'dependency_graph.json',
                                                        expect: Hash)
      stats = graph['stats'] || {}
      puts 'Dependency Graph'
      puts '-' * 50
      puts "  Nodes: #{stats['node_count'] || 'unknown'}"
      puts "  Edges: #{stats['edge_count'] || 'unknown'}"
      require 'woods/tasks'
      Woods::Tasks.print_code_reference_counts(Woods::Tasks.code_reference_counts(payload_dir))
    end
  end

  desc 'Take a look — show index statistics (alias for stats)'
  task look: :stats

  desc 'Clean extracted index'
  task clean: :environment do
    output_dir = Pathname.new(ENV.fetch('WOODS_OUTPUT', Woods.configuration.output_dir))

    if output_dir.exist?
      puts "Removing #{output_dir}..."
      exit 1 unless Woods::RakeHelpers.woods_clean_index(output_dir) == :cleaned
      puts 'Done.'
    else
      puts 'Index directory does not exist.'
    end
  end

  desc 'Clear the brush — remove index (alias for clean)'
  task clear: :clean

  # Internal debugging tool — hidden from `rails -T`
  task :retrieve, [:query] => :environment do |_t, args|
    query = args[:query] || raise('Usage: rake woods:retrieve[query]')

    puts Woods::RakeHelpers.woods_run_retrieval(query)
  end

  desc 'Embed all extracted units'
  task embed: :environment do
    require 'woods'
    require 'woods/tasks'

    # Embedding writes dumps/, checkpoint.json and woods.json under the same
    # output dir the extraction writers own — and `woods:clean` deletes them —
    # so it serializes on the same PipelineLock (#170). One lock domain per
    # index, deliberately coarse: an embed does block an extract it doesn't
    # byte-conflict with, but the failure the lock prevents is a concurrent
    # clean/extract silently clobbering a dump mid-promotion, and a second
    # lock name would reintroduce exactly the unlocked-writer gap.
    output_dir = ENV.fetch('WOODS_OUTPUT', Woods.configuration.output_dir)

    indexer = Woods::Tasks.build_embed_indexer
    puts 'Embedding all extracted units...'
    stats = Woods::RakeHelpers.woods_abort_on_refused_index_file('woods:embed') do
      Woods::RakeHelpers.woods_with_extraction_lock(output_dir) { indexer.index_all }
    end
    Woods::Tasks.print_embed_stats(stats, mode: :full)
    Woods::RakeHelpers.woods_exit_on_reported_errors(stats[:errors])
  end

  desc 'Nest the data — embed all units (alias for embed)'
  task nest: :embed

  desc 'Embed changed units only (incremental)'
  task embed_incremental: :environment do
    require 'woods'
    require 'woods/tasks'

    # Same lock domain as woods:embed — see the comment there (#170).
    output_dir = ENV.fetch('WOODS_OUTPUT', Woods.configuration.output_dir)

    indexer = Woods::Tasks.build_embed_indexer
    puts 'Embedding changed units (incremental)...'
    stats = Woods::RakeHelpers.woods_abort_on_refused_index_file('woods:embed_incremental') do
      Woods::RakeHelpers.woods_with_extraction_lock(output_dir) { indexer.index_incremental }
    end
    Woods::Tasks.print_embed_stats(stats, mode: :incremental)
    Woods::RakeHelpers.woods_exit_on_reported_errors(stats[:errors])
  end

  desc 'Hone the blade — incremental embedding (alias for embed_incremental)'
  task hone: :embed_incremental

  # Internal debugging tool — hidden from `rails -T`
  task :self_analyze do
    require 'digest'
    require 'json'
    require 'fileutils'
    require 'woods/ruby_analyzer'
    require 'woods/dependency_graph'
    require 'woods/graph_analyzer'
    require 'woods/ruby_analyzer/mermaid_renderer'
    require 'woods/atomic_file'
    require 'woods/index_file'

    gem_root = File.expand_path('../..', __dir__)
    json_dir = File.join(gem_root, 'tmp', 'woods_self')
    docs_dir = File.join(gem_root, 'docs', 'self-analysis')
    manifest_path = File.join(json_dir, 'manifest.json')

    # 1. Check staleness via source_checksum
    lib_files = Dir.glob(File.join(gem_root, 'lib', '**', '*.rb'))
    source_content = lib_files.map { |f| File.binread(f) }.join
    source_checksum = Digest::SHA256.hexdigest(source_content)

    if File.exist?(manifest_path)
      existing = Woods::IndexFile.parse_json(Woods::AtomicFile.read(manifest_path), 'manifest.json', expect: Hash)
      if existing['source_checksum'] == source_checksum
        puts 'Source unchanged — skipping self-analysis.'
        next
      end
    end

    puts 'Running self-analysis on gem source...'

    # 2. Run RubyAnalyzer
    units = Woods::RubyAnalyzer.analyze(paths: [File.join(gem_root, 'lib', 'woods')])
    puts "  Analyzed #{units.size} units"

    # 3. Build DependencyGraph + GraphAnalyzer
    graph = Woods::DependencyGraph.new
    units.each { |unit| graph.register(unit) }
    analyzer = Woods::GraphAnalyzer.new(graph)
    analysis = analyzer.analyze
    graph_data = graph.to_h

    # 4. Write JSON to tmp/woods_self/
    FileUtils.mkdir_p(json_dir)

    units.each do |unit|
      file_name = "#{unit.identifier.gsub(/[^a-zA-Z0-9_]/, '_')}.json"
      File.write(
        File.join(json_dir, file_name),
        JSON.pretty_generate(unit.to_h)
      )
    end

    File.write(
      File.join(json_dir, 'dependency_graph.json'),
      JSON.pretty_generate(graph_data)
    )

    File.write(
      File.join(json_dir, 'analysis.json'),
      JSON.pretty_generate(analysis)
    )

    manifest = {
      'source_checksum' => source_checksum,
      'generated_at' => Time.now.iso8601,
      'unit_count' => units.size,
      'node_count' => graph_data[:stats][:node_count],
      'edge_count' => graph_data[:stats][:edge_count]
    }
    File.write(manifest_path, JSON.pretty_generate(manifest))

    # 5. Render Mermaid to docs/self-analysis/
    FileUtils.mkdir_p(docs_dir)
    renderer = Woods::RubyAnalyzer::MermaidRenderer.new

    # architecture.md embeds the call-graph, dependency-map, and dataflow
    # renders as sections; emitting them as standalone files too duplicated
    # ~13k generated lines in the docs tree for no reader benefit.
    File.write(
      File.join(docs_dir, 'architecture.md'),
      renderer.render_architecture(units, graph_data, analysis)
    )

    puts "  JSON output: #{json_dir}"
    puts "  Mermaid docs: #{docs_dir}"
    puts 'Self-analysis complete.'
  end

  # Internal developer tool. Unlike self_analyze, this publishes an ordinary
  # index generation that the packaged Index MCP server can read. It is
  # intentionally Woods-only and static: it does not boot Rails.
  task :self_map, [:output_dir] do |_task, args|
    require 'woods/gem_mapper'

    gem_root = File.expand_path('../..', __dir__)
    output_dir = args[:output_dir] || ENV.fetch('WOODS_SELF_MAP_OUTPUT', File.join(gem_root, 'tmp', 'woods_self_map'))
    result = Woods::GemMapper.new(root: gem_root, output_dir: output_dir).map!
    puts "Woods self-map #{result[:status]} (generation #{result[:generation]}) at #{output_dir}"
  end

  desc 'Generate a static development guide for the Woods source checkout (no Rails boot)'
  task :self_docs do
    require 'woods/self_map/task'

    root = File.expand_path('../..', __dir__)
    puts Woods::SelfMap::Task.from_environment(root).docs
  end

  desc 'Explain static candidate impact of Woods paths; optional explicit retained baseline generation'
  task :self_impact, %i[paths base_generation] do |_task, args|
    require 'shellwords'
    require 'woods/self_map/task'

    root = File.expand_path('../..', __dir__)
    given = args[:paths] || ENV.fetch('CHANGED_FILES', nil)
    paths = given ? Shellwords.split(given) : Woods::GemMapAffectedSpecs.changed_paths(root)
    options = JSON.parse(ENV.fetch('WOODS_SELF_IMPACT_OPTIONS', '{}'), symbolize_names: true)
    raise ArgumentError, 'Self-impact options must be a JSON object' unless options.is_a?(Hash)

    puts Woods::SelfMap::Task.from_environment(root).impact(paths: paths, base_generation: args[:base_generation],
                                                            options: options)
  end

  # Internal developer tool (#926): the specs a change to this gem reaches,
  # read off the self-map, one path per line. Changed paths come from the
  # argument (space-separated), CHANGED_FILES, or the diff against
  # origin/main plus uncommitted work. Hubs it did not expand go to stderr.
  task :affected_specs, [:paths] do |_task, args|
    require 'woods/gem_mapper'
    require 'woods/gem_map_affected_specs'
    require 'woods/published_index'

    gem_root = File.expand_path('../..', __dir__)
    output_dir = ENV.fetch('WOODS_SELF_MAP_OUTPUT', File.join(gem_root, 'tmp', 'woods_self_map'))
    Woods::GemMapper.new(root: gem_root, output_dir: output_dir).map!
    given = args[:paths] || ENV.fetch('CHANGED_FILES', nil)
    paths = given ? given.split : Woods::GemMapAffectedSpecs.changed_paths(gem_root)
    result = Woods::GemMapAffectedSpecs.new(Woods::PublishedIndex.open(output_dir)).for(paths)
    warn "[woods] hubs not expanded, consider a broader run: #{result[:hubs].join(', ')}" if result[:hubs].any?
    puts result[:specs]
  end

  desc 'Generate execution flow document for a Rails entry point'
  task :flow, [:entry_point] => :environment do |_t, args|
    require 'json'
    require 'woods/flow_assembler'
    require 'woods/dependency_graph'

    entry_point = args[:entry_point]
    unless entry_point
      puts 'Usage: rake woods:flow[EntryPoint#method]'
      exit 1
    end

    output_dir = ENV.fetch('WOODS_OUTPUT', Woods.configuration.output_dir)
    graph_path = File.join(Woods::RakeHelpers.woods_payload_dir(output_dir).to_s, 'dependency_graph.json')

    unless File.exist?(graph_path)
      puts "ERROR: Dependency graph not found at #{graph_path}"
      puts 'Run woods:extract first.'
      exit 1
    end

    graph_data = Woods::RakeHelpers.woods_parse_index_json(
      Woods::IndexFile.read(File.dirname(graph_path), 'dependency_graph.json'), 'woods:flow', 'dependency_graph.json',
      expect: Hash
    )
    graph = Woods::DependencyGraph.from_h(graph_data)

    max_depth = ENV.fetch('MAX_DEPTH', 5).to_i
    assembler = Woods::FlowAssembler.new(graph: graph, extracted_dir: Woods::RakeHelpers.woods_payload_dir(output_dir).to_s)
    flow = assembler.assemble(entry_point, max_depth: max_depth)

    format = ENV.fetch('FORMAT', 'markdown').downcase

    case format
    when 'json'
      puts JSON.pretty_generate(flow.to_h)
    else
      puts flow.to_markdown
    end
  end

  desc 'Removed in Woods 2.2.0: the Console MCP server no longer exists (see docs/CONSOLE_REMOVED.md)'
  task :console do
    require 'woods/console'

    warn Woods::Console::REMOVED_MESSAGE
    exit 1
  end

  desc 'Deprecated: use woods:markdown. Sync extraction data to Notion databases (Data Models + Columns)'
  task notion_sync: :environment do
    require 'woods/deprecation'
    require 'woods/notion/exporter'

    Woods::Deprecation.warn_once(
      :notion_sync,
      'woods:notion_sync (and woods:send) is deprecated and will be removed in Woods 3.0. ' \
      'Use the Markdown export instead: woods:markdown (see docs/MARKDOWN_EXPORT.md).'
    )

    config = Woods.configuration
    # A non-blank env var takes precedence over the configured value; a blank
    # NOTION_API_TOKEN is treated as absent. Shared resolution keeps the rake
    # task, the exporter, and the MCP tool consistent.
    config.notion_api_token = Woods.resolve_notion_token(config)

    unless config.notion_api_token
      puts 'ERROR: Notion API token not configured.'
      puts 'Set NOTION_API_TOKEN env var or configure notion_api_token in Woods.configure.'
      exit 1
    end

    output_dir = ENV.fetch('WOODS_OUTPUT', config.output_dir)

    db_ids = config.notion_database_ids || {}
    if db_ids.empty?
      puts 'ERROR: No Notion database IDs configured.'
      puts 'Set notion_database_ids in Woods.configure:'
      puts '  config.notion_database_ids = { data_models: "db-uuid", columns: "db-uuid" }'
      exit 1
    end

    puts 'Syncing extraction data to Notion...'
    puts "  Output dir: #{output_dir}"
    puts "  Databases:  #{db_ids.keys.join(', ')}"
    puts

    exporter = Woods::Notion::Exporter.new(index_dir: output_dir)
    stats = exporter.sync_all

    puts 'Sync complete!'
    puts "  Data Models: #{stats[:data_models]} synced"
    puts "  Columns:     #{stats[:columns]} synced"

    if stats[:errors].any?
      puts "  Errors:      #{stats[:errors].size}"
      stats[:errors].first(5).each { |e| puts "    - #{e}" }
      puts "    ... and #{stats[:errors].size - 5} more" if stats[:errors].size > 5
      Woods::RakeHelpers.woods_exit_on_reported_errors(stats[:errors])
    end
  end

  desc 'Deprecated: use woods:markdown (alias for notion_sync)'
  task send: :notion_sync

  desc 'Deprecated: use woods:markdown. Sync extraction data to Unblocked collection (Documents API)'
  task unblocked_sync: :environment do
    require 'woods/deprecation'
    require 'woods/unblocked/exporter'

    Woods::Deprecation.warn_once(
      :unblocked_sync,
      'woods:unblocked_sync (and woods:relay) is deprecated and will be removed in Woods 3.0. ' \
      'Use the Markdown export instead: woods:markdown (see docs/MARKDOWN_EXPORT.md).'
    )

    config = Woods.configuration
    config.unblocked_api_token = ENV.fetch('UNBLOCKED_API_TOKEN', nil) || config.unblocked_api_token
    config.unblocked_collection_id = ENV.fetch('UNBLOCKED_COLLECTION_ID', nil) || config.unblocked_collection_id
    config.unblocked_repo_url = ENV.fetch('UNBLOCKED_REPO_URL', nil) || config.unblocked_repo_url

    unless config.unblocked_api_token
      puts 'ERROR: Unblocked API token not configured.'
      puts 'Set UNBLOCKED_API_TOKEN env var or configure unblocked_api_token in Woods.configure.'
      exit 1
    end

    unless config.unblocked_collection_id
      puts 'ERROR: Unblocked collection ID not configured.'
      puts 'Set UNBLOCKED_COLLECTION_ID env var or configure unblocked_collection_id in Woods.configure.'
      exit 1
    end

    unless config.unblocked_repo_url
      puts 'ERROR: Repository URL not configured.'
      puts 'Set UNBLOCKED_REPO_URL env var or configure unblocked_repo_url in Woods.configure.'
      puts 'Example: https://github.com/your-org/your-repo'
      exit 1
    end

    output_dir = ENV.fetch('WOODS_OUTPUT', config.output_dir)
    # Truthy set, so FLAG=false / FLAG=0 disables rather than silently enabling.
    env_flag = ->(name) { %w[1 true yes].include?(ENV.fetch(name, '').strip.downcase) }
    force_full = env_flag.call('UNBLOCKED_FORCE_FULL_SYNC')
    force_purge = env_flag.call('UNBLOCKED_FORCE_PURGE')
    dry_run = env_flag.call('UNBLOCKED_DRY_RUN')
    migrate_from_ref = ENV.fetch('UNBLOCKED_MIGRATE_FROM_REF', nil)

    puts 'Syncing extraction data to Unblocked...'
    puts "  Output dir:     #{output_dir}"
    puts "  Collection:     #{config.unblocked_collection_id}"
    puts "  Repo URL:       #{config.unblocked_repo_url}"
    puts '  Mode:           full re-sync (UNBLOCKED_FORCE_FULL_SYNC set)' if force_full
    puts

    exporter = Woods::Unblocked::Exporter.new(
      index_dir: output_dir,
      force_full: force_full,
      force_purge: force_purge,
      dry_run: dry_run,
      migrate_from_ref: migrate_from_ref
    )
    stats = exporter.sync_all

    puts
    if stats[:dry_run]
      puts 'Sync preview (no remote requests or local writes):'
      puts JSON.pretty_generate(stats)
      next
    end
    incomplete = stats[:complete] == false
    puts(incomplete ? 'Sync incomplete; re-run after resolving the reported condition.' : 'Sync complete!')
    puts "  Documents synced:   #{stats[:synced]}"
    puts "  Documents skipped:  #{stats[:skipped]}"
    puts "  Documents deleted:  #{stats[:deleted]}"

    if stats[:errors].any?
      puts "  Errors:             #{stats[:errors].size}"
      stats[:errors].first(5).each { |e| puts "    - #{e}" }
      puts "    ... and #{stats[:errors].size - 5} more" if stats[:errors].size > 5

      # Fail the task so CI notices — a printed-but-green run is invisible in
      # post-merge pipelines (a dead token would otherwise stay green forever).
      # Exception: budget exhaustion *with* partial progress is the expected
      # cold-start shape; it converges on the next run.
      # Matched on the message because errors reach here as strings, not
      # exceptions. `budget exhausted` is the stable part of
      # BudgetExhaustedError's message — spec/unblocked/rate_limiter_spec.rb
      # pins it so this branch cannot be silently broken by a rewording.
      budget_only = stats[:errors].all? { |e| e.include?('budget exhausted') }
      unless budget_only && stats[:synced].positive?
        puts
        puts 'Sync completed with errors — failing so CI surfaces it.'
        exit 1
      end
    end
    exit 1 if stats[:complete] == false && stats[:errors].empty?
  end

  desc 'Deprecated: use woods:markdown (alias for unblocked_sync)'
  task relay: :unblocked_sync

  desc 'Export extraction data as a folder of Markdown notes (WOODS_MARKDOWN_OBSIDIAN=1 for Obsidian flavor)'
  task markdown: :environment do
    Woods::RakeHelpers.woods_markdown_export(obsidian: false, default_dir: 'markdown')
  end

  desc 'Deprecated: use woods:markdown. Exports an Obsidian vault'
  task obsidian: :environment do
    require 'woods/deprecation'
    Woods::Deprecation.warn_once(
      :markdown_export_aliases,
      'woods:obsidian and woods:vault are deprecated and will be removed in Woods 3.0. ' \
      'Use woods:markdown (set WOODS_MARKDOWN_OBSIDIAN=1 for the Obsidian flavor).'
    )
    Woods::RakeHelpers.woods_markdown_export(obsidian: true, default_dir: 'obsidian_vault')
  end

  desc 'Deprecated: use woods:markdown (alias for obsidian)'
  task vault: :obsidian

  desc 'Generate a random bearer token for woods-mcp-http (WOODS_MCP_HTTP_TOKEN)'
  task :generate_token do
    require 'securerandom'
    token = SecureRandom.hex(32)
    puts token
    warn 'Set WOODS_MCP_HTTP_TOKEN to this value in the environment where woods-mcp-http runs,'
    warn 'and send it as `Authorization: Bearer <token>` from clients.'
  end
end

# Every task here that reads the index ends on one line, naming the error
# class and the Woods source line, when a file of the wrong inner shape
# trips Woods' own code (RakeHelpers#woods_abort_on_refused_index_file).
index_tasks = %w[extract incremental refresh seed diagram impact watch_status validate pin unpin
                 stats retrieve embed embed_incremental flow notion_sync unblocked_sync markdown
                 obsidian self_impact source_status hook_refresh]
Woods::RakeHelpers.woods_guard_index_tasks(*index_tasks.map { |name| "woods:#{name}" })

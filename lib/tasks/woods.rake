# frozen_string_literal: true

# lib/tasks/woods.rake
#
# Rake tasks for codebase indexing.
# These can be run manually or integrated into CI pipelines.
#
# Usage:
#   bundle exec rake woods:extract          # Full extraction
#   bundle exec rake woods:incremental      # Changed files only
#   bundle exec rake woods:extract_framework # Rails/gem sources only
#   bundle exec rake woods:validate          # Validate index integrity
#   bundle exec rake woods:stats             # Show index statistics
#   bundle exec rake woods:clean             # Remove index
#   bundle exec rake woods:self_analyze      # Analyze gem's own source
#   bundle exec rake woods:flow[EntryPoint]  # Generate execution flow

namespace :woods do
  desc 'Full extraction of codebase for indexing'
  task extract: :environment do
    require 'woods/extractor'

    output_dir = ENV.fetch('WOODS_OUTPUT', Rails.root.join('tmp/woods'))

    puts 'Starting full codebase extraction...'
    puts "Output directory: #{output_dir}"
    puts

    require 'woods/tasks'
    extractor = Woods::Extractor.new(output_dir: output_dir)
    results = Woods::Tasks.abort_on_refused_index_file('woods:extract') { extractor.extract_all }

    puts
    puts 'Extraction complete!'
    puts '=' * 50
    results.each do |type, units|
      puts "  #{type.to_s.ljust(15)}: #{units.size} units"
    end
    puts '=' * 50
    puts "  Total: #{results.values.sum(&:size)} units"
    puts
    puts "Output written to: #{output_dir}"
  end

  desc 'Scan the forest — full extraction (alias for extract)'
  task scan: :extract

  desc 'Incremental extraction based on git changes'
  task incremental: :environment do
    require 'woods/extractor'

    output_dir = ENV.fetch('WOODS_OUTPUT', Rails.root.join('tmp/woods'))

    # Determine changed files from CI environment or git
    require 'open3'
    require 'woods/git_command'

    changed_files = if ENV['CHANGED_FILES']
                      # Explicit list from CI
                      ENV['CHANGED_FILES'].split(',').map(&:strip)
                    elsif ENV['CI_COMMIT_BEFORE_SHA']
                      # GitLab CI
                      before_sha = ENV['CI_COMMIT_BEFORE_SHA'].to_s
                      commit_sha = ENV.fetch('CI_COMMIT_SHA', 'HEAD').to_s
                      unless Woods::GitCommand.safe_ref?(before_sha) && Woods::GitCommand.safe_ref?(commit_sha)
                        raise Woods::ConfigurationError, 'Invalid git ref in CI_COMMIT_BEFORE_SHA/CI_COMMIT_SHA'
                      end

                      output, = Open3.capture2(
                        Woods::GitCommand::CHILD_ENV,
                        *Woods::GitCommand.argv(Rails.root, 'diff', '--no-ext-diff', '--name-only',
                                                "#{before_sha}..#{commit_sha}")
                      )
                      output.lines.map(&:strip)
                    elsif ENV['GITHUB_BASE_REF']
                      # GitHub Actions PR
                      base_ref = ENV['GITHUB_BASE_REF'].to_s
                      unless Woods::GitCommand.safe_ref?(base_ref)
                        raise Woods::ConfigurationError, 'Invalid git ref in GITHUB_BASE_REF'
                      end

                      output, = Open3.capture2(
                        Woods::GitCommand::CHILD_ENV,
                        *Woods::GitCommand.argv(Rails.root, 'diff', '--no-ext-diff', '--name-only',
                                                "origin/#{base_ref}...HEAD")
                      )
                      output.lines.map(&:strip)
                    else
                      # Default: changes since last commit
                      output, = Open3.capture2(
                        Woods::GitCommand::CHILD_ENV,
                        *Woods::GitCommand.argv(Rails.root, 'diff', '--no-ext-diff', '--name-only', 'HEAD~1')
                      )
                      output.lines.map(&:strip)
                    end

    # Filter to relevant files
    relevant_patterns = [
      %r{^app/models/},
      %r{^app/controllers/},
      %r{^app/services/},
      %r{^app/components/},
      %r{^app/views/components/},
      %r{^app/views/.*\.rb$},  # Phlex views
      %r{^app/interactors/},
      %r{^app/operations/},
      %r{^app/commands/},
      %r{^app/use_cases/},
      %r{^app/jobs/},
      %r{^app/workers/},       # Sidekiq workers
      %r{^app/mailers/},
      %r{^app/graphql/}, # GraphQL types/mutations/resolvers
      %r{^app/serializers/},
      %r{^app/decorators/},
      %r{^app/blueprinters/},
      %r{^db/migrate/},
      %r{^db/schema\.rb$}, # Schema changes affect model metadata
      %r{^config/routes\.rb$},
      /^Gemfile\.lock$/ # Dependency changes trigger framework re-index
    ]

    changed_files = changed_files.select do |f|
      relevant_patterns.any? { |p| f.match?(p) }
    end

    if changed_files.empty?
      puts 'No relevant files changed. Skipping extraction.'
      exit 0
    end

    puts "Incremental extraction for #{changed_files.size} changed files..."
    changed_files.each { |f| puts "  - #{f}" }
    puts

    require 'woods/tasks'
    extractor = Woods::Extractor.new(output_dir: output_dir)
    affected = Woods::Tasks.abort_on_refused_index_file('woods:incremental') do
      extractor.extract_changed(changed_files)
    end

    puts
    puts "Re-extracted #{affected.size} affected units."
  end

  desc 'Tend the garden — incremental extraction (alias for incremental)'
  task tend: :incremental

  desc 'Extract only Rails/gem framework sources (run when dependencies change)'
  task extract_framework: :environment do
    require 'woods/extractors/rails_source_extractor'

    output_dir = ENV.fetch('WOODS_OUTPUT', Rails.root.join('tmp/woods'))

    puts 'Extracting Rails and gem framework sources...'
    puts "Rails version: #{Rails.version}"
    puts

    extractor = Woods::Extractors::RailsSourceExtractor.new
    units = extractor.extract_all

    # Write output, never through a link below the index (Woods::IndexWrite)
    require 'woods/tasks'
    require 'woods/index_write'
    Woods::Tasks.abort_on_refused_index_file('woods:extract_framework') do
      units.each do |unit|
        file_name = "#{unit.identifier.gsub('/', '__').gsub('::', '__')}.json"
        Woods::IndexWrite.write(output_dir, File.join('rails_source', file_name), JSON.pretty_generate(unit.to_h))
      end
    end

    puts "Extracted #{units.size} framework source units."
    puts "Output: #{File.join(output_dir.to_s, 'rails_source')}"
  end

  desc 'Validate extracted index integrity'
  task validate: :environment do
    output_dir = Pathname.new(ENV.fetch('WOODS_OUTPUT', Rails.root.join('tmp/woods')))

    unless output_dir.exist?
      puts "ERROR: Index directory does not exist: #{output_dir}"
      exit 1
    end

    require 'woods/tasks'
    present = lambda do |relative|
      Woods::Tasks.abort_on_refused_index_file('woods:validate') { Woods::IndexFile.present?(output_dir, relative) }
    end
    unless present.call('manifest.json')
      puts 'ERROR: Manifest not found. Run extraction first.'
      exit 1
    end

    Woods::Tasks.reading_index('woods:validate') do
      manifest = Woods::Tasks.read_index_json(output_dir, 'manifest.json', task: 'woods:validate', expect: Hash)

      puts 'Validating index...'
      puts "  Extracted at: #{manifest['extracted_at']}"
      puts "  Git SHA: #{manifest['git_sha']}"
      puts

      errors = []
      warnings = []

      # Check each type directory
      manifest['counts'].each do |type, expected_count|
        type_dir = output_dir.join(type)
        unless type_dir.exist?
          errors << "Missing directory: #{type}"
          next
        end

        actual_count = Dir[type_dir.join('*.json')].reject { |f| f.end_with?('_index.json') }.size

        warnings << "#{type}: expected #{expected_count}, found #{actual_count}" if actual_count != expected_count

        # Validate each unit file is valid JSON
        Dir[type_dir.join('*.json')].each do |file|
          next if file.end_with?('_index.json')

          relative = File.join(type, File.basename(file))
          begin
            data = Woods::IndexFile.parse_json(Woods::IndexFile.read(output_dir, relative), relative, expect: Hash)
            errors << "#{relative}: missing identifier" unless data['identifier']
            errors << "#{relative}: missing source_code" unless data['source_code']
          rescue JSON::ParserError => e
            errors << "#{relative}: invalid JSON (#{e.class})"
          rescue Woods::IndexFile::Refused => e
            errors << e.message
          end
        end
      end

      # Check dependency graph
      if present.call('dependency_graph.json')
        begin
          Woods::IndexFile.parse_json(Woods::IndexFile.read(output_dir, 'dependency_graph.json'), 'dependency_graph.json',
                                      expect: Hash)
        rescue JSON::ParserError
          errors << 'dependency_graph.json: invalid JSON'
        rescue Woods::IndexFile::Refused => e
          errors << e.message
        end
      else
        errors << 'Missing dependency_graph.json'
      end

      # Report
      if errors.any?
        puts 'ERRORS:'
        errors.each { |e| puts "  ✗ #{e}" }
      end

      if warnings.any?
        puts 'WARNINGS:'
        warnings.each { |w| puts "  ⚠ #{w}" }
      end

      if errors.empty? && warnings.empty?
        puts '✓ Index is valid.'
      elsif errors.empty?
        puts "\n✓ Index is valid with #{warnings.size} warning(s)."
      else
        puts "\n✗ Index has #{errors.size} error(s)."
        exit 1
      end
    end
  end

  desc 'Vet the data — validate index integrity (alias for validate)'
  task vet: :validate

  desc 'Show index statistics'
  task stats: :environment do
    output_dir = Pathname.new(ENV.fetch('WOODS_OUTPUT', Rails.root.join('tmp/woods')))

    unless output_dir.exist?
      puts 'Index directory does not exist. Run extraction first.'
      exit 1
    end

    require 'woods/tasks'
    read_json = lambda do |relative, expect|
      Woods::Tasks.read_index_json(output_dir, relative, task: 'woods:stats', expect: expect)
    end
    present = lambda do |relative|
      Woods::Tasks.abort_on_refused_index_file('woods:stats') { Woods::IndexFile.present?(output_dir, relative) }
    end
    Woods::Tasks.reading_index('woods:stats') do
      manifest = present.call('manifest.json') ? read_json.call('manifest.json', Hash) : {}

      puts 'Woods Index Statistics'
      puts '=' * 50
      puts "  Extracted at:  #{manifest['extracted_at'] || 'unknown'}"
      puts "  Rails version: #{manifest['rails_version'] || 'unknown'}"
      puts "  Ruby version:  #{manifest['ruby_version'] || 'unknown'}"
      puts "  Git SHA:       #{manifest['git_sha'] || 'unknown'}"
      puts "  Git branch:    #{manifest['git_branch'] || 'unknown'}"
      puts

      puts 'Units by Type'
      puts '-' * 50

      total_size = 0
      total_units = 0
      total_chunks = 0

      (manifest['counts'] || {}).each do |type, count|
        type_dir = output_dir.join(type)
        next unless type_dir.exist?

        # lstat: a link is sized as itself, never as the file it points at
        type_size = Dir[type_dir.join('*.json')].sum { |f| File.lstat(f).size }
        total_size += type_size
        total_units += count

        # Count chunks from index
        type_chunks = 0
        if present.call(File.join(type, '_index.json'))
          index = read_json.call(File.join(type, '_index.json'), Array)
          type_chunks = index.sum { |u| u['chunk_count'] || 0 }
          total_chunks += type_chunks
        end

        puts "  #{type.ljust(15)}: #{count.to_s.rjust(4)} units, #{type_chunks.to_s.rjust(4)} chunks, #{(type_size / 1024.0).round(1).to_s.rjust(8)} KB"
      end

      puts '-' * 50
      puts "  #{'Total'.ljust(15)}: #{total_units.to_s.rjust(4)} units, #{total_chunks.to_s.rjust(4)} chunks, #{(total_size / 1024.0).round(1).to_s.rjust(8)} KB"
      puts

      # Dependency graph stats
      if present.call('dependency_graph.json')
        graph = read_json.call('dependency_graph.json', Hash)
        stats = graph['stats'] || {}
        puts 'Dependency Graph'
        puts '-' * 50
        puts "  Nodes: #{stats['node_count'] || 'unknown'}"
        puts "  Edges: #{stats['edge_count'] || 'unknown'}"
      end
    end
  end

  desc 'Take a look — show index statistics (alias for stats)'
  task look: :stats

  desc 'Clean extracted index'
  task clean: :environment do
    output_dir = Pathname.new(ENV.fetch('WOODS_OUTPUT', Rails.root.join('tmp/woods')))

    if output_dir.exist?
      puts "Removing #{output_dir}..."
      FileUtils.rm_rf(output_dir)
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

    require 'woods'
    require 'woods/retriever'
    require 'woods/embedding/provider'
    require 'woods/storage/vector_store'
    require 'woods/storage/metadata_store'
    require 'woods/storage/graph_store'
    require 'woods/formatting/human_adapter'

    config = Woods.configuration

    provider = Woods::Embedding::Provider::Ollama.new
    vector_store = Woods::Storage::VectorStore::InMemory.new
    metadata_store = Woods::Storage::MetadataStore::SQLite.new
    graph_store = Woods::Storage::GraphStore::Memory.new

    retriever = Woods::Retriever.new(
      vector_store: vector_store,
      metadata_store: metadata_store,
      graph_store: graph_store,
      embedding_provider: provider
    )

    result = retriever.retrieve(query, budget: config.max_context_tokens)

    formatter = Woods::Formatting::HumanAdapter.new
    puts formatter.format(result)
  end

  desc 'Embed all extracted units'
  task embed: :environment do
    require 'woods'
    require 'woods/tasks'

    indexer = Woods::Tasks.build_embed_indexer
    puts 'Embedding all extracted units...'
    stats = Woods::Tasks.reading_index('woods:embed') { indexer.index_all }
    Woods::Tasks.print_embed_stats(stats, mode: :full)
  end

  desc 'Nest the data — embed all units (alias for embed)'
  task nest: :embed

  desc 'Embed changed units only (incremental)'
  task embed_incremental: :environment do
    require 'woods'
    require 'woods/tasks'

    indexer = Woods::Tasks.build_embed_indexer
    puts 'Embedding changed units (incremental)...'
    stats = Woods::Tasks.reading_index('woods:embed_incremental') { indexer.index_incremental }
    Woods::Tasks.print_embed_stats(stats, mode: :incremental)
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

    gem_root = File.expand_path('../..', __dir__)
    json_dir = File.join(gem_root, 'tmp', 'woods_self')
    docs_dir = File.join(gem_root, 'docs', 'self-analysis')
    manifest_path = File.join(json_dir, 'manifest.json')

    # 1. Check staleness via source_checksum
    lib_files = Dir.glob(File.join(gem_root, 'lib', '**', '*.rb'))
    source_content = lib_files.map { |f| File.read(f) }.join
    source_checksum = Digest::SHA256.hexdigest(source_content)

    if File.exist?(manifest_path)
      existing = JSON.parse(File.read(manifest_path))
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

    File.write(
      File.join(docs_dir, 'architecture.md'),
      renderer.render_architecture(units, graph_data, analysis)
    )

    File.write(
      File.join(docs_dir, 'call-graph.md'),
      "# Call Graph\n\n```mermaid\n#{renderer.render_call_graph(units)}\n```\n"
    )

    File.write(
      File.join(docs_dir, 'dependency-map.md'),
      "# Dependency Map\n\n```mermaid\n#{renderer.render_dependency_map(graph_data)}\n```\n"
    )

    File.write(
      File.join(docs_dir, 'dataflow.md'),
      "# Data Flow\n\n```mermaid\n#{renderer.render_dataflow(units)}\n```\n"
    )

    puts "  JSON output: #{json_dir}"
    puts "  Mermaid docs: #{docs_dir}"
    puts 'Self-analysis complete.'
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

    require 'woods/tasks'
    output_dir = ENV.fetch('WOODS_OUTPUT', Rails.root.join('tmp/woods'))
    graph_path = File.join(output_dir, 'dependency_graph.json')

    graph_present = Woods::Tasks.abort_on_refused_index_file('woods:flow') do
      Woods::IndexFile.present?(output_dir, 'dependency_graph.json')
    end
    unless graph_present
      puts "ERROR: Dependency graph not found at #{graph_path}"
      puts 'Run woods:extract first.'
      exit 1
    end

    graph_data = Woods::Tasks.read_index_json(output_dir, 'dependency_graph.json', task: 'woods:flow', expect: Hash)
    Woods::Tasks.reading_index('woods:flow') do
      graph = Woods::DependencyGraph.from_h(graph_data)

      max_depth = ENV.fetch('MAX_DEPTH', 5).to_i
      assembler = Woods::FlowAssembler.new(graph: graph, extracted_dir: output_dir)
      flow = assembler.assemble(entry_point, max_depth: max_depth)

      format = ENV.fetch('FORMAT', 'markdown').downcase

      case format
      when 'json'
        puts JSON.pretty_generate(flow.to_h)
      else
        puts flow.to_markdown
      end
    end
  end

  desc 'Start the embedded console MCP server (stdio transport)'
  task :console do
    # Capture stdout before Rails boot to keep MCP protocol clean.
    # Rails boot emits OpenTelemetry, gem warnings, etc. to stdout —
    # MCP client cannot parse these as JSON-RPC.
    # Global variable passes the fd to exe/woods-console via load.
    $woods_protocol_out = $stdout.dup # rubocop:disable Style/GlobalVars
    $stdout.reopen($stderr)

    Rake::Task[:environment].invoke

    load File.expand_path('../../exe/woods-console', __dir__)
  end

  desc 'Sync extraction data to Notion databases (Data Models + Columns)'
  task notion_sync: :environment do
    require 'woods/notion/exporter'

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

    require 'woods/tasks'
    exporter = Woods::Notion::Exporter.new(index_dir: output_dir)
    stats = Woods::Tasks.reading_index('woods:notion_sync') { exporter.sync_all }

    puts 'Sync complete!'
    puts "  Data Models: #{stats[:data_models]} synced"
    puts "  Columns:     #{stats[:columns]} synced"

    if stats[:errors].any?
      puts "  Errors:      #{stats[:errors].size}"
      stats[:errors].first(5).each { |e| puts "    - #{e}" }
      puts "    ... and #{stats[:errors].size - 5} more" if stats[:errors].size > 5
    end
  end

  desc 'Send findings from the field — sync to Notion (alias for notion_sync)'
  task send: :notion_sync

  desc 'Sync extraction data to Unblocked collection (Documents API)'
  task unblocked_sync: :environment do
    require 'woods/unblocked/exporter'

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

    puts 'Syncing extraction data to Unblocked...'
    puts "  Output dir:     #{output_dir}"
    puts "  Collection:     #{config.unblocked_collection_id}"
    puts "  Repo URL:       #{config.unblocked_repo_url}"
    puts '  Mode:           full re-sync (UNBLOCKED_FORCE_FULL_SYNC set)' if force_full
    puts

    exporter = Woods::Unblocked::Exporter.new(
      index_dir: output_dir,
      force_full: force_full,
      force_purge: force_purge
    )
    require 'woods/tasks'
    stats = Woods::Tasks.reading_index('woods:unblocked_sync') { exporter.sync_all }

    puts
    puts 'Sync complete!'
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
      budget_only = stats[:errors].all? { |e| e.include?('daily budget exhausted') }
      unless budget_only && stats[:synced].positive?
        puts
        puts 'Sync completed with errors — failing so CI surfaces it.'
        exit 1
      end
    end
  end

  desc 'Relay findings to Unblocked (alias for unblocked_sync)'
  task relay: :unblocked_sync

  desc 'Export extraction data to a self-contained Obsidian vault'
  task obsidian: :environment do
    require 'woods/obsidian/vault_exporter'

    config = Woods.configuration
    output_dir = ENV.fetch('WOODS_OUTPUT', config.output_dir)
    vault_path = ENV.fetch('WOODS_OBSIDIAN_VAULT', File.join(output_dir.to_s, 'obsidian_vault'))
    # Truthy set, so FLAG=false / FLAG=0 disables rather than silently enabling.
    env_flag = ->(name) { %w[1 true yes].include?(ENV.fetch(name, '').strip.downcase) }

    puts 'Exporting extraction data to an Obsidian vault...'
    puts "  Output dir: #{output_dir}"
    puts "  Vault:      #{vault_path}"
    puts

    begin
      exporter = Woods::Obsidian::VaultExporter.new(
        index_dir: output_dir,
        vault_path: vault_path,
        include_source: env_flag.call('WOODS_OBSIDIAN_INCLUDE_SOURCE'),
        include_framework: env_flag.call('WOODS_OBSIDIAN_INCLUDE_FRAMEWORK'),
        force_purge: env_flag.call('WOODS_OBSIDIAN_FORCE_PURGE')
      )
      require 'woods/tasks'
      stats = Woods::Tasks.reading_index('woods:obsidian') { exporter.export_all }
    rescue Woods::Obsidian::ExportError => e
      puts "ERROR: #{e.message}"
      exit 1
    end

    puts 'Export complete!'
    puts "  Notes:    #{stats[:exported]}"
    puts "  Indexes:  #{stats[:indexes]}"
    puts "  Swept:    #{stats[:swept]}"
    puts "  Skipped:  #{stats[:skipped]}"
    puts
    puts "Open it in Obsidian: 'Open folder as vault' -> #{vault_path}"

    if stats[:errors].any?
      puts "  Errors:   #{stats[:errors].size}"
      stats[:errors].first(5).each { |e| puts "    - #{e}" }
      puts "    ... and #{stats[:errors].size - 5} more" if stats[:errors].size > 5
      exit 1
    end
  end

  desc 'Render the codebase as an Obsidian vault (alias for obsidian)'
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

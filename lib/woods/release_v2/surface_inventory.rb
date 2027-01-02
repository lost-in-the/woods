# frozen_string_literal: true

require 'json'
require 'pathname'
require 'rake'
require 'woods'
require 'woods/extractor'
require 'woods/tasks'

module Woods
  module ReleaseV2
    # Builds the release audit's public-surface contract from the authoritative
    # constants and registration source. The committed JSON is intentionally a
    # snapshot: `verify!` makes code and the release ledger move together.
    module SurfaceInventory # rubocop:disable Metrics/ModuleLength
      class DriftError < StandardError; end

      ROOT = Pathname.new(File.expand_path('../../..', __dir__)).freeze
      INVENTORY_PATH = ROOT.join('.Codex/release-v2/surface-inventory.json').freeze
      INDEX_SERVER_PATH = ROOT.join('lib/woods/mcp/server.rb').freeze
      BUILDER_PATH = ROOT.join('lib/woods/builder.rb').freeze
      DOCUMENTATION_INDEX_PATH = ROOT.join('docs/README.md').freeze
      DOCUMENTATION_SURFACE_CLAIM_PATTERNS = [
        { surface: 'extractor_registrations', pattern: /(?<count>\d+) extractor(?:s| classes)\b/i },
        { surface: 'unit_types', pattern: /(?<count>\d+) (?:distinct )?(?:unit )?types\b/i },
        { surface: 'index_mcp_tools', pattern: /\b(?:MCP )?Index Server\b[^\n]{0,40}?\b(?<count>\d+) tools\b/i },
        { surface: 'index_mcp_tools', pattern: /\b(?<count>\d+) tools, 2 resources, 2 templates\b/i },
        { surface: 'index_mcp_tools', pattern: /\b(?<count>\d+)-tool index server\b/i },
        { surface: 'index_mcp_tools', pattern: /\b(?<count>\d+) tools for code lookup, dependency traversal\b/i },
        {
          surface: 'index_mcp_tools',
          pattern: /\bprovides (?<count>\d+) tools for querying extracted codebase structure\b/i
        },
        { surface: 'index_mcp_tools', pattern: /\bTools\s*\(\s*(?<count>\d+)\s*[—-]/i },
        { surface: 'index_mcp_resources', pattern: /(?<count>\d+) resources\b/i },
        { surface: 'index_mcp_resource_templates', pattern: /(?<count>\d+) templates\b/i }
      ].freeze

      class << self # rubocop:disable Metrics/ClassLength
        # Inventoried files carry multibyte comment characters; a bare
        # Pathname#read tags them with the process default external encoding,
        # which is US-ASCII under LANG=C and breaks every regex scan below.
        def read_utf8(path)
          path.read(encoding: Encoding::UTF_8)
        end

        def inventory
          sections = inventory_sections
          {
            'schema_version' => 1,
            'generation' => {
              'command' => 'bundle exec rake release_v2:write_surface_inventory',
              'verification_command' => 'bundle exec rake release_v2:verify_surface_inventory',
              'serial_ledger_updates_required' => true
            }
          }.merge(sections).merge(
            'counts' => counts_from(sections),
            'documentation_claims' => documentation_claims
          )
        end

        def inventory_sections
          {
            'configuration_attributes' => configuration_attributes,
            'presets' => presets,
            'extractor_registrations' => Woods::Extractor::EXTRACTORS.keys.map(&:to_s).sort,
            'rake_tasks' => rake_tasks,
            'executables' => executables,
            'index_mcp' => index_mcp,
            'tasks_methods' => Woods::Tasks.singleton_methods(false).map(&:to_s).sort,
            'adapters' => adapters,
            'public_woods_methods' => public_woods_methods
          }
        end

        def write!
          INVENTORY_PATH.dirname.mkpath
          INVENTORY_PATH.write("#{JSON.pretty_generate(inventory)}\n")
        end

        def verify!
          actual = inventory
          verify_documentation_claims!(actual)

          expected = JSON.parse(read_utf8(INVENTORY_PATH))
          return true if canonicalize(expected) == canonicalize(actual)

          raise DriftError,
                "#{INVENTORY_PATH.relative_path_from(ROOT)} is stale; run bundle exec rake " \
                'release_v2:write_surface_inventory and commit the resulting contract update.'
        end

        private

        def configuration_attributes
          Woods::Configuration.public_instance_methods(false)
                              .grep(/\A[a-z_]+=?\z/)
                              .map(&:to_s)
                              .sort
        end

        def presets
          Woods::Builder::PRESETS.keys.sort.to_h do |name|
            [name.to_s, Woods::Builder::PRESETS.fetch(name).transform_values(&:to_s)]
          end
        end

        def rake_tasks
          load_release_rake_tasks
          woods_tasks = Rake::Task.tasks.select { |task| task.name.start_with?('woods:') }
          task_definitions = woods_tasks.map do |task|
            {
              'name' => task.name,
              'arguments' => task.arg_names.map(&:to_s),
              'prerequisites' => task.prerequisites.sort
            }
          end
          task_definitions.sort_by { |task| task.fetch('name') }
        end

        def load_release_rake_tasks
          return if defined?(@release_rake_application) && @release_rake_application.equal?(Rake.application)

          load ROOT.join('lib/tasks/woods.rake') unless Rake::Task.task_defined?('woods:extract')
          load ROOT.join('lib/tasks/woods_evaluation.rake') unless Rake::Task.task_defined?('woods:evaluate')
          load ROOT.join('lib/tasks/woods_checks.rake') unless Rake::Task.task_defined?('woods:check:moved_messages')
          @release_rake_application = Rake.application
        end

        def executables
          ROOT.join('exe').children.select(&:file?).map { |path| path.basename.to_s }.sort
        end

        def index_mcp
          source = read_utf8(INDEX_SERVER_PATH)
          methods = {}
          {
            'tools' => index_tool_registrations(source, methods),
            'resources' => resources(source),
            'resource_templates' => resource_templates(source)
          }
        end

        def index_tool_registrations(source, methods = {})
          build_source = method_source(source, 'build', methods)
          normalized_build = normalize_logic(build_source)
          helper_registrations = build_source.each_line.filter_map do |line|
            match = line.match(/^\s*(define_[a-z_]+)\(.*?\)(?:\s+if\s+(.+))?$/)
            next unless match

            helper, condition = match.captures
            tool_registrations_for_helper(source, helper, methods).map do |registration|
              guards = registration.fetch('internal_guards')
              contract = registration_condition(source, normalized_build, helper, condition, guards, methods)
              registration.merge('registration_condition' => contract)
            end
          end
          traversal_registrations(source, build_source, normalized_build, methods)
            .concat(helper_registrations.flatten)
            .sort_by { |tool| tool.fetch('name') }
        end

        def traversal_registrations(source, build_source, normalized_build, methods)
          build_source.each_line.each_cons(5).filter_map do |lines|
            next unless lines.first.include?('define_traversal_tool(server')

            name = lines.join[/name:\s*'([^']+)'/, 1]
            next unless name

            {
              'name' => name,
              'internal_guards' => [],
              'registration_condition' => registration_condition(
                source, normalized_build, 'define_traversal_tool', nil, [], methods
              )
            }
          end
        end

        def tool_registrations_for_helper(source, helper, methods = {})
          helper_source = method_source(source, helper, methods)
          names = helper_source.scan(/server\.define_tool\(\s*name:\s*'([^']+)'/m).flatten
          return names.map { |name| { 'name' => name, 'internal_guards' => [] } } unless names.empty?

          registrations = helper_source.each_line.filter_map do |line|
            match = line.match(/^\s*(define_[a-z_]+_tool)\(.*?\)(?:\s+if\s+(.+))?$/)
            next unless match

            nested_helper, guard = match.captures
            tool_registrations_for_helper(source, nested_helper, methods).map do |registration|
              registration.merge('internal_guards' => registration.fetch('internal_guards') + Array(guard))
            end
          end.flatten
          registrations.uniq { |registration| registration.fetch('name') }
        end

        def registration_condition(source, normalized_build, helper, call_site_guard, internal_guards, methods = {}) # rubocop:disable Metrics/ParameterLists -- internal helper passing invocation-scoped method cache
          {
            'call_site_guard' => call_site_guard || 'always registered',
            'predicate_logic' => predicate_logic(source, call_site_guard, methods),
            'predicate_definitions' => predicate_definitions(source, call_site_guard, methods),
            'internal_guards' => internal_guards,
            'registration_logic' => registration_logic(source, normalized_build, helper, methods)
          }
        end

        def predicate_logic(source, guard, methods = {})
          return nil unless guard&.match?(/\A[a-z_]+\?\z/)

          normalize_logic(method_source(source, guard, methods))
        end

        def predicate_definitions(source, guard, methods = {})
          predicate_names = guard.to_s.scan(/\b([a-z_][a-z_0-9]*[!?])(?=\s*(?:\(|&&|\|\||\z))/).flatten.uniq
          definitions = predicate_names.to_h do |name|
            [name, normalize_logic(method_source(source, name, methods))]
          end
          definitions.reject { |_name, logic| logic.empty? }
        end

        def registration_logic(source, normalized_build, helper, methods = {})
          [normalized_build, normalize_logic(method_source(source, helper, methods))].join("\n")
        end

        def normalize_logic(source)
          source.each_line.reject { |line| line.strip.start_with?('#') }.join.gsub(/\s+/, ' ').strip
        end

        def method_source(source, name, methods = nil)
          return methods[name] if methods&.key?(name)

          extracted = source[/^\s*def #{Regexp.escape(name)}(?![A-Za-z0-9_]).*?(?=^\s*def |\z)/m].to_s
          methods[name] = extracted if methods
          extracted
        end

        def resources(source)
          resource_section = source[/def build_resources(.*?)def define_woods_status_tool/m, 1]
          inventory_resource_entries(resource_section, 'uri')
        end

        def resource_templates(source)
          template_section = source[/def build_resource_templates(.*?)def build_resources/m, 1]
          inventory_resource_entries(template_section, 'uri_template')
        end

        def inventory_resource_entries(section, uri_key)
          section.scan(/#{uri_key}:\s*'([^']+)'.*?name:\s*'([^']+)'/m)
                 .map { |uri, name| { 'name' => name, uri_key => uri } }
                 .sort_by { |resource| resource.fetch('name') }
        end

        def adapters
          builder_source = read_utf8(BUILDER_PATH)
          {
            'embedding_providers' => adapter_keys(builder_source, 'build_embedding_provider'),
            'vector_stores' => adapter_keys(builder_source, 'build_vector_store'),
            'metadata_stores' => adapter_keys(builder_source, 'build_metadata_store'),
            'graph_stores' => adapter_keys(builder_source, 'build_graph_store'),
            'exporters' => exporter_implementations
          }
        end

        def adapter_keys(builder_source, method_name)
          method_source(builder_source, method_name).scan(/when :([a-z_]+)/).flatten.sort
        end

        def exporter_implementations
          ROOT.glob('lib/woods/**/*exporter.rb').sort.map do |path|
            {
              'name' => path.dirname.basename.to_s,
              'class' => read_utf8(path).scan(/^\s*(?:module|class)\s+([A-Z][A-Za-z0-9_:]*)/).flatten.join('::'),
              'path' => path.relative_path_from(ROOT).to_s
            }
          end
        end

        def public_woods_methods
          Woods.singleton_methods(false).map(&:to_s).sort
        end

        def counts
          counts_from(
            'configuration_attributes' => configuration_attributes,
            'presets' => presets,
            'rake_tasks' => rake_tasks,
            'executables' => executables,
            'index_mcp' => index_mcp,
            'public_woods_methods' => public_woods_methods
          )
        end

        def counts_from(sections)
          mcp = sections.fetch('index_mcp')
          {
            'configuration_attributes' => sections.fetch('configuration_attributes').count,
            'presets' => sections.fetch('presets').count,
            'extractor_registrations' => Woods::Extractor::EXTRACTORS.count,
            'unit_types' => Woods::Extractor::TYPE_TO_EXTRACTOR_KEY.count,
            'rake_tasks' => sections.fetch('rake_tasks').count,
            'executables' => sections.fetch('executables').count,
            'index_mcp_tools' => mcp.fetch('tools').count,
            'index_mcp_resources' => mcp.fetch('resources').count,
            'index_mcp_resource_templates' => mcp.fetch('resource_templates').count,
            'tasks_methods' => Woods::Tasks.singleton_methods(false).count,
            'public_woods_methods' => sections.fetch('public_woods_methods').count
          }.sort.to_h
        end

        def documentation_claims
          current_public_documentation_paths.to_h do |path|
            [path.relative_path_from(ROOT).to_s, documented_surface_claims(read_utf8(path))]
          end
        end

        def current_public_documentation_paths
          ([ROOT.join('README.md'), ROOT.join('context7.json'), DOCUMENTATION_INDEX_PATH] +
            indexed_current_guides).uniq.sort
        end

        def indexed_current_guides
          read_utf8(DOCUMENTATION_INDEX_PATH).scan(/\]\(([^)#]+\.md)\)/).flatten.filter_map do |reference|
            path = DOCUMENTATION_INDEX_PATH.dirname.join(reference).cleanpath
            path if current_guide?(path)
          end
        end

        def current_guide?(path)
          return false unless path.file? && path.dirname == DOCUMENTATION_INDEX_PATH.dirname

          heading = read_utf8(path).lines.first(4).join
          !heading.match?(/\b(?:retrospective|design doc|spike)\b/i)
        end

        def documented_surface_claims(source)
          DOCUMENTATION_SURFACE_CLAIM_PATTERNS.flat_map do |rule|
            source.scan(rule.fetch(:pattern)).map do |match|
              { 'surface' => rule.fetch(:surface), 'count' => match.first.to_i }
            end
          end
        end

        def verify_documentation_claims!(actual)
          actual.fetch('documentation_claims').each do |path, claims|
            claims.each do |claim|
              surface = claim.fetch('surface')
              documented_count = claim.fetch('count')
              code_derived_count = actual.fetch('counts').fetch(surface)
              next if documented_count == code_derived_count

              raise DriftError,
                    "#{path} claims #{documented_count} #{surface}, but code derives #{code_derived_count}."
            end
          end
        end

        def canonicalize(value)
          case value
          when Hash
            value.keys.sort_by(&:to_s).to_h { |key| [key.to_s, canonicalize(value.fetch(key))] }
          when Array
            value.map { |entry| canonicalize(entry) }
          else
            value
          end
        end
      end
    end
  end
end

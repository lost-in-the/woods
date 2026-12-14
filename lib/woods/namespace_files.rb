# frozen_string_literal: true

require 'set'
require_relative 'path_dispatcher'
require_relative 'extractors/poro_extractor'

module Woods
  # Maps active namespaces (namespaces with at least one published `Foo::*` unit
  # in the dependency graph) to `namespace_only` Ruby files (`module Foo; end`)
  # that declare them without otherwise producing a unit.
  #
  # Keeping this map out of `poro` units avoids polluting PORO counts with empty
  # Rails scaffold helper stubs (`module PostsHelper; end`) while still letting
  # consumers link an active namespace directly to its holder file.
  class NamespaceFiles
    # @param root [String, Pathname] application root
    # @param poro [Extractors::PoroExtractor] static classifier for Ruby files
    def initialize(root:, poro: Extractors::PoroExtractor.new)
      @root = root.to_s
      @poro = poro
    end

    # Build a sorted `{ namespace => relative_file_path }` map for the given graph.
    #
    # @param dependency_graph [Woods::DependencyGraph]
    # @return [Hash{String => String}]
    def build(dependency_graph)
      namespaces = active_namespaces_for(dependency_graph)
      return {} if namespaces.empty?

      covered = dependency_graph.registered_paths.compact.to_set { |path| relativize(path.to_s) }
      result = {}
      ruby_candidates(covered).each do |relative|
        declared_namespace_only_modules(File.join(@root, relative)).each do |mod_name|
          result[mod_name] ||= relative if namespaces.include?(mod_name)
        end
      end
      result.sort.to_h
    end

    private

    def active_namespaces_for(dependency_graph)
      namespaces = Set.new
      graph_nodes(dependency_graph).each do |identifier, node|
        collect_prefixes(identifier, namespaces)
        ns = node.is_a?(Hash) ? (node[:namespace] || node['namespace']) : nil
        collect_namespace(ns, namespaces) if ns.is_a?(String) && !ns.empty?
      end
      namespaces
    end

    def graph_nodes(dependency_graph)
      return dependency_graph.to_h(detached: false)[:nodes] || {} if dependency_graph.respond_to?(:to_h)

      {}
    end

    def collect_prefixes(identifier, namespaces)
      return unless identifier.is_a?(String) && identifier.include?('::')

      parts = identifier.split('::')
      (1...(parts.size)).each { |depth| namespaces.add(parts.first(depth).join('::')) }
    end

    def collect_namespace(namespace, namespaces)
      parts = namespace.split('::')
      (1..parts.size).each { |depth| namespaces.add(parts.first(depth).join('::')) }
    end

    def ruby_candidates(covered = nil)
      globs = [Extractors::PoroExtractor::MODELS_GLOB, *Woods.configuration&.unclaimed_ruby_paths]
      globs.flat_map { |glob| Dir.glob(glob, File::FNM_EXTGLOB, base: @root) }.uniq.sort.select do |relative|
        eligible_candidate?(relative, covered)
      end
    end

    def eligible_candidate?(relative, covered)
      return false unless relative.end_with?('.rb')
      return false if covered&.include?(relative)
      return false unless PathDispatcher::UNSWEPT_PREFIXES.none? { |prefix| relative.start_with?(prefix) }

      contained_source_file?(File.join(@root, relative))
    end

    def contained_source_file?(abs_path)
      return false if File.lstat(abs_path).symlink?
      return false unless File.file?(abs_path)

      root_real = @root_real ||= File.realpath(@root)
      target_real = File.realpath(abs_path)
      target_real.start_with?("#{root_real}#{File::SEPARATOR}")
    rescue SystemCallError
      false
    end

    def declared_namespace_only_modules(abs_path)
      return [] unless @poro.static_skip_reason(abs_path) == 'namespace_only'

      _source, _analysis, declarations = @poro.send(:skip_inputs, abs_path)
      declarations.select { |d| d['kind'] == 'module' }.filter_map { |d| d['owner'] }.uniq
    rescue StandardError
      []
    end

    def relativize(path)
      path.start_with?('/') ? path.delete_prefix("#{@root}/") : path
    end
  end
end

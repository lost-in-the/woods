# frozen_string_literal: true

require 'prism'
require_relative '../source_file'
require_relative 'action_facts'
require_relative 'filter_applicability'
require_relative '../parse_cache'

module Woods
  module Extractors
    # Per-action facts for a controller or mailer class (W-7, woods#757).
    #
    # For each action: the facts {ActionFacts} reads from the action's own
    # body, plus the assigns, params, redirects and renders of every before
    # or around filter whose +only+/+except+ scopes admit the action. Each
    # fact is attributed to the method and file it was read from, so an
    # instance variable a parent controller's filter assigns reads as that
    # filter's, at that file's line. A filter given as a proc, a filter whose
    # body lives outside the application, and an +if:+/+unless+ condition are
    # not evaluated: the facts are what the source declares.
    #
    # Which filters apply to an action is {FilterApplicability#filter_applies_to}
    # (W-8), the same answer published as each filter's +applies_to+.
    # Including classes provide +extract_action_filter_actions+ (from
    # {SharedUtilityMethods}); a class that defines +app_action_source?+ uses
    # it to keep gem-installed bodies out.
    module ActionFactResolution
      include FilterApplicability

      FILTER_KINDS = %i[before around].freeze
      FACT_KINDS = %i[assigns params redirects].freeze

      # @param klass [Class] a controller or mailer class
      # @param actions [Array<String, Symbol>] the actions to read
      # @param view_prefix [String] the class's view path, e.g. +users+ or +user_mailer+
      # @param permitted [Hash{String => String}] permitted-params method => model key
      # @yield [action] optional precomputed filter names in chain order
      # @param mailer [Boolean]
      # @return [Hash{String => Hash}] action => +file+, +line+, +assigns+,
      #   +params+, +renders+, +redirects+, +formats+; an action whose body
      #   is not application source is absent
      def resolve_action_facts(klass, actions, view_prefix:, permitted: {}, mailer: false, &filters)
        options = { view_prefix: view_prefix, permitted: permitted, mailer: mailer }
        actions.each_with_object({}) do |action, all|
          facts = facts_for_action(klass, action.to_s, options, &filters)
          all[action.to_s] = facts if facts
        end
      end

      private

      def facts_for_action(klass, action, options)
        file, line, original_name = fact_method_location(klass, action)
        own = file && scan_fact_definition(file, original_name, line, options.merge(action: action))
        return nil unless own

        entry = { file: fact_path(file), line: line, assigns: [], params: [], renders: [], redirects: [],
                  formats: own[:formats] }
        names = block_given? ? yield(action) : fact_filters(klass, action)
        names.each { |name| add_filter_facts(entry, klass, name, options) }
        attribute(entry, own, action, file)
        entry
      end

      def add_filter_facts(entry, klass, name, options)
        file, line, original_name = fact_method_location(klass, name)
        facts = file && scan_fact_definition(file, original_name, line, options.merge(implicit: false, action: name))
        attribute(entry, facts, name, file) if facts
      end

      def attribute(entry, facts, method, file)
        attribution = { method: method, file: fact_path(file) }
        FACT_KINDS.each { |kind| entry[kind].concat(facts[kind].map { |fact| fact.merge(attribution) }) }
        entry[:renders].concat(facts[:renders].map do |fact|
          fact[:implicit] ? fact.merge(method: method) : fact.merge(attribution)
        end)
      end

      # The symbol filters that run before the action, in chain order, whose
      # only/except scopes admit it ({FilterApplicability#filter_applies_to}).
      def fact_filters(klass, action)
        return [] unless klass.respond_to?(:_process_action_callbacks)

        klass._process_action_callbacks.to_a.filter_map do |callback|
          next unless FILTER_KINDS.include?(callback.kind)

          filter = callback.respond_to?(:raw_filter) ? callback.raw_filter : callback.filter
          next unless filter.is_a?(Symbol) || filter.is_a?(String)
          next if filter_applies_to(callback, [action]).empty?

          filter.to_s
        end.uniq
      end

      def fact_method_location(klass, name)
        method = klass.instance_method(name)
        file, line = method.source_location
        fact_source?(file) ? [file, line, method.original_name] : nil
      rescue NameError
        nil
      end

      def fact_source?(file)
        return false unless file && File.exist?(file)
        return app_action_source?(file) if respond_to?(:app_action_source?, true)

        app_source?(file, Rails.root.to_s)
      end

      def scan_fact_definition(file, name, line, options)
        node = ActionFacts.definition(fact_definitions(file), name, line)
        node && ActionFacts.scan(node, **options)
      end

      # One parse and definition walk per file per extractor instance.
      def fact_definitions(file)
        (@fact_definitions ||= {})[file] ||= ActionFacts.definitions(Woods::ParseCache.parse(SourceFile.read(file)).value)
      end

      def fact_path(file)
        File.expand_path(file).delete_prefix("#{File.expand_path(Rails.root.to_s)}#{File::SEPARATOR}")
      end
    end
  end
end

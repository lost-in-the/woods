# frozen_string_literal: true

require_relative '../credential_scanner'
require_relative '../diagnostic_redaction'
require_relative 'source_origin'

module Woods
  module Extractors
    # Stable, readable middleware arguments without inspecting opaque runtime state.
    # Sensitive hash values, credential patterns, and connection URLs are redacted
    # so resolved runtime secrets never leak into published index artifacts.
    module MiddlewareArgument
      REDACTED = '[REDACTED]'
      SENSITIVE_KEY_FRAGMENTS = %w[
        pass pwd secret token key credential auth sign salt dsn encrypt cert private
        bearer cookie hmac jwt license webhook otp
      ].freeze

      module_function

      # @param value [Object] Runtime middleware argument
      # @return [String] Deterministic, redacted description for ordinary Ruby runtime values
      def render(value, ancestors = [], nested: false)
        return "<recursive #{value.class}>" if ancestors.any? { |ancestor| ancestor.equal?(value) }

        ancestors += [value]
        case value
        when String then render_string(value, nested: nested)
        when Symbol then nested ? value.inspect : value.to_s
        when NilClass then nested ? 'nil' : ''
        when Array then "[#{value.map { |item| render(item, ancestors, nested: true) }.join(', ')}]"
        when Hash then render_hash(value, ancestors)
        when Module then module_name(value)
        when Proc then "#<#{value.lambda? ? 'lambda' : 'Proc'} #{site(value.source_location)}>"
        else
          # Only Object's identity-based implementation is replaced. Never scrub
          # arbitrary hex strings or override application-defined textual values.
          if [Kernel, Object].include?(value.method(:to_s).owner)
            "#<#{module_name(value.class)}>"
          else
            scrub_text(value.to_s)
          end
        end
      end

      def render_string(value, nested:)
        scrubbed = scrub_text(value)
        nested ? scrubbed.inspect : scrubbed
      end
      private_class_method :render_string

      def render_hash(hash, ancestors)
        pairs = hash.map do |key, item|
          rendered_key = render(key, ancestors, nested: true)
          rendered_item = sensitive_key?(key) ? REDACTED.inspect : render(item, ancestors, nested: true)
          "#{rendered_key}=>#{rendered_item}"
        end
        "{#{pairs.join(', ')}}"
      end
      private_class_method :render_hash

      def sensitive_key?(key)
        name = key.to_s.downcase
        SENSITIVE_KEY_FRAGMENTS.any? { |fragment| name.include?(fragment) }
      end
      private_class_method :sensitive_key?

      def scrub_text(text)
        redacted = Woods::DiagnosticRedaction.redact(text.to_s)
        scanner.scan(redacted).first
      end
      private_class_method :scrub_text

      def scanner
        @scanner ||= Woods::CredentialScanner.new
      end
      private_class_method :scanner

      def module_name(value)
        return value.name if constant_path?(value.name)

        parent = value.is_a?(Class) ? " < #{module_name(value.superclass)}" : ''
        methods = (value.instance_methods(false) + value.private_instance_methods(false)).uniq.sort.map do |name|
          "#{name}@#{site(value.instance_method(name).source_location)}"
        end
        "#<anonymous #{value.class}#{parent}#{" (#{methods.join(', ')})" unless methods.empty?}>"
      end

      # A source site that names what defines it, not where this machine
      # installed it: an application file root-relative, a gem file by its
      # gem (`woods-1.0.0/lib/woods/railtie.rb`), as callback labels are
      # ({SourceOrigin.location}, #968).
      #
      # @param location [Array(String, Integer), nil] a +source_location+
      # @return [String]
      def site(location)
        return 'native' unless location

        path, line = location
        "#{SourceOrigin.location(path)}:#{line}"
      end

      # Ruby temporary names are explicitly not constant paths and can contain
      # runtime identities (Rails 8.2 uses these for executor/reloader classes).
      # Validate each segment with Ruby itself, including Unicode constants,
      # against an empty namespace: never resolve or autoload application names.
      def constant_path?(name)
        return false if name.nil? || name.empty?

        namespace = Module.new
        name.split('::', -1).all? do |segment|
          namespace.const_defined?(segment, false)
          true
        end
      rescue NameError
        false
      end
      private_class_method :module_name, :constant_path?
    end
  end
end

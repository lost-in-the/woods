# frozen_string_literal: true

require_relative '../diagnostic_redaction'
require_relative '../console/credential_scanner'

module Woods
  module Extractors
    # Stable, readable middleware arguments without inspecting opaque runtime state.
    # Sensitive hash keys, connection URLs, and credential tokens are redacted so
    # resolved runtime secrets from Rails.application.middleware are not persisted
    # into the published index.
    module MiddlewareArgument
      SENSITIVE_KEY_FRAGMENTS = %w[
        pass pwd secret token key credential auth sign salt dsn encrypt cert private
        bearer cookie hmac jwt license webhook otp
      ].freeze
      private_constant :SENSITIVE_KEY_FRAGMENTS

      module_function

      # @param value [Object] Runtime middleware argument
      # @return [String] Deterministic description for ordinary Ruby runtime values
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
        when Proc then "#<#{value.lambda? ? 'lambda' : 'Proc'} #{value.source_location&.join(':') || 'native'}>"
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

      def render_hash(value, ancestors)
        pairs = value.map do |key, item|
          rendered_key = render(key, ancestors, nested: true)
          rendered_item = sensitive_key?(key) ? '"[REDACTED]"' : render(item, ancestors, nested: true)
          "#{rendered_key}=>#{rendered_item}"
        end
        "{#{pairs.join(', ')}}"
      end

      def sensitive_key?(key)
        normalized = key.to_s.downcase
        SENSITIVE_KEY_FRAGMENTS.any? { |fragment| normalized.include?(fragment) }
      end

      def scrub_text(text)
        redacted = DiagnosticRedaction.redact(text)
        @credential_scanner ||= Woods::Console::CredentialScanner.new
        @credential_scanner.scan(redacted).first
      end
      private_class_method :render_string, :render_hash, :sensitive_key?, :scrub_text

      def module_name(value)
        return value.name if constant_path?(value.name)

        parent = value.is_a?(Class) ? " < #{module_name(value.superclass)}" : ''
        methods = (value.instance_methods(false) + value.private_instance_methods(false)).uniq.sort.map do |name|
          "#{name}@#{value.instance_method(name).source_location&.join(':') || 'native'}"
        end
        "#<anonymous #{value.class}#{parent}#{" (#{methods.join(', ')})" unless methods.empty?}>"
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

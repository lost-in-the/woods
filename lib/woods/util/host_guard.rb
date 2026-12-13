# frozen_string_literal: true

module Woods
  module Util
    # Numeric-host checks shared by {MCP::OriginPolicy} and the
    # {Storage::VectorStore::Qdrant} URL validator. Qdrant also uses the URL
    # canonicalization helper; HTTP authorities retain SDK matching semantics.
    #
    # Both components need to reject numeric IPv4 notations that `URI` and
    # `getaddrinfo` accept but `IPAddr` does not — hex (`0x7f000001`),
    # bare integer (`2130706433`), octal (`017700000001` or
    # `0177.0.0.1`), short-form (`127.1`), mixed-radix (`0x7f.0.0.1`).
    # Keeping the logic in one place prevents drift between the two
    # defenses (which previously had slightly different regex lists).
    module HostGuard
      # Any single numeric label accepted by `inet_aton` / `getaddrinfo`:
      # decimal, leading-zero octal, or `0x`-prefixed hexadecimal.
      NUMERIC_LABEL = /\A(?:0x[0-9a-f]+|0[0-7]*|[1-9]\d*)\z/
      # Canonical dotted-decimal IPv4 octet (no leading zeros, no hex).
      CANONICAL_DECIMAL_OCTET = /\A(?:0|[1-9]\d*)\z/
      private_constant :NUMERIC_LABEL, :CANONICAL_DECIMAL_OCTET

      module_function

      # Canonicalize a host string: downcase, strip port (preserving bare IPv6
      # colons), strip the FQDN trailing dot, drop IPv6 brackets.
      #
      # @param host [String, nil]
      # @return [String] canonical host, lowercase, without port/brackets.
      def canonicalize(host)
        text = host.to_s.downcase
        stripped = if (match = text.match(/\A\[([^\]]+)\](?::\d+)?\z/))
                     match[1]
                   elsif text.count(':') <= 1
                     text.sub(/:\d+\z/, '')
                   else
                     text
                   end
        stripped.sub(/\.\z/, '').delete('[]')
      end

      # Does this canonicalized host smuggle a private IP via a notation
      # that `IPAddr.new` won't parse (1-to-4 part hex/octal/decimal forms
      # such as `0x7f.1`, `0xa9.0xfea9fe`, `0177.0.0.1`, `127.1`)?
      #
      # @param canonical [String] Output of {.canonicalize}.
      # @return [Boolean]
      def suspicious_numeric_host?(canonical)
        labels = canonical.split('.', -1)
        return false unless (1..4).cover?(labels.size)
        return false unless labels.all? { |label| label.match?(NUMERIC_LABEL) }

        !(labels.size == 4 && labels.all? { |label| label.match?(CANONICAL_DECIMAL_OCTET) })
      end
    end
  end
end

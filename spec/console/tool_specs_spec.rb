# frozen_string_literal: true

require 'spec_helper'
require 'mcp'

# tool_specs.rb is a pure data table. Tier 4 `handler:` values use `begin`
# blocks that instantiate EvalGuard / SqlValidator at require-time, and
# Tier 1–3 lambdas reference `Tools::TierN` (resolved lexically from
# `Woods::Console::Server`). Loading the real dependencies — rather than
# stubbing them here — prevents spec-order pollution: empty stubs at
# `Woods::Console::Server::Tools::Tier1` or `Server::SqlValidator` would
# shadow the real constants for every later spec that exercises the
# server through its tool lambdas.
require 'woods/console/eval_guard'
require 'woods/console/sql_validator'
require 'woods/console/tools/tier1'
require 'woods/console/tools/tier2'
require 'woods/console/tools/tier3'
require 'woods/console/tools/tier4'
require 'woods/console/tool_specs'

RSpec.describe Woods::Console::Server do
  let(:all_specs) { described_class::TOOL_SPECS }

  let(:valid_tiers) { (1..4).to_a }
  let(:tier_constants) do
    {
      1 => described_class::TIER1_TOOLS,
      2 => described_class::TIER2_TOOLS,
      3 => described_class::TIER3_TOOLS,
      4 => described_class::TIER4_TOOLS
    }
  end

  # ── Catalogue completeness ─────────────────────────────────────────────────

  describe 'TOOL_SPECS' do
    it 'contains 31 entries' do
      expect(all_specs.size).to eq(31)
    end

    it 'is frozen' do
      expect(all_specs).to be_frozen
    end
  end

  describe 'CONTRACT_MATRIX' do
    let(:matrix) { described_class::CONTRACT_MATRIX }

    it 'derives one frozen contract row from each of the 31 tool specs' do
      expect(matrix).to be_frozen
      expect(matrix.size).to eq(31)
      expect(matrix.map { |row| row.fetch(:name) }).to eq(all_specs.map(&:name))
    end

    it 'records the complete capability and safety contract for every row' do
      required_keys = %i[
        name executable_modes arguments representative_valid_input representative_invalid_input
        semantic_output authorization table_gate redaction credential_scan confirmation audit
      ]

      expect(matrix).to all(satisfy { |row| (required_keys - row.keys).empty? })
    end

    it 'marks only Tier 1 tools executable in default embedded mode' do
      executable = matrix.select { |row| row.fetch(:executable_modes).include?(:embedded) }

      expect(executable.map { |row| row.fetch(:name) }).to contain_exactly(
        *described_class::TIER1_TOOLS.map { |name| "console_#{name}" }
      )
    end

    it 'adds only console_query in embedded read mode and console_sql in embedded read SQL mode' do
      read_only = matrix.select { |row| row.fetch(:executable_modes).include?(:embedded_read) }
      read_sql = matrix.select { |row| row.fetch(:executable_modes).include?(:embedded_read_sql) }
      base = described_class::TIER1_TOOLS.map { |name| "console_#{name}" }

      expect(read_only.map { |row| row.fetch(:name) }).to contain_exactly(*(base + %w[console_query]))
      expect(read_sql.map { |row| row.fetch(:name) }).to contain_exactly(*(base + %w[console_sql console_query]))
    end

    it 'does not claim confirmation or audit for an executable tool' do
      executable = matrix.select { |row| row.fetch(:executable_modes).any? }

      expect(executable).to all(include(confirmation: :not_required, audit: :not_recorded))
    end
  end

  # ── Required fields on every ToolSpec ─────────────────────────────────────

  describe 'each ToolSpec' do
    it 'has a non-empty String name' do
      expect(all_specs).to all(satisfy { |s| s.name.is_a?(String) && !s.name.empty? })
    end

    it 'has a non-empty String description' do
      expect(all_specs).to all(satisfy { |s| s.description.is_a?(String) && !s.description.empty? })
    end

    it 'has a Hash properties value' do
      expect(all_specs).to all(satisfy { |s| s.properties.is_a?(Hash) })
    end

    it 'has a valid tier (1–4)' do
      expect(all_specs).to all(satisfy { |s| valid_tiers.include?(s.tier) })
    end

    it 'has a callable handler' do
      expect(all_specs).to all(satisfy { |s| s.handler.respond_to?(:call) })
    end

    it 'has required that is nil or an Array of Strings' do
      all_specs.each do |spec|
        next if spec.required.nil?

        expect(spec.required).to be_an(Array), "#{spec.name}: required must be nil or Array"
        expect(spec.required).to all(be_a(String)), "#{spec.name}: required entries must be Strings"
      end
    end
  end

  # ── No duplicate names ────────────────────────────────────────────────────

  describe 'TOOL_SPECS names' do
    it 'are unique (no duplicates)' do
      names = all_specs.map(&:name)
      expect(names).to eq(names.uniq)
    end

    it 'all start with the console_ prefix' do
      expect(all_specs).to all(satisfy { |s| s.name.start_with?('console_') })
    end
  end

  # ── Tier catalogue cross-check ────────────────────────────────────────────

  describe 'tier constants' do
    it 'TIER1_TOOLS, TIER2_TOOLS, TIER3_TOOLS, TIER4_TOOLS are non-overlapping' do
      all_names = [
        described_class::TIER1_TOOLS,
        described_class::TIER2_TOOLS,
        described_class::TIER3_TOOLS,
        described_class::TIER4_TOOLS
      ].flatten
      expect(all_names).to eq(all_names.uniq)
    end

    it 'each TOOL_SPEC name appears in exactly one tier constant (strip console_ prefix)' do
      all_specs.each do |spec|
        short_name = spec.name.delete_prefix('console_')
        matching_tiers = tier_constants.select { |_, names| names.include?(short_name) }
        msg = "#{spec.name}: expected in exactly one tier constant, found in #{matching_tiers.keys}"
        expect(matching_tiers.size).to eq(1), msg
      end
    end

    it 'every name in a tier constant maps to a TOOL_SPEC with that tier number' do
      tier_constants.each do |tier_num, names|
        names.each do |short_name|
          full_name = "console_#{short_name}"
          spec = all_specs.find { |s| s.name == full_name }
          expect(spec).not_to be_nil, "No ToolSpec found for #{full_name}"
          expect(spec.tier).to eq(tier_num),
                               "#{full_name}: expected tier #{tier_num}, got #{spec.tier}"
        end
      end
    end
  end

  # ── Properties schema validity ────────────────────────────────────────────

  describe 'each ToolSpec property definition' do
    it 'has a type field' do
      all_specs.each do |spec|
        spec.properties.each do |prop_name, defn|
          expect(defn).to have_key(:type),
                          "#{spec.name}.#{prop_name}: missing :type key"
        end
      end
    end

    it 'has a description field' do
      all_specs.each do |spec|
        spec.properties.each do |prop_name, defn|
          expect(defn).to have_key(:description),
                          "#{spec.name}.#{prop_name}: missing :description key"
        end
      end
    end

    it 'uses only allowed JSON Schema types' do
      allowed_types = %w[string integer boolean object array number].freeze
      all_specs.each do |spec|
        spec.properties.each do |prop_name, defn|
          types = Array(defn[:type])
          expect(types).to all(satisfy { |type| allowed_types.include?(type) }),
                           "#{spec.name}.#{prop_name}: unexpected type '#{defn[:type]}'"
        end
      end
    end

    it 'declares minimum and maximum for every integer property' do
      all_specs.each do |spec|
        spec.properties.each do |prop_name, definition|
          next unless definition[:type] == 'integer'

          expect(definition[:minimum]).to be_an(Integer),
                                          "#{spec.name}.#{prop_name}: missing integer minimum"
          expect(definition[:maximum]).to be_an(Integer),
                                          "#{spec.name}.#{prop_name}: missing integer maximum"
          expect(definition[:minimum]).to be <= definition[:maximum]
        end
      end
    end
  end

  # ── required field cross-check ────────────────────────────────────────────

  describe 'required fields' do
    it 'each required field name exists as a property key' do
      all_specs.each do |spec|
        next unless spec.required

        spec.required.each do |req|
          expect(spec.properties).to have_key(req.to_sym).or(have_key(req)),
                                     "#{spec.name}: required field '#{req}' not found in properties"
        end
      end
    end
  end

  # ── Spot checks on specific tools ─────────────────────────────────────────

  describe 'console_count' do
    subject(:spec) { all_specs.find { |s| s.name == 'console_count' } }

    it 'is tier 1' do
      expect(spec.tier).to eq(1)
    end

    it 'requires model' do
      expect(spec.required).to eq(['model'])
    end

    it 'defines a model property of type string' do
      expect(spec.properties[:model][:type]).to eq('string')
    end
  end

  describe 'console_sql' do
    subject(:spec) { all_specs.find { |s| s.name == 'console_sql' } }

    it 'is tier 4' do
      expect(spec.tier).to eq(4)
    end

    it 'requires sql' do
      expect(spec.required).to include('sql')
    end
  end

  describe 'console_query having schema' do
    subject(:schema) do
      spec = all_specs.find { |candidate| candidate.name == 'console_query' }
      MCP::Tool::InputSchema.new(properties: spec.properties, required: spec.required)
    end

    it 'accepts safe bare and qualified object keys or an executable two-element parameterized array' do
      expect { schema.validate_arguments(model: 'Order', select: ['id'], having: { count: 2 }) }
        .not_to raise_error
      expect { schema.validate_arguments(model: 'Order', select: ['id'], having: { _count2: 2 }) }
        .not_to raise_error
      expect { schema.validate_arguments(model: 'Order', select: ['id'], having: { 'orders.amount' => 2 }) }
        .not_to raise_error
      expect { schema.validate_arguments(model: 'Order', select: ['id'], having: ['COUNT(*) > ?', 2]) }
        .not_to raise_error
      expect { schema.validate_arguments(model: 'Order', select: ['id'], having: ['SUM(amount) >= ?', 2]) }
        .not_to raise_error
      expect { schema.validate_arguments(model: 'Order', select: ['id'], having: ['SUM(orders.amount) >= ?', 2]) }
        .not_to raise_error
    end

    it 'rejects malformed object keys, raw strings, empty objects, and arrays the executor cannot run' do
      invalid_values = [
        'COUNT(*) > 2',
        {},
        { 'bad key' => 2 },
        { 'orders.bad key' => 2 },
        { '1count' => 2 },
        { 'orders.amount.extra' => 2 },
        { '' => 2 },
        ['COUNT(*) > ?'],
        ['COUNT(*) > ?', 2, 3],
        ['not executable', 2],
        [2, 'not a template']
      ]

      invalid_values.each do |having|
        expect { schema.validate_arguments(model: 'Order', select: ['id'], having: having) }
          .to raise_error(MCP::Tool::InputSchema::ValidationError)
      end
    end
  end

  describe 'console_aggregate function schema' do
    subject(:schema) do
      spec = all_specs.find { |candidate| candidate.name == 'console_aggregate' }
      MCP::Tool::InputSchema.new(spec.input_schema)
    end

    it 'accepts every aggregate function implemented by the executor' do
      %w[sum average minimum maximum count].each do |function|
        expect { schema.validate_arguments(model: 'Order', function: function, column: 'amount') }
          .not_to raise_error
      end
    end

    it 'rejects aggregate functions the executor cannot run' do
      expect { schema.validate_arguments(model: 'Order', function: 'bogus') }
        .to raise_error(MCP::Tool::InputSchema::ValidationError)
    end

    it 'requires a column for every non-count aggregate' do
      expect { schema.validate_arguments(model: 'Order', function: 'count') }.not_to raise_error
      expect { schema.validate_arguments(model: 'Order', function: 'sum', column: 'amount') }.not_to raise_error
      expect { schema.validate_arguments(model: 'Order', function: 'sum') }
        .to raise_error(MCP::Tool::InputSchema::ValidationError)
    end
  end

  describe 'registered static executor constraints' do
    def schema_for(tool_name)
      spec = all_specs.find { |candidate| candidate.name == tool_name }
      MCP::Tool::InputSchema.new(spec.input_schema)
    end

    it 'rejects empty required column and select lists' do
      expect { schema_for('console_pluck').validate_arguments(model: 'Order', columns: []) }
        .to raise_error(MCP::Tool::InputSchema::ValidationError)
      expect { schema_for('console_query').validate_arguments(model: 'Order', select: []) }
        .to raise_error(MCP::Tool::InputSchema::ValidationError)
    end

    it 'rejects empty SQL and unsupported recent direction values' do
      expect { schema_for('console_sql').validate_arguments(sql: '') }
        .to raise_error(MCP::Tool::InputSchema::ValidationError)
      expect { schema_for('console_recent').validate_arguments(model: 'Order', direction: 'sideways') }
        .to raise_error(MCP::Tool::InputSchema::ValidationError)
    end

    it 'requires exactly one non-empty locator (id or by) for console_find' do
      expect { schema_for('console_find').validate_arguments(model: 'Order') }
        .to raise_error(MCP::Tool::InputSchema::ValidationError)
      expect { schema_for('console_find').validate_arguments(model: 'Order', by: {}) }
        .to raise_error(MCP::Tool::InputSchema::ValidationError)
      expect { schema_for('console_find').validate_arguments(model: 'Order', id: 1) }.not_to raise_error
      expect { schema_for('console_find').validate_arguments(model: 'Order', by: { 'sku' => 'x' }) }
        .not_to raise_error
    end

    it 'rejects query expressions, group columns, and order values the executor cannot run' do
      invalid_inputs = [
        { model: 'Order', select: ['status; DROP TABLE orders'] },
        { model: 'Order', select: ['status'], group_by: ['bad key'] },
        { model: 'Order', select: ['status'], order: { 'bad key' => 'asc' } },
        { model: 'Order', select: ['status'], order: { 'created_at' => 'sideways' } }
      ]

      invalid_inputs.each do |arguments|
        expect { schema_for('console_query').validate_arguments(arguments) }
          .to raise_error(MCP::Tool::InputSchema::ValidationError)
      end
    end
  end

  describe 'console_count scope suffix value types' do
    subject(:schema) do
      spec = all_specs.find { |candidate| candidate.name == 'console_count' }
      MCP::Tool::InputSchema.new(spec.input_schema)
    end

    it 'rejects the truthiness-inversion case: a string "false" for an existence suffix' do
      expect { schema.validate_arguments(model: 'Order', scope: { status_present: 'false' }) }
        .to raise_error(MCP::Tool::InputSchema::ValidationError)
    end

    it 'accepts a strict boolean for existence suffixes' do
      expect { schema.validate_arguments(model: 'Order', scope: { status_present: false }) }
        .not_to raise_error
      expect { schema.validate_arguments(model: 'Order', scope: { status_null: true }) }
        .not_to raise_error
    end

    it 'rejects a non-boolean for existence suffixes' do
      expect { schema.validate_arguments(model: 'Order', scope: { status_blank: 1 }) }
        .to raise_error(MCP::Tool::InputSchema::ValidationError)
    end

    it 'accepts a scalar for comparison suffixes' do
      expect { schema.validate_arguments(model: 'Order', scope: { total_gt: 0 }) }
        .not_to raise_error
    end

    it 'rejects an array for comparison suffixes' do
      expect { schema.validate_arguments(model: 'Order', scope: { total_gt: [1, 2] }) }
        .to raise_error(MCP::Tool::InputSchema::ValidationError)
    end

    it 'accepts an array for _in' do
      expect { schema.validate_arguments(model: 'Order', scope: { status_in: %w[paid refunded] }) }
        .not_to raise_error
    end

    it 'rejects a non-array for _in' do
      expect { schema.validate_arguments(model: 'Order', scope: { status_in: 'paid' }) }
        .to raise_error(MCP::Tool::InputSchema::ValidationError)
    end
  end

  describe 'console_status' do
    subject(:spec) { all_specs.find { |s| s.name == 'console_status' } }

    it 'has no required fields' do
      expect(spec.required).to be_nil
    end

    it 'has an empty properties Hash' do
      expect(spec.properties).to eq({})
    end
  end

  # The opt-in flag has two names depending on transport: `embedded_read_tools:`
  # on RackMiddleware (HTTP), or `config.console_embedded_read_tools` read by
  # exe/woods-console (stdio). A description naming only the rack option
  # leaves a stdio-server operator with no idea what to set.
  describe 'read-tool opt-in descriptions name both transports' do
    %w[console_sql console_query].each do |name|
      it "#{name} names both the RackMiddleware option and the stdio server config flag" do
        spec = all_specs.find { |s| s.name == name }

        expect(spec.description).to include('embedded_read_tools: true')
        expect(spec.description).to include('console_embedded_read_tools')
      end
    end
  end
end

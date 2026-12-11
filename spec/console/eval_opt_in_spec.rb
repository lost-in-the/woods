# frozen_string_literal: true

require 'spec_helper'
require 'woods'
require 'woods/console/server'

RSpec.describe 'console_eval packaged boundary' do
  let(:registry) { { 'User' => %w[id email] } }
  let(:validator) { Woods::Console::ModelValidator.new(registry: registry) }
  let(:connection) { instance_double('Connection') }
  let(:safe_context) { Woods::Console::SafeContext.new(connection: connection) }
  let(:bridge_config) { { 'mode' => 'direct', 'command' => 'echo test' } }

  before do
    allow(connection).to receive(:transaction) do |&block|
      block.call
    rescue ActiveRecord::Rollback
      nil
    end
    allow(connection).to receive(:execute)
    allow(connection).to receive(:adapter_name).and_return('PostgreSQL')
    # Clear the flag across tests — it is env-backed and persistent otherwise.
    ENV.delete('WOODS_CONSOLE_UNSAFE_EVAL')
    Woods.configure { |c| c.console_unsafe_eval_enabled = nil }
  end

  after do
    ENV.delete('WOODS_CONSOLE_UNSAFE_EVAL')
    Woods.configure { |c| c.console_unsafe_eval_enabled = nil }
  end

  def registered_tools(server)
    server.instance_variable_get(:@tools)
  end

  describe 'Woods::Console::Server.unsafe_eval_enabled?' do
    it 'defaults to false' do
      expect(Woods::Console::Server.unsafe_eval_enabled?).to be false
    end

    it 'is true when WOODS_CONSOLE_UNSAFE_EVAL=true in the environment' do
      ENV['WOODS_CONSOLE_UNSAFE_EVAL'] = 'true'
      expect(Woods::Console::Server.unsafe_eval_enabled?).to be true
    end

    it 'is false for WOODS_CONSOLE_UNSAFE_EVAL values other than "true"' do
      ENV['WOODS_CONSOLE_UNSAFE_EVAL'] = '1'
      expect(Woods::Console::Server.unsafe_eval_enabled?).to be false
    end

    it 'is true when console_unsafe_eval_enabled is explicitly set in config' do
      Woods.configure { |c| c.console_unsafe_eval_enabled = true }
      expect(Woods::Console::Server.unsafe_eval_enabled?).to be true
    end

    it 'explicit config false overrides the env var' do
      ENV['WOODS_CONSOLE_UNSAFE_EVAL'] = 'true'
      Woods.configure { |c| c.console_unsafe_eval_enabled = false }
      expect(Woods::Console::Server.unsafe_eval_enabled?).to be false
    end
  end

  describe 'tool registration' do
    it 'never registers console_eval in embedded mode' do
      server = Woods::Console::Server.build_embedded(model_validator: validator, safe_context: safe_context)
      expect(registered_tools(server)).not_to have_key('console_eval')
    end

    it 'never registers console_eval in embedded read mode and gates console_sql behind sql_enabled' do
      server = Woods::Console::Server.build_embedded(model_validator: validator, safe_context: safe_context,
                                                     read_tools_enabled: true)
      expect(registered_tools(server)).not_to have_key('console_eval')
      expect(registered_tools(server)).not_to have_key('console_sql')
      expect(registered_tools(server)).to include('console_query')

      sql_server = Woods::Console::Server.build_embedded(model_validator: validator, safe_context: safe_context,
                                                         read_tools_enabled: true, sql_enabled: true)
      expect(registered_tools(sql_server)).not_to have_key('console_eval')
      expect(registered_tools(sql_server)).to include('console_sql', 'console_query')
    end

    it 'never registers console_eval in bridge mode' do
      server = Woods::Console::Server.build(config: bridge_config)
      expect(registered_tools(server)).not_to have_key('console_eval')
    end

    it 'refuses a console_eval tool call as an unknown tool' do
      server = Woods::Console::Server.build_embedded(model_validator: validator, safe_context: safe_context)
      response = server.handle({ jsonrpc: '2.0', id: 1, method: 'tools/call',
                                 params: { name: 'console_eval', arguments: { code: '1 + 1' } } })

      expect(response.dig(:error, :data).to_s + response.dig(:error, :message).to_s).to match(/console_eval/)
      expect(response).not_to have_key(:result)
    end
  end

  describe 'opting in' do
    let(:wired_kwargs) do
      {
        unsafe_eval_confirmation: Woods::Console::Confirmation.new(mode: :auto_approve),
        unsafe_eval_audit_log_path: '/tmp/audit.jsonl'
      }
    end

    it 'builds without a banner when the flag is off' do
      expect do
        Woods::Console::Server.build_embedded(model_validator: validator, safe_context: safe_context)
      end.not_to output(/WOODS_CONSOLE_UNSAFE_EVAL/).to_stderr
    end

    it 'refuses to boot embedded mode when the environment flag is on, even with collaborators wired' do
      ENV['WOODS_CONSOLE_UNSAFE_EVAL'] = 'true'

      expect do
        Woods::Console::Server.build_embedded(model_validator: validator, safe_context: safe_context, **wired_kwargs)
      end.to raise_error(Woods::ConfigurationError, /console_eval is not available/)
    end

    it 'refuses to boot embedded mode when the config flag is on' do
      Woods.configure { |c| c.console_unsafe_eval_enabled = true }

      expect do
        Woods::Console::Server.build_embedded(model_validator: validator, safe_context: safe_context)
      end.to raise_error(Woods::ConfigurationError, /console_eval is not available/)
    end

    it 'refuses to boot embedded mode when legacy eval collaborators are passed with the flag off' do
      wired_kwargs.each do |key, value|
        expect do
          Woods::Console::Server.build_embedded(model_validator: validator, safe_context: safe_context, key => value)
        end.to raise_error(Woods::ConfigurationError, /console_eval is not available/), key.to_s
      end
    end

    it 'refuses to boot bridge mode when the flag is on' do
      ENV['WOODS_CONSOLE_UNSAFE_EVAL'] = 'true'

      expect { Woods::Console::Server.build(config: bridge_config) }
        .to raise_error(Woods::ConfigurationError, /console_eval is not available/)
    end

    it 'boots when the flag is explicitly off in config despite the environment' do
      ENV['WOODS_CONSOLE_UNSAFE_EVAL'] = 'true'
      Woods.configure { |c| c.console_unsafe_eval_enabled = false }

      server = Woods::Console::Server.build_embedded(model_validator: validator, safe_context: safe_context)
      expect(registered_tools(server)).not_to have_key('console_eval')
    end
  end
end

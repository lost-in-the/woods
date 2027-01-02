# frozen_string_literal: true

require 'spec_helper'
require 'json'
require 'mcp'

RSpec.describe 'MCP conformance dependencies' do
  let(:root) { File.expand_path('../..', __dir__) }

  it 'declares the documented SDK range and resolves a compatible release' do
    gemspec = Gem::Specification.load(File.join(root, 'woods.gemspec'))
    dependency = gemspec.runtime_dependencies.find { |entry| entry.name == 'mcp' }

    # The public contract (CHANGELOG, CLAUDE.md, docs/) is the range. CI can
    # resolve any compatible release in this range, so pin behavior through
    # conformance specs instead of pinning this assertion to one SDK release.
    expect(dependency.requirement.to_s).to eq('>= 1.2, < 1.14')
    expect(dependency.requirement).to be_satisfied_by(Gem::Version.new(MCP::VERSION))

    version = Gem::Version.new(MCP::VERSION)
    expect(version).to be >= Gem::Version.new('1.2.0')
    expect(version).to be < Gem::Version.new('1.14.0')
  end

  it 'caps the SDK below 1.14 where native tasks/* dispatch collides with Woods durable tasks' do
    gemspec = Gem::Specification.load(File.join(root, 'woods.gemspec'))
    requirement = gemspec.runtime_dependencies.find { |entry| entry.name == 'mcp' }.requirement

    expect(requirement).to be_satisfied_by(Gem::Version.new('1.2.0'))
    expect(requirement).to be_satisfied_by(Gem::Version.new('1.13.1'))
    expect(requirement).not_to be_satisfied_by(Gem::Version.new('1.14.0'))
    expect(requirement).not_to be_satisfied_by(Gem::Version.new('2.0'))
  end

  it 'pins official Inspector v2 with the verified package integrity' do
    package = JSON.parse(File.read(File.join(root, 'package.json')))
    lock = JSON.parse(File.read(File.join(root, 'package-lock.json')))
    inspector = lock.dig('packages', 'node_modules/@modelcontextprotocol/inspector')

    expect(package.dig('devDependencies', '@modelcontextprotocol/inspector')).to eq('2.22.0')
    expect(package.fetch('engines')).to eq(inspector.fetch('engines'))
    expect(lock.dig('packages', '', 'engines')).to eq(package.fetch('engines'))
    expect(inspector).to include(
      'version' => '2.22.0',
      'integrity' => 'sha512-9/2QPlbtyBT56C087S8LSWgYYHAOBCbcH66iT1a7j4R8m0iUOmBdV8Wusf8anRQFT2ktBB/uOhXUDO+3SPquvQ=='
    )
  end

  it 'carries guidance through the supported SDK public instructions accessor' do
    server = MCP::Server.new(name: 'guidance-contract', version: '1')
    server.instructions = 'Check status first.'
    request = { jsonrpc: '2.0', id: 1, method: 'initialize',
                params: { protocolVersion: '2025-06-18', capabilities: {},
                          clientInfo: { name: 'sdk-contract', version: '1' } } }

    result = JSON.parse(server.handle_json(JSON.generate(request))).fetch('result')

    expect(result['instructions']).to eq('Check status first.')
  end
end

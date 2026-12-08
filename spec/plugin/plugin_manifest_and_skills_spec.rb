# frozen_string_literal: true

require 'spec_helper'
require 'json'
require 'yaml'

RSpec.describe 'Woods multi-harness plugin manifests and progressive-loading skills' do
  let(:plugin_root) { File.expand_path('../../plugin', __dir__) }
  let(:claude_manifest) { JSON.parse(File.read(File.join(plugin_root, '.claude-plugin/plugin.json'))) }
  let(:portable_manifest) { JSON.parse(File.read(File.join(plugin_root, 'plugin.json'))) }

  it 'keeps the portable Agent Plugins manifest in sync with .claude-plugin/plugin.json' do
    expect(portable_manifest['name']).to eq(claude_manifest['name'])
    expect(portable_manifest['version']).to eq(claude_manifest['version'])
    expect(portable_manifest['skills']).to eq('./skills/')
    expect(portable_manifest.dig('extensions', 'com.openai', 'interface', 'displayName')).to eq('Woods')
  end

  it 'keeps every skill frontmatter portable and resolves every relative references/ link' do
    portable_keys = %w[name description license compatibility metadata allowed-tools].freeze
    skills = Dir[File.join(plugin_root, 'skills/*/SKILL.md')]
    expect(skills).not_to be_empty

    skills.each do |skill_path|
      content = File.read(skill_path, encoding: Encoding::UTF_8)
      yaml = content[/\A---\n(.*?)\n---\n/m, 1]
      frontmatter = YAML.safe_load(yaml)

      expect(frontmatter.keys - portable_keys).to eq([]), "#{skill_path} uses non-portable frontmatter keys"
      expect(frontmatter['name']).to eq(File.basename(File.dirname(skill_path)))
      expect(frontmatter['description'].to_s.strip).not_to be_empty

      content.scan(%r{\]\((references/[^)]+)\)}).flatten.uniq.each do |rel_path|
        target = File.join(File.dirname(skill_path), rel_path)
        expect(File.file?(target)).to be(true), "#{skill_path} links to missing #{rel_path}"
      end
    end
  end

  it 'documents the actual project MCP discovery path for each supported client' do
    expected_paths = %w[.mcp.json .codex/config.toml .agents/mcp_config.json .grok/config.toml]
    %w[skills/woods-mcp-config/references/clients.md
       skills/woods-agent-enable/references/client-wiring.md].each do |relative|
      body = File.read(File.join(plugin_root, relative), encoding: Encoding::UTF_8)
      expected_paths.each do |path|
        expect(body).to include(path), "#{relative} must document #{path}"
      end
    end
  end
end

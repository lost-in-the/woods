# frozen_string_literal: true

require 'spec_helper'
require 'fileutils'
require 'tmpdir'
require 'woods'
require 'woods/extractors/external_consumer_declarations'
require 'woods/extractors/middleware_argument'
require 'woods/extractors/package_extractor'
require 'woods/safe_yaml'
require 'woods/source_file'

RSpec.describe 'Extractor containment, SafeYaml, and middleware redaction' do
  describe Woods::SourceFile do
    it 'refuses symlinks resolving outside root and FIFOs without blocking' do
      Dir.mktmpdir('woods-sf') do |dir|
        root = File.join(dir, 'app')
        outside = File.join(dir, 'outside.txt')
        FileUtils.mkdir_p(root)
        File.write(outside, 'secret')
        link = File.join(root, 'escape.txt')
        File.symlink(outside, link)
        fifo = File.join(root, 'pipe.txt')
        File.mkfifo(fifo)

        expect { described_class.read_contained(link, root: root) }.to raise_error(IOError, /outside application root/)
        expect { described_class.read_contained(fifo, root: root) }.to raise_error(IOError, /non-regular/)
      end
    end
  end

  describe Woods::Extractors::PackageExtractor do
    include_context 'extractor setup'

    it 'ignores absolute and parent-traversal package_paths in packwerk.yml' do
      Dir.mktmpdir('woods-pkg-outside') do |outside|
        File.write(File.join(outside, 'package.yml'), "enforce_dependencies: true\n")
        create_file('packwerk.yml', "package_paths:\n  - #{outside}\n  - ../..\n")

        expect(described_class.new.extract_all).to eq([])
      end
    end
  end

  describe Woods::Extractors::ExternalConsumerDeclarations do
    it 'refuses symlinked files outside root and omits raw value text in errors' do
      Dir.mktmpdir('woods-ext') do |dir|
        app_root = File.join(dir, 'app')
        FileUtils.mkdir_p(File.join(app_root, 'config'))
        outside = File.join(dir, 'secret.yml')
        File.write(outside, 'TOP_SECRET_MARKER')
        link = File.join(app_root, 'config', 'consumers.yml')
        File.symlink(outside, link)

        expect { described_class.load_file(link, root: app_root) }.to raise_error(IOError, /outside application root/)

        local_bad = File.join(app_root, 'config', 'bad.yml')
        File.write(local_bad, 'TOP_SECRET_MARKER')
        expect { described_class.load_file(local_bad, root: app_root) }
          .to raise_error(Woods::ConfigurationError) { |e| expect(e.message).not_to include('TOP_SECRET_MARKER') }
      end
    end
  end

  describe Woods::Extractors::MiddlewareArgument do
    it 'redacts sensitive hash keys, connection URLs, and credential tokens' do
      rendered = described_class.render({
                                          url: 'redis://:s3cr3tpass@redis.internal:6379/0',
                                          api_key: 'my_plain_secret_value',
                                          token: 'tok_123',
                                          safe: 'public_value'
                                        })

      expect(rendered).not_to include('s3cr3tpass')
      expect(rendered).not_to include('my_plain_secret_value')
      expect(rendered).not_to include('tok_123')
      expect(rendered).to include('public_value')
      expect(rendered).to include('[REDACTED]')
    end
  end
end

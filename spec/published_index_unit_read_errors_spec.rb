# frozen_string_literal: true

require 'spec_helper'
require 'digest'
require 'fileutils'
require 'json'
require 'tmpdir'
require 'woods/published_index'
require 'woods/mcp/index_reader'

# Every failure to read a unit the index lists, on the guarded typed path,
# is the IOError the other payload guards raise: one class for a reader to
# rescue, naming the unit file relative to the payload, with the original
# error kept as its cause.
RSpec.describe 'Reading a listed unit file that cannot be read' do
  around do |example|
    Dir.mktmpdir('woods-unit-read-errors') do |dir|
      @dir = dir
      example.run
    end
  end

  def unit_filename(identifier)
    base = identifier.gsub('::', '__').gsub(/[^a-zA-Z0-9_-]/, '_')
    "#{base}_#{Digest::SHA256.hexdigest(identifier)[0, 8]}.json"
  end

  def write_unit(directory, identifier, type, index_type: type)
    FileUtils.mkdir_p(File.join(@dir, directory))
    entry = { 'identifier' => identifier, 'file_path' => "app/#{directory}/x.rb" }
    entry['type'] = index_type if index_type
    File.write(File.join(@dir, directory, '_index.json'), JSON.generate([entry]))
    path = File.join(@dir, directory, unit_filename(identifier))
    File.write(path, JSON.generate('type' => type, 'identifier' => identifier, 'file_path' => entry['file_path']))
    path
  end

  def write_manifest
    File.write(File.join(@dir, 'manifest.json'), JSON.generate('total_units' => 1))
  end

  let(:model_path) do
    write_manifest
    write_unit('models', 'Foo', 'model')
  end

  def expect_unit_read_error(pattern, cause)
    yield
    raise 'expected the read to raise'
  rescue IOError => e
    expect(e.message).to match(pattern)
    expect(e.message).not_to include(@dir)
    # A system error's message names its path, so it is not kept as the cause.
    cause <= SystemCallError ? expect(e.cause).to(be_nil) : expect(e.cause).to(be_a(cause))
  end

  {
    'missing' => [->(path) { File.unlink(path) }, %r{missing unit file: models/(?: |\z)}, Errno::ENOENT],
    'unparseable' => [->(path) { File.write(path, '{broken') }, %r{malformed unit file: models/(?: |\z)},
                      NilClass],
    'not UTF-8' => [->(path) { File.binwrite(path, File.binread(path).sub('Foo"'.b, "F\xFFoo\"".b)) },
                    %r{invalid UTF-8 in unit file: models/(?: |\z)}, NilClass]
  }.each do |form, (damage, pattern, cause)|
    context "when the unit file is #{form}" do
      before { damage.call(model_path) }

      it 'raises IOError from PublishedIndex#unit' do
        Woods::PublishedIndex.open(@dir) do |index|
          expect_unit_read_error(pattern, cause) { index.unit('Foo', type: 'model') }
        end
      end

      it 'raises IOError from IndexReader#find_unit with a type' do
        reader = Woods::MCP::IndexReader.new(@dir)
        expect_unit_read_error(pattern, cause) { reader.find_unit('Foo', type: 'model') }
      end

      it 'raises IOError from IndexReader#each_unit' do
        reader = Woods::MCP::IndexReader.new(@dir)
        expect_unit_read_error(pattern, cause) { reader.each_unit.to_a }
      end
    end
  end

  context 'when the unit file cannot be opened' do
    before do
      skip 'file permissions do not bind the root user' if Process.uid.zero?
      File.chmod(0o000, model_path)
    end

    after { File.chmod(0o644, model_path) if File.exist?(model_path) }

    it 'raises IOError from PublishedIndex#unit and IndexReader#find_unit' do
      pattern = %r{unreadable unit file: models/ \(Errno::EACCES\)}
      Woods::PublishedIndex.open(@dir) do |index|
        expect_unit_read_error(pattern, Errno::EACCES) { index.unit('Foo', type: 'model') }
      end
      reader = Woods::MCP::IndexReader.new(@dir)
      expect_unit_read_error(pattern, Errno::EACCES) { reader.find_unit('Foo', type: 'model') }
    end
  end

  context 'when opening the unit file is refused (as root, where permissions do not bind)' do
    it 'raises IOError naming the error class' do
      path = model_path
      allow(File).to receive(:open).and_wrap_original do |original, candidate, *args, &block|
        raise Errno::EACCES, candidate.to_s if candidate.to_s == path

        original.call(candidate, *args, &block)
      end

      reader = Woods::MCP::IndexReader.new(@dir)
      expect_unit_read_error(%r{unreadable unit file: models/ \(Errno::EACCES\)}, Errno::EACCES) do
        reader.find_unit('Foo', type: 'model')
      end
    end
  end

  context 'when PublishedIndex#units reads the body of an untyped entry in a shared directory' do
    it 'raises IOError for a missing unit file' do
      write_manifest
      File.unlink(write_unit('routes', 'GET /widgets', 'route', index_type: nil))

      Woods::PublishedIndex.open(@dir) do |index|
        expect_unit_read_error(%r{missing unit file: routes/}, Errno::ENOENT) { index.units(type: 'route') }
      end
    end
  end

  it 'still answers nil, not an error, for an identifier the index does not list' do
    File.unlink(model_path)

    Woods::PublishedIndex.open(@dir) { |index| expect(index.unit('Bar', type: 'model')).to be_nil }
    expect(Woods::MCP::IndexReader.new(@dir).find_unit('Bar', type: 'model')).to be_nil
  end

  it 'keeps the existing symlink refusal' do
    target = File.join(@dir, 'elsewhere.json')
    FileUtils.mv(model_path, target)
    File.symlink(target, model_path)

    reader = Woods::MCP::IndexReader.new(@dir)
    expect { reader.find_unit('Foo', type: 'model') }.to raise_error(IOError, /symlink unit file/)
  end
end

# frozen_string_literal: true

require 'spec_helper'
require 'fileutils'
require 'json'
require 'tmpdir'
require 'woods'
require 'woods/index_artifact'
require 'woods/index_file'
require 'woods/storage/snapshotter/vector'
require 'woods/storage/snapshotter/metadata'
require 'woods/mcp/bootstrapper'

# The Index Server's boot reads of the promoted dump (the dumps/latest
# pointer, the dump files) and woods.json refuse a symlink below the index
# root, a non-regular file and a pointer that leaves dumps/. No outside
# content reaches a result or a warning.
RSpec.describe 'Index artifact reads of untrusted index paths' do
  let(:secret) { 'OUTSIDE-SECRET-CONTENT' }

  around do |example|
    Dir.mktmpdir do |dir|
      @index = File.join(dir, 'index')
      @outside = File.join(dir, 'outside')
      FileUtils.mkdir_p([@index, @outside])
      File.write(File.join(@outside, 'secret.txt'), "#{secret}\n")
      example.run
    end
  end

  let(:artifact) { Woods::IndexArtifact.new(@index) }
  let(:refused) { Woods::IndexFile::Refused }

  def promote_dump
    dump_dir = artifact.new_dump_dir
    artifact.promote(dump_dir)
    store = Woods::Storage::VectorStore::InMemory.new
    store.store('Post', [0.1, 0.2], {})
    Woods::Storage::Snapshotter::Vector.dump(store, artifact, dump_dir)
    metadata = Woods::Storage::MetadataStore::InMemory.new
    metadata.store('Post', { 'type' => 'model' })
    Woods::Storage::Snapshotter::Metadata.dump(metadata, artifact, dump_dir)
    dump_dir
  end

  def link(path, target)
    FileUtils.rm_rf(path)
    File.symlink(target, path)
  end

  describe 'the dumps/latest pointer' do
    it 'refuses a pointer that is a symlink' do
      promote_dump
      link(artifact.latest_pointer_path.to_s, File.join(@outside, 'secret.txt'))
      expect { artifact.latest_dump_path }.to raise_error(refused, /symlink below the index root: latest\z/)
    end

    it 'refuses a dumps directory that is a symlink resolving outside the index' do
      promote_dump
      FileUtils.cp_r(artifact.dumps_root.to_s, File.join(@outside, 'dumps'))
      link(artifact.dumps_root.to_s, File.join(@outside, 'dumps'))
      expect { artifact.latest_dump_path }.to raise_error(refused, 'index path leaves the index root: dumps')
    end

    it 'refuses a named dump directory that is a symlink resolving outside the index' do
      dump_dir = promote_dump
      FileUtils.cp_r(dump_dir.to_s, File.join(@outside, 'dump'))
      link(dump_dir.to_s, File.join(@outside, 'dump'))
      expect { artifact.latest_dump_path }
        .to raise_error(refused, "index path leaves the index root: dumps/#{dump_dir.basename}")
    end

    it 'reads a dumps directory and a dump directory that are symlinks resolving inside the index' do
      dump_dir = promote_dump
      kept = File.join(@index, 'kept-dump')
      FileUtils.mv(dump_dir.to_s, kept)
      File.symlink(kept, dump_dir.to_s)
      FileUtils.mv(artifact.dumps_root.to_s, File.join(@index, 'kept-dumps'))
      File.symlink(File.join(@index, 'kept-dumps'), artifact.dumps_root.to_s)
      expect(artifact.latest_dump_path).to eq(dump_dir)
      expect(Woods::Storage::Snapshotter::Vector.load_or_empty(artifact).count).to eq(1)
    end

    it 'refuses a file link inside a dump directory that is a contained symlink' do
      dump_dir = promote_dump
      kept = File.join(@index, 'kept-dump')
      FileUtils.mv(dump_dir.to_s, kept)
      File.symlink(kept, dump_dir.to_s)
      link(File.join(kept, 'vectors.idx'), File.join(@outside, 'secret.txt'))
      expect { Woods::Storage::Snapshotter::Vector.load_or_empty(artifact) }.to raise_error(refused, /vectors\.idx/)
    end

    it 'refuses a name that is not one entry of dumps/' do
      promote_dump
      ['../../outside', @outside, 'nested/name', '..', '.'].each do |name|
        File.write(artifact.latest_pointer_path, name)
        expect { artifact.latest_dump_path }.to raise_error(refused, 'index path is not a relative file name'), name
      end
    end

    it 'refuses a name that is a regular file' do
      promote_dump
      File.write(artifact.dumps_root.join('plain'), 'x')
      File.write(artifact.latest_pointer_path, 'plain')
      expect { artifact.latest_dump_path }.to raise_error(refused, /not a directory below the index root/)
    end
  end

  describe 'the dump files' do
    it 'refuses vectors.bin that is a symlink, and boot hydration warns without the outside content' do
      dump_dir = promote_dump
      link(dump_dir.join('vectors.bin').to_s, File.join(@outside, 'secret.txt'))
      expect { Woods::Storage::Snapshotter::Vector.load_or_empty(artifact) }
        .to raise_error(refused, /vectors\.bin/)

      config = Woods::Configuration.new
      config.vector_store = :in_memory
      resolved = double('resolved', dimension: nil)
      expect do
        expect(Woods::MCP::Bootstrapper.send(:hydrated_vector_store, config, resolved, artifact)).to be_nil
      end.to output(satisfy { |text| text.include?('vector hydration failed') && !text.include?(secret) })
        .to_stderr
    end

    it 'refuses vectors.idx that is a symlink' do
      dump_dir = promote_dump
      link(dump_dir.join('vectors.idx').to_s, File.join(@outside, 'secret.txt'))
      expect { Woods::Storage::Snapshotter::Vector.load_or_empty(artifact) }
        .to raise_error(refused, /vectors\.idx/)
    end

    it 'refuses metadata.msgpack that is a symlink' do
      dump_dir = promote_dump
      link(dump_dir.join('metadata.msgpack').to_s, File.join(@outside, 'secret.txt'))
      expect { Woods::Storage::Snapshotter::Metadata.load_or_empty(artifact) }
        .to raise_error(refused, /metadata\.msgpack/)
    end

    it 'refuses dangling symlinked dump files rather than starting empty' do
      dump_dir = promote_dump
      link(dump_dir.join('vectors.bin').to_s, File.join(@outside, 'gone'))
      link(dump_dir.join('metadata.msgpack').to_s, File.join(@outside, 'gone'))
      expect { Woods::Storage::Snapshotter::Vector.load_or_empty(artifact) }.to raise_error(refused, /vectors\.bin/)
      expect { Woods::Storage::Snapshotter::Metadata.load_or_empty(artifact) }
        .to raise_error(refused, /metadata\.msgpack/)
    end

    it 'refuses metadata.msgpack that is a FIFO without blocking' do
      dump_dir = promote_dump
      FileUtils.rm_f(dump_dir.join('metadata.msgpack'))
      File.mkfifo(dump_dir.join('metadata.msgpack').to_s)
      expect { Woods::Storage::Snapshotter::Metadata.load_or_empty(artifact) }
        .to raise_error(refused, /not a regular file/)
    end
  end

  describe 'boot errors for dump files that do not parse' do
    it 'name vectors.bin relative to the index, without its bytes or an absolute path' do
      dump_dir = promote_dump
      File.binwrite(dump_dir.join('vectors.bin'), "XXXX#{"\0" * 40}")
      expect { Woods::Storage::Snapshotter::Vector.load_or_empty(artifact) }
        .to raise_error(Woods::MCP::UnsupportedArtifact) { |error|
          expect(error.message).to start_with("dumps/#{dump_dir.basename}/vectors.bin: invalid magic bytes")
          expect("#{error.message} #{error.details}").not_to include(@index)
          expect(error.message).not_to include('XXXX')
        }
    end

    it 'name a truncated vectors.bin relative to the index' do
      dump_dir = promote_dump
      File.binwrite(dump_dir.join('vectors.bin'), 'WVF1')
      expect { Woods::Storage::Snapshotter::Vector.load_or_empty(artifact) }
        .to raise_error(Woods::MCP::UnsupportedArtifact) { |error|
          expect(error.message).to start_with("dumps/#{dump_dir.basename}/vectors.bin: file truncated")
          expect("#{error.message} #{error.details}").not_to include(@index)
        }
    end

    it 'name metadata.msgpack relative to the index, without its bytes' do
      dump_dir = promote_dump
      File.binwrite(dump_dir.join('metadata.msgpack'), MessagePack.pack('magic' => secret))
      expect { Woods::Storage::Snapshotter::Metadata.load_or_empty(artifact) }
        .to raise_error(Woods::MCP::UnsupportedArtifact) { |error|
          expect(error.message).to include("metadata.msgpack at dumps/#{dump_dir.basename}/metadata.msgpack")
          expect(error.message).not_to include(@index)
          expect(error.message).not_to include(secret)
        }
    end
  end

  describe 'woods.json' do
    it 'refuses a symlink' do
      link(artifact.config_path.to_s, File.join(@outside, 'secret.txt'))
      expect { artifact.read_config }.to raise_error(refused, /woods\.json/)
    end
  end

  describe 'healthy reads (must keep)' do
    it 'loads the promoted dump' do
      dump_dir = promote_dump
      expect(artifact.latest_dump_path).to eq(dump_dir)
      expect(Woods::Storage::Snapshotter::Vector.load_or_empty(artifact).count).to eq(1)
      expect(Woods::Storage::Snapshotter::Metadata.load_or_empty(artifact).count).to eq(1)
    end

    it 'answers nil for no pointer, a blank pointer and a stale pointer' do
      expect(artifact.latest_dump_path).to be_nil
      dump_dir = promote_dump
      File.write(artifact.latest_pointer_path, "  \n")
      expect(artifact.latest_dump_path).to be_nil
      File.write(artifact.latest_pointer_path, 'gone')
      expect(artifact.latest_dump_path).to be_nil
      expect(dump_dir).to exist
    end

    it 'answers nil for an absent woods.json' do
      expect(artifact.read_config).to be_nil
    end

    it 'reads through a symlinked index root' do
      promote_dump
      root_link = "#{@index}-link"
      File.symlink(@index, root_link)
      linked = Woods::IndexArtifact.new(root_link)
      expect(linked.latest_dump_path).not_to be_nil
      expect(Woods::Storage::Snapshotter::Vector.load_or_empty(linked).count).to eq(1)
    end
  end
end

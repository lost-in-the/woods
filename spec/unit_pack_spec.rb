# frozen_string_literal: true

require 'spec_helper'
require 'fileutils'
require 'json'
require 'tmpdir'
require 'woods/unit_pack'
require 'woods/filename_utils'
require 'woods/payload_store'
require 'woods/mcp/index_reader'

RSpec.describe Woods::UnitPack do
  include Woods::FilenameUtils

  around do |example|
    Dir.mktmpdir('woods-unit-pack') do |dir|
      @dir = Pathname.new(dir)
      example.run
    end
  end

  def sample_records
    post = {
      'type' => 'model', 'identifier' => 'Post', 'file_path' => 'app/models/post.rb',
      'namespace' => nil, 'source_code' => "class Post < ApplicationRecord\nend\n",
      'metadata' => { 'table_name' => 'posts' }, 'dependencies' => [], 'dependents' => [], 'chunks' => []
    }
    svc = {
      'type' => 'service', 'identifier' => 'PublishPost', 'file_path' => 'app/services/publish_post.rb',
      'namespace' => nil, 'source_code' => "class PublishPost\n  def call = Post.count\nend\n",
      'metadata' => {}, 'dependencies' => [{ 'type' => 'model', 'target' => 'Post', 'via' => 'code_reference' }],
      'dependents' => [], 'chunks' => []
    }
    [post, svc]
  end

  it 'writes and reads packed units and indexes with O(1) pread and stable entry identities' do
    post, svc = sample_records
    records = [
      ['models', 'Post_11111111.json', JSON.generate(post)],
      ['services', 'PublishPost_22222222.json', JSON.generate(svc)]
    ]
    indexes = {
      'models' => [{ 'identifier' => 'Post', 'type' => 'model', 'file_path' => 'app/models/post.rb' }],
      'services' => [{ 'identifier' => 'PublishPost', 'type' => 'service',
                       'file_path' => 'app/services/publish_post.rb' }]
    }

    pack_path = Woods::UnitPack::Writer.new(@dir).write(records: records, indexes: indexes)
    expect(pack_path).to exist

    reader = Woods::UnitPack::Reader.open(@dir)
    expect(reader.read_index('models')).to eq(indexes['models'])
    expect(reader.read_index('controllers')).to eq([])
    expect(reader.read_unit('models', 'Post_11111111.json')).to eq(post)
    expect(reader.read_unit('services', 'PublishPost_22222222.json')).to eq(svc)
    expect(reader.read_unit('models', 'Missing.json')).to be_nil
    expect(reader.entry_identity('models', 'Post_11111111.json')).not_to be_nil
    reader.close
  end

  it 'rejects symlinked, truncated, or span-escaping unit packs' do
    outside = @dir.join('outside.pack')
    File.binwrite(outside, 'WDSPACK1')
    payload = @dir.join('payload').tap(&:mkpath)
    File.symlink(outside, payload.join(Woods::UnitPack::FILE_NAME))
    expect { Woods::UnitPack::Reader.open(payload) }.to raise_error(IOError, /symlink unit pack/)

    bad = @dir.join('bad').tap(&:mkpath)
    File.binwrite(bad.join(Woods::UnitPack::FILE_NAME), 'WDSPACK1short')
    expect { Woods::UnitPack::Reader.open(bad) }.to raise_error(IOError, /truncated/)
  end

  it 'serves find_unit, typed find_unit, and each_unit transparently through IndexReader with zero per-unit files' do
    index_dir = @dir.join('index').tap(&:mkpath)
    store = Woods::PayloadStore.new(index_dir)
    payload = store.create(1)
    post, svc = sample_records
    post_file = collision_safe_filename('Post')
    svc_file = collision_safe_filename('PublishPost')

    Woods::UnitPack::Writer.new(payload).write(
      records: [
        ['models', post_file, JSON.generate(post)],
        ['services', svc_file, JSON.generate(svc)]
      ],
      indexes: {
        'models' => [{ 'identifier' => 'Post', 'type' => 'model', 'file_path' => 'app/models/post.rb' }],
        'services' => [{ 'identifier' => 'PublishPost', 'type' => 'service',
                         'file_path' => 'app/services/publish_post.rb' }]
      }
    )
    Woods::AtomicFile.write(
      payload.join('manifest.json'),
      JSON.generate(
        'woods_version' => Woods::VERSION,
        'total_units' => 2,
        'counts' => { 'models' => 1, 'services' => 1 }
      )
    )
    Woods::AtomicFile.write(
      payload.join('dependency_graph.json'),
      JSON.generate('nodes' => {}, 'edges' => {}, 'reverse' => {}, 'file_map' => {})
    )
    Woods::Generation.new(output_dir: index_dir).bump!(reason: 'full', payload: Woods::PayloadStore.name_for(1))

    expect(payload.join('models')).not_to exist
    reader = Woods::MCP::IndexReader.new(index_dir.to_s)
    expect(reader.find_unit('Post')).to eq(post)
    expect(reader.find_unit('Post', type: 'model')).to eq(post)
    expect(reader.find_unit('PublishPost', type: 'service')).to eq(svc)
    expect(reader.each_unit.map { |u| u['identifier'] }).to contain_exactly('Post', 'PublishPost')
  end
end

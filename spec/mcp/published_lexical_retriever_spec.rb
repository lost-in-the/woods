# frozen_string_literal: true

require 'spec_helper'
require 'tmpdir'
require 'fileutils'
require 'woods'
require 'woods/mcp/bootstrapper'
require 'woods/mcp/server'

RSpec.describe Woods::MCP::PublishedLexicalRetriever do
  let(:index_dir) { Dir.mktmpdir('woods-lexical-spec') }
  let(:fixture_dir) { File.expand_path('../fixtures/woods', __dir__) }
  let(:retriever) { described_class.new(index_dir: index_dir) }

  before do
    Woods.configuration = Woods::Configuration.new
    FileUtils.cp_r("#{fixture_dir}/.", index_dir)
  end
  after { FileUtils.rm_rf(index_dir) }

  it 'loads extract-only published units and attributes typed sources' do
    result = retriever.retrieve('publish', types: ['concern'])
    expect(result.strategy).to eq(:lexical)
    expect(result.sources).not_to be_empty
    expect(result.sources.map { |source| source[:type] }.uniq).to eq(['concern'])
    expect(retriever.vector_store).to be_nil
  end

  it 'retrieves gem sources from the shared framework directory with their real type' do
    unit = Woods::ExtractedUnit.new(type: :gem_source, identifier: 'gems/widget/lib/widget.rb',
                                    file_path: '/gems/widget/lib/widget.rb')
    unit.source_code = 'module Widget; def frobnicate; end; end'
    directory = File.join(index_dir, 'rails_source')
    FileUtils.mkdir_p(directory)
    filename = Object.new.extend(Woods::FilenameUtils).collision_safe_filename(unit.identifier)
    File.write(File.join(directory, filename), JSON.generate(unit.to_h))
    index_path = File.join(directory, '_index.json')
    entries = JSON.parse(File.read(index_path)) << { 'identifier' => unit.identifier }
    File.write(index_path, JSON.generate(entries))
    manifest_path = File.join(index_dir, 'manifest.json')
    manifest = JSON.parse(File.read(manifest_path))
    manifest['counts']['rails_source'] = entries.size
    File.write(manifest_path, JSON.generate(manifest))

    result = retriever.retrieve('frobnicate', types: ['gem_source'])

    expect(result.sources).to include(include(identifier: unit.identifier, type: 'gem_source'))
  end

  it 'skips provider resolution, probes and vector artifact loading at bootstrap' do
    Woods.configuration.retrieval_mode = :lexical
    expect(Woods::MCP::ConfigResolver).not_to receive(:resolve)
    expect(Woods::MCP::Bootstrapper).not_to receive(:build_artifact)
    expect(Woods::Storage::Snapshotter::Vector).not_to receive(:load_or_empty)
    built, state = Woods::MCP::Bootstrapper.build_retriever(index_dir: index_dir)
    expect(built.retrieve('Post').sources).not_to be_empty
    expect(state.status).to eq(:hydrated)
  end

  it 'refuses a corrupt published unit instead of returning partial success' do
    unit_file = Dir.glob(File.join(index_dir, 'models', '*.json')).reject { |path| path.end_with?('_index.json') }.first
    File.write(unit_file, '{broken')
    expect { retriever.retrieve('Post') }.to raise_error(Woods::Retriever::StoreError, /JSON::ParserError/)
  end

  it 'reports lexical mode without claiming active embeddings and returns typed lexical errors' do
    server = Woods::MCP::Server.build(index_dir: index_dir, retriever: retriever, warmup: false)
    status = Woods::MCP::Server.build_status(reader: retriever.reader, retriever: retriever, index_dir: index_dir)
    expect(status[:retriever]).to include(configured: true, mode: 'lexical')
    expect(status[:features]).to include(embedding_provider: nil, embedding_model: nil, vector_store: nil)
    unit = Dir.glob(File.join(index_dir, 'models', 'Post_*.json')).fetch(0)
    File.write(unit, '{broken')
    response = server.tools.fetch('codebase_retrieve').call(query: 'Post', server_context: {})
    expect(response.error?).to be(true)
    expect(response.meta).to include(error_code: :degraded_index, mode: 'lexical', stores: ['metadata'])
    expect(response.content.first[:text]).to include('Lexical retrieval is degraded')
    expect(response.content.first[:text]).not_to include('woods:embed')
  end

  it 'rejects symlinked units and mismatched typed identities' do
    unit_file = Dir.glob(File.join(index_dir, 'models', 'Post_*.json')).fetch(0)
    data = File.read(unit_file)
    File.unlink(unit_file)
    File.symlink(File.join(fixture_dir, 'models', File.basename(unit_file)), unit_file)
    expect { retriever.retrieve('Post') }.to raise_error(Woods::Retriever::StoreError, /symlink/)
    File.unlink(unit_file)
    File.write(unit_file, data.sub('"type": "model"', '"type": "service"'))
    expect { retriever.retrieve('Post') }.to raise_error(Woods::Retriever::StoreError, /typed unit identity/)
  end

  it 'rejects a missing indexed unit instead of counting it as no match' do
    File.unlink(Dir.glob(File.join(index_dir, 'models', 'Post_*.json')).fetch(0))
    expect { retriever.retrieve('Post') }.to raise_error(Woods::Retriever::StoreError, /ENOENT/)
  end

  def publish_payload(name, source, package: nil)
    relative = "payloads/#{name}"
    target = File.join(index_dir, relative)
    FileUtils.mkdir_p(target)
    FileUtils.cp_r("#{fixture_dir}/.", target)
    post = Dir.glob(File.join(target, 'models', 'Post_*.json')).fetch(0)
    data = JSON.parse(File.read(post))
    data['source_code'] = source
    data['metadata']['package'] = package if package
    File.write(post, JSON.generate(data))
    Woods::Generation.new(output_dir: index_dir).bump!(payload: relative)
  end

  it 'holds one generation during a query and adopts the next publication afterwards' do
    publish_payload('one', 'oldword')
    retriever.warmup!
    retriever.snapshot.last.pipeline_observer = ->(_) { publish_payload('two', 'newword') }
    first = retriever.retrieve('oldword')
    expect(first.context).to include('oldword')
    expect(first.sources.map { |source| source[:generation] }.uniq).to eq([1])
    second = retriever.retrieve('newword')
    expect(second.context).to include('newword')
    expect(second.sources.map { |source| source[:generation] }.uniq).to eq([2])
  end

  it 'keeps an in-flight scoped query on the old postings while explicit reload builds the new generation' do
    publish_payload('one', 'oldword', package: 'packs/billing')
    retriever.warmup!
    entered = Queue.new
    release = Queue.new
    built = Queue.new
    retriever.snapshot.last.pipeline_observer = lambda do |_|
      entered << true
      release.pop
    end
    query = Thread.new { retriever.retrieve('oldword', packages: ['packs/billing']) }
    Timeout.timeout(5) { entered.pop }
    publish_payload('two', 'newword', package: 'packs/other')
    reload = Thread.new do
      Woods::MCP::Bootstrapper.reload_stores!(retriever, index_dir: index_dir,
                                                         hooks: { after_candidates: -> { built << true } })
    end
    Timeout.timeout(5) { built.pop }
    expect(retriever.snapshot.first.first).to eq(1)
    release << true
    first = Timeout.timeout(5) { query.value }
    expect(first.sources).to include(include(identifier: 'Post', generation: 1))
    expect(first.context).to include('oldword')
    expect(Timeout.timeout(5) { reload.value }).to include(metadata: 9)
    expect(retriever.retrieve('newword', packages: ['packs/other']).sources)
      .to include(include(identifier: 'Post', generation: 2))
  ensure
    release << true if release
    [query, reload].compact.each { |thread| thread.kill if thread.alive? }
  end

  it 'pins package eligibility and source provenance to the same generation during publication' do
    publish_payload('one', 'oldword', package: 'packs/billing')
    retriever.warmup!
    retriever.snapshot.last.pipeline_observer = ->(_) { publish_payload('two', 'newword', package: 'packs/other') }
    first = retriever.retrieve('oldword', packages: ['packs/billing'])
    expect(first.sources).to include(include(identifier: 'Post', generation: 1))
    expect(first.applied_scope).to include(packages: ['packs/billing'], eligible_units: 1)
    second = retriever.retrieve('newword', packages: ['packs/other'])
    expect(second.sources).to include(include(identifier: 'Post', generation: 2))
    expect(second.applied_scope).to include(packages: ['packs/other'], eligible_units: 1)
  end

  it 'does not reuse a snapshot when the generation number repeats with a different token' do
    publish_payload('one', 'oldword')
    retriever.warmup!
    post = Dir.glob(File.join(index_dir, 'payloads/one/models/Post_*.json')).fetch(0)
    data = JSON.parse(File.read(post)).merge('source_code' => 'newword')
    File.write(post, JSON.generate(data))
    marker = File.join(index_dir, 'generation.json')
    data = JSON.parse(File.read(marker)).merge('number' => 1, 'token' => 'different-publisher')
    File.write(marker, JSON.generate(data))
    expect(retriever.retrieve('newword').context).to include('newword')
    expect(retriever.retrieve('oldword').sources).to be_empty
  end

  it 'reuses scoped postings within a generation and replaces them after a failed reload recovers' do
    publish_payload('one', 'oldword', package: 'packs/billing')
    retriever.warmup!
    old = retriever.snapshot
    expect(retriever.retrieve('oldword', packages: ['packs/billing']).sources)
      .to include(include(identifier: 'Post', generation: 1))
    expect(retriever.snapshot).to equal(old)

    publish_payload('two', 'newword', package: 'packs/other')
    post = Dir.glob(File.join(index_dir, 'payloads/two/models/Post_*.json')).fetch(0)
    saved = File.read(post)
    File.write(post, '{broken')
    expect { Woods::MCP::Bootstrapper.reload_stores!(retriever, index_dir: index_dir) }
      .to raise_error(Woods::MCP::ReloadDegraded)
    expect(retriever.snapshot).to equal(old)

    File.write(post, saved)
    Woods::MCP::Bootstrapper.reload_stores!(retriever, index_dir: index_dir)
    expect(retriever.snapshot).not_to equal(old)
    expect(retriever.retrieve('newword', packages: ['packs/other']).sources)
      .to include(include(identifier: 'Post', generation: 2))
    expect(retriever.retrieve('oldword', packages: ['packs/other']).sources).to be_empty
  end

  it 'rebuilds flat legacy scoped snapshots on every request' do
    post = Dir.glob(File.join(index_dir, 'models', 'Post_*.json')).fetch(0)
    data = JSON.parse(File.read(post)).merge('source_code' => 'oldword')
    File.write(post, JSON.generate(data))
    expect(retriever.retrieve('oldword', source_paths: ['app/models']).sources)
      .to include(include(identifier: 'Post'))
    old = retriever.snapshot
    File.write(post, JSON.generate(data.merge('source_code' => 'newword')))
    expect(retriever.retrieve('newword', source_paths: ['app/models']).sources)
      .to include(include(identifier: 'Post'))
    expect(retriever.snapshot).not_to equal(old)
    expect(retriever.retrieve('oldword', source_paths: ['app/models']).sources).to be_empty
  end

  it 'refuses corrupt generation markers instead of silently serving a cached snapshot' do
    publish_payload('one', 'oldword')
    retriever.warmup!
    File.write(File.join(index_dir, 'generation.json'), '{broken')
    expect { retriever.retrieve('oldword') }.to raise_error(Woods::Retriever::StoreError, /JSON::ParserError/)
  end

  it 'rejects an A-to-B-to-A publication race during reload' do
    publish_payload('one', 'oldword')
    retriever.warmup!
    old = retriever.snapshot
    marker_path = File.join(index_dir, 'generation.json')
    first_marker = File.read(marker_path)
    allow(described_class).to receive(:new).and_wrap_original do |original, **options|
      publish_payload('two', 'newword')
      original.call(**options)
    end
    hooks = { after_candidates: -> { File.write(marker_path, first_marker) } }
    expect do
      Woods::MCP::Bootstrapper.reload_stores!(retriever, index_dir: index_dir, hooks: hooks)
    end.to raise_error(Woods::MCP::ReloadGenerationMoved)
    expect(retriever.snapshot).to equal(old)
  end

  it 'leaves the old snapshot installed when reader reload fails' do
    publish_payload('one', 'oldword')
    retriever.warmup!
    old = retriever.snapshot
    allow(retriever.reader).to receive(:reload!).and_raise(IOError, 'reader refresh failed')
    expect do
      Woods::MCP::Bootstrapper.reload_stores!(retriever, index_dir: index_dir)
    end.to raise_error(Woods::MCP::ReloadDegraded, /reader refresh failed/)
    expect(retriever.snapshot).to equal(old)
  end

  it 'preserves the old snapshot on a failed explicit reload and recovers on a valid reload' do
    publish_payload('one', 'oldword')
    retriever.warmup!
    old = retriever.snapshot
    post = Dir.glob(File.join(index_dir, 'payloads/one/models/Post_*.json')).fetch(0)
    saved = File.read(post)
    File.write(post, '{broken')
    expect do
      Woods::MCP::Bootstrapper.reload_stores!(retriever, index_dir: index_dir)
    end.to raise_error(Woods::MCP::ReloadDegraded, /lexical snapshot reload failed/)
    expect(retriever.snapshot).to equal(old)
    File.write(post, saved)
    counts = Woods::MCP::Bootstrapper.reload_stores!(retriever, index_dir: index_dir)
    expect(counts).to include(vectors: 0, metadata: 9, graph: 0)
    expect(retriever.retrieve('oldword').context).to include('oldword')
  end

  # F17: the bootstrapper used to warm a reader the server replaced at bind,
  # so the first codebase_retrieve paid a second corpus build (4-6 s on a
  # 6,000-unit index). The server now binds its reader and then warms once.
  it 'builds the lexical corpus once from bootstrap to the first answer' do
    Woods.configuration.retrieval_mode = :lexical
    publish_payload('one', 'class Post; def payment; "published_original"; end; end')
    builds = 0
    allow(Woods::Retrieval::LexicalIndex).to receive(:new).and_wrap_original do |original, **kwargs|
      builds += 1
      original.call(**kwargs)
    end
    built, state = Woods::MCP::Bootstrapper.build_retriever(index_dir: index_dir)
    expect(state.status).to eq(:hydrated)
    server = Woods::MCP::Server.build(index_dir: index_dir, retriever: built)
    response = server.tools.fetch('codebase_retrieve').call(query: 'payment', server_context: {})
    expect(response.error?).to be(false)
    expect(response.content.first[:text]).to include('published_original')
    expect(builds).to eq(1)
  end

  it 'leaves the corpus to the first request when the server is built without warmup' do
    Woods.configuration.retrieval_mode = :lexical
    publish_payload('one', 'class Post; def payment; "published_original"; end; end')
    built, = Woods::MCP::Bootstrapper.build_retriever(index_dir: index_dir)
    Woods::MCP::Server.build(index_dir: index_dir, retriever: built, warmup: false)
    expect(built.snapshot).to be_nil
    expect(built.retrieve('payment').context).to include('published_original')
  end

  # The public metadata_store is writable after warmup; binding the server's
  # reader is the invalidation point that discards such a write. A scoped
  # query builds its pipeline from the metadata store, so it must be covered
  # alongside the unscoped one (an identity-preserving bind passed only the
  # latter).
  it 'discards a public metadata_store write made before bind for scoped and unscoped retrieval alike' do
    publish_payload('one', 'class Post; def payment; "published_original"; end; end')
    retriever.warmup!
    key = Woods::StorageIdentity.key('Post', 'model')
    replacement = retriever.metadata_store.find(key)
                           .merge('source_code' => 'class Post; def payment; "caller_mutation"; end; end')
    retriever.metadata_store.store(key, replacement)
    server = Woods::MCP::Server.build(index_dir: index_dir, retriever: retriever)
    tool = server.tools.fetch('codebase_retrieve')
    scoped = tool.call(query: 'payment', budget: 2000, source_paths: ['app/models/post.rb'], server_context: {})
    unscoped = tool.call(query: 'payment', budget: 2000, server_context: {})
    [scoped, unscoped].each do |response|
      expect(response.error?).to be(false)
      expect(response.content.first[:text]).to include('published_original')
      expect(response.content.first[:text]).not_to include('caller_mutation')
    end
  end

  it 'fails explicit lexical bootstrap when the published manifest is absent' do
    Woods.configuration.retrieval_mode = :lexical
    FileUtils.rm(File.join(index_dir, 'manifest.json'))
    expect { Woods::MCP::Bootstrapper.build_retriever(index_dir: index_dir) }
      .to raise_error(Woods::MCP::BootstrapError, /lexical index could not be loaded/)
  end

  it 'logs configured at bootstrap and hydrated only after the corpus is actually built (WDS-191)' do
    Woods.configuration.retrieval_mode = :lexical
    messages = []
    allow(Woods::MCP::Bootstrapper).to receive(:warn) { |msg| messages << msg }

    built, _state = Woods::MCP::Bootstrapper.build_retriever(index_dir: index_dir)
    expect(messages).to include(a_string_including('lexical retrieval: configured'))
    expect(messages).not_to include(a_string_including('lexical retrieval: hydrated'))

    allow(built).to receive(:warn) { |msg| messages << msg }
    built.warmup!
    built.warmup!
    expect(messages.count { |msg| msg.include?('lexical retrieval: hydrated') }).to eq(1)
  end

  # A lexical error's message is redacted; the error it translates carries
  # the same text unredacted, so it is not kept as the cause.
  describe 'errors without the failure they translate as their cause' do
    let(:leak) { 'failed: host=db-fakesecretmarker password=pw-fakesecretmarker' }

    it 'raises a read failure as a store error with no connection detail in the cause chain' do
      allow(retriever).to receive(:validate_publication!).and_raise(RuntimeError, leak)

      expect { retriever.retrieve('Post') }.to raise_error(Woods::Retriever::StoreError) do |error|
        expect(error.message).to include('host=[REDACTED]')
        expect(cause_chain_text(error)).not_to include('fakesecretmarker')
      end
    end

    it 'raises a failed lexical bootstrap with no connection detail in the cause chain' do
      Woods.configuration.retrieval_mode = :lexical
      allow(described_class).to receive(:new).and_raise(RuntimeError, leak)

      expect { Woods::MCP::Bootstrapper.build_retriever(index_dir: index_dir) }
        .to raise_error(Woods::MCP::BootstrapError) do |error|
          expect(error.message).to include('RuntimeError')
          expect(cause_chain_text(error)).not_to include('fakesecretmarker')
        end
    end

    it 'degrades a failed lexical reload with no connection detail in the cause chain' do
      publish_payload('one', 'oldword')
      retriever.warmup!
      allow(retriever.reader).to receive(:reload!).and_raise(IOError, leak)

      expect { Woods::MCP::Bootstrapper.reload_stores!(retriever, index_dir: index_dir) }
        .to raise_error(Woods::MCP::ReloadDegraded) do |error|
          expect(error.message).to include('host=[REDACTED]')
          expect(cause_chain_text(error)).not_to include('fakesecretmarker')
        end
    end
  end
end

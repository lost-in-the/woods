# frozen_string_literal: true

require 'spec_helper'
require 'digest'
require 'fileutils'
require 'json'
require 'timeout'
require 'tmpdir'
require 'woods/mcp/index_reader'

RSpec.describe Woods::MCP::IndexReader, 'generation adoption concurrency' do
  let(:root) { Dir.mktmpdir('woods-generation-adoption') }

  after { FileUtils.remove_entry(root) }

  def unit_filename(identifier)
    base = identifier.gsub('::', '__').gsub(/[^a-zA-Z0-9_-]/, '_')
    "#{base}_#{Digest::SHA256.hexdigest(identifier)[0, 8]}.json"
  end

  def write_json(path, payload)
    File.write(path, JSON.generate(payload))
  end

  def write_payload(base_dir, name, sha:, model:, entry_point:)
    dir = File.join(base_dir, 'payloads', name)
    FileUtils.mkdir_p(File.join(dir, 'models'))
    write_json(File.join(dir, 'manifest.json'), 'git_sha' => sha, 'counts' => { 'models' => 1 })
    File.write(File.join(dir, 'SUMMARY.md'), "# Summary #{sha}\n")
    write_json(File.join(dir, 'graph_analysis.json'), 'sha' => sha, 'hubs' => [], 'cycles' => [])
    write_json(File.join(dir, 'skipped_files.json'),
               'total' => name == 'one' ? 1 : 2,
               'flow_failures' => [{ 'entry_point' => entry_point, 'reason' => 'flow_assembly_error' }])
    write_model_payload(dir, model)
  end

  def write_model_payload(dir, model)
    unit = {
      'identifier' => model,
      'type' => 'model',
      'file_path' => "app/models/#{model.downcase}.rb",
      'source_code' => "class #{model}; end",
      'metadata' => { 'table_name' => "#{model.downcase}s" }
    }
    write_json(File.join(dir, 'models', unit_filename(model)), unit)
    write_json(File.join(dir, 'models', '_index.json'), [unit.slice('identifier', 'type', 'file_path')])
    write_json(File.join(dir, 'dependency_graph.json'),
               'nodes' => { model => { 'type' => 'model' } }, 'edges' => { model => [] }, 'reverse' => {})
  end

  def setup_two_payload_reader(step_dir)
    write_payload(step_dir, 'one', sha: 'sha-1', model: 'Alpha', entry_point: 'OneController#index')
    write_payload(step_dir, 'two', sha: 'sha-2', model: 'Beta', entry_point: 'TwoController#index')
    gen = Woods::Generation.new(output_dir: step_dir)
    gen.bump!(payload: 'payloads/one')
    reader = described_class.new(step_dir)
    reader.ensure_fresh!
    expect(reader.loaded_generation).to eq(1)
    [reader, gen]
  end

  def install_read_pause(reader, checked, resume_read)
    hook = Module.new do
      define_method(:ensure_fresh!) do
        result = super()
        if Thread.current[:adoption_spec_role] == :reader
          Thread.current[:adoption_spec_role] = nil
          checked << true
          Timeout.timeout(5) { resume_read.pop }
        end
        result
      end
    end
    reader.singleton_class.prepend(hook)
  end

  def build_adoption_trace(target_step, cache_mutex, sync)
    target_class = described_class
    current_step = 0
    TracePoint.new(:line) do |tp|
      next unless Thread.current[:adoption_spec_role] == :adopter
      next unless tp.defined_class == target_class && tp.method_id == :load_generation

      if current_step == target_step
        sync[:fired] = true
        sync[:resume_read] << true
        Timeout.timeout(5) { sync[:reader_done].pop } unless cache_mutex&.owned?
      end
      current_step += 1
    end
  end

  def start_reader_thread(reader, sync, &read_value)
    Thread.new do
      Thread.current[:adoption_spec_role] = :reader
      read_value.call(reader)
    ensure
      sync[:reader_done] << true
    end
  end

  def start_adopter_thread(reader, target_step, sync)
    cache_mutex = reader.instance_variable_get(:@cache_mutex)
    trace = build_adoption_trace(target_step, cache_mutex, sync)
    Thread.new do
      Thread.current[:adoption_spec_role] = :adopter
      trace.enable { reader.ensure_fresh! }
    end
  end

  def cleanup_threads(sync, *threads)
    sync[:resume_read] << true if sync
    threads.compact.each do |thread|
      thread.kill unless thread.join(2)
      thread.join(1)
    end
  end

  def new_adoption_sync
    { checked: Queue.new, resume_read: Queue.new, reader_done: Queue.new, fired: false }
  end

  def await_queue(queue)
    Timeout.timeout(5) { queue.pop }
  end

  def await_thread(thread)
    Timeout.timeout(5) { thread.value }
  end

  def build_adoption_outcome(step_dir, reader, sync, inflight, &read_value)
    {
      fired: sync[:fired],
      inflight: inflight,
      later: read_value.call(reader),
      fresh: read_value.call(described_class.new(step_dir)),
      generation: reader.loaded_generation
    }
  end

  def run_adoption_step(target_step, &read_value)
    step_dir = Dir.mktmpdir("step-#{target_step}-", root)
    reader, gen = setup_two_payload_reader(step_dir)
    sync = new_adoption_sync
    install_read_pause(reader, sync[:checked], sync[:resume_read])
    reader_thread = start_reader_thread(reader, sync, &read_value)
    await_queue(sync[:checked])
    gen.bump!(payload: 'payloads/two')
    adopter_thread = start_adopter_thread(reader, target_step, sync)
    await_thread(adopter_thread)
    sync[:resume_read] << true unless sync[:fired]
    inflight = await_thread(reader_thread)
    build_adoption_outcome(step_dir, reader, sync, inflight, &read_value)
  ensure
    cleanup_threads(sync, reader_thread, adopter_thread)
  end

  def exercise_all_adoption_boundaries(old_value:, new_value:, &read_value)
    steps_exercised = 0
    0.upto(30) do |step|
      outcome = run_adoption_step(step, &read_value)
      break unless outcome[:fired]

      steps_exercised += 1
      expect(outcome[:generation]).to eq(2)
      expect([old_value, new_value]).to include(outcome[:inflight])
      expect(outcome[:later]).to eq(new_value)
      expect(outcome[:fresh]).to eq(new_value)
    end
    expect(steps_exercised).to be >= 3
  end

  def install_parse_pause(reader, parsed, resume)
    hook = Module.new do
      define_method(:parse_json) do |file|
        result = super(file)
        if Thread.current[:adoption_spec_role] == :old_parse
          Thread.current[:adoption_spec_role] = nil
          parsed << true
          Timeout.timeout(5) { resume.pop }
        end
        result
      end
      private :parse_json
    end
    reader.singleton_class.prepend(hook)
  end

  context 'when an already-checked read overlaps generation adoption' do
    it 'never caches an older manifest under the newly adopted generation' do
      exercise_all_adoption_boundaries(old_value: 'sha-1', new_value: 'sha-2') do |r|
        r.manifest.fetch('git_sha')
      end
    end

    it 'never caches an older graph_analysis under the newly adopted generation' do
      exercise_all_adoption_boundaries(old_value: 'sha-1', new_value: 'sha-2') do |r|
        r.graph_analysis.fetch('sha')
      end
    end

    it 'never caches an older summary under the newly adopted generation' do
      exercise_all_adoption_boundaries(old_value: "# Summary sha-1\n", new_value: "# Summary sha-2\n", &:summary)
    end

    it 'never caches older flow_failures under the newly adopted generation' do
      exercise_all_adoption_boundaries(old_value: 'OneController#index', new_value: 'TwoController#index') do |r|
        r.flow_failures.first.fetch('entry_point')
      end
    end

    it 'never caches an older keyed _index.json bucket under the newly adopted generation' do
      exercise_all_adoption_boundaries(old_value: ['Alpha'], new_value: ['Beta']) do |r|
        r.list_units(directory: 'models').map { |entry| entry.fetch('identifier') }
      end
    end
  end

  context 'when an in-flight read parsed under the old epoch before adoption completes' do
    it 'does not memoize a skipped-file count read from the previous payload' do
      reader, gen = setup_two_payload_reader(Dir.mktmpdir('skipped-files-', root))
      parsed = Queue.new
      resume = Queue.new
      allow(Woods::IndexFile).to receive(:parse_json).and_wrap_original do |original, text, file, **options|
        report = original.call(text, file, **options)
        if Thread.current[:old_skipped_files_read] && file == 'skipped_files.json'
          parsed << report.fetch('total')
          resume.pop
        end
        report
      end

      stale = Thread.new do
        Thread.current[:old_skipped_files_read] = true
        reader.skipped_files_count
      end
      begin
        expect(Timeout.timeout(5) { parsed.pop }).to eq(1)
        gen.bump!(payload: 'payloads/two')
        reader.ensure_fresh!
        expect(reader.loaded_generation).to eq(2)
        resume << true
        expect(Timeout.timeout(5) { stale.value }).to eq(1)
        expect(described_class.new(File.dirname(gen.path)).skipped_files_count).to eq(2)
        expect(reader.skipped_files_count).to eq(2)
      ensure
        resume << true
        stale.kill unless stale.join(2)
      end
    end

    %i[manifest graph_analysis].each do |accessor|
      it "returns the old #{accessor} snapshot in flight without poisoning the adopted generation" do
        step_dir = Dir.mktmpdir("old-parse-#{accessor}-", root)
        reader, gen = setup_two_payload_reader(step_dir)
        key = accessor == :manifest ? 'git_sha' : 'sha'
        parsed = Queue.new
        resume = Queue.new
        install_parse_pause(reader, parsed, resume)

        stale_thread = Thread.new do
          Thread.current[:adoption_spec_role] = :old_parse
          reader.public_send(accessor).fetch(key)
        end

        begin
          Timeout.timeout(5) { parsed.pop }
          gen.bump!(payload: 'payloads/two')
          reader.ensure_fresh!
          resume << true

          expect(Timeout.timeout(5) { stale_thread.value }).to eq('sha-1')
          expect(reader.loaded_generation).to eq(2)
          expect(reader.public_send(accessor).fetch(key)).to eq('sha-2')
          expect(described_class.new(step_dir).public_send(accessor).fetch(key)).to eq('sha-2')
        ensure
          resume << true
          stale_thread.kill unless stale_thread.join(2)
          stale_thread.join(1)
        end
      end
    end
  end

  context 'when a reader holds a pinned generation across a publish' do
    it 'keeps pinned reads on generation N and adopts generation N+1 once unpinned' do
      step_dir = Dir.mktmpdir('pinned-control-', root)
      reader, gen = setup_two_payload_reader(step_dir)
      pinned_ready = Queue.new
      release_pin = Queue.new

      pin_thread = Thread.new do
        reader.with_pinned_generation do
          pinned_ready << true
          Timeout.timeout(5) { release_pin.pop }
          {
            manifest: reader.manifest.fetch('git_sha'),
            analysis: reader.graph_analysis.fetch('sha'),
            summary: reader.summary,
            flow: reader.flow_failures.first.fetch('entry_point'),
            models: reader.list_units(directory: 'models').map { |e| e.fetch('identifier') }
          }
        end
      end

      begin
        Timeout.timeout(5) { pinned_ready.pop }
        gen.bump!(payload: 'payloads/two')
        release_pin << true

        pinned_result = Timeout.timeout(5) { pin_thread.value }
        expect(pinned_result).to eq(
          manifest: 'sha-1',
          analysis: 'sha-1',
          summary: "# Summary sha-1\n",
          flow: 'OneController#index',
          models: ['Alpha']
        )

        expect(reader.manifest.fetch('git_sha')).to eq('sha-2')
        expect(reader.graph_analysis.fetch('sha')).to eq('sha-2')
        expect(reader.summary).to eq("# Summary sha-2\n")
        expect(reader.flow_failures.first.fetch('entry_point')).to eq('TwoController#index')
        expect(reader.list_units(directory: 'models').map { |e| e.fetch('identifier') }).to eq(['Beta'])
      ensure
        release_pin << true
        pin_thread.kill unless pin_thread.join(2)
        pin_thread.join(1)
      end
    end
  end
end

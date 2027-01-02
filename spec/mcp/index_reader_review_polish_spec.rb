# frozen_string_literal: true

require 'spec_helper'
require 'digest'
require 'fileutils'
require 'json'
require 'timeout'
require 'tmpdir'
require 'woods/generation'
require 'woods/mcp/index_reader'

RSpec.describe Woods::MCP::IndexReader do
  def build_post_unit(source_code)
    {
      'identifier' => 'Post',
      'type' => 'model',
      'file_path' => 'app/models/post.rb',
      'source_code' => source_code,
      'dependencies' => [],
      'dependents' => []
    }
  end

  def publish_unit_generation(root, payload_rel, source_code:)
    payload_dir = File.join(root, payload_rel)
    models_dir = File.join(payload_dir, 'models')
    FileUtils.mkdir_p(models_dir)

    filename = "Post_#{Digest::SHA256.hexdigest('Post')[0, 8]}.json"
    File.write(File.join(models_dir, '_index.json'),
               JSON.generate([{ 'identifier' => 'Post', 'file_path' => 'app/models/post.rb' }]))
    File.write(File.join(models_dir, filename), JSON.generate(build_post_unit(source_code)))
    File.write(File.join(payload_dir, 'manifest.json'),
               JSON.generate('total_units' => 1, 'counts' => { 'models' => 1 }))
    Woods::Generation.new(output_dir: root).bump!(payload: payload_rel)
  end

  def join_bounded_threads(threads, timeout: 5)
    threads.compact.each do |thread|
      next if thread.join(timeout)

      thread.kill
      thread.join(1)
    end
  end

  describe 'stale load_unit cache lookup across generation refresh' do
    it 'preserves the old read return value and the fresh generation cached unit object' do
      Dir.mktmpdir('woods-reader-load-unit-polish') do |root|
        publish_unit_generation(root, 'payloads/gen-1', source_code: 'class Post; VERSION = 1; end')
        reader = described_class.new(root)
        expect(reader.manifest['total_units']).to eq(1)

        filename = reader.send(:unit_filename, 'Post')
        stat_reached = Queue.new
        resume_stale = Queue.new
        stale_thread = nil

        begin
          stale_thread = Thread.new do
            reader.send(:load_unit, 'models', filename) do |_size|
              stat_reached << :reached
              Timeout.timeout(5) { resume_stale.pop }
            end
          end

          wait_for_thread_signal(stat_reached, timeout: 5, stale_thread: stale_thread)

          publish_unit_generation(root, 'payloads/gen-2', source_code: 'class Post; VERSION = 2; end')
          gen2_cached = reader.find_unit('Post')
          expect(gen2_cached['source_code']).to eq('class Post; VERSION = 2; end')

          resume_stale << :go
          raise 'stale load_unit thread did not finish' unless stale_thread.join(5)

          stale_result = stale_thread.value
          expect(stale_result['source_code']).to eq('class Post; VERSION = 1; end')

          gen2_again = reader.find_unit('Post')
          expect(gen2_again).to equal(gen2_cached)
        ensure
          resume_stale << :go
          join_bounded_threads([stale_thread])
        end
      end
    end
  end

  describe '#domain_clusters duplicate fill at cache capacity' do
    it 'reuses the first published result without evicting a warm unrelated key' do
      Dir.mktmpdir('woods-reader-domain-clusters-polish') do |root|
        DiagramIndex.write(root)
        stub_const('Woods::MCP::IndexReader::DOMAIN_CLUSTERS_CACHE_SIZE', 2)
        reader = described_class.new(root)
        warm_min_size_one = reader.domain_clusters(min_size: 1)

        mutex = Mutex.new
        entered = 0
        first_entered = Queue.new
        second_entered = Queue.new
        release_first = Queue.new
        release_second = Queue.new

        allow(Woods::GraphAnalyzer).to receive(:new).and_wrap_original do |original_new, graph, **kwargs|
          analyzer = original_new.call(graph, **kwargs)
          analyzer.define_singleton_method(:domain_clusters) do |**dc_kwargs|
            result = super(**dc_kwargs)
            if dc_kwargs[:min_size] == 2
              slot = mutex.synchronize { entered += 1 }
              if slot == 1
                first_entered << :ready
                Timeout.timeout(5) { release_first.pop }
              elsif slot == 2
                second_entered << :ready
                Timeout.timeout(5) { release_second.pop }
              end
            end
            result
          end
          analyzer
        end

        thread_a = nil
        thread_b = nil
        begin
          thread_a = Thread.new { reader.domain_clusters(min_size: 2) }
          wait_for_thread_signal(first_entered, timeout: 5, thread_a: thread_a)

          thread_b = Thread.new { reader.domain_clusters(min_size: 2) }
          wait_for_thread_signal(second_entered, timeout: 5, thread_a: thread_a, thread_b: thread_b)

          release_first << :go
          raise 'first domain_clusters thread did not finish' unless thread_a.join(5)

          first_result = thread_a.value

          release_second << :go
          raise 'second domain_clusters thread did not finish' unless thread_b.join(5)

          second_result = thread_b.value

          expect(second_result).to equal(first_result)
          expect(reader.domain_clusters(min_size: 2)).to equal(first_result)
          expect(reader.domain_clusters(min_size: 1)).to equal(warm_min_size_one)
        ensure
          release_first << :go
          release_second << :go
          join_bounded_threads([thread_a, thread_b])
        end
      end
    end

    it 'does not store a stale-epoch domain_clusters computation after reload!' do
      Dir.mktmpdir('woods-reader-domain-clusters-epoch') do |root|
        DiagramIndex.write(root)
        reader = described_class.new(root)
        expect(reader.manifest['total_units']).to be_positive

        entered = Queue.new
        release = Queue.new
        computations = 0
        mutex = Mutex.new

        allow(Woods::GraphAnalyzer).to receive(:new).and_wrap_original do |original_new, graph, **kwargs|
          analyzer = original_new.call(graph, **kwargs)
          analyzer.define_singleton_method(:domain_clusters) do |**dc_kwargs|
            result = super(**dc_kwargs)
            count = mutex.synchronize { computations += 1 }
            if count == 1
              entered << :ready
              Timeout.timeout(5) { release.pop }
            end
            result
          end
          analyzer
        end

        stale_thread = nil
        begin
          stale_thread = Thread.new { reader.domain_clusters(min_size: 2) }
          wait_for_thread_signal(entered, timeout: 5, stale_thread: stale_thread)

          reader.reload!

          release << :go
          raise 'stale domain_clusters thread did not finish' unless stale_thread.join(5)

          stale_result = stale_thread.value
          fresh_result = reader.domain_clusters(min_size: 2)

          expect(fresh_result).to eq(stale_result)
          expect(fresh_result).not_to equal(stale_result)
          expect(computations).to eq(2)
        ensure
          release << :go
          join_bounded_threads([stale_thread])
        end
      end
    end
  end

  describe 'generation-scoped memoization controls' do
    it 'caches nil results without re-reading disk on subsequent calls' do
      Dir.mktmpdir('woods-reader-memo-nil') do |root|
        DiagramIndex.write(root)
        reader = described_class.new(root)

        allow(Woods::IndexFile).to receive(:read_if_present).and_call_original

        expect(reader.summary).to be_nil
        expect(reader.summary).to be_nil
        expect(Woods::IndexFile).to have_received(:read_if_present).with(anything, 'SUMMARY.md').once
      end
    end

    it 'caches false results without recomputing' do
      Dir.mktmpdir('woods-reader-memo-false') do |root|
        DiagramIndex.write(root)
        reader = described_class.new(root)
        calls = 0

        first = reader.send(:fetch_cached, :boolean_flag) do
          calls += 1
          false
        end
        second = reader.send(:fetch_cached, :boolean_flag) do
          calls += 1
          true
        end

        expect(first).to be(false)
        expect(second).to be(false)
        expect(calls).to eq(1)
      end
    end

    it 'retries after an exception instead of caching the failure' do
      Dir.mktmpdir('woods-reader-memo-retry') do |root|
        DiagramIndex.write(root)
        reader = described_class.new(root)
        calls = 0

        expect do
          reader.send(:fetch_cached, :transient_failure) do
            calls += 1
            raise IOError, 'transient read error'
          end
        end.to raise_error(IOError, /transient read error/)

        recovered = reader.send(:fetch_cached, :transient_failure) do
          calls += 1
          'recovered'
        end
        cached = reader.send(:fetch_cached, :transient_failure) do
          calls += 1
          'unexpected'
        end

        expect(recovered).to eq('recovered')
        expect(cached).to eq('recovered')
        expect(calls).to eq(2)
      end
    end

    it 'does not store a stale-epoch memoized value across reload!' do
      Dir.mktmpdir('woods-reader-memo-epoch') do |root|
        DiagramIndex.write(root)
        reader = described_class.new(root)
        entered = Queue.new
        release = Queue.new
        stale_thread = nil

        begin
          stale_thread = Thread.new do
            reader.send(:fetch_cached, :epoch_key) do
              entered << :ready
              Timeout.timeout(5) { release.pop }
              :stale
            end
          end

          wait_for_thread_signal(entered, timeout: 5, stale_thread: stale_thread)
          reader.reload!

          release << :go
          raise 'stale memo thread did not finish' unless stale_thread.join(5)

          expect(stale_thread.value).to eq(:stale)
          expect(reader.send(:fetch_cached, :epoch_key) { :fresh }).to eq(:fresh)
        ensure
          release << :go
          join_bounded_threads([stale_thread])
        end
      end
    end
  end
end

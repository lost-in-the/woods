# frozen_string_literal: true

require 'spec_helper'
require 'mcp'
require 'fileutils'
require 'json'
require 'open3'
require 'rbconfig'
require 'timeout'
require 'tmpdir'
require 'woods/version'

# Integration specs for the MCP CLI entry points. These shell out to the
# real executables rather than invoking Ruby classes directly — the point
# is to verify the boundary between the shell wrapper, the Ruby process,
# and the filesystem.
#
# These specs cover the wrapper's validation and protocol environment behavior.
# The Ruby binary (exe/woods-mcp) is exercised here as a boot-smoke test: we
# spawn it against a fixture, then verify it produced no boot-time errors.
RSpec.describe 'MCP CLI integration' do
  # Subprocess output arrives in the locale's default external encoding.
  # Under a POSIX/C locale (common in containers and CI) that's US-ASCII,
  # and the server's boot log contains UTF-8 punctuation — matching a
  # Regexp against it would raise ArgumentError. Normalize before matching.
  def utf8(output)
    output.force_encoding(Encoding::UTF_8).scrub
  end

  let(:gem_root) { File.expand_path('../..', __dir__) }
  let(:wrapper) { File.join(gem_root, 'exe/woods-mcp-start') }
  let(:ruby_bin) { File.join(gem_root, 'exe/woods-mcp') }
  let(:fixture_dir) { File.expand_path('../fixtures/woods', __dir__) }

  def ruby_cmd(*args)
    [RbConfig.ruby, '-rbundler/setup', ruby_bin, *args]
  end

  def probe_stdio_boot(env, *command)
    request = JSON.generate(jsonrpc: '2.0', id: 1, method: 'initialize',
                            params: { protocolVersion: '2025-06-18', capabilities: {},
                                      clientInfo: { name: 'cli-probe', version: '1' } })
    Open3.popen3(env, *command) do |stdin, stdout, stderr, wait|
      errors = Thread.new { stderr.read }
      stdin.puts(request)
      stdin.close
      response = Timeout.timeout(30) { stdout.gets }
      raise Timeout::Error, 'MCP boot probe did not exit within 15 seconds' unless wait.join(15)

      [response, utf8(errors.value), wait.value]
    ensure
      stop_stdio_process(wait) if wait.alive?
      errors&.join(5)
    end
  end

  def stop_stdio_process(wait)
    Process.kill('TERM', wait.pid)
    return if wait.join(5)

    Process.kill('KILL', wait.pid)
    wait.join
  rescue Errno::ESRCH
    wait.join
  end

  describe 'boot probe shutdown' do
    def guard_probe_result(thread, child)
      allow(thread).to receive(:value).and_wrap_original do |value|
        raise 'probe tried to collect results from a live child' if child.alive?

        value.call
      end
    end

    it 'raises on exit timeout and reaps a child that ignores TERM' do
      command = <<~RUBY
        trap('TERM', 'IGNORE')
        STDIN.gets
        STDOUT.sync = true
        puts '{"jsonrpc":"2.0","id":1,"result":{}}'
        sleep
      RUBY
      pipes = nil
      child = nil
      reaped = nil
      reader = nil
      allow(Open3).to receive(:popen3).and_wrap_original do |popen3, *args, &probe|
        popen3.call(*args) do |stdin, stdout, stderr, wait|
          pipes = [stdin, stdout, stderr]
          child = wait
          allow(wait).to receive(:join).and_call_original
          allow(wait).to receive(:join).with(15).and_return(nil)
          allow(wait).to receive(:join).with(5).and_return(nil)
          # Guard both blocking result reads without running either deadline.
          guard_probe_result(wait, wait)
          allow(Thread).to receive(:new).and_wrap_original do |spawn, *thread_args, &body|
            spawn.call(*thread_args, &body).tap do |thread|
              unless reader
                reader = thread # The probe starts its stderr reader before waiting for the response.
                guard_probe_result(reader, wait)
              end
            end
          end
          probe.call(stdin, stdout, stderr, wait)
        ensure
          reaped = !wait.alive?
          # Keep this spec safe even if the probe stops cleaning up.
          begin
            Process.kill('KILL', wait.pid) unless reaped
          rescue Errno::ESRCH
            # The probe already signaled the child; Open3 will reap it.
          end
        end
      end

      expect { probe_stdio_boot({}, RbConfig.ruby, '-e', command) }
        .to raise_error(Timeout::Error, 'MCP boot probe did not exit within 15 seconds')
      expect(reaped).to be(true)
      expect(child.value.termsig).to eq(Signal.list.fetch('KILL'))
      expect(reader.alive?).to be(false)
      expect(pipes).to all(be_closed)
    end

    it 'returns the response, stderr, and status when the child exits' do
      command = <<~RUBY
        STDIN.gets
        puts '{"jsonrpc":"2.0","id":1,"result":{}}'
        warn 'fixture diagnostic'
      RUBY
      response, errors, status = probe_stdio_boot({}, RbConfig.ruby, '-e', command)

      expect(JSON.parse(response)).to include('id' => 1, 'result' => {})
      expect(errors).to eq("fixture diagnostic\n")
      expect(status).to be_success
    end
  end

  describe 'initialization guidance over stdio' do
    def stdio_requests(requests, index_dir)
      env = { 'BUNDLE_GEMFILE' => File.join(gem_root, 'Gemfile'), 'MCP_PROTOCOL_VERSION' => nil,
              'WOODS_REQUIRE_INDEX' => nil, 'OPENAI_API_KEY' => nil,
              'OLLAMA_BASE_URL' => 'http://127.0.0.1:0' }
      Open3.popen3(env, *ruby_cmd(index_dir)) do |stdin, stdout, stderr, wait|
        output = Thread.new { stdout.read }
        errors = Thread.new { stderr.read }
        requests.each { |request| stdin.puts(JSON.generate(request)) }
        stdin.close
        raise 'MCP initialization did not finish within 30 seconds' unless wait.join(30)

        [output.value, errors.value, wait.value]
      ensure
        stop_stdio_process(wait) if wait.alive?
        output&.join(5)
        errors&.join(5)
      end
    end

    def initialize_over_stdio(request, index_dir)
      stdio_requests([request], index_dir)
    end

    %w[2025-06-18 2024-11-05].each do |version|
      it "negotiates #{version} through the packaged executable" do
        request = { jsonrpc: '2.0', id: 1, method: 'initialize',
                    params: { protocolVersion: version, capabilities: {},
                              clientInfo: { name: 'guidance-cli', version: '1' } } }
        output, errors, status = Dir.mktmpdir('woods-guidance-cli') do |index_dir|
          FileUtils.cp_r(File.join(fixture_dir, '.'), index_dir)
          expect(File.exist?(File.join(index_dir, 'woods.json'))).to be(false)
          initialize_over_stdio(request, index_dir)
        end
        expect(status.success?).to be(true), utf8(errors)
        result = JSON.parse(output).fetch('result')
        expect(result['protocolVersion']).to eq(version)
        if version == '2024-11-05'
          expect(result).not_to have_key('instructions')
        else
          expect(result.fetch('instructions')).to include('Start with woods_status')
          expect(result.fetch('instructions')).to include('structural readiness alone is insufficient')
        end
      end
    end
    it 'returns traversal data through the default packaged renderer without a format argument' do
      meta = {
        'io.modelcontextprotocol/protocolVersion' => '2026-07-28',
        'io.modelcontextprotocol/clientInfo' => { name: 'traversal-data-cli', version: '1' },
        'io.modelcontextprotocol/clientCapabilities' => {}
      }
      cases = [
        ['dependencies', 'Comment', 1], ['dependencies', 'Comment', 1000],
        ['dependents', 'Post', 1], ['dependents', 'Post', 1000]
      ]
      requests = [{ jsonrpc: '2.0', id: 1, method: 'tools/list', params: { _meta: meta } }]
      cases.each_with_index do |(name, identifier, max_nodes), index|
        arguments = { identifier: identifier, max_nodes: max_nodes, explain: true, limit: 1 }
        requests << { jsonrpc: '2.0', id: index + 2, method: 'tools/call',
                      params: { name: name, arguments: arguments, _meta: meta } }
      end
      output, errors, status = stdio_requests(requests, fixture_dir)
      expect(status.success?).to be(true), utf8(errors)
      responses = utf8(output).lines.map { |line| JSON.parse(line) }
                              .to_h { |msg| [msg.fetch('id'), msg.fetch('result')] }
      tools = responses.fetch(1).fetch('tools')
      expect(tools.size).to eq(16)
      cases.each_with_index do |(name, identifier, max_nodes), index|
        tool = tools.find { |entry| entry['name'] == name }
        expect(tool.fetch('inputSchema').fetch('properties')).not_to have_key('format')
        schema = MCP::Tool::OutputSchema.new(tool.fetch('outputSchema'))
        result = responses.fetch(index + 2)
        expect(result['isError']).to be(false)
        data = result.fetch('structuredContent').fetch('data')
        expect(data.fetch('total_is_exact')).to eq(max_nodes != 1)
        expect(data.fetch('graph_coverage')).to include('scope' => 'published_relationships')
        expect(data.fetch('nodes').keys).to eq([identifier])
        if max_nodes == 1
          expect(data).to include('partial' => true, 'partial_reason' => 'node_budget')
        else
          expect(data).to include('nodes_total' => name == 'dependencies' ? 2 : 3, 'nodes_truncated' => true)
        end
        expect(data).to have_key('explanation')
        expect(result.dig('structuredContent', 'text')).to eq(result.dig('content', 0, 'text'))
        expect { schema.validate_result(result.fetch('structuredContent')) }.not_to raise_error
      end
    end

    it 'returns traversal explanation evidence over the packaged stdio boundary' do
      meta = {
        'io.modelcontextprotocol/protocolVersion' => '2026-07-28',
        'io.modelcontextprotocol/clientInfo' => { name: 'traversal-cli', version: '1' },
        'io.modelcontextprotocol/clientCapabilities' => {}
      }
      request = { jsonrpc: '2.0', id: 1, method: 'tools/call',
                  params: { name: 'dependencies', arguments: { identifier: 'Comment', explain: true }, _meta: meta } }
      output, errors, status = Dir.mktmpdir('woods-traversal-cli') do |index_dir|
        FileUtils.cp_r(File.join(fixture_dir, '.'), index_dir)
        initialize_over_stdio(request, index_dir)
      end
      expect(status.success?).to be(true), utf8(errors)
      result = JSON.parse(output).fetch('result')
      expect(result['isError']).to be(false)
      text = result.fetch('content').first.fetch('text')
      expect(text).to include('Comment (model) -> Post (model)', 'via=unknown',
                              'Post: direct; parent=Comment; edge=e0')
    end
  end

  # ── exe/woods-mcp-start wrapper ──────────────────────────────────

  describe 'woods-mcp-start wrapper' do
    it 'exits non-zero with a usage message when no index directory is given' do
      # Make sure no env override is present during this run.
      _out, err, status = Open3.capture3({ 'WOODS_DIR' => nil, 'WOODS_OUTPUT' => nil }, wrapper)

      expect(status.exitstatus).to eq(1)
      expect(utf8(err)).to match(/No index directory specified/i)
      expect(utf8(err)).to match(/Usage:/)
    end

    it 'exits non-zero with a clear message when the index directory does not exist' do
      _out, err, status = Open3.capture3(wrapper, '/definitely/not/a/real/woods/dir')

      expect(status.exitstatus).to eq(1)
      expect(utf8(err)).to match(/does not exist/i)
      expect(utf8(err)).to match(/bundle exec rake woods:extract/)
    end

    it 'exits non-zero when the directory is missing manifest.json' do
      Dir.mktmpdir do |empty_dir|
        _out, err, status = Open3.capture3(wrapper, empty_dir)

        expect(status.exitstatus).to eq(1)
        expect(utf8(err)).to match(/Could not resolve a published Woods index/)
        expect(utf8(err)).to match(/bundle exec rake woods:extract/)
      end
    end

    # A payload-born index has no manifest.json at the root — it lives under
    # the directory generation.json's `payload` pointer names. The pre-flight
    # check must follow that pointer (mirroring Woods::Generation#payload_dir
    # / Bootstrapper.manifest_present?) rather than reject a perfectly valid,
    # freshly-extracted index.
    it 'passes preflight for a payload-born index with no manifest.json at the root' do
      Dir.mktmpdir do |dir|
        payload_dir = File.join(dir, 'payloads', 'gen-1')
        FileUtils.mkdir_p(payload_dir)
        FileUtils.touch(File.join(payload_dir, 'manifest.json'))
        File.write(File.join(dir, 'generation.json'),
                   JSON.generate('number' => 1, 'token' => 'abc', 'payload' => 'payloads/gen-1'))

        response, error_output, status = probe_stdio_boot({}, wrapper, dir)

        expect(status).to be_success, error_output
        expect(JSON.parse(response).dig('result', 'serverInfo', 'name')).to eq('woods')
        expect(error_output).not_to match(/Could not resolve a published Woods index/)
      end
    end

    it 'still rejects a directory with neither a root manifest nor a resolvable payload manifest' do
      Dir.mktmpdir do |dir|
        File.write(File.join(dir, 'generation.json'),
                   JSON.generate('number' => 1, 'token' => 'abc', 'payload' => 'payloads/gen-1'))

        _out, err, status = Open3.capture3(wrapper, dir)

        expect(status.exitstatus).to eq(1)
        expect(utf8(err)).to match(/Could not resolve a published Woods index/)
      end
    end

    # The wrapper used to default MCP_PROTOCOL_VERSION to 2024-11-05. The mcp
    # gem's server is dual-era — it answers `initialize` for legacy clients and
    # serves per-request metadata for modern ones — and pinning is the single
    # action that collapses it to one era, so the unpinned server is the more
    # compatible one. A regression here is silent: everything still works, just
    # four protocol revisions behind.
    describe 'protocol version handling' do
      def boot_wrapper(env)
        response, error_output, status = probe_stdio_boot(env, wrapper, fixture_dir)
        expect(status).to be_success, error_output
        expect(JSON.parse(response)).to have_key('result')
        error_output
      end

      it 'leaves protocol negotiation unpinned by default' do
        expect(boot_wrapper('MCP_PROTOCOL_VERSION' => nil)).not_to include('Pinning MCP protocol version')
      end

      it 'passes through MCP_PROTOCOL_VERSION when the operator sets one' do
        output = boot_wrapper('MCP_PROTOCOL_VERSION' => '2025-11-25')

        expect(output).to include('Pinning MCP protocol version to 2025-11-25')
      end
    end
  end

  # ── exe/woods-mcp (Ruby entry point) ─────────────────────────────

  describe 'woods-mcp Ruby binary' do
    it 'pins only the protocol version on the built server configuration' do
      # encoding: pinned so the multibyte executable source scans under LANG=C
      source = File.read(ruby_bin, encoding: Encoding::UTF_8)

      expect(source).to include("server.configuration.protocol_version = ENV['MCP_PROTOCOL_VERSION']")
      expect(source).not_to match(/server\.configuration\s*=/)
    end

    # Booting the binary means requiring the whole gem + Server.build. If
    # anything raises during require/boot, stderr will contain a backtrace.
    # We give the subprocess a short window, kill it, then inspect stderr.
    def boot_with_fixture(env = {})
      env = { 'BUNDLE_GEMFILE' => File.join(gem_root, 'Gemfile') }.merge(env)
      response, stderr_output, status = probe_stdio_boot(env, *ruby_cmd(fixture_dir))
      expect(status).to be_success, stderr_output
      expect(JSON.parse(response)).to have_key('result')
      stderr_output
    end

    it 'boots against the fixture without raising a Ruby error' do
      stderr_output = boot_with_fixture

      # No Ruby error signatures on stderr.
      expect(stderr_output).not_to include("can't load such file")
      expect(stderr_output).not_to include('NoMethodError')
      expect(stderr_output).not_to include('uncaught throw')
      expect(stderr_output).not_to match(/from .+\.rb:\d+:in/) # backtrace frame
    end

    # #138: extract-only host (manifest.json present, no woods.json, no provider)
    # must boot into pattern/structural mode by default — NOT fail-fast with
    # MissingArtifact — and with no WOODS_REQUIRE_INDEX / WOODS_ALLOW_AUTODETECT
    # set. We confirm the process is still alive after boot (it entered the stdio
    # transport) rather than having exited 2.
    it 'boots in pattern-only mode for an extract-only dir with no woods.json' do
      Dir.mktmpdir do |dir|
        FileUtils.touch(File.join(dir, 'manifest.json'))
        env = {
          'BUNDLE_GEMFILE' => File.join(gem_root, 'Gemfile'),
          'WOODS_REQUIRE_INDEX' => nil,
          'WOODS_ALLOW_AUTODETECT' => nil,
          'OPENAI_API_KEY' => nil,
          # Dead port so autodetect can't wire a real Ollama provider.
          'OLLAMA_BASE_URL' => 'http://127.0.0.1:19999'
        }
        response, err, status = probe_stdio_boot(env, *ruby_cmd(dir))

        expect(status).to be_success, err
        expect(JSON.parse(response)).to have_key('result')
        expect(err).not_to include('MissingArtifact')
      end
    end

    it 'exits non-zero when pointed at a missing index directory' do
      env = { 'BUNDLE_GEMFILE' => File.join(gem_root, 'Gemfile') }
      _out, err, status = Open3.capture3(env, *ruby_cmd('/no/such/path'))

      expect(status.exitstatus).to eq(1)
      expect(utf8(err)).to match(/Index directory does not exist/i)
    end

    it 'exits non-zero when the directory is missing manifest.json' do
      Dir.mktmpdir do |empty_dir|
        env = { 'BUNDLE_GEMFILE' => File.join(gem_root, 'Gemfile') }
        _out, err, status = Open3.capture3(env, *ruby_cmd(empty_dir))

        expect(status.exitstatus).to eq(1)
        expect(utf8(err)).to match(/Could not resolve a published Woods index/)
      end
    end

    # ── BootstrapError rescue — typed exception surface ────────────
    # When build_retriever raises a typed BootstrapError, the
    # top-level rescue in exe/woods-mcp must print the class name
    # (grep-friendly for operators), the message, and exit with a
    # distinct nonzero code (2) so ops tooling can distinguish "bad
    # config" from "missing directory" (exit 1).
    describe 'BootstrapError handling' do
      it 'exits 2 with MissingArtifact class name when woods.json is absent under WOODS_REQUIRE_INDEX=1' do
        Dir.mktmpdir do |dir|
          FileUtils.touch(File.join(dir, 'manifest.json')) # pass the dir-exists check
          env = {
            'BUNDLE_GEMFILE' => File.join(gem_root, 'Gemfile'),
            # Extract-only would boot in pattern-only mode by default (#138);
            # the strict flag opts back into fail-closed behaviour.
            'WOODS_REQUIRE_INDEX' => '1',
            'OPENAI_API_KEY' => nil,
            # Point Ollama at a dead port so the autodetect path — if it
            # somehow fires — won't accidentally find a running local
            # Ollama and obscure the test.
            'OLLAMA_BASE_URL' => 'http://127.0.0.1:19999'
          }

          # The fixture has a manifest, so resolve_index_dir passes;
          # build_retriever runs and hits MissingArtifact because there's
          # no woods.json and strict mode is requested.
          _out, err, status = Open3.capture3(env, *ruby_cmd(dir))

          expect(status.exitstatus).to eq(2)
          expect(utf8(err)).to match(/MissingArtifact/)
          expect(utf8(err)).to match(/WOODS_REQUIRE_INDEX/)
        end
      end

      # M9: an empty-but-set OPENAI_API_KEY is not a credential. Before the
      # blank-key guard, autodetect wired :openai with api_key: "" (skipping
      # the Ollama probe a missing key gets), Builder raised a raw
      # Woods::ConfigurationError, and the top-level rescue — keyed on
      # BootstrapError only — let it escape as a backtrace crash. The key
      # must behave as absent: pattern-only boot, no crash.
      it 'boots pattern-only when OPENAI_API_KEY is set to an empty string' do
        Dir.mktmpdir do |dir|
          FileUtils.touch(File.join(dir, 'manifest.json'))
          env = {
            'BUNDLE_GEMFILE' => File.join(gem_root, 'Gemfile'),
            'OPENAI_API_KEY' => '',
            'OLLAMA_BASE_URL' => 'http://127.0.0.1:19999'
          }
          response, err, status = probe_stdio_boot(env, *ruby_cmd(dir))

          expect(status).to be_success, err
          expect(JSON.parse(response)).to have_key('result')
          expect(err).not_to include('ConfigurationError')
          expect(err).not_to match(/from .+\.rb:\d+:in/) # backtrace frame
        end
      end

      it 'exits 2 with one BootstrapError line when a pgvector index cannot open its database connection' do
        Dir.mktmpdir do |dir|
          FileUtils.cp(File.join(fixture_dir, 'manifest.json'), File.join(dir, 'manifest.json'))
          File.write(File.join(dir, 'woods.json'), JSON.generate(
                                                     schema_version: 1, gem_version: Woods::VERSION,
                                                     created_at: '2026-11-16T00:00:00Z',
                                                     embedding_provider: { class: 'Woods::Embedding::Provider::Fake',
                                                                           model: 'cli', dimension: 8 },
                                                     stores: { vector_store: 'pgvector', metadata_store: 'in_memory',
                                                               graph_store: 'in_memory' },
                                                     store_options: { vector_store: { dimensions: 8 } }
                                                   ))
          env = {
            'BUNDLE_GEMFILE' => File.join(gem_root, 'Gemfile'),
            'WOODS_PG_URL' => 'postgres://u-fakesecretmarker:pw-fakesecretmarker@127.0.0.1:1/d-fakesecretmarker',
            'OPENAI_API_KEY' => nil
          }

          _out, err, status = Open3.capture3(env, *ruby_cmd(dir))
          err = utf8(err)

          expect(status.exitstatus).to eq(2)
          expect(err).to match(/^\[woods-mcp\] BootstrapError: pgvector index could not open a database connection/)
          expect(err).to include('details: {')
          expect(err).not_to include('fakesecretmarker')
          expect(err).not_to match(/from .+\.rb:\d+:in/) # backtrace frame
        end
      end

      it 'exits 2 with one LoadError diagnostic line on stderr when a dependency is missing' do
        Dir.mktmpdir do |empty_gems|
          env = { 'GEM_HOME' => empty_gems, 'GEM_PATH' => empty_gems, 'RUBYLIB' => nil }

          out, err, status = Bundler.with_unbundled_env do
            Open3.capture3(env, RbConfig.ruby, ruby_bin, fixture_dir)
          end
          err = utf8(err)

          expect(status.exitstatus).to eq(2)
          expect(out).to eq('')
          expect(err).to match(/^\[woods-mcp\] LoadError: cannot load such file -- /)
          expect(err).to include("woods=#{Woods::VERSION}", "root=#{gem_root}", "ruby=#{RbConfig.ruby}")
          expect(err).not_to match(/from .+\.rb:\d+:in/)
        end
      end
    end
  end
end

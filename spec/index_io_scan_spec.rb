# frozen_string_literal: true

require 'spec_helper'

# Every read of, append to, open of or write to a file below an index
# directory goes through the guarded primitives (Woods::IndexFile, the
# reader's unit reads, AtomicFile.write). This scan fails when a file in lib/
# or exe/ gains a bare File/IO/AtomicFile.read/SQLite open the allowlist
# below does not account for, and when an allowed file's count changes, so
# a new call has to be read and either converted or listed with its reason.
#
# A qualified call (Woods::AtomicFile.read, ::SQLite3::Database.new) counts.
# Not scanned: Pathname#read/#binread and IO#read on a handle another call
# opened; the opening call is what this scan judges.
RSpec.describe 'Bare file I/O in lib/ and exe/' do
  root = File.expand_path('..', __dir__)
  calls = %w[AtomicFile\.read File\.read File\.binread File\.readlines File\.foreach File\.open File\.new
             File\.write File\.binwrite IO\.read IO\.binread IO\.readlines IO\.foreach IO\.write IO\.binwrite
             IO\.sysopen IO\.copy_stream SQLite3::Database\.new JSON\.load_file]
  pattern = /(?<!\w)(?:#{calls.join('|')})\(/

  reasons = {
    atomic: 'AtomicFile itself: EXCL temp files, fsync opens, and its read for files outside an index',
    checkout: "the checkout's git files, not a Woods index",
    excl: 'created CREAT|EXCL, which never opens through an existing link',
    fsync: 'an fsync open of a directory; no content is read',
    host: 'a feedback or audit log outside every index directory, opened as given (IndexFile.host_index_path)',
    nofollow: 'opened NOFOLLOW and judged by its own descriptor',
    operator: 'an operator-supplied path outside the index',
    outside: 'client configuration outside the index, opened NOFOLLOW',
    primitive: 'the guarded primitive itself',
    proc: '/proc, not an index',
    repo: 'files of the gem repository, not an index',
    source: 'application or gem source, not the index',
    sqlite: 'a SQLite database, opened after IndexFile.regular_file? checks it and its journals',
    units: "the reader's own unit reads (see index_read_guards_agree_spec)",
    user_cache: "the user's update-check cache, not the index",
    vault: 'an export vault outside the index; below it, its directories are judged and notes read through IndexFile'
  }.freeze

  # file => [count of bare calls, why none of them reads or writes an index path unguarded]
  allowed = {
    'lib/generators/woods/install_generator.rb' => [1, :outside],
    'lib/generators/woods/mcp_configuration.rb' => [2, :outside],
    'lib/tasks/release.rake' => [2, :repo],
    'lib/tasks/woods.rake' => [7, :repo],
    'lib/woods/agent_configuration/applier.rb' => [1, :outside],
    'lib/woods/agent_configuration/cli.rb' => [1, :outside],
    'lib/woods/agent_configuration/document.rb' => [1, :outside],
    'lib/woods/agent_configuration/entry_form.rb' => [1, :nofollow],
    'lib/woods/atomic_file.rb' => [7, :atomic],
    'lib/woods/coordination/liveness.rb' => [1, :proc],
    'lib/woods/coordination/pipeline_lock.rb' => [1, :excl],
    'lib/woods/evaluation/ablation_report_writer.rb' => [1, :operator],
    'lib/woods/evaluation/ablation_task_set.rb' => [1, :operator],
    'lib/woods/evaluation/ablation_timed_executor.rb' => [1, :proc],
    'lib/woods/evaluation/baseline.rb' => [1, :operator],
    'lib/woods/evaluation/query_set.rb' => [2, :operator],
    'lib/woods/evaluation/report_generator.rb' => [1, :operator],
    'lib/woods/extraction/git_capture.rb' => [1, :checkout],
    'lib/woods/extractor.rb' => [1, :sqlite],
    'lib/woods/extractors/config_file_extractor.rb' => [1, :source],
    'lib/woods/extractors/lib_extractor.rb' => [1, :source],
    'lib/woods/extractors/test_support_catalog.rb' => [1, :source],
    'lib/woods/feedback/store.rb' => [1, :host],
    'lib/woods/gem_mapper.rb' => [1, :source],
    'lib/woods/git_ignore_inputs.rb' => [2, :checkout],
    'lib/woods/hooks/context_event.rb' => [1, :source],
    'lib/woods/hooks/context_state.rb' => [1, :nofollow],
    'lib/woods/impact/store.rb' => [2, :nofollow],
    'lib/woods/index_file.rb' => [1, :primitive],
    'lib/woods/index_file/files.rb' => [1, :primitive],
    'lib/woods/index_file/host_paths.rb' => [1, :host],
    'lib/woods/mcp/bootstrapper.rb' => [1, :sqlite],
    'lib/woods/mcp/index_reader.rb' => [2, :units],
    'lib/woods/mcp/index_wait.rb' => [1, :nofollow],
    'lib/woods/mcp/served_identity.rb' => [2, :checkout],
    'lib/woods/mcp/tasks/store.rb' => [3, :proc],
    'lib/woods/obsidian/destination_plan.rb' => [1, :vault],
    'lib/woods/obsidian/vault_exporter.rb' => [1, :vault],
    'lib/woods/release/fragments.rb' => [1, :repo],
    'lib/woods/release/notes.rb' => [2, :repo],
    'lib/woods/release/preflight.rb' => [1, :repo],
    'lib/woods/release/preparer.rb' => [3, :repo],
    'lib/woods/render_scope.rb' => [1, :source],
    'lib/woods/ruby_analyzer.rb' => [1, :source],
    'lib/woods/session_tracer/file_store.rb' => [1, :fsync],
    'lib/woods/source_file.rb' => [2, :source],
    'lib/woods/source_inputs/handoff.rb' => [1, :nofollow],
    'lib/woods/source_inputs/private_key.rb' => [2, :nofollow],
    'lib/woods/source_inputs/scanner.rb' => [1, :source],
    'lib/woods/source_inputs/stable_reader.rb' => [1, :source],
    'lib/woods/source_inputs/status.rb' => [1, :nofollow],
    'lib/woods/source_line_map.rb' => [1, :source],
    'lib/woods/source_references/cache.rb' => [1, :nofollow],
    'lib/woods/source_size.rb' => [1, :source],
    'lib/woods/storage/metadata_store.rb' => [1, :sqlite],
    'lib/woods/update_check.rb' => [1, :user_cache],
    'lib/woods/watch/boot_snapshot.rb' => [1, :source],
    'lib/woods/watch/catch_up.rb' => [1, :nofollow],
    'lib/woods/watch/claim_lease.rb' => [2, :nofollow],
    'lib/woods/watch/daemon.rb' => [1, :excl],
    'lib/woods/watch/supervisor.rb' => [1, :nofollow],
    'lib/woods/worktree_seed.rb' => [1, :excl]
  }.freeze

  found = (Dir[File.join(root, 'lib/**/*.{rb,rake}')] + Dir[File.join(root, 'exe/*')]).sort.to_h do |path|
    count = File.foreach(path).sum do |line|
      line.lstrip.start_with?('#') ? 0 : line.scan(pattern).size
    end
    [path.delete_prefix("#{root}/"), count]
  end
  found = found.reject { |_path, count| count.zero? }

  it 'finds only the bare calls the allowlist accounts for' do
    expect(found).to eq(allowed.transform_values(&:first))
  end

  it 'gives every allowlisted file a known reason' do
    expect(allowed.values.map(&:last) - reasons.keys).to eq([])
  end
end

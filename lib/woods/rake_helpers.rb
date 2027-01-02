# frozen_string_literal: true

require 'woods/atomic_file'
require 'woods/change_set'
require 'woods/generation'
require 'woods/git_command'
require 'woods/index_file'

module Woods
  # Shared rake implementation, kept off the host application's Object.
  module RakeHelpers # rubocop:disable Metrics/ModuleLength -- existing task helpers grouped without changing behavior
    # The range `woods:incremental` diffs outside CI: the last commit plus
    # the working tree.
    WOODS_DEFAULT_INCREMENTAL_RANGE = 'HEAD~1'

    module_function

    # @return [Float, nil] blank values leave the raw task resident
    def woods_watch_idle_timeout
      value = ENV['WOODS_WATCH_IDLE_TIMEOUT'].to_s.strip
      return if value.empty?

      Float(value)
    rescue ArgumentError, TypeError
      raise ArgumentError, 'WOODS_WATCH_IDLE_TIMEOUT must be a number of seconds or blank'
    end

    # ── Multi-instance helpers (#164 phase 4) ────────────────────────────────
    #
    # Worktrees are disjoint by construction (each has its own Rails.root and
    # its own output dir), so these only ever mediate writers against the *same*
    # index: a manual rake run, a hook-triggered sync, and the watch daemon.

    # Run a block holding the extraction lock, waiting for another writer to
    # finish.
    #
    # This used to proceed *without* the lock after 30s, on the reasoning that a
    # daemon cycle is milliseconds so a longer wait meant something unusual. That
    # reasoning was wrong in the case that matters: a cycle includes a
    # storm-triggered `extract_all`, which on a large host app runs for minutes.
    # Proceeding then means two writers load `dependency_graph.json`, mutate
    # divergent copies, and the last one silently discards the other's work — then
    # bumps the generation, marking the clobbered graph fresh. Per-file atomic
    # writes do not help, because the file *set* is not atomic.
    #
    # So the wait is now generous and the failure explicit. `WOODS_LOCK_WAIT`
    # overrides it; exceeding it exits non-zero rather than corrupting the index,
    # which is the outcome a CI job or a developer can actually act on.
    # Fail the task when a run reported per-item errors (INF-4 / EXP-4).
    #
    # A printed-but-green run is invisible in the CI/cron pipelines these tasks
    # target: a revoked API key, a full vector store, or a 401 on every page
    # prints `Errors: N` and the job stays green while the index or the export
    # target rots. `woods:unblocked_sync` and `woods:obsidian` already exit 1 on
    # the same shape, and #270 fixed it for the extraction family; the embedding
    # and Notion tasks carry identical CI exposure.
    #
    # Partial progress is deliberately *not* a carve-out here. The unblocked
    # exporter has one (budget exhaustion with progress is the expected
    # cold-start shape and converges on the next run); an embedding or Notion
    # error is a genuine failure per unit and does not self-heal, so any
    # non-zero count fails.
    #
    # @param errors [Integer, Array, nil] the run's error count or error list
    # @return [void]
    def woods_exit_on_reported_errors(errors)
      # The embed indexer reports a count; the exporters report a list.
      # (`Integer#size` exists and answers 8, so this must branch on the type.)
      count = errors.is_a?(Numeric) ? errors.to_i : Array(errors).size
      return if count.zero?

      puts
      puts 'Run completed with errors — failing so CI surfaces it.'
      exit 1
    end

    # Run +block+ for an embedding task, ending the task with one operator
    # line (exit 1, no backtrace) when the index read refuses a file in the
    # index directory ({Woods::IndexFile}). The run has promoted nothing by
    # then: the refusal comes from reading the previous dump.
    #
    # A NoMethodError, TypeError or KeyError raised in Woods' own code ends
    # the task the same way: an index file whose inner shape is wrong (a
    # string where an object belongs) makes Woods call a method the value
    # lacks, and before Ruby 3.3 that error's message quotes the value. The
    # line names the class and the Woods source line instead. An error raised
    # anywhere else (the task's own code, the application) and any error under
    # rake --trace propagates as it is.
    #
    # @param task [String] the task name, for the message
    # @return [Object] the block's value
    def woods_abort_on_refused_index_file(task)
      yield
    rescue Woods::IndexFile::Refused => e
      abort "#{task} refused a file in the index: #{e.message}. " \
            'Replace the link or rebuild that directory inside the index, then run it again.'
    rescue NoMethodError, TypeError, KeyError => e
      site = woods_raise_site(e)
      raise if site.nil? || woods_trace?

      abort woods_unexpected_value_line(task, e, site)
    end

    # Tasks that rebuild the index themselves: telling their operator to run
    # woods:extract again would be circular.
    WOODS_REBUILDING_TASKS = %w[woods:extract woods:seed].freeze

    # One line for an unexpected value met while reading the index: the
    # class, for a NoMethodError the method and the receiver's class (never
    # the receiver or the message), and the Woods source line.
    #
    # @return [String]
    def woods_unexpected_value_line(task, error, site)
      remedy = 'If the index may be damaged, run woods:extract again. Otherwise rerun with --trace and report it.'
      remedy = 'Rerun with --trace and report it.' if WOODS_REBUILDING_TASKS.include?(task)
      "#{task} stopped on an unexpected value while reading the index " \
        "(#{woods_error_parts(error)} at #{site}). #{remedy}"
    end

    # @return [String] the class, and for a NoMethodError the parts the code chose
    def woods_error_parts(error)
      return error.class.name unless error.is_a?(NoMethodError)

      receiver_class = begin
        Kernel.instance_method(:class).bind_call(error.receiver).name
      rescue StandardError
        nil
      end
      parts = "#{error.class} for #{error.name}"
      receiver_class ? "#{parts} on #{receiver_class}" : parts
    end

    # Wrap the actions of each named task in {#woods_abort_on_refused_index_file}.
    #
    # @param names [Array<String>] fully qualified task names, each one that reads the index
    # @return [void]
    def woods_guard_index_tasks(*names)
      names.each do |name|
        task = Rake::Task[name]
        actions = task.actions.dup
        task.clear_actions
        task.enhance do |current, args|
          woods_abort_on_refused_index_file(current.name) do
            actions.each { |action| action.arity == 1 ? action.call(current) : action.call(current, args) }
          end
        end
      end
    end

    # @param error [Exception]
    # @return [String, nil] "lib/woods/<file>:<line>" when Woods' own code raised +error+
    def woods_raise_site(error)
      location = Array(error.backtrace_locations).find { |frame| !frame.path.to_s.start_with?('<internal:') }
      path = location && (location.absolute_path || location.path).to_s
      prefix = "#{File.expand_path('../..', __dir__)}/"
      return unless path&.start_with?("#{prefix}lib/woods/")

      "#{path.delete_prefix(prefix)}:#{location.lineno}"
    end

    # @return [Boolean] whether rake was asked for full errors (--trace)
    def woods_trace?
      defined?(Rake.application) && Rake.application.options.trace ? true : false
    end

    # Parse an index file a task reads, aborting the task on one that does
    # not parse, or is not of the shape the task needs, with the file and the
    # error class only: the parser's message can quote the file's bytes.
    #
    # @param text [String] the file's content
    # @param task [String] the task name, for the message
    # @param name [String] the index-relative file name, for the message
    # @param expect [Class] Hash or Array, the top-level value the task needs
    # @return [Object] the parsed JSON
    def woods_parse_index_json(text, task, name, expect:)
      Woods::IndexFile.parse_json(text, name, expect: expect)
    rescue JSON::ParserError => e
      abort "#{task} could not parse #{name} in the index (#{e.class}). Run woods:extract again, then retry."
    end

    # Run the Markdown export for +woods:markdown+ and its deprecated Obsidian aliases.
    #
    # Each setting reads its +WOODS_MARKDOWN_*+ variable first, then the legacy
    # +WOODS_OBSIDIAN_*+ one, so existing automation keeps working.
    #
    # @param obsidian [Boolean] write the Obsidian flavor (wikilinks, tags, +.obsidian/+ config)
    # @param default_dir [String] folder under the output dir when no path variable is set
    # @return [void]
    def woods_markdown_export(obsidian:, default_dir:)
      require 'woods/obsidian/vault_exporter'

      output_dir = ENV.fetch('WOODS_OUTPUT', Woods.configuration.output_dir)
      target = ENV['WOODS_MARKDOWN_DIR'] || ENV.fetch('WOODS_OBSIDIAN_VAULT', nil) ||
               File.join(output_dir.to_s, default_dir)
      obsidian ||= woods_markdown_flag?('OBSIDIAN')

      puts "Exporting extraction data to #{obsidian ? 'an Obsidian-flavored' : 'a'} Markdown folder..."
      puts "  Output dir: #{output_dir}", "  Target:     #{target}", ''
      stats = woods_markdown_run(output_dir, target, obsidian)
      woods_markdown_report(stats, target, obsidian)
    end

    # Truthy set, so FLAG=false / FLAG=0 disables rather than silently enabling.
    def woods_markdown_flag?(name)
      value = ENV.fetch("WOODS_MARKDOWN_#{name}") { ENV.fetch("WOODS_OBSIDIAN_#{name}", '') }
      %w[1 true yes].include?(value.strip.downcase)
    end

    def woods_markdown_run(output_dir, target, obsidian)
      Woods::Obsidian::VaultExporter.new(
        index_dir: output_dir, vault_path: target, obsidian: obsidian,
        include_source: woods_markdown_flag?('INCLUDE_SOURCE'),
        include_framework: woods_markdown_flag?('INCLUDE_FRAMEWORK'),
        force_purge: woods_markdown_flag?('FORCE_PURGE')
      ).export_all
    rescue Woods::Obsidian::ExportError => e
      puts "ERROR: #{e.message}"
      exit 1
    end

    def woods_markdown_report(stats, target, obsidian)
      puts 'Export complete!'
      puts "  Notes:    #{stats[:exported]}", "  Indexes:  #{stats[:indexes]}"
      puts "  Swept:    #{stats[:swept]}", "  Skipped:  #{stats[:skipped]}", ''
      puts(obsidian ? "Open it in Obsidian: 'Open folder as vault' -> #{target}" : "Markdown written to #{target}")
      return unless stats[:errors].any?

      puts "  Errors:   #{stats[:errors].size}"
      stats[:errors].first(5).each { |e| puts "    - #{e}" }
      puts "    ... and #{stats[:errors].size - 5} more" if stats[:errors].size > 5
      exit 1
    end

    def woods_with_extraction_lock(output_dir, wait: nil, raise_on_timeout: false, &block)
      require 'woods/source_inputs/handoff'
      if ENV[Woods::SourceInputs::Handoff::ENV_KEY]
        Woods::SourceInputs::Handoff.validate_output!(root: woods_task_root, output_dir: output_dir)
      end

      # Requires first. The default wait reads a constant from the daemon, so
      # resolving it above these lines NameError'd every write task — the same
      # load-order bug as the missing require in `woods:watch`, reintroduced one
      # method over by the fix for it.
      require 'woods/coordination/pipeline_lock'
      require 'woods/coordination/lock_heartbeat'
      require 'woods/watch/daemon'

      wait ||= Float(ENV.fetch('WOODS_LOCK_WAIT', Woods::Watch::Daemon::LOCK_STALE_TIMEOUT))

      lock = Woods::Coordination::PipelineLock.for_index(output_dir)

      woods_abort_on_lock_timeout(wait, raise_error: raise_on_timeout) unless woods_acquire_within(lock, wait)

      begin
        Woods::Coordination::LockHeartbeat.run(lock, &block)
      ensure
        lock.release
      end
    end

    # Poll for the lock until `wait` seconds have elapsed.
    #
    # Monotonic, so a clock adjustment mid-wait cannot cut the window short or
    # extend it indefinitely.
    #
    # @return [Boolean] whether the lock was acquired
    def woods_acquire_within(lock, wait)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + wait
      acquired = lock.acquire(guard_wait: Woods::Coordination::PipelineLock.guard_wait_until(deadline))
      warn woods_lock_wait_message(lock, wait) if !acquired && wait.positive?
      until acquired || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
        sleep 0.25
        acquired = lock.acquire(guard_wait: Woods::Coordination::PipelineLock.guard_wait_until(deadline))
      end
      acquired
    end

    # Said once, when a writer starts waiting: a wait of up to ten minutes
    # with no output reads as a hang.
    #
    # @param lock [Coordination::PipelineLock]
    # @param wait [Numeric] seconds the writer will wait
    # @return [String]
    def woods_lock_wait_message(lock, wait)
      held_by = woods_lock_holder_text(lock.holder || {})
      "Waiting up to #{format('%g', wait.round(1))}s for the extraction lock held by #{held_by} " \
        '(set WOODS_LOCK_WAIT to change the wait).'
    end

    # The lock file's own record, named only where each field has the shape
    # a writer gives it: a value read from the file is never repeated as is.
    #
    # @param holder [Hash] the lock file's pid, host and locked_at
    # @return [String]
    def woods_lock_holder_text(holder)
      held_by = holder['pid'].is_a?(Integer) ? "pid #{holder['pid']}" : 'another writer'
      host = holder['host']
      held_by += " on #{host}" if host.is_a?(String) && host.match?(/\A[A-Za-z0-9][A-Za-z0-9.-]{0,252}\z/)
      since = woods_iso8601(holder['locked_at'])
      since ? "#{held_by} since #{since}" : held_by
    end

    # @return [String, nil] +value+ as an ISO 8601 time Woods wrote, or nil
    def woods_iso8601(value)
      require 'time'
      value.is_a?(String) ? Time.iso8601(value).utc.iso8601 : nil
    rescue ArgumentError
      nil
    end

    def woods_abort_on_lock_timeout(wait, raise_error: false)
      if raise_error
        raise Coordination::LockError,
              "Another writer holds the extraction lock after #{wait}s; set WOODS_LOCK_WAIT to wait longer"
      end

      warn "ERROR: another writer has held the extraction lock for #{wait.round}s."
      warn 'Refusing to write: two concurrent writers rewrite the dependency graph from divergent'
      warn 'copies, and the loser\'s work is discarded under a generation that says "fresh".'
      warn 'Set WOODS_LOCK_WAIT to wait longer, or stop the other writer.'
      exit 1
    end

    # Is a watch daemon already maintaining this index?
    #
    # A session-start or worktree hook that fires `woods:incremental` on a tree
    # a daemon is already watching is pure duplicated work — and it contends for
    # the lock the daemon needs. Set WOODS_IGNORE_WATCH=1 to run anyway.
    #
    # Liveness alone is not coverage, and the difference matters. A `:running`
    # daemon reconciles everything modified since the index's last successful
    # publish when it starts (Daemon#catch_up), so changes that predate it are
    # covered whether or not it witnessed them — that is what makes standing down
    # safe. A `:degraded` daemon is alive but *cannot* currently update, so
    # standing down for it would report success over work nothing is doing.
    #
    # @return [Symbol] `:none`, `:running`, or `:degraded`
    def woods_daemon_coverage(output_dir)
      return :none if ENV['WOODS_IGNORE_WATCH'] == '1'

      require 'woods/watch/status'
      status = Woods::Watch::Status.new(output_dir: output_dir)
      return :none unless status.alive?

      status.read['state'] == 'degraded' ? :degraded : :running
    rescue StandardError
      :none
    end

    # Delete the index without yanking it out from under another writer (#170).
    #
    # The old `woods:clean` body was a bare rm_rf. Run mid-daemon-cycle it
    # deleted the daemon's own extraction lock, so the "writers serialize on
    # PipelineLock" invariant evaporated at the exact moment a writer was
    # mid-graph-rewrite. Now: refuse while a daemon is alive (same stand-down
    # check as `woods:incremental`; WOODS_IGNORE_WATCH=1 overrides), then take
    # the extraction lock like every other writer, delete everything EXCEPT the
    # lock file itself, and let release remove the lock last.
    #
    # The directory the published generation's payload lives in.
    #
    # Read-side tasks resolve through this rather than the output root: an index
    # publishing per-generation payloads keeps only `generation.json`, `dumps/`,
    # `payloads/` and the lock files at the root. A flat index resolves to the
    # root unchanged.
    #
    # @param output_dir [Pathname, String] index directory
    # @return [Pathname]
    def woods_payload_dir(output_dir)
      Woods::Generation.new(output_dir: output_dir).payload_dir
    end

    # One line naming how many swept Ruby files produced no unit, by reason.
    #
    # @param output_dir [Pathname, String] index directory
    # @return [String, nil] nil when the published generation has no report
    def woods_skipped_files_summary(output_dir)
      require 'woods/skipped_files'
      report = Woods::SkippedFiles.read(woods_payload_dir(output_dir))
      return unless report

      counts = report.fetch('counts')
      unless counts.is_a?(Hash)
        raise JSON::ParserError, "#{Woods::SkippedFiles::FILENAME} counts is not a JSON object (JSON::ParserError)",
              cause: nil
      end

      counts = counts.map { |reason, count| "#{reason}: #{count}" }.join(', ')
      "Skipped files: #{report.fetch('total')} (#{counts}); see #{Woods::SkippedFiles::FILENAME}"
    end

    # One line saying whether the published Git facts can be trusted.
    #
    # @param output_dir [Pathname, String] index directory
    # @return [String] `unknown` for a manifest written before the summary
    def woods_git_enrichment_summary(output_dir)
      require 'woods/git_enrichment_summary'
      text = Woods::IndexFile.read_file_if_present(woods_payload_dir(output_dir).join('manifest.json'))
      manifest = text && Woods::IndexFile.parse_json(text, 'manifest.json', expect: Hash)
      Woods::GitEnrichmentSummary.line(Woods::GitEnrichmentSummary.from_manifest(manifest))
    rescue JSON::ParserError, Woods::IndexFile::Refused
      Woods::GitEnrichmentSummary.line(Woods::GitEnrichmentSummary.from_manifest(nil))
    end

    # The warning a task prints when the published index was extracted
    # without a readable database schema.
    #
    # @param output_dir [Pathname, String] index directory
    # @return [String, nil] nil when the schema was read, or the manifest
    #   predates the record
    def woods_schema_readability_warning(output_dir)
      require 'woods/schema_readability'
      text = Woods::IndexFile.read_file_if_present(woods_payload_dir(output_dir).join('manifest.json'))
      manifest = text && Woods::IndexFile.parse_json(text, 'manifest.json', expect: Hash)
      warning = Woods::SchemaReadability.warning(Woods::SchemaReadability.from_manifest(manifest))
      "WARNING: #{warning}" if warning
    rescue JSON::ParserError, Woods::IndexFile::Refused
      nil
    end

    # @param output_dir [Pathname, String] index directory
    # @param wait [Numeric, nil] seconds to wait for the lock (default: the
    #   shared writer wait; injectable so a spec need not sit out the window)
    # @return [Symbol] `:cleaned`, or `:refused` when a live daemon is
    #   maintaining this index
    def woods_clean_index(output_dir, wait: nil)
      require 'woods/watch/daemon'

      output_dir = Pathname.new(output_dir)

      unless woods_daemon_coverage(output_dir) == :none
        warn 'ERROR: a watch daemon is maintaining this index — refusing to delete it out from under it.'
        warn 'Stop the daemon first, or set WOODS_IGNORE_WATCH=1 to clean anyway.'
        return :refused
      end

      lock_name = Woods::Watch::Daemon::LOCK_NAME
      woods_with_extraction_lock(output_dir, wait: wait) do
        woods_sweep_index_dir(output_dir, lock_name, Woods::Coordination::PipelineLock.held_for_index(output_dir))
      end

      # Retain the stable guard and directory: another writer may already hold
      # the guard after release, before it has created its extraction.lock.
      :cleaned
    end

    # Delete every index artifact except the lock file and its transaction
    # guard. The guard lives inside the lock directory and a contender may hold
    # its flock right now — deleting it mid-sweep would split the flock across
    # two inodes and defeat the mutual exclusion it provides.
    #
    # Each removal runs inside the writer fence ({PipelineLock#fenced}). A
    # clean that stalls past its lease can be taken over between two entries;
    # when it resumes, the fence refuses and it stops before deleting anything
    # its successor has published.
    #
    # @param lock [Woods::Coordination::PipelineLock, nil] the lock this clean
    #   holds; nil only for a caller that holds none
    # @raise [Woods::Coordination::LockLostError] when the lock was taken over
    def woods_sweep_index_dir(output_dir, lock_name, lock = nil)
      require 'woods/publication_seam'
      preserved = [
        output_dir.join("#{lock_name}.lock"),
        output_dir.join(Woods::Coordination::PipelineLock.guard_filename(lock_name)),
        *['', '.lock', '.lease'].map { |suffix| output_dir.join("#{Woods::Watch::ClaimLease::CLAIM}#{suffix}") }
      ]
      (output_dir.children - preserved).sort.each do |entry|
        lock ? lock.fenced { FileUtils.rm_rf(entry) } : FileUtils.rm_rf(entry)
        Woods::PublicationSeam.reach(:swept_entry, output_dir)
      end
    end

    # The root containing the Rakefile that loaded this task file.
    #
    # `woods:watch_status` intentionally avoids Rails boot, so it cannot ask
    # `Rails.root` for the conventional output path. `Dir.pwd` is not a stable
    # substitute: `rake -f /app/Rakefile` and worktree launchers may invoke the
    # task from somewhere else. Rake retains the selected Rakefile even when it
    # does not chdir, which gives the same application root without loading the
    # environment.
    #
    # @return [String] absolute directory containing the active Rakefile
    def woods_task_root
      rakefile = Rake.application.rakefile
      return Rake.application.original_dir if rakefile.nil? || rakefile.empty?

      # Rake may keep this relative (`Rakefile`) after searching upward from a
      # nested invocation. At task execution its cwd is the directory it loaded
      # that relative file from. An explicit absolute `-f` is already complete.
      File.dirname(File.expand_path(rakefile))
    end

    # Changed paths across a git range, for `woods:incremental`'s CI branches.
    #
    # `git diff --name-only` split on lines corrupted three things at once: a
    # path containing a newline split into two entries; a non-ASCII path came
    # back octal-escaped inside quotes under git's default `core.quotePath`,
    # which the dispatcher then can't match to any rule; and a rename reported
    # only the new path, so the old path's unit was never pruned. `-z` +
    # `--name-status` + `--no-renames` fixes all three: NUL-delimited records,
    # `core.quotePath=false` unescaped, and a rename decomposed by git itself
    # into a separate `A <new>` and `D <old>` record rather than one `R` record
    # naming both.
    #
    # The diff is rooted at the extracted application (`git -C Rails.root`),
    # consistent with {Woods::GitProvenance} (#262). Explicit `--relative` and
    # the current-directory pathspec keep a nested application's paths relative
    # to Rails.root and exclude sibling applications in the same repository.
    #
    # The child status is carried out, not discarded (M1): `Open3.capture2`
    # turned an unresolvable range — a GitLab zero-SHA, an unfetched GitHub base
    # ref, garbage — into an empty change set the caller could not tell apart
    # from "nothing changed", and `woods:incremental` exited 0 over a sync that
    # never ran.
    #
    # @param range [String] a git diff range/revision expression
    # @param root [Pathname, String] application root the diff runs against
    # @return [Array(Array<String>, String, nil)] the changed paths (both halves
    #   of any rename included), or nil paths plus a human-readable failure when
    #   the range could not be resolved
    def woods_changed_paths_for_range(range, root: Rails.root)
      return [nil, 'invalid git range'] unless Woods::GitCommand.safe_ref?(range)

      require 'open3'
      output, error, status = Open3.capture3(
        Woods::GitCommand::CHILD_ENV,
        *Woods::GitCommand.argv(
          root, '-c', 'core.quotePath=false',
          'diff', '--no-ext-diff', '--relative', '--name-status', '-z', '--no-renames', range, '--', '.'
        )
      )
      return [woods_parse_git_diff_name_status(output), nil] if status.success?

      [nil, "#{error.strip} (git exited #{status.exitstatus})"]
    rescue SystemCallError => e
      # No git binary at all (a slim container image, git removed after
      # checkout). Errno::ENOENT out of `Open3.capture3` used to kill the task
      # with a backtrace: non-zero, so safe, but it bypassed the decision below
      # — the `:running`-daemon stand-down branch was unreachable, and the
      # operator got a stack trace instead of the remediation text. An absent
      # binary is an unresolvable range like any other (INF-12).
      [nil, "git unavailable: #{e.message}"]
    end

    # The changed-path set `woods:incremental` will process, or a stand-down.
    #
    # An explicit `CHANGED_FILES` list bypasses git entirely. Otherwise the
    # range comes from the CI environment (GitLab's before-SHA, GitHub's base
    # ref) or defaults to the last commit.
    #
    # A failed range is a decision, not a skip (M1): the changed-file set is
    # unknown, so silently extracting nothing would exit 0 over work that never
    # happened and leave CI drift unbounded. When a `:running` daemon maintains
    # the index, its start-up catch-up covers whatever changed, so standing down
    # with a printed reason is safe; a degraded daemon covers nothing, so the
    # run fails like any other uncovered case. The decision runs BEFORE the
    # task's empty-range exit — a failed range must never be mistaken for an
    # empty one.
    #
    # @param output_dir [Pathname, String] index directory, for daemon coverage
    # @return [Array<String>] changed paths
    def woods_incremental_changed_paths(output_dir)
      explicit = ENV.fetch('CHANGED_FILES', nil)
      return woods_normalize_incremental_paths(explicit.split(',')) if explicit

      range = woods_incremental_range
      changed_files, failure = woods_changed_paths_for_range(range)
      unless failure
        changed_files |= woods_index_drift_paths(output_dir, changed_files) if range == WOODS_DEFAULT_INCREMENTAL_RANGE
        return woods_normalize_incremental_paths(changed_files)
      end

      if woods_daemon_coverage(output_dir) == :running
        puts "Could not resolve the git diff range #{range.inspect} (#{failure})."
        puts 'A watch daemon is maintaining this index, so its catch-up covers the changed paths — standing down.'
        puts 'To extract now anyway, repair or provide the range (check the CI env refs),'
        puts 'set CHANGED_FILES explicitly, or run a full woods:extract.'
        exit 0
      end

      warn "ERROR: could not resolve the git diff range #{range.inspect}: #{failure}"
      warn 'The changed-file set is unknown, so incremental extraction would silently index nothing.'
      warn 'Fix the range (a zero SHA or an unfetched base ref resolve to nothing), or run a full woods:extract.'
      exit 1
    end

    # Files the index no longer matches and the git range does not name.
    #
    # `git diff HEAD~1` describes the last commit and the working tree, not
    # what the index holds. An edit that was extracted and then reverted
    # leaves the diff while the index still carries the edited file; a new
    # file that is not yet tracked never enters it. The first made every
    # later run refuse with a source-reference rebuild error, the second
    # exited 0 having ignored the file. The published source manifest
    # records a digest per captured path, so the files modified since that
    # capture whose bytes no longer match are known exactly: the same
    # evidence the watch daemon catches up from at start-up.
    #
    # Local default range only. A CI range names what changed between two
    # commits, and a fresh checkout there makes every file a candidate.
    #
    # @param output_dir [Pathname, String] index directory
    # @param already [Array<String>] paths the git range reported
    # @return [Array<String>] absolute paths to add to the change set
    def woods_index_drift_paths(output_dir, already)
      root = Rails.root.to_s
      scan = woods_index_drift_scan(root, output_dir)
      return [] unless scan.comparable?

      known = woods_normalize_incremental_paths(already)
      drifted = (scan.paths | scan.missing_paths).reject { |path| known.include?(path.delete_prefix("#{root}/")) }
      return drifted if drifted.empty?

      puts "#{drifted.size} more file(s) differ from the index and are not in " \
           "`git diff #{WOODS_DEFAULT_INCREMENTAL_RANGE}` (reverted after an extraction, never tracked, " \
           'or deleted while untracked); ' \
           'adding them to the change set.'
      drifted
    rescue ScriptError, StandardError => e
      warn "[Woods] could not compare the working tree with the index (#{Woods::IndexFile.failure_summary(e)}); " \
           'using the git range alone.'
      []
    end

    # The watch daemon's start-up comparison, over the directories it watches.
    #
    # @param root [String] application root
    # @param output_dir [Pathname, String] index directory
    # @return [Watch::CatchUp]
    def woods_index_drift_scan(root, output_dir)
      require 'woods/watch/catch_up'
      require 'woods/watch/watcher'
      inside = Pathname.new(File.expand_path(output_dir.to_s)).relative_path_from(Pathname.new(root)).to_s
      ignored = [*Watch::Watcher::DEFAULT_IGNORED_DIRECTORIES, (inside unless inside.start_with?('..'))].compact.uniq
      Watch::CatchUp.new(root: root, output_dir: output_dir.to_s, ignored: ignored)
    end

    # Why a `woods:incremental` run became a full extraction (#948): each
    # forcing path with its source (committed, working tree, or CHANGED_FILES),
    # capped at {FullRunReason::LIMIT}. The source is re-derived the way
    # {#woods_incremental_changed_paths} chose it; the extra diffs run only
    # once a full run is already decided.
    #
    # @param paths [Array<String>] application-relative paths that forced the run
    # @return [Array<String>] printable lines
    def woods_full_run_reason(paths)
      require 'woods/full_run_reason'
      range = ENV.fetch('CHANGED_FILES', nil) ? nil : woods_incremental_range
      diff = lambda do |revisions|
        changed, failure = woods_changed_paths_for_range(revisions)
        [changed && woods_normalize_incremental_paths(changed), failure]
      end
      FullRunReason.new(paths: paths, range: range, diff: diff).lines
    end

    # Normalize before the task filters against application-relative rules.
    # ChangeSet retains outside-root paths as absolute; exclude those here so
    # traversal spellings cannot reach extraction as application source. This
    # is lexical containment, preserving deleted files and symlink spellings.
    #
    # @param paths [Array<String>] absolute or application-relative paths
    # @return [Array<String>] unique, contained application-relative paths
    def woods_normalize_incremental_paths(paths)
      ChangeSet.new(paths: paths, root: Rails.root).relative_paths.reject { |path| Pathname.new(path).absolute? }
    end

    # The git range `woods:incremental` diffs, from the CI environment or the
    # last-commit default.
    #
    # @return [String]
    def woods_incremental_range
      before = ENV['CI_COMMIT_BEFORE_SHA'].to_s.strip
      current = ENV['CI_COMMIT_SHA'].to_s.strip
      base = ENV['GITHUB_BASE_REF'].to_s.strip
      if !before.empty?
        # GitLab CI
        "#{before}..#{current.empty? ? 'HEAD' : current}"
      elsif !base.empty?
        # GitHub Actions PR
        "origin/#{base}...HEAD"
      else
        # Default: changes since last commit
        WOODS_DEFAULT_INCREMENTAL_RANGE
      end
    end

    # Parse NUL-delimited `git diff --name-status -z --no-renames` output.
    #
    # Each record is `<status>\0<path>\0` — `--no-renames` guarantees a single
    # path per record, since it is what stops git emitting a two-path `R`/`C`
    # record in the first place. Status letters are not inspected beyond "did
    # git report anything at all"; a deleted path still needs to reach the
    # change set so its unit can be pruned.
    #
    # A bare `Open3.capture2` read is tagged with the process's default
    # external encoding — US-ASCII under `LANG=C`, this daemon's usual
    # environment (see `AtomicFile.read`'s gotcha) — so a UTF-8 path is a
    # US-ASCII string containing invalid bytes until re-tagged.
    #
    # @param output [String] raw NUL-delimited git output
    # @return [Array<String>] changed paths
    def woods_parse_git_diff_name_status(output)
      fields = output.dup.force_encoding(Encoding::UTF_8).split("\x00")
      paths = []
      fields.each_slice(2) do |status, path|
        break if path.nil?

        paths << path unless status.nil? || status.empty?
      end
      paths
    end

    # Resolve the configured retrieval stack and run one ad-hoc query (#178).
    #
    # Every backend — embedding provider, vector store, metadata store, graph
    # store — is resolved through Woods::Builder from Woods.configuration,
    # the same wiring `woods:embed` writes through
    # (Woods::Tasks.build_embed_indexer). The old task body hardcoded
    # Ollama + InMemory + SQLite + Memory, so on any other configured stack it
    # queried backends the embed run never wrote to and silently returned
    # nothing.
    #
    # In-memory stores start empty in a fresh process; hosts on the :local /
    # :shared_filesystem presets should query through woods-mcp, which
    # hydrates them from the dumps on disk.
    #
    # @param query [String] natural-language retrieval query
    # @return [String] human-formatted retrieval output
    def woods_run_retrieval(query)
      require 'woods'
      require 'woods/formatting/human_adapter'

      config = Woods.configuration
      retriever = Woods::Builder.new(config).build_retriever
      result = retriever.retrieve(query, budget: config.max_context_tokens)

      Woods::Formatting::HumanAdapter.new.format(result)
    end
  end
end

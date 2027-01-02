# frozen_string_literal: true

require_relative '../change_set'
require_relative '../dependency_graph'
require_relative '../coordination/pipeline_lock'
require_relative '../atomic_file'
require_relative '../generation'
require_relative '../index_file'
require_relative '../reload_policy'
require_relative '../input_rules'
require_relative 'status'
require_relative 'tree_scan'
require_relative 'watcher'
require_relative 'boot_snapshot'
require_relative 'catch_up'
require_relative 'claim_lease'
require 'json'
require 'set'
require 'securerandom'
require 'timeout'

module Woods
  module Watch
    # A resident, booted-app process that keeps the index current as files
    # change.
    #
    # Woods' differentiating data — reflection-true associations, resolved
    # callback chains, inlined concerns — requires a booted Rails app, which
    # is why freshness has been pull-based: every sync from a cold process
    # pays a full boot, so syncing gets batched at hook points instead of
    # happening continuously. The boot requirement doesn't actually force
    # batch semantics, though. A process that stays booted and re-extracts on
    # file events gives runtime-true answers with seconds of lag. This is that
    # process.
    #
    # One cycle:
    #
    #   watch → debounce → classify → reload if needed → extract → publish
    #
    # ## Classification decides the cycle, not the file list
    #
    # {ReloadPolicy} answers "what has to happen before re-extracting is
    # truthful", and the daemon obeys it rather than re-extracting blindly:
    #
    # * `:ignore` — nothing to do; no publish, no generation bump.
    # * `:reextract` — Woods reads bytes. Extract directly.
    # * `:reload` — an autoloaded constant changed. Reload first, or the
    #   extractors introspect classes that no longer match their source.
    # * `:restart` — boot-captured state changed (initializers, `config/**`,
    #   `Gemfile.lock`, schema). Rails' reloader re-runs none of it, so the
    #   daemon stops and asks to be restarted rather than serving answers
    #   derived from a boot that no longer describes the app. This is
    #   Spring's contract, copied deliberately: Spring's staleness bugs came
    #   from under-scoping exactly this set.
    #
    # ## Failure posture
    #
    # A syntax error mid-edit is normal, not exceptional — it happens every
    # time someone saves halfway through a thought. So a failed reload is not
    # a crash: the daemon publishes a degraded {Status} naming the reason,
    # leaves the index intact at its last good generation, and tries again on
    # the next event. Nothing advances a cursor over work that didn't land,
    # and the generation is bumped only after a successful write, so a reader
    # can always tell "current" from "frozen, and here's why".
    #
    # ## Storms
    #
    # A branch switch or rebase touches hundreds of files at once. Above
    # `full_extraction_threshold`, N incremental steps cost more than one full
    # extraction and risk interleaving with a still-settling tree, so the
    # daemon falls back to a full run and logs that it did.
    #
    # ## Startup is not a clean slate
    #
    # A daemon that only reacts to events it personally witnessed is stale the
    # moment it starts: edits and pulled commits that landed while nothing was
    # watching are invisible to it forever. That matters because callers stand
    # down when a daemon is alive ({Status#alive?}), so "a daemon is running"
    # has to mean "these changes are covered". {#run} therefore reconciles
    # against the index's own watermark before waiting for its first event.
    #
    # ## Placement
    #
    # Every collaborator is injected, so this class doesn't care whether it
    # runs as a dedicated process (`rake woods:watch`), inside an existing
    # dev-server process, or driven a batch at a time by a host that owns its
    # own loop. {#process} is the whole cycle for one batch and is safe to
    # call directly — which is how the specs drive it, and how an embedded
    # host would. It also drains anything a previous cycle carried forward, so
    # an embedded caller gets the same retry behaviour {#run} does.
    #
    # @example A dedicated daemon
    #   Woods::Watch::Daemon.new(output_dir: Rails.root.join("tmp/woods")).run
    #
    # rubocop:disable-next Metrics/ClassLength
    class Daemon
      # Seconds of quiet before a batch is considered settled. An editor
      # save, a formatter rewriting the file, and a linter touching it again
      # should be one cycle, not three.
      DEFAULT_DEBOUNCE = 0.4

      # Changed-file count above which a full extraction is cheaper and safer
      # than iterating.
      DEFAULT_FULL_EXTRACTION_THRESHOLD = 50

      # Name of the file lock that serializes writers within one worktree.
      # Worktrees are disjoint by construction — each has its own Rails.root
      # and its own output dir — so this only ever contends with another
      # writer against the *same* index: a manual `woods:extract`, or a hook
      # sync that fired anyway.
      LOCK_NAME = Coordination::PipelineLock::INDEX_WRITER_NAME

      # Name of the O_EXCL claim file that closes the startup TOCTOU: two
      # daemons that both pass {#another_daemon_alive?} before either has
      # published a status record would otherwise both proceed. See
      # {#claim_startup?}.
      CLAIM_FILENAME = ClaimLease::CLAIM

      # Claim path => the daemon in this process that holds it. A claim naming
      # this process's pid is stale only when no entry here says it is live.
      CLAIMS_HELD_IN_PROCESS = {} # rubocop:disable Style/MutableConstant -- guarded by the lock below
      CLAIMS_HELD_IN_PROCESS_LOCK = Mutex.new

      # A daemon cycle is milliseconds; a manual full extraction is seconds to
      # minutes. This bounds how long a crashed writer can block the daemon.
      # Defined beside the lock factory ({Coordination::PipelineLock.for_index}).
      LOCK_STALE_TIMEOUT = Coordination::PipelineLock::INDEX_WRITER_STALE_TIMEOUT

      # How often an otherwise idle daemon re-stamps its status file.
      #
      # {Status#alive?} disbelieves a record older than {Status::STALE_AFTER},
      # and cycle boundaries are the only other thing that writes one — so
      # without a heartbeat a *healthy* daemon reads as dead after a quiet
      # quarter-hour, which is the single most common state for a worktree
      # nobody is typing in. Callers would then stop standing down and start
      # contending for its lock. A third of the window leaves room for two
      # missed beats.
      HEARTBEAT_INTERVAL = Status::STALE_AFTER / 3.0

      # How long shutdown waits for the heartbeat thread to finish in-flight
      # work and exit cooperatively after being signaled, before falling back
      # to Thread#kill.
      #
      # This is not the correctness backstop — #process's own `ensure`
      # re-merges a batch the heartbeat had drained regardless of whether it
      # exits cooperatively or gets killed, so a short window is enough. An
      # idle heartbeat parked in {#wait_heartbeat_tick} wakes immediately when
      # {#stop_heartbeat} signals its condition variable.
      HEARTBEAT_SHUTDOWN_TIMEOUT = 2

      # Native registration or a polling baseline must finish before catch-up.
      WATCHER_STARTUP_TIMEOUT = 30

      # @return [Woods::Generation]
      attr_reader :generation

      # @return [Woods::Watch::Status]
      attr_reader :status

      # @param output_dir [String, Pathname] index directory
      # @param root [String, Pathname] application root (defaults to Rails.root)
      # @param extractor_factory [#call] returns a fresh {Woods::Extractor}
      # @param reloader [#reload!, #enabled?] Rails reload adapter
      # @param watcher [#start, #stop, nil] built from config when nil
      # @param policy [Woods::ReloadPolicy]
      # @param debounce [Float] quiet window in seconds
      # @param full_extraction_threshold [Integer]
      # @param idle_timeout [Numeric, nil] stop after this many idle seconds
      # @param lock [Woods::Coordination::PipelineLock, nil] writer lock for
      #   this index; built from {LOCK_NAME} when nil
      # @param catch_up [Boolean] reconcile changes that predate startup
      # @param poll_interval [Float] finite, positive seconds between polling scans
      # @param boot_snapshot [BootSnapshot, nil] captured before environment
      #   initialization; permits full reconciliation of unchanged startup inputs
      # @param force_polling [Boolean] never use the `listen` backend — the
      #   right choice across a container bind mount, where native FS events
      #   do not propagate
      # @param lifecycle [#call, nil] private managed-child boundary reporter
      # @param conservative_claims [Boolean] refuse unknown/foreign managed ownership
      # @param logger [#info, #warn, #error]
      # rubocop:disable-next Metrics/ParameterLists -- every collaborator is
      # injectable on purpose; that is what makes the daemon placement-agnostic
      # and drivable from a spec without Rails.
      def initialize(output_dir:, root: nil, extractor_factory: nil, reloader: nil, watcher: nil,
                     policy: ReloadPolicy.new, debounce: DEFAULT_DEBOUNCE,
                     full_extraction_threshold: DEFAULT_FULL_EXTRACTION_THRESHOLD,
                     idle_timeout: nil, lock: nil, catch_up: true, force_polling: false,
                     boot_snapshot: nil, poll_interval: Watcher::DEFAULT_POLL_INTERVAL, logger: nil,
                     lifecycle: nil, conservative_claims: false)
        @poll_interval = validated_poll_interval(poll_interval)
        @output_dir = output_dir.to_s
        @root = (root || (defined?(Rails) ? Rails.root : Dir.pwd)).to_s
        @extractor_factory = extractor_factory || -> { Woods::Extractor.new(output_dir: @output_dir) }
        @reloader = reloader || RailsReloader.new
        @watcher = watcher
        @policy = policy
        @debounce = debounce
        @full_extraction_threshold = full_extraction_threshold
        @idle_timeout = idle_timeout
        @catch_up = catch_up
        @boot_snapshot = boot_snapshot
        @force_polling = force_polling
        @logger = logger || default_logger
        @lifecycle = lifecycle
        @conservative_claims = conservative_claims
        @generation = Generation.new(output_dir: @output_dir)
        @status = Status.new(output_dir: @output_dir)
        @lock = lock || default_lock
        reset_cycle_state
      end

      # Hosts that embed the daemon can name the config Ruby their boot loaded
      # instead of having it read from `$LOADED_FEATURES`.
      #
      # @param paths [Array<String>] root-relative paths
      attr_writer :loaded_boot_paths

      # Watch until stopped, a restart is required, or the idle timeout fires.
      #
      # @return [Symbol] why the loop ended — `:stopped`, `:restart_required`,
      #   `:idle`, or `:already_running` when another daemon already covers this
      #   index
      def run
        # Standing down must leave no trace. The shutdown writes live in
        # {#run_started}'s `ensure`, which Ruby runs on an early `return` too —
        # so hanging them off *this* method had the daemon that correctly
        # refused to start persist an empty pending file over the live daemon's
        # carried paths and publish `stopped` under its own pid over the live
        # `running` record. Until the live daemon's next heartbeat re-stamped
        # the truth (up to {HEARTBEAT_INTERVAL}), `woods:watch_status` read
        # dead — a `watch_status || start` hook booted a third daemon and
        # `woods:incremental` stopped standing down.
        @run_pid = Process.pid
        return :already_running if another_daemon_alive?

        # {#another_daemon_alive?} is a plain status READ — cheap, and gives
        # the useful log message above, but proves nothing under a race: two
        # daemons starting together can both read "nothing running yet" and
        # both pass. #claim_startup? is the atomic gate that actually decides
        # who gets to proceed.
        return :already_running unless claim_startup?

        run_started
      end

      # Stop the loop at the next opportunity.
      #
      # A stop is final: it wins over a restart or idle reason recorded before
      # or after it (see {#record_stop_reason}), and a stop that lands before
      # the watcher exists keeps the watcher from starting at all (see
      # {#start_backend}). Takes no lock, so it is safe from a signal trap.
      #
      # @return [void]
      def stop
        # Flag first, reason second: {#record_stop_reason} re-checks the flag
        # after it writes, so whichever order the two threads interleave in,
        # the last write to @stop_reason is :stopped.
        @stop_requested = true
        @stop_reason = :stopped
        @watcher&.stop
      end

      # Run one full cycle for a batch of changed paths.
      #
      # This is the daemon's whole behaviour; {#run} only supplies batches.
      # Calling it directly is the supported way to embed the daemon in a
      # process that owns its own event loop.
      #
      # @param paths [Array<String>] changed paths, absolute or root-relative.
      #   Anything a previous cycle carried forward is folded in.
      # @return [Hash] `{ action:, state:, generation:, reason:, count:,
      #   duration_ms: }`
      def process(paths = [])
        process_batch(paths)
      end

      private

      # Only the resident loop can discharge work covered by its explicit
      # environment-boot snapshot. Direct #process calls remain conservative.
      def process_batch(paths = [], startup: false)
        change_set = ChangeSet.new(paths: drain_with(paths), root: @root)
        cycle_completed = false

        begin
          result = case required_action(change_set, startup: startup)
                   when :ignore then nothing_to_do
                   when :restart then require_restart(change_set)
                   when :reload then attempt_reload ? extract(change_set) : degraded_reload(change_set)
                   else extract(change_set)
                   end
          cycle_completed = true
          result
        ensure
          # Thread#kill bypasses rescue, but not ensure — a thread killed
          # anywhere in this dispatch (mid-extraction, most commonly, when a
          # shutdown's heartbeat.kill lands on a thread doing real work) would
          # otherwise lose the batch #drain_with already popped from @pending.
          # Every branch above that finishes normally already carries its own
          # paths forward on failure or restart;
          # this only fires for the abnormal case none of them can catch.
          carry_forward(change_set) unless cycle_completed
        end
      end

      def validated_poll_interval(value)
        interval = Float(value)
        unless interval.finite? && interval.positive?
          raise ArgumentError, 'poll_interval (WOODS_WATCH_POLL_INTERVAL) must be finite and greater than zero'
        end

        interval
      end

      # The watch loop proper, split from {#run} so the shutdown `ensure` —
      # publish `stopped`, persist carried paths — can only ever fire for a
      # daemon that actually started. A stand-down returns from {#run} without
      # entering this method, so nothing it does on the way out can clobber
      # the live daemon's records.
      #
      # The watcher starts on its own thread BEFORE {#catch_up} runs, not
      # after — see {#launch_watcher}. {#catch_up} still runs to completion
      # on this thread; only once it returns do we park alongside the
      # watcher, waiting for its next event or a stop.
      def run_started
        @watcher ||= build_watcher
        publish_status(:running, reason: nil)
        @last_event_at = monotonic_now
        heartbeat = start_heartbeat

        # Watch immediately, but establish startup obligations before any
        # callback can drain them. Live callbacks enqueue under a separate mutex.
        watcher_thread = nil
        @drain_mutex.synchronize do
          watcher_thread = launch_watcher do |paths|
            enqueue(paths)
            drain
          end
          reconcile_startup
          @last_event_at = monotonic_now
        end
        watcher_thread.join
        raise @watcher_failure if @watcher_failure

        @stop_reason || :stopped
      ensure
        shut_down(heartbeat, watcher_thread)
      end

      def reconcile_startup
        await_watcher_ready
        @lifecycle&.call(:backend_ready)
        @boot_snapshot&.boot_finished!
        catch_up unless @stop_reason
        drain_cycles
        @lifecycle_started = true
        report_lifecycle
      end

      # @param heartbeat [Thread, nil]
      # @param watcher_thread [Thread, nil]
      # @return [void]
      def shut_down(heartbeat, watcher_thread)
        # The watch loop can end without anything having set a reason — a
        # `stop` that landed before the watcher noticed it, for instance. Set
        # one before touching the heartbeat: its loop's own exit check is
        # `break if @stop_reason`, so a heartbeat that is actually awake right
        # now (as opposed to parked in its long idle sleep) needs this to see
        # the run is ending at all. Doesn't affect {#run_started}'s return
        # value — that already evaluated before this `ensure` ran.
        @stop_reason ||= :stopped
        # Cooperative first: ask the watcher to stop and let its thread notice
        # and exit on its own. #kill bypasses rescue (not ensure — #process
        # guards the batch it drains either way), so it is the last resort,
        # not the first move.
        @watcher&.stop
        # A no-op when {#run_started}'s body already joined normally; this
        # only does real work when something raised (from #catch_up, most
        # plausibly) before reaching that line, and it must still happen
        # before #persist_pending — otherwise a watcher thread still draining
        # a batch races the shutdown snapshot of @pending.
        watcher_thread&.join(HEARTBEAT_SHUTDOWN_TIMEOUT) || watcher_thread&.kill&.join
        stop_heartbeat(heartbeat)
        # Before #persist_pending, for the same reason the watcher join is: a
        # retry drain still running would race the shutdown snapshot of
        # @pending.
        stop_retry(@retry_thread)
        persist_pending
        publish_status(:stopped, reason: @stop_reason&.to_s)
        release_claim
      end

      # Start the watcher backend on its own thread, ahead of {#catch_up}.
      #
      # A file saved while catch_up's reconciliation (potentially a
      # minutes-long, storm-triggered full extraction) was running used to be
      # lost twice over: no watcher existed yet to report it as an event, and
      # {PollingWatcher} takes its baseline snapshot inside `start` — after
      # the save, so the first diff already excludes it. Worse, the save's
      # mtime predates the generation bump catch_up's own extraction publishes
      # at the end, so a future restart's watermark check reads the file as
      # already covered — permanently. Starting the watcher first closes that
      # window: {#enqueue} and {#drain} already tolerate the duplicate paths
      # this produces against whatever catch_up finds on its own via the tree
      # scan.
      #
      # Exceptions are captured here rather than left to `Thread`'s own
      # unhandled-exception handling, so {#run_started} can re-raise the
      # *same* error exactly once — after giving catch_up its turn — instead
      # of `Thread#join` re-raising it again on every subsequent join,
      # including the defensive one in this method's `ensure`.
      #
      # @yieldparam paths [Array<String>] absolute paths from one watcher batch
      # @return [Thread]
      def launch_watcher(&on_change)
        Thread.new do
          start_watching(&on_change)
        rescue StandardError => e
          @watcher_failure = e
        ensure
          @watcher_ready << :finished
        end
      end

      def await_watcher_ready
        Timeout.timeout(WATCHER_STARTUP_TIMEOUT) { @watcher_ready.pop }
        raise @watcher_failure if @watcher_failure
      rescue Timeout::Error
        raise WatcherError, 'watcher did not establish its baseline before the startup timeout'
      end

      # @param heartbeat [Thread, nil]
      # @return [void]
      def stop_heartbeat(heartbeat)
        return unless heartbeat
        return if forked_from_run?

        @heartbeat_mutex.synchronize do
          @heartbeat_stopping = true
          @heartbeat_wake.broadcast
        end
        heartbeat.join(HEARTBEAT_SHUTDOWN_TIMEOUT) || heartbeat.kill&.join
      end

      # What this batch demands, with two escalations applied. An app that
      # cannot reload at all (`config.enable_reloading = false` — the
      # production default, and common in staging-shaped dev containers) can
      # only honour a `:reload` by restarting, since extracting against
      # constants that no longer match their source is the thing the
      # classification exists to prevent. And a `:reload` path the once loader
      # owns (`config.autoload_once_paths`) needs a restart for the same
      # reason: `reload!` touches the main loader only, so the edited source
      # would be published around a class still shaped as it was at boot
      # (F14). At startup the environment-boot snapshot decides, as for any
      # restart trigger: a once-owned edit the boot already saw is reconciled
      # with one full extraction, one made after the boot stops the daemon.
      def required_action(change_set, startup: false)
        paths = change_set.absolute_paths
        paths = paths.reject { |path| startup_covered?(path) } if startup
        relative = ChangeSet.new(paths: paths, root: @root).relative_paths
        action = classify_batch(relative)
        return :restart if action == :reload && reload_needs_restart?(paths)

        action
      end

      # The policy's answer with the index's declared roots and a pending
      # reconciliation applied.
      def classify_batch(relative_paths)
        return :restart if relative_paths.any? { |path| loaded_boot_helper?(path) }

        action = @policy.classify_all(relative_paths)
        return :reload if %i[ignore reextract].include?(action) && declared_root_change?(relative_paths)
        return :reextract if action == :ignore && reconciliation_required?

        action
      end

      # A Ruby file under a source root the published index declares
      # (`--source-root`, the manifest's `extra_roots`) is reload input like
      # any `app/` file. {ReloadPolicy} is deliberately root-blind so it can
      # run without an index; the index is what knows the roots. Decided per
      # batch, so a declared-root edit lands on its own and not only when an
      # `app/` edit happens to share its debounce window (F15, N-ra-1).
      def declared_root_change?(relative_paths)
        rules = InputRules.for_index(@output_dir, root: @root)
        return false if rules.extra_roots.empty?

        relative_paths.any? { |path| rules.declared_root_ruby?(path) }
      end

      # A loaded config file the policy has no answer for. Routes (`:reload`)
      # and initializers (`:restart`) keep the policy's classification even if
      # a boot happened to register them as features.
      def loaded_boot_helper?(relative_path)
        loaded_boot_paths.include?(relative_path) && @policy.classify(relative_path) == :ignore
      end

      # Ruby under config/ this process loaded at boot: helpers required from
      # the Rakefile or application.rb that set values the extraction captures.
      # {ReloadPolicy} ignores generic config Ruby because only the booted
      # process knows which helpers it loaded (F3); injectable for hosts that
      # embed the daemon, read from `$LOADED_FEATURES` otherwise.
      #
      # @return [Array<String>] root-relative paths
      def loaded_boot_paths
        @loaded_boot_paths ||= begin
          root = begin
            File.realpath(@root)
          rescue SystemCallError
            @root
          end
          $LOADED_FEATURES.filter_map do |feature|
            next unless feature.start_with?("#{root}/config/") && feature.end_with?('.rb')

            feature.delete_prefix("#{root}/")
          end.uniq
        end
      end

      # @return [Boolean] whether this process cannot honour a `:reload` in place
      def reload_needs_restart?(absolute_paths)
        !@reloader.enabled? || once_owned_paths(absolute_paths).any?
      end

      # @param absolute_paths [Array<String>]
      # @return [Array<String>] the reload-class paths the once loader owns
      def once_owned_paths(absolute_paths)
        rules = nil
        absolute_paths.select do |path|
          relative = ChangeSet.new(paths: [path], root: @root).relative_paths.first
          reloadable = @policy.classify(relative) == :reload ||
                       (rules ||= InputRules.for_index(@output_dir, root: @root)).declared_root_ruby?(relative)
          reloadable && @reloader.once_owned?(path)
        end
      end

      # An all-ignorable batch is not evidence that a previously degraded
      # condition cleared — nothing was retried, so nothing was proven. Flipping
      # back to `running` here would advertise a healthy index while the reload
      # that failed is still failing.
      def nothing_to_do
        outcome(:ignore, @degraded_reason ? :degraded : :running, reason: @degraded_reason)
      end

      def default_lock
        Coordination::PipelineLock.for_index(@output_dir)
      end

      def reset_cycle_state
        @pending = Set.new
        @startup_paths = Set.new
        @live_paths = Set.new
        @startup_full = false
        @reconciliation_pending = false
        @pending_mutex = Mutex.new
        @stop_reason = nil
        @stop_requested = false
        @drain_mutex = Mutex.new
        @retry_thread = nil
        @watcher_ready = Queue.new
        @heartbeat_mutex = Mutex.new
        @heartbeat_wake = ConditionVariable.new
        @heartbeat_stopping = false
      end

      # Wait out the debounce window so events that land during it join the
      # same cycle.
      #
      # This only coalesces because the watcher callback merges into `@pending`
      # and returns immediately ({#enqueue}) rather than processing inline —
      # so a save, the formatter's rewrite, and the linter's touch accumulate
      # here and {#process} drains all three as one batch. Sleeping alone would
      # just delay the first of three cycles.
      def settle
        sleep(@debounce) if @debounce.to_f.positive?
      end

      # Merge a watcher batch into the pending set without processing it.
      def enqueue(paths, startup: false)
        absolute = ChangeSet.new(paths: paths, root: @root).absolute_paths
        @pending_mutex.synchronize do
          @pending.merge(absolute)
          @live_paths.merge(absolute) unless startup
        end
        @last_event_at = monotonic_now
      end

      # Fold in anything a previous cycle could not process.
      #
      # A cycle skipped for lock contention, a failed reload, or a raising
      # extraction must not lose its paths — the files really did change, and
      # no later event will mention them again. They ride along with the next
      # batch instead.
      def drain_with(paths)
        @pending_mutex.synchronize do
          carried = @pending.to_a
          @pending = Set.new
          carried.empty? ? Array(paths) : (carried + Array(paths)).uniq
        end
      end

      def carry_forward(change_set)
        @pending_mutex.synchronize do
          @pending.merge(change_set.absolute_paths)
          # Deletion-only startup intentionally names no paths: its bounded
          # sweep must not treat nominal framework paths as deleted sources.
          @reconciliation_pending = true if change_set.empty?
        end
      end

      # Run cycles until the pending set is empty. One call per watcher batch;
      # re-entrant calls return immediately so listen's thread pool cannot run
      # two cycles against one index.
      #
      # `try_lock`, not a boolean: check-then-set on an ivar is exactly the
      # race it is guarding against — two callback threads could both read
      # `false` before either wrote `true` and run two overlapping drains. The
      # loser's paths are already in `@pending` (the callback enqueues before
      # calling here), so the winner's loop picks them up; nothing is lost by
      # returning. `try_lock` also returns false on same-thread re-entry, so a
      # synchronous callback fired from inside a cycle cannot deadlock.
      def drain
        return unless @drain_mutex.try_lock

        begin
          drain_cycles
          report_lifecycle if @lifecycle_started
        ensure
          # An extraction is work, not idleness. Stamping only on the event
          # would let a cycle longer than `idle_timeout` read as a quiet
          # daemon and stop the watcher mid-run.
          @last_event_at = monotonic_now
          @drain_mutex.unlock
        end
      end

      def drain_cycles
        until pending_empty? || @stop_reason
          settle
          result = process_batch(startup: true)

          if result[:action] == :restart
            # @watcher, not a captured local — start_watching's polling
            # fallback can have reassigned it earlier in this same run
            # (daemon.rb's start_watching), and stopping the discarded
            # pre-fallback watcher leaves the one actually running untouched.
            @watcher&.stop
            break
          end
          # A degraded cycle deliberately carried its paths forward. Retrying
          # them in a tight loop would spin on a failure that needs an edit to
          # clear, so wait for the next event.
          break if result[:state] == :degraded
        end
      end

      def pending_empty?
        @pending_mutex.synchronize { @pending.empty? && !@reconciliation_pending }
      end

      def reconciliation_required?
        @pending_mutex.synchronize { @startup_full || @reconciliation_pending }
      end

      # Only a drained startup boundary (or a later recovery) can establish
      # maintenance readiness. The early running heartbeat does not prove it.
      def report_lifecycle
        return unless @lifecycle
        return if @stop_reason && @stop_reason != :restart_required

        reason = lifecycle_reason
        state = reason == 'reconciled' ? 'ready' : 'degraded'
        return if @lifecycle_state == [state, reason]

        @lifecycle.call(:startup, state: state, generation: @generation.current.number, reason: reason)
        @lifecycle_state = [state, reason]
      end

      def lifecycle_reason
        return 'restart_required' if @stop_reason == :restart_required
        return 'startup_failed' if @degraded_reason
        return 'pending_work' unless pending_empty?
        return 'catch_up_disabled' unless @catch_up
        return 'no_index' unless managed_index_published?

        'reconciled'
      end

      def managed_index_published?
        @generation.current.number.positive? && !dangling_payload_pointer? &&
          @generation.payload_dir.join('manifest.json').file?
      end

      # Carry the pending set across a restart.
      #
      # Within a run, carried paths survive; at shutdown they were dropped, and
      # recovery fell to the mtime watermark — which does not cover them. If
      # another writer bumps the generation *after* the daemon carried a path
      # forward, the watermark is newer than the file's mtime and catch-up skips
      # it: the change is lost for good while the status says `running`.
      # Sequence: save `user.rb`; a hook sync holds the lock; the daemon's cycle
      # contends and carries it; the hook finishes and bumps; the daemon stops.
      def persist_pending
        return if forked_from_run?

        paths = @pending_mutex.synchronize { @pending.to_a }
        return AtomicFile.write(pending_path, JSON.generate([])) if paths.empty?

        @logger.info("[Woods] watch: persisting #{paths.size} unindexed path(s) for the next run")
        AtomicFile.write(pending_path, JSON.generate(paths))
      rescue StandardError => e
        detail = IndexFile.failure_detail(e, on: 'watch_pending.json')
        @logger.warn("[Woods] watch: could not persist pending paths — #{detail}")
      end

      # Paths a previous run owed, reloaded at startup so catch-up covers them
      # regardless of what the watermark says.
      def restore_pending
        text = IndexFile.read_file_if_present(pending_path)
        return [] unless text

        paths = JSON.parse(text)
        return [] unless paths.is_a?(Array) && paths.any?

        @logger.info("[Woods] watch: #{paths.size} path(s) carried over from the previous run")
        paths.grep(String)
      rescue StandardError
        []
      end

      def pending_path
        File.join(@output_dir, 'watch_pending.json')
      end

      # Reconcile changes that predate this daemon.
      #
      # Capture precedes publication. CatchUp keeps edits in that interval
      # visible, including those after the final source-verification scan.
      #
      # @return [void]
      def catch_up
        return unless @catch_up

        carried = restore_pending
        scan = catch_up_scan
        paths = startup_paths(scan, carried)
        boot_changes = @boot_snapshot ? @boot_snapshot.changed_paths : []
        enqueue(boot_changes) unless boot_changes.empty?
        prepare_startup_reconciliation(paths, rebuild: scan.rebuild?)
        paths |= boot_changes
        if paths.empty?
          return extract(ChangeSet.new(paths: [], root: @root)) if @startup_full
          return reconcile_deletions if stale_deletions?

          return @logger.info('[Woods] watch: index is current at startup')
        end

        @logger.info("[Woods] watch: #{paths.size} path(s) changed before startup — catching up")
        enqueue(paths, startup: true)
        drain
      end

      # Modification-time-only changes (#947) cost nothing, but the log says
      # how many, so a quiet start-up after a branch switch is explained.
      def startup_paths(scan, carried)
        paths = (scan.paths + carried + vanished_restart_paths).uniq
        count = scan.unchanged
        return paths unless count.positive?

        @logger.info("[Woods] watch: #{count} startup candidate(s) skipped — content matches the index")
        paths
      end

      def prepare_startup_reconciliation(paths, rebuild: false)
        @startup_full = rebuild
        return unless @boot_snapshot

        restart_paths = paths.select do |path|
          set = ChangeSet.new(paths: [path], root: @root)
          required_action(set) == :restart && @boot_snapshot.covers?(path)
        end
        @pending_mutex.synchronize do
          @startup_paths.merge(restart_paths)
          @startup_full ||= restart_paths.any?
        end
      end

      def startup_covered?(path)
        startup, live = @pending_mutex.synchronize { [@startup_paths.include?(path), @live_paths.include?(path)] }
        return read_at_boot?(path) if live

        startup && @boot_snapshot.covers?(path)
      end

      # A live event for a restart input whose bytes are the ones this process
      # booted with: a schema dump that changed nothing, a stash round trip.
      # Restarting would boot the same configuration again. Reload inputs never
      # qualify, since their boot bytes say nothing about what the index holds.
      def read_at_boot?(path)
        return false unless @boot_snapshot

        relative = ChangeSet.new(paths: [path], root: @root).relative_paths.first
        restart_input = @policy.classify(relative) == :restart || loaded_boot_helper?(relative)
        restart_input && @boot_snapshot.covers?(path)
      end

      # A file deleted while nothing was watching leaves no mtime for the scan
      # to see — {TreeScan} only walks files that exist — so a deletion-only
      # downtime would log "index is current" while ghost units survive. The
      # graph knows every path it attributed a unit to; any of those gone from
      # disk means the extractor's sweep has reconciling to do.
      #
      # Except for boot inputs handled by vanished_restart_paths, the daemon
      # only detects; it does not name the paths. Naming them
      # would put them in the change set, whose deletions are authoritative for
      # any unit type — and some registered paths are nominal (on Rails < 7.1,
      # `ActiveRecord::SchemaMigration` registers a convention path no app
      # has), so authoritative deletion would remove units a full extraction
      # still produces. An empty-change-set run reaches the same ghosts through
      # the sweep, which carries the bounds that make it safe.
      def stale_deletions?
        vanished_registered_paths.any?
      end

      # Deleted boot inputs have no mtime and are absent from a fresh snapshot.
      # Preserve their restart obligation so a boot that already omitted them
      # performs a full extraction. Do not promote nominal model paths to
      # authoritative deletions, even when application reloading is disabled.
      def vanished_restart_paths
        vanished_registered_paths.select do |path|
          @policy.classify(path.delete_prefix("#{@root}/")) == :restart
        end
      end

      def vanished_registered_paths
        root_prefix = "#{@root}/"
        persisted_registered_paths.select do |path|
          path.start_with?(root_prefix) && !File.exist?(path)
        end
      end

      # The graph persists **relative** paths (#166) so the index is portable off
      # the machine that wrote it. They have to be absolutized here, because the
      # caller tests them with `File.exist?` and bounds the check with
      # `start_with?(root_prefix)` — against relative paths that guard excludes
      # every entry, which would silently disable deletion reconciliation
      # entirely rather than fail visibly.
      #
      # A path that is already absolute passes through, which covers a graph
      # written before #166 as well as genuinely out-of-tree paths (gem sources)
      # that the caller's prefix check is there to exclude.
      def persisted_registered_paths
        payload = Woods::Generation.new(output_dir: @output_dir).payload_dir
        text = IndexFile.read(payload, 'dependency_graph.json')
        file_map = IndexFile.parse_json(text, 'dependency_graph.json', expect: Hash)['file_map']
        return [] unless file_map.is_a?(Hash)

        file_map.keys.map { |path| Woods::DependencyGraph.absolutize(path, @root) }
      rescue SystemCallError, JSON::ParserError, IndexFile::Refused
        []
      end

      def reconcile_deletions
        @logger.info('[Woods] watch: registered file(s) vanished before startup — reconciling deletions')
        extract(ChangeSet.new(paths: [], root: @root))
      end

      def uncovered_paths
        catch_up_scan.paths
      end

      def catch_up_scan
        CatchUp.new(root: @root, output_dir: @output_dir, ignored: ignored_directories)
      end

      # @return [Boolean] true when the marker names a payload directory that
      #   no longer resolves
      def dangling_payload_pointer?
        marker = @generation.current
        name = marker.payload
        return false if name.nil? || name.empty?

        @generation.payload_dir(marker) == @generation.root
      rescue ScriptError, StandardError
        false
      end

      # Keep the status file believable, and stop a dormant daemon.
      #
      # Two jobs, one timer. The heartbeat exists because {Status#alive?}
      # disbelieves an old record (see {HEARTBEAT_INTERVAL}); the idle stop
      # exists because N worktrees means N booted apps and most are dormant
      # most of the time — a slot nobody is working in should not hold ~65 MB
      # waiting to be needed, and a worktree hook or session start revives it.
      # Idle stopping is off by default; the heartbeat is not.
      #
      # @return [Thread]
      def start_heartbeat
        @heartbeat_mutex.synchronize { @heartbeat_stopping = false }
        Thread.new do
          loop do
            wait_heartbeat_tick
            break if @heartbeat_stopping || @stop_reason

            if idle_expired?
              @logger.info("[Woods] watch: idle for #{@idle_timeout}s — exiting")
              record_stop_reason(:idle)
              # @watcher, not a captured local — see the same note in
              # #drain_cycles. Idle-stop is exactly the path that missed this:
              # a daemon that fell back to polling and then went idle never
              # actually stopped, because it stopped the discarded watcher.
              @watcher&.stop
              break
            end

            restamp_status
            # A storm-triggered full extraction can outlive LOCK_STALE_TIMEOUT,
            # at which point a contender would retire the lock of a run that is
            # still going. The holder has to keep saying it is alive.
            @lock.touch if @lock.respond_to?(:touch)
            retry_pending
          end
        end
      end

      # Retry work a degraded cycle carried forward, without waiting for a new
      # file event.
      #
      # `drain_cycles` stops on a degraded result on purpose — retrying in a
      # tight loop would spin on a cause that needs an edit to clear. But then
      # only a *new* event starts another drain, so paths carried past a
      # contending writer sit unindexed for as long as the developer happens to
      # stop typing. The heartbeat is already the right cadence for "try that
      # again": slow enough not to spin, frequent enough that a finished
      # contender is noticed in minutes rather than never.
      #
      # The drain runs on its **own** thread, not this one (INF-2). Running it
      # inline meant the heartbeat stopped restamping the status and stopped
      # touching the lock for the whole duration of the retried extraction —
      # and a retried storm (`extract_all` on a large host) can outlive
      # {LOCK_STALE_TIMEOUT}, at which point any waiting writer retires the
      # live lock and two writers clobber one index. {#drain}'s `try_lock`
      # already refuses overlapping drains; the `alive?` check keeps
      # consecutive heartbeat ticks from stacking threads behind it.
      def retry_pending
        return if pending_empty? || @stop_reason
        return if @retry_thread&.alive?

        @logger.info('[Woods] watch: retrying paths carried forward from an earlier cycle')
        @retry_thread = start_retry_thread
      end

      # @return [Thread] a thread running one drain
      def start_retry_thread
        thread = Thread.new do
          drain
        rescue ScriptError, StandardError => e
          # #run_extraction rescues its own failures, so reaching here means
          # something outside it broke. Log rather than let `join` re-raise it
          # into the shutdown path.
          @logger.error("[Woods] watch: retry cycle failed — #{IndexFile.failure_summary(e)}")
        end
        thread.report_on_exception = false
        thread
      end

      # Wind down a retry drain at shutdown.
      #
      # A long retry does not hold the process open: past
      # {HEARTBEAT_SHUTDOWN_TIMEOUT} the thread is killed. {#shut_down} sets
      # +@stop_reason+ first, so {#drain_cycles} ends after the cycle already
      # in flight.
      #
      # The kill is joined, as the watcher thread's is. Thread#kill only
      # schedules the killed cycle's ensure, which carries its batch back into
      # +@pending+; without the join, {#persist_pending} snapshots the set
      # before that ensure runs and the owed paths never reach disk.
      #
      # @param thread [Thread, nil]
      # @return [void]
      def stop_retry(thread)
        return unless thread

        thread.join(HEARTBEAT_SHUTDOWN_TIMEOUT) || thread.kill.join
      end

      def heartbeat_tick
        ticks = [HEARTBEAT_INTERVAL]
        ticks << (@idle_timeout / 4.0) if @idle_timeout.to_f.positive?
        [ticks.min, 0.05].max
      end

      def wait_heartbeat_tick
        deadline = monotonic_now + heartbeat_tick
        @heartbeat_mutex.synchronize do
          until @heartbeat_stopping || @stop_reason
            remaining = deadline - monotonic_now
            break unless remaining.positive?

            @heartbeat_wake.wait(@heartbeat_mutex, remaining)
          end
        end
      end

      def idle_expired?
        return false unless @idle_timeout.to_f.positive?
        return false if @drain_mutex.locked?

        monotonic_now - @last_event_at >= @idle_timeout
      end

      # Rewrite the last published record so its timestamp stays fresh. Note it
      # republishes the *last* state rather than `:running` — a degraded daemon
      # is still degraded between events, and saying otherwise is the one thing
      # the status file exists to prevent.
      def restamp_status
        record = @last_status
        return if record.nil?

        @status.write(**record)
      rescue StandardError => e
        @logger.warn("[Woods] watch: could not refresh status — #{IndexFile.failure_detail(e, on: Status::FILENAME)}")
      end

      # Start the watcher, falling back to polling if the native backend cannot
      # start at all (inotify exhaustion being the usual reason). A daemon that
      # costs some CPU beats one that silently never fires.
      def start_watching(&on_change)
        start_backend(&on_change)
      rescue WatcherError => e
        raise if @polling_fallback

        @polling_fallback = true
        @logger.warn("[Woods] watch: #{e.message} — falling back to polling")
        # `ignored:` must travel with the rebuild (INF-1). Dropping it re-arms
        # the output-directory feedback loop {#ignored_directories} exists to
        # break, on precisely the path a large tree reaches.
        @watcher = Watcher.build(
          root: @root, ignored: ignored_directories, logger: @logger, force_polling: true,
          poll_interval: @poll_interval
        )
        start_backend(&on_change)
      end

      def start_backend(&on_change)
        if @watcher.respond_to?(:ready_callback=)
          @watcher.ready_callback = -> { @watcher_ready << :ready }
        else
          # Existing injected watchers own their startup contract. Built-in
          # backends signal only after the actual baseline/registration.
          @watcher_ready << :ready
        end
        # A stop recorded before this watcher existed (before {#run}, or
        # before the polling fallback rebuilt it) reached no watcher at all,
        # and the one started here would then run with nothing left to stop
        # it, hanging {#run_started}'s join. Never start it. {#stop} sets its
        # flag before it reads @watcher, so a stop that lands after this
        # check finds the watcher assigned and stops it; the built-in
        # backends treat a stop before start as final.
        if @stop_requested
          @watcher.stop
          return
        end

        @watcher.start(&on_change)
      end

      def attempt_reload
        @reload_error = nil
        @reloader.reload!
        true
      rescue ScriptError, StandardError => e
        # A syntax error mid-edit lands here and is completely routine. Note
        # ScriptError: SyntaxError is not a StandardError, so rescuing only
        # StandardError would let a half-typed file kill the daemon.
        @reload_error = IndexFile.failure_summary(e)
        @logger.warn("[Woods] watch: reload failed — #{@reload_error}")
        false
      end

      # The reload failed, so the constants no longer match their source and
      # extracting now would publish introspection of a stale class graph.
      #
      # The paths still have to survive. A developer who saves a valid
      # `post.rb` while `user.rb` sits half-typed gets one app-wide reload
      # failure covering both; when `user.rb` is fixed, that event names only
      # `user.rb`, and `post.rb`'s change would never reach the index at all.
      def degraded_reload(change_set)
        carry_forward(change_set)
        outcome(:reload, :degraded, reason: @reload_error, count: change_set.size)
      end

      def require_restart(change_set)
        carry_forward(change_set)
        reason = "restart required: #{restart_reason(change_set)}"
        @logger.warn("[Woods] watch: #{reason}")
        record_stop_reason(:restart_required)
        outcome(:restart, :degraded, reason: reason, count: change_set.size)
      end

      # Record why the loop is ending, unless {#stop} already decided it.
      #
      # `stop` and a restart (or the idle timer) used to share @stop_reason
      # with a plain write each, so whichever landed last won: a stop that
      # arrived mid-cycle was overwritten by the restart that cycle then
      # demanded, and the run reported `restart_required` to a caller that
      # had asked it to stop. The re-check after the write closes the race
      # with a concurrent {#stop} without a lock (stop can run in trap
      # context): stop sets its flag before its own write, so either this
      # check sees the flag or stop's write lands after this one.
      #
      # @param reason [Symbol]
      # @return [void]
      def record_stop_reason(reason)
        @stop_reason = reason
        @stop_reason = :stopped if @stop_requested
      end

      # Why this batch needs a restart, naming the paths behind it. A restart
      # reached through an escalation used to report an empty trigger list.
      def restart_reason(change_set)
        triggers = @policy.paths_requiring(change_set.relative_paths, :restart)
        return triggers.first(5).join(', ') if triggers.any?

        loaded = change_set.relative_paths.select { |path| loaded_boot_helper?(path) }
        return "config Ruby loaded at boot changed: #{loaded.first(5).join(', ')}" if loaded.any?

        once = once_owned_paths(change_set.absolute_paths).map { |path| change_set.relativize(path) }
        return "autoload_once_paths constant changed: #{once.first(5).join(', ')}" if once.any?

        "reloading disabled; changed: #{change_set.relative_paths.first(5).join(', ')}"
      end

      def extract(change_set)
        started = monotonic_now
        acquired = acquire_lock_for(change_set, started)
        return acquired if acquired.is_a?(Hash) # a raising acquire already built its own degraded outcome
        return contended(change_set, started) unless acquired

        begin
          run_extraction(change_set, started)
        ensure
          # Best-effort: {#run_extraction} already decided the outcome (which
          # this `ensure` must not touch), so a release that raises here is
          # logged, not escalated. It used to share the method-level rescue
          # below with the acquire — which mislabeled a release failure after
          # a *successful* run as "could not take the extraction lock" and,
          # because an exception raised in `ensure` replaces whatever the
          # `begin` block was about to return, silently discarded that good
          # outcome along with it.
          release_lock_quietly
        end
      end

      # Acquiring is itself IO and can fail (a read-only or full output dir).
      # Scoped to just the acquire call so a failure here is never confused
      # with a failure in the extraction or the release that follows it.
      #
      # @return [Boolean, Hash] the acquire result, or a ready-made degraded
      #   {#outcome} when acquiring itself raised
      def acquire_lock_for(change_set, started)
        @lock.acquire
      rescue ScriptError, StandardError => e
        carry_forward(change_set)
        reason = "could not take the extraction lock: #{IndexFile.failure_summary(e)}"
        @logger.error("[Woods] watch: #{reason}")
        outcome(:extract, :degraded, reason: reason, count: change_set.size,
                                     duration_ms: elapsed_ms(started))
      end

      # @return [void]
      def release_lock_quietly
        @lock.release
      rescue ScriptError, StandardError => e
        @logger.warn("[Woods] watch: could not release the extraction lock — #{IndexFile.failure_detail(e)}")
      end

      # Another writer holds the extraction lock — a manual `woods:extract`,
      # or a hook sync that fired anyway. Yield rather than race: the manual
      # run is doing the same job, and the daemon's paths are carried into the
      # next cycle so nothing is lost.
      def contended(change_set, started)
        carry_forward(change_set)
        reason = 'another writer holds the extraction lock — retrying on the next event'
        @logger.info("[Woods] watch: #{reason}")
        outcome(:contended, :degraded, reason: reason, count: change_set.size,
                                       duration_ms: elapsed_ms(started))
      end

      def run_extraction(change_set, started)
        full = full_extraction?(change_set)
        refused = refuse_before_full(change_set, full, started)
        return refused if refused

        before = @generation.current.number
        announce_cycle(full, before)
        extractor = @extractor_factory.call
        touched = if full
                    extractor.extract_all
                    :all
                  else
                    extractor.extract_changed(change_set.absolute_paths)
                  end
        extractor.raise_on_publication_failure! if extractor.respond_to?(:raise_on_publication_failure!)
        note_pruned_resolvable(extractor)

        action = full ? :full : :incremental
        return unpublished(action, change_set, started) if wrote_without_publishing?(touched, before)

        finish_extraction(action, change_set, touched, started)
      rescue ScriptError, StandardError => e
        extraction_failed(change_set, started, e, full: full)
      end

      def extraction_failed(change_set, started, error, full:)
        return escalate_to_full(change_set, started, error) if !full && config_drift?(error)

        # Extraction failed, so nothing landed — the generation stays where it
        # was and the index keeps serving its last good state.
        reason = "extraction failed: #{IndexFile.failure_summary(error)}"
        @logger.error("[Woods] watch: #{reason}")
        # The paths really did change; a later event will not mention them
        # again, so carry them forward and try once the cause clears.
        carry_forward(change_set)
        outcome(:extract, :degraded, reason: reason, count: change_set.size,
                                     duration_ms: elapsed_ms(started))
      end

      # The configuration changed since the baseline's full run, so no
      # incremental can succeed until a full one records the new fingerprint.
      # Take the full obligation and run it now. A full run never raises the
      # drift refusal, so this recurses at most once; if it fails, the
      # obligation stays set and the cycle degrades as any failure does.
      # The error class lives in lib/woods.rb, which an embedding caller of
      # the daemon need not have loaded.
      def config_drift?(error)
        defined?(Woods::ExtractionConfigChanged) && error.is_a?(Woods::ExtractionConfigChanged)
      end

      def escalate_to_full(change_set, started, error)
        @logger.warn('[Woods] watch: configuration changed since the baseline index ' \
                     "(#{IndexFile.failure_detail(error)}); running one full extraction")
        @pending_mutex.synchronize { @startup_full = true }
        run_extraction(change_set, started)
      end

      # @return [Hash, nil] the outcome when a full run would be wasted or refused
      def refuse_before_full(change_set, full, started)
        return unless full
        return unwritable_marker(change_set, started) unless marker_readable?

        owed = restart_inputs_changed_since_boot
        require_restart(ChangeSet.new(paths: change_set.absolute_paths | owed, root: @root)) if owed.any?
      end

      def marker_readable?
        @generation.current!
        true
      rescue Generation::InvalidMarker => e
        @marker_error = e.message
        false
      end

      # The writer refuses to publish over a marker it cannot read (numbering
      # from 0 would replace a retained generation), so a full run here would
      # do its source capture only to fail. Say so, and keep the paths.
      def unwritable_marker(change_set, started)
        carry_forward(change_set)
        reason = "#{@marker_error} (#{File.join(@output_dir, Generation::FILENAME)}); not extracting over it. " \
                 "#{Generation::RESTORE_ADVICE} The next event or heartbeat retries."
        @logger.error("[Woods] watch: #{reason}")
        outcome(:extract, :degraded, reason: reason, count: change_set.size, duration_ms: elapsed_ms(started))
      end

      # Restart inputs changed on disk since this process booted, whether or
      # not their event has arrived. A watcher delivers a burst in pieces (the
      # polling thread runs each cycle itself, so the next batch waits for it),
      # and a full extraction in a process the burst already outdated is thrown
      # away by the restart that follows. One tree scan costs far less than a
      # full run, which is the only cycle that pays for it.
      def restart_inputs_changed_since_boot
        return [] unless @boot_snapshot

        @boot_snapshot.changed_paths.select do |path|
          required_action(ChangeSet.new(paths: [path], root: @root)) == :restart
        end
      rescue SystemCallError => e
        # The check only spares a doomed run; without it the run goes ahead
        # and a restart input's own event still stops the daemon afterwards.
        @logger.warn("[Woods] watch: could not compare boot inputs before a full extraction — #{e.message}")
        []
      end

      def full_extraction?(change_set)
        if @startup_full
          @logger.info('[Woods] watch: startup coverage requires full extraction')
          return true
        end

        # Ignorable paths do not make a storm out of a single model edit.
        actionable = actionable_paths(change_set)
        return false unless actionable.size > @full_extraction_threshold

        full = storm?(actionable)
        full ? log_storm(actionable.size) : log_captured(actionable.size)
        full
      end

      # Paths whose bytes the published generation already captured do not
      # count: a batch delivered after the full run that read it would
      # otherwise start a second one. They stay in the change set, so a reload
      # input edited between `reload!` and capture is still re-extracted.
      def storm?(actionable)
        scan = catch_up_scan
        uncaptured = 0
        actionable.any? do |path|
          uncaptured += 1 unless scan.captured?(path)
          uncaptured > @full_extraction_threshold
        end
      rescue StandardError
        true
      end

      def finish_extraction(action, change_set, touched, started)
        result = publish(action, change_set, touched, started)
        @pending_mutex.synchronize { @reconciliation_pending = false }
        if action == :full
          @startup_full = false
          @pending_mutex.synchronize { @startup_paths.clear }
        end
        result
      end

      def actionable_paths(change_set)
        rules = InputRules.for_index(@output_dir, root: @root)
        change_set.absolute_paths.select do |path|
          relative = change_set.relativize(path)
          @policy.classify(relative) != :ignore || rules.declared_root_ruby?(relative)
        end
      end

      # Did the extractor write units without the generation moving?
      #
      # `Extractor#publish_generation` rescues its own failures on purpose — an
      # index that landed correctly should not be thrown away because the
      # marker could not be written. But the generation *is* the freshness
      # contract: readers self-refresh on it, `woods_status` reports it, and a
      # cycle that silently fails to bump leaves every reader serving the
      # previous index while the daemon says `running`. Not raising was right;
      # not noticing was not.
      #
      # The extractor's explicit publication-error check above also covers
      # payload changes with no touched units, such as withdrawing flows. Keep
      # this fallback for injected extractors without that reporting method.
      # A genuine no-op deliberately does not bump.
      def wrote_without_publishing?(touched, before)
        return false if touched != :all && Array(touched).empty?

        @generation.current.number == before
      end

      # The units are on disk and correct; only the marker that advertises them
      # is missing. Degraded rather than failed, and the paths ride forward so
      # the next successful cycle republishes them.
      def unpublished(action, change_set, started)
        carry_forward(change_set)
        reason = 'index written but the generation did not advance — readers will not see it'
        @logger.error("[Woods] watch: #{reason}")
        outcome(action, :degraded, reason: reason, count: change_set.size,
                                   duration_ms: elapsed_ms(started))
      end

      def publish(action, change_set, touched, started)
        # The extractor bumps the generation as the last write of a successful
        # run, so the daemon reads the number rather than minting a second one
        # — two bumps per cycle would make the counter lie about how many
        # times the index actually moved.
        marker = @generation.current
        duration = elapsed_ms(started)
        @logger.info("[Woods] watch: #{action} over #{change_set.size} path(s) " \
                     "in #{duration}ms → generation #{marker.number}")

        state = detached_units.empty? ? :running : :degraded
        outcome(action, state, reason: detached_units_reason, generation: marker.number, count: change_set.size,
                               duration_ms: duration, touched: touched)
      end

      # Units reconciliation pruned although this process still resolves their
      # class (N-ra-2). No later cycle restores them — the detached constant
      # outlives every reload — so the daemon stays degraded over them until it
      # restarts, instead of reporting `running` over an index a fresh process
      # would not publish.
      def note_pruned_resolvable(extractor)
        return unless extractor.respond_to?(:pruned_resolvable_classes)

        entries = extractor.pruned_resolvable_classes
        return unless entries.is_a?(Array)

        entries.each do |entry|
          next unless entry.is_a?(Hash) && entry[:identifier].is_a?(String)

          identifier = entry[:identifier]
          next if detached_units.key?(identifier)

          detached_units[identifier] = entry[:reason].to_s
          @logger.warn("[Woods] watch: reconciliation pruned #{identifier}: #{entry[:reason]}")
        end
      end

      # Persist for the daemon's lifetime: a cycle cannot restore a detached unit.
      def detached_units
        @detached_units ||= {}
      end

      def detached_units_reason
        return nil if detached_units.empty?

        named = detached_units.first(3).map { |identifier, reason| "#{identifier} (#{reason})" }
        "reconciliation pruned #{detached_units.size} unit(s) whose class still resolves: " \
          "#{named.join('; ')}; restart to restore"
      end

      def log_captured(actionable)
        @logger.info("[Woods] watch: #{actionable} actionable paths changed, but the published generation " \
                     'already captured enough of them to stay incremental')
      end

      def log_storm(actionable)
        @logger.info("[Woods] watch: #{actionable} actionable paths changed " \
                     "(> #{@full_extraction_threshold}) — full extraction instead of incremental")
      end

      # rubocop:disable-next Metrics/ParameterLists -- the shape of one cycle's result.
      def outcome(action, state, reason: nil, count: 0, duration_ms: nil, generation: nil, touched: nil)
        generation ||= @generation.current.number
        # Remembered so an `:ignore` batch cannot advertise recovery, and so the
        # heartbeat republishes the truth rather than `:running`.
        @degraded_reason = state == :degraded ? reason : nil
        publish_status(state, reason: reason, generation: generation,
                              last_action: action.to_s, last_batch_size: count,
                              last_duration_ms: duration_ms)

        { action: action, state: state, reason: reason, generation: generation,
          count: count, duration_ms: duration_ms, touched: touched }
      end

      # The extractor publishes generation.json as the last write of a run,
      # before the daemon can write the cycle's outcome. Say a cycle is
      # running first, so a reader that finds a newer generation than this
      # record names knows the record is about to catch up. The outcome's
      # record replaces this one and carries no +cycle+.
      def announce_cycle(full, generation)
        last = @last_status || { state: :running, reason: nil }
        details = last.except(:state, :reason, :generation, :cycle, :cycle_kind, :cycle_started_at)
        publish_status(last[:state], reason: last[:reason], generation: generation, **details,
                                     cycle: 'extracting', cycle_kind: full ? 'full' : 'incremental',
                                     cycle_started_at: Time.now.utc.iso8601)
      end

      def publish_status(state, reason:, generation: nil, **details)
        return if forked_from_run?

        record = { state: state, reason: reason,
                   generation: generation || @generation.current.number, **details }
        # Kept so the heartbeat can re-stamp exactly this record rather than
        # inventing a fresh one.
        @last_status = record
        @status.write(**record)
      rescue StandardError => e
        @logger.warn("[Woods] watch: could not write status — #{IndexFile.failure_detail(e, on: Status::FILENAME)}")
      end

      # Is a *different* live daemon already maintaining this index?
      #
      # {PipelineLock} keeps two daemons from interleaving writes, but nothing
      # stopped them both existing: the second would poll the same tree, take
      # the lock alternately with the first, and double the extraction work
      # while each carried paths forward past cycles the other had already
      # handled. Worse, both publish status to one file, so `alive?` answers for
      # whichever wrote last and `woods:watch_status` cannot tell you there are
      # two. Cheap to prevent at startup, and a crashed predecessor does not
      # trip it — `Status#alive?` requires the recorded pid to still exist.
      #
      # `WOODS_IGNORE_WATCH=1` overrides, matching what it already means for
      # `woods:incremental`.
      #
      # @return [Boolean]
      def another_daemon_alive?
        return false if ENV['WOODS_IGNORE_WATCH'] == '1' && !@conservative_claims
        return false unless @status.alive?

        record = @status.read
        other = record['pid']
        return false if other.nil?
        return false if same_claim_host?(record['host']) && other.to_i == Process.pid

        @logger.warn(
          "[Woods] a watch daemon (pid #{other}) is already maintaining #{@output_dir} — standing down. " \
          'Set WOODS_IGNORE_WATCH=1 to start anyway.'
        )
        true
      end

      # Atomically claim the right to start, closing the race
      # {#another_daemon_alive?} cannot: two daemons calling this
      # concurrently both attempt an `O_EXCL` create of the same claim file,
      # and the filesystem — not thread scheduling — decides which one
      # actually creates it. The loser gets `Errno::EEXIST` regardless of
      # which daemon checked {#another_daemon_alive?} first or which one
      # would have published its status record first.
      #
      # `WOODS_IGNORE_WATCH=1` bypasses the claim the same way it bypasses
      # {#another_daemon_alive?} — forcing a start must not get blocked by
      # a still-live claim it was explicitly told to override.
      #
      # A claim recorded by a pid that no longer exists is reclaimed rather
      # than left blocking forever, the same "does the recorded pid still
      # exist" test {Status#alive?} uses. Bounded to a few attempts so a
      # claim that keeps reappearing (a pathological retry loop, not the
      # ordinary single-contender case) fails closed instead of spinning.
      #
      # @return [Boolean] true when this instance now holds the claim (or
      #   was told to skip claiming entirely)
      def claim_startup?
        return true if ENV['WOODS_IGNORE_WATCH'] == '1' && !@conservative_claims

        prepare_claim_lease if @conservative_claims
        acquire_startup_claim
      rescue ClaimLease::Unavailable, SystemCallError => e
        raise unless @conservative_claims

        @logger.warn("[Woods] watch: managed claim unavailable: #{e.message}")
        false
      ensure
        close_unclaimed_lease
      end

      def close_unclaimed_lease
        return if @claimed

        @claim_lease&.close
      end

      def prepare_claim_lease
        FileUtils.mkdir_p(@output_dir)
        @claim_lease = ClaimLease.new(@output_dir)
      end

      def acquire_startup_claim
        with_claim_lock do
          @claim_lease&.acquire
          3.times do
            return true if create_claim
            return false unless reclaim_if_stale
          end

          false
        end
      end

      # Serializes reclaim-then-create across starters. Without it the
      # sequence is read-then-unlink: starter A judges claim S stale and
      # pauses, B deletes S and publishes its live claim, A resumes and
      # unlinks B's claim, and both return as owners. An `flock` on a
      # sidecar file makes the whole loop one critical section; the kernel
      # releases it if the holder dies. Managed startup refuses unavailable
      # locks; raw startup retains its earlier unserialized fallback.
      def with_claim_lock(&block)
        return @claim_lease.coordinate(&block) if @claim_lease

        lock = open_claim_lock
        block.call
      ensure
        lock&.close
      end

      def open_claim_lock
        FileUtils.mkdir_p(@output_dir)
        # Held open on purpose: the descriptor is the lock; closed in
        # with_claim_lock's ensure.
        file = IndexFile.open_file(claim_lock_path, File::RDWR | File::CREAT, 0o644)
        file.flock(File::LOCK_EX)
        file
      rescue SystemCallError, IndexFile::Refused => e
        file&.close
        @logger.warn("[Woods] watch: claim lock unavailable on #{@output_dir} (#{e.class}: #{e.message}); " \
                     'startup claims are not serialized here, so two simultaneous starters can both win')
        nil
      end

      def claim_lock_path
        "#{claim_path}.lock"
      end

      # @return [Boolean] true when the claim file was created by this call
      #
      # Written fully to a temp file first, THEN linked into place — never
      # `open(O_EXCL)` straight onto +claim_path+ and write after. `File.link`
      # is atomic and fails closed with `EEXIST` exactly like `O_EXCL` does,
      # but the instant a reader can see the claim file at all, its content
      # is already complete. Racing a plain `open`-then-`write` the other way
      # let a contender's {#stale_claim?} read the file between our create
      # and our write, see an empty/torn body, misjudge it stale, and delete
      # the claim we had just won — reintroducing exactly the double-daemon
      # race this method exists to close.
      def create_claim
        FileUtils.mkdir_p(@output_dir)
        content = JSON.generate(pid: Process.pid, host: Status.host_identity, **(@claim_lease&.fields || {}))
        tmp_path = "#{claim_path}.tmp.#{Process.pid}.#{SecureRandom.hex(4)}"
        IndexFile.open_file(tmp_path, File::WRONLY | File::CREAT | File::EXCL, 0o644) { |file| file.write(content) }
        begin
          File.link(tmp_path, claim_path)
        rescue Errno::EPERM, Errno::ENOTSUP
          # Some filesystems (certain bind mounts, network shares) don't
          # support hard links at all — that raises EPERM/ENOTSUP rather
          # than the EEXIST a real conflict would raise. Fall back to a
          # plain O_EXCL create so the daemon can still start there; this
          # loses the tmp-write-then-link guarantee that content is
          # complete before a reader can see the file exist, but the
          # content here is a few bytes written in one syscall.
          #
          # Documented residual (INF-11): on this path a contender reading
          # between the create and the write still sees an empty claim, judges
          # it stale and replaces it. {#release_claim}'s verify-before-delete
          # bounds the damage to one lost claim rather than two daemons
          # deleting each other's.
          File.open(claim_path, File::WRONLY | File::CREAT | File::EXCL) { |f| f.write(content) }
        end
        @claimed = true
        @claim_key = claim_key
        CLAIMS_HELD_IN_PROCESS_LOCK.synchronize { CLAIMS_HELD_IN_PROCESS[@claim_key] = self }
        true
      rescue Errno::EEXIST
        false
      ensure
        # `tmp_path` is assigned after `mkdir_p`, so a raise from `mkdir_p`
        # itself leaves it `nil` — `FileUtils.rm_f(nil)` is a TypeError that
        # would otherwise replace whatever `mkdir_p` actually raised.
        FileUtils.rm_f(tmp_path) if tmp_path
      end

      # @return [Boolean] true when a stale claim was cleared and the caller
      #   should retry {#create_claim}; false when the claim is live, was
      #   already replaced by a winning contender, or the directory
      #   vanished — every case where the caller should give up
      def reclaim_if_stale
        snapshot = claim_bytes
        return false unless snapshot
        return false unless stale_claim?

        # Race guard: two starters can both read the same dead-pid claim
        # and both judge it stale before either deletes it. Re-read
        # immediately before deleting: if the bytes changed since the
        # snapshot, another daemon's create_claim already replaced the file
        # with its own live claim, and deleting it now would destroy a claim
        # we never judged stale. Bytes, not the inode: Linux reuses a freed
        # inode for the very next file created in the directory, so an
        # inode comparison passed the replaced claim through.
        return false unless claim_bytes == snapshot

        FileUtils.rm_f(claim_path)
        true
      rescue Errno::ENOENT
        false
      end

      # @return [String, nil] the claim file's current bytes, or nil if it
      #   doesn't exist
      def claim_bytes
        return @claim_lease.snapshot if @claim_lease

        IndexFile.binread(File.dirname(claim_path), File.basename(claim_path))
      rescue Errno::ENOENT
        nil
      rescue IndexFile::Refused => e
        raise unless e.reason == :missing
      end

      # @return [Boolean] whether the current claim's pid evidence can be
      #   trusted at all and, if so, whether that pid is dead — an unreadable
      #   or already-vanished claim counts as stale too, since it cannot be a
      #   live daemon's claim. A same-host claim naming this process's own pid
      #   is stale unless a daemon in this process holds it: a restarted
      #   container reuses both its hostname and its pids.
      def stale_claim?
        record = IndexFile.parse_json(claim_bytes, File.basename(claim_path), expect: Hash)
        return false if @conservative_claims && !verifiable_managed_claim?(record)
        return false if @claim_lease && !@claim_lease.names_this_lease?(record)
        return true unless same_claim_host?(record['host'])

        !claim_owner_alive?(record['pid'])
      rescue JSON::ParserError, SystemCallError, TypeError
        !@conservative_claims
      end

      # This process's own pid is alive by definition, so for it the evidence
      # is whether a daemon here holds the claim, not whether the pid exists.
      def claim_owner_alive?(pid)
        return claim_held_in_process? if pid == Process.pid

        claim_pid_alive?(pid)
      end

      def verifiable_managed_claim?(record)
        record.is_a?(Hash) && record['host'] == Status.host_identity &&
          record['pid'].is_a?(Integer) && record['pid'].positive?
      end

      # Mirrors {Status#alive?}'s host check: a pid is only meaningful inside
      # the namespace that issued it, so a claim recorded on a different host
      # cannot be judged live on pid evidence alone. Without this, a dead
      # container daemon's claim (container pid 47) reads as live forever to
      # a host-side daemon, because host pid 47 almost always exists too — the
      # same false positive {Status} already guards against for the status
      # file, just never mirrored here for the claim file.
      #
      # A claim with no recorded host predates this field; treated as
      # same-host so an in-place upgrade does not misjudge its own claim.
      #
      # @param host [String, nil]
      # @return [Boolean]
      def same_claim_host?(host)
        host.nil? || host == Status.host_identity
      end

      # The same pid check {Status#alive?} uses ({Status.pid_alive?}), so a
      # zombie predecessor's claim is reclaimed like a vanished one's.
      def claim_pid_alive?(pid)
        Status.pid_alive?(pid)
      end

      # Drop this daemon's startup claim at shutdown.
      #
      # Verify-before-delete, mirroring {#reclaim_if_stale}'s snapshot-compare
      # and `PipelineLock#release` (INF-11). `@claimed` records that *we* once
      # created the claim, not that the file on disk is still ours: the
      # no-hardlink fallback leaves a window in which a contender can judge our
      # half-written claim stale and replace it. Deleting unconditionally then
      # removes the successor's *live* claim and lets a third starter in while
      # it is still running.
      #
      # An unreadable or unparseable claim is still removed — it cannot be a
      # live daemon's claim, the same judgement {#stale_claim?} makes.
      #
      # @return [void]
      def release_claim
        return unless @claimed

        if @claim_lease
          @claim_lease.coordinate { FileUtils.rm_f(claim_path) if own_claim? }
        elsif own_claim?
          FileUtils.rm_f(claim_path)
        end
      ensure
        @claim_lease&.close
        CLAIMS_HELD_IN_PROCESS_LOCK.synchronize do
          CLAIMS_HELD_IN_PROCESS.delete(@claim_key) if CLAIMS_HELD_IN_PROCESS[@claim_key].equal?(self)
        end
        @claimed = false
      end

      # Whether this process is a fork of the one running {#run}.
      #
      # A host callback that forks on the thread running {#run} (the
      # extractor during start-up catch-up, for one) leaves a child that
      # unwinds the same run, and its token, claim lease and status all look
      # like the parent's. The status record, the pending paths and the claim
      # belong to the process that started the run, so the child writes and
      # removes none of them.
      #
      # @return [Boolean]
      def forked_from_run?
        !@run_pid.nil? && @run_pid != Process.pid
      end

      # Whether a daemon in this process created the claim at this index and
      # has not released it.
      def claim_held_in_process?
        CLAIMS_HELD_IN_PROCESS_LOCK.synchronize { CLAIMS_HELD_IN_PROCESS.key?(claim_key) }
      end

      # One key per index however its directory is spelled.
      def claim_key
        File.join(File.realpath(@output_dir), CLAIM_FILENAME)
      rescue SystemCallError
        File.expand_path(claim_path)
      end

      # @return [Boolean] whether the claim on disk still records this process
      def own_claim?
        return false if forked_from_run?

        record = JSON.parse(claim_bytes)
        return record.is_a?(Hash) && record['token'] == @claim_lease.token if @claim_lease
        return true unless record.is_a?(Hash)

        record['pid'] == Process.pid && same_claim_host?(record['host'])
      rescue JSON::ParserError, SystemCallError, TypeError, ClaimLease::Unavailable
        !@claim_lease
      end

      def claim_path
        File.join(@output_dir, CLAIM_FILENAME)
      end

      def build_watcher
        @watcher = Watcher.build(
          root: @root, ignored: ignored_directories, logger: @logger, force_polling: @force_polling,
          poll_interval: @poll_interval
        )
      end

      # The ignore list, plus this daemon's own output directory when it sits
      # inside the watched tree.
      #
      # Every cycle writes `generation.json`, `status.json` and the unit files,
      # so watching the output directory means each cycle manufactures the
      # events that trigger the next one — a daemon that never goes idle and an
      # index that rewrites itself forever. The default `tmp/woods` is already
      # covered by `tmp` in {Watcher::DEFAULT_IGNORED_DIRECTORIES}, which is why
      # this has not bitten in practice; a `WOODS_OUTPUT` pointing anywhere else
      # under the root (`.woods/`, `woods_index/`) had nothing protecting it.
      #
      # @return [Array<String>] directory names/prefixes to skip
      def ignored_directories
        @ignored_directories ||= [
          *Watcher::DEFAULT_IGNORED_DIRECTORIES, output_dir_within_root
        ].compact.uniq
      end

      # @return [String, nil] output dir relative to the root, or nil when it
      #   lives outside the watched tree entirely
      def output_dir_within_root
        base = resolve_path(@root)
        out = resolve_path(@output_dir)
        return nil if base.nil? || out.nil?
        return nil unless out.start_with?("#{base}/")

        out.delete_prefix("#{base}/")
      end

      # `realpath` so a symlinked root or output dir still compares, falling
      # back to `expand_path` because the output directory need not exist yet on
      # a first run.
      def resolve_path(path)
        File.realpath(path)
      rescue SystemCallError
        File.expand_path(path)
      end

      def monotonic_now
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end

      def elapsed_ms(started)
        ((monotonic_now - started) * 1000).round
      end

      def default_logger
        defined?(Rails) && Rails.respond_to?(:logger) && Rails.logger ? Rails.logger : NullLogger.new
      end

      # Used when there is no Rails logger — a daemon that can't log is still
      # better than one that raises on its first message.
      class NullLogger
        def info(*); end
        def warn(*); end
        def error(*); end
      end

      # Adapter over `Rails.application.reloader`, isolated so the daemon can
      # be driven without Rails in specs.
      #
      # `enabled?` matters: an app booted with `config.enable_reloading =
      # false` (the production default, and common in staging-shaped dev
      # containers) cannot reload at all. The daemon escalates `:reload` to
      # `:restart` in that case rather than extracting against constants that
      # no longer match their source.
      class RailsReloader
        # Whether this process can reload code.
        #
        # The two spellings are not two semantics: `enable_reloading` is
        # *defined* as `!cache_classes` from 7.1 on, so both branches compute
        # the same thing and the guard is only about which method exists (6.0
        # through 7.0 have no `enable_reloading` at all). Deliberately reading
        # the same value Rails' own finisher gates the reloader on — including
        # the case where an app never sets `cache_classes` and it stays `nil`,
        # which Rails reads as reloading-enabled and so must we.
        #
        # @return [Boolean]
        def enabled?
          return false unless defined?(Rails) && Rails.application

          config = Rails.application.config
          return config.enable_reloading if config.respond_to?(:enable_reloading)

          !config.cache_classes
        rescue StandardError
          false
        end

        # Reload the app's autoloaded constants.
        #
        # Deliberately bare. Unloading constants while other threads execute
        # autoloaded code — the embedded placement this class' doc blesses,
        # inside a dev server — needs the interlock's unload lock held, or you
        # get a `NameError` in an unrelated request or a deadlock against a
        # thread mid-autoload. `reload!` already takes it: the instance's
        # `class_unload!` calls `require_unload_lock!`, which is
        # `interlock.start_unloading`, and Rails' finisher registers that
        # callback whenever reloading is enabled. Wrapping this call in
        # `interlock.unloading` would re-acquire the same exclusive lock the
        # block below is about to take.
        #
        # `spec/integration/watch_daemon_spec.rb` pins that, so a Rails release
        # that stopped locking here fails rather than quietly needing a wrapper
        # nobody remembers to re-add.
        #
        # @return [void]
        def reload!
          Rails.application.reloader.reload!
        end

        # Does the once loader (`config.autoload_once_paths`) own this file?
        #
        # Constants it defines are never reloaded: `reload!` touches the main
        # loader only, so re-extracting after an edit there introspects the
        # class as it was at boot while publishing the new source (F14). The
        # loader is asked through `cpath_expected_at` where it exists
        # (Zeitwerk >= 2.6.2; the Rails 6.0 floor may run older), and the
        # registered or configured once paths answer when the file is gone.
        #
        # @param absolute_path [String]
        # @return [Boolean]
        def once_owned?(absolute_path)
          return false unless defined?(Rails) && Rails.application

          loader = once_loader
          direct = once_loader_answer(loader, absolute_path)
          return true if direct

          registered_once_path?(loader, absolute_path, direct)
        rescue StandardError
          false
        end

        private

        def once_loader
          Rails.autoloaders.once if Rails.respond_to?(:autoloaders) && Rails.autoloaders.respond_to?(:once)
        rescue StandardError
          nil
        end

        def registered_once_path?(loader, absolute_path, direct)
          configured = Array(Rails.application.config.autoload_once_paths).map(&:to_s)
          once_roots(loader, configured).any? do |dir|
            path = registered_path(absolute_path, dir)
            next false unless path

            answer = path == absolute_path ? direct : once_loader_answer(loader, path)
            answer.nil? || answer
          end
        end

        def once_roots(loader, configured)
          loader.respond_to?(:dirs) ? configured | loader.dirs.map(&:to_s) : configured
        end

        # Resolve only the directory so this also works for a deleted file.
        def registered_path(path, dir)
          return path if path.start_with?("#{dir}/")

          prefix = "#{File.realpath(dir)}/"
          File.join(dir, path.delete_prefix(prefix)) if path.start_with?(prefix)
        rescue SystemCallError
          nil
        end

        # The once loader's verdict, or nil when it cannot give one (no
        # `cpath_expected_at` on this Zeitwerk, or the file is gone and the
        # call raises). A deleted file's owner is still told by the paths.
        #
        # @return [Boolean, nil]
        def once_loader_answer(once, absolute_path)
          return nil unless once.respond_to?(:cpath_expected_at)

          !once.cpath_expected_at(absolute_path).nil?
        rescue StandardError
          nil
        end
      end
    end
  end
end

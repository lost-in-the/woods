# frozen_string_literal: true

module Woods
  # The one place a Woods git command line is built.
  #
  # Every git call Woods makes is rooted at the extracted application rather
  # than at the process working directory, so extraction launched from another
  # checkout never reports that checkout's history.
  #
  # `WOODS_GIT_DIR` wins when set and selects HEAD exactly as `--git-dir`
  # does. For a container over a linked worktree, select its private directory
  # within the complete mounted Git layout (shared objects, refs and worktrees).
  # Selecting the shared root instead selects the primary checkout's HEAD.
  # A same-path mount that resolves the worktree's .git pointer needs no override.
  #
  # Three call sites use this, and the documentation promises all three:
  # per-unit enrichment (`Extractor`), manifest provenance (`GitProvenance`),
  # and the `woods:incremental` diff range (`lib/tasks/woods.rake`).
  #
  # Spawn every command with {CHILD_ENV} ahead of the argv. Woods reads
  # checkouts a developer is working in, and a `git status` that refreshes
  # stat data writes the index back under `.git/index.lock`, failing the
  # developer's own `git checkout` while it holds the lock. The environment
  # form, unlike `--no-optional-locks`, is ignored by Git before 2.15 rather
  # than failing the command; there the lock avoidance does not apply.
  # `git diff` refreshes the index regardless.
  module GitCommand
    # Environment variable naming the explicitly selected git directory.
    OVERRIDE_KEY = 'WOODS_GIT_DIR'

    # Child environment that skips optional index writes and blocks repo- or
    # environment-configured external pagers and diff helpers.
    CHILD_ENV = {
      'GIT_OPTIONAL_LOCKS' => '0',
      'GIT_PAGER' => 'cat',
      'GIT_EXTERNAL_DIFF' => nil
    }.freeze

    # Config overrides prepended to every git invocation so an untrusted
    # repository's `.git/config` cannot execute hooks, fsmonitors, pagers,
    # external diff drivers, or transport helpers during read-only inspection.
    SAFE_CONFIG_ARGS = [
      '-c', 'core.fsmonitor=false',
      '-c', 'core.hooksPath=/dev/null',
      '-c', 'core.pager=cat',
      '-c', 'diff.external=',
      '-c', 'protocol.ext.allow=never',
      '-c', 'protocol.file.allow=never',
      '-c', 'core.sshCommand=false'
    ].freeze

    module_function

    # @param root [String, Pathname] repository root the command runs against
    # @param args [Array<String>] git arguments, global options included
    # @param env [Hash] environment source (overridable in specs)
    # @return [Array<String>] full argv for `Open3`
    def argv(root, *args, env: ENV)
      root = root.to_s
      override = env[OVERRIDE_KEY]
      return ['git', *SAFE_CONFIG_ARGS, '-C', root, *args] if override.nil? || override.empty?

      ['git', *SAFE_CONFIG_ARGS, '--git-dir', override, '--work-tree', root, '-C', root, *args]
    end

    # Whether +ref+ is safe to pass as a git revision or range argument (cannot
    # be parsed as a leading option flag and carries no NUL or whitespace).
    #
    # @param ref [String, nil]
    # @return [Boolean]
    def safe_ref?(ref)
      text = ref.to_s
      !text.empty? && !text.start_with?('-') && !text.match?(/[\s\0]/)
    end
  end
end

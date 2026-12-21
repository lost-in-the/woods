# frozen_string_literal: true

require 'fileutils'
require 'open3'
require 'tmpdir'

# Shared temporary-directory and runtime-flag helpers for the parallel test
# runners (`script/parallel-rspec` and `script/parallel-booted`).
#
# Prefer Linux `/dev/shm` tmpfs when writable, executable, and provisioned with
# sufficient space and inodes so parallel workers do not serialize on disk
# journaling (`fsync`/`syncfs`), while preserving real filesystem durability
# code paths and falling back cleanly to ordinary `Dir.mktmpdir` everywhere
# else.
module ParallelTmpdir
  SHM_PATH = '/dev/shm'
  MIN_FREE_KIB = 2_097_152 # 2 GiB
  MIN_FREE_INODES = 200_000
  DISK_ESCAPE_VALUES = %w[disk system default].freeze

  module_function

  # Create a private temporary base directory for one parallel runner
  # invocation, honoring `WOODS_PARALLEL_TMPDIR` or probing Linux `/dev/shm`.
  #
  # @param prefix [String] short prefix for the created directory
  # @param env [Hash{String => String}] environment to inspect
  # @return [String] path to the created temporary directory
  def create_base(prefix: 'w-', env: ENV)
    override = env.fetch('WOODS_PARALLEL_TMPDIR', '').strip
    return Dir.mktmpdir(prefix) if DISK_ESCAPE_VALUES.include?(override.downcase)
    return create_override_base(override, prefix) unless override.empty?

    create_shm_base(prefix) || Dir.mktmpdir(prefix)
  end

  # CLI flags enabling YJIT on the child Ruby process alone (unlike
  # `RUBY_YJIT_ENABLE=1`, CLI flags are not inherited by short subprocesses).
  #
  # @param enabled [Boolean] whether this worker benefits from YJIT
  # @param env [Hash{String => String}] environment to inspect for opt-out
  # @return [Array<String>]
  def yjit_flags(enabled: true, env: ENV)
    return [] unless enabled
    return [] if env['WOODS_PARALLEL_YJIT'] == '0'
    return [] unless defined?(RubyVM::YJIT)
    return [] unless Gem::Version.new(RUBY_VERSION) >= Gem::Version.new('3.3')

    ['--yjit']
  end

  def create_override_base(override, prefix)
    unless File.directory?(override) && File.writable?(override)
      raise ArgumentError, "WOODS_PARALLEL_TMPDIR is not a writable directory: #{override}"
    end

    Dir.mktmpdir(prefix, override)
  end

  def create_shm_base(prefix)
    return nil unless shm_viable?

    dir = Dir.mktmpdir(prefix, SHM_PATH)
    return dir if executable_directory?(dir)

    FileUtils.rm_rf(dir)
    nil
  rescue StandardError
    FileUtils.rm_rf(dir) if dir && File.exist?(dir)
    nil
  end

  def shm_viable?(path = SHM_PATH, platform: RUBY_PLATFORM)
    return false unless platform.include?('linux')
    return false unless File.directory?(path) && File.writable?(path)

    available_kib(path).to_i >= MIN_FREE_KIB && available_inodes(path).to_i >= MIN_FREE_INODES
  end

  def available_kib(path)
    df_available_column(path, '-Pk')
  end

  def available_inodes(path)
    df_available_column(path, '-Pi')
  end

  def df_available_column(path, flag)
    out, status = Open3.capture2({ 'LC_ALL' => 'C', 'LANG' => 'C' }, 'df', flag, path, err: File::NULL)
    return nil unless status.success?

    line = out.lines.last
    return nil unless line

    Integer(line.split[3])
  rescue StandardError
    nil
  end

  def executable_directory?(dir)
    probe = File.join(dir, 'exec-probe.sh')
    File.write(probe, "#!/bin/sh\nexit 0\n")
    File.chmod(0o700, probe)
    system(probe, out: File::NULL, err: File::NULL) == true
  rescue StandardError
    false
  ensure
    FileUtils.rm_f(probe) if probe
  end
end

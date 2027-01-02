# frozen_string_literal: true

require 'fileutils'
require 'json'

# Fast POSIX `/bin/sh` stand-in for the `gh` CLI in release-validator specs.
#
# Replaces repeated `#!/usr/bin/env ruby` fake `gh` scripts (which pay full
# Ruby + Bundler startup 3-5 times per validator invocation) with a shell shim
# that validates `--paginate --slurp`, logs requested endpoints, and serves
# responses in <2ms.
module FakeGh
  STDLIB_ENV = { 'RUBYOPT' => nil, 'RUBYLIB' => nil }.freeze

  # POSIX `/bin/sh` script serving standard `GH_*_JSON` environment variables
  # (`release_validator_spec`, `artifact_resolution_spec`,
  # `ci_run_workflow_contract_spec`, `release_environment_protection_spec`).
  ENV_SCRIPT = <<~'SH'
    #!/bin/sh
    set -eu
    paginate=0 slurp=0
    endpoint=""
    for arg in "$@"; do
      case "$arg" in
        --paginate) paginate=1 ;;
        --slurp) slurp=1 ;;
      esac
      endpoint="$arg"
    done
    if [ -n "${GH_API_LOG:-}" ]; then
      printf '%s\n' "$endpoint" >> "$GH_API_LOG"
    fi
    emit_slurped() {
      if [ "$paginate" -ne 1 ] || [ "$slurp" -ne 1 ]; then
        printf 'expected --paginate --slurp for %s\n' "$endpoint" >&2
        exit 1
      fi
      case "$1" in
        \[*) printf '%s' "$1" ;;
        *) printf '[%s]' "$1" ;;
      esac
    }
    unexpected_endpoint() { printf 'unexpected endpoint: %s\n' "$endpoint" >&2; exit 1; }
    case "$endpoint" in
      */actions/runs/*)
        run_path=${endpoint#*/actions/runs/}
        run_id=${run_path%%/*}
        case "$run_id" in ''|*[!0123456789]*) unexpected_endpoint ;; esac
        case "${run_path#"$run_id"}" in
          '') printf '%s' "$GH_RUN_JSON" ;;
          '/artifacts?per_page=100') emit_slurped "$GH_ARTIFACTS_JSON" ;;
          '/jobs?per_page=100') emit_slurped "$GH_JOBS_JSON" ;;
          *) unexpected_endpoint ;;
        esac
        ;;
      */actions/workflows/ci.yml) printf '%s' "$GH_WORKFLOW_JSON" ;;
      */environments/release) printf '%s' "$GH_ENVIRONMENT_JSON" ;;
      *) unexpected_endpoint ;;
    esac
  SH

  # POSIX `/bin/sh` script serving pre-written response files keyed by endpoint
  # index (`maintenance_release_spec`).
  MAP_SCRIPT = <<~'SH'
    #!/bin/sh
    set -eu
    paginate=0
    slurp=0
    endpoint=""
    for arg in "$@"; do
      case "$arg" in
        --paginate) paginate=1 ;;
        --slurp) slurp=1 ;;
      esac
      endpoint="$arg"
    done
    case "$endpoint" in
      *per_page=100*)
        if [ "$paginate" -ne 1 ] || [ "$slurp" -ne 1 ]; then
          printf 'expected --paginate --slurp for %s\n' "$endpoint" >&2
          exit 1
        fi
        ;;
    esac
    while IFS='	' read -r key file; do
      if [ "$key" = "$endpoint" ]; then
        cat "$file"
        printf '\n'
        exit 0
      fi
    done < "$GH_RESPONSE_INDEX"
    printf 'unexpected endpoint: %s\n' "$endpoint" >&2
    exit 1
  SH

  module_function

  # Write the env-backed POSIX `gh` shim into `<directory>/bin/gh`.
  #
  # @param directory [String]
  # @return [String] path to the fake bin directory
  def write_env_shim(directory)
    fake_bin = File.join(directory, 'bin')
    FileUtils.mkdir_p(fake_bin)
    gh = File.join(fake_bin, 'gh')
    File.write(gh, ENV_SCRIPT)
    FileUtils.chmod(0o755, gh)
    fake_bin
  end

  # Write a response-map POSIX `gh` shim and its response files under
  # `<directory>/fake-bin` and `<directory>/fake-responses`.
  #
  # @param directory [String]
  # @param responses [Hash{String => Object}] endpoint => JSON-serializable body
  # @return [Array(String, String)] `[fake_bin, response_index_path]`
  def write_map_shim(directory, responses)
    fake_bin = File.join(directory, 'fake-bin')
    resp_dir = File.join(directory, 'fake-responses')
    FileUtils.mkdir_p([fake_bin, resp_dir])
    gh = File.join(fake_bin, 'gh')
    unless File.exist?(gh)
      File.write(gh, MAP_SCRIPT)
      FileUtils.chmod(0o755, gh)
    end
    index_path = File.join(resp_dir, 'index.tsv')
    lines = responses.each_with_index.map do |(endpoint, body), idx|
      file = File.join(resp_dir, "#{idx}.json")
      File.write(file, JSON.generate(body))
      "#{endpoint}\t#{file}"
    end
    File.write(index_path, "#{lines.join("\n")}\n")
    [fake_bin, index_path]
  end
end

# frozen_string_literal: true

require 'woods/rake_helpers'

# lib/tasks/woods_evaluation.rake
#
# Rake tasks for evaluating retrieval quality.
#
# Usage:
#   bundle exec rake woods:evaluate                # Run evaluation
#   bundle exec rake "woods:evaluate:baseline[grep]"  # Run baseline comparison
#
# Loaded by the railtie alongside woods.rake. It previously was not loaded at
# all, so neither task existed on any host — and the code below called
# `Woods.vector_store` / `Woods.metadata_store` / `Woods.graph_store` /
# `Woods.embedding_provider`, none of which have ever existed. Both halves are
# fixed together (#212): stores now come from the MCP bootstrapper, the same
# path that hydrates persisted vector/metadata/graph artifacts for retrieval.
#
# Offline runs need no API key — set `embedding_provider = :fake` (#178).

require 'woods'

namespace :woods do
  desc 'Run evaluation queries against the retrieval pipeline'
  task evaluate: :environment do
    Woods::EvaluationTasks.run_evaluation
  end

  namespace :evaluate do
    desc 'Run baseline comparison (strategy: grep, random, or file_level)'
    task :baseline, [:strategy] => :environment do |_t, args|
      Woods::EvaluationTasks.run_baseline(strategy: args[:strategy])
    end

    desc 'Agent-level ablation: run a task set with the index on and off, ' \
         'each trial in a disposable worktree (no Rails boot)'
    task :ablation, [:task_set] do |_t, args|
      Woods::EvaluationTasks.run_ablation(task_set_path: args[:task_set])
    end
  end
end

module Woods
  # Bodies of the `woods:evaluate` rake tasks.
  #
  # A module rather than top-level `def`s: a rake file's bare methods land on
  # Object and become callable on every object in the host application.
  module EvaluationTasks
    DEFAULT_QUERY_SET = 'config/eval_queries.json'
    DEFAULT_OUTPUT = 'tmp/eval_report.json'
    DEFAULT_BUDGET = 8000
    DEFAULT_BASELINE_LIMIT = 10

    module_function

    # Evaluate the real retrieval pipeline against a ground-truth query set.
    #
    # @return [void]
    def run_evaluation
      require 'woods/mcp/bootstrapper'
      require 'woods/evaluation/query_set'
      require 'woods/evaluation/evaluator'
      require 'woods/evaluation/report_generator'
      require 'woods/evaluation/baseline'

      query_set_path, output_path, budget = eval_run_config
      thresholds = build_thresholds

      puts "Loading query set from: #{query_set_path}"
      query_set = Evaluation::QuerySet.load(query_set_path)
      puts "Loaded #{query_set.size} queries — building retriever..."

      report = Evaluation::Evaluator.new(
        retriever: build_eval_retriever, query_set: query_set, budget: budget, thresholds: thresholds
      ).evaluate

      Evaluation::ReportGenerator.new
                                 .save(report, output_path, metadata: { 'query_set' => query_set_path })

      print_eval_report(report, output_path)
      exit 1 if report.threshold_report && !report.threshold_report.passed
    end

    # @return [Array(String, String, Integer)] query_set_path, output_path, budget
    def eval_run_config
      [ENV.fetch('EVAL_QUERY_SET', DEFAULT_QUERY_SET), ENV.fetch('EVAL_OUTPUT', DEFAULT_OUTPUT),
       ENV.fetch('EVAL_BUDGET', DEFAULT_BUDGET.to_s).to_i]
    end

    # Build the thresholds hash for the release-quality gate, or nil for the
    # report-only default (no gate). `EVAL_BASELINE_FILE` (the versioned
    # baseline format, see Evaluation::Baseline) seeds it; the three flat
    # EVAL_MIN_* vars override individual metrics on top, so a one-off CI run
    # can tighten a single metric without a new baseline file.
    #
    # @return [Hash{Symbol=>Float}, nil]
    def build_thresholds
      path = ENV.fetch('EVAL_BASELINE_FILE', nil)
      thresholds = path ? Evaluation::Baseline.load(path).thresholds : {}
      thresholds[:mean_precision_at5] = ENV['EVAL_MIN_PRECISION'].to_f if ENV['EVAL_MIN_PRECISION']
      thresholds[:mean_recall] = ENV['EVAL_MIN_RECALL'].to_f if ENV['EVAL_MIN_RECALL']
      thresholds[:mean_mrr] = ENV['EVAL_MIN_MRR'].to_f if ENV['EVAL_MIN_MRR']
      thresholds.empty? ? nil : thresholds
    end

    # Score a naive baseline strategy on the same query set, for comparison.
    #
    # @param strategy [String, nil] grep, random, or file_level
    # @return [void]
    def run_baseline(strategy: nil)
      require 'woods/mcp/bootstrapper'
      require 'woods/evaluation/query_set'
      require 'woods/evaluation/baseline_runner'
      require 'woods/evaluation/metrics'

      strategy = (strategy || ENV.fetch('EVAL_BASELINE_STRATEGY', 'grep')).to_sym
      query_set_path = ENV.fetch('EVAL_QUERY_SET', DEFAULT_QUERY_SET)
      limit = ENV.fetch('EVAL_BASELINE_LIMIT', DEFAULT_BASELINE_LIMIT.to_s).to_i

      puts "Loading query set from: #{query_set_path}"
      query_set = Evaluation::QuerySet.load(query_set_path)
      puts "Running #{strategy} baseline (limit: #{limit})..."

      runner = Evaluation::BaselineRunner.new(metadata_store: build_eval_retriever.metadata_store)
      totals = compute_baseline_totals(query_set, runner, strategy, limit)

      print_baseline_report(strategy, query_set.size, totals)
    end

    # @return [Hash] Summed MRR and recall across the query set
    def compute_baseline_totals(query_set, runner, strategy, limit)
      query_set.queries.each_with_object({ mrr: 0.0, recall: 0.0 }) do |query, totals|
        results = runner.run(query.query, strategy: strategy, limit: limit)
        totals[:mrr] += Evaluation::Metrics.mrr(results, query.expected_units)
        totals[:recall] += Evaluation::Metrics.recall(results, query.expected_units)
      end
    end

    # The configured retrieval pipeline, hydrated from persisted artifacts the
    # same way the MCP server builds semantic search.
    #
    # @return [Woods::Retriever]
    def build_eval_retriever
      config = Woods.configuration || Woods.configure
      retriever, _state = MCP::Bootstrapper.build_retriever(index_dir: config.output_dir)
      retriever || raise(Woods::Error, 'Evaluation requires an embedded Woods index with a configured provider.')
    end

    def print_eval_report(report, output_path)
      threshold_report = report.threshold_report
      passed = threshold_report.nil? || threshold_report.passed
      puts
      puts(passed ? 'Evaluation complete!' : 'Evaluation FAILED — one or more thresholds not met.')
      puts '=' * 50
      report.aggregates.merge(token_efficiency_basis: report.token_efficiency_basis).each do |key, value|
        formatted = value.is_a?(Float) ? format('%.4f', value) : value.to_s
        puts "  #{key.to_s.ljust(25)}: #{formatted}"
      end
      puts '=' * 50
      print_threshold_report(threshold_report) if threshold_report
      puts "Report saved to: #{output_path}"
    end

    # Per-metric [PASS]/[FAIL] lines with the delta against the configured
    # minimum. Absent unconditionally, same as today, when no thresholds were
    # given — see the "Evaluation complete!" gate above.
    def print_threshold_report(threshold_report)
      puts 'Thresholds:'
      threshold_report.metrics.sort.each do |key, metric|
        status = metric[:passed] ? '[PASS]' : '[FAIL]'
        actual = metric[:actual].nil? ? 'n/a' : format('%.4f', metric[:actual])
        delta = metric[:delta].nil? ? 'n/a' : format('%+.4f', metric[:delta])
        puts "  #{status} #{key.to_s.ljust(25)} actual=#{actual} min=#{format('%.4f', metric[:threshold])} " \
             "delta=#{delta}"
      end
      puts '=' * 50
    end

    def print_baseline_report(strategy, count, totals)
      puts
      puts "Baseline: #{strategy}"
      puts '=' * 50
      puts "  Mean MRR:    #{format('%.4f', count.positive? ? totals[:mrr] / count : 0.0)}"
      puts "  Mean Recall: #{format('%.4f', count.positive? ? totals[:recall] / count : 0.0)}"
      puts '=' * 50
    end

    # Run the agent-level ablation harness and write a JSON report. This
    # collects paired on/off runs; it is not causal evidence, see
    # docs/EVALUATION.md. Deliberately has no `:environment` prerequisite:
    # the harness shells out to an agent command and never boots Rails.
    #
    # @param task_set_path [String, nil]
    # @return [void]
    def run_ablation(task_set_path: nil)
      require 'woods/evaluation/ablation_task'
      Evaluation::AblationTask.run(task_set_path: task_set_path, workdir: Dir.pwd)
    end
  end
end

# Every task here that reads the index ends on one line, naming the error
# class and the Woods source line, when a file of the wrong inner shape
# trips Woods' own code (RakeHelpers#woods_abort_on_refused_index_file).
index_tasks = %w[evaluate evaluate:baseline]
Woods::RakeHelpers.woods_guard_index_tasks(*index_tasks.map { |name| "woods:#{name}" })

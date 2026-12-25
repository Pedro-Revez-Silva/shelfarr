# frozen_string_literal: true

require "test_helper"
require "tmpdir"
load Rails.root.join("bin/quality")

class QualityTest < ActiveSupport::TestCase
  ScanStatus = Struct.new(:exitstatus) do
    def success?
      exitstatus == 0
    end
  end

  test "parse_shard validates K/N bounds" do
    assert_equal [ 1, 2 ], Quality.parse_shard!("1/2")
    assert_equal [ 2, 2 ], Quality.parse_shard!("2/2")
    assert_raises(ArgumentError) { Quality.parse_shard!("0/2") }
    assert_raises(ArgumentError) { Quality.parse_shard!("3/2") }
    assert_raises(ArgumentError) { Quality.parse_shard!("bad") }
  end

  test "select_shard partitions every file across disjoint shards deterministically" do
    Dir.mktmpdir("quality-shard") do |dir|
      files = (1..7).map do |index|
        path = File.join(dir, "sample_#{index}_test.rb")
        File.write(path, "x" * (index * 100))
        path
      end

      shard1 = Quality.select_shard(files, 1, 2)
      shard2 = Quality.select_shard(files, 2, 2)

      assert_empty shard1 & shard2
      assert_equal files.sort, (shard1 + shard2).sort
      assert_equal shard1, Quality.select_shard(files.reverse, 1, 2)
    end
  end

  test "run_lint runs RuboCop and Brakeman and fails closed" do
    calls = []
    Quality.stub(:run, ->(label, *command, env: {}) { calls << [ label, command, env ]; true }) do
      Quality.stub(:run_brakeman, -> { calls << [ "Brakeman" ]; true }) do
        assert Quality.run_lint
      end
    end
    assert_equal [ "RuboCop", "Brakeman" ], calls.map(&:first)

    Quality.stub(:run, false) do
      Quality.stub(:run_brakeman, -> { flunk "Brakeman should not run after RuboCop fails" }) do
        assert_not Quality.run_lint
      end
    end
  end

  test "run_push runs lint, parallel coverage, and system tests without duplicate unit test runs" do
    order = []
    Quality.stub(:run_lint, -> { order << :lint; true }) do
      Quality.stub(:run_coverage, -> { order << :coverage; true }) do
        Quality.stub(:run_system, -> { order << :system; true }) do
          assert_equal 0, Quality.run_push
        end
      end
    end
    assert_equal %i[lint coverage system], order
  end

  test "run_tests with shard and coverage sets isolated shard env and skips per-shard minimum" do
    captured = nil
    Quality.stub(:unit_test_files, [ "test/a_test.rb", "test/b_test.rb" ]) do
      Quality.stub(:clear_coverage_results!, nil) do
        Quality.stub(:run, ->(label, *command, env: {}) { captured = { label: label, command: command, env: env }; true }) do
          assert Quality.run_tests([ "--shard", "1/2", "--coverage" ])
        end
      end
    end

    assert_equal "1", captured.dig(:env, "COVERAGE")
    assert_equal "shard-1-of-2", captured.dig(:env, "COVERAGE_COMMAND_NAME")
    assert_equal "1", captured.dig(:env, "COVERAGE_SKIP_MINIMUM")
    assert_equal "bin/rails", captured[:command][0]
    assert_equal "test", captured[:command][1]
    assert_equal 3, captured[:command].size
  end

  test "run_collate_coverage rejects missing shard counts, empty shards, wrong shard identities, and invalid JSON" do
    Dir.mktmpdir("quality-collate") do |dir|
      good1 = File.join(dir, "s1.json")
      good2 = File.join(dir, "s2.json")
      empty = File.join(dir, "empty.json")
      empty_cov = File.join(dir, "empty_cov.json")
      bad = File.join(dir, "bad.json")
      File.write(good1, '{"shard-1-of-2":{"coverage":{"app/a.rb":{"lines":[1]}},"timestamp":1}}')
      File.write(good2, '{"shard-2-of-2":{"coverage":{"app/b.rb":{"lines":[1]}},"timestamp":1}}')
      File.write(empty, "{}")
      File.write(empty_cov, '{"shard-2-of-2":{"coverage":{},"timestamp":1}}')
      File.write(bad, "not json")

      _, errors = capture_io do
        assert_not Quality.run_collate_coverage([ "--expected", "2", good1 ])
      end
      assert_includes errors, "expected 2 shard resultsets, got 1"

      _, errors = capture_io do
        assert_not Quality.run_collate_coverage([ "--expected", "2", good1, bad ])
      end
      assert_includes errors, "invalid JSON"

      _, errors = capture_io do
        assert_not Quality.run_collate_coverage([ "--expected", "2", good1, empty ])
      end
      assert_includes errors, "empty resultset"

      _, errors = capture_io do
        assert_not Quality.run_collate_coverage([ "--expected", "2", good1, empty_cov ])
      end
      assert_includes errors, "no coverage entries"

      dup1 = File.join(dir, "dup1.json")
      File.write(dup1, '{"shard-1-of-2-0":{"coverage":{"app/a.rb":{"lines":[1]}},"timestamp":1}}')
      _, errors = capture_io do
        assert_not Quality.run_collate_coverage([ "--expected", "2", good1, dup1 ])
      end
      assert_includes errors, "missing shard identities 2 of 2"

      mixed = File.join(dir, "mixed.json")
      File.write(mixed, '{"shard-2-of-2":{"coverage":{},"timestamp":1},"shard-1-of-2-1":{"coverage":{"app/a.rb":{"lines":[1]}},"timestamp":1}}')
      _, errors = capture_io do
        assert_not Quality.run_collate_coverage([ "--expected", "2", good1, mixed ])
      end
      assert_includes errors, "missing shard identities 2 of 2"

      captured = nil
      Quality.stub(:run, ->(label, *command, env: {}) { captured = { label: label, command: command, env: env }; true }) do
        assert Quality.run_collate_coverage([ "--expected", "2", good1, good2 ])
      end
      assert_equal "1", captured.dig(:env, "SIMPLECOV_COLLATE")
      assert_nil captured.dig(:env, "COVERAGE_SKIP_MINIMUM")
      assert_includes captured[:command], good1
      assert_includes captured[:command], good2
    end
  end

  test "Brakeman succeeds only after a successful scan command" do
    invocation = nil
    _, errors = capture_io do
      Open3.stub(:capture2e, ->(*arguments) { invocation = arguments; [ "", ScanStatus.new(0) ] }) do
        assert Quality.run_brakeman
      end
    end

    assert_equal [ { "BUNDLE_GEMFILE" => Rails.root.join("Gemfile").to_s },
      "bin/brakeman", "--quiet", "--no-pager", "--exit-on-warn", "--exit-on-error" ], invocation
    assert_includes errors, "Running Brakeman"
  end

  test "an outdated scanner notice cannot substitute for a scan" do
    assert_scan_failure(5, "Brakeman 7.1.1 is not the latest version 8.1.0\n")
  end

  test "scanner failure without output fails the gate" do
    assert_scan_failure(1, "")
  end

  test "scanner warnings fail the gate and remain visible" do
    assert_scan_failure(3, "High confidence warning: unsafe file access\n")
  end

  test "scanner errors fail the gate and remain visible" do
    assert_scan_failure(7, "Could not parse a source file\n")
  end

  test "a missing scanner fails the gate" do
    _, errors = capture_io do
      Open3.stub(:capture2e, ->(*) { raise Errno::ENOENT, "bin/brakeman" }) do
        assert_not Quality.run_brakeman
      end
    end

    assert_includes errors, "Brakeman failed"
    assert_includes errors, "bin/brakeman"
  end

  test "commit cannot turn a fast-check failure into a coverage success" do
    Quality.stub(:run_fast, 1) do
      Quality.stub(:run_coverage, -> { flunk "coverage must not hide the failed check" }) do
        assert_equal 1, Quality.run_commit([])
      end
    end
  end

  test "deep cannot turn a push-check failure into a mutation-test success" do
    Quality.stub(:run_push, 1) do
      Quality.stub(:all_mutant_expressions, -> { flunk "a failed gate must stop deep checks" }) do
        assert_not Quality.run_deep
      end
    end
  end

  test "commit and deep retain their documented success return values" do
    Quality.stub(:run_fast, 0) do
      Quality.stub(:run_coverage, true) { assert_equal 0, Quality.run_commit([]) }
      Quality.stub(:run_coverage, false) { assert_equal 1, Quality.run_commit([]) }
    end
    Quality.stub(:run_push, 0) do
      Quality.stub(:all_mutant_expressions, []) { assert Quality.run_deep }
      Quality.stub(:all_mutant_expressions, [ "SearchResult#safe_info_url" ]) do
        Quality.stub(:run_mutant_command, false) { assert_not Quality.run_deep }
        Quality.stub(:run_mutant_command, true) { assert Quality.run_deep }
      end
    end
  end

  private

  def assert_scan_failure(exitstatus, output)
    _, errors = capture_io do
      Open3.stub(:capture2e, [ output, ScanStatus.new(exitstatus) ]) do
        assert_not Quality.run_brakeman
      end
    end

    assert_includes errors, "Brakeman failed (exit #{exitstatus})"
    assert_includes errors, output unless output.empty?
  end
end

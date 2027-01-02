# frozen_string_literal: true
module SingleCov
  COVERAGES = []
  MAX_OUTPUT = Integer(ENV["SINGLE_COV_MAX_OUTPUT"] || "40")
  RAILS_APP_FOLDERS = ["models", "serializers", "helpers", "controllers", "mailers", "views", "jobs", "channels"]
  UNCOVERED_COMMENT_MARKER = /#.*uncovered/
  NOCOV_MARKER = /^\s*#\s*:nocov:/ # see https://github.com/simplecov-ruby/simplecov/blob/00376ea2f29ce7a7355b7c2d7d094b666b57cb9b/lib/simplecov/lines_classifier.rb#L16
  SIMPLECOV_DISABLE_MARKER = /#\s*simplecov:disable\b/ # see https://github.com/simplecov-ruby/simplecov/blob/main/docs/Configuration.md#ignoringskipping-code
  SIMPLECOV_DISABLE_BLOCK_MARKER = /^\s*#\s*simplecov:disable\b/
  SIMPLECOV_ENABLE_BLOCK_MARKER = /^\s*#\s*simplecov:enable\b/
  PREFIXES_TO_IGNORE = [] # things to not prefix with lib/ etc

  # fails the minitest run when coverage is missing
  module MinitestReporter
    attr_writer :single_cov_options

    # minitest only calls this once all tests finished, so interrupted runs are not reported
    def passed?
      super && SingleCov.send(:minitest_report_passed?, @single_cov_options)
    end
  end

  class << self
    # enable coverage reporting: path to output file, changed by forking-test-runner at runtime to combine many reports
    attr_accessor :coverage_report

    # emit only line coverage in coverage report for older coverage systems
    attr_accessor :coverage_report_lines

    # optionally rewrite the matching path single-cov guessed with a lambda
    def rewrite(&block)
      @rewrite = block
    end

    # mark a test file as not covering anything to make assert_used pass
    def not_covered!
      main_process!
    end

    # mark the file under test as needing coverage
    def covered!(file: nil, uncovered: 0)
      file = ensure_covered_file(file)
      COVERAGES << [file, uncovered]
      main_process!
    end

    def all_covered?(result)
      errors = COVERAGES.flat_map do |file, expected_uncovered|
        next no_coverage_error(file) unless (coverage = result["#{root}/#{file}"])

        uncovered = uncovered(coverage)
        next if uncovered.size == expected_uncovered

        # ignore lines that are marked as uncovered via comments
        # TODO: warn when using uncovered but the section is indeed covered
        content = File.readlines("#{root}/#{file}")
        nocov_lines_nums = nocov_line_numbers(content)
        uncovered.reject! do |line_start, _, _, _, _|
          line = content[line_start - 1]
          line.match?(UNCOVERED_COMMENT_MARKER) ||
            line.match?(SIMPLECOV_DISABLE_MARKER) || # inline, block markers are comments and never uncovered
            nocov_lines_nums.include?(line_start)
        end
        next if uncovered.size == expected_uncovered

        bad_coverage_error(file, expected_uncovered, uncovered)
      end.compact

      return true if errors.empty?

      if errors.size >= MAX_OUTPUT
        errors[MAX_OUTPUT..-1] = "... coverage output truncated (use SINGLE_COV_MAX_OUTPUT=999 to expand)"
      end
      # With 2>&1, buffered test output can leave the last progress dot next to the first error.
      $stdout.flush if @error_logger.equal?($stderr) && $stdout.is_a?(IO) && !$stdout.closed?
      @error_logger.puts errors

      errors.all? { |l| warning?(l) }
    end

    def assert_used(tests: default_tests)
      bad = tests.select do |file|
        File.read(file) !~ /SingleCov.(not_)?covered!/
      end
      unless bad.empty?
        raise bad.map { |f| "#{f}: needs to use SingleCov.covered!" }.join("\n")
      end
    end

    def assert_tested(files: glob('{app,lib}/**/*.rb'), tests: default_tests, untested: [])
      missing = files - tests.map { |t| guess_covered_file(t) }
      fixed = untested - missing
      missing -= untested

      if fixed.any?
        raise "Remove #{fixed.inspect} from untested!"
      elsif missing.any?
        raise missing.map { |f| "missing test for #{f}" }.join("\n")
      end
    end

    def assert_full_coverage(tests: default_tests, currently_complete: [], location: nil)
      location ||= caller(0..1)[1].split(':in').first
      complete = tests.select { |file| File.read(file) =~ /SingleCov.covered!(?:(?!uncovered).)*(\s*|\s*\#.*)$/ }
      missing_complete = currently_complete - complete
      newly_complete = complete - currently_complete
      errors = []

      if missing_complete.any?
        errors << <<~MSG
          The following file(s) were previously marked as having 100% SingleCov test coverage (had no `coverage:` option) but are no longer marked as such.
          #{missing_complete.join("\n")}
          Please increase test coverage in these files to maintain 100% coverage and remove `coverage:` usage.

          If this test fails during a file removal, make it pass by removing all references to the removed file's path from the code base.
        MSG
      end

      if newly_complete.any?
        errors << <<~MSG
          The following files are newly at 100% SingleCov test coverage.
          Please add the following to #{location} to ensure 100% coverage is maintained moving forward.
          #{newly_complete.join("\n")}
        MSG
      end

      raise errors.join("\n") if errors.any?
    end

    def setup(framework, root: nil, branches: true, err: $stderr)
      @error_logger = err

      if defined?(SimpleCov)
        raise "Load SimpleCov after SingleCov"
      end

      @branches = branches
      @root = root

      case framework
      when :minitest
        return if minitest_running_subset_of_tests?(ARGV, {})
      when :rspec
        return if rspec_running_subset_of_tests?
      else
        raise "Unsupported framework #{framework.inspect}"
      end

      start_coverage_recording

      # minitest overrides at_exit, so we need to get into it to execute after it finishes
      # so when using the `minitest` executable or loading minitest before SingleCov the first branch is used
      if framework == :minitest && defined?(Minitest)
        # a plugin since setup can run inside of Minitest.run (rails 8.1+ loads tests in process_args)
        Minitest.extensions |= ["single_cov"]
        def Minitest.plugin_single_cov_init(options)
          # override passed? on the composite since plugins like minitest-reporters replace its reporters
          reporter.extend(SingleCov::MinitestReporter).single_cov_options = options
        end
      else
        override_at_exit do |status, _exception|
          if main_process? && status == 0 && report_at_exit == false
            exit 1
          end
        end
      end
    end

    def report_at_exit
      return unless enabled?
      return if focused_tests?
      results = coverage_results
      generate_report results
      SingleCov.all_covered?(results)
    end

    # use this in forks when using rspec to silence duplicated output
    def disable
      @disabled = true
    end

    private

    def uncovered(coverage)
      return coverage unless coverage.is_a?(Hash) # just lines

      uncovered_lines = indexes(coverage.fetch(:lines), 0).map! { |i| i + 1 }
      uncovered_branches = uncovered_branches(coverage[:branches] || {})
      uncovered_branches.reject! { |br| uncovered_lines.include?(br[0]) } # ignore branch when whole line is uncovered

      # combine lines and branches while keeping them sorted
      all = uncovered_lines.concat uncovered_branches
      all.sort_by! { |line_start, char_start, _, _, _| [line_start, char_start || 0] } # branches are unsorted
      all
    end

    def enabled?
      !defined?(@disabled) || !@disabled
    end

    # assuming that the main process will load all the files, we store it's pid
    def main_process!
      @main_process_pid = Process.pid
    end

    def main_process?
      !defined?(@main_process_pid) || @main_process_pid == Process.pid
    end

    # {[branch_id] => {[branch_part] => coverage}} --> uncovered location
    def uncovered_branches(coverage)
      sum = {}
      coverage.each_value do |branch|
        branch.filter_map do |part, c|
          location = [part[2], part[3] + 1, part[4], part[5] + 1] # locations can be duplicated
          type = part[0]
          info = (sum[location] ||= [0, nil])
          info[0] += c
          info[1] = type if type == :else # only else is important to track since it often is not in the code
        end
      end

      # keep location and type of missing coverage
      sum.filter_map { |k, v| k + [v[1]] if v[0] == 0 }
    end

    def default_tests
      glob("{test,spec}/**/*_{test,spec}.rb")
    end

    def glob(pattern)
      Dir["#{root}/#{pattern}"].map! { |f| f.sub("#{root}/", '') }
    end

    # @returns [Integer] 1-based line numbers that are inside :nocov: or simplecov:disable blocks
    # categories (line/branch/method) are ignored, every disable ignores lines and branches
    # unclosed simplecov:disable runs until end of file, like simplecov
    def nocov_line_numbers(content)
      nocov = false
      disabled = false
      content.each_with_index.filter_map do |line, index|
        # marker lines themselves cannot be uncovered since they are only comments
        if line.match?(NOCOV_MARKER)
          nocov = !nocov # toggle
          nil
        elsif line.match?(SIMPLECOV_DISABLE_BLOCK_MARKER)
          disabled = true
          nil
        elsif line.match?(SIMPLECOV_ENABLE_BLOCK_MARKER)
          disabled = false
          nil
        elsif nocov || disabled
          index + 1
        end
      end
    end

    def indexes(list, find)
      list.each_with_index.filter_map { |v, i| i if v == find }
    end

    # do not ask for coverage when SimpleCov already does or it conflicts
    def coverage_results
      if defined?(SimpleCov) && (result = simplecov_result)
        result = result.original_result
        # singlecov 1.18+ puts string "lines" into the result that we cannot read
        if result.each_value.first.is_a?(Hash)
          result = result.transform_values { |v| v.transform_keys(&:to_sym) }
        end
        result
      else
        Coverage.result
      end
    end

    # simplecov 1.x keeps the result in current_run, older versions in @result
    def simplecov_result
      if SimpleCov.respond_to?(:current_run)
        SimpleCov.current_run.result
      else
        SimpleCov.instance_variable_get(:@result)
      end
    end

    # start recording before classes are loaded or nothing can be recorded
    # SimpleCov might start coverage again, but that does not hurt ...
    def start_coverage_recording
      require 'coverage'
      if @branches
        Coverage.start(lines: true, branches: true)
      else
        Coverage.start(lines: true)
      end
    end

    # not running rake or a whole folder
    def running_single_file?
      COVERAGES.size == 1
    end

    # @return [Boolean] false when coverage is missing
    def minitest_report_passed?(options)
      return true if minitest_running_subset_of_tests?(options[:args].to_s.split, options)

      report_at_exit != false # nil when disabled
    end

    # do not record or verify when only running selected tests since it would be missing data
    def minitest_running_subset_of_tests?(argv, options)
      # via parsed options: -n is :filter in MT 5 or :include in MT 6, -e is :exclude
      options[:filter] || options[:include] || options[:exclude] ||

      # via direct option (ruby test.rb -n /foo/)
      # or `minitest foo.rb:123` which is translated to -n
      argv.map { |a| a.split('=', 2).first }.intersect?(['-n', '--name', '-l', '--line']) ||

      # via testrbl, mtest, or rails with direct line number (mtest test.rb:123)
      (argv.first =~ /:\d+\Z/) ||

      # via rails test which preloads mintest, removes ARGV and fills options
      (
        defined?(Minitest.reporter) &&
        Minitest.reporter &&
        (reporter = Minitest.reporter.reporters.first) &&
        (reporter.options[:filter] || reporter.options[:include]) # MT 5 vs MT 6
      ) ||

      # via rails 8.1+ test with line numbers, which rails filters itself
      (
        defined?(Rails::TestUnit::Runner) &&
        Rails::TestUnit::Runner.filters.any? { |_file, lines| lines.any? }
      )
    end

    # maxitest fit/fdescribe/fcontext are declared after setup, so this can only be checked when reporting
    def focused_tests?
      defined?(Maxitest::Focus) && Maxitest::Focus.active?
    end

    def rspec_running_subset_of_tests?
      ARGV.intersect?(['-t', '--tag', '-e', '--example']) || ARGV.any? { |a| a =~ /:\d+$|\[[\d:]+\]$/ }
    end

    # code stolen from SimpleCov
    def override_at_exit
      at_exit do
        exit_status = if $! # was an exception thrown?
          # if it was a SystemExit, use the accompanying status
          # otherwise set a non-zero status representing termination by
          # some other exception (see github issue 41)
          $!.is_a?(SystemExit) ? $!.status : 1
        else
          # Store the exit status of the test run since it goes away
          # after calling the at_exit proc...
          0
        end

        yield exit_status, $!

        # Force exit with stored status (see github issue #5)
        # unless it's nil or 0 (see github issue #281)
        Kernel.exit exit_status if exit_status && exit_status > 0
      end
    end

    def ensure_covered_file(file)
      if file
        raise "Use paths relative to project root." if file.start_with?("/")
        raise "#{file} does not exist, use paths relative to project root." unless File.exist?("#{root}/#{file}")
      else
        file = guess_covered_file(caller[1])
        if file.start_with?("/")
          raise "Found file #{file} which is not relative to the root #{root}.\nUse `SingleCov.covered! file: 'target_file.rb'` to set covered file location."
        elsif !File.exist?("#{root}/#{file}")
          raise "Tried to guess covered file as #{file}, but it does not exist.\nUse `SingleCov.covered! file: 'target_file.rb'` to set covered file location."
        end
      end

      file
    end

    def bad_coverage_error(file, expected_uncovered, uncovered)
      details = "(#{uncovered.size} current vs #{expected_uncovered} configured)"
      if expected_uncovered > uncovered.size
        if running_single_file?
          warning "#{file} has less uncovered lines #{details}, decrement configured uncovered"
        end
      else
        [
          "#{file} new uncovered lines introduced #{details}",
          red("Lines missing coverage:"),
          *uncovered.map do |line_start, char_start, line_end, char_end, type|
            if char_start # branch coverage
              if line_start == line_end
                "#{file}:#{line_start}:#{char_start}-#{char_end}"
              else # possibly unreachable since branches always seem to be on the same line
                "#{file}:#{line_start}:#{char_start}-#{line_end}:#{char_end}"
              end + (type ? " # #{type}" : "")
            else
              "#{file}:#{line_start}"
            end
          end
        ]
      end
    end

    def warning(msg)
      "#{msg}?"
    end

    def warning?(msg)
      msg.end_with?("?")
    end

    def red(text)
      if $stdin.tty?
        "\e[31m#{text}\e[0m"
      else
        text
      end
    end

    def no_coverage_error(file)
      if $LOADED_FEATURES.include?("#{root}/#{file}")
        # we cannot enforce $LOADED_FEATURES during covered! since it would fail when multiple files are loaded
        "#{file} was expected to be covered, but was already loaded before coverage started, which makes it uncoverable."
      else
        "#{file} was expected to be covered, but was never loaded."
      end
    end

    def guess_covered_file(test)
      file = test.dup

      # remove caller junk to get nice error messages when something fails
      file.sub!(/\.rb\b.*/, '.rb')

      # resolve all kinds of relativity
      file = File.expand_path(file)

      # remove project root
      file.sub!("#{root}/", '')

      # preserve subfolders like foobar/test/xxx_test.rb -> foobar/lib/xxx_test.rb
      subfolder, file_part = file.split(%r{(?:^|/)(?:test|spec)/}, 2)
      unless file_part
        raise "#{file} includes neither 'test' nor 'spec' folder ... unable to resolve"
      end

      without_ignored_prefixes file_part do
        # rails things live in app
        file_part[0...0] =
          if file_part =~ /^(?:#{RAILS_APP_FOLDERS.map { |f| Regexp.escape(f) }.join('|')})\//
            "app/"
          elsif file_part.start_with?("lib/") # don't add lib twice
            ""
          else # everything else lives in lib
            "lib/"
          end

        # remove test extension
        if !file_part.sub!(/_(?:test|spec)\.rb\b.*/, '.rb') && !file_part.sub!('/test_', "/")
          raise "Unable to remove test extension from #{file} ... /test_, _test.rb and _spec.rb are supported"
        end
      end

      # put back the subfolder
      file_part[0...0] = "#{subfolder}/" unless subfolder.empty?

      file_part = @rewrite.call(file_part) if defined?(@rewrite) && @rewrite

      file_part
    end

    def root
      @root ||= (defined?(Bundler) && Bundler.root.to_s.sub(/\/gemfiles$/, '')) || Dir.pwd
    end

    def generate_report(results)
      return unless (report = coverage_report)

      # not a hard dependency for the whole library
      require "json"
      require "fileutils"

      used = COVERAGES.map { |f, _| "#{root}/#{f}" }
      covered = results.slice(*used)

      if coverage_report_lines
        covered = covered.transform_values { |v| v.is_a?(Hash) ? v.fetch(:lines) : v }
      end

      # chose "Minitest" because it is what simplecov uses for reports and "Unit Tests" makes sonarqube break
      data = JSON.pretty_generate(
        "Minitest" => { "coverage" => covered, "timestamp" => Time.now.to_i }
      )
      FileUtils.mkdir_p(File.dirname(report))
      File.write report, data
    end

    # file_part is modified during yield so we have to make sure to also modify in place
    def without_ignored_prefixes(file_part)
      folders = file_part.split('/')
      return yield unless PREFIXES_TO_IGNORE.include?(folders.first)

      prefix = folders.shift
      file_part.replace folders.join('/')

      yield

      file_part[0...0] = "#{prefix}/"
    end
  end
end

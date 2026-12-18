# frozen_string_literal: true

# Copyright 2026 Google LLC
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

require "minitest/autorun"
require "fileutils"
require "json"
require "open3"
require "rbconfig"
require "tempfile"
require "tmpdir"

require_relative "../toys/gapic/.lib/subprocess_tools"

module SubprocessToolsTestHelpers
  SUBPROCESS_TOOLS_PATH = File.expand_path "../toys/gapic/.lib/subprocess_tools.rb", __dir__
  TOYS_GAPIC_DIR = File.expand_path "../toys/gapic", __dir__
  TOYS_GAPIC_LIB_DIR = File.expand_path "../toys/gapic/lib", __dir__

  FakeContext = Struct.new(
    :args, :context_directory, :generate_output, :override_libs, :warnings,
    :seed, :verbosity, :include_name, :exclude_name, :expand_globs,
    :preload_code, :tests, :recorded_execs, keyword_init: true
  ) do
    def exec cmd, **opts
      sep_idx = cmd.index "--"
      script_path = sep_idx ? cmd[sep_idx + 1] : nil
      script_content = script_path && File.file?(script_path) ? File.read(script_path) : nil
      recorded_execs << { cmd: cmd, opts: opts, script_content: script_content }
    end
  end

  class FakeDsl
    attr_reader :included
    attr_reader :flags
    attr_reader :remaining

    def initialize
      @included = []
      @flags = []
      @remaining = []
    end

    def include name, **opts
      @included << [name, opts]
    end

    def flag name, *specs, **opts
      @flags << { name: name, specs: specs, opts: opts }
    end

    def remaining_args name, **opts
      @remaining << { name: name, opts: opts }
    end
  end

  def build_minitest_context **overrides
    defaults = {
      context_directory: Dir.pwd, warnings: true, verbosity: 0,
      tests: [], expand_globs: false, recorded_execs: []
    }
    FakeContext.new(**defaults.merge(overrides))
  end

  def clean_unbundled_env extra = {}
    env = {}
    ENV.each_key do |k|
      env[k] = nil if k.start_with?("BUNDLE_", "BUNDLER_") || ["RUBYOPT", "RUBYLIB"].include?(k)
    end
    env.merge extra
  end

  def capture_unbundled cmd, chdir: Dir.pwd, extra_env: {}
    env = clean_unbundled_env extra_env
    if defined?(::Bundler) && ::Bundler.respond_to?(:with_unbundled_env)
      ::Bundler.with_unbundled_env { Open3.capture3 env, *cmd, chdir: chdir }
    else
      Open3.capture3 env, *cmd, chdir: chdir
    end
  end

  def run_clean_ruby args, chdir: Dir.pwd, extra_env: {}
    out, err, status = capture_unbundled [RbConfig.ruby, *args], chdir: chdir, extra_env: extra_env
    assert status.success?, "Ruby command failed (#{args.inspect}):\n#{out}\n#{err}"
    out
  end

  def verify_loader_syntax script
    out, err, status = capture_unbundled [RbConfig.ruby, "-w", "-c", "-e", script]
    assert status.success?, "Generated Minitest loader failed syntax check:\n#{out}\n#{err}\nScript:\n#{script}"
  end

  def write_empty_gemfile dir
    File.write File.join(dir, "Gemfile"), "source \"https://rubygems.org\"\n"
  end

  def run_under_bundle_exec dir, rubylib: nil
    script = <<~RUBY
      require "json"
      require #{SUBPROCESS_TOOLS_PATH.inspect}
      bundler_rb = $LOADED_FEATURES.find { |p| p.end_with?("/bundler.rb") }
      ENV["RUBYLIB"] = [#{TOYS_GAPIC_LIB_DIR.inspect}, ENV["RUBYLIB"]].compact.join(File::PATH_SEPARATOR)
      ENV["GOOGLE_CLOUD_PROJECT"] = "proj-123"
      ENV["VISION_KEYFILE_JSON"] = "{}"
      ENV["GOOGLE_CLOUD_SAMPLES_TEST"] = "master"
      ENV["GOOGLE_CLOUD_KEYFILE_JSON"] = nil
      env = GapicSubprocessTools.unbundled_env("MT_COMPAT" => "true")
      puts JSON.generate(
        defined_bundler: defined?(::Bundler) ? true : false,
        bundler_dir: bundler_rb ? File.expand_path(File.dirname(bundler_rb)) : nil,
        unbundled_env: env
      )
    RUBY
    extra_env = { "GOOGLE_CLOUD_KEYFILE_JSON" => "stale-creds", "RUBYLIB" => rubylib }
    out, err, status = capture_unbundled ["bundle", "exec", RbConfig.ruby, "-e", script],
                                         chdir: dir, extra_env: extra_env
    assert status.success?, "bundle exec failed:\n#{out}\n#{err}"
    JSON.parse out
  end

  def run_unbundled_child_via_bundler dir
    child_script = <<~RUBY
      require "json"
      puts JSON.generate(defined_bundler: defined?(::Bundler) ? true : false, bundle_gemfile: ENV["BUNDLE_GEMFILE"],
        rubyopt: ENV["RUBYOPT"], project: ENV["GOOGLE_CLOUD_PROJECT"], deleted_key: ENV["GOOGLE_CLOUD_KEYFILE_JSON"],
        samples_test: ENV["GOOGLE_CLOUD_SAMPLES_TEST"], mt_compat: ENV["MT_COMPAT"], rubylib: ENV["RUBYLIB"])
    RUBY
    parent_script = <<~RUBY
      require "open3"
      require #{SUBPROCESS_TOOLS_PATH.inspect}
      ENV["RUBYLIB"] = [#{TOYS_GAPIC_LIB_DIR.inspect}, ENV["RUBYLIB"]].compact.join(File::PATH_SEPARATOR)
      ENV["GOOGLE_CLOUD_PROJECT"] = "proj-123"
      ENV["GOOGLE_CLOUD_SAMPLES_TEST"] = "master"
      ENV["GOOGLE_CLOUD_KEYFILE_JSON"] = nil
      env = GapicSubprocessTools.unbundled_env("MT_COMPAT" => "true")
      Bundler.with_unbundled_env do
        out, err, status = Open3.capture3(env, #{RbConfig.ruby.inspect}, "-e", #{child_script.inspect})
        abort err unless status.success?
        puts out
      end
    RUBY
    out, err, status = capture_unbundled ["bundle", "exec", RbConfig.ruby, "-e", parent_script],
                                         chdir: dir, extra_env: { "GOOGLE_CLOUD_KEYFILE_JSON" => "stale-creds" }
    assert status.success?, "bundle exec child test failed:\n#{out}\n#{err}"
    JSON.parse out
  end

  def write_sample_tests dir
    FileUtils.mkdir_p File.join(dir, "lib")
    FileUtils.mkdir_p File.join(dir, "test")
    File.write File.join(dir, "test", "alpha_test.rb"), <<~RUBY
      raise "preload missing" unless ENV["PRELOAD_OK"] == "yes"
      class AlphaTest < Minitest::Test
        def test_alpha
          assert true
        end

        def test_beta
          assert false
        end
      end
    RUBY
  end

  def setup_toys_shim_workspace dir
    bin_dir = File.join dir, "bin"
    FileUtils.mkdir_p bin_dir
    FileUtils.mkdir_p File.join(dir, "samples")
    log_file = File.join dir, "bundle_calls.jsonl"
    shim_path = File.join bin_dir, "bundle"
    File.write shim_path, <<~RUBY
      #!#{RbConfig.ruby}
      require "json"
      sep_idx = ARGV.index("--")
      script_path = sep_idx ? ARGV[sep_idx + 1] : nil
      script_content = script_path && File.file?(script_path) ? File.read(script_path) : nil
      File.open(#{log_file.inspect}, "a") do |f|
        f.puts JSON.generate(argv: ARGV, pwd: Dir.pwd, env: ENV.to_h, script_content: script_content)
      end
    RUBY
    File.chmod 0o755, shim_path
    File.write File.join(dir, ".toys.rb"), "load #{TOYS_GAPIC_DIR.inspect}\n"
    File.write File.join(dir, ".repo-metadata.json"), '{"ruby-cloud-env-prefix": "TESTSVC"}'
  end

  def run_toys_shim dir, *args, extra_env: {}
    log_file = File.join dir, "bundle_calls.jsonl"
    FileUtils.rm_f log_file
    path_env = "#{File.join dir, 'bin'}#{File::PATH_SEPARATOR}#{ENV['PATH']}"
    out, err, status = capture_unbundled ["toys", *args],
                                         chdir: dir, extra_env: extra_env.merge("PATH" => path_env)
    assert status.success?, "toys #{args.join ' '} failed:\n#{out}\n#{err}"
    File.readlines(log_file).map { |line| JSON.parse line }
  end
end

class SubprocessToolsTest < Minitest::Test
  include SubprocessToolsTestHelpers

  def test_unbundled_env_without_bundler_loaded
    script = <<~RUBY
      require "json"
      require #{SUBPROCESS_TOOLS_PATH.inspect}
      result = {
        defined_bundler: defined?(::Bundler) ? true : false,
        empty: GapicSubprocessTools.unbundled_env,
        extra: GapicSubprocessTools.unbundled_env("MT_COMPAT" => "true", "GOOGLE_CLOUD_SAMPLES_TEST" => "master")
      }
      puts JSON.generate(result)
    RUBY
    data = JSON.parse run_clean_ruby(["-e", script])
    refute data["defined_bundler"]
    assert_nil data["empty"]
    assert_equal({ "MT_COMPAT" => "true", "GOOGLE_CLOUD_SAMPLES_TEST" => "master" }, data["extra"])
  end

  def test_unbundled_env_with_bundler_strips_bundler_and_preserves_env_mutations
    Dir.mktmpdir do |dir|
      write_empty_gemfile dir
      data = run_under_bundle_exec dir, rubylib: "/user/custom/lib"
      assert data["defined_bundler"]
      assert_preserved_unbundled_env data
    end
  end

  def test_unbundled_env_child_process_receives_mutations_and_deletions_without_bundler
    Dir.mktmpdir do |dir|
      write_empty_gemfile dir
      child = run_unbundled_child_via_bundler dir
      assert_equal false, child["defined_bundler"]
      assert_nil child["bundle_gemfile"]
      assert_nil child["rubyopt"]
      assert_equal "proj-123", child["project"]
      assert_nil child["deleted_key"]
      assert_equal "master", child["samples_test"]
      assert_equal "true", child["mt_compat"]
      assert_includes child["rubylib"].to_s.split(File::PATH_SEPARATOR), TOYS_GAPIC_LIB_DIR
    end
  end

  def test_configure_minitest_flags_registers_exec_and_flags
    dsl = FakeDsl.new
    GapicSubprocessTools.configure_minitest_flags dsl
    assert_equal [[:exec, { e: true }]], dsl.included
    flag_names = dsl.flags.map { |f| f[:name] }
    remaining_names = dsl.remaining.map { |r| r[:name] }
    assert_equal [:seed, :warnings, :include_name, :exclude_name, :expand_globs, :preload_code, :override_libs],
                 flag_names
    assert_equal [:tests], remaining_names
  end

  def test_run_minitest_command_and_loader_with_default_globs
    ctx = build_minitest_context verbosity: 1, seed: 42, include_name: "/foo/", exclude_name: "slow"
    GapicSubprocessTools.run_minitest ctx, default_libs: ["lib", "test"], default_files: ["test/**/*_test.rb"]
    exec_call = ctx.recorded_execs.first
    cmd = exec_call[:cmd]
    assert_equal ["bundle", "exec", "ruby", "-Ilib#{File::PATH_SEPARATOR}test", "-w", "--"], cmd[0, 6]
    assert cmd[6].end_with?(".rb"), "Expected Tempfile script path at index 6, got #{cmd[6].inspect}"
    assert_equal ["--seed", "42", "--verbose", "--name", "/foo/", "--exclude", "slow"], cmd[7..]
    loader = exec_call[:script_content]
    verify_loader_syntax loader
    assert_includes loader, 'require g.tr("-", "/") if Gem.loaded_specs.key? g'
    assert_includes loader, '["minitest", "minitest-mock", "minitest-focus", "minitest-rg"]'
    assert_includes loader, 'require "minitest/autorun"'
    assert_includes loader, "Dir.glob pattern"
    assert_includes loader, '["test/**/*_test.rb"].each'
  end

  def test_run_minitest_positional_files_vs_expand_globs_and_no_warnings
    ctx = build_minitest_context(
      warnings: false, override_libs: ["spec"], preload_code: "PRELOAD_HIT = true",
      tests: ["test/a_test.rb", "test/b_test.rb"], expand_globs: false
    )
    GapicSubprocessTools.run_minitest ctx, default_libs: ["lib"], default_files: ["test/**/*_test.rb"]
    exec_call = ctx.recorded_execs.first
    cmd = exec_call[:cmd]
    assert_equal ["bundle", "exec", "ruby", "-Ispec", "--"], cmd[0, 5]
    refute_includes cmd[0..4], "-w"
    assert cmd[5].end_with?(".rb")
    assert_empty cmd[6..]
    loader = exec_call[:script_content]
    verify_loader_syntax loader
    assert_includes loader, "PRELOAD_HIT = true"
    refute_includes loader, "Dir.glob"
    assert_includes loader, '["test/a_test.rb", "test/b_test.rb"].each'

    glob_ctx = build_minitest_context tests: ["test/*_test.rb"], expand_globs: true
    GapicSubprocessTools.run_minitest glob_ctx, default_libs: ["lib"], default_files: ["test/**/*_test.rb"]
    assert_includes glob_ctx.recorded_execs.first[:script_content], "did not match anything"
  end

  def test_minitest_loader_executes_ruby_tests_with_double_dash_flags
    Dir.mktmpdir do |dir|
      write_sample_tests dir
      ctx = build_minitest_context(
        context_directory: dir, verbosity: 1, seed: 123, include_name: "test_alpha",
        preload_code: "ENV['PRELOAD_OK'] = 'yes'"
      )
      GapicSubprocessTools.run_minitest ctx, default_libs: ["lib", "test"], default_files: ["test/**/*_test.rb"]
      exec_call = ctx.recorded_execs.first
      Tempfile.create ["minitest-runner-", ".rb"] do |f|
        f.write exec_call[:script_content]
        f.close
        ruby_args = exec_call[:cmd][3..].map { |arg| arg.end_with?(".rb") ? f.path : arg }
        out = run_clean_ruby ruby_args, chdir: dir
        assert_includes out, "Run options: --seed 123 --verbose --name test_alpha"
        assert_includes out, "AlphaTest#test_alpha"
        refute_includes out, "test_beta"
      end
    end
  end

  def test_run_rubocop_and_run_yardoc_commands
    rubocop_ctx = FakeContext.new args: ["--verbose", "-a", "--only", "Style/StringLiterals"],
                                  context_directory: "/tmp/gem", recorded_execs: []
    GapicSubprocessTools.run_rubocop rubocop_ctx
    assert_equal ["bundle", "exec", "rubocop", "--verbose", "-a", "--only", "Style/StringLiterals"],
                 rubocop_ctx.recorded_execs.first[:cmd]
    assert_equal "/tmp/gem", rubocop_ctx.recorded_execs.first[:opts][:chdir]

    yard_ctx = FakeContext.new generate_output: false, context_directory: "/tmp/gem", recorded_execs: []
    GapicSubprocessTools.run_yardoc yard_ctx
    assert_equal ["bundle", "exec", "yard", "doc", "--fail-on-warning", "--no-output"],
                 yard_ctx.recorded_execs.first[:cmd]

    yard_out_ctx = FakeContext.new generate_output: true, context_directory: "/tmp/gem", recorded_execs: []
    GapicSubprocessTools.run_yardoc yard_out_ctx
    assert_equal ["bundle", "exec", "yard", "doc", "--fail-on-warning"],
                 yard_out_ctx.recorded_execs.first[:cmd]
  end

  def test_toys_gapic_cli_tools_end_to_end_with_bundle_shim
    Dir.mktmpdir do |dir|
      setup_toys_shim_workspace dir
      verify_toys_rubocop_and_yardoc dir
      verify_toys_minitest dir
      verify_toys_bundle dir
      verify_toys_integration_env_propagation dir
    end
  end

  def test_toys_gapic_supports_ruby_release_toys_version
    toys_rb = File.read File.join(TOYS_GAPIC_DIR, ".toys.rb")
    match = toys_rb.match(/toys_version!\s+"([^"]+)"/)
    assert match, "Expected toys_version! directive in toys/gapic/.toys.rb"
    req = Gem::Requirement.new match[1]
    assert req.satisfied_by?(Gem::Version.new("0.15.6")),
           "toys/gapic/.toys.rb requires #{match[1].inspect}, breaking ruby-release TOYS_VERSION=0.15.6"
  end

  def test_exec_unbundled_branches_on_toys_core_version
    script = <<~RUBY
      require "json"
      module Toys
        CORE_VERSION = "0.15.6"
      end
      require #{SUBPROCESS_TOOLS_PATH.inspect}
      calls = []
      ctx = Object.new
      ctx.define_singleton_method(:exec) do |cmd, **opts|
        calls << { cmd: cmd, opts: opts, bundler_gemfile: ENV["BUNDLE_GEMFILE"] }
      end
      ENV["GOOGLE_CLOUD_PROJECT"] = "p1"
      GapicSubprocessTools.exec_unbundled(
        ctx, ["bundle", "install"], extra_env: { "MT_COMPAT" => "true" }, chdir: "/tmp"
      )
      puts JSON.generate(calls.first)
    RUBY
    Dir.mktmpdir do |dir|
      write_empty_gemfile dir
      assert_legacy_toys_exec_unbundled script, dir
    end
  end

  private

  def assert_legacy_toys_exec_unbundled script, dir
    res = JSON.parse run_clean_ruby(["-e", script])
    refute res["opts"].key?("unbundle")
    assert_equal "/tmp", res["opts"]["chdir"]
    assert_equal({ "MT_COMPAT" => "true" }, res["opts"]["env"])

    out, err, status = capture_unbundled ["bundle", "exec", RbConfig.ruby, "-e", script], chdir: dir
    assert status.success?, "bundle exec legacy toys fallback failed:\n#{out}\n#{err}"
    bundled_res = JSON.parse out
    refute bundled_res["opts"].key?("unbundle")
    assert_nil bundled_res["bundler_gemfile"]
    assert_equal "p1", bundled_res["opts"]["env"]["GOOGLE_CLOUD_PROJECT"]
  end

  def assert_preserved_unbundled_env data
    env = data["unbundled_env"]
    refute_nil env
    assert_equal "proj-123", env["GOOGLE_CLOUD_PROJECT"]
    assert_equal "{}", env["VISION_KEYFILE_JSON"]
    assert_equal "master", env["GOOGLE_CLOUD_SAMPLES_TEST"]
    assert_equal "true", env["MT_COMPAT"]
    assert env.key?("GOOGLE_CLOUD_KEYFILE_JSON"), "Expected deleted key to be explicitly nilled"
    assert_nil env["GOOGLE_CLOUD_KEYFILE_JSON"]
    refute env.key?("BUNDLE_GEMFILE")
    refute env.key?("BUNDLER_SETUP")
    refute env.key?("RUBYOPT")
    rubylib_entries = env["RUBYLIB"].split File::PATH_SEPARATOR
    assert_includes rubylib_entries, TOYS_GAPIC_LIB_DIR
    assert_includes rubylib_entries, "/user/custom/lib"
    refute_includes rubylib_entries, data["bundler_dir"]
  end

  def verify_toys_rubocop_and_yardoc dir
    rubocop_calls = run_toys_shim dir, "rubocop", "--verbose", "-a", "--only", "Style/StringLiterals"
    assert_equal ["exec", "rubocop", "--verbose", "-a", "--only", "Style/StringLiterals"], rubocop_calls.first["argv"]

    yard_no_out = run_toys_shim dir, "yardoc", "--verbose", "--no-output"
    assert_equal ["exec", "yard", "doc", "--fail-on-warning", "--no-output"], yard_no_out.first["argv"]

    yard_out = run_toys_shim dir, "yard", "--verbose"
    assert_equal ["exec", "yard", "doc", "--fail-on-warning"], yard_out.first["argv"]
  end

  def verify_toys_minitest dir
    test_calls = run_toys_shim dir, "test", "--verbose", "-n", "test_one", "--no-warnings"
    argv = test_calls.first["argv"]
    assert_equal ["exec", "ruby", "-Ilib#{File::PATH_SEPARATOR}test", "--"], argv[0, 4]
    assert argv[4].end_with?(".rb")
    assert_equal ["--verbose", "--name", "test_one"], argv[5..]
    assert_includes test_calls.first["script_content"], "test/**/*_test.rb"
    assert_includes test_calls.first["env"]["RUBYLIB"].split(File::PATH_SEPARATOR), TOYS_GAPIC_LIB_DIR
  end

  def verify_toys_bundle dir
    assert_equal ["install"], run_toys_shim(dir, "bundle").first["argv"]
    assert_equal ["update"], run_toys_shim(dir, "bundle", "--update").first["argv"]

    samples_calls = run_toys_shim dir, "samples-bundle", "--main"
    assert_equal ["install"], samples_calls.first["argv"]
    assert_equal "master", samples_calls.first["env"]["GOOGLE_CLOUD_SAMPLES_TEST"]
  end

  def verify_toys_integration_env_propagation dir
    FileUtils.mkdir_p File.join(dir, "acceptance")
    keyfile_path = File.join dir, "creds.json"
    File.write keyfile_path, '{"k":1}'
    smoke_calls = run_toys_shim dir, "integration", "_smoke"
    assert_equal ["exec", "ruby", "-Ilib#{File::PATH_SEPARATOR}acceptance", "-w", "--"],
                 smoke_calls.first["argv"][0, 5]
    assert smoke_calls.first["argv"][5].end_with?(".rb")
    assert_includes smoke_calls.first["script_content"], "acceptance/**/*smoke_test.rb"

    calls = run_toys_shim(
      dir, "integration", "--acceptance", "--project=my-proj", "--keyfile=#{keyfile_path}",
      extra_env: { "GOOGLE_CLOUD_KEYFILE_JSON" => "stale-creds" }
    )
    env = calls.first["env"]
    assert_equal "my-proj", env["GOOGLE_CLOUD_PROJECT"]
    assert_equal '{"k":1}', env["TESTSVC_KEYFILE_JSON"]
    refute env.key?("GOOGLE_CLOUD_KEYFILE_JSON")
  end
end

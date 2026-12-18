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

# Shared subprocess execution helpers for Toys tasks in `ruby-common-tools`
# and downstream `toys/gapic` consumers.
module GapicSubprocessTools
  BUNDLER_ENV_KEYS = ["BUNDLER_SETUP", "RUBYOPT", "RUBYLIB"].freeze
  private_constant :BUNDLER_ENV_KEYS

  # Builds an `env:` hash for `exec ..., unbundle: true` that preserves
  # tool-level `ENV` mutations (e.g. `RUBYLIB`, credential scrubbing,
  # `GOOGLE_CLOUD_PROJECT`, `*_KEYFILE_JSON`, `GOOGLE_CLOUD_SAMPLES_TEST`) even
  # when Toys is invoked under `bundle exec` (where `Bundler.with_unbundled_env`
  # otherwise reverts `ENV` to `ORIGINAL_ENV`).
  #
  # @param extra_env [Hash{String=>String,nil}] Additional env overrides.
  # @return [Hash{String=>String,nil},nil]
  def self.unbundled_env extra_env = {}
    unless defined?(::Bundler)
      return extra_env.empty? ? nil : extra_env
    end

    base = ::Bundler.respond_to?(:unbundled_env) ? ::Bundler.unbundled_env : {}
    env = {}
    collect_deleted_env_keys base, env
    collect_changed_env_keys base, env
    apply_unbundled_rubylib base, env
    env.merge! extra_env
    env.empty? ? nil : env
  end

  # Configures standard Minitest CLI flags and `exec` mixin on a Toys tool.
  #
  # @param tool_dsl [Toys::ToolDefinition] Tool definition DSL context.
  # @return [void]
  def self.configure_minitest_flags tool_dsl
    tool_dsl.include :exec, e: true
    tool_dsl.flag :seed, "-s", "--seed SEED", desc: "Sets random seed."
    tool_dsl.flag :warnings, "-w", "--[no-]warnings", default: true,
                  desc: "Turn on Ruby warnings (defaults to true)"
    tool_dsl.flag :include_name, "-i", "-n", "--include PATTERN", "--name PATTERN",
                  desc: "Include /regexp/ or string for run."
    tool_dsl.flag :exclude_name, "-e", "-x", "--exclude PATTERN",
                  desc: "Exclude /regexp/ or string from run."
    tool_dsl.flag :expand_globs, "--globs", "--expand-globs",
                  desc: "Expand any literal globs in the test file arguments."
    tool_dsl.flag :preload_code, "--preload-code CODE",
                  desc: "Ruby code to execute before loading tests."
    tool_dsl.flag :override_libs, "--libs PATH", handler: :push,
                  desc: "Override the test library paths."
    tool_dsl.remaining_args :tests, complete: :file_system,
                            desc: "Paths to the test files to load (defaults to all tests)"
  end

  # Executes `cmd` in an unbundled subprocess, preserving tool-level `ENV`
  # mutations even under `bundle exec toys`. Uses Toys' `:unbundle` option on
  # `toys-core >= 0.21` and falls back to `Bundler.with_unbundled_env` on
  # older `toys-core` releases (such as `0.15.6` in `ruby-release`).
  #
  # @param context [Toys::Context] Executing tool context.
  # @param cmd [Array<String>] Command argv.
  # @param extra_env [Hash{String=>String,nil}] Additional env overrides.
  # @param chdir [String,nil] Working directory for the command.
  # @return [Toys::Utils::Exec::Result]
  def self.exec_unbundled context, cmd, extra_env: {}, chdir: nil
    resolved_env = unbundled_env extra_env
    opts = {}
    opts[:env] = resolved_env if resolved_env
    opts[:chdir] = chdir if chdir
    if unbundle_supported?
      context.exec cmd, **opts, unbundle: true
    elsif defined?(::Bundler) && ::Bundler.respond_to?(:with_unbundled_env)
      ::Bundler.with_unbundled_env do
        context.exec cmd, **opts
      end
    else
      context.exec cmd, **opts
    end
  end

  # Runs RuboCop in an unbundled `bundle exec` subprocess, forwarding raw args.
  #
  # @param context [Toys::Context] Executing tool context.
  # @return [void]
  def self.run_rubocop context
    exec_unbundled context,
                   ["bundle", "exec", "rubocop", *context.args],
                   chdir: context.context_directory || ::Dir.getwd
  end

  # Runs YARDoc in an unbundled `bundle exec` subprocess.
  #
  # @param context [Toys::Context] Executing tool context.
  # @return [void]
  def self.run_yardoc context
    cmd = ["bundle", "exec", "yard", "doc", "--fail-on-warning"]
    cmd << "--no-output" unless context.generate_output
    exec_unbundled context, cmd, chdir: context.context_directory || ::Dir.getwd
  end

  # Runs Minitest in an unbundled `bundle exec ruby` subprocess.
  #
  # @param context [Toys::Context] Executing tool context.
  # @param default_libs [Array<String>] Default `$LOAD_PATH` entries.
  # @param default_files [Array<String>] Default test file glob patterns.
  # @return [void]
  def self.run_minitest context, default_libs:, default_files:
    require "tempfile"
    libs = context.override_libs || default_libs
    base_cmd = ["bundle", "exec", "ruby"]
    base_cmd << "-I#{libs.join ::File::PATH_SEPARATOR}" unless libs.empty?
    base_cmd << "-w" if context.warnings
    ::Tempfile.create ["toys-minitest-script-", ".rb"] do |script_file|
      script_file.write minitest_loader_script(context, default_files)
      script_file.close
      cmd = [*base_cmd, "--", script_file.path, *minitest_args(context)]
      exec_unbundled context, cmd, chdir: context.context_directory || ::Dir.getwd
    end
  end

  def self.unbundle_supported?
    defined?(::Toys::CORE_VERSION) &&
      ::Gem::Version.new(::Toys::CORE_VERSION) >= ::Gem::Version.new("0.21")
  end
  private_class_method :unbundle_supported?

  def self.bundler_managed_key? key
    key.start_with?("BUNDLE_", "BUNDLER_") || BUNDLER_ENV_KEYS.include?(key)
  end
  private_class_method :bundler_managed_key?

  def self.collect_deleted_env_keys base, env
    base.each_key do |key|
      next if bundler_managed_key? key
      env[key] = nil unless ::ENV.key? key
    end
  end
  private_class_method :collect_deleted_env_keys

  def self.collect_changed_env_keys base, env
    ::ENV.each do |key, val|
      next if bundler_managed_key? key
      env[key] = val if base[key] != val
    end
  end
  private_class_method :collect_changed_env_keys

  def self.apply_unbundled_rubylib base, env
    current = ::ENV["RUBYLIB"]
    if current
      bundler_rb = $LOADED_FEATURES.find { |path| path.end_with? "/bundler.rb" }
      bundler_dir = bundler_rb ? ::File.expand_path(::File.dirname(bundler_rb)) : nil
      paths = current.split(::File::PATH_SEPARATOR).reject do |path|
        path.empty? || (bundler_dir && ::File.expand_path(path) == bundler_dir)
      end
      cleaned = paths.empty? ? nil : paths.join(::File::PATH_SEPARATOR)
      env["RUBYLIB"] = cleaned if cleaned != base["RUBYLIB"]
    elsif base.key? "RUBYLIB"
      env["RUBYLIB"] = nil
    end
  end
  private_class_method :apply_unbundled_rubylib

  def self.minitest_args context
    args = []
    args.push "--seed", context.seed.to_s if context.seed
    args << "--verbose" if context.verbosity.positive?
    args.push "--name", context.include_name if context.include_name
    args.push "--exclude", context.exclude_name if context.exclude_name
    args
  end
  private_class_method :minitest_args

  def self.minitest_loader_script context, default_files
    tests = context.tests
    patterns = tests.empty? ? default_files : tests
    glob_mode = tests.empty? || context.expand_globs
    warn_per_pattern = !tests.empty? && context.expand_globs
    lines = [
      '["minitest", "minitest-mock", "minitest-focus", "minitest-rg"].each do |g|',
      '  require g.tr("-", "/") if Gem.loaded_specs.key? g',
      "end",
      'require "minitest/autorun"'
    ]
    lines << context.preload_code if context.preload_code
    lines.concat minitest_file_loader_lines(patterns, glob_mode, warn_per_pattern)
    lines.join "\n"
  end
  private_class_method :minitest_loader_script

  def self.minitest_file_loader_lines patterns, glob_mode, warn_per_pattern
    if glob_mode
      [
        "files = []",
        "#{patterns.inspect}.each do |pattern|",
        "  matches = Dir.glob pattern",
        ("  warn \"Glob \#{pattern.inspect} did not match anything\" if matches.empty?" if warn_per_pattern),
        "  files.concat matches",
        "end",
        ("warn \"No test files matched any of the configured patterns\" if files.empty?" unless warn_per_pattern),
        "files.uniq.each do |path|",
        "  abort \"Unable to load test: \#{path}\" unless File.file?(path) && File.readable?(path)",
        "  load File.expand_path(path)",
        "end"
      ].compact
    else
      [
        "#{patterns.inspect}.each do |path|",
        "  abort \"Unable to load test: \#{path}\" unless File.file?(path) && File.readable?(path)",
        "  load File.expand_path(path)",
        "end"
      ]
    end
  end
  private_class_method :minitest_file_loader_lines
end

# frozen_string_literal: true

# Copyright 2023 Google LLC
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

toys_version! ">= 0.15.3"

require_relative ".lib/subprocess_tools"

# Prepend the nested lib directory to the RUBYLIB search path.
# This ensures that test suites or subprocesses spawned by Toys tasks (such as
# test runs or conformance tests) can load "gapic/minitest_junit_preloader"
# without requiring client gems to declare ruby-common-tools in their Gemfiles.
lib_path = File.expand_path "lib", __dir__
ENV["RUBYLIB"] = [lib_path, ENV["RUBYLIB"]].compact.join File::PATH_SEPARATOR

expand :clean, paths: :gitignore

tool "rubocop" do
  desc "Run rubocop on the current project."
  include :exec, e: true
  disable_argument_parsing

  def run
    GapicSubprocessTools.run_rubocop self
  end
end

tool "yardoc" do
  desc "Run yardoc on the current project."
  include :exec, e: true
  flag :generate_output, "--[no-]output", default: true, desc: "Whether to generate output"

  def run
    GapicSubprocessTools.run_yardoc self
  end
end

tool "yard", delegate_to: "yardoc"

expand :gem_build

expand :gem_build, name: "install", install_gem: true

tool "test" do
  desc "Run minitest-based tests for the current project."
  GapicSubprocessTools.configure_minitest_flags self

  def run
    GapicSubprocessTools.run_minitest self, default_libs: ["lib", "test"], default_files: ["test/**/*_test.rb"]
  end
end

tool "bundle" do
  flag :update, desc: "Update rather than install the bundle"

  include :exec, e: true

  def run
    GapicSubprocessTools.exec_unbundled(
      self,
      ["bundle", update ? "update" : "install"],
      chdir: context_directory || ::Dir.getwd
    )
  end
end

tool "acceptance" do
  desc "Run integration acceptance tests"

  flag :project, "--project=PROJECT", desc: "The project for integration tests"
  flag :keyfile, "--keyfile=KEYFILE", desc: "Credentials JSON file or content"

  def run
    exit cli.run("integration", *args, "--acceptance")
  end
end

tool "smoke" do
  desc "Run integration smoke tests"

  flag :project, "--project=PROJECT", desc: "The project for integration tests"
  flag :keyfile, "--keyfile=KEYFILE", desc: "Credentials JSON file or content"

  def run
    exit cli.run("integration", *args, "--smoke")
  end
end

tool "samples-latest" do
  flag :project, "--project=PROJECT", desc: "The project for integration tests"
  flag :keyfile, "--keyfile=KEYFILE", desc: "Credentials JSON file or content"
  flag :samples_bundle_update, desc: "Update rather than install the samples bundle"

  def run
    exit cli.run("integration", *args, "--samples-latest")
  end
end

tool "samples-main" do
  flag :project, "--project=PROJECT", desc: "The project for integration tests"
  flag :keyfile, "--keyfile=KEYFILE", desc: "Credentials JSON file or content"
  flag :samples_bundle_update, desc: "Update rather than install the samples bundle"

  def run
    exit cli.run("integration", *args, "--samples-main")
  end
end

tool "samples-bundle" do
  desc "Install the bundle used for samples"

  flag :update, desc: "Update rather than install the bundle"
  flag :main_branch, "--[no-]main", desc: "Include the HEAD of the main branch instead of the latest client release"

  include :exec, e: true

  def run
    Dir.chdir context_directory
    unless File.directory? "samples"
      puts "No samples present"
      exit 0
    end
    GapicSubprocessTools.exec_unbundled(
      self,
      ["bundle", update ? "update" : "install"],
      extra_env: { "GOOGLE_CLOUD_SAMPLES_TEST" => main_branch ? "master" : "not_master" },
      chdir: File.join(context_directory, "samples")
    )
  end
end

# frozen_string_literal: true

# Copyright 2021 Google LLC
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

require_relative "../toys/gapic/.lib/subprocess_tools"

expand :clean, paths: :gitignore

tool "rubocop" do
  desc "Run rubocop on the current project."
  include :exec, e: true
  disable_argument_parsing

  def run
    GapicSubprocessTools.run_rubocop self
  end
end

tool "test" do
  desc "Run minitest-based tests for the current project."
  GapicSubprocessTools.configure_minitest_flags self

  def run
    GapicSubprocessTools.run_minitest self, default_libs: ["toys/gapic/lib"], default_files: ["test/**/*_test.rb"]
  end
end

tool "release" do
  load ::File.join(::File.dirname(__dir__), "toys", "release")
end

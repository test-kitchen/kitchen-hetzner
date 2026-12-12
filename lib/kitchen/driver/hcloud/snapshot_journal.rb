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

require "fileutils" unless defined?(FileUtils)
require "json" unless defined?(JSON)
require "tempfile" unless defined?(Tempfile)

module Kitchen
  module Driver
    module Hcloud
      # Kitchen persists create state, but does not save the result of publish.
      # Keep a receipt beside the ephemeral key, independent of the API token.
      class SnapshotJournal
        # @param root [String] the Kitchen project directory
        # @param identity [Hash] the source identity recorded at create
        def initialize(root, identity)
          request = identity[:request]
          raise ActionFailed, "Missing snapshot request identity" unless /\A[0-9a-f]{32}\z/.match?(request.to_s)

          @intent = identity.slice(:name, :owner, :request, :description).transform_keys(&:to_s)
          @dir = File.join(root, ".kitchen", "hetzner")
          @path = File.join(@dir, "#{request}.json")
        end

        # Create the initial receipt before a publish can be attempted.
        def start
          FileUtils.mkdir_p(@dir, mode: 0700)
          File.open(@path, "wx", 0600) do |file|
            file.write(JSON.generate(@intent.merge("phase" => "new")))
            file.fsync
          end
        end

        # Serialise publication with cleanup, including direct driver calls.
        def synchronise
          File.open("#{@path}.lock", File::RDWR | File::CREAT, 0600) do |lock|
            raise ActionFailed, "Snapshot operation already in progress" unless lock.flock(File::LOCK_EX | File::LOCK_NB)

            @record = JSON.parse(File.read(@path))
            raise ActionFailed, "Invalid snapshot receipt" unless valid?

            yield @record
          end
        rescue JSON::ParserError, SystemCallError
          raise ActionFailed.new("Check the local snapshot receipt before continuing", nil), cause: nil
        end

        # Atomically replace the receipt before performing the next operation.
        def save(phase, **fields)
          @record.merge!(fields.transform_keys(&:to_s), "phase" => phase)
          Tempfile.create("snapshot", @dir) do |file|
            file.write(JSON.generate(@record))
            file.fsync
            file.close
            File.rename(file.path, @path)
          end
        end

        private

        def valid?
          return false unless @record.is_a?(Hash) && @record.slice(*@intent.keys) == @intent
          return false unless %w{new submitted waiting ready failed}.include?(@record["phase"])
          return true unless %w{waiting ready}.include?(@record["phase"])

          return false unless @record["image"].is_a?(Integer) && @record["image"] > 0

          @record["action"].nil? || (@record["action"].is_a?(Integer) && @record["action"] > 0)
        end
      end
    end
  end
end

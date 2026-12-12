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

require_relative "snapshot_source"

module Kitchen
  module Driver
    module Hcloud
      # Record intent before any provider write. A partial builder must never
      # fall back to the unguarded teardown used by legacy server state.
      class SnapshotBuilder
        # @return [String] the expected server name
        attr_reader :name

        # @return [String] the ownership label unique to this create
        attr_reader :owner

        # Write the local receipt before issuing either create request.
        def initialize(config, instance, state, name)
          @state = state
          @name = name
          @owner = SecureRandom.hex(16)
          request = SecureRandom.hex(16)
          @identity = {
            owner: owner,
            request: request,
            name: name,
            instance: instance.name,
            description: SnapshotSource.description(config, instance),
          }
          SnapshotJournal.new(config[:kitchen_root] || Dir.pwd, @identity).start
          state[:hetzner_image_source] = @identity
        rescue SystemCallError
          raise ActionFailed.new("Could not record the Hetzner builder intent", nil), cause: nil
        end

        # Bind the bytes generated in memory to the planned key path.
        def record_key(key, path)
          @identity.merge!(key_fingerprint: key.fingerprint, path: path)
        end

        # Reject a malformed or unrelated reply before its ID reaches state.
        def record_server(server, action)
          unless server.is_a?(Hash) && server["id"].is_a?(Integer) && server["id"] > 0 &&
              server["name"] == name && !server["created"].to_s.empty? &&
              server["labels"].is_a?(Hash) && server["labels"]["created_by"] == "test-kitchen" &&
              server["labels"]["kitchen_builder"] == owner
            raise ActionFailed, "Cannot establish the Hetzner builder's server identity"
          end

          @server_id = server["id"]
          @action_id = action["id"] if action.is_a?(Hash)
          check_action!(action)
          @identity.merge!(id: @server_id, created: server["created"], key: @state[:hetzner_ssh_key_id],
            image: server.dig("image", "id"), architecture: server.dig("server_type", "architecture"))
        rescue TypeError
          raise ActionFailed.new("Invalid Hetzner builder image or server type", nil), cause: nil
        end

        # Validate every action before using its ID for another poll.
        def check_action!(action)
          unless action.is_a?(Hash) && @action_id.is_a?(Integer) && @action_id > 0 &&
              action["id"] == @action_id && action["command"] == "create_server" &&
              action["resources"].is_a?(Array) && action["resources"].all?(Hash) &&
              action["resources"].select { |item| item["type"] == "server" }.map { |item| item["id"] } == [@server_id]
            raise ActionFailed, "Cannot confirm the Hetzner create action belongs to this builder"
          end
        end

        # Only successful setup and SSH readiness make this a reusable source.
        def complete!
          @identity[:complete] = true
        end
      end
    end
  end
end

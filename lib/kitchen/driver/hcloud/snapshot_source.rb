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

require_relative "snapshot_journal"
require_relative "ssh_key"

module Kitchen
  module Driver
    module Hcloud
      # Identity and supported layout of an explicitly opted-in builder.
      class SnapshotSource
        # @return [Hash] the immutable identity saved at create
        attr_reader :identity

        # @return [SnapshotJournal] local publication checkpoints
        attr_reader :journal

        # Reject unsupported builders before uploading a key.
        def self.description(config, instance)
          settings = config[:image_publish]

          unless settings.is_a?(Hash) && (settings.keys - %i{description prepared_linux}).empty? &&
              settings[:description].is_a?(String) && settings[:description].match?(/\A[a-zA-Z0-9][a-zA-Z0-9_.-]{0,62}\z/)
            raise ActionFailed, "Set image_publish.description to a short, unique snapshot identifier"
          end
          unless instance.platform.os_type == "unix" && config[:username] == "root" &&
              Array(config[:ssh_keys]).empty? && config[:user_data].nil? && config[:api_url] == Client::API_ROOT
            raise ActionFailed, "Snapshot builders require Linux, root, a throwaway key, no user_data and the standard Hetzner API"
          end

          settings[:description]
        end

        # Keep the snapshot request ID separate from the public server label.
        def self.plan(config, instance)
          { owner: SecureRandom.hex(16), request: SecureRandom.hex(16),
            description: description(config, instance), instance: instance.name }
        end

        # Capture the actual server and system image, not a reusable slug.
        def self.record!(config, state, plan, server)
          identity = plan.merge(id: server["id"], name: server["name"], created: server["created"],
            image: server.dig("image", "id"), architecture: server.dig("server_type", "architecture"),
            key: state[:hetzner_ssh_key_id], path: state[:ssh_key])
          SnapshotJournal.new(config[:kitchen_root] || Dir.pwd, plan[:request]).start
          state[:hetzner_image_source] = identity
        rescue SystemCallError, TypeError
          raise ActionFailed.new("Could not record the Hetzner builder identity", nil), cause: nil
        end

        # Refuse stale or substituted state before using any ID in an API path.
        def initialize(config, instance, state)
          @identity = state[:hetzner_image_source]
          unless identity.is_a?(Hash) && identity[:instance] == instance.name &&
              identity[:id].is_a?(Integer) && identity[:id] > 0 && identity[:id] == state[:server_id] &&
              identity[:owner].to_s.match?(/\A[0-9a-f]{32}\z/) && !identity[:name].to_s.empty? &&
              identity[:name] == state[:server_name] && identity[:key].is_a?(Integer) && identity[:key] > 0 &&
              identity[:key] == state[:hetzner_ssh_key_id] && identity[:path] == SshKey.path(config[:kitchen_root], instance.name) &&
              identity[:path] == state[:ssh_key] && config[:api_url] == Client::API_ROOT
            raise ActionFailed, "Missing or changed builder identity. Create a new source with image_publish configured"
          end

          SshKey.verify_file!(identity[:path], identity[:key_fingerprint])
          @journal = SnapshotJournal.new(config[:kitchen_root] || Dir.pwd, identity[:request])
        end

        # Confirm the server has not been replaced, even during explicit teardown.
        def check_owner!(server)
          unless server.is_a?(Hash) && server["id"] == identity[:id] && server["name"] == identity[:name] &&
              !identity[:created].to_s.empty? && server["created"] == identity[:created] &&
              server["labels"].is_a?(Hash) && server.dig("labels", "created_by") == "test-kitchen" &&
              server.dig("labels", "kitchen_builder") == identity[:owner]
            raise ActionFailed, "Cannot confirm ownership of the original Hetzner server"
          end
        end

        # A snapshot excludes attached volumes. Only accept the original Linux
        # system image on a stopped server, outside rescue mode.
        def check_stopped!(server)
          check_owner!(server)
          raise ActionFailed, "Stop the prepared Hetzner server before publishing" unless server["status"] == "off"

          unless server["volumes"] == [] && server["rescue_enabled"] == false && server.key?("iso") && server["iso"].nil?
            raise ActionFailed, "Expected one system disk without volumes, ISO or rescue mode"
          end

          image = server["image"]
          unless image.is_a?(Hash) && image["type"] == "system" && identity[:image].is_a?(Integer) &&
              identity[:image] > 0 && image["id"] == identity[:image] &&
              %w{ubuntu debian centos fedora rocky alma opensuse}.include?(image["os_flavor"]) &&
              %w{x86 arm}.include?(identity[:architecture]) && image["architecture"] == identity[:architecture] &&
              server.dig("server_type", "architecture") == identity[:architecture]
            raise ActionFailed, "Expected the builder's original Linux system image and architecture"
          end
        end

        # Keep the source while the create-image request could still be running.
        def cleanup(client)
          journal.synchronise do |record|
            if %w{submitted waiting}.include?(record["phase"])
              # Core normally records failed destroys as the latest attempt.
              # Preserve the verification ID needed to resume this request.
              error = defined?(ManagedVMLifecycle::StateUnchanged) ? ManagedVMLifecycle::StateUnchanged : ActionFailed
              raise error, "Snapshot unresolved. Retry kitchen publish before destroying the source"
            end

            server = client.server(identity[:id], strict: true)
            check_owner!(server) if server
            yield !server.nil?
          end
        end
      end
    end
  end
end

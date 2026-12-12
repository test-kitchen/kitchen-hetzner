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

require "timeout" unless defined?(Timeout)
require_relative "snapshot_source"
require_relative "snapshot"

module Kitchen
  module Driver
    module Hcloud
      # Coordinate one non-idempotent snapshot request with repeatable reads.
      class SnapshotPublisher
        # @param client [Client] the project API client
        # @param source [SnapshotSource] the builder captured at create
        def initialize(client, source)
          @client = client
          @source = source
          @journal = source.journal
          @snapshot = Snapshot.new(client, source.identity)
        end

        # @return [Integer] a ready snapshot ID suitable for driver.image
        def publish(state, config, instance)
          validate!(state, config, instance)
          @journal.synchronise do |record|
            @record = record
            Timeout.timeout(config[:server_ready_timeout]) do
              server = @client.server(@source.identity[:id])
              @source.check_stopped!(server)
              resume(server, state[:last_action_id])
              wait_for_action if record["action"] && record["phase"] == "waiting"
              wait_for_image
            end
          end
        rescue Timeout::Error
          raise ActionFailed.new("Snapshot timed out. Retry kitchen publish with the source intact", nil), cause: nil
        rescue ApiError, IOError, SystemCallError, SocketError, OpenSSL::SSL::SSLError, Net::ProtocolError,
            TypeError, KeyError => e
          status = e.is_a?(ApiError) && e.status ? " (HTTP #{e.status})" : ""
          raise ActionFailed.new("Hetzner snapshot request failed#{status}. Source retained. Retry kitchen publish", nil), cause: nil
        end

        private

        # Require the current verification and an explicit preparation attestation.
        def validate!(state, config, instance)
          raise ActionFailed, "The Hetzner builder is incomplete" unless @source.identity[:complete] == true

          unless state[:last_action] == "verify" && state[:last_error].nil? && !state[:verification_in_progress] &&
              !state[:publication_cleanup_pending] && !state[:last_action_id].to_s.empty?
            raise ActionFailed, "Run kitchen verify successfully before publishing"
          end

          description = SnapshotSource.description(config, instance)
          unless description == @source.identity[:description] && config[:image_publish][:prepared_linux] == true
            raise ActionFailed, "Keep the original description and confirm image_publish.prepared_linux after cleaning the guest"
          end
          unless config[:server_ready_timeout].is_a?(Integer) && config[:server_ready_timeout] > 0
            raise ActionFailed, "Set a positive integer server_ready_timeout"
          end
        end

        # Only a new receipt can lead to a write. Reconcile all other phases by ID or label.
        def resume(server, verification)
          if @record["phase"] == "new"
            raise ActionFailed, "Hetzner source is locked" unless server["locked"] == false
            raise ActionFailed, "Snapshot description or request already in use" if @snapshot.candidate

            # A project-wide list may have taken many pages to read.
            current = @client.server(@source.identity[:id])
            @source.check_stopped!(current)
            raise ActionFailed, "Hetzner source is locked" unless current["locked"] == false

            @journal.save("submitted", verification: verification)
            submit
          elsif @record["verification"] != verification
            raise ActionFailed, "The verified source changed since submission"
          elsif @record["phase"] == "failed"
            raise ActionFailed, "Previous snapshot failed. Inspect the project and build a new source"
          elsif @record["phase"] == "submitted"
            image = @snapshot.candidate
            raise ActionFailed, "Snapshot submission unresolved. Check the project and retry kitchen publish" unless image

            @journal.save("waiting", image: @snapshot.verify!(image))
          end
        end

        # A usable image can arrive without a usable action. Pin its identity
        # before inspecting the action so a retry cannot adopt another image.
        def submit
          response = @snapshot.submit
          id = @snapshot.verify!(response["image"])
          @journal.save("waiting", image: id, action: nil)
          action = response["action"]
          unless action.is_a?(Hash) && action["id"].is_a?(Integer) && action["id"] > 0
            raise ActionFailed, "Missing Hetzner snapshot action. Retry kitchen publish"
          end

          @journal.save("waiting", action: action["id"])
          @action = action
        rescue ApiError => e
          @journal.save("new") if [400, 401, 403, 404, 422, 429].include?(e.status)
          raise
        end

        # Follow the exact action and persist its terminal outcome.
        def wait_for_action
          action = @action || @client.action(@record["action"])
          loop do
            unless action.is_a?(Hash) && action["id"] == @record["action"]
              raise ActionFailed, "Unexpected snapshot action"
            end

            unless related_action?(action)
              # An unrelated action cannot prove that the snapshot failed.
              # Keep cleanup blocked and reconcile only the pinned image.
              @journal.save("waiting", action: nil)
              raise ActionFailed, "Unexpected snapshot action. Retry kitchen publish to check the exact image"
            end

            case action["status"]
            when "success"
              break if action["error"].nil?

              fail_snapshot
            when "error" then fail_snapshot
            when "running"
              sleep Client::ACTION_INTERVAL
              action = @client.action(@record["action"])
            else raise ActionFailed, "Unexpected snapshot action status"
            end
          end
          @journal.save("waiting", action: nil)
        rescue ApiError => e
          # Action history may expire. An exact image ID was saved alongside
          # this action, so the image still has to pass every readiness check.
          raise unless e.status == 404

          @snapshot.verify!(@snapshot.candidate, @record["image"])
        end

        # Hetzner's create_image example lists the source server alone.
        # If an image is also listed, it must be the one returned by the POST.
        def related_action?(action)
          return false unless action["command"] == "create_image"

          resources = action["resources"]
          return false unless resources.is_a?(Array) && resources.all?(Hash)

          links = resources.map { |resource| resource.values_at("type", "id") }
          server = ["server", @source.identity[:id]]
          image = ["image", @record["image"]]
          links == [server] || (links.size == 2 && links.include?(server) && links.include?(image))
        end

        # Verify the retrieved image and detect collisions that raced the initial list.
        def wait_for_image
          id = @record["image"]
          loop do
            image = @client.image(id)
            @snapshot.verify!(image, id)
            case image["status"]
            when "available"
              @snapshot.verify!(@snapshot.candidate, id)
              @journal.save("ready", image: id)
              return id
            when "creating" then sleep Client::ACTION_INTERVAL
            when "unavailable" then fail_snapshot
            else raise ActionFailed, "Unexpected snapshot status"
            end
          end
        end

        # Permit explicit cleanup after a definitive provider failure.
        def fail_snapshot
          @journal.save("failed")
          raise ActionFailed, "Hetzner snapshot failed. Source retained"
        end
      end
    end
  end
end

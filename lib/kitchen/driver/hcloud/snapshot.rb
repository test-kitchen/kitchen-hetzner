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

module Kitchen
  module Driver
    module Hcloud
      # Identifies one project snapshot by provenance, never by description alone.
      class Snapshot
        # @param client [Client] the source project's API client
        # @param identity [Hash] saved builder identity
        def initialize(client, identity)
          @client = client
          @source = identity
          @description = identity[:description]
          @labels = {
            "created_by" => "test-kitchen",
            "kitchen_source" => identity[:id].to_s,
            "kitchen_request" => identity[:request],
          }
        end

        # @return [Hash] the create-image response
        def submit
          @client.create_snapshot(@source[:id], description: @description, labels: @labels)
        end

        # Look for both a reused description and a renamed request.
        # @return [Hash, nil] the only candidate, if present
        def candidate
          matches = @client.snapshots.select do |image|
            unless image.is_a?(Hash) && image["description"].is_a?(String) && image["labels"].is_a?(Hash)
              raise ActionFailed, "Incomplete Hetzner snapshot list"
            end

            image["description"] == @description || image["labels"]["kitchen_request"] == @source[:request]
          end
          raise ActionFailed, "Multiple snapshots match this publication" if matches.size > 1

          matches.first
        end

        # @return [Integer] the exact ID after checking the source and labels
        def verify!(image, expected_id = nil)
          unless image.is_a?(Hash) && image["id"].is_a?(Integer) && image["id"] > 0 &&
              (!expected_id || image["id"] == expected_id) && independent?(image) && owned?(image)
            raise ActionFailed, "Snapshot collision or unexpected image identity"
          end

          image["id"]
        end

        private

        def independent?(image)
          image["type"] == "snapshot" && image.key?("bound_to") && image["bound_to"].nil? &&
            image.key?("deleted") && image["deleted"].nil?
        end

        def owned?(image)
          origin = image["created_from"]
          origin.is_a?(Hash) && origin["id"] == @source[:id] && origin["name"] == @source[:name] &&
            image["description"] == @description && image["architecture"] == @source[:architecture] &&
            image["labels"].is_a?(Hash) && @labels.all? { |key, value| image["labels"][key] == value }
        end
      end
    end
  end
end

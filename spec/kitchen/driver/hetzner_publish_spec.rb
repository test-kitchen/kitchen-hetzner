require "spec_helper"
require "logger"
require "tmpdir"

RSpec.describe Kitchen::Driver::Hetzner, "#publish" do
  let(:root) { Dir.mktmpdir }
  let(:url) { Kitchen::Driver::Hcloud::Client::API_ROOT }
  let(:log) { StringIO.new }
  let(:instance) do
    double(name: "base-ubuntu-2404", logger: Logger.new(log), platform: Kitchen::Platform.new(name: "ubuntu-24.04"),
      transport: double(connection: double(wait_until_ready: true)))
  end
  let(:settings) { { description: "base-2026-12" } }
  let(:config) { { hetzner_token: "fake-token", kitchen_root: root, image_publish: settings } }
  let(:state) { {} }
  let(:driver) { new_driver }
  let(:source) do
    server_payload("status" => "off", "volumes" => [], "rescue_enabled" => false, "iso" => nil,
      "locked" => false, "server_type" => { "architecture" => "x86" },
      "image" => { "id" => 111, "type" => "system", "os_flavor" => "ubuntu", "architecture" => "x86" })
  end
  let(:image) do
    { "id" => 8912345678, "type" => "snapshot", "status" => "available", "architecture" => "x86",
      "created_from" => source.slice("id", "name"), "description" => "base-2026-12", "bound_to" => nil,
      "deleted" => nil, "labels" => {} }
  end
  let(:action) do
    action_payload("command" => "create_image", "resources" => [
      { "type" => "server", "id" => 42 }, { "type" => "image", "id" => image["id"] }
    ])
  end
  let(:images) { [] }
  let(:post_url) { "#{url}/servers/42/actions/create_image" }
  let(:server_url) { "#{url}/servers/42" }
  let(:image_url) { "#{url}/images/8912345678" }

  def new_driver
    driver = described_class.new(config.dup)
    allow(driver).to receive(:instance).and_return(instance)
    driver
  end

  def json(payload, status = 200)
    { status: status, body: JSON.generate(payload), headers: { "Content-Type" => "application/json" } }
  end

  def page(items, number = 1, following = nil)
    json(images: items, meta: { pagination: { page: number, next_page: following } })
  end

  def stub_builder_create
    stub_request(:post, "#{url}/ssh_keys").to_return(json({ ssh_key: { id: 7 } }, 201))
    stub_request(:post, "#{url}/servers").to_return do |request|
      source.merge!(JSON.parse(request.body).slice("name", "labels"))
      server = source.merge("status" => "initializing")
      creation = action_payload("resources" => [{ "type" => "server", "id" => 42 }])
      yield server, creation if block_given?
      json({ server: server, action: creation }, 201)
    end
  end

  def create_source
    stub_builder_create
    driver.create(state)
    state.merge!(last_action: "verify", last_action_id: SecureRandom.uuid, instance_session_id: SecureRandom.uuid)
    settings[:prepared_linux] = true
  end

  def capture(request)
    image["labels"] = JSON.parse(request.body).fetch("labels")
    images << image
  end

  before do
    stub_request(:get, server_url).to_return { json(server: source) }
    stub_request(:get, "#{url}/images").with(query: hash_including("page" => "1", "type" => "snapshot"))
      .to_return { page(images) }
    stub_request(:post, post_url).to_return do |request|
      capture(request)
      json({ image: image.merge("status" => "creating"), action: action }, 201)
    end
    stub_request(:get, image_url).to_return { json(image: image) }
  end

  after { FileUtils.remove_entry(root) }

  it "publishes once, returns the exact image option and leaves the verified source intact" do
    create_source
    original = state.dup
    expect(driver.publish(state)).to eq(image: 8912345678)
    expect(new_driver.publish(state)).to eq(image: 8912345678)
    expect(state).to eq(original)
    expect(File).to exist(state[:ssh_key])
    expect(a_request(:post, post_url).with(body: {
      "description" => "base-2026-12", "type" => "snapshot",
      "labels" => hash_including("created_by" => "test-kitchen", "kitchen_source" => "42",
        "kitchen_request" => /\A[0-9a-f]{32}\z/)
    })).to have_been_made.once
    expect(log.string).to include("8912345678")
    expect(log.string).not_to include("fake-token")
  end

  it "uses persisted Kitchen state, deletes only the source, then boots the exact snapshot with a fresh key" do
    create_source
    file = Kitchen::StateFile.new(root, instance.name)
    file.write(state)
    saved = file.read
    expect(File.read(file.path)).not_to include("fake-token")
    result = new_driver.publish(saved)
    stub_request(:delete, server_url).to_return(status: 204)
    stub_request(:delete, "#{url}/ssh_keys/7").to_return(status: 204)
    new_driver.destroy(saved)
    expect(saved).not_to have_key(:hetzner_image_source)
    expect(File).not_to exist(state[:ssh_key])

    config.delete(:image_publish)
    config.merge!(result)
    stub_request(:post, "#{url}/ssh_keys").to_return(json({ ssh_key: { id: 8 } }, 201))
    boot = stub_request(:post, "#{url}/servers")
      .with(body: hash_including("image" => "8912345678", "ssh_keys" => [8], "start_after_create" => true))
      .to_return(json({ server: server_payload("id" => 66), action: action_payload }, 201))
    new_driver.create(saved)
    expect(boot).to have_been_requested.once
    expect(saved).to include(server_id: 66, hetzner_ssh_key_id: 8)
    expect(a_request(:delete, image_url)).not_to have_been_made
  end

  it "requires the current successful verification and explicit preparation" do
    create_source
    [{ last_action: "converge" }, { last_action_id: nil }, { verification_in_progress: true },
      { publication_cleanup_pending: true }, { last_error: "Kitchen::ActionFailed" }].each do |change|
        expect { driver.publish(state.merge(change)) }.to raise_error(Kitchen::ActionFailed, /verify/)
      end
    settings[:prepared_linux] = "true"
    expect { new_driver.publish(state) }.to raise_error(Kitchen::ActionFailed, /prepared_linux/)
    settings.merge!(prepared_linux: true, description: "replacement")
    expect { new_driver.publish(state) }.to raise_error(Kitchen::ActionFailed, /description/)
    expect(a_request(:get, server_url)).not_to have_been_made
  end

  it "rejects user keys, user data, non-root builders, custom endpoints and distribution options before create" do
    [{ ssh_keys: ["existing"] }, { username: "custom" }, { user_data: "sensitive" }, { api_url: "http://invalid" },
      { image_publish: settings.merge(public: true) }, { image_publish: settings.merge(project: "other") },
      { image_publish: { description: "a/b" } }].each do |change|
        candidate = described_class.new(config.merge(change))
        allow(candidate).to receive(:instance).and_return(instance)
        expect { candidate.create({}) }.to raise_error(Kitchen::ActionFailed)
      end
    expect(log.string).not_to include("sensitive")
  end

  it "will not accept legacy state, a substituted ID, key or missing receipt" do
    create_source
    [{ hetzner_image_source: nil }, { server_id: "42/../44" }, { server_id: 43 },
      { hetzner_ssh_key_id: 44 }, { ssh_key: "/someone/else" }].each do |change|
        expect { driver.publish(state.merge(change)) }.to raise_error(Kitchen::ActionFailed, /identity/)
      end
    File.unlink(Dir[File.join(root, ".kitchen/hetzner/*.json")].fetch(0))
    expect { driver.publish(state) }.to raise_error(Kitchen::ActionFailed, /receipt/)
    expect(a_request(:post, post_url)).not_to have_been_made
  end

  it "checks ownership even at destroy and protects reserved labels" do
    config[:labels] = { created_by: "me", kitchen_builder: "fake", team: "qa" }
    create_source
    expect(source["labels"]).to include("created_by" => "test-kitchen", "team" => "qa")
    expect(source["labels"]["kitchen_builder"]).not_to eq("fake")
    source["labels"]["kitchen_builder"] = "different"
    expect { driver.publish(state) }.to raise_error(Kitchen::ActionFailed, /ownership/)
    expect { driver.destroy(state) }.to raise_error(Kitchen::ActionFailed, /ownership/)
    expect(File).to exist(state[:ssh_key])
  end

  it "refuses absent, replaced, running, locked, rescue, mounted or non-system sources" do
    create_source
    [nil, { "id" => 43 }, { "name" => "renamed" }, { "created" => "later" }, { "labels" => {} },
      { "status" => "running" }, { "status" => "stopping" }, { "locked" => true }, { "volumes" => [2] },
      { "volumes" => nil }, { "iso" => { "id" => 8 } }, { "rescue_enabled" => true },
      { "image" => nil }, { "image" => source["image"].merge("id" => 112) },
      { "image" => source["image"].merge("type" => "snapshot") },
      { "image" => source["image"].merge("os_flavor" => "unknown") },
      { "image" => source["image"].merge("architecture" => "arm") }].each do |change|
        stub_request(:get, server_url).to_return(change ? json(server: source.merge(change)) : { status: 404 })
        expect { driver.publish(state) }.to raise_error(Kitchen::ActionFailed)
      end
    expect(a_request(:post, post_url)).not_to have_been_made
  end

  it "checks every page and refuses even a matching pre-existing snapshot" do
    create_source
    image["labels"]["kitchen_request"] = state[:hetzner_image_source][:request]
    stub_request(:get, "#{url}/images").with(query: hash_including("page" => "1")).to_return(page([], 1, 2))
    stub_request(:get, "#{url}/images").with(query: hash_including("page" => "2")).to_return(page([image], 2))
    expect { driver.publish(state) }.to raise_error(Kitchen::ActionFailed, /already in use/)
    expect(a_request(:post, post_url)).not_to have_been_made
  end

  it "fails closed on incomplete or cyclic pagination" do
    create_source
    stub_request(:get, "#{url}/images").with(query: hash_including("page" => "1"))
      .to_return(json({}), page([], 1, 1))
    2.times { expect { driver.publish(state) }.to raise_error(Kitchen::ActionFailed) }
    expect(a_request(:post, post_url)).not_to have_been_made
  end

  it "waits for both action success and image availability" do
    create_source
    success = action.merge("status" => "success")
    action["status"] = "running"
    stub_request(:get, "#{url}/actions/1001").to_return(json(action: success))
    stub_request(:post, post_url).to_return do |request|
      capture(request)
      stub_request(:get, image_url).to_return(json(image: image.merge("status" => "creating")), json(image: image))
      json({ image: image, action: action }, 201)
    end
    expect(driver.publish(state)).to eq(image: 8912345678)
    expect(a_request(:get, image_url)).to have_been_made.twice
  end

  it "reconciles a lost POST response by exact provenance and never automatically replays the POST" do
    create_source
    stub_request(:post, post_url).to_return do |request|
      capture(request)
      json({ error: { message: "fake-token" } }, 503)
    end
    expect { driver.publish(state) }.to raise_error(Kitchen::ActionFailed, /503/) do |error|
      expect(error.cause).to be_nil
      expect(error.original).to be_nil
    end
    expect { new_driver.destroy(state) }.to raise_error(Kitchen::ActionFailed, /unresolved/)
    expect(new_driver.publish(state)).to eq(image: 8912345678)
    expect(a_request(:post, post_url)).to have_been_made.once
    expect(log.string).not_to include("fake-token")
  end

  it "keeps an ambiguous submission pending across retries and never adopts another source" do
    create_source
    stub_request(:post, post_url).to_timeout
    expect { driver.publish(state) }.to raise_error(Kitchen::ActionFailed)
    expect { new_driver.publish(state) }.to raise_error(Kitchen::ActionFailed, /unresolved/)
    images << image
    expect { new_driver.publish(state) }.to raise_error(Kitchen::ActionFailed, /collision/)
    images << image.dup
    expect { new_driver.publish(state) }.to raise_error(Kitchen::ActionFailed, /Multiple/)
    expect(a_request(:post, post_url)).to have_been_made.once
  end

  it "allows an explicit retry after a definitive rejection" do
    create_source
    stub_request(:post, post_url).to_return(status: 403, body: "denied").then.to_return do |request|
      capture(request)
      json({ image: image, action: action }, 201)
    end
    expect { driver.publish(state) }.to raise_error(Kitchen::ActionFailed, /403/)
    expect(new_driver.publish(state)).to eq(image: 8912345678)
  end

  it "does not republish a failed action or expose its error payload" do
    create_source
    action.merge!("status" => "error", "error" => { "message" => "fake-token" })
    2.times { expect { new_driver.publish(state) }.to raise_error(Kitchen::ActionFailed, /failed/) }
    expect(a_request(:post, post_url)).to have_been_made.once
    expect(log.string).not_to include("fake-token")
  end

  it "times out on a pending action, then resumes the same action ID" do
    config[:server_ready_timeout] = 1
    create_source
    action["status"] = "running"
    expect { driver.publish(state) }.to raise_error(Kitchen::ActionFailed, /timed out/)
    stub_request(:get, "#{url}/actions/1001").to_return(json(action: action.merge("id" => 55)),
      json(action: action.merge("status" => "success")))
    expect { new_driver.publish(state) }.to raise_error(Kitchen::ActionFailed, /Unexpected/)
    expect(new_driver.publish(state)).to eq(image: 8912345678)
    expect(a_request(:post, post_url)).to have_been_made.once
  end

  it "pins the image ID and refuses changed provenance, duplicates, backups, missing or unavailable images" do
    create_source
    driver.publish(state)
    [{ "id" => 45 }, { "type" => "backup" }, { "created_from" => nil }, { "labels" => {} },
      { "description" => "other" }, { "architecture" => "arm" }, { "deleted" => "yesterday" },
      { "bound_to" => 42 }, { "status" => "unknown" }].each do |change|
        stub_request(:get, image_url).to_return(json(image: image.merge(change)))
        expect { new_driver.publish(state) }.to raise_error(Kitchen::ActionFailed)
      end
    stub_request(:get, image_url).to_return(status: 404)
    expect { new_driver.publish(state) }.to raise_error(Kitchen::ActionFailed, /404/)
    stub_request(:get, image_url).to_return(json(image: image))
    images << image.merge("id" => 44)
    expect { new_driver.publish(state) }.to raise_error(Kitchen::ActionFailed, /Multiple/)
    stub_request(:get, image_url).to_return(json(image: image.merge("status" => "unavailable")))
    expect { new_driver.publish(state) }.to raise_error(Kitchen::ActionFailed, /failed/)
    expect(a_request(:post, post_url)).to have_been_made.once
  end

  it "checks for a restart between listing the project and submitting" do
    create_source
    stub_request(:get, server_url).to_return(json(server: source), json(server: source.merge("status" => "running")))
    expect { driver.publish(state) }.to raise_error(Kitchen::ActionFailed, /Stop/)
    expect(a_request(:post, post_url)).not_to have_been_made
  end

  it "rejects a mismatched action resource even when the action reports success" do
    create_source
    action["resources"].first["id"] = 88
    expect { driver.publish(state) }.to raise_error(Kitchen::ActionFailed, /Unexpected snapshot action/)
    expect(a_request(:get, image_url)).not_to have_been_made
  end

  it "does not confuse a new verification with a previous submission" do
    create_source
    driver.publish(state)
    state[:last_action_id] = SecureRandom.uuid
    expect { new_driver.publish(state) }.to raise_error(Kitchen::ActionFailed, /changed/)
    expect(a_request(:post, post_url)).to have_been_made.once
  end

  it "retains the key ID and local file if key deletion fails after the server has gone" do
    create_source
    stub_request(:delete, server_url).to_return(status: 204).then.to_return(status: 404)
    stub_request(:delete, "#{url}/ssh_keys/7").to_return(status: 403).then.to_return(status: 204)
    expect { driver.destroy(state) }.to raise_error(Kitchen::ActionFailed)
    expect(File).to exist(state[:ssh_key])
    stub_request(:get, server_url).to_return(status: 404)
    new_driver.destroy(state)
    expect(state).not_to have_key(:hetzner_ssh_key_id)
  end

  it "serialises destroy with publish and rejects malformed receipt IDs" do
    create_source
    path = Dir[File.join(root, ".kitchen/hetzner/*.json")].fetch(0)
    File.open("#{path}.lock", "w") do |lock|
      lock.flock(File::LOCK_EX)
      expect { driver.destroy(state) }.to raise_error(Kitchen::ActionFailed, /in progress/)
      expect { driver.publish(state) }.to raise_error(Kitchen::ActionFailed, /in progress/)
    end
    record = JSON.parse(File.read(path))
    File.write(path, JSON.generate(record.merge("phase" => "waiting", "image" => "../servers")))
    expect { driver.publish(state) }.to raise_error(Kitchen::ActionFailed, /receipt/)
    expect(a_request(:get, server_url)).not_to have_been_made
  end

  it "recovers from expired action history only through the exact saved image" do
    config[:server_ready_timeout] = 1
    create_source
    action["status"] = "running"
    expect { driver.publish(state) }.to raise_error(Kitchen::ActionFailed, /timed out/)
    stub_request(:get, "#{url}/actions/1001").to_return(status: 404)
    image["id"] = 77
    expect { new_driver.publish(state) }.to raise_error(Kitchen::ActionFailed, /collision/)
    image["id"] = 8912345678
    expect(new_driver.publish(state)).to eq(image: 8912345678)
    expect(a_request(:post, post_url)).to have_been_made.once
  end

  it "does not infer that a malformed reply means the server has gone" do
    create_source
    stub_request(:get, server_url).to_return(json({}))
    expect { driver.destroy(state) }.to raise_error(Kitchen::ActionFailed)
    expect(a_request(:delete, server_url)).not_to have_been_made
    expect(File).to exist(state[:ssh_key])
  end

  it "refuses incomplete success responses and keeps the receipt free of server error text" do
    create_source
    stub_request(:post, post_url).to_return(json({ image: nil, message: "fake-token" }, 201))
    expect { driver.publish(state) }.to raise_error(Kitchen::ActionFailed, /identity/)
    expect { driver.publish(state) }.to raise_error(Kitchen::ActionFailed, /unresolved/)
    expect(a_request(:post, post_url)).to have_been_made.once
    expect(File.read(Dir[File.join(root, ".kitchen/hetzner/*.json")].fetch(0))).not_to include("fake-token")
  end

  it "accepts the documented create_image action with just the source server" do
    create_source
    action["resources"] = [{ "type" => "server", "id" => 42 }]
    expect(driver.publish(state)).to eq(image: 8912345678)
  end

  it "never treats a failed poweroff on the builder as a failed snapshot" do
    create_source
    image["status"] = "creating"
    action.merge!("command" => "poweroff", "status" => "error", "resources" => [{ "type" => "server", "id" => 42 }])
    expect { driver.publish(state) }.to raise_error(Kitchen::ActionFailed, /Unexpected snapshot action/)
    expect { new_driver.destroy(state) }.to raise_error(Kitchen::ActionFailed, /unresolved/)
    image["status"] = "available"
    expect(new_driver.publish(state)).to eq(image: 8912345678)
    expect(a_request(:post, post_url)).to have_been_made.once
  end

  it "requires the source even when the action lists the right image" do
    create_source
    action["resources"].shift
    expect { driver.publish(state) }.to raise_error(Kitchen::ActionFailed, /Unexpected snapshot action/)
    expect { new_driver.destroy(state) }.to raise_error(Kitchen::ActionFailed, /unresolved/)
  end

  it "rejects an unrelated command returned while polling the saved action" do
    config[:server_ready_timeout] = 1
    create_source
    action["status"] = "running"
    expect { driver.publish(state) }.to raise_error(Kitchen::ActionFailed, /timed out/)
    stub_request(:get, "#{url}/actions/1001").to_return(json(action: action.merge("command" => "poweroff", "status" => "error")))
    expect { new_driver.publish(state) }.to raise_error(Kitchen::ActionFailed, /Unexpected snapshot action/)
    expect { new_driver.destroy(state) }.to raise_error(Kitchen::ActionFailed, /unresolved/)
    expect(new_driver.publish(state)).to eq(image: 8912345678)
  end

  it "pins the first validated image even without a usable action" do
    create_source
    stub_request(:post, post_url).to_return do |request|
      capture(request)
      json({ image: image }, 201)
    end
    expect { driver.publish(state) }.to raise_error(Kitchen::ActionFailed, /Missing/)
    original = image.dup
    image["id"] = 998877
    stub_request(:get, "#{url}/images/998877").to_return { json(image: image) }
    stub_request(:get, image_url).to_return(json(image: original))
    expect { new_driver.publish(state) }.to raise_error(Kitchen::ActionFailed, /collision/)
    expect(a_request(:get, "#{url}/images/998877")).not_to have_been_made
    expect { new_driver.destroy(state) }.to raise_error(Kitchen::ActionFailed, /unresolved/)
    image.replace(original)
    expect(new_driver.publish(state)).to eq(image: 8912345678)
    expect(a_request(:post, post_url)).to have_been_made.once
  end

  it "preserves a replacement PEM and the builder state before any cloud mutation" do
    create_source
    original = state.dup
    path = state.fetch(:ssh_key)
    replacement = Kitchen::Driver::Hcloud::SshKey.generate(bits: 2048)
    replacement.write(path)
    stub_request(:delete, server_url).to_return(status: 204)
    stub_request(:delete, "#{url}/ssh_keys/7").to_return(status: 204)
    expect { new_driver.destroy(state) }.to raise_error(Kitchen::ActionFailed, /key identity/)
    expect { driver.publish(state) }.to raise_error(Kitchen::ActionFailed, /key identity/)
    expect(state).to eq(original)
    expect(File.binread(path)).to eq(replacement.rsa.to_pem)
    expect(a_request(:delete, server_url)).not_to have_been_made
    expect(a_request(:delete, "#{url}/ssh_keys/7")).not_to have_been_made
    expect(a_request(:post, post_url)).not_to have_been_made
  end

  it "rechecks the local key after provider deletes and refuses to unlink a replacement" do
    create_source
    original = state.dup
    path = state.fetch(:ssh_key)
    stub_request(:delete, server_url).to_return(status: 204)
    stub_request(:delete, "#{url}/ssh_keys/7").to_return do
      File.write(path, "replacement")
      { status: 204 }
    end
    expect { driver.destroy(state) }.to raise_error(Kitchen::ActionFailed, /key identity/)
    expect(File.read(path)).to eq("replacement")
    expect(state).to eq(original)
  end

  it "never deletes an unrelated server returned with a failed create action" do
    stub_builder_create do |server, creation|
      receipt = JSON.parse(File.read(Dir[File.join(root, ".kitchen/hetzner/*.json")].fetch(0)))
      expect(receipt).to include("name" => server["name"], "owner" => server["labels"]["kitchen_builder"])
      server["id"] = 99
      creation["status"] = "error"
    end
    stub_request(:delete, "#{url}/servers/99").to_return(status: 204)
    stub_request(:delete, "#{url}/ssh_keys/7").to_return(status: 204)
    expect { driver.create(state) }.to raise_error(Kitchen::ActionFailed)
    expect(a_request(:delete, "#{url}/servers/99")).not_to have_been_made
    expect(a_request(:delete, "#{url}/ssh_keys/7")).not_to have_been_made
    expect(state).not_to have_key(:server_id)
    expect(state[:hetzner_image_source]).to include(owner: source["labels"]["kitchen_builder"], name: source["name"])
    expect { new_driver.destroy(state) }.to raise_error(Kitchen::ActionFailed, /identity/)
    expect { new_driver.create(state) }.to raise_error(Kitchen::ActionFailed, /incomplete/)
    expect(File).to exist(state[:ssh_key])
  end

  it "preserves an uncertain create and its key when the live server has a different owner" do
    stub_builder_create { |_server, creation| creation["status"] = "error" }
    stub_request(:get, server_url).to_return { json(server: source.merge("labels" => {})) }
    stub_request(:delete, server_url).to_return(status: 204)
    stub_request(:delete, "#{url}/ssh_keys/7").to_return(status: 204)
    expect { driver.create(state) }.to raise_error(Kitchen::ActionFailed)
    expect(a_request(:get, server_url)).to have_been_made.once
    expect(a_request(:delete, server_url)).not_to have_been_made
    expect(state).to include(server_id: 42, hetzner_ssh_key_id: 7)
    expect { new_driver.destroy(state) }.to raise_error(Kitchen::ActionFailed, /ownership/)
    expect(File).to exist(state[:ssh_key])
  end

  it "checks ownership before cleaning up a confirmed builder on SSH failure" do
    stub_builder_create
    allow(instance.transport.connection).to receive(:wait_until_ready).and_raise(Kitchen::ActionFailed, "unreachable")
    stub_request(:delete, server_url).to_return(status: 204)
    stub_request(:delete, "#{url}/ssh_keys/7").to_return(status: 204)
    expect { driver.create(state) }.to raise_error(Kitchen::ActionFailed, /unreachable/)
    expect(a_request(:get, server_url)).to have_been_made.once
    expect(a_request(:delete, server_url)).to have_been_made.once
    expect(state).not_to have_key(:hetzner_image_source)
    expect(state).not_to have_key(:server_id)
  end

  it "refuses a malformed server ID before using it in a request path" do
    stub_builder_create do |server, creation|
      server["id"] = creation["resources"].first["id"] = "42/../99"
    end
    expect { driver.create(state) }.to raise_error(Kitchen::ActionFailed, /identity/)
    expect(state).not_to have_key(:server_id)
    expect(state).to have_key(:hetzner_image_source)
  end

  it "refuses a symlink to identical key material without removing either path" do
    create_source
    path = state.fetch(:ssh_key)
    File.rename(path, "#{path}.original")
    File.symlink("#{path}.original", path)
    expect { driver.destroy(state) }.to raise_error(Kitchen::ActionFailed, /key identity/)
    expect(File.symlink?(path)).to be(true)
    expect(File).to exist("#{path}.original")
  end

  it "rejects a substituted builder label before assigning any ID" do
    stub_builder_create { |server, _creation| server["labels"] = { "created_by" => "test-kitchen" } }
    expect { driver.create(state) }.to raise_error(Kitchen::ActionFailed, /identity/)
    expect(state).not_to have_key(:server_id)
    expect(a_request(:delete, server_url)).not_to have_been_made
  end

  it "checks the server action again after polling and guards cleanup" do
    stub_builder_create { |_server, creation| creation["status"] = "running" }
    unrelated = action_payload("resources" => [{ "type" => "server", "id" => 99 }])
    stub_request(:get, "#{url}/actions/1001").to_return(json(action: unrelated))
    stub_request(:get, server_url).to_return { json(server: source.merge("labels" => {})) }
    expect { driver.create(state) }.to raise_error(Kitchen::ActionFailed, /create action/)
    expect(a_request(:delete, server_url)).not_to have_been_made
    expect(state[:hetzner_image_source]).not_to have_key(:complete)
  end
end

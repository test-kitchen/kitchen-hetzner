# Publish and test a private Hetzner snapshot

Use a disposable project and an isolated Kitchen workspace. This procedure
creates billable resources. A stopped server still costs money and a
[snapshot survives server deletion](https://docs.hetzner.com/cloud/servers/backups-snapshots/overview/).
Anyone with appropriate project access can boot the disk and read its contents.
The driver uses the same project throughout. It never shares or moves images.

Use Kitchen with the verified-instance publish hook and publication lock
([Core #2219](https://github.com/test-kitchen/test-kitchen/pull/2219)).
Set `HCLOUD_TOKEN` through your normal secret manager. Keep it out of YAML,
guest configuration and logs. The following live acceptance test still needs
a real account. Offline tests cannot establish guest hygiene or bootability.

## 1. Create and verify a new builder

In an existing suite called `base` with meaningful tests, configure a stock
Linux system image, the standard API endpoint, root and a driver-generated
SSH key. Leave `ssh_keys` and `user_data` unset. Use a currently available
server type for your location and record its architecture and disk size.
Choose a unique description of up to 63 letters, digits, dots, underscores or
hyphens, starting with a letter or digit. Use a fresh description per build.

```yaml
driver:
  name: hetzner
  image_publish:
    description: base-ubuntu-20261212-01
    prepared_linux: false

platforms:
  - name: ubuntu-24.04
```

```sh
kitchen verify base-ubuntu-2404
kitchen login base-ubuntu-2404
```

Record the server ID and the public fingerprints of the builder login key
and SSH host keys. Record a hash of the machine ID and the version of a
package or marker installed by your suite. Keep these comparisons local.
Existing servers created without `image_publish` still support ordinary
create and destroy. They lack the ownership records required to publish.

The driver records the intended server name and ownership label before
creating resources. If creation fails with an unconfirmed server identity,
keep the workspace and check the project against that receipt. Inspect the
server and temporary key before any manual cleanup. The driver refuses to
delete an unverified server or overwrite an incomplete builder.

## 2. Prepare the disposable guest and shut it down

Preparation is an operator attestation. The driver cannot inspect a stopped
filesystem. Never build with long-lived secrets. Deleted data can remain
recoverable on disk. Audit all accounts and remove build credentials, cached
provisioner files, client certificates, tokens, histories and sensitive
logs. Check custom SSH key locations and any first-boot scripts. Ensure
cloud-init will retrieve fresh Hetzner metadata, configure networking, install
the new key and regenerate host keys. [Hetzner documents that old authorised
keys otherwise remain usable](https://docs.hetzner.com/cloud/servers/faq/).

For a disposable Ubuntu guest with standard home directories, systemd and
[cloud-init clean support](https://docs.cloud-init.io/en/25.2/reference/cli.html),
run the following **inside the builder as root**, after the audit. Adapt it
to the distribution and stop if any check fails. This removes SSH access.

```sh
set -eu
cloud-init status --wait
cloud-init clean --logs --seed --machine-id --configs network
rm -f /root/.ssh/authorized_keys* /home/*/.ssh/authorized_keys*
rm -f /etc/ssh/ssh_host_* /var/lib/systemd/random-seed
if [ ! -L /var/lib/dbus/machine-id ]; then rm -f /var/lib/dbus/machine-id; fi
sync
systemctl poweroff
```

Confirm the exact server is **off** in the project. Keep it off and prevent
other users or automation from changing it. The driver rejects running,
locked or unrecognised builders, rescue mode, mounted ISOs and attached
volumes. [Hetzner excludes volumes from snapshots](https://docs.hetzner.com/cloud/servers/backups-snapshots/faq/).
If preparation is uncertain, discard the builder and start again.

## 3. Publish, then delete the source

Change only `image_publish.prepared_linux` to the YAML boolean `true`.
Run these commands locally, in the original workspace.

```sh
kitchen publish base-ubuntu-2404
kitchen publish base-ubuntu-2404
```

Both runs must print the same numeric image ID. In the Console, check there
is one available snapshot with that ID, the expected source ID and matching
architecture. Verify that the source is still off. The driver's Ruby return
value is `{ image: 8912345678 }` for example. Supply your actual ID below.

```sh
kitchen destroy base-ubuntu-2404
```

Confirm the source server and temporary project key have gone, and the
snapshot is still available. Keep the returned ID outside the instance state.

## 4. Boot and inspect a fresh consumer

Remove `image_publish` and set the driver's `image` to the returned ID in
the same project. Use a matching architecture and at least the original
disk size. For example, with the same platform and suite and fresh state,

```yaml
driver:
  name: hetzner
  image: 8912345678
```

```sh
kitchen create base-ubuntu-2404
kitchen login base-ubuntu-2404
```

Before any converge, check the new server ID, source image ID, package or
marker, network and `cloud-init status --wait`. Confirm the new SSH key works,
the old login fingerprint is absent from every authorised key file, and the
machine ID and SSH host fingerprints differ. Check for residual credentials.
Exit the guest, run the suite's tests and clean up.

```sh
kitchen verify base-ubuntu-2404
kitchen destroy base-ubuntu-2404
```

Delete the test snapshot by its exact ID in the Console when finished.
Confirm the project has no remaining test servers, keys or snapshots.

## Recover an interrupted publish

The [Cloud API](https://docs.hetzner.cloud/reference/cloud) accepts a
description and labels on `create_image`. Descriptions can collide. The
driver checks every page, records the request before sending it and checks
the exact image ID, source, labels, architecture and availability afterwards.
It never overwrites a collision. Independent publishers must use distinct
descriptions since the API cannot reserve one atomically.

Keep the original `.kitchen` directory, including the private key, state and
`hetzner/*.json` receipt, on one machine. The builder records a SHA-256
fingerprint of its generated PEM. If the file changes, restore the original
key securely or inspect the resources manually. The driver leaves a
replacement file untouched.

After a timeout or lost response,
repeat `kitchen publish` with the same settings. A rejected request can be
retried after correcting permissions or quota. An uncertain submission is
never automatically resubmitted. Once a validated image ID is known, retries
can only accept that ID, even if the action is missing or unrelated.
The driver refuses cleanup while the snapshot may
still be running. If the receipt is missing, the result remains ambiguous
or multiple candidates exist, inspect the server actions and snapshots by
ID and request label in the project. Resolve ownership and completion before
manually removing only confirmed test resources. Start a new build in a
fresh workspace. Do not delete the receipt to force another submission.

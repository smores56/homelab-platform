# Edge runbook

The steps for the public VPS (`smoresnet`): render its Ignition, install it from the
live ISO, bootstrap the values only a person can supply, and release a build. It
runs the repository's own signed image and terminates TLS for `photos`, `opds`,
`recovery` and `terminal`.

**There are no provider snapshots and no API**: a rebuild from the live ISO is the
only way back, so anything stateful that the image and `edge-bootstrap.sh` do not
recreate must be a recovery-kit item or must not exist.

## Render and commit the edge Ignition

Regenerate the document whenever its inputs change, and never with a placeholder:
the renderer refuses a missing or malformed reference, `--synthetic` and `--stock`.
The reference it renders is the published tag, `.../edge:latest`, because the
deployment tracks that tag from the first boot on.

```sh
gh workflow run publish-edge-image.yml
gh run watch "$(gh run list --workflow publish-edge-image.yml --limit 1 --json databaseId --jq '.[0].databaseId')"
read -r EDGE_REF                     # paste the `pin: ` line: .../edge:latest
export EDGE_REF
scripts/render-ignition.sh --no-account --check          # prints: butane accepted
scripts/render-ignition.sh --no-account                  # writes hosts/edge/ignition/edge.json, 0644
jq -r '.passwd.users[] | has("passwordHash")' hosts/edge/ignition/edge.json   # expect: false
jq -r '.storage.files[].path' hosts/edge/ignition/edge.json         # exactly four public paths
grep -c 'homelab-platform/edge:latest' hosts/edge/ignition/edge.json   # expect: 2, both autorebase units
sha512sum hosts/edge/ignition/edge.json
git add hosts/edge/ignition/edge.json && git commit -m 'chore(edge): name the published edge tag in Ignition'
```

**Never edit the committed JSON by hand**: a change belongs in `hosts/edge/ignition/edge.bu`,
then a re-render, so the file and its hash cannot disagree with the template.

## Install the edge from the live ISO

On the console: pick the BIOS/GRUB disk (`/dev/vda`), and give dracut the static
address as kernel arguments. The install reads the committed file from `main` and
the hash of that same file.

```sh
hash="sha512-$(sha512sum hosts/edge/ignition/edge.json | cut -d' ' -f1)"
url="https://raw.githubusercontent.com/smores56/homelab-platform/$(git rev-parse main)/hosts/edge/ignition/edge.json"
sudo coreos-installer install /dev/vda \
  --ignition-url "$url" --ignition-hash "$hash" \
  --append-karg ip=192.236.188.99::192.236.188.65:255.255.255.192:smoresnet:eth0:none \
  --append-karg nameserver=8.8.8.8 --append-karg net.ifnames=0
```

After the install and before the bootstrap, prove every tmpfiles path the units name
exists. One missing `ReadWritePaths` target is a unit that dies in namespace setup
with `226/NAMESPACE`:

```sh
systemd-tmpfiles --cat-config | grep -E '/var/lib/(caddy|homelab)'
```

**A reinstall destroys the node identity**: mint a fresh single-use preauthorized
`tag:vps` key in the Tailscale console, and without the admin login and its 2FA
recovery codes the box never rejoins.

## Bootstrap the fresh edge

`scripts/edge-bootstrap.sh` runs on the box as root, refuses a bad value before it
writes anything, and is idempotent. Have the values at hand before it: the
preauthorized `tag:vps` auth key, the `SMORTRESS_FQDN` and the ACME address, plus
Caddy's data directory from the recovery kit. The edge keeps the host key sshd made on the box, so a reinstall
presents a new one.

The first session is the only one on the public side: sshd accepts the key from the
Ignition document and nothing else, and firewalld publishes 22 until
`tailscale-up.service` has joined the tailnet.

```sh
# The script needs no sibling file: the libraries it sources are the image's own,
# at the paths the image's programs use.
scp scripts/edge-bootstrap.sh root@192.236.188.99:/root/          # the box's address
scp <kit>/ssh_host_ed25519_key <kit>/ssh_host_ed25519_key.pub \
  root@192.236.188.99:/root/kit/
ssh root@192.236.188.99
SMORTRESS_FQDN=smortress.stonecat-jazz.ts.net EDGE_ACME_EMAIL=you@example.com \
  /root/edge-bootstrap.sh <<'EOF'
TS_AUTHKEY=tskey-auth-…
EOF
```

**The key is on stdin and never in argv**: an argument is in
`/proc/<pid>/cmdline` for every user on the box and in the shell's history, and a
here-document is in neither. `TS_AUTHKEY` is the preauthorized `tag:vps` key, typed
once; the box keeps it root-only at `/etc/homelab/tailscale-authkey`, and the join
unit re-runs on every boot until the node has enrolled.

**The first boot after an install or a reinstall holds, pages once and writes the
marker that says it did**: the previous deployment on a fresh box is the install
medium's, so there is no history to roll back on. **A popped edge yields no corpus
access at all**: the reader, the file server and the encrypted R2 credential run on
this box, and all three are image content, so a rebuild restores them with no
operator step beyond the image's own blob
(`docs/recovery.md`).
access at all**: the reader and its R2 credential run on smortress, and this box is
only a TLS proxy.

What it refuses, before writing anything: an `SMORTRESS_FQDN` with no tailnet
domain, a missing `EDGE_ACME_EMAIL`, a key that is not `tskey-`-shaped, a secret
carrying whitespace, and `caddy validate` on the values about to be installed.

A re-run converges the derived files and leaves every secret already written alone;
a value for a file that holds a different one is refused, and `--force` is what
rotates it. Then prove the box from a checkout — and if this box's public IPv4 is
not the one committed in `tofu/terraform.tfvars`, update `edge_ipv4` and apply
**before** the probe, or the probe measures the old box:

```sh
scripts/verify-fleet.sh
```

**Issuance needs the public name**: ACME resolves a name before it can validate it,
so while the record is proxied or points elsewhere the order fails and Caddy keeps
retrying. A new box or an `edge_ipv4` change is followed by a wait, not a config
edit. A 502 on `recovery` while `photos` works is the reader or the file server
on this box, never the tailnet: both are loopback services on this host, and
`systemctl status recovery.service copyparty.service` names
which one stopped.

**10 TB/month is a null-route, not a throttle**: over the allowance RackNerd
suspends the service, which takes both public names down while every tailnet route
stays up — the same allowance is why this box advertises no exit node.

## The recovery reader on this box

`recovery.sammohr.dev` is served entirely from this host (SDLC #1134): Caddy
terminates TLS, asks the reader about every request, sends `/lock` to the reader,
and proxies the rest to the file server. Nothing on this name crosses the tailnet,
so a family member reads the R2 backups with smortress powered off. The whole
design, including why the pieces are shaped this way, is
`docs/recovery.md`; this section is the part an operator does at the console.

| Unit | Port | Job |
| --- | --- | --- |
| `recovery.service` | `127.0.0.1:9898` | decrypt the blob, unlock, `GET /auth`, `GET /health`, `POST /lock` |
| `copyparty.service` | `127.0.0.1:3923` | list, stream, archive and speak WebDAV over the view, read-only |

Both run as `User=caddy`, because a non-root FUSE mount is visible only to the
mounting user: the same user is what makes the view readable without
`allow_other` and without the bootc-frozen `/etc/fuse.conf`. The reader carries
**no** `ProtectSystem`, `PrivateTmp` or `ReadWritePaths` -- each of those gives
the unit a private mount namespace, and a restic mount inside one is invisible to
the file server -- and `hosts/edge/check.sh` refuses a unit that regains one.
The file server keeps its full sandbox: it mounts nothing.

The reader's only credential is
`/usr/share/homelab/recovery.secret`, the public ciphertext blob in the image;
`/etc/homelab/recovery.secret` overrides it when an operator has put one there.
No file on this box holds the family password: it arrives with each request and
is used to derive the blob's key, and only a hash of the request header is kept. `/var/cache/recovery`
is restic's cache and holds the repository's encrypted pack and index copies only.

Prove the reader locally before blaming the network:

```sh
curl -sS -o /dev/null -w '%{http_code}\n' http://127.0.0.1:9898/health   # 200
curl -sS -o /dev/null -w '%{http_code}\n' http://127.0.0.1:3923/   # 404 until the first unlock builds the view
curl -sI https://recovery.sammohr.dev | head -3
# HTTP/2 401 and WWW-Authenticate: Basic realm="Smores recovery", charset="UTF-8"
systemctl status recovery.service copyparty.service
journalctl -b -u recovery.service -u copyparty.service -n 30 --no-pager
```

After a login, the view exists on this host and the operator can read it without
a browser:

```sh
findmnt /run/recovery/mnt          # the restic FUSE mount, mounted on the host
sudo ls /run/recovery/view         # /photos, /books, /lib, ... one per dataset path
sudo ls /run/recovery/view/photos | head
```

`/lock` is how the mount is dropped without a reboot -- authenticated, so it is
also a check that the login still works:

```sh
curl -sX POST -u 'sam@sammohr.dev' -D - https://recovery.sammohr.dev/lock -o /dev/null
# 303, Location: /; the next request is 401 and the mount is gone
```

An unlock lasts until reboot, a reader restart or `/lock`: there is no idle
re-lock, because a disaster spans days. The first request after a boot pays the
scrypt and the mount start, so a first page that takes seconds is the reader
working, not hanging.

## Release and deploy the edge

A push to `main` that touches the image's inputs builds, signs and publishes the
edge, and stops there: the box with the least rollback is deployed by a dispatch and
never by a merge. Review the digest the publish run printed, then release it:

```sh
gh workflow run publish-edge-image.yml --repo smores56/homelab-platform --ref main
gh run watch "$(gh run list --workflow publish-edge-image.yml --limit 1 \
  --json databaseId --jq '.[0].databaseId')"
```

**The box pulls it at 03:30, not at the dispatch.**
`platform-update.timer` fires at 03:30 and starts `platform-update.service`, whose
whole `ExecStart` is `bootc upgrade --apply`: the deployment tracks the published
tag (`edge:latest`), so the pull follows it, stages what it finds, and `--apply`
reboots into it only when the run staged something. Nothing on the box polls GitHub
or a release feed; the timer is the only trigger, and the published tag is the
reference. 03:30 is when the box moves, and greenboot judges that boot.

To move the box before its window, start that unit; it is the only lever:

```sh
sudo systemctl start platform-update.service
```

`bootc upgrade --check` is the read-only probe: it pulls metadata, changes no
deployment, and answers whether the tag has moved.

```sh
sudo bootc upgrade --check      # "No update available" until the tag moves
systemctl list-timers platform-update.timer
journalctl -u platform-update.service --no-pager -n 50
sudo bootc status               # the booted image names a tag, not a digest
sudo grub2-editenv /boot/grub2/grubenv list
# boot_success=1, boot_counter=3, no default — the counter at rest
```

A dispatch that published nothing new leaves the same tag in place, so the window
is a no-op: the pull finds the deployment it already runs and stages nothing.
There is no queue, no deferral and no per-request verdict — the boot after the
update is the record, `bootc status` reads it back, and greenboot's verdict is what
makes it permanent.

**The signature is checked on that pull, every time.** bootc pulls through
`/etc/containers/policy.json`, whose default rule is `reject`, so an image the
repository's cosign key did not sign fails the run instead of booting. Nothing
passes a policy flag: the policy is the check.

### One-time: move the box from a digest-pinned deployment to the tag

A box installed before this rule runs `edge@sha256:…`, and `bootc upgrade` against
a digest re-resolves the same digest forever. Move it once, by hand:

```sh
sudo bootc switch --enforce-container-sigpolicy \
  ghcr.io/smores56/homelab-platform/edge:latest
sudo bootc status               # the deployment now names edge:latest
```

`bootc switch` uses the running host's policy, and this image ships the one that
trusts the repository, so the switch verifies the signature it pulls.

- [ ] **Not yet proved on this host (spike):** `bootc upgrade --check` follows
      `edge:latest` and reports an update after a publish, and an unsigned build
      of the repository is refused by the policy on the same pull. Until that
      line is ticked, the fallback is the digest-resolved switch this runbook used
      to describe.

**An update that fails pages.** The unit carries
`OnFailure=deploy-page@%n.service`, which runs `/usr/libexec/deploy-page`: the
page names the failed unit and carries the tail of its status. The page unit is
rendered into the image from `lib/systemd/units/deploy-page@.service.in`, the same body
the server runs, with this host's values from `lib/hosts.d/edge.env`. Its
dead-man URL is the operator's, staged on the box once and read from
`/etc/homelab/notifications.yaml`:

```sh
sudo install -d /etc/homelab
sudo install -d -m 0700 /etc/homelab
sudo sh -c 'umask 077; grep -q "^smoresnet-boot:" /etc/homelab/notifications.yaml ||
  printf "smoresnet-boot: %s\n" "<ping url>" >>/etc/homelab/notifications.yaml'
sudo grep -q '^smoresnet-boot:' /etc/homelab/notifications.yaml && echo staged
```

Without that file the page is a journal line instead of a page, which is the
failure mode to know before trusting the box to shout.

**greenboot owns the boot counter and re-arms it at rest**: the image ships
greenboot and `boot-counter.service` puts its snippet at
`/boot/grub2/custom.cfg` — the hook `grub.cfg` actually reads. On a boot that
passes its healthcheck greenboot unsets `boot_counter` and sets `boot_success=1`;
`boot-counter-arm.service` then puts `boot_success=1 boot_counter=3`
back, so a boot whose PID1 never reaches userspace still has an attempt to spend.
On a boot that fails its check, greenboot records the verdict and reboots, and
GRUB's snippet in `custom.cfg` spends one attempt per boot and selects the
rollback entry when they run out.

**A green verdict** is `greenboot-healthcheck.service` exiting 0, with the arm
unit active in the same boot; the edge's check is
`/etc/greenboot/check/required.d/10-health.sh` over this box's assertions
(`/etc/greenboot/assertions.d/10-health.sh`): `photos.sammohr.dev` answering
`200`, `opds.sammohr.dev` answering `401`, `recovery.sammohr.dev` answering
`401` (a reader that will not start fails the boot), `caddy` active, and the
tailnet joined — inside a 60 s budget. **A red verdict** is that unit exiting non-zero
with the check's own report lines (`10-health: photos.sammohr.dev: answered
<code>, expected 200`, `10-health: caddy: not active`, `10-health: tailscale: not
joined within 60s`, then `10-health: this deployment is not serving; greenboot
will roll it back`), no arm in that boot, and the counter left to be spent.

Prove it on a host that has just booted:

```sh
systemctl show -p Result -p ExecMainStatus greenboot-healthcheck.service   # success / 0
journalctl -b -u greenboot-healthcheck.service -u boot-counter-arm.service
sudo grub2-editenv /boot/grub2/grubenv list     # boot_success=1, boot_counter=3
```

Greenboot's verdict is the only one, and a refused image is fixed by publishing a
new one: there is nothing to unblock on the box.

### The Caddy runtime rides the extension

The Caddy configuration and the two units that serve it are this host's payload
(`hosts/edge/sysext/payload.tsv`, SDLC #1244), published by
`.github/workflows/publish-edge-sysext.yml` and applied by
`sysext-update.timer` at 04:00. The image keeps the boot contract:
firewalld, the tailnet join, the boot counter, sshd, and the recovery reader with
its blob. So a route change is a signed merge, not an image rebuild and a reboot.

**A boot with no extension yet still has its plane.** The image ships the signed
copy of this host's payload CI built (the baseline), and
`sysext-boot.service` installs and merges it before `multi-user.target`
— so greenboot judges a boot that is serving, not an image waiting for 04:00. A
release older than the image is never put back: the boot path keeps the extension
already on disk.

**A night that replaced the image ends with three steps.** The merge puts the new
config under `/usr` while Caddy is running, so the updater runs
`/usr/libexec/caddy-apply` after it starts what the extension ships:
`caddy validate` parses the merged file with `/etc/caddy/site.env`, the unit is
restarted to load it (the file sets `admin off`, so a reload would change
nothing), and `photos`, `opds` and `recovery` are asked for the answer each one
owns. A step that fails is counted and the run exits nonzero into
`OnFailure=deploy-page@%n.service`; nothing is rolled back and `.prev` stays
beside the installed extension.

```sh
systemctl list-timers sysext-update.timer
journalctl -b -u sysext-update.service --no-pager -n 60
systemd-sysext status
sudo /usr/libexec/caddy-apply                   # the same three steps, by hand
```

`caddy validate` failing leaves the running configuration in place — the box
keeps serving what it served — and a name that does not answer is the merge
having changed something it should not have. Fix it by publishing a new
extension, or put `.prev` back and `systemd-sysext refresh`; no step here
reboots the host.

### Daily deploy and greenboot rollback drill (edge)

The server's drill (`hosts/server/runbook.md`, "4.10 Daily deploy and greenboot
rollback drill") is the long form; this is the part that differs, and it needs a
maintenance window rather than a spare box — there is one edge.

**Observation, safe, every deploy** — what the last window did and whether the
last boot was judged green:

```sh
systemctl list-timers platform-update.timer      # NEXT 03:30, LAST the last run
journalctl -b -u platform-update.service --no-pager
# one `bootc switch` per window, no `Failed with result 'exit-code'`
sudo bootc status                                          # booted: what runs now
sudo grub2-editenv /boot/grub2/grubenv list                # boot_success=1, boot_counter=3
systemctl show -p Result -p ExecMainStatus greenboot-healthcheck.service   # success / 0
```

**Rollback rehearsal — maintenance window only.** The mechanism is the same as
the server's: the healthcheck fails → `boot_success` is not 1 and
`boot-counter-arm.service` never runs → greenboot records the verdict
and reboots → GRUB spends one `boot_counter` per boot → when they are gone the
rollback entry boots. Force it with a second assertion file, which the shared
check refuses (`/etc/greenboot/assertions.d/` must hold exactly one):

```sh
sudo install -m 0644 /dev/null /etc/greenboot/assertions.d/99-drill.sh
sudo /etc/greenboot/check/required.d/10-health.sh; echo "exit $?"   # 1: 2 assertion files
sudo rm /etc/greenboot/assertions.d/99-drill.sh             # BEFORE the reboot
```

The script is the check and nothing else; do not restart the healthcheck unit to
try it, because the unit's failure path is greenboot's own.

A rollback reverts `/usr` and leaves `/etc`, so a drill file left behind fails
every later boot. Removing it before the reboot rehearses the userspace half
only; on the box that can afford a reboot, leave it, reboot, and read the three
commands above — the counter spent, `bootc status` showing the previous
deployment, and then a green boot after the removal that puts
`boot_success=1 boot_counter=3` back. A slower equivalent without a drill file is
`systemctl mask caddy` followed by a reboot, unmasked afterwards.

### Move the box's state into the homelab namespace

The shared paths are named `homelab` now: the operator's files live under
`/etc/homelab` and the enrolment marker under `/var/lib/homelab`. The image ships
the new names and reads nothing else, so move the directory in the same window as
the switch, before the first boot that starts the new units:

<!-- names:legacy -->
```sh
sudo install -d -m 0700 /etc/homelab /var/lib/homelab
sudo mv /etc/smoresnet/. /etc/homelab/      # notifications.yaml, tailscale-authkey, recovery.secret
sudo rmdir /etc/smoresnet                   # fails if a file was left behind: read `ls -A`
sudo mv /var/lib/smoresnet/tailscale-enrolled /var/lib/homelab/tailscale-enrolled
sudo rmdir /var/lib/smoresnet
sudo rm -f /etc/tmpfiles.d/smoresnet-edge.conf
```

**Move the marker; do not recreate it.** It is what tells
`tailscale-up.service` the box is already on the tailnet, and a missing
marker sends it back through `tailscale up` with whatever key
`/etc/homelab/tailscale-authkey` still holds. The previous image's tmpfiles
fragment is not the new image's, and bootc keeps an `/etc` file the image drops:
left in place it makes the old state directory again at every boot.

**The Caddy environment file is `site.env` now.** The unit is conditioned on
`/etc/caddy/site.env`, so a box whose bootstrap wrote the old name starts no
Caddy at all and its three public names stop answering. Move the file in the
same window, or re-run `scripts/edge-bootstrap.sh`, which writes the new name:

<!-- names:legacy -->
```sh
sudo mv /etc/caddy/edge.env /etc/caddy/site.env
sudo systemctl restart caddy
```

**The units the previous image enabled are still linked in `/etc`.** A
deployment replaces `/usr` and keeps `/etc`, so `/etc/systemd/system/*.wants/`
holds one dangling symlink per unit the new image no longer ships -- a renamed
unit under `multi-user.target.wants/`, a retired timer under
`timers.target.wants/`. systemd skips a dangling symlink, so nothing fails and
nothing starts twice, and the operator may sweep them in the same window:

```sh
sudo find /etc/systemd/system -xtype l -delete
```

Prove the two files the units read are where they now look:

```sh
sudo grep -q '^smoresnet-boot:' /etc/homelab/notifications.yaml && echo staged
sudo test -e /var/lib/homelab/tailscale-enrolled && echo enrolled
```

## The zone, when it changes

Applied from the smortress checkout; what a wrong apply takes down is on this box.

- **`prevent_destroy` is read from configuration, not from state**: deleting a
  resource block plans a destroy, with no `tofu state rm` first and no dashboard
  deletion before the apply.
- **A plan that says replace on a record is wrong**: a replacement is a window in
  which the name publishes nothing. Stop and compare.
- **Never `init` against an empty or partial state**: the first plan then proposes
  creating every object that already exists. A leftover `/var/lib/cloudflare-tofu`
  plans a whole-zone create the API rejects object by object, and a stale
  `tofu/terraform.tfstate` in a checkout is an orphan a later `init` offers to copy
  back.
- The zone allows exactly one `http_ratelimit` rule, and a second fails the apply.
- **Do not pin the ACME account in `CAA`**: a rebuild registers a new account, so an
  `accounturi` pin turns it into an outage that surfaces at renewal. Turning on
  Advanced Certificate Manager stops Cloudflare appending its own CAA set, so add
  the new CA to the records first and move the certificate afterwards — otherwise
  renewal stops weeks before anyone notices.
- `recovery.sammohr.dev` is password-only and has no Access gate: write denial is
  the control. If that denial weakens, add an Access application back as a reviewed
  change, never as a dashboard edit.

## Mail for the apex

`sammohr.dev` takes its mail from Thundermail, and `tofu/mail.tf` is the whole
delivery path: MX, SPF, DKIM selectors, MTA-STS (the pointer and the host that
serves the policy), TLS reports, DMARC and the SRV autoconfig set. The records
were dashboard edits under the provider this replaced. Cloudflare answers a
second MX or TXT at a name it already has, so a deletion this misses does not
fail the apply: it splits inbound mail, voids SPF and voids DMARC while the plan
is green. Delete first, then apply, then read the zone back.

1. In the Cloudflare dashboard, delete the old provider's records:
   - `mta-sts` CNAME — the name the new policy host is created at.
   - `_mta-sts` CNAME — it cannot coexist with the TXT that replaces it.
   - `@` TXT `t-verify=…` — the old provider's domain verification.
   - `@` TXT — `v=spf1 include:spf.tutanota.de -all`
   - `_dmarc` TXT — `v=DMARC1; p=quarantine; adkim=s`
   - `@` MX — `10 mail.tutanota.de.` — last. Senders then fall back to the apex
     A, which is proxied, so mail is deferred rather than bounced: nothing is
     lost for a few hours, but the window is a deferral, not a handoff.
2. Merge the PR. `tofu-apply` plans and applies unattended: fourteen creates,
   nothing replaced or destroyed.
3. Read the zone back, and assert one answer per MX/TXT name — a second record
   is the half-deleted state above:
   ```sh
   dig +short -t MX sammohr.dev @1.1.1.1
   dig +short -t TXT sammohr.dev @1.1.1.1
   dig +short -t TXT _dmarc.sammohr.dev @1.1.1.1
   dig +short -t TXT _mta-sts.sammohr.dev @1.1.1.1
   dig +short -t TXT _smtp._tls.sammohr.dev @1.1.1.1
   dig +short -t CNAME tm1._domainkey.sammohr.dev @1.1.1.1
   dig +short -t SRV _imaps._tcp.sammohr.dev @1.1.1.1
   dig +short -t SRV _caldavs._tcp.sammohr.dev @1.1.1.1
   ```
   Expected: `10 mail.thundermail.com.`, `v=spf1 include:spf.thundermail.com
   -all`, `v=DMARC1; p=none; rua=mailto:postmaster@sammohr.dev`, `v=STSv1; id=18139500144460329770`,
   `v=TLSRPTv1; rua=mailto:postmaster@sammohr.dev`,
   `tm1.sammohr.dev.dkim.thunderhosted.com.`, `0 1 993 mail.thundermail.com.`
   and `0 1 443 mail.thundermail.com.`
4. Fetch the policy the MTA-STS TXT points at:
   ```sh
   curl -fsS https://mta-sts.sammohr.dev/.well-known/mta-sts.txt
   ```
   It must say `mx: mail.thundermail.com`. A `mx: mail.tutanota.de` body means
   the old CNAME survived, and a 404 or a certificate error means the provider
   is not answering for this domain yet; either way an MTA-STS sender refuses
   the new MX, so remove the `_mta-sts` TXT and the `mta-sts` CNAME from
   `tofu/mail.tf` and merge that before MX moves. The provider's policy is
   `mode: testing`, so this check is the only enforcement signal there is.
5. Wait for the DKIM keys, which the provider mints for the domain after it is
   added — until then the selector CNAME points at a name that does not resolve:
   ```sh
   dig +short -t TXT tm1._domainkey.sammohr.dev @1.1.1.1
   ```
   A `v=DKIM1;…` answer is the key; an empty one means signing is not live yet.
6. Send a message from another account and read the receiving headers: `spf=pass
   dkim=pass dmarc=pass`. Delivery alone proves nothing — `p=none` lets a
   DKIM-less message through.

DMARC is `p=none` for the first week. The `rua` in `tofu/mail.tf` is what makes
that checkable: once the aggregate reports and the `_smtp._tls` reports show no
legitimate sender failing, change the content to `v=DMARC1; p=quarantine;
adkim=s` and merge — the plan is an in-place update.

A rollback is the same file edited back to the old values (`10
mail.tutanota.de.`, `include:spf.tutanota.de`, `p=quarantine; adkim=s`, the
`mta-sts` CNAME to `mta-sts.tutanota.de`, `_mta-sts` back to a CNAME). The three
content edits apply unattended; the two CNAME/TXT swaps are replacements, so the
plan stops and `gh workflow run tofu-apply.yml` from the owner account is the
deliberate dispatch. Reverting the commit instead destroys the records and
leaves the names empty until that dispatch — the same end state, reached with
mail down.

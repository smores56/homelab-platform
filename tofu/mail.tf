# Mail for the apex: Thundermail receives every address at the domain, so this
# set is the whole delivery path (`hosts/edge/runbook.md`, "Mail for the apex").
# The records were dashboard edits under the provider this replaced; they are
# declared here so the cutover, and the next provider change, are reviewed.
#
# Nothing here is proxied. A proxied CNAME hides the target from the resolver,
# which is what a DKIM selector is for, and MX, TXT and SRV cannot be proxied at
# all — `proxied = false` is written on the two CNAMEs where Cloudflare would
# otherwise default to orange.
#
# ttl 300 on every record: the zone is a five-minute revert. It does not bound
# the cutover, though: the MTA-STS policy a sender already fetched is cached for
# the max_age in the policy, so the policy host below has to answer the new
# provider's document before MX moves.
locals {
  mail_ttl = 300

  # The provider's own names, as it prints them at setup.
  mail_target        = "mail.thundermail.com"
  mail_policy_target = "mta-sts.thundermail.com"

  # Client autoconfiguration: priority 0 is the "lowest number" the provider
  # asks for, weight 1 balances nothing with one target. The CalDAV/CardDAV
  # names keep the `s` that RFC 6764 gives the TLS services: the provider's own
  # zone publishes `_caldavs` and `_carddavs` and no plaintext pair, so the
  # unsuffixed names autoconfigure nothing.
  mail_srv = {
    _jmap       = 443
    _caldavs    = 443
    _carddavs   = 443
    _imaps      = 993
    _submission = 587
  }

  # The three DKIM selectors, each a CNAME under `<selector>._domainkey`.
  mail_dkim_selectors = ["tm1", "tm2", "tm3"]
}

resource "cloudflare_dns_record" "mail_mx" {
  zone_id  = data.cloudflare_zone.this.zone_id
  name     = var.domain
  type     = "MX"
  content  = local.mail_target
  priority = 10
  ttl      = local.mail_ttl
  comment  = "Thundermail inbound mail"
}

resource "cloudflare_dns_record" "mail_spf" {
  zone_id = data.cloudflare_zone.this.zone_id
  name    = var.domain
  type    = "TXT"
  content = "v=spf1 include:spf.thundermail.com -all"
  ttl     = local.mail_ttl
  # `-all` closes the domain to everything the provider's own include does not
  # name; a second service that sends as the apex is added to that include's
  # chain, not to a second TXT here (two v=spf1 records are a permerror).
  comment = "Thundermail outbound SPF"
}

# Relaxed to `p=none` for the cutover: quarantine on a new provider would file
# legitimate mail as spam before a report has shown what the forwarders do.
# `rua` is ours and not the provider's string — the policy is only re-tightened
# once an aggregate report says nothing legitimate fails, and reports only go to
# an address this record names.
resource "cloudflare_dns_record" "mail_dmarc" {
  zone_id = data.cloudflare_zone.this.zone_id
  name    = "_dmarc.${var.domain}"
  type    = "TXT"
  content = "v=DMARC1; p=none; rua=mailto:postmaster@${var.domain}"
  ttl     = local.mail_ttl
  comment = "relaxed for the Thundermail cutover"
}

# The id is the provider's, not a timestamp of ours: it changes when the
# provider republishes the policy, and the document it points at is the next
# resource.
resource "cloudflare_dns_record" "mail_mta_sts" {
  zone_id = data.cloudflare_zone.this.zone_id
  name    = "_mta-sts.${var.domain}"
  type    = "TXT"
  content = "v=STSv1; id=18139500144460329770"
  ttl     = local.mail_ttl
  comment = "Thundermail MTA-STS policy pointer"
}

# The policy the TXT points at: https://mta-sts.<domain>/.well-known/mta-sts.txt.
# Without this record the pointer is a dead link, and the name keeps the previous
# provider's CNAME, which serves `mode: enforce` for the old MX — an MTA-STS
# sender then refuses the new one. Grey-cloud because the certificate the client
# validates is for this name, and the provider is what serves it.
resource "cloudflare_dns_record" "mail_mta_sts_host" {
  zone_id = data.cloudflare_zone.this.zone_id
  name    = "mta-sts.${var.domain}"
  type    = "CNAME"
  content = local.mail_policy_target
  proxied = false
  ttl     = local.mail_ttl
  comment = "MTA-STS policy host, served by Thundermail"
}

resource "cloudflare_dns_record" "mail_tls_rpt" {
  zone_id = data.cloudflare_zone.this.zone_id
  name    = "_smtp._tls.${var.domain}"
  type    = "TXT"
  content = "v=TLSRPTv1; rua=mailto:postmaster@${var.domain}"
  ttl     = local.mail_ttl
  comment = "TLS failure reports to postmaster"
}

# The selector's public key lives in the provider's zone (`thunderhosted.com`),
# which is the authority a CNAME-based DKIM setup delegates to. The provider
# mints the per-domain name after the domain is added, so the target answers
# nothing until then; the runbook's read-back waits for the key, not the CNAME.
resource "cloudflare_dns_record" "mail_dkim" {
  for_each = toset(local.mail_dkim_selectors)

  zone_id = data.cloudflare_zone.this.zone_id
  name    = "${each.value}._domainkey.${var.domain}"
  type    = "CNAME"
  content = "${each.value}.${var.domain}.dkim.thunderhosted.com"
  # A proxied DKIM CNAME answers with Cloudflare addresses instead of the
  # selector, so the signature cannot be verified. This is the record the
  # dashboard would have made orange on its own.
  proxied = false
  ttl     = local.mail_ttl
  comment = "DKIM selector ${each.value}"
}

resource "cloudflare_dns_record" "mail_srv" {
  for_each = local.mail_srv

  zone_id = data.cloudflare_zone.this.zone_id
  name    = "${each.key}._tcp.${var.domain}"
  type    = "SRV"
  # The provider reads the priority back at both levels: `data.priority` is the
  # SRV rdata and this one is the record's own field. Without it the plan
  # rewrites all five on every run (`priority = 0 -> null`), which is how the
  # first merge left five in-place updates queued.
  priority = 0
  ttl      = local.mail_ttl
  data = {
    priority = 0
    weight   = 1
    port     = each.value
    target   = local.mail_target
  }
  comment = "client autoconfig, ${each.key}"
}

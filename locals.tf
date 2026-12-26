locals {
  # --- Tags -------------------------------------------------------------------
  # Used by: every taggable resource (main.tf, target_groups.tf, listeners.tf,
  # certificate.tf), usually merged with a per-resource Name tag.
  tags = merge(
    {
      Orchestrator = "Terraform"
      Artifact     = "Red-LB"
      Project      = var.project_name
    },
    var.additional_tags
  )

  # --- Load balancer type -----------------------------------------------------
  # Used by: aws_lb.this (main.tf) to set type-specific arguments, and
  # health_protocols below.
  is_alb = var.load_balancer_type == "application"
  is_nlb = var.load_balancer_type == "network"

  # --- Security group: ingress ------------------------------------------------
  # Used by: aws_vpc_security_group_ingress_rule.lb (main.tf), as its for_each.
  # One rule per source. Index-based keys keep for_each valid when a source is
  # only known at apply time.
  ingress_rules = merge([
    for i, r in var.ingress_rules : merge(
      {
        for j, cidr in r.cidr_blocks :
        "${i}-cidr-${j}" => merge(r, { cidr = cidr, source_sg = null })
      },
      {
        for j, sg in r.security_groups :
        "${i}-sg-${j}" => merge(r, { cidr = null, source_sg = sg })
      }
    )
  ]...)

  # --- Security group: egress to targets --------------------------------------
  # Used by: aws_vpc_security_group_egress_rule.lb_to_targets (main.tf), via
  # egress_rules. Each step below feeds the next:
  # target ports + health-check ports -> egress_ports -> x CIDRs -> egress_rules.

  # Security group protocol(s) each target group protocol needs.
  protocol_map = {
    TCP     = ["tcp"]
    TLS     = ["tcp"]
    UDP     = ["udp"]
    TCP_UDP = ["tcp", "udp"]
    HTTP    = ["tcp"]
    HTTPS   = ["tcp"]
  }

  # Ports traffic is forwarded to, per target group: the group port plus any
  # per-target overrides.
  target_ports = {
    for k, tg in var.target_groups :
    k => distinct(concat([tg.port], [for t in values(tg.targets) : coalesce(t.port, tg.port)]))
  }

  # Health-check port(s) per target group (both branches are list(number)).
  health_ports = {
    for k, tg in var.target_groups :
    k => tg.health_check.port == "traffic-port" ? local.target_ports[k] : [tonumber(tg.health_check.port)]
  }

  # Forwarding on each target port plus TCP on each health-check port, keyed
  # "<protocol>-<port>" so duplicates across target groups collapse.
  egress_ports = merge(concat(
    [
      for k, tg in var.target_groups : {
        for pair in setproduct(local.protocol_map[tg.protocol], local.target_ports[k]) :
        "${pair[0]}-${pair[1]}" => { protocol = pair[0], port = pair[1] }
      }
    ],
    [
      for k, tg in var.target_groups : {
        for p in local.health_ports[k] :
        "tcp-${p}" => { protocol = "tcp", port = p }
      }
    ]
  )...)

  # Where targets live: var.target_cidr_blocks, else the VPC's CIDR.
  target_cidr_blocks = coalesce(var.target_cidr_blocks, [data.aws_vpc.this.cidr_block])

  # One egress rule per (protocol, port, CIDR).
  egress_rules = merge([
    for key, e in local.egress_ports : {
      for i, cidr in local.target_cidr_blocks :
      "${key}-${i}" => merge(e, { cidr = cidr })
    }
  ]...)

  # --- Target groups ----------------------------------------------------------
  # Used by: aws_lb_target_group.this and aws_lb_target_group_attachment.this
  # (target_groups.tf).

  # Name per target group, with a short hash of the attributes AWS can't change
  # in place. Changing one changes the name, so create_before_destroy can build
  # the replacement before the old group is destroyed.
  target_group_names = {
    for k, tg in var.target_groups :
    k => "${var.lb_name}-${k}-${substr(sha1("${tg.port}|${tg.protocol}|${tg.target_type}|${var.vpc_id}"), 0, 6)}"
  }

  # Health check protocol: as given, else the group's protocol on ALBs and TCP
  # on NLBs (NLB UDP/TLS groups check over TCP).
  health_protocols = {
    for k, tg in var.target_groups :
    k => coalesce(tg.health_check.protocol, local.is_alb ? tg.protocol : "TCP")
  }

  # Target attachments, flattened and keyed "<target_group>.<target>" for
  # the attachment resource's for_each.
  target_attachments = merge([
    for tg_key, tg in var.target_groups : {
      for t_key, t in tg.targets :
      "${tg_key}.${t_key}" => {
        tg_key = tg_key
        id     = t.id
        port   = coalesce(t.port, tg.port)
      }
    }
  ]...)

  # --- DNS --------------------------------------------------------------------
  # Used by: data.aws_route53_zone.this (certificate.tf), as its count. The
  # zone is only looked up when a certificate or alias record needs it.
  lookup_zone = var.create_certificate || length(var.dns_records) > 0

  # --- TLS --------------------------------------------------------------------
  # Used by: aws_lb_listener.this (listeners.tf), as the ssl_policy of every
  # HTTPS (ALB) and TLS (NLB) listener. Not configurable: update it here and
  # release a new version when AWS publishes a newer post-quantum policy.
  # This is AWS's recommended hybrid policy: ML-KEM key exchange with classical
  # fallback, TLS 1.3 and 1.2, and a restricted TLS 1.2 cipher list.
  ssl_policy = "ELBSecurityPolicy-TLS13-1-2-Res-PQ-2025-09"
}

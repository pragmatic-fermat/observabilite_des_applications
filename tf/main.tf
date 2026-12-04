variable "region_name" {
  type        = string
}
variable "domain_name" {
  type        = string
}
variable "droplet_size" {
  type        = string
}
variable "droplet_image" {
  type        = string
}

variable "tag_name" {
  type        = string
}

variable "ssh_keys" {
  default = []
}

variable "root_password" {
  type      = string
  sensitive = true
}

# Mot de passe du terminal web (ttyd), communique aux participants.
variable "webshell_password" {
  type      = string
  sensitive = true
}

variable "group_count" {
    type = number
}

# Plage IP dont chaque groupe tire son /24 (10.x.N.0/24 pour le groupe N).
variable "vpc_base_range" {
  type = string
}

resource "digitalocean_tag" "tag" {
  name = var.tag_name
##  lifecycle {
##    prevent_destroy = true
##  }
}

# Un VPC par groupe : clt-N et srv-N d'un meme groupe se voient sur le reseau
# prive, les groupes restent cloisonnes entre eux. Chaque groupe recoit un /24
# decoupe depuis vpc_base_range (256 groupes au maximum).
resource "digitalocean_vpc" "group" {
  count    = var.group_count
  name     = "vpc-${count.index}"
  region   = var.region_name
  ip_range = cidrsubnet(var.vpc_base_range, 8, count.index)
}

resource "digitalocean_droplet" "clt" {
  count = var.group_count
  image  = var.droplet_image
  name   = "clt-${count.index}"
  region = var.region_name
  size   = var.droplet_size
  tags               = [digitalocean_tag.tag.id]
  vpc_uuid           = digitalocean_vpc.group[count.index].id
  monitoring         = "true"
  ssh_keys           = var.ssh_keys
  # Les deux noms complets sont transmis aux deux machines : chacune doit
  # connaitre CLT_HOST et SRV_HOST, quelle que soit son propre role.
  user_data = templatefile("${path.module}/cloud-init-clt.yaml", {
    root_password     = var.root_password
    webshell_password = var.webshell_password
    lab_domain        = var.domain_name
    lab_id            = count.index
    clt_machine       = "clt-${count.index}"
    srv_machine       = "srv-${count.index}"
  })
}

resource "digitalocean_droplet" "srv" {
  count = var.group_count
  image  = var.droplet_image
  name   = "srv-${count.index}"
  region = var.region_name
  size   = var.droplet_size
  tags               = [digitalocean_tag.tag.id]
  vpc_uuid           = digitalocean_vpc.group[count.index].id
  monitoring         = "true"
  ssh_keys           = var.ssh_keys
  user_data = templatefile("${path.module}/cloud-init-srv.yaml", {
    root_password     = var.root_password
    webshell_password = var.webshell_password
    lab_domain        = var.domain_name
    lab_id            = count.index
    clt_machine       = "clt-${count.index}"
    srv_machine       = "srv-${count.index}"
  })
}

# Les quatre familles d'enregistrements ecrivent dans la meme zone DNS.
# L'API DigitalOcean renvoie parfois "422 Error 1213 (40001): Deadlock" quand
# plusieurs requetes POST arrivent en parallele sur un meme domaine, et le
# provider ne rejoue pas ce code d'erreur. Les dependances ci-dessous creent
# les enregistrements famille par famille pour limiter les ecritures simultanees.
# Le chainage des instances d'une meme famille (count) n'est pas exprimable en
# HCL : il passe par TFE_PARALLELISM=1 dans le workspace Terraform Cloud, voir
# tf/README.md.
resource "digitalocean_record" "clt_dns" {
  count  = var.group_count
  domain = var.domain_name
  type   = "A"
  name   = "clt-${count.index}"
  value  = digitalocean_droplet.clt[count.index].ipv4_address
  # TTL court : les machines sont ephemeres.
  ttl = 60
}

resource "digitalocean_record" "srv_dns" {
  count  = var.group_count
  domain = var.domain_name
  type   = "A"
  name   = "srv-${count.index}"
  value  = digitalocean_droplet.srv[count.index].ipv4_address
  # TTL court : les machines sont ephemeres.
  ttl = 60

  depends_on = [digitalocean_record.clt_dns]
}

# FQDN du lab Demo OpenTelemetry : deux CNAME vers srv-N. La boutique et le
# recepteur OTLP partagent le port 8080 publie par kind sur srv-N ; c'est le
# header Host qui les differencie, d'ou deux noms distincts.
resource "digitalocean_record" "otel_demo_dns" {
  count  = var.group_count
  domain = var.domain_name
  type   = "CNAME"
  name   = "otel-demo-${count.index}"
  value  = "srv-${count.index}.${var.domain_name}."
  # TTL court : les machines sont ephemeres.
  ttl = 60

  depends_on = [digitalocean_record.srv_dns]
}

resource "digitalocean_record" "otel_demo_collector_dns" {
  count  = var.group_count
  domain = var.domain_name
  type   = "CNAME"
  name   = "otel-demo-collector-${count.index}"
  value  = "srv-${count.index}.${var.domain_name}."
  # TTL court : les machines sont ephemeres.
  ttl = 60

  depends_on = [digitalocean_record.otel_demo_dns]
}

# FQDN des applications exposees par le reverse proxy Nginx. La liste est
# dans reverse-proxy-apps.json, partagee avec config/reverse-proxy/render.py :
# une seule source pour les CNAME et les blocs server de Nginx.
# cname = false : l'enregistrement existe deja plus haut (lab Demo OTel).
locals {
  reverse_proxy_apps = jsondecode(file("${path.module}/reverse-proxy-apps.json"))
  reverse_proxy_new = {
    for nom, app in local.reverse_proxy_apps : nom => app if app.cname
  }
}

resource "digitalocean_record" "reverse_proxy_dns" {
  for_each = {
    for couple in setproduct(range(var.group_count), keys(local.reverse_proxy_new)) :
    "${couple[1]}-${couple[0]}" => {
      name   = "${couple[1]}-${couple[0]}"
      target = "${local.reverse_proxy_new[couple[1]].vm}-${couple[0]}.${var.domain_name}."
    }
  }

  domain = var.domain_name
  type   = "CNAME"
  name   = each.value.name
  value  = each.value.target
  # TTL court : les machines sont ephemeres.
  ttl = 60

  depends_on = [digitalocean_record.otel_demo_collector_dns]
}

resource "digitalocean_project" "training" {
  name        = "training"
  description = "Projet"
  purpose     = "Web Application"
  environment = "Development"
  resources = flatten([
    [for droplet in digitalocean_droplet.clt : droplet.urn],
    [for droplet in digitalocean_droplet.srv : droplet.urn]
  ])
}

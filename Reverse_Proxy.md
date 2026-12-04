# Reverse proxy et accès par FQDN

# Constat

Les participants se connectent depuis des réseaux qui filtrent les ports : seuls TCP 80 et TCP 443 atteignent les VM `clt-N` et `srv-N`. Tous les labs qui demandent d'ouvrir un port exotique dans le navigateur sont donc inaccessibles : Jaeger sur 16686, Prometheus sur 9090, Grafana sur 3000, Kibana sur 5601, Consul sur 8500, les applications sur 4000, 5000, 8000 ou 8080, et les récepteurs OTLP sur 4317 et 4318.

Le filtrage est côté réseau du participant, pas sur la VM : `ufw` y est désactivé, donc tous ces ports répondent bien localement. C'est bien l'accès depuis l'extérieur qu'il faut ramener sur 80 ou 443.

> [!WARNING]
>
> Cette PR est preparatoire : elle ne deploie aucun service. Les CNAME existeront apres l'apply Terraform, mais les FQDN ne repondront qu'une fois Nginx installe et Caddy recharge sur chaque VM, comme decrit a la section Mise en oeuvre.

# Contrainte

Le port 443 de chaque VM est déjà occupé par Caddy, qui publie le terminal web `ttyd` en HTTPS avec un certificat Let's Encrypt. Le port 80 est également utilisé par Caddy, pour la redirection HTTP vers HTTPS et pour le challenge ACME HTTP-01. On ne peut donc pas faire écouter un nouveau service sur l'un de ces deux ports sans déplacer Caddy.

Deux labs constatent déjà cette occupation : `Lab_Logs.md:36` et `Lab_OpenTelemetry_Demo.md:53`.

# Architecture retenue

Je propose un reverse proxy Nginx par VM, qui écoute sur le port 80 et route sur le FQDN demandé, c'est-à-dire sur le header `Host` :

- `clt-N.<domain_name>` et `srv-N.<domain_name>` sont redirigés en 301 vers Caddy sur 443, pour le terminal web ;
- `<application>-N.<domain_name>` est renvoyé vers le backend local sur son port d'origine.

```mermaid
---
title: Un seul port publie, un routage par FQDN
---
flowchart LR
  N(["Navigateur du participant<br/>reseau filtre : 80 et 443 seulement"]) -->|:80| NGX[["Nginx<br/>reverse proxy, :80"]]
  N -->|:443| CAD[["Caddy<br/>terminal web, :443"]]
  NGX -.->|"301 vers :443"| CAD
  NGX -->|"Host jaeger-N"| J["Jaeger :16686"]
  NGX -->|"Host prometheus-N"| P["Prometheus :9090"]
  NGX -->|"Host flask-N"| A["Applications :4000, :5000, :8000"]
  CAD -->|:7681| TTYD[("ttyd")]
```

Caddy conserve le port 443 et son certificat, mais il quitte le port 80 : son listener HTTP interne passe sur 8081 avec `http_port 8081`, et le renouvellement Let's Encrypt se fait par TLS-ALPN-01 sur 443 avec `disable_http_challenge`. Le port 80 devient disponible pour Nginx. Le terminal web reste exclusivement en HTTPS sur 443 : Nginx répond en 301 sur le port 80 pour ces deux FQDN. Les identifiants de la basic auth de `ttyd` ne transitent donc jamais en clair sur le réseau du participant, et Caddy continue de gérer directement les WebSockets.

Le trafic des applications passe en HTTP clair sur le port 80. C'est une limite assumée pour un environnement de formation éphémère, mais elle ne vaut pas pour les identifiants.

> [!WARNING]
>
> Les interfaces qui demandent une authentification voient leurs identifiants circuler en clair sur le port 80 : Grafana (`admin/admin` dans le lab Métriques), Kibana, Consul et toute application qui pose une basic auth. Le terminal web échappe à ce risque grace a la redirection 301 vers 443. Pour un usage réel, il faut terminer le TLS sur 443 avec un certificat wildcard, ou faire en sorte que ces interfaces ne demandent plus d'identifiants.

Une évolution possible est un certificat wildcard `*.monlab.top` obtenu par DNS-01 auprès de l'API DigitalOcean, qui permettrait de terminer le TLS sur 443 pour tous les FQDN.

## Variante écartée

Caddy sait déjà router par FQDN et obtenir un certificat pour chaque nom : ajouter les sites `jaeger-N.<domain_name>` à son Caddyfile serait plus court et éviterait Nginx. Je ne l'ai pas retenue parce que la demande porte sur un reverse proxy Nginx, et parce que je préfère garder le terminal web et les applications sur des services distincts. Je signale cette variante pour que le choix reste explicite.

# Enregistrements DNS

Un CNAME par application et par groupe pointe vers la VM qui héberge le backend, sur le modèle des deux CNAME du lab Demo OpenTelemetry. La liste est dans `tf/reverse-proxy-apps.json` : elle sert à la fois à `tf/main.tf` pour créer les CNAME et à `config/reverse-proxy/render.py` pour générer les blocs `server` de Nginx. Ajouter une application se fait en une ligne dans ce fichier.

Les deux CNAME du lab Demo ont `cname: false` : ils existent déjà dans `main.tf`, je les réutilise pour que `http://otel-demo-N.<domain_name>/` remplace `http://otel-demo-N.<domain_name>:8080/` sans créer de doublon. Le header `Host` d'origine est transmis, ce qui conserve le routage par `HTTPRoute` du Gateway API.

## FQDN retenus

| FQDN | VM | Port du backend | Lab |
|---|---|---|---|
| `jaeger-N` | srv | 16686 | Collector OTel |
| `prometheus-N` | srv | 9090 | Métriques |
| `grafana-N` | srv | 3000 | Métriques |
| `kibana-N` | srv | 5601 | Logs |
| `consul-N` | srv | 8500 | ServiceDiscovery |
| `otel-demo-N` | srv | 8080 | Demo OTel, CNAME existant |
| `otel-demo-collector-N` | srv | 8080 | Demo OTel, CNAME existant |
| `node-exporter-N` | clt | 9100 | Métriques |
| `flask-N` | clt | 5000 | Métriques |
| `python-metrics-N` | clt | 8000 | Métriques |
| `messenger-N` | clt | 4000 | Traces distribuées |
| `notifier-N` | clt | 5000 | Traces distribuées |
| `traces-ingress-N` | clt | 8080 | Traces distribuées |
| `jaeger-clt-N` | clt | 16686 | Traces distribuées |

Douze nouveaux CNAME par groupe, soit quarante-huit enregistrements pour quatre groupes. Ils s'ajoutent aux familles déjà présentes et amplifient le deadlock 422 de l'API DigitalOcean : le workspace HCP Terraform doit garder `TFE_PARALLELISM=1`, comme documenté dans `tf/README.md`. La nouvelle ressource est une seule ressource `for_each`, chaînée après les CNAME existants par `depends_on`.

## Ports non couverts par cette première liste

| Port | Machine | Emploi | Raison |
|---|---|---|---|
| 8404, 5555, 9898 | srv | HAProxy stats, Dataplane, podinfo | ServiceDiscovery, à ajouter au JSON si le lab doit être accessible à distance |
| 15672, 81, 5999, 8126 | clt | RabbitMQ management, Librespeed, expvar, agent Datadog | Traces distribuées, ports secondaires |
| 3100, 5000, 5001, 13133, 8889 | clt ou srv | Loki, grocery-store, inventory, health_check, exporter Prometheus | Diag, dont la VM n'est pas fixée par le lab |
| 4317 | les deux | OTLP/gRPC | pas du HTTP, nécessiterait un proxy `stream` dédié |
| 4318 | les deux | OTLP/HTTP | peut être routé comme les autres applications, à ajouter au JSON |
| 3306, 5432, 5433, 5672, 8300-8302, 8600, 6831 UDP | les deux | bases, AMQP, RPC et DNS Consul, agent Jaeger | protocoles non HTTP ou trafic interne, hors périmètre d'un reverse proxy HTTP |
| 80 | les deux | frontend HAProxy et podinfo | déjà pris par Caddy puis par Nginx, voir les conflits ci-dessous |

# Conflits à arbitrer

Jaeger tourne sur `clt-N` dans Traces distribuées et sur `srv-N` dans Collector OTel et Diag. Un CNAME ne peut pointer que vers une seule VM : j'ai retenu `jaeger-N` vers `srv-N` et `jaeger-clt-N` vers `clt-N`. Une autre option serait de faire pointer tous les CNAME vers `srv-N` et de router vers `clt-N` par le réseau privé du VPC, au prix d'une configuration plus fragile.

Trois labs essaient de binder le port 80 de la VM malgré Caddy : HAProxy dans ServiceDiscovery, podinfo sur `clt-N`, et l'ingress nginx de Traces distribuées dans un extrait de compose. Une fois Nginx sur ce port, ces labs devront passer par le FQDN qui leur est attribué, ou changer leur propre port publié.

Le lab Diag ne fixe pas la machine sur laquelle il tourne : ses FQDN ne peuvent pas être décidés sans choisir une VM par défaut. Aucune entrée du JSON ne lui est donc associée. S'il est lance sur `clt-N`, ses interfaces Jaeger, Prometheus et Grafana restent sur des ports filtres : il faudra soit fixer la VM de ce lab, soit ajouter des FQDN dedies pointant vers `clt-N`.

Les flux qui ne sont pas du HTTP ne passent pas par ce proxy : OTLP/gRPC, AMQP, les bases, et l'UDP de Consul et de l'agent Jaeger.

# Contenu de la PR

| Fichier | Rôle |
|---|---|
| `tf/reverse-proxy-apps.json` | Source unique des FQDN, de la VM cible et du port du backend |
| `tf/main.tf` | `locals.reverse_proxy_apps` et la ressource `digitalocean_record.reverse_proxy_dns` |
| `tf/README.md` | Section sur l'accès par FQDN et mise à jour de la section sur le deadlock DNS |
| `config/reverse-proxy/render.py` | Génère le `nginx.conf` de `clt-N` ou `srv-N` à partir du JSON |
| `config/reverse-proxy/Caddyfile` | Caddyfile de référence avec `http_port 8081` et TLS-ALPN-01 |
| `Reverse_Proxy.md` | Ce document |
| `README.md` | Lien vers le document |

La PR ne modifie aucun fichier cloud-init. Intégrer la configuration au démarrage changerait `user_data` et forcerait le remplacement de tous les droplets au prochain apply Terraform Cloud. Les fichiers de `config/reverse-proxy/` sont donc prêts à être déployés, mais leur intégration au provisioning est renvoyée à une reconstruction planifiée. Les CNAME, eux, ne touchent pas `user_data` et peuvent être créés sans rebâtir les machines.

La PR ne modifie pas non plus les labs : remplacer `http://$SRV_HOST:16686` par `http://jaeger-N.<domain_name>/` est un chantier par lab, à faire une fois l'accès validé sur un groupe de test.

# Mise en œuvre

1. Fusionner cette PR et appliquer le plan Terraform pour créer les CNAME, avec `TFE_PARALLELISM=1`.
2. Sur un groupe de test, basculer le port 80 de Caddy vers Nginx. Les cloud-init actuels n'installent pas Nginx et le Caddyfile en place occupe encore le port 80 : sans cette etape, les FQDN crees par Terraform ne repondent pas. Le depot n'est pas clone sur les VM, il faut d'abord y copier `config/reverse-proxy/Caddyfile`, `config/reverse-proxy/render.py` et `tf/reverse-proxy-apps.json` (par `scp` ou `wget` depuis GitHub).

```bash
# Sur chaque VM du groupe, en root. Les variables viennent de lab-env.sh.
apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y nginx
systemctl stop nginx    # l'installation a pu le lancer sur le 80 encore pris par Caddy

# 1. Caddy quitte le port 80 et passe en TLS-ALPN-01.
sed -e "s/clt-0/$(hostname)/g" -e "s/monlab.top/${LAB_DOMAIN}/g" \
  Caddyfile > /etc/caddy/Caddyfile
caddy validate --config /etc/caddy/Caddyfile
systemctl reload caddy          # libere le port 80

# 2. Nginx prend le port 80 (remplacer clt par srv sur srv-N).
python3 render.py reverse-proxy-apps.json clt "$LAB_ID" "$LAB_DOMAIN" \
  > /etc/nginx/nginx.conf
nginx -t
systemctl enable --now nginx
```

L'ordre compte : recharger Caddy avant de demarrer Nginx, sinon les deux services se disputent le port 80. Controler ensuite la redirection 301 du terminal web, l'acces a Jaeger et l'acces a une application sur `clt-N`.
3. Modifier les labs pour utiliser les FQDN à la place des URL avec port.
4. Lors d'une reconstruction planifiée, reporter les deux fichiers dans `tf/cloud-init-clt.yaml` et `tf/cloud-init-srv.yaml`, puis vérifier que le challenge TLS-ALPN-01 renouvelle bien le certificat.

# Points ouverts

- Le port 443 reste occupé par Caddy : si l'objectif devient de tout servir en HTTPS, il faut trancher entre un certificat wildcard partagé et le remplacement de Caddy par Nginx sur 443. C'est aussi ce qui lèverait le risque sur les identifiants en clair décrit plus haut.
- Les backends qui ne tournent pas en permanence : un FQDN créé pour une application absente répondra en 502 tant que le lab correspondant n'est pas démarré. C'est le comportement attendu, à préciser dans chaque lab.
- La redirection 301 impose un aller-retour au navigateur pour le terminal web, mais elle évite tout transport en clair des identifiants de la basic auth.
- Le nombre de CNAME créés d'un seul coup : si le deadlock 422 réapparaît malgré `TFE_PARALLELISM=1`, il faudra étaler la création sur plusieurs runs ou réduire la liste aux applications réellement utilisées en séance.

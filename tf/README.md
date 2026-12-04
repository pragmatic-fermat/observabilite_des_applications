# Infrastructure des labs (Terraform)

Ce dossier decrit les machines des labs sur DigitalOcean : un couple `clt-N` /
`srv-N` par groupe, avec un terminal web HTTPS sur chacune.

## Ressources creees

Pour chaque numero N de 0 a `group_count - 1` :

- un droplet `clt-N` (machine cliente) et un droplet `srv-N` (machine serveur, qui porte aussi les clusters kind des labs logs et demo), initialises par `cloud-init-clt.yaml` et `cloud-init-srv.yaml` ;
- un VPC `vpc-N` (plage `10.20.N.0/24`, decoupee depuis `vpc_base_range`) dans lequel sont places les deux droplets du groupe : les machines d'un meme groupe se voient sur le reseau prive, les groupes restent cloisonnes entre eux ;
- deux enregistrements DNS `clt-N` et `srv-N` dans la zone `domain_name`, avec un TTL de 60 secondes adapte aux machines ephemeres ;
- deux CNAME pour le lab Demo OpenTelemetry, `otel-demo-N` (la boutique) et `otel-demo-collector-N` (le recepteur OTLP), pointant tous deux vers `srv-N.<domain_name>` : le trafic entre par le port 8080 publie par kind sur `srv-N`, et c'est le header `Host` qui distingue les deux routes ;
- un tag commun (`tag_name`) et un projet DigitalOcean `training` qui regroupe les droplets (les VPC ne sont pas assignables a un projet, ils restent en dehors).

## Outils communs aux deux machines

Les deux gabarits cloud-init installent `jq`, utilise par les labs pour lire les reponses JSON des API (Jaeger, Kubernetes, Grafana Cloud). Il est disponible des le premier terminal, sans installation supplementaire.

## Terminal web

Chaque machine expose un terminal web sur `https://clt-N.<domaine>` et
`https://srv-N.<domaine>` :

- `ttyd` ecoute uniquement sur `127.0.0.1:7681` et ouvre des sessions directement en root ;
- Caddy publie ce port en HTTPS et obtient le certificat Let's Encrypt automatiquement, ce qui suppose que les enregistrements DNS pointent deja vers les droplets ;
- l'acces est protege par une basic auth, utilisateur `stagiaire`, mot de passe de la variable `webshell_password`.

Le binaire `ttyd` est epingle en version 1.7.7. Caddy est installe depuis son
depot officiel, sans epinglage de version.

## Acces SSH entre clt-N et srv-N

Les deux machines d'un groupe recoivent la meme paire de cles SSH, non
personnelle et ephemere : cle privee dans `/root/.ssh/id_ed25519`, cle publique
dans `/root/.ssh/id_ed25519.pub` et dans `/root/.ssh/authorized_keys`. Chaque
machine peut donc joindre l'autre sans mot de passe, dans les deux sens :

```bash
ssh root@$SRV_HOST   # depuis clt-N
ssh root@$CLT_HOST   # depuis srv-N
```

Les variables d'environnement sont ecrites par cloud-init dans
`/etc/profile.d/lab-env.sh`, puis chargees dans les sessions bash, y compris
celles ouvertes par le terminal web :

| Variable | Valeur |
|---|---|
| `LAB_ID` | `N`, le numero du groupe |
| `LAB_DOMAIN` | la valeur de la variable TFC `domain_name` |
| `CLT_HOST` | `clt-N.<domain_name>` |
| `SRV_HOST` | `srv-N.<domain_name>` |

La variable `CLT_HOST` designe toujours `clt-N` et la variable `SRV_HOST`
toujours `srv-N`, avec `N` le numero du groupe (de 0 a `group_count - 1`). La
partie FQDN est la valeur de la variable Terraform Cloud `domain_name`, transmise
au gabarit cloud-init sous le nom `lab_domain` par `main.tf`. Les deux noms sont
fournis aux deux machines : une session sur `srv-N` connait `CLT_HOST`, et une
session sur `clt-N` connait `SRV_HOST`.

Les noms courts `clt-N` et `srv-N` sont aussi resolus sur chaque machine, grace
a deux lignes ajoutees a `/etc/hosts` par cloud-init. Leur valeur est obtenue en
interrogeant les FQDN, avec une boucle d'attente : Terraform cree les
enregistrements DNS apres les droplets, donc ils n'existent pas encore au premier
instant du demarrage. Les noms courts pointent ainsi vers les memes IP que les
FQDN, sans supposer une attribution fixe d'adresses privees dans le VPC. Ils
fonctionnent entre les deux VM d'un meme groupe ; depuis l'exterieur, utilisez
les FQDN.

Les variables d'environnement sont chargees dans les shells interactifs, y
compris ceux du terminal web. Une commande SSH non interactive ne lit pas ces
fichiers de profil : utilisez `bash -lc` cote distant quand une commande a
besoin de `$CLT_HOST` ou de `$SRV_HOST` :

```bash
ssh root@clt-N bash -lc 'echo $SRV_HOST'
```

Les fichiers cloud-init restent en ASCII pur : un passage par TFC puis par l'API
DigitalOcean a deja reencode en Latin-1 un commentaire accentue, rendant le YAML
illisible au demarrage.

## Utilisation avec Terraform Cloud

Creez un workspace relie a ce depot et indiquez `tf` comme repertoire de
travail Terraform. Definissez ensuite les variables dans le workspace :

| Variable | Type | Role |
|---|---|---|
| `do_token` | Terraform, sensible | Jeton d'API DigitalOcean |
| `root_password` | Terraform, sensible | Mot de passe du compte root, injecte dans les fichiers cloud-init |
| `webshell_password` | Terraform, sensible | Mot de passe du terminal web, communique aux participants |
| `domain_name` | Terraform | Zone DNS DigitalOcean qui recoit les enregistrements |
| `tag_name` | Terraform | Nom du tag applique aux droplets |
| `group_count` | Terraform | Nombre d'environnements |

Les autres variables (`region_name`, `droplet_size`, `droplet_image`,
`ssh_keys`, `vpc_base_range`) ont leur valeur dans `common.auto.tfvars`. Aucun
secret ne doit etre ecrit dans ce dossier.

## Controle en local

```bash
cd tf
terraform init -backend=false
terraform validate
```

# Infrastructure des labs (Terraform)

Ce dossier decrit les machines des labs sur DigitalOcean : un couple `clt-N` /
`srv-N` par groupe, avec un terminal web HTTPS sur chacune.

## Ressources creees

Pour chaque numero N de 0 a `group_count - 1` :

- un droplet `clt-N` (machine cliente) et un droplet `srv-N` (machine serveur, qui porte aussi les clusters kind des labs logs et demo), initialises par `cloud-init-clt.yaml` et `cloud-init-srv.yaml` ;
- un VPC `vpc-N` (plage `10.20.N.0/24`, decoupee depuis `vpc_base_range`) dans lequel sont places les deux droplets du groupe : les machines d'un meme groupe se voient sur le reseau prive, les groupes restent cloisonnes entre eux ;
- deux enregistrements DNS `clt-N` et `srv-N` dans la zone `domain_name`, avec un TTL de 60 secondes adapte aux machines ephemeres ;
- deux CNAME pour le lab Demo OpenTelemetry, `otel-demo-N` (la boutique) et `otel-demo-collector-N` (le recepteur OTLP), pointant tous deux vers `srv-N.<domain_name>` : le trafic entre par le port 8080 publie par kind sur `srv-N`, et c'est le header `Host` qui distingue les deux routes ;
- les CNAME d'applications de `reverse-proxy-apps.json`, un par application et par groupe, qui pointent vers la VM qui heberge le backend : ils permettent d'acceder aux labs par le port 80 au lieu d'un port exotique (voir [Reverse_Proxy.md](../Reverse_Proxy.md)) ;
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

## Acces par FQDN et reverse proxy

Les reseaux des participants ne laissent passer que TCP 80 et TCP 443. Les
applications des labs qui ecoutent sur d'autres ports (Jaeger 16686,
Prometheus 9090, Grafana 3000, Kibana 5601, Consul 8500, les applications
sur 4000, 5000, 8000 ou 8080) ne sont donc pas joignables directement depuis
leur navigateur.

Le document [Reverse_Proxy.md](../Reverse_Proxy.md) decrit l'architecture
retenue : un reverse proxy Nginx sur le port 80 de chaque VM, qui route sur le
FQDN demande, et Caddy qui conserve le 443 pour le terminal web.
Les FQDN du terminal web sont rediriges en 301 du port 80 vers 443, pour que
la basic auth de `ttyd` ne circule pas en clair.

`reverse-proxy-apps.json` est la source unique des FQDN : `main.tf` y lit la
liste pour creer les CNAME, et `config/reverse-proxy/render.py` y lit les
memes entrees pour generer les blocs `server` de Nginx. Pour chaque groupe N,
le participant ouvre `http://<application>-N.<domain_name>/` au lieu de
`http://<machine>-N.<domain_name>:<port>/`. Les deux CNAME du lab Demo OTel
sont reutilises, sans doublon.

Cette configuration n'est pas encore integree aux cloud-init : le faire
modifierait `user_data` et remplacerait les droplets au prochain apply. Elle
est a reporter dans `cloud-init-clt.yaml` et `cloud-init-srv.yaml` lors d'une
reconstruction planifiee. Les CNAME seuls ne declenchent aucun rebuild.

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
| `TFE_PARALLELISM` | Environnement | `1`, pour serialiser les operations du run, voir ci-dessous |

Les autres variables (`region_name`, `droplet_size`, `droplet_image`,
`ssh_keys`, `vpc_base_range`) ont leur valeur dans `common.auto.tfvars`. Aucun
secret ne doit etre ecrit dans ce dossier.

## Enregistrements DNS et erreurs de deadlock

Quand un run cree plusieurs groupes d'un coup, l'API DigitalOcean peut
refuser la creation d'un enregistrement avec :

```text
Error: Failed to create record: POST https://api.digitalocean.com/v2/domains/<zone>/records: 422
Error 1213 (40001): Deadlock found when trying to get lock; try restarting transaction
```

Les familles d'enregistrements (`clt-N`, `srv-N`, `otel-demo-N`,
`otel-demo-collector-N` et les CNAME d'applications de
`reverse-proxy-apps.json`) ecrivent dans la meme zone. Terraform lance jusqu'a
10 operations en parallele par defaut, et le provider DigitalOcean ne rejoue
pas les reponses 422 : sa logique de retry couvre les erreurs de connexion,
les 429 et les 5xx. Le run s'arrete donc alors qu'une partie des
enregistrements a deja ete creee.

Deux mesures sont en place :

1. Dans `main.tf`, les ressources `digitalocean_record` sont reliees
   par `depends_on`. Elles se creent famille par famille, ce qui reduit le
   nombre d'ecritures simultanees dans la zone. Les instances d'une meme
   famille utilisent `count` et restent paralleles entre elles : Terraform ne
   permet pas de les chainer depuis le code.
2. Dans le workspace HCP Terraform, la variable d'environnement
   `TFE_PARALLELISM` reglee a `1` passe `-parallelism=1` au run et serialise
   toutes les operations, y compris les instances d'une meme famille. C'est
   le reglage qui traite la cause du deadlock. Le run est plus lent, mais il
   ne depend plus de l'ordre d'arrivee des requetes. Si le workspace utilise
   un agent Terraform Cloud, `TFE_PARALLELISM` n'est pas pris en charge :
   utiliser `TF_CLI_ARGS_apply` avec la valeur `-parallelism=1`.

Pour reprendre un run echoue, ajoutez la variable puis relancez le run.
Terraform ne recree que les enregistrements absents de l'etat, et les
droplets deja crees ne sont pas touches. Aucune destruction ni aucun
remplacement n'est necessaire.

Ces deux mesures ne modifient ni `user_data`, ni les attributs des droplets,
ni la valeur des enregistrements DNS : un run qui les applique ne reconstruit
pas les machines.

## Controle en local

```bash
cd tf
terraform init -backend=false
terraform validate
```

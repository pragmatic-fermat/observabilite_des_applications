# Objectifs

- [Export de logs (non-)structurés depuis un serveur Linux avec l’agent `Beats` (`FileBeats`) vers `ElasticSearch`/`Kibana`](#export-de-logs-vers-elastic-avec-filebeat)
- [Export de logs depuis un cluster Kubernetes vers `Grafana_Cloud` avec l'agent `Alloy`](#export-de-logs-depuis-k8s)
- [Visualisation dans `Grafana Loki`](#visualisation-dans-grafana-loki)

## Export de logs vers Elastic avec Filebeat

Sur la VM `srv`, nous allons :
- installer `nginx`
- lancer des containers `Elastic` et `Filebeat`

Nous constaterons que l'utilisation de logs structurés est plus que souhaitable...

Voici le chemin des logs mis en place sur cette VM :

```mermaid
flowchart LR
  subgraph srv["VM srv"]
    NG["nginx<br/>access.log et error.log"]
    AU["/var/log/auth.log"]
    FB["Filebeat<br/>module nginx et input log"]
    ES["Elasticsearch<br/>:9200, index nginx-logs"]
    KI["Kibana<br/>:5601, Discover"]
    NG -->|"module nginx : champs structurés"| FB
    AU -->|"input log : texte brut"| FB
    FB -->|"output.elasticsearch"| ES
    ES -->|"lecture via l'index pattern *"| KI
  end
```

Ce schéma ne montre que le trajet des logs sur `srv`. Je laisse de côté le réglage `vm.max_map_count`, le temps de démarrage de Kibana et les écrans de recherche. La distinction à retenir est celle des deux flèches qui arrivent sur Filebeat : le module `nginx` découpe les lignes en champs, alors que `auth.log` reste une ligne de texte, ce qui explique l'écart de recherche constaté dans les captures plus bas.

### Installation de `nginx`

Le port 80 de la VM est déjà occupé par Caddy (le terminal web). Nous déplaçons donc `nginx` sur le port 8088, le redémarrons et générons quelques requêtes pour alimenter `access.log` et `error.log` :

```bash
DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a apt install -y nginx
sed -i "s/80 default_server/8088 default_server/g" /etc/nginx/sites-available/default
systemctl restart nginx
curl -s -o /dev/null http://127.0.0.1:8088/
curl -s -o /dev/null http://127.0.0.1:8088/inexistant
```
### Lancement de `Elastic` et `Filebeat`

L'installation d'un Elastic on-prem dans ses dernières versions est incroyablement complexe ...

Il faut d'abord positionner une variable à un seuil minimum :
```
echo "vm.max_map_count=262144" >> /etc/sysctl.conf
sysctl -p
```

Changeons de répertoire :
```
mkdir -p /home/elastic
cd /home/elastic
```

Puis créeons le fichier `docker-compose.yaml` suivant
```
cat <<EOF > docker-compose.yaml
services:
  elasticsearch:
    image: elasticsearch:7.17.3
    environment:
      - discovery.type=single-node
  
  kibana:
    image: kibana:7.17.3
    environment:
      - ELASTICSEARCH_HOSTS=http://elasticsearch:9200
    ports:
      - 5601:5601
  
  shipper:
    image: docker.elastic.co/beats/filebeat:8.14.0
    user: root
    volumes:
      - /var/log/:/var/log-external
      - ./filebeat.yml:/usr/share/filebeat/filebeat.yml
EOF
```

et le fichier de configuration `filebeat.yml` suivant :
```
cat <<EOF > filebeat.yml
filebeat.modules:
- module: nginx
  access:
    var.paths: ["/var/log-external/nginx/access.log"]
  error:
    var.paths: ["/var/log-external/nginx/error.log"]

filebeat.inputs:
- type: log
  paths:
    - /var/log-external/auth.log

output.elasticsearch:
  hosts: elasticsearch:9200
  indices:
    - index: "nginx-logs"
EOF
```

et lançons les containers :
```
docker compose up -d
```

### Interface de restitution (`Kibana`)

Naviguons sur `http://srv-N.<domain_name>:5601` (ou `http://IP_srv:5601`)

Pendant plusieurs minutes vous aurez :
![kibana_wait](/img/kibana-wait.png)

Après avoir cliqué sur "Explore on my own", allez ensuite dans les menus à gauche :
```
Management > Stack Management > Kibana > Index Patterns > Create index pattern 
```
Puis dans la fenetre modale :
```
> name: *, Timestamp field: @timestamp > Create index pattern
```

Allez ensuite dans le menu global de la racine à gauche  ```Analytics > Discover``` :
![kibana1](/img/kibana1.png)

On constate que le module a parsé les logs `nginx` de façon structurée (via un module `filebeat`) et de façon texte pour les `auth.log`

![struct](/img/struct.png)


![non-struct](/img/non-struct.png)

Comparez la simplicité de recherche suivant le format, et la capacité de recherche croisée...

### Cleanup

```bash
systemctl stop nginx.service
cd /home/elastic && docker compose down
```

## Export de logs depuis K8s

### Mise en place du cluster Kubernetes (piloté depuis la VM srv)

Pré-requis :

- Créer un compte (gratuit) sur [Grafanalabs](https://grafana.com/)
- Les outils `kubectl`, `helm` et `kind` sont déjà installés sur la VM `srv` à sa création

Le cluster du lab tourne sur la VM `srv` elle-même, dans Docker, via `kind` : un control-plane et un worker, pour vérifier en fin de lab qu'un DaemonSet tourne bien sur chaque nœud. Si la stack Elastic et Kibana de la partie précédente tourne encore, arrêtons-la pour libérer la RAM :

```bash
cd /home/elastic && docker compose down
```

Vérifions les outils :

```bash
kind version
kubectl version --client
helm version
```

### Nettoyage du cluster kind du lab

Une machine réutilisée d'une séance à l'autre peut garder le cluster `logs` de la séance précédente, qui occupe de la RAM et le port de l'API server. Vérifions ce qui tourne, puis supprimons uniquement le cluster de ce lab :

```bash
kind get clusters
kind delete cluster --name logs
```

> [!NOTE]
> `kind delete cluster --name logs` ne touche qu'au cluster du lab Logs. La VM `srv-N` héberge aussi le cluster `demo` du [Lab Demo Otel](/Lab_OpenTelemetry_Demo.md) : ne le supprimez pas ici. Si `kind get clusters` montre d'autres clusters d'une séance précédente, supprimez-les nommément (`kind delete cluster --name <nom>`) seulement après avoir vérifié qu'aucun autre lab n'est en cours.

Créons le fichier de configuration du cluster. Le patch `taints: []` retire le taint que `kind` pose par défaut sur le control-plane : sans lui, les DaemonSets de la suite ne tourneraient que sur le worker :

```bash
cat <<EOF > /root/kind-logs.yaml
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
name: logs
kubeadmConfigPatches:
- |
  kind: InitConfiguration
  nodeRegistration:
    taints: []
nodes:
  - role: control-plane
  - role: worker
EOF
```

Créons le cluster (une à deux minutes, le temps de tirer l'image du nœud) :

```bash
kind create cluster --name logs --config /root/kind-logs.yaml --wait 3m
```

Vérifions que l'accès est OK :

```bash
kubectl cluster-info
```

Ce qui doit donner :

```
Kubernetes control plane is running at https://127.0.0.1:xxxxx
CoreDNS is running at https://127.0.0.1:xxxxx/api/v1/namespaces/kube-system/services/kube-dns:dns/proxy
```

Puis :

```bash
kubectl wait --for=condition=Ready nodes --all --timeout=60s
kubectl get nodes
```

```
NAME                 STATUS   ROLES           AGE     VERSION
logs-control-plane   Ready    control-plane   2m      v1.37.0
logs-worker          Ready    <none>          2m      v1.37.0
```

Pour note, une *cheat-sheet* des commandes kubectl est disponible [ici](https://kubernetes.io/fr/docs/reference/kubectl/cheatsheet/)

### Installation du HelmChart Grafana

Dans le portail Grafana Cloud, ouvrons `Observability > Kubernetes > Kubernetes Overview`. L'écran présente deux cartes : il faut d'abord activer le produit avec **Activate Kubernetes Monitoring**, ce qui débloque ensuite **Start sending data**.

![grafana_labs](/img/graf-cloud-01-overview.png)

Après activation, le premier bouton devient `Deactivate` et `Start sending data` est actif :

![grafana_labs](/img/graf-cloud-02-activate.png)

Cliquer sur `Start sending data`. Le portail ouvre l'assistant `Configuration`. Si les règles d'alerte ne sont pas encore installées, une bannière le signale avec un bouton `Go to configuration` :

![grafana_labs](/img/graf-cloud-03-warning.png)

L'assistant comporte cinq étapes :

1. **Backend and distribution** : cliquer sur `Install` pour installer les règles d'alerte et d'enregistrement, garder la plateforme `Kubernetes` sélectionnée, puis `Next`.

![grafana_labs](/img/graf-cloud-04-backend.png)

2. **Access token** : choisir `Create a new token`, donner un nom au jeton, conserver l'expiration et les scopes proposés. Le jeton est inséré automatiquement dans la commande générée à l'étape 5 : c'est la valeur à ne pas perdre.

![grafana_labs](/img/graf-cloud-05-token.png)

3. **Choose setup** : pour un cluster kind de formation, `Lightweight - Quick start` suffit ; les réglages pourront être affinés plus tard sans réinstallation.

![grafana_labs](/img/graf-cloud-06-setup.png)

4. **Monitoring** : laisser les deux options recommandées activées (`Enable Kubernetes monitoring` et `Auto-discover services on my cluster`), puis `Next`.

![grafana_labs](/img/graf-cloud-07-monitoring.png)

5. **Deployment** : copier la commande Helm générée grâce à l'icône presse-papier et l'exécuter sur `srv-N`, dans le contexte du cluster kind `logs`. La commande déploie la chart `k8s-monitoring` et la chart `alloy` avec une configuration distante (Fleet Management) ; elle se termine par un bloc `--values - <<EOF` qui contient le jeton. Ne pas épingler la version : le portail génère ses valeurs pour la version de chart en cours.

![grafana_labs](/img/graf-cloud-08-command.png)

**Attention à bien vérifier que la valeur du jeton est bien présente dans la commande copiée.**

Relever les noms de releases et le namespace indiqués par la commande : avec l'assistant actuel, ce sont `grafana-cloud` et `grafana-cloud-alloy` dans le namespace `monitoring`. La vérification se fait dans le portail avec `Test connection` : les six lignes doivent passer en `Success`.

![grafana_labs](/img/graf-cloud-09-success.png)

Côté cluster, `kubectl get ds -n monitoring` en fin de lab confirme que les DaemonSets tournent sur les deux nœuds.

En cas d'erreur, nettoyer les deux releases avant de rejouer la commande :

```bash
helm uninstall grafana-cloud -n monitoring
helm uninstall grafana-cloud-alloy -n monitoring
```

Ce que les charts Helm ont déployé, vu du côté des logs :

```mermaid
flowchart LR
  subgraph k8s["Cluster Kubernetes"]
    PODS["Pods des 2 noeuds"]
    ALLOY["Alloy, DaemonSet grafana-cloud-alloy<br/>un exemplaire par noeud"]
    PODS -->|"lecture des logs des containers"| ALLOY
  end
  subgraph cloud["Grafana Cloud"]
    PORTAL["Portail de monitoring"]
    DRILL["Loki : Explore, puis Drilldown"]
    PORTAL -.->|"menus Explore / Drilldown"| DRILL
  end
  ALLOY -->|"envoi des logs"| PORTAL
```

Ce schéma ne montre que le chemin des logs du cluster vers Grafana Cloud. Je laisse de côté les métriques, remontées par le DaemonSet `grafana-cloud-node-exporter` et le déploiement `grafana-cloud-kube-state-metrics`, la configuration distante, le Token et les écrans de vérification du portail. La commande `kubectl get ds -n monitoring` sert à vérifier qu'un exemplaire d'Alloy tourne bien sur chaque noeud.

## Visualisation dans `Grafana Loki`

Les captures ci-dessous montrent l'interface de la séance ; les libellés exacts des menus peuvent évoluer, la démarche reste la même.

On peut vérifier le statut de l'installation : après quelques minutes, les métriques du cluster remontent bien (cliquer sur 'Refresh' ou **changer de data-source** si besoin , tout doit être vert ...sauf Windows):

![grafana_labs](/img/graf6.png)


![grafana_labs](/img/graf7.png)

On peut ensuite explorer les métriques et les logs :

![grafana_labs](/img/graf8.png)

Récemment, le menu a changé de nom : DRILLDOWN

![grafana_labs](/img/graf9.png)

Pour note, les agents d'observabilité ```Alloy``` et ```NodeExporter``` sous déployés sous la forme de `DaemonSet`

```bash
kubectl get ds -n monitoring
```

```
NAME                          DESIRED   CURRENT   READY   UP-TO-DATE   AVAILABLE   NODE SELECTOR            AGE
grafana-cloud-alloy           2         2         2       2            2           kubernetes.io/os=linux   49s
grafana-cloud-node-exporter   2         2         2       2            2           kubernetes.io/os=linux   62s
```

## Cleanup
```bash
helm uninstall grafana-cloud -n monitoring
helm uninstall grafana-cloud-alloy -n monitoring
kind delete cluster --name logs
```

La partie Elastic de la première moitié du lab se remonte avec `docker compose down` depuis `/home/elastic` (déjà fait en début de partie Kubernetes).

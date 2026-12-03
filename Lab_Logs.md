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
apt install -y nginx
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

Naviguons sur http://IP_srv:5601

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
docker compose down
```

## Export de logs depuis K8s

### Mise en place du cluster Kubernetes (piloté depuis la VM srv)

Pré-requis :

- Créer un compte (gratuit) sur [Grafanalabs](https://grafana.com/)
- Les outils `kubectl`, `helm` et `kind` sont déjà installés sur la VM `srv` à sa création

Le cluster du lab tourne sur la VM `srv` elle-même, dans Docker, via `kind` : un control-plane et un worker, pour vérifier en fin de lab qu'un DaemonSet tourne bien sur chaque nœud. La partie précédente a consommé de la RAM avec Elastic et Kibana ; reprenons à vide avant de créer le cluster :

```bash
cd /home/elastic && docker compose down
```

Vérifions les outils :

```bash
kind version
kubectl version
helm version
```

Créons le fichier de configuration du cluster. Le patch `taints: []` retire le taint que `kind` pose par défaut sur le control-plane : sans lui, les DaemonSets de la suite ne tourneraient que sur le worker. Le port 80 du control-plane est publié sur la VM en 8080, pour l'ingress du [Lab Demo Otel](/Lab_OpenTelemetry_Demo.md) :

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
    extraPortMappings:
      - containerPort: 80
        hostPort: 8080
        protocol: TCP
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

> [!NOTE]
> Ce cluster n'a pas d'ingress préinstallé, contrairement au cluster fourni jusqu'à présent. Le [Lab Demo Otel](/Lab_OpenTelemetry_Demo.md) installera le sien à ce moment-là, en s'appuyant sur le port 8080 publié par le control-plane.

### Installation du HelmChart Grafana

Dans le portail GrafanaLabs, déroulons la procédure d'attachement d'un cluster k8s

Cliquer sur "Start sending data" :

![grafana_labs](/img/graf1.png)

![grafana_labs](/img/graf2.png)

![grafana_labs](/img/graf3.png)

Avec ```Helm``` nous pouvons déployons la stack de monitoring (copier/coller de l'écran de Grafanalabs grâce à l'icone presse-papier en haut à droite) :

![grafana_labs](/img/graf4.png)

**Attention à bien vérifier que la valeur du TOKEN est insérée dans la ligne de commande !!**

**Et à épingler la version du chart** : le portail génère ses valeurs pour la version du chart en cours chez Grafana. Sans `--version`, la chart évolue entre deux séances et les noms de DaemonSets comme les valeurs peuvent diverger de ce lab. Ajoutez la version au `helm upgrade` :

```
helm repo add grafana https://grafana.github.io/helm-charts &&
  helm repo update &&
  helm upgrade --install --atomic --timeout 300s grafana-k8s-monitoring grafana/k8s-monitoring \
  --version 4.6.2 \
[..]
```

Si le portail épinglait déjà une version dans la commande générée, c'est cette dernière qu'il faut garder : les valeurs collent alors à la chart demandée. Dans tous les cas, notez la version sur votre compte rendu de séance.

Ce qui donne
```
[..]
"grafana" already exists with the same configuration, skipping
Hang tight while we grab the latest from your chart repositories...
[..]
...Successfully got an update from the "grafana" chart repository
...Successfully got an update from the "prometheus-community" chart repository
Update Complete. ⎈Happy Helming!⎈
Release "grafana-k8s-monitoring" does not exist. Installing it now.
NAME: grafana-k8s-monitoring
LAST DEPLOYED: Tue Aug 13 09:06:03 2024
NAMESPACE: default
STATUS: deployed
REVISION: 1
```
En cas d'erreur, vous pouvez faire

```bash
helm uninstall grafana-k8s-monitoring
```

Notons

![grafana_labs](/img/graf5.png)

Ce que le chart Helm a déployé, vu du côté des logs :

```mermaid
flowchart LR
  subgraph k8s["Cluster Kubernetes"]
    PODS["Pods des 2 noeuds"]
    ALLOY["Alloy, DaemonSet alloy-logs<br/>un exemplaire par noeud"]
    PODS -->|"lecture des logs des containers"| ALLOY
  end
  subgraph cloud["Grafana Cloud"]
    PORTAL["Portail de monitoring"]
    DRILL["Loki : Explore, puis Drilldown"]
    PORTAL -.->|"menus Explore / Drilldown"| DRILL
  end
  ALLOY -->|"envoi des logs"| PORTAL
```

Ce schéma ne montre que le chemin des logs du cluster vers Grafana Cloud. Je laisse de côté les métriques, remontées par le DaemonSet `grafana-k8s-monitoring-node-exporter` et le StatefulSet `grafana-k8s-monitoring-alloy-metrics`, le déploiement Helm, le Token et les écrans de vérification du portail. La commande `kubectl get ds` en fin de lab sert à vérifier qu'un exemplaire d'Alloy tourne bien sur chaque noeud.

## Visualisation dans `Grafana Loki`

On peut vérifier le statut de l'installation : après quelques minutes, les métriques du cluster remontent bien (cliquer sur 'Refresh' ou **changer de data-source** si besoin , tout doit être vert ...sauf Windows):

![grafana_labs](/img/graf6.png)


![grafana_labs](/img/graf7.png)

On peut ensuite explorer les métriques et les logs :

![grafana_labs](/img/graf8.png)

Récemment, le menu a changé de nom : DRILLDOWN

![grafana_labs](/img/graf9.png)

Pour note, les agents d'observabilité ```Alloy``` et ```NodeExporter``` sous déployés sous la forme de `DaemonSet`

```bash
kubectl get ds
```

```
NAME                                   DESIRED   CURRENT   READY   UP-TO-DATE   AVAILABLE   NODE SELECTOR            AGE
grafana-k8s-monitoring-alloy-logs      2         2         2       2            2           kubernetes.io/os=linux   49s
grafana-k8s-monitoring-kepler          2         2         2       2            2           kubernetes.io/os=linux   62s
grafana-k8s-monitoring-node-exporter   2         2         2       2            2           kubernetes.io/os=linux   62s
```

## Cleanup
```bash
helm delete grafana-k8s-monitoring
kind delete cluster --name logs
```

La partie Elastic de la première moitié du lab se remonte avec `docker compose down` depuis `/home/elastic` (déjà fait en début de partie Kubernetes).

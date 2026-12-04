# Objectif

C'est un lab très complet qui permet de voir l'ensemble de la stack d'observabilité sur une application moderne complexe avec de l'instrumentation au niveau de plusieurs composants codés dans des langages différents.


## Deploiement de l'apli demo-otel

Notre objectif est de publier l'applications suivante, de l'instrumenter et de la debugger :
![darchi](/img/demo-archi.png)

Voici le chemin de la télémétrie défini dans `otel-values.yaml` :

```mermaid
flowchart LR
  subgraph k8s["Cluster Kubernetes, chart opentelemetry-demo"]
    FP["frontend-proxy<br/>HTTPRoute boutique, :8080"]
    SVCS["Services de la demo<br/>frontend, cart, checkout, catalog"]
    COLL["opentelemetry-collector<br/>HTTPRoute collecteur, :4318"]
    FP -->|"requêtes HTTP"| SVCS
    SVCS -.->|"traces, métriques, logs OTLP"| COLL
    FP -.->|"traces du navigateur OTLP HTTP"| COLL
    subgraph pipe["Pipelines du collecteur"]
      REC["receivers<br/>otlp et hostmetrics"]
      PROC["processors<br/>batch 5s"]
      EXP["exporters<br/>otlphttp/grafana_cloud et debug"]
      REC --> PROC
      PROC --> EXP
    end
    COLL --> REC
  end
  subgraph cloud["Grafana Cloud"]
    GW["OTLP gateway<br/>auth basic user et token"]
    TEMPO["Tempo : traces"]
    LOKI["Loki : logs"]
    MIMIR["Prometheus : métriques"]
    GW --> TEMPO
    GW --> LOKI
    GW --> MIMIR
  end
  EXP -->|"OTLP HTTP"| GW
```

Ce schéma ne montre que le chemin de la télémétrie configuré dans `otel-values.yaml` : les trois pipelines (traces, métriques, logs) partagent le receiver `otlp`, le processor `batch` et l'exporter vers Grafana Cloud, le pipeline de métriques ajoutant le receiver `hostmetrics`. Je laisse de côté les composants désactivés dans le fichier de valeurs (`loadgenerator`, `accountingService`, `frauddetectionService`), les backends locaux mis à `enabled: false` (Jaeger, Prometheus, Grafana, OpenSearch) et les écrans du portail. Le trait plein est la requête utilisateur, les pointillés sont les signaux OTLP.

Nous avons fait le choix du backend [Grafana Cloud](https://grafana.com/), mais d'autres sont possibles tels que [Datadog](https://docs.datadoghq.com/fr/opentelemetry/guide/otel_demo_to_datadog/?tab=kubernetes) ou [Dynatrace](https://www.dynatrace.com/news/blog/opentelemetry-demo-application-with-dynatrace/) pour ne citer qu'eux...

En supposant que nous venons de réaliser le [Lab Logs](/Lab_Logs.md), repartons à vide (**sur le serveur**) : le cluster `logs` a normalement été supprimé par le cleanup de ce lab. Par sécurité, on relance sa suppression (sans effet si le cluster n'existe plus), puis on crée un cluster dédié à ce lab : un control-plane et deux workers, sur la VM `srv` elle-même, via `kind` :

```bash
kind delete cluster --name logs
```

Créons le cluster. Le port 30080 du control-plane est publié sur le port 8080 de la VM : c'est par là qu'entrera le trafic du navigateur, le port 80 et le 443 de la VM étant déjà occupés par Caddy (le terminal web). Le 30080 sera le NodePort du Gateway installé juste après : un NodePort répond sur tous les nœuds du cluster, il n'y a donc rien à épingler sur le control-plane :

```bash
cat <<EOF > /root/kind-demo.yaml
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
name: demo
nodes:
  - role: control-plane
    extraPortMappings:
      - containerPort: 30080
        hostPort: 8080
        protocol: TCP
  - role: worker
  - role: worker
EOF

kind create cluster --name demo --config /root/kind-demo.yaml --wait 3m
kubectl wait --for=condition=Ready nodes --all --timeout=120s
```

Le trafic entrant passe par la [Gateway API](https://gateway-api.sigs.k8s.io/), qui succède à l'API Ingress (le projet `ingress-nginx` est archivé depuis mars 2026). Il faut deux briques : les CRD de la Gateway API, puis une implémentation. Nous prenons [NGINX Gateway Fabric](https://docs.nginx.com/nginx-gateway-fabric/), en version 2.9.1, qui attend les CRD en v1.7.0 :

```bash
kubectl apply --server-side -f https://github.com/kubernetes-sigs/gateway-api/releases/download/v1.7.0/standard-install.yaml

helm install ngf oci://ghcr.io/nginx/charts/nginx-gateway-fabric --version 2.9.1 \
  --create-namespace -n nginx-gateway \
  --set nginx.service.type=NodePort \
  --set 'nginx.service.nodePorts[0].port=30080' \
  --set 'nginx.service.nodePorts[0].listenerPort=80' \
  --set nginx.service.externalTrafficPolicy=Cluster

kubectl -n nginx-gateway wait --for=condition=Available deploy --all --timeout=180s
```

Les options `nodePorts` attachent le listener HTTP (port 80) du futur Gateway au NodePort 30080, celui que kind publie sur le 8080 de la VM.

> [!IMPORTANT]
> `externalTrafficPolicy=Cluster` est indispensable ici. Avec la valeur par défaut du chart (`Local`), le NodePort ne répond que sur le nœud qui héberge le pod NGINX, en général un worker : le trafic publié par kind sur le control-plane resterait sans réponse.

Vérifions que la GatewayClass est bien acceptée :

```bash
kubectl get gatewayclass
```
On obtient :
```
NAME    CONTROLLER                                   ACCEPTED   AGE
nginx   gateway.nginx.org/nginx-gateway-controller   True       11s
```

Le FQDN du lab a été créé par Terraform au provisionnement de la VM : deux CNAME par groupe, qui pointent tous deux vers `srv-N.<domain_name>` (l'IP publique de la VM, sur laquelle kind publie le 8080). L'animateur vous indique simplement votre numéro N ; avec les variables de la VM :

- `otel-demo-<N>.<domain_name>` : la boutique ;
- `otel-demo-collector-<N>.<domain_name>` : le récepteur OTLP, séparé de la boutique pour éviter le conflit de chemin `/` sur un même host. Le navigateur enverra ses traces du navigateur vers ce FQDN, sur le même port 8080.

Dans l'interface Grafana Cloud, créer un nouveau connecteur (on peut laisser le Service Namespace et le Service Instance ID vide)

![loki](/img/loki0.png)

![loki](/img/loki1.png)

On crée un répertoire dédié et les variables qui seront injectées dans notre fichier de valeur Helm :
```
mkdir -p /home/otel-demo
cd /home/otel-demo
FQDN="otel-demo-${LAB_ID}.${LAB_DOMAIN}" ;           # <= CNAME Terraform : la boutique
FQDN_COLL="otel-demo-collector-${LAB_ID}.${LAB_DOMAIN}" ; # <= CNAME Terraform : le recepteur OTLP
GRAF_USER="100..." ; # <= cette valeur est lue dans le wizzard GarafanLabs
GRAF_TOKEN="glc_ey...." ; # <= cette valeur est lue dans le wizzard GarafanLabs
```

En se basant sur sur la [documentation](https://github.com/open-telemetry/opentelemetry-helm-charts/tree/main/charts/opentelemetry-demo) et le [chart Helm](https://github.com/open-telemetry/opentelemetry-helm-charts/blob/main/charts/opentelemetry-demo/values.yaml) et ce qui est fourni par la procédure  initiée dans Grafana_Cloud, créer un fichier ```otel-values.yaml``` qui contiendra notamment la configuration du collecteur `opentelemetry` embarqué dans l'application de demo.

Cela pourrait ressembler à cela :

```
cat << EOF > otel-values.yaml
components:

  frontendProxy:
    enabled: true

  frontend:
    enabled: true
    envOverrides:
      - name: PUBLIC_OTEL_EXPORTER_OTLP_TRACES_ENDPOINT
        ## a personnaliser suivant le wizzard Grafana Labs
        value: http://$FQDN_COLL:8080/v1/traces

  loadgenerator:
  ## si true, quota exhaustion chez grafana_cloud
    enabled: false

  accountingService:
    enabled: false

  frauddetectionService:
    enabled: false

  #imageprovider:
  #  enabled: true

  kafka:
    ## besoin poour checkout
    enabled: true

  flagd:
    enabled: true
    #        - path: /flagservice

opensearch:
  enabled: false
grafana:
  enabled: false
prometheus:
  enabled: false
jaeger:
  enabled: false

opentelemetry-collector:
  config:

    extensions:
      basicauth/grafana_cloud:
        client_auth:
        ## !!! a personnaliser, token à copier depuis GrafanaLabs
          username: $GRAF_USER
          password: $GRAF_TOKEN

    receivers:
      otlp:
        protocols:
          #grpc:
          http:
            #endpoint: 0.0.0.0:4318
            cors:
              allowed_origins:
                - "http://*"
                - "https://*"
      hostmetrics:
        scrapers:
          load:
          memory:

    exporters:
      otlphttp/grafana_cloud:
        ## a personnaliser eventuellement....
        endpoint: "https://otlp-gateway-prod-eu-west-2.grafana.net/otlp"
        auth:
          authenticator: basicauth/grafana_cloud

    processors:
      batch:
        timeout: 5s

    service:
      extensions: [basicauth/grafana_cloud, health_check]
      pipelines:
        traces:
          receivers: [otlp]
          processors: [batch]
          exporters: [otlphttp/grafana_cloud, debug]
        metrics:
          receivers: [otlp, hostmetrics]
          processors: [batch]
          exporters: [otlphttp/grafana_cloud, debug]
        logs:
          receivers: [otlp]
          processors: [batch]
          exporters: [otlphttp/grafana_cloud, debug]
EOF
```

Puis
```
helm repo add open-telemetry https://open-telemetry.github.io/opentelemetry-helm-charts
```

et enfin :
```
helm install my-otel-demo open-telemetry/opentelemetry-demo --values otel-values.yaml --version 0.31.0
```

On obtient ceci :

```
NAME: my-otel-demo
LAST DEPLOYED: Tue Aug 13 19:59:36 2024
NAMESPACE: default
STATUS: deployed
REVISION: 1
NOTES:

=======================================================================================

  
  

██████╗ ████████╗███████╗██╗ ██████╗ ███████╗███╗ ███╗ ██████╗
██╔═══██╗╚══██╔══╝██╔════╝██║ ██╔══██╗██╔════╝████╗ ████║██╔═══██╗
██║ ██║ ██║ █████╗ ██║ ██║ ██║█████╗ ██╔████╔██║██║ ██║
██║ ██║ ██║ ██╔══╝ ██║ ██║ ██║██╔══╝ ██║╚██╔╝██║██║ ██║
╚██████╔╝ ██║ ███████╗███████╗ ██████╔╝███████╗██║ ╚═╝ ██║╚██████╔╝
╚═════╝ ╚═╝ ╚══════╝╚══════╝ ╚═════╝ ╚══════╝╚═╝ ╚═╝ ╚═════╝



- All services are available via the Frontend proxy: http://localhost:8080

by running these commands:

kubectl --namespace default port-forward svc/my-otel-demo-frontendproxy 8080:8080  

The following services are available at these paths once the proxy is exposed:

Webstore http://localhost:8080/
Grafana http://localhost:8080/grafana/
Load Generator UI http://localhost:8080/loadgen/
Jaeger UI http://localhost:8080/jaeger/ui/
```
Pas besoin de port-forward : nous allons publier la boutique et le collecteur via la Gateway API. Le chart ne sait pas générer de routes Gateway API pour ces deux services : on les écrit nous-mêmes. Un `Gateway` déclare le point d'entrée (listener HTTP sur le port 80, relié au NodePort 30080), et deux `HTTPRoute` aiguillent le trafic selon le header `Host` :

```bash
cat << EOF > gateway.yaml
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata:
  name: otel-demo
spec:
  gatewayClassName: nginx
  listeners:
    - name: http
      protocol: HTTP
      port: 80
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: boutique
spec:
  parentRefs:
    - name: otel-demo
  hostnames:
    - $FQDN
  rules:
    - backendRefs:
        - name: my-otel-demo-frontendproxy
          port: 8080
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: collecteur
spec:
  parentRefs:
    - name: otel-demo
  hostnames:
    - $FQDN_COLL
  rules:
    - backendRefs:
        - name: my-otel-demo-otelcol
          port: 4318
EOF
```

Appliquons le fichier et attendons que le Gateway et les deux routes soient prêts :

```bash
kubectl apply -f gateway.yaml
kubectl wait --for=condition=Programmed gateway/otel-demo --timeout=120s
for c in Accepted ResolvedRefs; do
  kubectl wait --for=jsonpath="{.status.parents[0].conditions[?(@.type==\"$c\")].status}"=True httproute/boutique httproute/collecteur --timeout=60s
done
```

La boucle porte sur les routes : leur état est publié pour chaque Gateway parent (`status.parents`), d'où la forme `jsonpath`, `--for=condition=` ne les verrait pas. `Accepted` indique que le Gateway a pris la route, `ResolvedRefs` que ses services ont été trouvés : les deux sont nécessaires.

La boutique est alors servie à l'adresse `http://$FQDN:8080/`. Les chemins `/grafana/`, `/loadgen/` et `/jaeger/ui/` cités par le chart répondent `503` ici : ces composants sont désactivés dans `otel-values.yaml`, la télémétrie étant consultée dans Grafana Cloud.

La première ouverture peut prendre une à deux minutes le temps que les images des services soient tirées sur les deux workers.

Visiter la boutique (`http://$FQDN:8080/`) pour générer de l'activité :

![otl-demo](/img/otel-demo.png)

Vérifions le déploiement : les pods de la démo se répartissent sur les deux workers (la répartition exacte varie d'une installation à l'autre), et le Gateway expose les deux routes (boutique et collecteur) :

```bash
kubectl get pods -o wide --no-headers | awk '{print $7}' | sort | uniq -c
kubectl get gateway,httproute
```

```
      7 demo-worker
     11 demo-worker2
NAME                                          CLASS   ADDRESS         PROGRAMMED   AGE
gateway.gateway.networking.k8s.io/otel-demo   nginx   10.96.255.163   True         2m

NAME                                             HOSTNAMES                              AGE
httproute.gateway.networking.k8s.io/boutique     ["otel-demo-0.monlab.top"]             2m
httproute.gateway.networking.k8s.io/collecteur   ["otel-demo-collector-0.monlab.top"]   2m
```

Le compte inclut le pod NGINX créé par NGINX Gateway Fabric pour le Gateway `otel-demo`, dans le namespace `default`.

> [!NOTE]
> L'adresse du Gateway est une IP interne au cluster : le FQDN pointe vers l'IP de la VM `srv`, où `kind` publie le NodePort 30080 du control-plane sur le port 8080. C'est aussi pourquoi la route boutique (`otel-demo-N`) et la route collecteur (`otel-demo-collector-N`) doivent être deux FQDN distincts : ils partagent le même port hôte, et c'est le header `Host` qui les différencie.

## Analyse des traces

Si vous inspectez coté navigateur les requetes,vous verrez même les traces générées par le JS coté navigateur :

![browser](/img/browser-traces.png)

Dans le portail Grafana, renseigner le champ `service_name` et `service_namespace` (que vous pouvez retrouver dans la documentation du Helm Chart), ou comme sur une des images précédentes.

Normalement le test devrait être OK dans le portail Grafana :

![loki](/img/loki2.png)

Dans le portail Grafana, on retrouve les logs : 

![loki](/img/loki5.png)

Identifier un `trace_id`

![loki](/img/loki6.png)

Cherchez ce `trace_id` chercher dans tempo :

![loki](/img/loki4.png)

Il est alors possible d'avoir cote à coté **corrélés** logs et traces

![loki](/img/loki3.png)

Le lien entre logs et traces, réutilisé dans l'extra Feature Flag :

```mermaid
flowchart LR
  FF["flagd : productCatalogFailure = on"] -.->|"déclenche l'erreur"| APP["Service ProductCatalog<br/>span en erreur, code 500"]
  APP -->|"log avec trace_id"| LOKI["Loki : logs"]
  APP -->|"span OTLP"| TEMPO["Tempo : traces"]
  LOKI -.->|"je copie le trace_id"| TEMPO
  TEMPO -->|"Status Message : FeatureFlag enabled"| DIAG["Cause identifiée"]
```

Ce schéma ne montre que la corrélation logs/traces et le déclenchement de la panne par le Feature Flag. Je laisse de côté les écrans Grafana, la requête TraceQL `{.http.status_code = 500 }` et les autres services de la demo. Le `trace_id` est le seul lien entre les deux sources : c'est lui que je copie depuis un log Loki pour retrouver la trace dans Tempo, puis le `Status Message` du span pour lire la cause.

## Extra : Feature Flag

Il est possible de provoquer des pannes, via un FeatureFlag.

Vérifions son état :
```
curl -s -X POST "http://$FQDN:8080/flagservice/flagd.evaluation.v1.Service/ResolveBoolean" -d '{"flagKey":"productCatalogFailure","context":{}}' -H "Content-Type: application/json" | jq .
```

On obtient :
```
{
  "value": false,
  "reason": "STATIC",
  "variant": "off",
  "metadata": {}
}
```   

 Editons le configmap en ```vi``` pour activer les erreurs sur le service ```ProductCatalog``` (d'autres sont possibles) :
```
 kubectl edit cm/my-otel-demo-flagd-config 
```

La ligne à modifier est celle qui va contenir ``` "defaultVariant": "on" ``` :
```
[..]
      "flags": {
        "productCatalogFailure": {
          "description": "Fail product catalog service on a specific product",
          "state": "ENABLED",
          "variants": {
            "on": true,
            "off": false
          },
          "defaultVariant": "on"
        },
[..]
```

> [!IMPORTANT]
> Le kubelet synchronise les volumes ConfigMap une fois par minute environ (`syncFrequency`). Attendez une soixantaine de secondes pour que le fichier monté dans le pod `flagd` soit mis à jour : `flagd` détecte alors le changement et notifie `ProductCatalog` via son flux gRPC. Ne redémarrez **pas** le pod `flagd`, car cela couperait le flux gRPC ouvert par `ProductCatalog` au démarrage.

```bash
sleep 60
```

L'application est alors effective :
```
curl -s -X POST "http://$FQDN:8080/flagservice/flagd.evaluation.v1.Service/ResolveBoolean" -d '{"flagKey":"productCatalogFailure","context":{}}' -H "Content-Type: application/json" | jq .
```
qui donne :
```
{
  "value": true,
  "reason": "STATIC",
  "variant": "on",
  "metadata": {}
}
```

On constate alors que l'API produit répond en erreur, et que la page affiche le composant d'erreur :

```bash
curl -s -o /dev/null -w "%{http_code}\n" "http://$FQDN:8080/api/products/OLJCESPC7Z"
```

```
500
```

La page HTML ```/product/OLJCESPC7Z``` reste, elle, en 200 : c'est l'appel API fait par le frontend qui échoue, pas le rendu de la page.
![ko](/img/otel-ko.png)

Dans le navigateur on voit la trace détaillée :
![trace](/img/trace1.png)

Qu'on peut retrouver dans Grafana :
![trace](/img/trace2.png)

Notez en bas à droite le `Status Message` qui donne la cause de l'erreur (i.e 'FeatureFlag enabled')

On peut également faire le chemin inverse, c-a-d chercher les spans d'erreur puis les investiguer :
![trace](/img/trace3.png)

**NB** : pour chercher des spans en erreurs, utilisez par ex la requete TraceQL suivante :
```
{.http.status_code = 500 }
```

## Cleanup

```bash
helm uninstall my-otel-demo
kind delete cluster --name demo
```

> [!NOTE]
> `kind delete cluster --name demo` supprime uniquement le cluster de ce lab. Il retire aussi son contexte `kind-demo` du kubeconfig. Les CNAME `otel-demo-N` et `otel-demo-collector-N` restent dans la zone DNS : ils pointent vers `srv-N`, qui existe tant que le run Terraform n'est pas détruit.

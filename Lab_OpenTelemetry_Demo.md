# Objectif

C'est un lab très complet qui permet de voir l'ensemble de la stack d'observabilité sur une application moderne complexe avec de l'instrumentation au niveau de plusieurs composants codés dans des langages différents.


## Deploiement de l'apli demo-otel

Notre objectif est de publier l'applications suivante, de l'instrumenter et de la debugger :
![darchi](/img/demo-archi.png)

Voici le chemin de la télémétrie défini dans `otel-values.yaml` :

```mermaid
flowchart LR
  subgraph k8s["Cluster Kubernetes, chart opentelemetry-demo"]
    FP["frontend-proxy et ingress nginx<br/>chemin /"]
    SVCS["Services de la demo<br/>frontend, cart, checkout, catalog"]
    COLL["opentelemetry-collector<br/>ingress /, :4318 (host collecteur)"]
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

En supposant que nous venons de réaliser le [Lab Logs](/Lab_Logs.md), repartons à vide (**sur le serveur**). Si le cluster kind du lab Logs tourne encore, on le supprime avec sa release de monitoring, puis on recrée un cluster dédié à ce lab : un control-plane et deux workers, sur la VM `srv` elle-même, via `kind` :

```bash
helm delete grafana-k8s-monitoring
kind delete clusters
```

> [!NOTE]
> Si le cluster du lab Logs a déjà été supprimé, `helm delete` échoue avec `release not found` : c'est sans conséquence. Dans tous les cas, `kind delete clusters` laisse la VM à vide.

Créons le cluster. Le port 80 du control-plane est publié sur le port 8080 de la VM : c'est par là qu'entrera le trafic du navigateur, le port 80 et le 443 de la VM étant déjà occupés par Caddy (le terminal web). Le patch `taints: []` retire le taint du control-plane pour que les pods se répartissent sur les trois nœuds :

```bash
cat <<EOF > /root/kind-demo.yaml
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
name: demo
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
  - role: worker
EOF

kind create cluster --name demo --config /root/kind-demo.yaml --wait 3m
kubectl wait --for=condition=Ready nodes --all --timeout=120s
```

Installons l'ingress `nginx`, et épinglons son controller sur le control-plane : c'est le nœud sur lequel `kind` publie le port 8080. Sans ce label, le controller peut se placer sur un worker, où personne n'écoute sur le port mappé :

```bash
kubectl label node demo-control-plane ingress-ready=true
kubectl apply -f https://raw.githubusercontent.com/kubernetes/ingress-nginx/main/deploy/static/provider/kind/deploy.yaml
kubectl -n ingress-nginx patch deploy ingress-nginx-controller -p '{"spec":{"template":{"spec":{"nodeSelector":{"kubernetes.io/os":"linux","ingress-ready":"true"}}}}}'
kubectl -n ingress-nginx wait --for=condition=Ready pod -l app.kubernetes.io/component=controller --timeout=180s
```

Vérifions que l'ingressClass est bien installée :

```bash
kubectl get ingressclass
```
On obtient :
```
NAME    CONTROLLER             PARAMETERS   AGE
nginx   k8s.io/ingress-nginx   <none>       1m
```

Le FQDN du lab a été créé par Terraform au provisionnement de la VM : deux CNAME par groupe, qui pointent tous deux vers `srv-N.<domain_name>` (l'IP publique de la VM, sur laquelle kind publie le 8080). L'animateur vous indique simplement votre numéro N ; avec les variables de la VM :

- `otel-demo-<N>.<domain_name>` : la boutique ;
- `otel-demo-collector-<N>.<domain_name>` : le récepteur OTLP, séparé de la boutique pour éviter le conflit de chemin `/` sur un même host. Le navigateur enverra ses traces du navigateur vers ce FQDN, sur le même port 8080.

Dans l'interface Grafana Cloud, créer un nouveau connecteur (on peut laisser le Service Namespace et le Service Instance ID vide)

![loki](/img/loki0.png)

![loki](/img/loki1.png)

On crée un répertoire dédié et les variables qui seront injectées dans notre fichier de valeur Helm :
```
mkdir /home/otel-demo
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
    ingress:
      enabled: true
      ingressClassName: nginx
      annotations: {}
      hosts:
      ## a personnaliser
        - host: $FQDN
          paths:
            - path: /
              pathType: Prefix
              port: 8080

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
  ingress:
      enabled: true
      ingressClassName: nginx
      annotations: {}
      hosts:
      ## a personnaliser
        - host: $FQDN_COLL
          paths:
            - path: /
              pathType: Prefix
              port: 4318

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
Pas besoin de port-forward : l'ingress publie la boutique sur le FQDN du lab, via le port 8080 publié par kind sur la VM. Les URL deviennent :

```
Webstore    http://$FQDN:8080/
Grafana     http://$FQDN:8080/grafana/
Loadgen UI  http://$FQDN:8080/loadgen/
Jaeger UI   http://$FQDN:8080/jaeger/ui/
```

La première ouverture peut prendre une à deux minutes le temps que les images des services soient tirées sur les deux workers.

Visiter la boutique (`http://$FQDN:8080/`) pour générer de l'activité :

![otl-demo](/img/otel-demo.png)

Vérifions le déploiement : les pods se répartissent sur les deux workers, et l'ingress expose les deux routes (boutique et collecteur) :

```bash
kubectl get pods -o wide | grep -oE "demo-worker2?" | sort | uniq -c
kubectl get ingress
```

```
      7 demo-worker
     10 demo-worker2
NAME                         CLASS   HOSTS                              ADDRESS   PORTS   AGE
my-otel-demo-frontendproxy   nginx   otel-demo-0.monlab.top             localhost 80
my-otel-demo-otelcol         nginx   otel-demo-collector-0.monlab.top   localhost 80
```

> [!NOTE]
> `ADDRESS: localhost` est normal sur kind : le FQDN pointe vers l'IP de la VM `srv`, et c'est `kind` qui publie le port 8080 du control-plane, sur lequel le controller ingress est épinglé. C'est aussi pourquoi la route boutique (`otel-demo-N`) et la route collecteur (`otel-demo-collector-N`) doivent être deux FQDN distincts : ils partagent le même port hôte, et c'est le header `Host` qui les différencie.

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

L'application est immédiate :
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

On constate alors que la route ```/product/OLJCESPC7Z``` est KO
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
> `kind delete cluster --name demo` supprime uniquement le cluster de ce lab. Le nettoyage du contexte kubeconfig résiduel est optionnel : `kubectl config delete-context kind-demo` si besoin. Le CNAME `otel-demo-N` reste dans la zone DNS : il pointe vers `srv-N`, qui existe tant que le run Terraform n'est pas détruit.

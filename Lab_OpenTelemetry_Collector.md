# Lab : OpenTelemetry Collector

# Objectifs

À la fin du lab, vous saurez :

- décrire le rôle d'un **collector** et les quatre sections de sa configuration ;
- déployer un **collector** sur `clt-N` et un backend Jaeger sur `srv-N` avec Docker ;
- suivre une trace depuis un générateur jusqu'à Jaeger, dans les logs du **collector** puis dans l'interface web ;
- modifier un pipeline pour enrichir les spans, sans toucher à l'application qui les produit.

# Contenu

- [Environnement](#environnement)
- [1. Mise en place](#1-mise-en-place)
- [2. Lire le pipeline](#2-lire-le-pipeline)
- [3. Modifier le pipeline](#3-modifier-le-pipeline)
- [Cleanup](#cleanup)
- [Extra](#extra)

# Détail

## Environnement

Ce lab se déroule sur les deux machines du groupe, `clt-N` et `srv-N`, où N est votre numéro de groupe. Vous travaillez depuis le terminal web de `clt-N`, dans `/root`. Les commandes destinées à `srv-N` passent par SSH depuis `clt-N` : la clé de `root` y donne accès sans mot de passe.

Aucun prérequis : le cloud-init qui a préparé les machines a déjà installé Docker, `jq`, la clé SSH et les variables d'environnement. `jq` sert plus bas à lire les réponses JSON de Jaeger ; sa présence est garantie par le provisioning, décrit dans `tf/README.md`. Le dépôt n'est pas cloné sur les VM, tout ce que le lab utilise est écrit par les commandes ci-dessous.

```bash
echo $LAB_ID $LAB_DOMAIN $CLT_HOST $SRV_HOST
```

```text
0 monlab.top clt-0.monlab.top srv-0.monlab.top
```

`clt-N` porte le générateur de traces et le **collector** ; `srv-N` porte Jaeger, le backend où l'on consulte les traces. Le schéma suivant montre le chemin d'une trace, de `telemetrygen` jusqu'au navigateur.

```mermaid
---
title: Une trace, deux machines
---
flowchart LR
  subgraph CLT["clt-N, machine cliente"]
    TG["telemetrygen"] -->|"OTLP/HTTP<br/>4318"| OC[["collector"]]
  end
  subgraph SRV["srv-N, machine d'observabilité"]
    J[("Jaeger<br/>16686 et 4318")]
  end
  OC -->|"OTLP/HTTP<br/>4318"| J
  NAV(["Navigateur"]) -->|"HTTP 16686"| J

  classDef app fill:#dbeafe,stroke:#1d4ed8,color:#1e3a8a
  classDef collector fill:#fef3c7,stroke:#b45309,color:#78350f
  classDef backend fill:#ede9fe,stroke:#6d28d9,color:#4c1d95

  class TG app
  class OC collector
  class J backend
```

Ce schéma ne montre que le chemin d'une trace. Je laisse de côté les métriques et les logs, qui utilisent d'autres pipelines, et les ports du terminal web de la VM.

![Carte du pipeline de traces](/img/tp-collector-pipeline.png)

Cette carte reprend les trois familles de composants que vous allez configurer : un receiver qui reçoit, des processors qui transforment, et deux exporters qui reçoivent chacun une copie du span. Un composant déclaré mais absent de `service.pipelines` n'est pas utilisé.

### Versions utilisées

| Composant | Version |
|---|---|
| Image du **collector** (distribution `otelcol-contrib`) | 0.165.0 |
| `telemetrygen` | v0.165.0 |
| Jaeger | 2.23.0 |

> [!NOTE]
>
> Le tag de l'image du **collector** est `0.165.0`, celui de `telemetrygen` est `v0.165.0` avec un `v`. Les deux proviennent du même projet mais leurs tags ne sont pas identiques.

## 1. Mise en place

Récupérez les trois images sur les machines qui les utiliseront, puis créez le dossier de travail sur `clt-N` :

```bash
docker pull ghcr.io/open-telemetry/opentelemetry-collector-releases/opentelemetry-collector-contrib:0.165.0
docker pull ghcr.io/open-telemetry/opentelemetry-collector-contrib/telemetrygen:v0.165.0
ssh root@$SRV_HOST 'docker pull jaegertracing/jaeger:2.23.0'
mkdir -p ~/tp-collector
cd ~/tp-collector
```

Créez la configuration du **collector**. Le délimiteur `EOF` n'est pas entre guillemets : le shell remplace `$SRV_HOST` par le nom de votre machine d'observabilité pendant la création du fichier, et le **collector** reçoit l'adresse écrite en clair.

```bash
cat > config.yaml <<EOF
receivers:
  otlp:
    protocols:
      http:
        endpoint: 0.0.0.0:4318
processors:
  batch: {}
exporters:
  debug:
    verbosity: detailed
  otlp_http/jaeger:
    endpoint: http://$SRV_HOST:4318
service:
  pipelines:
    traces:
      receivers: [otlp]
      processors: [batch]
      exporters: [debug, otlp_http/jaeger]
EOF
```

Validez la configuration avant de démarrer :

```bash
docker run --rm -v ~/tp-collector/config.yaml:/etc/otelcol/config.yaml:ro \
  ghcr.io/open-telemetry/opentelemetry-collector-releases/opentelemetry-collector-contrib:0.165.0 \
  validate --config=/etc/otelcol/config.yaml
echo "code retour : $?"
```

```text
code retour : 0
```

La commande `validate` n'affiche rien si la configuration est correcte ; en cas d'erreur, le message cite la clé en cause.

Démarrez Jaeger sur `srv-N` :

```bash
ssh root@$SRV_HOST 'docker rm -f jaeger 2>/dev/null || true; docker run -d --name jaeger -p 16686:16686 -p 4318:4318 jaegertracing/jaeger:2.23.0'
```

Démarrez le **collector** sur `clt-N` :

```bash
docker rm -f otelcol 2>/dev/null || true
docker run -d --name otelcol -p 4318:4318 \
  -v ~/tp-collector/config.yaml:/etc/otelcol/config.yaml:ro \
  ghcr.io/open-telemetry/opentelemetry-collector-releases/opentelemetry-collector-contrib:0.165.0 \
  --config=/etc/otelcol/config.yaml
```

Le receiver met quelques secondes à écouter. Attendez, puis vérifiez que Jaeger répond et que les deux conteneurs tournent :

```bash
sleep 8
curl -s -o /dev/null -w "Jaeger : %{http_code}\n" "http://$SRV_HOST:16686/"
docker ps --format "{{.Names}} {{.Status}}"
```

```text
Jaeger : 200
otelcol Up 6 seconds
```

```bash
ssh root@$SRV_HOST 'docker ps --format "{{.Names}} {{.Status}}"'
```

```text
jaeger Up 12 seconds
```

## 2. Lire le pipeline

Le fichier `config.yaml` tient en quatre sections : `receivers`, `processors`, `exporters` et `service`. `service.pipelines.traces` relie les trois premières : les spans entrent par `otlp`, passent par `batch`, puis sont envoyés à `debug` et à `otlp_http/jaeger`. L'exporter `debug` écrit dans les logs du **collector** ; l'exporter `otlp_http/jaeger` envoie la même donnée vers `srv-N`.

Envoyez trois traces avec `telemetrygen`, un générateur qui produit des spans sans application :

```bash
docker run --rm --network host \
  ghcr.io/open-telemetry/opentelemetry-collector-contrib/telemetrygen:v0.165.0 \
  traces --otlp-endpoint localhost:4318 --otlp-http --otlp-insecure --rate 1 --traces 3 --service boutique
```

```text
2026-12-04T07:30:03.841Z	INFO	traces/worker.go:180	traces generated	{"worker": 0, "traces": 3}
```

Chaque trace contient deux spans, un parent `lets-go` et un enfant `okey-dokey-0`. L'exporter `debug` en a donc affiché six dans les logs du **collector** :

```bash
docker logs otelcol 2>&1 | grep -c 'Span #'
```

```text
6
```

Le détail d'un span se lit dans ces mêmes logs : son `Trace ID`, son nom et son identifiant de parent.

```bash
docker logs otelcol 2>&1 | grep -A7 'Span #0' | head -8
```

```text
Span #0
    Trace ID       : 6982114219d9346f12cf3c3500e38faa
    Parent ID      : 506ecb1712d2a044
    ID             : 523a0d4b2a1ac006
    Name           : okey-dokey-0
    Kind           : Server
```

Vérifiez enfin que le service est connu de Jaeger :

```bash
curl -s "http://$SRV_HOST:16686/api/v3/services" | jq -r '.services[]'
```

```text
jaeger
boutique
```

Ouvrez `http://$SRV_HOST:16686` dans votre navigateur, sélectionnez le service `boutique` puis cliquez sur **Find Traces**.

![Vue d'une trace dans Jaeger](/img/tp-collector-jaeger.png)

Cette capture vient du lab Traces distribuées : les noms de services y sont différents, mais la vue est la même. Une trace se lit comme une cascade de spans, avec sa durée totale en haut et le détail de chaque span quand on le sélectionne.

![Attributs d'un span dans Jaeger](/img/tp-collector-tags.png)

La ligne `Tags` du détail d'un span liste ses attributs. C'est là que l'attribut ajouté à la partie suivante apparaîtra.

## 3. Modifier le pipeline

Le **collector** sert à transformer les données sans toucher à l'application. Ajoutez un processor `attributes` qui pose `formation: observabilite` sur chaque span, et placez-le avant `batch` dans le pipeline.

```bash
cat > config.yaml <<EOF
receivers:
  otlp:
    protocols:
      http:
        endpoint: 0.0.0.0:4318
processors:
  attributes/formation:
    actions:
      - key: formation
        value: observabilite
        action: insert
  batch: {}
exporters:
  debug:
    verbosity: detailed
  otlp_http/jaeger:
    endpoint: http://$SRV_HOST:4318
service:
  pipelines:
    traces:
      receivers: [otlp]
      processors: [attributes/formation, batch]
      exporters: [debug, otlp_http/jaeger]
EOF
```

Validez, redémarrez le **collector**, puis renvoyez trois traces :

```bash
docker run --rm -v ~/tp-collector/config.yaml:/etc/otelcol/config.yaml:ro \
  ghcr.io/open-telemetry/opentelemetry-collector-releases/opentelemetry-collector-contrib:0.165.0 \
  validate --config=/etc/otelcol/config.yaml
docker restart otelcol
sleep 6
docker run --rm --network host \
  ghcr.io/open-telemetry/opentelemetry-collector-contrib/telemetrygen:v0.165.0 \
  traces --otlp-endpoint localhost:4318 --otlp-http --otlp-insecure --rate 1 --traces 3 --service boutique
```

Vérifiez que l'attribut est bien arrivé jusqu'à Jaeger. L'API v3 de Jaeger renvoie les traces au format OTLP ; on y cherche la clé `formation` :

```bash
min=$(date -u -d "-5 min" +%Y-%m-%dT%H:%M:%SZ)
max=$(date -u +%Y-%m-%dT%H:%M:%SZ)
curl -s "http://$SRV_HOST:16686/api/v3/traces?query.service_name=boutique&query.start_time_min=$min&query.start_time_max=$max&query.search_depth=100" \
  | jq -c '[.result.resourceSpans[] | .scopeSpans[] | .spans[] | .attributes[] | select(.key=="formation") | .value.stringValue] | unique'
```

```text
["observabilite"]
```

L'application et le générateur n'ont pas changé : seul le pipeline du **collector** a été modifié. C'est l'intérêt de placer un **collector** entre les applications et les backends.

## Cleanup

Supprimez les conteneurs et le dossier de travail, sur les deux machines :

```bash
docker rm -f otelcol
ssh root@$SRV_HOST 'docker rm -f jaeger'
rm -rf ~/tp-collector
```

Les images Docker restent en cache, ce qui accélère une prochaine séance. Si vous voulez repartir de zéro, relancez la [mise en place](#1-mise-en-place) : les fichiers sont recréés par les commandes du lab.

## Extra

À vous de jouer : ajoutez un processor `filter` qui écarte les spans nommés `okey-dokey-0`, puis vérifiez que le nombre de spans envoyés à Jaeger a baissé. Le principe est le même que pour `attributes` : on change le pipeline, pas le générateur.

`docker logs` relit tous les messages conservés par le conteneur, y compris ceux des parties précédentes. Prenez un horodatage juste avant d'envoyer les traces, puis ne comptez que les logs postérieurs :

```bash
depuis=$(date -u +%Y-%m-%dT%H:%M:%SZ)
docker run --rm --network host \
  ghcr.io/open-telemetry/opentelemetry-collector-contrib/telemetrygen:v0.165.0 \
  traces --otlp-endpoint localhost:4318 --otlp-http --otlp-insecure --rate 1 --traces 3 --service boutique
sleep 4
docker logs --since "$depuis" otelcol 2>&1 | grep -c 'Span #'
```

```text
3
```

Trois traces produisent normalement six spans ; avec le filtre, il n'en reste que trois. Sans l'horodatage, `docker logs` aurait compté aussi les spans des essais précédents.

# Objectif

Mettre en place un load-balancer (`HAProxy`) dont les serveurs backend sont définis dynamiquement par Service Discovery (`Hashicorp Consul`) :

![haproxy-consul](/img/haproxy-consul.png)

Voici les composants en place une fois Consul et HAProxy installés :

```mermaid
flowchart LR
  subgraph srv["VM srv"]
    CONS["Consul server<br/>:8500, UI et API"]
    DP["Dataplane API<br/>:5555"]
    HAP["HAProxy<br/>:80 frontend, :8404 stats"]
    DP -.->|"interroge l'API Consul"| CONS
    DP -.->|"écrit les lignes server du backend"| HAP
  end
  subgraph clt["VM clt"]
    CAG["Consul client<br/>service web déclaré"]
    WEB["podinfo<br/>:80"]
    CAG -.->|"enregistre le service web"| CONS
  end
  NAV["Navigateur"] -->|"HTTP sur :80"| HAP
  HAP -->|"répartit vers le backend actif"| WEB
```

Ce schéma ne montre que l'état initial du lab, avant la section Scaling dynamique : un seul backend `podinfo`, sur `clt`. Je laisse de côté l'installation des binaires, les fichiers systemd et JSON, les règles `ufw`, l'interface web de Consul et le second `podinfo` ajouté sur `srv` en fin de lab. Les pointillés sont les échanges de service discovery ; le trait plein est le trafic HTTP vu par l'utilisateur.

## Pre-requis

Connectez-vous en SSH sur les deux machines du groupe. Les noms courts `srv-N` et `clt-N` sont résolus sur chaque VM vers les mêmes adresses que les FQDN, donc depuis `clt-N` :

```bash
ssh root@srv-N
```

Les noms complets sont `srv-N.<domain_name>` et `clt-N.<domain_name>`, où `<domain_name>` est la valeur de la variable Terraform Cloud `domain_name`. Depuis l'extérieur du groupe, utilisez les noms complets. Si une commande SSH non interactive a besoin de `CLT_HOST` ou de `SRV_HOST`, passez par `bash -lc` sur la machine distante.

Installer docker si nécesssaire :
```
apt -y  install docker.io 
```

## Installation de `consul server`

Commencons à installer le binaire du serveur Consul sur notre serveur principal (`srv`)

```
apt-get update -y
apt-get install unzip gnupg2 curl wget -y
wget https://releases.hashicorp.com/consul/1.8.4/consul_1.8.4_linux_amd64.zip
unzip consul_1.8.4_linux_amd64.zip
mv consul /usr/local/bin/
```

Vérifions :
```
consul --version
```

Continuons :

```
groupadd --system consul
useradd -s /sbin/nologin --system -g consul consul
mkdir -p /var/lib/consul
mkdir /etc/consul.d
chown -R consul:consul /var/lib/consul
chmod -R 775 /var/lib/consul
chown -R consul:consul /etc/consul.d
```

Créer le fichier `/etc/systemd/system/consul.service` :

```
[Unit]
Description=Consul Service Discovery Agent
After=network-online.target
Wants=network-online.target
[Service]
Type=simple
User=consul
Group=consul
ExecStart=/usr/local/bin/consul agent -server -ui -config-dir=/etc/consul.d
ExecReload=/bin/kill -HUP $MAINPID
KillSignal=SIGINT
TimeoutStopSec=5
Restart=on-failure
SyslogIdentifier=consul
[Install]
WantedBy=multi-user.target
```

Inscrivons le service :
```
systemctl daemon-reload
```

Créeons une clé d'authentification (key_srv)
```
consul keygen
```

C'était pour l'exemple; pour simplifier on utilisera la clé plus bas.

Notez l'IP publique `IP_srv` de votre serveur :
```
ip a  show eth0
```


Puis creez le fichier `/etc/consul.d/config.json` en remplaçant `IP_srv` par sa valeur :
```
{
"bootstrap": true,
"server": true,
"log_level": "DEBUG",
"enable_syslog": true,
"datacenter": "formation",
"addresses" : {
"http": "0.0.0.0"
},
"bind_addr": "@IP_srv",
"node_name": "srv",
"data_dir": "/var/lib/consul",
"disable_keyring_file": true,
"encrypt": "tAOrr1x52gC4K1SPKixkbFk1EkbbRN1mBjSA8UJnv2g="
}
```

Lançons le service et vérifions son état ("q" pour sortir)
```
systemctl start consul
systemctl enable consul
systemctl status consul
```

Vérifions que la socket est bien ouverte :
```
ss -plunt | grep 8500
```

Vérifier si votre firewall est actif
```
ufw status
```

Si c'est le cas, n'oublions pas la [matrice de flux](https://developer.hashicorp.com/consul/docs/install/ports) :
```
ufw allow 8500/tcp
ufw allow 8300:8302
ufw allow 8600/tcp
ufw allow 8600/udp
```

Visitons http://IP_srv:8500

## Installation de `HAProxy` 

Toujours sur `srv`, installons HAProxy :

```
add-apt-repository -y ppa:vbernat/haproxy-2.4
apt update
DEBIAN_FRONTEND=noninteractive apt install -y haproxy
```

Installons le dataplane :
```
wget https://github.com/haproxytech/dataplaneapi/releases/download/v2.3.0/dataplaneapi_2.3.0_Linux_x86_64.tar.gz
tar -zxvf dataplaneapi_2.3.0_Linux_x86_64.tar.gz
cp build/dataplaneapi /usr/local/bin/
chmod +x /usr/local/bin/dataplaneapi
```

Créeons le fichier `/etc/haproxy/dataplaneapi.yaml` ** (attention à IP_srv) ** 

```
config_version: 2
name: haproxy1
dataplaneapi:
  host: <IP_srv>
  port: 5555
  user:
  - name: dataplaneapi
    password: mypassword
    insecure: true
```

Ajouter à la fin du fichier `/etc/haproxy/haproxy.cfg` ** ( attention à l'indentation/tabulation) **:
```
[..]
program api
    command /usr/local/bin/dataplaneapi -f /etc/haproxy/dataplaneapi.yaml
    no option start-on-reload
```

Relançons HAProxy :
```
ufw allow 5555/tcp
systemctl restart haproxy
```



### Installation `Consul Client`

Sur le Client `clt`, réaliser la même installation de consul 

- avec ce fichier `/etc/systemd/system/consul.service` :

```
[Unit]
Description=Consul Service Discovery Agent
After=network-online.target
Wants=network-online.target
[Service]
Type=simple
User=consul
Group=consul
ExecStart=/usr/local/bin/consul agent -config-dir=/etc/consul.d
ExecReload=/bin/kill -HUP $MAINPID
KillSignal=SIGINT
TimeoutStopSec=5
Restart=on-failure
SyslogIdentifier=consul
[Install]
WantedBy=multi-user.target
```

- avec ce fichier `/etc/consul.d/consul.json` :
```
{
  "bind_addr": "@IP_clt",
  "data_dir": "/var/lib/consul",
  "datacenter": "formation",
  "disable_update_check": true,
  "log_level": "INFO",
  "retry_join": [
    "IP_srv"
  ],
  "server": false,
  "disable_keyring_file" :false, 
  "encrypt": "tAOrr1x52gC4K1SPKixkbFk1EkbbRN1mBjSA8UJnv2g="
}
```
PS : on pourrait utiliser ` "bind_addr": "{{ GetInterfaceIP \"eth0\" }}" ` mais les adresses IP multiples ne sont pas supportées...

et le nouveau fichier `/etc/consul.d/web.json` :
```
{
  "service": {
    "name": "web",
    "port": 80
  }
}
```
Lançons le service consul 
```
systemctl reload consul.service
```

Consultez les logs (`/var/log/syslog`) et l'interface web
Si le firewall pose problème vous pouvez lancer sur le `srv` : `ufw allow from IP_clt` et vice-versa

On obtient enfin l'affichage du noeud http://@IP_srv:8500/ui/formation/

![consul1](/img/consul1.png)

et le service `web`

![consul2](/img/consul2.png)

## Activer Service Discovery dans HA Proxy

Lancer :
```
curl -u dataplaneapi:mypassword \
       -H 'Content-Type: application/json' \
       -d '{
             "address": "<IP_srv>",
             "port": 8500,
             "enabled": true,
             "retry_timeout": 10
           }' http://<IP_srv>:5555/v2/service_discovery/consul
```
Le retour ressemble à ceci :
```
{"address":"IP_srv","enabled":true,"id":"fe370187-bc17-45e0-a7e9-d66912632b40","port":8500,"retry_timeout":10,"server_slots_base":10,"server_slots_growth_increment":10,"server_slots_growth_type":"linear","service-blacklist":null,"service-whitelist":null,"service_allowlist":null,"service_denylist":null}
```

Et maintenant la fin du fichier `/etc/haproxy/haproxy.cfg` a été complétée :
```
root@soea-01:~# cat /etc/haproxy/haproxy.cfg
[..]
backend consul-backend-IP_clt-8500-web 
  server SRV_wtPx5 IP_clt:80 check weight 128
  server SRV_ImcfZ 127.0.0.1:80 disabled weight 128
  server SRV_SW9Sp 127.0.0.1:80 disabled weight 128
  server SRV_toi43 127.0.0.1:80 disabled weight 128
  server SRV_ZuhLt 127.0.0.1:80 disabled weight 128
  server SRV_qUMIc 127.0.0.1:80 disabled weight 128
  server SRV_CMiw3 127.0.0.1:80 disabled weight 128
  server SRV_hlTYs 127.0.0.1:80 disabled weight 128
  server SRV_l1MxH 127.0.0.1:80 disabled weight 128
  server SRV_QIzuA 127.0.0.1:80 disabled weight 128
  ```

Pour comprendre ce que la commande `curl` a déclenché, voici la séquence complète, depuis l'enregistrement du service jusqu'à la requête HTTP :

```mermaid
sequenceDiagram
    participant NAV as Navigateur
    participant CAG as Consul client sur clt
    participant CONS as Consul server sur srv
    participant DP as Dataplane API sur srv
    participant HAP as HAProxy sur srv
    participant WEB as podinfo sur clt

    CAG->>CONS: enregistre le service web, port 80
    Note over DP,CONS: la commande curl active la découverte Consul sur :5555
    DP->>CONS: interroge le service web sur :8500
    CONS-->>DP: renvoie adresse et port du noeud
    DP->>HAP: complète haproxy.cfg avec les lignes server
    Note over HAP,WEB: les slots non utilisés restent disabled
    NAV->>HAP: requête HTTP sur le frontend :80
    HAP->>WEB: transmet au backend actif
```

Ce schéma ne montre que le mécanisme dynamique, pas l'ordre des commandes du lab : l'enregistrement par le client Consul a eu lieu à la section précédente, la déclaration à la Dataplane API par le `curl` ci-dessus, et le lancement de `podinfo` arrive ensuite. Le même cycle est rejoué à la section Scaling dynamique : un nouvel enregistrement du service `web` suffit à faire évoluer la liste des backends, sans réécrire le frontend.

Lançons notre service web sur `clt` :
```
docker run --name podinfo -d -p 80:9898 stefanprodan/podinfo
ufw allow 80/tcp
```

Coté `srv`, finalisons la config de haproxy /etc/haproxy/haproxy.cfg en ajoutant qq chose de ce genre (attention à `IP_clt`) :
```
[..]
frontend myfrontend 
  bind :80
  default_backend consul-backend-IP_clt-8500-web
```

suivi de 
```
systemctl reload haproxy.service
ufw allow 80/tcp
```

## Scaling dynamique

En production, nous ajouterions autant de VMs que de serveurs backends, probablement via Terrform.

On peut le faire, mais par manque de temps, nous allons juste ajouter un autre container web, localisé sur le serveur `srv` :

```
docker run --name podinfo -d -p 9898:9898 stefanprodan/podinfo
```

Et on ajoute le fichier /etc/consul.d/web9898.json sur `srv` toujours :
```
{
  "service": {
    "name": "web",
    "port": 80
  }
}
```

suivi de :
```
consul services register /etc/consul.d/web9898.json
```

Vérifier que le site web est bien load-balancé (en le visitant...)

## Extra HA Proxy Stats

Ajouter ceci au `/etc/haproxy/haproxy.cfg` :

```
frontend stats
    mode http
    bind *:8404
    stats enable
    stats uri /stats
    stats refresh 10s
    stats admin if LOCALHOST
```

suivi de
```
systemctl reload haproxy.service
ufw allow 8404/tcp
```

Visiter http://IP_srv:8404/stats

![stats](/img/stats.png)


## Cleanup

Sur `srv` arrêtons HAProxy : 
```
systemctl stop haproxy.service
```

Puis stoppons les containers podinfo sur `clt` et `srv` :

```
docker stop podinfo
```

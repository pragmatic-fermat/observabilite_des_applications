#!/usr/bin/env python3
"""Genere le nginx.conf d'une VM a partir de tf/reverse-proxy-apps.json.

Usage :
    render.py tf/reverse-proxy-apps.json clt 0 monlab.top > /etc/nginx/nginx.conf
    render.py tf/reverse-proxy-apps.json srv 0 monlab.top > /etc/nginx/nginx.conf

La liste des applications est partagee avec tf/main.tf : un FQDN ajoute au
JSON recoit son CNAME et son bloc server sans autre modification.
"""

import json
import pathlib
import sys

MODELE_SERVEUR = """
  # __LAB__
  server {
    listen 80;
    server_name __FQDN__;
    location / {
      proxy_pass http://127.0.0.1:__PORT__;
      proxy_set_header Host $host;
      proxy_set_header X-Real-IP $remote_addr;
      proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
      proxy_set_header X-Forwarded-Proto $scheme;
      proxy_http_version 1.1;
      proxy_set_header Upgrade $http_upgrade;
      proxy_set_header Connection $connection_upgrade;
    }
  }
"""

MODELE_TERMINAL = """
  # Terminal web : renvoi vers Caddy, qui garde le 443 et son certificat.
  server {
    listen 80;
    server_name __FQDN__;
    location / {
      proxy_pass https://127.0.0.1:443;
      proxy_ssl_server_name on;
      proxy_ssl_name $host;
      proxy_ssl_verify off;
      proxy_set_header Host $host;
      proxy_http_version 1.1;
      proxy_set_header Upgrade $http_upgrade;
      proxy_set_header Connection $connection_upgrade;
    }
  }
"""


def rendu(modele, fqdn, port, lab):
    return (modele
            .replace("__FQDN__", fqdn)
            .replace("__PORT__", str(port))
            .replace("__LAB__", lab))


def main():
    if len(sys.argv) != 5:
        sys.exit("Usage : render.py <apps.json> <clt|srv> <N> <domaine>")
    fichier, vm, lab_id, domaine = sys.argv[1:5]
    if vm not in ("clt", "srv"):
        sys.exit("La machine doit etre clt ou srv")
    apps = json.loads(pathlib.Path(fichier).read_text())

    blocs = rendu(MODELE_TERMINAL, f"{vm}-{lab_id}.{domaine}", 443,
                  "Terminal web ttyd via Caddy")
    for nom, app in apps.items():
        if app["vm"] != vm:
            continue
        fqdn = f"{nom}-{lab_id}.{domaine}"
        blocs += rendu(MODELE_SERVEUR, fqdn, app["port"], app["lab"])

    print("# Genere par config/reverse-proxy/render.py. Ne pas editer a la main.")
    print("worker_processes auto;")
    print("events { worker_connections 1024; }")
    print("http {")
    print("  map $http_upgrade $connection_upgrade { default upgrade; '' close; }")
    print(blocs.rstrip())
    print("}")


if __name__ == "__main__":
    main()

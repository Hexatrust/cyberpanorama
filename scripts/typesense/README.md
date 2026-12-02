# Réindexation Typesense

La recherche du site passe par Typesense (avec un repli local si le serveur est injoignable). Quand la
donnée change, GitHub Actions réindexe tout seul ; on n'a rien à lancer à la main.

## Comment ça marche

Le workflow `.github/workflows/typesense-reindex.yml` rejoint le réseau privé Tailscale, se connecte au
serveur en SSH à travers lui, copie le JSONL (`build_import.py`), le schéma et `deploy_server.sh`, puis
lance `deploy_server.sh` là-bas : il recrée la collection si besoin et réimporte les documents.

`deploy_server.sh` ne touche QUE le conteneur Typesense et sa collection : pas d'install Docker par
défaut, rien d'autre n'est modifié sur le serveur. Sur un serveur vierge, on l'appelle une fois avec
`MANAGE_CONTAINER=1 INSTALL_DOCKER=1` pour créer le conteneur ; ensuite les réindexations normales
(`MANAGE_CONTAINER=0`) ne font que mettre la donnée à jour.

## Sécurité

Le site n'embarque aucune clé : le reverse-proxy injecte une clé search-only côté serveur et n'expose que
l'endpoint de recherche. La clé admin reste un secret GitHub, utilisée seulement par le workflow.

Pour monter ce reverse-proxy (nginx : TLS sur 443, filtrage des chemins, injection de la clé), voir
[nginx.md](nginx.md) : un guide générique, indépendant d'un serveur particulier.

## Activer

Rien ne tourne tant que la variable `TYPESENSE_AUTODEPLOY` n'est pas `true`. À régler dans
Settings -> Secrets and variables -> Actions (variables) et Settings -> Environments -> github-pages
(secrets) :

- Variables : `TYPESENSE_AUTODEPLOY=true`, `TS_URL` (l'API vue depuis l'hôte SSH, souvent
  `http://localhost:40000`), optionnels `TS_SSH_PORT` et `TAILSCALE_TAGS` (défaut `tag:ci-typesense`).
- Secrets : `TAILSCALE_OAUTH_CLIENT_ID`, `TAILSCALE_OAUTH_SECRET`, `TS_SSH_HOST`, `TS_SSH_USER`,
  `TS_SSH_KEY`, `TS_ADMIN_KEY`.

Attention aux préfixes : `TS_` désigne Typesense, `TAILSCALE_` désigne Tailscale.

## Accès réseau

Le port SSH du serveur n'est pas exposé à Internet. Le runner GitHub rejoint le tailnet le temps du job
(nœud éphémère, créé avec un client OAuth Tailscale limité à un tag dédié), puis ouvre sa session SSH à
travers lui. Trois choses à préparer côté Tailscale :

1. un tag dédié à ce job (par défaut `tag:ci-typesense`), déclaré dans `tagOwners` ;
2. une règle d'accès qui n'autorise ce tag qu'à joindre le port SSH du serveur Typesense ;
3. un client OAuth (droit « Auth Keys : Write », restreint à ce tag), dont l'identifiant et le secret
   vont dans `TAILSCALE_OAUTH_CLIENT_ID` et `TAILSCALE_OAUTH_SECRET`.

`TS_SSH_HOST` contient l'adresse du serveur **dans le tailnet**. Elle ne figure nulle part dans le dépôt :
ce dépôt est public, aucune adresse ni nom de machine ne doit y être écrit.

## À la main

```bash
python3 scripts/build_app_data.py
python3 scripts/typesense/build_import.py _ts/solutions.jsonl
TS_KEY=<admin> IMPORT_FILE=.../_ts/solutions.jsonl SCHEMA_FILE=.../scripts/typesense/schema.json \
  bash scripts/typesense/deploy_server.sh
```

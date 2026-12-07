#!/usr/bin/env bash
#
# Deploiement Typesense, execute SUR le serveur (via SSH depuis GitHub Actions).
#
# SECURITE / NON-REGRESSION : ce script ne touche QUE le conteneur Typesense (${TS_CONTAINER}) et
# sa collection 'solutions'. Il ne touche PAS nginx-proxy ni les autres conteneurs, n'installe PAS
# Docker par defaut, ne fait AUCUN prune, et refuse de creer le conteneur si le port est deja pris
# par autre chose. Aucun autre site ne peut etre impacte.
#
# Variables d'environnement attendues :
#   TS_KEY        cle API admin Typesense (obligatoire)
#   IMPORT_FILE   chemin du JSONL d'import (obligatoire)
#   SCHEMA_FILE   chemin du schema JSON (obligatoire)
#   TS_PORT       port hote publie (defaut 40000)
#   TS_CONTAINER  nom du conteneur (defaut typesense)
#   TS_IMAGE      image (defaut typesense/typesense:27.1)
#   TS_VOLUME     volume de donnees (defaut typesense-data)
#   TS_URL        URL d'API (defaut http://localhost:${TS_PORT})
#   MANAGE_CONTAINER  1 = gerer le conteneur Docker (creer s'il manque) ; 0 = NE PAS toucher Docker,
#                     juste reindexer via l'API (DEFAUT 0, le plus sur : aucun risque pour les autres sites).
#                     Mettre a 1 seulement sur un hote dedie / serveur vierge.
#   INSTALL_DOCKER  mettre a 1 pour installer Docker s'il est ABSENT (off par defaut ; pour serveur vierge)
#
set -euo pipefail

TS_PORT="${TS_PORT:-40000}"
TS_CONTAINER="${TS_CONTAINER:-typesense}"
TS_IMAGE="${TS_IMAGE:-typesense/typesense:27.1}"
TS_VOLUME="${TS_VOLUME:-typesense-data}"
TS_URL="${TS_URL:-http://localhost:${TS_PORT}}"

: "${TS_KEY:?TS_KEY manquant}"
: "${IMPORT_FILE:?IMPORT_FILE manquant}"
: "${SCHEMA_FILE:?SCHEMA_FILE manquant}"

MANAGE_CONTAINER="${MANAGE_CONTAINER:-0}"

# Docker : on ne l'installe QUE si on gere le conteneur, et seulement si demande ET absent (serveur vierge).
if [ "${MANAGE_CONTAINER}" = "1" ] && ! command -v docker >/dev/null 2>&1; then
  if [ "${INSTALL_DOCKER:-0}" = "1" ]; then
    echo "Docker absent : installation (INSTALL_DOCKER=1)."
    curl -fsSL https://get.docker.com | sh
  else
    echo "ERREUR : Docker absent. Installez-le, ou relancez avec INSTALL_DOCKER=1." >&2
    exit 1
  fi
fi

ensure_container() {
  if docker ps --format '{{.Names}}' | grep -qx "${TS_CONTAINER}"; then
    echo "Conteneur ${TS_CONTAINER} deja en cours d'execution."
    return
  fi
  if docker ps -a --format '{{.Names}}' | grep -qx "${TS_CONTAINER}"; then
    echo "Conteneur ${TS_CONTAINER} present mais arrete : demarrage."
    docker start "${TS_CONTAINER}" >/dev/null
    return
  fi
  # Garde-fou : ne JAMAIS ecraser un service tiers qui utiliserait deja ce port.
  if docker ps --format '{{.Ports}}' | grep -q ":${TS_PORT}->"; then
    echo "ERREUR : le port ${TS_PORT} est deja publie par un AUTRE conteneur. Abandon (rien casse)." >&2
    exit 1
  fi
  echo "Creation du conteneur ${TS_CONTAINER} (port ${TS_PORT} -> 8108)."
  docker run -d --name "${TS_CONTAINER}" --restart unless-stopped \
    -p "${TS_PORT}:8108" \
    -v "${TS_VOLUME}:/data" \
    "${TS_IMAGE}" \
    --data-dir /data --api-key="${TS_KEY}" --enable-cors >/dev/null
}

wait_health() {
  for _ in $(seq 1 30); do
    if curl -fsS "${TS_URL}/health" >/dev/null 2>&1; then
      echo "Typesense repond (healthy)."
      return
    fi
    sleep 1
  done
  echo "ERREUR : Typesense ne repond pas sur ${TS_URL}/health" >&2
  exit 1
}

ensure_collection() {
  local code
  code=$(curl -s -o /dev/null -w '%{http_code}' "${TS_URL}/collections/solutions" \
    -H "X-TYPESENSE-API-KEY: ${TS_KEY}")
  if [ "${code}" = "200" ]; then
    echo "Collection 'solutions' deja presente (schema conserve, pas de coupure)."
  else
    echo "Creation de la collection 'solutions' depuis le schema."
    curl -fsS -X POST "${TS_URL}/collections" \
      -H "X-TYPESENSE-API-KEY: ${TS_KEY}" -H 'Content-Type: application/json' \
      --data-binary @"${SCHEMA_FILE}" >/dev/null
  fi
}

reconcile_schema() {
  # La collection existe : son schema n'a PAS ete recree. On ajoute (sans coupure, via PATCH) les
  # champs presents dans schema.json mais absents en base (ex : detailed_description). L'import qui suit
  # (upsert) remplira ensuite ces champs pour tous les documents. Deps : curl/grep/sed uniquement.
  local live want name line defs=""
  live=$(curl -fsS "${TS_URL}/collections/solutions" -H "X-TYPESENSE-API-KEY: ${TS_KEY}" | tr -d ' ')
  want=$(grep -o '"name"[[:space:]]*:[[:space:]]*"[^"]*"' "${SCHEMA_FILE}" | sed -E 's/.*"([^"]+)"$/\1/')
  while IFS= read -r name; do
    [ -z "${name}" ] && continue
    if ! printf '%s' "${live}" | grep -q "\"name\":\"${name}\""; then
      line=$(grep "\"name\"[[:space:]]*:[[:space:]]*\"${name}\"" "${SCHEMA_FILE}" | head -1 \
             | sed -E 's/^[[:space:]]*//; s/,[[:space:]]*$//')
      defs="${defs:+${defs},}${line}"
    fi
  done <<EOF
${want}
EOF
  if [ -n "${defs}" ]; then
    echo "Schema : ajout de champ(s) manquant(s) sans coupure (PATCH)."
    curl -fsS -X PATCH "${TS_URL}/collections/solutions" \
      -H "X-TYPESENSE-API-KEY: ${TS_KEY}" -H 'Content-Type: application/json' \
      --data "{\"fields\":[${defs}]}" >/dev/null && echo "Schema mis a jour."
  else
    echo "Schema deja a jour (aucun champ a ajouter)."
  fi
}

sync_deletions() {
  # L'import est additif (upsert) : il n'enleve rien. Ici on retire de Typesense les documents dont
  # l'id n'est PLUS present dans l'import (entreprise supprimee du panorama), pour que la recherche
  # reste synchrone avec les donnees. Deps : curl/grep/sed/comm uniquement.
  # ids voulus : l'id est la 1re cle de chaque ligne JSONL (build_import.py), on l'ancre en debut de ligne.
  local want have todelete n=0
  want=$(grep -oE '^\{"id": ?"[^"]+"' "${IMPORT_FILE}" | sed -E 's/.*"([^"]+)"$/\1/' | sort -u)
  have=$(curl -fsS "${TS_URL}/collections/solutions/documents/export?include_fields=id" \
    -H "X-TYPESENSE-API-KEY: ${TS_KEY}" 2>/dev/null | grep -oE '"id":"[^"]+"' | sed -E 's/.*"([^"]+)"$/\1/' | sort -u)
  todelete=$(comm -23 <(printf '%s\n' "${have}") <(printf '%s\n' "${want}"))
  for id in ${todelete}; do
    [ -z "${id}" ] && continue
    if curl -fsS -X DELETE "${TS_URL}/collections/solutions/documents/${id}" \
        -H "X-TYPESENSE-API-KEY: ${TS_KEY}" >/dev/null 2>&1; then
      n=$((n + 1))
    fi
  done
  echo "Synchro suppressions : ${n} document(s) retire(s) de Typesense (absents de l'import)."
}

import_docs() {
  echo "Import (upsert) des documents."
  # Fichier temporaire unique, propre au compte qui lance le job : un nom fixe dans /tmp casse des qu'un
  # ancien fichier appartient a un autre utilisateur (ex. root apres un passage a un compte dedie).
  TS_IMPORT_RESP=$(mktemp "${TMPDIR:-/tmp}/ts_import_resp.XXXXXX")
  trap 'rm -f "${TS_IMPORT_RESP:-}"' EXIT
  local resp="${TS_IMPORT_RESP}"
  curl -fsS -X POST "${TS_URL}/collections/solutions/documents/import?action=upsert" \
    -H "X-TYPESENSE-API-KEY: ${TS_KEY}" -H 'Content-Type: text/plain' \
    --data-binary @"${IMPORT_FILE}" > "${resp}"
  local fails ok
  fails=$(grep -c '"success":false' "${resp}" || true)
  ok=$(grep -c '"success":true' "${resp}" || true)
  echo "Import : ${ok} documents OK, ${fails} echecs."
  if [ "${fails}" != "0" ]; then
    echo "Extrait des echecs :" >&2
    grep '"success":false' "${resp}" | head -3 >&2
    exit 1
  fi
}

if [ "${MANAGE_CONTAINER}" = "1" ]; then
  ensure_container
else
  echo "MANAGE_CONTAINER=0 : on ne touche PAS Docker, reindexation via l'API ${TS_URL} uniquement."
fi
wait_health
ensure_collection
reconcile_schema
import_docs
sync_deletions
echo "OK : Typesense est a jour."

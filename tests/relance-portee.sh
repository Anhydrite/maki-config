#!/usr/bin/env bash
# Prouve que la relance ne reveille QUE la session de l'arbre qui conduit le
# registre, et jamais une session d'un autre arbre (worktree de gate, autre lot)
# ni une session dont l'arbre n'est pas connu.
#
# Pourquoi ce test existe (mesure du 2026-12-11, dans AnhyWhere) : une session
# de gate, dont le cwd etait le worktree de no-mistakes, recevait le SUIVI de
# `/root/AnhyWhere` et repartait dans une demande qui n'etait pas la sienne. Le
# cwd du processus maki servait de repli quand la session n'en portait aucun,
# donc l'arbre conducteur parlait dans des sessions etrangeres.
#
# Ce que le test mesure, sur les fonctions pures (pas d'attente, pas de prompt) :
#   A  l'arbre conducteur du registre reel est la racine du depot
#   B  la session du conducteur, a la racine, est autorisee
#   C  une session dans un sous-dossier du conducteur est autorisee
#   D  une session d'un worktree de gate est REFUSEE
#   E  une session sans cwd connu est REFUSEE (le doute ne reveille pas)
#   F  un arbre voisin dont le nom prolonge le conducteur est REFUSE
#
# Un seul appel modele court. Sort en erreur sur tout ecart.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1

RACINE=${RACINE:-/root/AnhyWhere}
CFG=$(mktemp -d)
LOG="$HOME/.local/logs/maki/maki.log"
trap 'rm -rf "$CFG"' EXIT

mkdir -p "$CFG/maki/lua"
cp lua/relance.lua lua/ocgo.lua lua/tps.lua "$CFG/maki/lua/"
cp plugin.toml "$CFG/maki/plugin.toml"
printf 'require("ocgo")\nrequire("tps")\nrequire("relance")\nrequire("selftest")\n' \
  > "$CFG/maki/init.lua"

PROMPT="Reply with the single word: ok"

cat > "$CFG/maki/lua/selftest.lua" <<LUA
local R = require("relance")

maki.defer_fn(function()
  local T = R._test
  local conducteur = T.arbre_conducteur and T.arbre_conducteur("$RACINE/docs/design/SUIVI.md") or nil
  local dans = T.dans_arbre

  maki.log.info("relance-portee A arbre=" .. tostring(conducteur))
  maki.log.info("relance-portee B racine=" .. tostring(dans and dans("$RACINE", conducteur)))
  maki.log.info("relance-portee C sous_dossier=" .. tostring(dans and dans("$RACINE/docs", conducteur)))
  maki.log.info("relance-portee D gate=" .. tostring(dans and dans("/root/.local/state/no-mistakes/worktrees/x", conducteur)))
  maki.log.info("relance-portee E inconnu=" .. tostring(dans and dans(nil, conducteur)))
  maki.log.info("relance-portee F voisin=" .. tostring(dans and dans("$RACINE-voisin", conducteur)))
end, 500)
LUA

before=$(wc -l < "$LOG" 2>/dev/null || echo 0)
XDG_CONFIG_HOME="$CFG" timeout 120 maki -p "$PROMPT" --max-turns 1 >/dev/null 2>/tmp/relance-portee.err
delta=$(tail -n +$((before + 1)) "$LOG" 2>/dev/null)

fail=0
check() {
  local name="$1" got="$2" want="$3"
  if [[ "$got" == "$want" ]]; then
    echo "OK   $name"
  else
    echo "FAIL $name (got '$got', want '$want')"
    fail=1
  fi
}

valeur() { printf '%s\n' "$delta" | grep -o "relance-portee $1 [^ \"]*" | head -1 | sed 's/.* //'; }

check "A  l'arbre conducteur est la racine du depot" "$(valeur A | sed 's/^arbre=//')" "$RACINE"
check "B  la session du conducteur est autorisee"   "$(valeur B | sed 's/^racine=//')" "true"
check "C  un sous-dossier du conducteur passe"      "$(valeur C | sed 's/^sous_dossier=//')" "true"
check "D  un worktree de gate est refuse"           "$(valeur D | sed 's/^gate=//')" "false"
check "E  un cwd inconnu est refuse"                "$(valeur E | sed 's/^inconnu=//')" "false"
check "F  un arbre voisin au nom proche est refuse" "$(valeur F | sed 's/^voisin=//')" "false"

if [[ -s /tmp/relance-portee.err ]]; then
  echo "--- stderr ---"
  cat /tmp/relance-portee.err
fi

exit "$fail"

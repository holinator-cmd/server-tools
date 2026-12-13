#!/usr/bin/env bash
# =====================================================================
#  Univerzální nasazení (stejný soubor ve všech projektech).
#  Nastavení projektu: deploy/project.conf (vedle tohoto skriptu).
#
#  Spouští ho GitHub Actions přes SSH – klíč smí spustit JEN tento skript
#  (command= v ~/.ssh/authorized_keys). Argument = SHA commitu.
#  Ručně (SSH):  bash <APP_DIR>/deploy/server-deploy.sh <sha>
#
#  - před přepsáním zazálohuje měněné soubory do ~/_deploy_backup/<projekt>/<čas>/
#  - podle project.conf případně doinstaluje závislosti a restartuje službu
#  - když služba po restartu neodpovídá, SÁM se vrátí na předchozí verzi
#    (a běh v GitHub Actions zčervená)
#  Tělo je ve funkci main → bash ho načte celé předem, takže nevadí,
#  když git tenhle soubor během nasazení přepíše.
# =====================================================================
main() {
  set -euo pipefail
  local SELF; SELF=$(readlink -f "${BASH_SOURCE[0]}")
  REPO=$(cd "$(dirname "$SELF")/.." && pwd)
  local SHA="${SSH_ORIGINAL_COMMAND:-${1:-}}"
  if [[ ! "$SHA" =~ ^[0-9a-f]{40}$ ]]; then echo "Neplatný commit: '$SHA'"; exit 2; fi
  cd "$REPO"
  load_conf

  exec 9>"/tmp/deploy-$(basename "$REPO").lock"
  flock -w 300 9 || { echo "Jiné nasazení stále běží."; exit 3; }

  if ! git diff --quiet || ! git diff --cached --quiet; then
    echo "STOP: na serveru jsou ruční změny v souborech, které hlídá git:"
    git status --short --untracked-files=no
    echo "Nic jsem nepřepsal. Změny dej do gitu, nebo je zahoď (git checkout -- <soubor>)."
    exit 4
  fi

  git fetch --quiet origin
  git cat-file -e "${SHA}^{commit}" 2>/dev/null || { echo "Commit $SHA na GitHubu nenalezen."; exit 5; }
  local PREV; PREV=$(git rev-parse HEAD)
  if [ "$PREV" = "$SHA" ]; then echo "Už nasazeno: $SHA"; exit 0; fi

  local CHANGED; CHANGED=$(git diff --name-only "$PREV" "$SHA")
  echo "== Měněné soubory:"; echo "$CHANGED" | sed 's/^/   /'

  local BK; BK="$HOME/_deploy_backup/$(basename "$REPO")/$(date +%Y%m%d-%H%M%S)"
  while IFS= read -r f; do
    [ -n "$f" ] && [ -f "$f" ] && mkdir -p "$BK/$(dirname "$f")" && cp -p "$f" "$BK/$f"
  done <<< "$CHANGED"
  echo "== Záloha předchozích verzí: $BK"

  git reset --hard --quiet "$SHA"
  load_conf                                     # nová verze může měnit i nastavení
  echo "== Nasazeno: $(git log -1 --format='%h %s')"

  if ! apply "$CHANGED"; then
    echo "!! Nasazení selhalo – vracím předchozí verzi ${PREV:0:7}"
    [ -n "${SERVICE:-}" ] && { sudo journalctl -u "$SERVICE" -n 40 --no-pager || true; }
    git reset --hard --quiet "$PREV"
    load_conf
    apply "$CHANGED" force || echo "!! Ani předchozí verze nenaběhla – nutná ruční kontrola."
    exit 6
  fi
}

load_conf() {
  SERVICE=""; HEALTH_URL=""; RESTART_RE=""; INSTALL_RE=""; INSTALL_CMD=""
  # shellcheck disable=SC1091
  [ -f "$REPO/deploy/project.conf" ] && . "$REPO/deploy/project.conf"
}

# $1 = seznam měněných souborů; $2 = "force" → provést install/restart bez ohledu na změny
apply() {
  local changed="$1" force="${2:-}"
  if [ -n "$INSTALL_RE" ] && [ -n "$INSTALL_CMD" ] && { [ -n "$force" ] || grep -Eq "$INSTALL_RE" <<< "$changed"; }; then
    echo "== Instaluji závislosti: $INSTALL_CMD"
    (cd "$REPO" && bash -c "$INSTALL_CMD") || return 1
  fi
  if [ -n "$SERVICE" ] && { [ -n "$force" ] || grep -Eq "${RESTART_RE:-.}" <<< "$changed"; }; then
    echo "== Restartuji $SERVICE"
    sudo systemctl restart "$SERVICE" || return 1
    healthy || return 1
  else
    echo "== Restart není potřeba. V prohlížeči Ctrl+F5."
  fi
}

healthy() {
  local c=000
  for _ in $(seq 1 20); do
    sleep 2
    if [ -n "$HEALTH_URL" ]; then
      c=$(curl -s -o /dev/null -m 10 -w '%{http_code}' "$HEALTH_URL" || true)
      if [[ "$c" =~ ^[234][0-9][0-9]$ ]]; then echo "== Služba odpovídá (HTTP $c)"; return 0; fi
    elif systemctl is-active --quiet "$SERVICE"; then
      echo "== Služba běží"; return 0
    fi
  done
  echo "Služba neodpovídá (HTTP ${c})"
  return 1
}

main "$@"; exit

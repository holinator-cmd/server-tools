#!/usr/bin/env bash
# =====================================================================
#  Napojení projektu na serveru na GitHub (jednorázově, pro každý projekt).
#
#  Spouštět NA SERVERU projektu (SSH):
#    bash <(curl -fsSL https://raw.githubusercontent.com/holinator-cmd/server-tools/main/setup-github.sh) VLASTNIK/REPO /cesta/k/aplikaci
#
#  Předpoklad: Claude už do (soukromého) repa nahrál nastavení projektu:
#    .gitignore (whitelist kódu), deploy/project.conf, deploy/server-deploy.sh,
#    .github/workflows/deploy.yml
#
#  Co skript udělá:
#   1) vytvoří SSH klíče: server → GitHub (deploy key) a GitHub Actions → server
#      (ten smí spustit JEN deploy skript), vypíše, co vložit na GitHub, a počká,
#   2) stáhne z repa nastavení projektu a přidá k němu kód, který právě běží
#      na serveru (zdroj pravdy = server; data, DB, klíče, node_modules… zůstávají mimo),
#   3) zkontroluje, že v kódu nejsou natvrdo zapsané klíče a obří soubory,
#   4) nahraje to na GitHub – první běh v Actions pak jen ověří spojení.
# =====================================================================
set -euo pipefail

REPO="${1:-}"; APP_DIR="${2:-}"
if [[ ! "$REPO" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || [ -z "$APP_DIR" ]; then
  echo "Použití: bash setup-github.sh VLASTNIK/REPO /cesta/k/aplikaci"
  exit 1
fi
APP_DIR=$(readlink -f "$APP_DIR")
NAME=${REPO#*/}
SSHD="$HOME/.ssh"
GH_KEY="$SSHD/gh_$NAME"                 # server → GitHub
ACT_KEY="$SSHD/actions_$NAME"           # GitHub Actions → server (dočasně, smaže se)
ALIAS="github-$NAME"
ACT_TAG="GitHub Actions deploy ($REPO)"

[ -d "$APP_DIR" ] || { echo "Složka $APP_DIR neexistuje."; exit 1; }
[ -w "$APP_DIR" ] || { echo "Do $APP_DIR nemůžu zapisovat (uživatel $(whoami))."; exit 1; }
if [ -d "$APP_DIR/.git" ]; then
  echo "$APP_DIR už je git repozitář – končím, ať nic nerozbiju."
  echo "(Začít znovu: rm -rf $APP_DIR/.git a spustit skript znovu.)"
  exit 1
fi
command -v git >/dev/null || { echo "== Instaluji git"; sudo apt-get update -qq && sudo apt-get install -y -qq git; }
command -v flock >/dev/null || { echo "Chybí flock (util-linux)."; exit 1; }

pause() { echo; read -r -p ">>> $1 – pak stiskni Enter… " _ </dev/tty; echo; }
hr() { echo "------------------------------------------------------------------"; }

# ---------------------------------------------------------------------
echo "== 1/4 SSH klíče"
install -m 700 -d "$SSHD"
[ -f "$GH_KEY" ] || ssh-keygen -q -t ed25519 -N "" -C "$(hostname) → GitHub ($REPO)" -f "$GH_KEY"
# Klíč pro Actions: když zbyl z přerušeného běhu (je v GitHub secrets), použije se znovu.
if [ -f "$ACT_KEY" ] && [ -f "$ACT_KEY.pub" ]; then
  REUSED=1
  echo "   (používám klíče z předchozího přerušeného běhu – na GitHubu nic neměň)"
else
  REUSED=0
  ssh-keygen -q -t ed25519 -N "" -C "$ACT_TAG" -f "$ACT_KEY"
fi

if ! grep -q "^Host $ALIAS\$" "$SSHD/config" 2>/dev/null; then
  printf '\nHost %s\n  HostName github.com\n  User git\n  IdentityFile %s\n  IdentitiesOnly yes\n' "$ALIAS" "$GH_KEY" >> "$SSHD/config"
  chmod 600 "$SSHD/config"
fi
ssh-keygen -F github.com -f "$SSHD/known_hosts" >/dev/null 2>&1 || ssh-keyscan -t ed25519 github.com >> "$SSHD/known_hosts" 2>/dev/null

touch "$SSHD/authorized_keys"; chmod 600 "$SSHD/authorized_keys"
grep -vF "$ACT_TAG" "$SSHD/authorized_keys" > "$SSHD/authorized_keys.tmp" || true
mv "$SSHD/authorized_keys.tmp" "$SSHD/authorized_keys"; chmod 600 "$SSHD/authorized_keys"
echo "command=\"$APP_DIR/deploy/server-deploy.sh\",restrict $(cat "$ACT_KEY.pub")" >> "$SSHD/authorized_keys"

# Hostitelský klíč serveru pro Actions ("*" = bez ohledu na jméno/IP, pin na klíč)
KNOWN_LINE="* $(cut -d' ' -f1,2 /etc/ssh/ssh_host_ed25519_key.pub)"

echo
echo "== 2/4 Vlož na GitHub – https://github.com/$REPO/settings"
hr
echo " A) Deploy keys → Add deploy key"
echo "    Title: $(hostname)   |   ZAŠKRTNI 'Allow write access'"
echo "    Key (jeden řádek):"
echo
cat "$GH_KEY.pub"
echo
hr
echo " B) Secrets and variables → Actions → New repository secret"
echo
echo "    Name: DEPLOY_SSH_KEY      Secret (celé, včetně řádků BEGIN/END):"
echo
cat "$ACT_KEY"
echo
echo "    Name: DEPLOY_KNOWN_HOSTS  Secret (jeden řádek):"
echo
echo "$KNOWN_LINE"
echo
hr
if [ "$REUSED" = 1 ]; then
  pause "Pokud už deploy key (A) i oba secrets (B) na GitHubu jsou, nic nevkládej"
else
  pause "Vlož deploy key (A) a oba secrets (B)"
fi

gh_ok() { local out; out=$(ssh -T -o BatchMode=yes "$ALIAS" 2>&1 || true); grep -q "successfully authenticated" <<< "$out"; }
until gh_ok; do pause "GitHub deploy key zatím nepřijal – zkontroluj krok A"; done
rm -f "$ACT_KEY" "$ACT_KEY.pub"     # privátní klíč pro Actions je už jen v GitHub secrets

# ---------------------------------------------------------------------
echo "== 3/4 Nastavení z GitHubu + kód ze serveru"
cd "$APP_DIR"
git init -q -b main
git config user.name "$(whoami)@$(hostname)"
git config user.email "deploy@$(hostname)"
git remote add origin "git@$ALIAS:$REPO.git"
git fetch -q origin main || { echo "V repu $REPO chybí větev main s nastavením – nejdřív ho musí nahrát Claude."; rm -rf .git; exit 1; }
for f in .gitignore deploy/project.conf deploy/server-deploy.sh .github/workflows/deploy.yml; do
  git cat-file -e "origin/main:$f" 2>/dev/null || { echo "V repu chybí $f – nejdřív ho musí nahrát Claude."; rm -rf .git; exit 1; }
done
git reset -q origin/main                 # HEAD = nastavení z GitHubu, pracovní soubory beze změny
git checkout -q origin/main -- .         # soubory z repa (nastavení) do složky
chmod +x deploy/server-deploy.sh
git add -A

SECRETS_RE='AIza[0-9A-Za-z_-]{35}|sk-ant-[A-Za-z0-9_-]{20,}|-----BEGIN [A-Z ]*PRIVATE KEY-----|ghp_[A-Za-z0-9]{36}|github_pat_[A-Za-z0-9_]{30,}'
if git grep -nIE --cached "$SECRETS_RE" -- . ':!.github' ':!deploy' > /tmp/setup-secrets.txt; then
  echo "STOP: v kódu to vypadá na natvrdo zapsaný klíč:"; cat /tmp/setup-secrets.txt
  rm -rf .git; echo "Nic jsem nenahrál. Pošli výpis Claudovi."; exit 1
fi
SIZES=$(git ls-files -z | xargs -0 -r du -b 2>/dev/null || true)
BIG=$(awk '$1>20000000' <<< "$SIZES" | wc -l)
TOTAL=$(awk '{s+=$1} END{print s+0}' <<< "$SIZES")
echo "   souborů: $(git ls-files | wc -l), velikost: $((TOTAL/1024)) KB"
if [ "${BIG:-0}" -gt 0 ] || [ "${TOTAL:-0}" -gt 200000000 ]; then
  echo "STOP: do gitu by šly obří soubory (>20 MB nebo celkem >200 MB):"
  sort -n <<< "$SIZES" | tail -10
  rm -rf .git; echo "Nic jsem nenahrál. Pošli výpis Claudovi."; exit 1
fi
git commit -q -m "Výchozí stav ze serveru $(hostname)"

# ---------------------------------------------------------------------
echo "== 4/4 Nahrávám na GitHub"
git push -q -u origin main
echo
echo "=================================================================="
echo " HOTOVO: https://github.com/$REPO"
echo " - GitHub → Actions: první běh by měl skončit zeleně ('Už nasazeno')."
echo " - Napiš Claudovi, že je hotovo."
echo " - Volitelně: v Deploy keys můžeš 'Allow write access' vypnout."
echo "=================================================================="

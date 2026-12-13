#!/usr/bin/env bash
# =====================================================================
#  Nasazování STATICKÉHO webu z GitHub Actions (web se sestaví na GitHubu,
#  na server přijde jen hotový výstup – server nic nesestavuje).
#
#  Spouštět NA SERVERU (SSH), jednorázově:
#    bash <(curl -fsSL https://raw.githubusercontent.com/holinator-cmd/server-tools/main/setup-static.sh) NAZEV /var/www/SLOZKA https://ADRESA/
#  např.: ... lamipro /var/www/lamipro https://1989.cloud/
#
#  Co udělá:
#   1) nainstaluje /usr/local/bin/static-deploy-NAZEV – přijme tar s webem na stdin,
#      zazálohuje současný web (/var/backups/NAZEV-web/, posledních 5), vymění ho
#      a ověří adresu; když web neodpovídá, vrátí předchozí verzi,
#   2) vytvoří klíč pro GitHub Actions, který smí spustit JEN tento příkaz,
#   3) vypíše secret DEPLOY_SSH_KEY (privátní klíč) a DEPLOY_KNOWN_HOSTS.
#  Na Enter nečeká – po vložení secretu je hotovo.
# =====================================================================
set -euo pipefail

NAME="${1:-}"; WEB="${2:-}"; HEALTH="${3:-}"
if [[ ! "$NAME" =~ ^[a-z0-9_-]+$ ]] || [[ ! "$WEB" =~ ^/var/www/[A-Za-z0-9_.-]+$ ]] || [[ ! "$HEALTH" =~ ^https?:// ]]; then
  echo "Použití: bash setup-static.sh NAZEV /var/www/SLOZKA https://ADRESA/"
  exit 1
fi
BIN="/usr/local/bin/static-deploy-$NAME"
SSHD="$HOME/.ssh"
ACT_KEY="$SSHD/actions_static_$NAME"
TAG="GitHub Actions static deploy ($NAME)"

echo "== 1/3 Nasazovací příkaz $BIN"
sudo tee "$BIN" >/dev/null <<EOF
#!/usr/bin/env bash
# Nasazení statického webu '$NAME' do $WEB. Spouští ho GitHub Actions přes SSH:
#   tar -czf - -C dist . | ssh server <sha>     (tar na stdin, argument = commit)
set -euo pipefail
WEB="$WEB"; HEALTH="$HEALTH"; NAME="$NAME"
SHA="\${SSH_ORIGINAL_COMMAND:-\${1:-ručně}}"
[[ "\$SHA" =~ ^[0-9a-f]{40}\$|^ručně\$ ]] || { echo "Neplatný commit"; exit 2; }
exec 9>"/tmp/static-deploy-\$NAME.lock"; flock -w 120 9 || { echo "Jiné nasazení běží"; exit 3; }
TMP=\$(mktemp -d); trap 'rm -rf "\$TMP"' EXIT
head -c 314572800 > "\$TMP/web.tgz"                     # max 300 MB
mkdir "\$TMP/new"; tar -xzf "\$TMP/web.tgz" -C "\$TMP/new" --no-same-owner
[ -f "\$TMP/new/index.html" ] || { echo "V balíku chybí index.html – nic neměním"; exit 4; }
echo "== Nový web: \$(find "\$TMP/new" -type f | wc -l) souborů, \$(du -sh "\$TMP/new" | cut -f1)"
BK="/var/backups/\$NAME-web/\$(date +%Y%m%d-%H%M%S)"
if [ -d "\$WEB" ]; then
  sudo mkdir -p "\$BK"; sudo cp -a "\$WEB/." "\$BK/"
  ls -1dt /var/backups/\$NAME-web/* | tail -n +6 | xargs -r sudo rm -rf
  echo "== Záloha předchozí verze: \$BK"
fi
sudo rm -rf "\$WEB.new"; sudo mkdir -p "\$WEB.new"; sudo cp -a "\$TMP/new/." "\$WEB.new/"
sudo chown -R root:root "\$WEB.new"
sudo find "\$WEB.new" -type d -exec chmod 755 {} +; sudo find "\$WEB.new" -type f -exec chmod 644 {} +
sudo rm -rf "\$WEB.old"; [ -d "\$WEB" ] && sudo mv "\$WEB" "\$WEB.old"; sudo mv "\$WEB.new" "\$WEB"
ok() { local c; for _ in 1 2 3 4 5 6; do c=\$(curl -s -o /dev/null -m 10 -w '%{http_code}' "\$HEALTH" || true); [[ "\$c" =~ ^(200|401)\$ ]] && { echo "== Web odpovídá (HTTP \$c)"; return 0; }; sleep 2; done; echo "Web neodpovídá (HTTP \$c)"; return 1; }
if ok; then
  sudo rm -rf "\$WEB.old"; echo "== Nasazeno: \$SHA. V prohlížeči Ctrl+F5."
else
  echo "!! Vracím předchozí verzi"; sudo rm -rf "\$WEB"; [ -d "\$WEB.old" ] && sudo mv "\$WEB.old" "\$WEB"; exit 5
fi
EOF
sudo chmod 755 "$BIN"

echo "== 2/3 Klíč pro GitHub Actions (smí jen $BIN)"
install -m 700 -d "$SSHD"
[ -f "$ACT_KEY" ] || ssh-keygen -q -t ed25519 -N "" -C "$TAG" -f "$ACT_KEY"
touch "$SSHD/authorized_keys"; chmod 600 "$SSHD/authorized_keys"
grep -vF "$TAG" "$SSHD/authorized_keys" > "$SSHD/authorized_keys.tmp" || true
mv "$SSHD/authorized_keys.tmp" "$SSHD/authorized_keys"; chmod 600 "$SSHD/authorized_keys"
echo "command=\"$BIN\",restrict $(cat "$ACT_KEY.pub")" >> "$SSHD/authorized_keys"

echo "== 3/3 Secrets pro GitHub (Settings → Secrets and variables → Actions)"
echo "------------------------------------------------------------------"
echo " Name: DEPLOY_SSH_KEY      Secret (celé, včetně řádků BEGIN/END):"
echo
cat "$ACT_KEY"
echo
echo " Name: DEPLOY_KNOWN_HOSTS  Secret (jeden řádek):"
echo
echo "* $(cut -d' ' -f1,2 /etc/ssh/ssh_host_ed25519_key.pub)"
echo "------------------------------------------------------------------"
echo " HOTOVO na serveru. Po vložení secretů napiš Claudovi."
echo " (Privátní klíč zůstává v $ACT_KEY – po vložení ho můžeš smazat:"
echo "  rm $ACT_KEY $ACT_KEY.pub)"

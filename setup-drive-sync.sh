#!/usr/bin/env bash
# =====================================================================
#  Google Drive složka → GitHub repo (automaticky každých 5 minut).
#
#  Spouštět NA SERVERU s rclone (SSH), jednorázově:
#    bash <(curl -fsSL https://raw.githubusercontent.com/holinator-cmd/server-tools/main/setup-drive-sync.sh) VLASTNIK/REPO REMOTE:SLOZKA
#  např.: ... holinator-cmd/lamipro-podklady gdrive:LAMIPRO_podklady
#
#  Co udělá:
#   1) ověří rclone remote a že vidí i soubory nahrané ručně přes web/aplikaci
#      Drivu (oprávnění drive.file by viděl jen soubory, které vytvořil sám rclone),
#   2) vytvoří deploy key (server → GitHub, zápis), vypíše ho a počká,
#   3) založí pracovní kopii v ~/drive-sync/<repo> a skript ~/drive-sync/<repo>.sh,
#   4) nastaví cron (každých 5 min) a provede první synchronizaci.
#  Zrcadlí Drive → GitHub: co na Drivu smažeš, zmizí i z repa (historie v gitu zůstane).
#  Soubory > 95 MB GitHub nepřijme → přeskočí se a vypíšou do _PRESKOCENO.txt v repu.
# =====================================================================
set -euo pipefail

REPO="${1:-}"; SRC="${2:-}"
if [[ ! "$REPO" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || [[ ! "$SRC" =~ ^[A-Za-z0-9_-]+: ]]; then
  echo "Použití: bash setup-drive-sync.sh VLASTNIK/REPO REMOTE:SLOZKA   (např. gdrive:LAMIPRO_podklady)"
  exit 1
fi
NAME=${REPO#*/}
REMOTE=${SRC%%:*}
BASE="$HOME/drive-sync"
WORK="$BASE/$NAME"
RUN="$BASE/$NAME.sh"
SSHD="$HOME/.ssh"
GH_KEY="$SSHD/gh_$NAME"
ALIAS="github-$NAME"

pause() { echo; read -r -p ">>> $1 – pak stiskni Enter… " _ </dev/tty; echo; }
hr() { echo "------------------------------------------------------------------"; }

command -v rclone >/dev/null || { echo "Na serveru chybí rclone."; exit 1; }
command -v git >/dev/null || { sudo apt-get update -qq && sudo apt-get install -y -qq git; }
command -v flock >/dev/null || { echo "Chybí flock (util-linux)."; exit 1; }

# ---------------------------------------------------------------------
echo "== 1/4 Kontrola Google Drive ($SRC)"
rclone listremotes | grep -qx "$REMOTE:" || { echo "rclone remote '$REMOTE:' neexistuje. Dostupné: $(rclone listremotes | tr '\n' ' ')"; exit 1; }
SCOPE=$(rclone config show "$REMOTE" 2>/dev/null | sed -n 's/^scope *= *//p')
echo "   oprávnění rclone: ${SCOPE:-drive (výchozí – plný přístup)}"
if [ "$SCOPE" = "drive.file" ] || [ "$SCOPE" = "drive.appfolder" ]; then
  echo "STOP: rclone má oprávnění '$SCOPE' – neuvidí soubory, které nahraješ přes web/aplikaci Drivu."
  echo "Pošli tenhle výpis Claudovi (je potřeba přidat rclone oprávnění 'drive.readonly')."
  exit 1
fi
if ! rclone lsf "$SRC" --max-depth 1 >/dev/null 2>&1; then
  echo "Složka $SRC na Drivu neexistuje – zakládám ji (nahrávej do ní podklady)."
  rclone mkdir "$SRC"
fi
echo "   na Drivu: $(rclone size "$SRC" 2>/dev/null | tr '\n' ' ')"

# ---------------------------------------------------------------------
echo "== 2/4 Deploy key (server → GitHub, zápis)"
install -m 700 -d "$SSHD"
[ -f "$GH_KEY" ] || ssh-keygen -q -t ed25519 -N "" -C "$(hostname) drive-sync → GitHub ($REPO)" -f "$GH_KEY"
if ! grep -q "^Host $ALIAS\$" "$SSHD/config" 2>/dev/null; then
  printf '\nHost %s\n  HostName github.com\n  User git\n  IdentityFile %s\n  IdentitiesOnly yes\n' "$ALIAS" "$GH_KEY" >> "$SSHD/config"
  chmod 600 "$SSHD/config"
fi
ssh-keygen -F github.com -f "$SSHD/known_hosts" >/dev/null 2>&1 || ssh-keyscan -t ed25519 github.com >> "$SSHD/known_hosts" 2>/dev/null
gh_ok() { local out; out=$(ssh -T -o BatchMode=yes "$ALIAS" 2>&1 || true); grep -q "successfully authenticated" <<< "$out"; }
if ! gh_ok; then
  hr
  echo " https://github.com/$REPO/settings/keys → Add deploy key"
  echo " Title: $(hostname) drive-sync   |   ZAŠKRTNI 'Allow write access'"
  echo " Key:"; echo; cat "$GH_KEY.pub"; echo
  hr
  until gh_ok; do pause "Vlož deploy key (nebo ať ho vloží Claude)"; done
fi
echo "   GitHub klíč přijal"

# ---------------------------------------------------------------------
echo "== 3/4 Pracovní kopie a synchronizační skript"
mkdir -p "$BASE"
if [ ! -d "$WORK/.git" ]; then
  if git ls-remote "git@$ALIAS:$REPO.git" HEAD 2>/dev/null | grep -q HEAD; then
    git clone -q "git@$ALIAS:$REPO.git" "$WORK"
  else
    mkdir -p "$WORK"; git -C "$WORK" init -q -b main
    git -C "$WORK" remote add origin "git@$ALIAS:$REPO.git"
  fi
fi
git -C "$WORK" config user.name "Google Drive sync"
git -C "$WORK" config user.email "drive-sync@$(hostname)"

cat > "$RUN" <<EOF
#!/usr/bin/env bash
# Google Drive ($SRC) → GitHub ($REPO). Spouští cron každých 5 minut.
# Ručně:  bash $RUN      Log: $BASE/$NAME.log
set -euo pipefail
exec 9>"/tmp/drive-sync-$NAME.lock"; flock -n 9 || exit 0
cd "$WORK"
git pull -q --ff-only origin main 2>/dev/null || true
# Pojistka proti hromadnému smazání: prázdná složka na Drivu / výpadek → nic nemazat.
SRC_N=\$(rclone lsf "$SRC" -R --files-only 2>/dev/null | wc -l || echo 0)
REPO_N=\$(git ls-files | grep -vcE '^(README\.md|_PRESKOCENO\.txt)\$' || true)
if [ "\$SRC_N" -eq 0 ] && [ "\$REPO_N" -gt 0 ]; then echo "\$(date '+%F %T') STOP: Drive je prázdný, repo ne – nic nemažu"; exit 1; fi
if [ "\$REPO_N" -gt 20 ] && [ \$((SRC_N * 2)) -lt "\$REPO_N" ]; then echo "\$(date '+%F %T') STOP: na Drivu je \$SRC_N souborů, v repu \$REPO_N – vypadá to na omyl, nic nemažu"; exit 1; fi
rclone sync "$SRC" "$WORK" --exclude ".git/**" --exclude "_PRESKOCENO.txt" --exclude "README.md" \\
  --max-size 95M --drive-skip-shortcuts --fast-list -q
# soubory nad limit GitHubu (100 MB) – jen seznam, ať o nich Claude ví
rclone lsl "$SRC" --min-size 95M 2>/dev/null > _PRESKOCENO.txt || true
[ -s _PRESKOCENO.txt ] || rm -f _PRESKOCENO.txt
git add -A
if ! git diff --cached --quiet; then
  N=\$(git diff --cached --name-only | wc -l)
  git commit -q -m "Podklady z Google Drive (\$N souborů, \$(date '+%Y-%m-%d %H:%M'))"
  git push -q -u origin main
  echo "\$(date '+%F %T') odesláno \$N změn"
fi
EOF
chmod +x "$RUN"

# ---------------------------------------------------------------------
echo "== 4/4 Cron + první synchronizace"
( crontab -l 2>/dev/null | grep -vF "$RUN"; echo "*/5 * * * * $RUN >> $BASE/$NAME.log 2>&1" ) | crontab -
bash "$RUN" | tee -a "$BASE/$NAME.log"
echo
echo "=================================================================="
echo " HOTOVO: $SRC → https://github.com/$REPO (každých 5 minut)"
echo " - Podklady nahrávej do složky '${SRC#*:}' na Google Drivu."
echo " - Log: $BASE/$NAME.log    Ručně hned: bash $RUN"
echo " - Napiš Claudovi, že je hotovo."
echo "=================================================================="

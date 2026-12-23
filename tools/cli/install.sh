#!/usr/bin/env bash
# Installs the eagent prompt for this user, and its byobu integration (tmux backend):
#   prefix + e     the prompt in a new byobu window
#   prefix + E     the cluster's load, live (eagent top), in a new byobu window
#   status line    eagent's health, each node's load in a cluster, open alerts, every 30 s ("eagent:✓ ⛁.6▃ .1▁ 2⚠")
#
#   tools/cli/install.sh [EAGENT_URL]       e.g. http://127.0.0.1:8080
#
# The token: put it in ~/.config/eagent/token (mode 600) yourself; this script never reads or prints one.
# Undo: tools/cli/install.sh --remove
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
BY=${BYOBU_CONFIG_DIR:-$HOME/.byobu}
MARK="# eagent prompt (tools/cli/install.sh)"

if [ "${1:-}" = "--remove" ]; then
  rm -f "$HOME/.local/bin/eagent" "$HOME/.local/bin/eagent-doc" "$HOME/.local/bin/eagent-commerce" "$HOME/.local/bin/eagent-files" "$BY/bin/30_eagent"
  [ -f "$BY/keybindings.tmux" ] && sed -i "/$MARK/,/# end of eagent prompt/d" "$BY/keybindings.tmux"
  [ -f "$BY/status.eagent-backup" ] && mv "$BY/status.eagent-backup" "$BY/status"
  [ -f "$BY/status.eagent-created" ] && rm -f "$BY/status" "$BY/status.eagent-created"
  echo "removed; in byobu, press F5 to reload"; exit 0
fi

mkdir -p "$HOME/.local/bin" "$HOME/.config/eagent" "$BY/bin"
ln -sf "$HERE/eagent" "$HOME/.local/bin/eagent"
ln -sf "$HERE/eagent-doc" "$HOME/.local/bin/eagent-doc"
ln -sf "$HERE/eagent-commerce" "$HOME/.local/bin/eagent-commerce"
command -v escript > /dev/null || echo "note: /doc and /commerce need Erlang/OTP 27 (escript) on this computer"
if [ -n "${1:-}" ]; then
  printf 'EAGENT_URL=%s\n' "$1" > "$HOME/.config/eagent/cli.env"
fi
[ -f "$HOME/.config/eagent/token" ] || echo "note: no token yet: put it in ~/.config/eagent/token (chmod 600)"

# the status item, and the status line's custom slot switched on
cp "$HERE/byobu/30_eagent" "$BY/bin/30_eagent"
if [ -f "$BY/status" ]; then
  grep -q '^tmux_right=.*[^#]custom' "$BY/status" || { cp "$BY/status" "$BY/status.eagent-backup"; sed -i '/^tmux_right=/s/#custom/custom/' "$BY/status"; }
else
  sed '/^tmux_right=/s/#custom/custom/' /usr/share/byobu/status/status > "$BY/status" && touch "$BY/status.eagent-created"
fi

# prefix + e: the prompt in a new window; prefix + E: the cluster's load, live
# (the block is written afresh each time, so an update brings new keys)
touch "$BY/keybindings.tmux"
sed -i "/$MARK/,/# end of eagent prompt/d" "$BY/keybindings.tmux"
cat >> "$BY/keybindings.tmux" <<KEYS
$MARK
bind-key e new-window -n eagent "$HOME/.local/bin/eagent"
bind-key E new-window -n eagent-top "$HOME/.local/bin/eagent top"
# end of eagent prompt
KEYS
echo "installed: 'eagent' in ~/.local/bin; in byobu press F5 to reload: prefix + e opens the prompt, prefix + E the cluster's load"

#!/bin/sh
# Run a network's witnesses on this machine, each as a systemd user service
# (started at boot, kept running when you are logged out, restarted if it
# stops).
#
#   tools/witness.sh install wN [FOLDER]   the witness in FOLDER (default
#                                           ~/Desktop/wkb-network/wN, as newnetwork
#                                           wrote it) runs here from now on
#   tools/witness.sh stop wN                stopped and disabled (its files stay):
#                                           before handing it to someone else
#   tools/witness.sh start wN               running again
#   tools/witness.sh update                 every witness here gets the current
#                                           wkbnode and is restarted, one at a time
#   tools/witness.sh status                 every witness on this machine
#   tools/witness.sh witnesses              the network's witness set now: who is
#                                           absent (7 days silent while the others
#                                           checkpoint), the changes so far
#   tools/witness.sh replace OLD NEW TOX [REASON]
#                                           every witness running here writes the
#                                           change: OLD out, NEW (key) in, TOX its
#                                           Tox ID; final once two of three wrote it
#   tools/witness.sh fallback OLD NEW TOX [REASON]
#                                           the funders' fallback, from your own
#                                           Cartouche's node: only after 30 days
#                                           with no quorum of witnesses
#   tools/witness.sh whoami                 this machine's Cartouche key and Tox ID:
#                                           what a newcomer sends to be made a witness
#
# A witness must never run in two places at once (two copies would sign two
# histories with one key): install refuses one that already answers here, and
# marks Cartouche's copy of the same witness (dropped on its window) stopped.
# wkbnode: WKBNODE, else beside this script's build/, else on the PATH.
set -e
HOME_DIR=${HOME:?}
DEST_ROOT=${WKB_WITNESS_DIR:-$HOME_DIR/.local/share/wkb-witness}
UNITS=$HOME_DIR/.config/systemd/user
HERE=$(cd "$(dirname "$0")/.." && pwd)
CARTOUCHE_WITNESS=${XDG_DATA_HOME:-$HOME_DIR/.local/share}/cartouche/witness
CARTOUCHE_NODE=${XDG_DATA_HOME:-$HOME_DIR/.local/share}/cartouche/node

die() { echo "witness: $*" >&2; exit 1; }
port_of() { sed -n 's/.*--port=\([0-9]*\).*/\1/p' "$1/run.sh" | head -1; }
answers() { curl -s -m 2 "http://127.0.0.1:$1/state" > /dev/null 2>&1; }
wkbnode_bin() {
  if [ -n "$WKBNODE" ]; then echo "$WKBNODE"; return; fi
  if [ -x "$HERE/build/wkbnode" ]; then echo "$HERE/build/wkbnode"; return; fi
  command -v wkbnode || die "no wkbnode: build it (nim c -d:release -d:ssl src/wkbnode.nim) or set WKBNODE"
}

unit() {  # the service for witness $1, in folder $2
  cat <<EOF
[Unit]
Description=wkb DAG witness $1
After=network-online.target

[Service]
WorkingDirectory=$2
ExecStart=$2/run.sh
Restart=always
RestartSec=10

[Install]
WantedBy=default.target
EOF
}

case "$1" in
install)
  w=$2; [ -n "$w" ] || die "install wN [FOLDER]"
  from=${3:-$HOME_DIR/Desktop/wkb-network/$w}
  [ -f "$from/identity.json" ] && [ -f "$from/run.sh" ] || die "$from is not a witness folder (identity.json, run.sh)"
  dest=$DEST_ROOT/$w
  port=$(port_of "$from")
  if answers "$port"; then die "something already answers on port $port: is $w running here?"; fi
  # the same witness in Cartouche (its file dropped on the window): stopped
  # there (the same key file, compared without reading it out)
  if [ -f "$CARTOUCHE_WITNESS/identity.json" ] &&
     cmp -s "$CARTOUCHE_WITNESS/identity.json" "$from/identity.json"; then
    if [ -f "$CARTOUCHE_WITNESS/node/port" ] && answers "$(cat "$CARTOUCHE_WITNESS/node/port")"; then
      die "Cartouche is running $w right now: quit Cartouche first"
    fi
    touch "$CARTOUCHE_WITNESS/paused"
    echo "witness: Cartouche held $w too: marked stopped there (it will not start it again)"
  fi
  mkdir -p "$DEST_ROOT"
  [ -d "$dest" ] && die "$dest exists: stop $w and remove that folder first, or use start $w"
  cp -rp "$from" "$dest"
  cp "$(wkbnode_bin)" "$dest/wkbnode"
  chmod 700 "$dest"
  chmod 755 "$dest/wkbnode" "$dest/run.sh"
  mkdir -p "$UNITS"
  unit "$w" "$dest" > "$UNITS/wkbnode-witness-$w.service"
  systemctl --user daemon-reload
  systemctl --user enable --now "wkbnode-witness-$w.service"
  loginctl enable-linger "$(id -un)" 2>/dev/null ||
    echo "witness: could not keep services running after logout (loginctl enable-linger); they run while you are logged in"
  for _ in 1 2 3 4 5 6 7 8 9 10; do answers "$port" && break; sleep 1; done
  answers "$port" || die "$w did not answer on port $port: journalctl --user -u wkbnode-witness-$w -n 50"
  echo "witness: $w runs from $dest (port $port)"
  ;;
stop)
  w=$2; [ -n "$w" ] || die "stop wN"
  systemctl --user disable --now "wkbnode-witness-$w.service"
  echo "witness: $w stopped and disabled (files kept in $DEST_ROOT/$w)"
  ;;
start)
  w=$2; [ -n "$w" ] || die "start wN"
  [ -d "$DEST_ROOT/$w" ] || die "$w is not installed here"
  port=$(port_of "$DEST_ROOT/$w")
  if answers "$port"; then die "something already answers on port $port"; fi
  systemctl --user enable --now "wkbnode-witness-$w.service"
  echo "witness: $w running"
  ;;
update)
  bin=$(wkbnode_bin)
  for d in "$DEST_ROOT"/w*; do
    [ -d "$d" ] || continue
    w=$(basename "$d")
    cp "$bin" "$d/wkbnode.new" && chmod 755 "$d/wkbnode.new" && mv "$d/wkbnode.new" "$d/wkbnode"
    if systemctl --user is-enabled -q "wkbnode-witness-$w.service" 2>/dev/null; then
      systemctl --user restart "wkbnode-witness-$w.service"
      port=$(port_of "$d")
      for _ in 1 2 3 4 5 6 7 8 9 10; do answers "$port" && break; sleep 1; done
      answers "$port" && echo "witness: $w updated and running" ||
        echo "witness: $w updated but not answering: journalctl --user -u wkbnode-witness-$w -n 50"
    else
      echo "witness: $w updated (stopped: not started)"
    fi
  done
  ;;
witnesses)
  for d in "$DEST_ROOT"/w*; do
    port=$(port_of "$d")
    curl -s -m 3 "http://127.0.0.1:$port/witnesses" | python3 -c "
import json, sys, time
j = json.load(sys.stdin)
for w in j['witnesses']:
    print(w['key'], ' absent' if w['absent'] else '', ' online' if w['online'] else '')
for c in j['changes']:
    print('changed', time.strftime('%Y-%m-%d', time.localtime(c['at'])), c['out'][:20] + '... ->', c['in'][:20] + '...',
          '(the funders)' if c['byFunders'] else '', c['reason'])" && exit 0
  done
  die "no witness answers here"
  ;;
replace|fallback)
  [ -n "$4" ] || die "$1 OLD_KEY NEW_KEY NEW_TOX_ID [REASON]"
  body=$(python3 -c "import json, sys; print(json.dumps({'out': sys.argv[1], 'in': sys.argv[2], 'tox': sys.argv[3], 'reason': sys.argv[4], 'fallback': sys.argv[5] == 'fallback'}))" "$2" "$3" "$4" "${5:-}" "$1")
  if [ "$1" = fallback ]; then
    port=$(cat "$CARTOUCHE_NODE/port" 2>/dev/null) || die "no Cartouche node here (open Cartouche)"
    answers "$port" || die "Cartouche's node is not running: open Cartouche, then try again"
    curl -s -m 10 -H 'Content-Type: application/json' -d "$body" "http://127.0.0.1:$port/witnesses"; echo
    exit 0
  fi
  n=0
  for d in "$DEST_ROOT"/w*; do
    [ -d "$d" ] || continue
    port=$(port_of "$d")
    answers "$port" || continue
    echo "$(basename "$d"): $(curl -s -m 10 -H 'Content-Type: application/json' -d "$body" "http://127.0.0.1:$port/witnesses")"
    n=$((n + 1))
  done
  [ $n -gt 0 ] || die "no witness runs here"
  echo "witness: final once two of the three have written it (tools/witness.sh witnesses)"
  ;;
whoami)
  port=$(cat "$CARTOUCHE_NODE/port" 2>/dev/null) || die "no Cartouche node here (open Cartouche)"
  answers "$port" || die "Cartouche's node is not running: open Cartouche, then try again"
  curl -s -m 3 "http://127.0.0.1:$port/tox" | python3 -c "
import json, sys
j = json.load(sys.stdin)
print('key ', j['key'])
print('tox ', j['id'])"
  ;;
status)
  found=0
  for d in "$DEST_ROOT"/w*; do
    [ -d "$d" ] || continue
    found=1
    w=$(basename "$d")
    port=$(port_of "$d")
    state=$(systemctl --user is-active "wkbnode-witness-$w.service" 2>/dev/null || true)
    info=$(curl -s -m 2 "http://127.0.0.1:$port/state" 2>/dev/null |
           python3 -c "import json,sys; s=json.load(sys.stdin); print('witness', s.get('witness'), '-', s.get('witnessesOnline'), 'other witness(es) online,', s.get('unconfirmed'), 'record(s) not final')" 2>/dev/null ||
           echo "not answering")
    echo "$w  port $port  $state  $info"
  done
  [ $found = 1 ] || echo "no witness installed here ($DEST_ROOT)"
  ;;
*)
  sed -n '2,35p' "$0" | sed 's/^# \{0,1\}//'
  exit 2
  ;;
esac

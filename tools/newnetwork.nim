## newnetwork -- make a network: its genesis, its witnesses, the network.json
## every Cartouche ships with.
##
##   newnetwork --out=DIR --orcid=WITNESS-ORCID --founders=KEY|IDENTITY.json,...
##              [--witnesses=3] [--quorum=2] [--supply=COINS-PER-FOUNDER]
##              [--draw=K/MIN] [--wkbnode=PATH]
##
## Writes DIR/network.json and, for each witness, DIR/wN/ with its key
## (identity.json, owner-only: keep it as safe as a password), its Tox
## identity (node/tox.save), a copy of the network, run.sh, and a systemd
## user unit. Copy wN/ to the machine that will run it, with wkbnode, and
## `systemctl --user enable --now ./wkbnode-witness.service` there (or run
## run.sh). The witnesses' keys are declared under `--orcid` (whoever runs
## them vouches for them); founders hold the genesis stake. Records become
## final while `--quorum` of the witnesses are online.

import std/[json, os, osproc, parseopt, strutils]
import wkbdag, wkbrecords, wkbidentity

proc main() =
  var outDir, orcid, wkbnode = ""
  var founders: seq[string]
  var witnesses = 3
  var quorum = 2
  var supply = 100
  var drawSize, drawMin = 0
  for kind, key, val in getopt():
    case key
    of "out": outDir = val
    of "orcid": orcid = val
    of "founders":
      for f in val.split(','):
        let f = f.strip
        if f.len == 0: continue
        founders.add(if fileExists(f): loadIdentity(f).keyId else: f)
    of "witnesses": witnesses = parseInt(val)
    of "quorum": quorum = parseInt(val)
    of "supply": supply = parseInt(val)
    of "draw":
      let p = val.split('/')
      drawSize = parseInt(p[0])
      drawMin = if p.len > 1: parseInt(p[1]) else: drawSize
    of "wkbnode": wkbnode = val
    else: quit "unknown option: " & key
  if outDir.len == 0 or orcid.len == 0 or founders.len == 0:
    quit "newnetwork --out=DIR --orcid=WITNESS-ORCID --founders=KEY|IDENTITY.json,..."
  if quorum * 2 <= witnesses: quit "the quorum must be a majority of the witnesses"
  if fileExists(outDir / "network.json"): quit outDir / "network.json" & " exists: not replacing a network"
  for f in founders:
    if not f.startsWith("ed25519:"): quit "not a key: " & f
  if wkbnode.len == 0: wkbnode = getAppDir() / "wkbnode"
  if not fileExists(wkbnode): wkbnode = findExe("wkbnode")
  if wkbnode.len == 0: quit "no wkbnode (give --wkbnode=PATH)"

  createDir(outDir)
  var ws = newJArray()
  for i in 1 .. witnesses:
    let dir = outDir / "w" & $i
    createDir(dir / "node")
    let id = newIdentity(orcid)
    id.saveIdentity(dir / "identity.json")
    let (o, code) = execCmdEx(quoteShell(wkbnode) & " --init --dir=" & quoteShell(dir / "node") &
                              " --identity=" & quoteShell(dir / "identity.json"))
    if code != 0: quit o
    setFilePermissions(dir / "node" / "tox.save", {fpUserRead, fpUserWrite})   # its Tox secret key
    ws.add %*{"key": id.keyId, "tox": parseJson(o.strip.splitLines[^1])["id"].getStr}
    writeFile(dir / "run.sh", "#!/bin/sh\n# witness " & $i & ": run from this folder, wkbnode beside it\n" &
      "cd \"$(dirname \"$0\")\"\nexec ./wkbnode --identity=identity.json --network=network.json " &
      "--dir=node --port=" & $(8470 + i) & " --witness\n")
    setFilePermissions(dir / "run.sh", {fpUserRead, fpUserWrite, fpUserExec})
    writeFile(dir / "wkbnode-witness.service",
      "[Unit]\nDescription=wkb DAG witness " & $i & "\nAfter=network-online.target\n\n" &
      "[Service]\nWorkingDirectory=%h/wkb-witness-w" & $i & "\nExecStart=%h/wkb-witness-w" & $i &
      "/run.sh\nRestart=always\nRestartSec=10\n\n[Install]\nWantedBy=default.target\n")
  var g = newLedger(supply * founders.len, founders)
  g.requireSignatures = true
  g.byRule = true                      # reviewers are drawn, never chosen
  if drawSize > 0:
    g.drawSize = drawSize
    g.drawMin = drawMin
  let network = %*{"genesis": genesisRecord(g), "quorum": quorum, "witnesses": ws}
  writeFile(outDir / "network.json", network.pretty & "\n")
  for i in 1 .. witnesses:
    copyFile(outDir / "network.json", outDir / "w" & $i / "network.json")
  echo "network: ", outDir / "network.json", " (", witnesses, " witnesses, quorum ", quorum,
       ", ", founders.len, " founder(s))"
  echo "each wN/ goes to ~/wkb-witness-wN on its machine, with wkbnode beside run.sh"

when isMainModule:
  main()

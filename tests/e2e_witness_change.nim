## A witness replaced over the live network: a fresh network's three
## witnesses (newnetwork) and a newcomer's node run as wkbnode processes on
## ports 8571-8574 (clear of a real network's 8471-8473). w3 stops; w1 and
## w2 each write the change (w3 out, the newcomer in); the newcomer's node
## starts witnessing by itself; records become final with w1 and the
## newcomer while w3 is down; w3 started again is no longer a witness.
## Needs build/wkbnode and build/newnetwork, and the public Tox DHT.
##   nim c -r --hints:off tests/e2e_witness_change.nim

import std/[httpclient, json, os, osproc, strutils, times]
import wkbidentity

var fails = 0
template check(name: string; cond: bool) =
  if cond: echo "ok   ", name
  else: echo "FAIL ", name; inc fails

let here = currentSourcePath().parentDir.parentDir
let wkbnode = here / "build/wkbnode"
let dir = getTempDir() / "wkb-witness-change-" & $getCurrentProcessId()
createDir(dir)
let founder = newIdentity("0000-0002-1825-0097")
founder.saveIdentity(dir / "founder.json")
let (o, code) = execCmdEx(quoteShell(here / "build/newnetwork") & " --out=" & quoteShell(dir / "net") &
                          " --orcid=0000-0002-1825-0097 --founders=" & quoteShell(dir / "founder.json") &
                          " --wkbnode=" & quoteShell(wkbnode))
doAssert code == 0, o

proc get(port: int; path: string): JsonNode =
  let c = newHttpClient(timeout = 3000)
  defer: c.close()
  try: parseJson(c.getContent("http://127.0.0.1:" & $port & path)) except CatchableError: nil

proc post(port: int; path: string; body: JsonNode): JsonNode =
  let c = newHttpClient(timeout = 5000)
  defer: c.close()
  c.headers = newHttpHeaders({"Content-Type": "application/json"})
  try: parseJson(c.postContent("http://127.0.0.1:" & $port & path, $body))
  except HttpRequestError as e: %*{"error": e.msg}
  except CatchableError: nil

proc eventually(limit: float; f: proc(): bool): bool =
  let t0 = epochTime()
  while epochTime() - t0 < limit:
    if f(): return true
    sleep 1000
  false

proc start(identity, nodeDir: string; port: int; witness: bool): Process =
  var args = @["--identity=" & identity, "--network=" & dir / "net/network.json",
               "--dir=" & nodeDir, "--port=" & $port, "--checkpoint-every=1",
               "--orcid-api=http://127.0.0.1:9/v3.0/"]
  if witness: args.add "--witness"
  startProcess(wkbnode, args = args, options = {poParentStreams})

# the newcomer makes its own key and Tox identity, and sends only the public halves
let w4 = newIdentity("0000-0001-0000-0009")
w4.saveIdentity(dir / "w4.json")
let (initOut, initCode) = execCmdEx(quoteShell(wkbnode) & " --init --identity=" & quoteShell(dir / "w4.json") &
                                    " --dir=" & quoteShell(dir / "w4"))
doAssert initCode == 0, initOut
let w4tox = parseJson(initOut.strip.splitLines[^1])["id"].getStr

var procs: seq[Process]
let ports = [8571, 8572, 8573]
for i in 1 .. 3:
  procs.add start(dir / "net" / "w" & $i / "identity.json", dir / "net" / "w" & $i / "node",
                  ports[i - 1], witness = true)
let p4 = start(dir / "w4.json", dir / "w4", 8574, witness = false)

try:
  check "the three witnesses find each other",
    eventually(120, proc(): bool =
      for p in ports:
        let s = get(p, "/state")
        if s.isNil or s{"witnessesOnline"}.getInt != 2: return false
      true)
  let keys = get(8571, "/witnesses")["witnesses"].getElems
  let w3key = keys[2]["key"].getStr
  check "the newcomer is not a witness", get(8574, "/state"){"witness"}.getBool == false

  # w3 stops; a change from w1 alone does nothing yet
  procs[2].terminate
  discard procs[2].waitForExit
  let change = %*{"out": w3key, "in": w4.keyId, "tox": w4tox, "reason": "w3 is gone"}
  let a1 = post(8571, "/witnesses", change)
  check "w1 writes the change", a1 != nil and a1.hasKey("entry")
  let refused = post(8574, "/witnesses", change)
  check "a node that is not a witness cannot", refused == nil or not refused.hasKey("entry")
  sleep 3000
  check "one witness's change changes nothing",
    get(8571, "/witnesses")["witnesses"].getElems.len == 3 and
    get(8571, "/witnesses")["changes"].getElems.len == 0
  let a2 = post(8572, "/witnesses", change)
  check "w2 writes the same change", a2 != nil and a2.hasKey("entry")
  check "with two of three it is final: w3 out, the newcomer in",
    eventually(90, proc(): bool =
      let w = get(8571, "/witnesses")
      w != nil and w["changes"].getElems.len == 1 and w["witnesses"][2]["key"].getStr == w4.keyId)
  check "the newcomer's node starts witnessing by itself",
    eventually(90, proc(): bool = get(8574, "/state"){"witness"}.getBool)

  # a record with w3 down: final with w1 and the newcomer (w2 stopped too)
  procs[1].terminate
  discard procs[1].waitForExit
  let before = get(8571, "/state"){"final"}.getInt
  discard post(8571, "/witnesses", %*{"out": keys[1]["key"].getStr, "in": newIdentity("0000-0001-0000-0017").keyId,
                                      "tox": w4tox, "reason": "a record to confirm"})
  check "w1 and the newcomer make it final (w2 and w3 stopped)",
    eventually(90, proc(): bool =
      let s = get(8571, "/state")
      s != nil and s{"final"}.getInt > before and s{"unconfirmed"}.getInt == 0)

  # the replaced witness comes back: an ordinary node now
  procs[2] = start(dir / "net/w3/identity.json", dir / "net/w3/node", 8573, witness = true)
  check "w3 started again is no longer a witness",
    eventually(90, proc(): bool =
      let s = get(8573, "/state")
      s != nil and s{"witness"}.getBool == false and
        get(8573, "/witnesses"){"changes"}.getElems.len == 1)
finally:
  for p in procs & @[p4]:
    if p.running:
      p.terminate
      discard p.waitForExit
  if fails > 0:
    echo "nodes' folders kept in ", dir
  else:
    removeDir(dir)

if fails > 0:
  echo fails, " FAILED"
  quit 1
echo "all ok"

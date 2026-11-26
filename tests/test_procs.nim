## Three peers in three processes, chained a -- b -- c (a and c are not
## friends): c gets a's feed and a 200 kB file through b, which neither
## asked for nor had the file. The test starts itself three times as the
## peers (`test_procs <role> <dir>`), each bootstrapping from the others'
## published addresses on this machine.
##   nim c -r --hints:off tests/test_procs.nim

import std/[json, os, osproc, random, strutils, tables, times]
import tuntox/tox
import wkbidentity, wkbfeeds, wkbdagtox

const roles = ["a", "b", "c"]
const orcids = {"a": "0000-0002-1825-0097", "b": "0000-0002-1694-233X",
                "c": "0000-0001-5109-3700"}.toTable

proc child(role, dir: string): int =
  let id = newIdentity(orcids[role])
  let dp = newDagPeer(dir / role, id)
  writeFile(dir / role & ".info", $(%*{"tox": dp.toxId, "port": dp.tox.udpPort.int,
                                         "dht": dp.tox.dhtId, "key": dp.keyId}))
  var infos: Table[string, JsonNode]
  let t0 = epochTime()
  while infos.len < 3:
    for r in roles:
      if fileExists(dir / r & ".info"): infos[r] = parseFile(dir / r & ".info")
    if epochTime() - t0 > 30: return 2
    sleep 50
  var keys: seq[string]
  for r, j in infos:
    keys.add j{"key"}.getStr
    if r != role: dp.tox.bootstrap("127.0.0.1", uint16(j{"port"}.getInt), j{"dht"}.getStr)
  dp.acceptKey = proc(k: string): bool = k in keys          # as if: declared on the ledger
  if role == "a": dp.addFriend(infos["b"]{"tox"}.getStr)
  if role == "b": dp.addFriend(infos["c"]{"tox"}.getStr)
  var blob = ""
  var gotBlob = false
  dp.onBlob = proc(h: string) = gotBlob = true
  if role == "a":
    for i in 1 .. 3: discard dp.write(%*{"t": "dag-x", "n": i})
    randomize()
    var data = newString(200_000)
    for i in 0 ..< data.len: data[i] = char(rand(255))
    writeFile(dir / "blob.hash", dp.putBlob(data))
  let aKey = infos["a"]{"key"}.getStr
  while epochTime() - t0 < 150:
    dp.poll()
    if role == "c":
      if blob.len == 0 and fileExists(dir / "blob.hash"):
        blob = readFile(dir / "blob.hash")
        dp.wantBlob(blob)
      if dp.ledger.head(aKey) == 3 and gotBlob:
        writeFile(dir / "c.done", $(%*{"entries": dp.ledger.head(aKey),
                                       "size": getFileSize(dp.blobPath(blob)).int}))
    if fileExists(dir / "c.done"):
      dp.save()
      return 0
    sleep 10
  1

if paramCount() == 2: quit child(paramStr(1), paramStr(2))

var fails = 0
template check(name: string; cond: bool) =
  if cond: echo "ok   ", name
  else: echo "FAIL ", name; inc fails

let dir = getTempDir() / "wkb-dag-tox-procs-" & $getCurrentProcessId()
createDir(dir)
var ps: seq[Process]
for r in roles: ps.add startProcess(getAppFilename(), args = [r, dir], options = {poParentStreams})
var codes: seq[int]
for p in ps: codes.add p.waitForExit(timeout = 180_000)
check "the three peers finish (exit codes " & $codes & ")", codes == @[0, 0, 0]
let done = if fileExists(dir / "c.done"): parseFile(dir / "c.done") else: newJObject()
check "c holds a's three entries, through b", done{"entries"}.getInt == 3
check "and a's 200 kB file, through b", done{"size"}.getInt == 200_000
check "b kept a copy on the way", fileExists(dir / "b" / "blobs" / readFile(dir / "blob.hash"))
check "each saved its feeds", fileExists(dir / "c" / "feeds.jsonl")
removeDir(dir)
if fails > 0:
  echo $fails, " FAILURES"
  quit 1
echo "all ok"

## Three ledger peers over Tox on this machine, chained ana -- ben -- witness
## (ana and the witness are not friends): feeds cross two hops, a large
## entry spans many packets, a direct message reaches one key, a loose record
## travels on with delays, a fork proof spreads, and a request without a
## valid hello is ignored. No internet: the peers bootstrap from each other.
##   nim c -r --hints:off tests/test_tox.nim

import std/[json, os, strutils, tables, times]
import tuntox/tox
import wkbidentity, wkbfeeds, wkbdagtox

var fails = 0
template check(name: string; cond: bool) =
  if cond: echo "ok   ", name
  else: echo "FAIL ", name; inc fails

let dir = getTempDir() / "wkb-dag-tox-test-" & $getCurrentProcessId()
let ana = newIdentity("0000-0002-1825-0097")
let ben = newIdentity("0000-0002-1694-233X")
let wit = newIdentity("0000-0001-5109-3700")
let pa = newDagPeer(dir / "ana", ana)
let pb = newDagPeer(dir / "ben", ben)
let pw = newDagPeer(dir / "wit", wit)
let all = [pa, pb, pw]
for x in all:
  for y in all:
    if x != y: x.bootstrapFrom(y)

proc runUntil(limit: float; done: proc(): bool): bool =
  let t0 = epochTime()
  while epochTime() - t0 < limit:
    for p in all: p.poll()
    if done(): return true
    sleep 10
  false

pa.addFriend(pb.toxId)
pb.addFriend(pw.toxId)
check "the friends connect and know each other's ledger key",
  runUntil(90, proc(): bool = pa.connectedTo(ben.keyId) and pb.connectedTo(ana.keyId) and
                               pb.connectedTo(wit.keyId) and pw.connectedTo(ben.keyId))
check "ana and the witness are not friends", not pa.connectedTo(wit.keyId)

# feeds: ana writes; the witness gets it through ben
let first = pa.write(%*{"t": "dag-x", "text": "hello"})
let big = pa.write(%*{"t": "dag-x", "text": "x".repeat(20_000)}, cites = @[first.hashOf])
check "ana's feed reaches the witness through ben, a 20 kB entry included",
  runUntil(30, proc(): bool = pw.ledger.head(ana.keyId) == 2)
check "and arrives whole", pw.ledger.feeds[ana.keyId][1].body{"text"}.getStr.len == 20_000

# a direct message, for ben only
var got = ""
pb.onDirect = proc(fromKey: string; payload: JsonNode) =
  if fromKey == ana.keyId: got = payload{"text"}.getStr
check "a direct message goes to a friend by ledger key",
  pa.sendDirect(ben.keyId, %*{"text": "round 1, sealed"})
check "and arrives", runUntil(20, proc(): bool = got == "round 1, sealed")
check "no friend holds an unknown key", not pa.sendDirect(wit.keyId, %*{"text": "x"})

# a loose record: from ana, on to the witness, after delays
let review = %*{"t": "dag-review", "verdict": "accept", "ring": "..."}
let rh = pa.addLoose(review)
check "a loose record travels two hops",
  runUntil(30, proc(): bool = pw.ledger.loose.hasKey(rh))

# a fork proof spreads
var liar: Peer
let e1 = liar.write(ben, %*{"t": "dag-x", "text": "one"}, at = 1)
var twin = liar
let spendA = liar.write(ben, %*{"t": "dag-transfer", "text": "to sam"}, at = 2)
let spendB = twin.write(ben, %*{"t": "dag-transfer", "text": "to tom"}, at = 2)
discard pa.ledger.add(e1)
discard pa.ledger.add(spendA)
discard pa.ledger.add(spendB)        # ana sees the fork
discard pa.write(%*{"t": "dag-x", "text": "nudge"})
check "a fork proof reaches the witness",
  runUntil(30, proc(): bool = pw.ledger.forks.hasKey(ben.keyId))

# a stranger without a valid hello is ignored
let stranger = newTox()
for p in all: stranger.bootstrap("127.0.0.1", p.tox.udpPort, p.tox.dhtId)
discard stranger.friendAdd(pb.toxId, "wkb-dag-tox/1 " & wit.keyId & " " & "00".repeat(64))
let t0 = epochTime()
while epochTime() - t0 < 5:
  stranger.iterate()
  for p in all: p.poll()
  sleep 10
check "a request whose hello does not verify is ignored", pb.friendKeys.len == 2

# a valid hello from a key the peer does not accept (say, not declared)
let mallory = newIdentity("0000-0003-1415-9269")
let pm = newDagPeer(dir / "mallory", mallory)
for p in all: pm.bootstrapFrom(p)
pb.acceptKey = proc(k: string): bool = k != mallory.keyId
pm.addFriend(pb.toxId)
let t1 = epochTime()
while epochTime() - t1 < 8:
  pm.poll()
  for p in all: p.poll()
  sleep 10
check "a key the peer does not accept is turned away", mallory.keyId notin pb.friendKeys

for p in all: p.save()
check "the Tox identity is kept", fileExists(dir / "ana" / "tox.save")
let again = newDagPeer(dir / "wit", wit)
check "a restarted peer reads its feeds back, checked again",
  again.ledger.head(ana.keyId) == pw.ledger.head(ana.keyId) and again.ledger.loose.hasKey(rh) and
  again.ledger.forks.hasKey(ben.keyId)
check "and keeps its Tox ID", again.toxId == pw.toxId
removeDir(dir)

if fails > 0:
  echo $fails, " FAILURES"
  quit 1
echo "all ok"

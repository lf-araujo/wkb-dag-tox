## wkbnode -- a Cartouche's ledger peer, answering the archive's API on this machine.
##
## Cartouche talks to an archive over HTTP (`wkbarchiveclient`). The node
## answers the same API on 127.0.0.1, so Cartouche keeps its code, while
## behind it there is no server: records go into the user's own feed and
## travel over Tox (`wkbdagtox`), the order and finality come from the
## witnesses' checkpoints, mail goes straight to the recipient's node, and
## files are fetched from whichever peer holds them.
##
## What it answers comes from a view of the ledger: the final records
## (`finalItems`, `replayFinal`), then the records not final yet, in the
## order they were written. A record posted shows in the view at once, as
## with an archive; it is final once the witnesses have checkpointed it.
##
## A witness node (`--witness`) also writes checkpoints (with the state
## root), imports the works new papers cite from Crossref, and checks
## faucet claims and preprints against ORCID, writing the results
## (attestations) in its feed.
##
##   wkbnode --identity=KEYFILE --network=network.json [--dir=DIR] [--port=8470]
##           [--witness] [--orcid-api=URL] [--parent=PID]
##           [--bootstrap=HOST:PORT:DHTKEY ...] [--no-public] [--checkpoint-every=5]
##   wkbnode --init --dir=DIR [--identity=KEYFILE]   make the Tox identity, print its ID
##
## network.json: {"genesis": <genesis record>, "quorum": 2,
##                "witnesses": [{"key": "ed25519:…", "tox": "<Tox ID>"}, …]}
##
## API, besides the archive's (`wkbarchive`):
##   GET /tox      this node's Tox ID, ledger key, DHT key and UDP port
##   POST /quit    save and stop (Cartouche restarting it, say as a witness)
## /state adds "final" (final records), "unconfirmed" (not final yet),
## "peers" (friends connected), "witnessesOnline" / "witnesses", and
## "witness" (whether this node is one).
## GET /records gives the records the view applied (final ones first), so
## replaying them gives the node's ledger.

import std/[asynchttpserver, asyncdispatch, base64, json, os, parseopt, sequtils, sets,
            strutils, tables, times, uri, algorithm]
import wkbdag, wkbrecords, wkbidentity, wkbfeeds, wkbstate, wkbqueries, wkbchecks
import tuntox/tox, wkbdagtox

const
  defaultPort = 8470
  maxBodyBytes = 9 * 1024 * 1024
  blobWait = 100.0              ## seconds a GET /blobs waits for a file from peers
  mailRetry = 10.0              ## seconds between tries of undelivered mail
  defaultCheckpointEvery = 5.0  ## a witness checkpoints at most this often (seconds)
  recordsPerPage = 1000
  maxIdleCheckpoints = 6
  saveEvery = 30.0
  maxCites = 64

type
  Network* = object
    genesis*: JsonNode
    witnesses*: seq[string]     ## ledger keys
    witnessTox*: seq[string]    ## their Tox IDs, in the same order
    quorum*: int

  Mail = object
    to, id, body: string        ## body: the sealed message as posted

  Node = ref object
    peer: DagPeer
    id: Identity
    net: Network
    dir: string
    witness: bool               ## our key is in the current witness set: we checkpoint
    current: seq[string]        ## the witness set now (the network's, changed in place)
    changes: seq[WitnessChange]
    absent: seq[string]         ## current witnesses silent 7 days while the others went on
    witnessTox: Table[string, string]   ## witness key -> Tox ID (network.json, then changes)
    orcidApi: string
    fingerprint: string         ## what the view was built from
    final: seq[FinalItem]
    finalLedger, view: Ledger
    items: seq[FinalItem]       ## final, then unconfirmed, as the view applies them
    applied: seq[JsonNode]      ## the records the view applied, stamped (GET /records)
    logRoots: seq[string]       ## hash chain over `applied`, as an archive's log
    checkpointEvery: float
    total: int                  ## records held (entries but checkpoints, loose)
    attested: HashSet[string]   ## entries this node has attested (a witness)
    lastStep: float
    lastProgress: string        ## records held / final, at the last checkpoint
    idle: int                   ## checkpoints since that changed
    verbose: bool
    stopping: bool              ## POST /quit: save and stop
    unconfirmed: int
    seenHeads: Table[string, int]      ## for the cites of our next entry
    seenLoose: HashSet[string]
    outbox: seq[Mail]
    lastMail, lastCheckpoint, lastSave: float
    checking: HashSet[string]   ## DOIs and entries a witness is checking

proc note(msg: string) =
  echo now().format("yyyy-MM-dd HH:mm:ss"), "  ", msg

# -- the network --------------------------------------------------------------------------

proc loadNetwork*(path: string): Network =
  let j = parseJson(readFile(path))
  result.genesis = j["genesis"]
  result.quorum = j{"quorum"}.getInt(2)
  for w in j{"witnesses"}.getElems:
    result.witnesses.add w["key"].getStr
    result.witnessTox.add w{"tox"}.getStr

# -- the view -----------------------------------------------------------------------------

proc isCheckpointEntry(e: Entry): bool = e.body{"t"}.getStr == rkCheckpoint

proc fingerprintOf(n: Node): string =
  var parts: seq[string]
  for author in n.peer.ledger.feeds.keys: parts.add author & ":" & $n.peer.ledger.head(author)
  parts.sort
  parts.add "loose:" & $n.peer.ledger.loose.len
  parts.add "forks:" & $n.peer.ledger.forks.len
  parts.join(",")

proc followWitnesses(n: Node) =
  ## The witness set changed (or is first known): befriend every current
  ## witness, and witness ourselves exactly while our key is one of them.
  for i, w in n.net.witnesses:
    if n.net.witnessTox[i].len > 0: n.witnessTox[w] = n.net.witnessTox[i]
  for c in n.changes: n.witnessTox[c.inKey] = c.tox
  for w in n.current:
    let tox = n.witnessTox.getOrDefault(w)
    if w != n.id.keyId and tox.len > 0 and not n.peer.isFriend(tox): n.peer.addFriend(tox)
  let now = n.id.keyId in n.current
  if now != n.witness:
    n.witness = now
    note(if now: "our key is now one of the network's witnesses: witnessing"
         else: "our key is no longer one of the network's witnesses: stopped witnessing")

proc refresh(n: Node) =
  ## Rebuild the view if the feeds changed since it was built.
  let fp = n.fingerprintOf
  if fp == n.fingerprint: return
  n.fingerprint = fp
  let t0 = epochTime()
  defer:
    if n.verbose and epochTime() - t0 > 0.2:
      note "view rebuilt in " & formatFloat(epochTime() - t0, ffDecimal, 2) & " s (" &
           $n.final.len & " final, " & $n.unconfirmed & " unconfirmed)"
  let w = n.net.witnesses
  let q = n.net.quorum
  let fv = n.peer.ledger.finalView(w, q)
  n.final = fv.items
  n.absent = n.peer.ledger.absentWitnesses(fv)
  if fv.witnesses != n.current or fv.changes.len != n.changes.len:
    n.current = fv.witnesses
    n.changes = fv.changes
    n.followWitnesses()
  n.finalLedger = replayFinal(n.net.genesis, n.final, w, q).ledger
  var placed: HashSet[string]
  for it in n.final: placed.incl it.hash
  # the rest, in the order written: by clock, a feed's entries in sequence,
  # an entry after what it cites
  var rest: seq[Entry]
  n.total = n.peer.ledger.loose.len
  n.attested.clear
  for author in n.peer.ledger.feeds.keys:
    for e in n.peer.ledger.feeds[author]:
      if e.isCheckpointEntry: continue
      inc n.total
      if author == n.id.keyId and e.body{"t"}.getStr == rkAttest:
        n.attested.incl e.body{"entry"}.getStr
      if e.hashOf notin placed: rest.add e
  rest.sort(proc(a, b: Entry): int =
    result = cmp(a.at, b.at)
    if result == 0 and a.author == b.author: result = cmp(a.seq, b.seq)
    if result == 0: result = cmp(a.hashOf, b.hashOf))
  var pending: seq[FinalItem]
  var done: HashSet[string]
  var left = rest
  while left.len > 0:
    var pick = -1
    for i, e in left:
      var ok = e.seq == 1 or e.prev in placed or e.prev in done or
               not n.peer.ledger.index.hasKey(e.prev)
      for c in e.cites:
        if n.peer.ledger.index.hasKey(c) and c notin placed and c notin done:
          let (author, seq) = n.peer.ledger.index[c]
          if not n.peer.ledger.feeds[author][seq - 1].isCheckpointEntry: ok = false
      if ok: (pick = i; break)
    if pick < 0: pick = 0
    let e = left[pick]
    left.delete pick
    done.incl e.hashOf
    pending.add FinalItem(record: e.body, author: e.author, hash: e.hashOf, at: e.at,
                          witnesses: n.current)
  let clock = int64(epochTime())
  var looseHashes: seq[string]
  for h, _ in n.peer.ledger.loose:
    if h notin placed: looseHashes.add h
  looseHashes.sort
  for h in looseHashes:
    pending.add FinalItem(record: n.peer.ledger.loose[h], hash: h, at: clock, witnesses: n.current)
  n.unconfirmed = pending.len
  n.items = n.final & pending
  let (view, _, applied) = replayFinalLog(n.net.genesis, n.items, w, q)
  n.view = view
  n.applied = applied
  n.logRoots.setLen 0
  var root = emptyRoot
  for r in n.applied:
    root = nextRoot(root, $r)
    n.logRoots.add root

proc stateRootOf(n: Node): string = n.finalLedger.stateRoot

# -- writing --------------------------------------------------------------------------------

proc frontier(n: Node): seq[string] =
  ## What we have seen since our last entry: the new heads of other feeds and
  ## new loose records. Our entry comes after them in every peer's order.
  for author in n.peer.ledger.feeds.keys:
    let count = n.peer.ledger.head(author)
    if author == n.id.keyId or count == 0: continue
    if count > n.seenHeads.getOrDefault(author):
      result.add n.peer.ledger.feeds[author][^1].hashOf
      n.seenHeads[author] = count
  for h, _ in n.peer.ledger.loose:
    if h notin n.seenLoose:
      result.add h
      n.seenLoose.incl h
  if result.len > maxCites: result = result[^maxCites .. ^1]

proc writeOwn(n: Node; body: JsonNode): Entry =
  result = n.peer.write(body, n.frontier)
  n.refresh()

proc isAnonymous(record: JsonNode): bool =
  ## A review signed with a ring signature: it travels outside any feed.
  record{"t"}.getStr == rkReview and not record{"reviewer"}.getStr.isKeyId

proc payerOf(record: JsonNode): string =
  case record{"t"}.getStr
  of rkPaper, rkPreprint:
    let authors = record{"authors"}.getElems
    if authors.len > 0: authors[0].getStr else: ""
  of rkTransfer: record{"from"}.getStr
  of rkFaucet: record{"to"}.getStr
  else: ""

proc post(n: Node; record0: JsonNode): Future[tuple[code: HttpCode; answer: JsonNode]] {.async.} =
  ## A record from Cartouche: checked against the view as an archive would,
  ## then written in our feed (or let loose, for an anonymous review).
  var record = record0
  let t = record{"t"}.getStr
  if t == rkGenesis:
    if $record == $n.net.genesis:
      return (Http200, %*{"result": "genesis (this network's)"})
    return (Http422, %*{"error": "this node's network has another genesis"})
  if t == rkDeclaration and record{"key"}.getStr == n.id.keyId and
     record{"tox"}.getStr != n.peer.toxId:
    # our own declaration: with this Cartouche's Tox ID, so co-authors find it
    record = declarationRecord(n.id.declare(record{"issued"}.getStr, tox = n.peer.toxId))
  let payer = record.payerOf
  if payer.len > 0 and payer != n.id.keyId and payer != treasuryId:
    return (Http422, %*{"error": "spends the coins of " & payer &
                                 ": only that key's own Cartouche can post it"})
  n.refresh()
  if n.view.requireSignatures:
    let why = await n.view.orcidCheck(n.orcidApi, record)
    if why.len > 0: return (Http422, %*{"error": why})
  var l = n.view
  var trial = record.copy
  trial["at"] = %max(l.now, int64(epochTime()))
  var what, refusal = ""
  try: what = l.applyRecord(trial, first = false)
  except LedgerError, KeyError, ValueError: refusal = getCurrentExceptionMsg()
  if refusal.len > 0: return (Http422, %*{"error": refusal})
  if record.isAnonymous:
    discard n.peer.addLoose(record)
    n.refresh()
  else:
    discard n.writeOwn(record)
  note what
  return (Http200, %*{"index": n.items.len - 1, "root": n.stateRootOf, "result": what})

# -- mail -----------------------------------------------------------------------------------

proc mailDir(n: Node): string = n.dir / "mailbox"
proc outboxPath(n: Node): string = n.dir / "outbox.jsonl"
proc seenPath(n: Node): string = n.dir / "mail-seen.txt"

proc saveOutbox(n: Node) =
  var s = ""
  for m in n.outbox: s.add $(%*{"to": m.to, "id": m.id, "body": encode(m.body)}) & "\n"
  writeFile(n.outboxPath, s)

proc loadOutbox(n: Node) =
  if not fileExists(n.outboxPath): return
  for line in lines(n.outboxPath):
    if line.len == 0: continue
    try:
      let j = parseJson(line)
      n.outbox.add Mail(to: j["to"].getStr, id: j["id"].getStr, body: decode(j["body"].getStr))
    except CatchableError: discard

proc deliver(n: Node) =
  ## Send waiting mail to recipients we are connected to; befriend the others
  ## (their Tox ID is in their declaration).
  n.lastMail = epochTime()
  n.refresh()
  for m in n.outbox:
    if n.peer.connectedTo(m.to):
      discard n.peer.sendDirect(m.to, %*{"mail": encode(m.body), "id": m.id})
    else:
      let d = n.view.declarations.getOrDefault(m.to)
      if d.tox.len > 0 and not n.peer.isFriend(d.tox): n.peer.addFriend(d.tox)

proc received(n: Node; fromKey: string; payload: JsonNode) =
  if payload.hasKey("ack"):
    let id = payload["ack"].getStr
    var keep: seq[Mail]
    for m in n.outbox:
      if not (m.id == id and m.to == fromKey): keep.add m
    if keep.len != n.outbox.len:
      n.outbox = keep
      n.saveOutbox()
    return
  let id = payload{"id"}.getStr
  if id.len == 0 or not id.allCharsInSet(HexDigits + {'-'}) or id.len > 128: return
  var seen = if fileExists(n.seenPath): readFile(n.seenPath) else: ""
  if ("\n" & id & "\n") notin ("\n" & seen):
    let body = try: decode(payload{"mail"}.getStr) except ValueError: return
    createDir(n.mailDir)
    writeFile(n.mailDir / id, body)
    seen.add id & "\n"
    writeFile(n.seenPath, seen)
  discard n.peer.sendDirect(fromKey, %*{"ack": id})

# -- a witness's work -----------------------------------------------------------------------

proc importFor(n: Node; doi: string) {.async.} =
  let rec = await crossrefRecord(doi)
  n.refresh()
  if not rec.isNil and not n.view.genesisDoi.hasKey(doi):
    # citing nothing: the paper that cites the work goes after the import
    discard n.peer.write(rec)
    n.refresh()
    note "imported " & doi
  n.checking.excl "doi:" & doi

proc attestFor(n: Node; it: FinalItem) {.async.} =
  let why = await n.view.orcidCheck(n.orcidApi, it.record)
  discard n.peer.write(attestBody(it.hash, ok = why.len == 0, note = why), n.frontier & @[it.hash])
  n.refresh()
  note "attested " & it.record{"t"}.getStr & " " & it.hash[0 ..< 12] & ": " &
       (if why.len == 0: "ok" else: why)
  n.checking.excl "entry:" & it.hash

proc witnessStep(n: Node) =
  if epochTime() - n.lastStep < 0.25: return
  n.lastStep = epochTime()
  n.refresh()
  let attested = n.attested
  for it in n.items[n.final.len .. ^1]:
    let t = it.record{"t"}.getStr
    if t in [rkPaper, rkRevision, rkResubmission]:
      for doi in it.record.referenceDois:
        if not n.view.genesisDoi.hasKey(doi) and ("doi:" & doi) notin n.checking:
          n.checking.incl "doi:" & doi
          asyncCheck n.importFor(doi)
    if it.author.len > 0 and it.record.needsAttestation(n.view.requireSignatures) and
       it.hash notin attested and ("entry:" & it.hash) notin n.checking:
      n.checking.incl "entry:" & it.hash
      asyncCheck n.attestFor(it)
  if n.checking.len > 0 or epochTime() - n.lastCheckpoint < n.checkpointEvery: return
  # checkpoint while something is not final yet (new records, or ones that
  # wait for the other witnesses' checkpoints to settle)
  if n.final.len >= n.total: return
  # a few checkpoints without progress (no new records, none made final) and
  # the witness waits for something to change
  let progress = $n.total & "/" & $n.final.len
  if progress == n.lastProgress:
    inc n.idle
    if n.idle > maxIdleCheckpoints: return
  else:
    n.lastProgress = progress
    n.idle = 0
  n.lastCheckpoint = epochTime()
  discard n.peer.ledger.writeCheckpoint(n.id, n.net.witnesses, int64(epochTime()),
                                        n.net.genesis, n.net.quorum)
  n.peer.announce()
  n.refresh()

# -- HTTP -----------------------------------------------------------------------------------

proc queryParam(req: Request; name: string): string =
  for k, v in decodeQuery(req.url.query):
    if k == name: return v

proc jsonReply(req: Request; code: HttpCode; j: JsonNode) {.async.} =
  await req.respond(code, $j, newHttpHeaders({"Content-Type": "application/json"}))

proc errorReply(req: Request; code: HttpCode; msg: string) {.async.} =
  await req.jsonReply(code, %*{"error": msg})

proc safeName(s: string): bool =
  s.len in 1 .. 128 and s.allCharsInSet(HexDigits + {'-'})

proc handle(n: Node; req: Request) {.async.} =
  let parts = req.url.path.strip(chars = {'/'}).split('/')
  if n.verbose: note $req.reqMethod & " " & req.url.path
  try:
    n.refresh()
    case parts[0]
    of "tox":
      await req.jsonReply(Http200, %*{"id": n.peer.toxId, "key": n.id.keyId, "dht": n.peer.tox.dhtId,
                                      "port": int(n.peer.tox.udpPort)})
    of "state":
      var j = n.view.stateJson(n.final.len, n.stateRootOf)
      var online = 0
      for w in n.current:
        if w != n.id.keyId and n.peer.connectedTo(w): inc online
      j["final"] = %n.final.len
      j["unconfirmed"] = %n.unconfirmed
      j["peers"] = %n.peer.connectedCount
      j["witnessesOnline"] = %online
      j["witnesses"] = %n.current.len
      j["witness"] = %n.witness
      j["absentWitnesses"] = %n.absent.len
      j["outbox"] = %n.outbox.len
      var entries = n.peer.ledger.loose.len
      for author in n.peer.ledger.feeds.keys: entries += n.peer.ledger.head(author)
      j["entries"] = %entries
      await req.jsonReply(Http200, j)
    of "witnesses":
      # GET: the current set, who is absent, the changes so far.
      # POST {"out", "in", "tox", "reason"}: this witness writes the change
      # (two of three make it); a funder adds "fallback": true after 30 days
      # without a quorum (it cites the last counted checkpoint).
      if req.reqMethod == HttpGet:
        let fv = n.peer.ledger.finalView(n.net.witnesses, n.net.quorum)
        var ws = newJArray()
        for w in n.current:
          ws.add %*{"key": w, "tox": n.witnessTox.getOrDefault(w), "absent": w in n.absent,
                    "online": w == n.id.keyId or n.peer.connectedTo(w)}
        var cs = newJArray()
        for c in n.changes:
          cs.add %*{"out": c.outKey, "in": c.inKey, "tox": c.tox, "reason": c.reason,
                    "signers": c.signers, "byFunders": c.byFunders, "at": c.at}
        await req.jsonReply(Http200, %*{"witnesses": ws, "changes": cs, "quorum": n.net.quorum,
          "lastCheckpointAt": fv.lastAt, "me": n.id.keyId, "witness": n.witness})
        return
      if req.reqMethod != HttpPost:
        await req.errorReply(Http405, "GET or POST"); return
      let b = parseJson(req.body)
      let (o, i, tox) = (b{"out"}.getStr, b{"in"}.getStr, b{"tox"}.getStr)
      if o notin n.current:
        await req.errorReply(Http400, o & " is not a current witness"); return
      if i in n.current or not i.isKeyId or tox.len == 0:
        await req.errorReply(Http400, "the incoming witness needs a new key (ed25519:…) and its Tox ID"); return
      if b{"fallback"}.getBool:
        if n.id.keyId notin n.peer.ledger.funders:
          await req.errorReply(Http403, "only a funder may use the fallback"); return
        let fv = n.peer.ledger.finalView(n.net.witnesses, n.net.quorum)
        if int64(epochTime()) < fv.lastAt + fallbackAfter:
          await req.errorReply(Http409, "the witnesses checkpointed within the last 30 days: " &
                               "a quorum of them must write the change"); return
        let e = n.peer.write(witnessChangeBody(o, i, tox, b{"reason"}.getStr), @[fv.lastCheckpoint])
        n.refresh()
        await req.jsonReply(Http200, %*{"entry": e.hashOf, "fallback": true})
        return
      if not n.witness:
        await req.errorReply(Http403, "this node is not a current witness"); return
      let e = n.writeOwn(witnessChangeBody(o, i, tox, b{"reason"}.getStr))
      await req.jsonReply(Http200, %*{"entry": e.hashOf,
        "note": "final once a quorum of the witnesses have written the same change"})
    of "quit":
      if req.reqMethod != HttpPost: await req.jsonReply(Http405, %*{"error": "POST /quit"})
      else:
        n.stopping = true                   # the loop saves and stops
        await req.jsonReply(Http200, %*{"result": "stopping"})
    of "records":
      if req.reqMethod == HttpGet:
        # the records the view applied, in order: replaying them gives its ledger
        let sinceText = req.queryParam("since")
        let since = if sinceText.len == 0: 0 else: max(0, parseInt(sinceText))
        var recs = newJArray()
        for i in since ..< min(n.applied.len, since + recordsPerPage): recs.add n.applied[i]
        await req.jsonReply(Http200, %*{"since": since, "height": n.applied.len,
          "root": (if n.logRoots.len > 0: n.logRoots[^1] else: emptyRoot), "records": recs})
        return
      if req.reqMethod != HttpPost:
        await req.errorReply(Http405, "GET or POST"); return
      let (code, answer) = await n.post(parseJson(req.body))
      await req.jsonReply(code, answer)
    of "unconfirmed":
      var list = newJArray()
      for it in n.items[n.final.len .. ^1]:
        list.add %*{"t": it.record{"t"}.getStr, "author": it.author, "hash": it.hash, "at": it.at}
      await req.jsonReply(Http200, %*{"final": n.final.len, "unconfirmed": list})
    of "reviews":
      let pid = req.queryParam("paper")
      var reviews: seq[JsonNode]
      for it in n.items:
        if it.record.isReviewOf(pid): reviews.add it.record
      await req.jsonReply(Http200, n.view.reviewsJson(pid, reviews))
    of "lookup":
      let hit = n.view.lookupJson(req.queryParam("doi"), req.queryParam("dagid"))
      if hit.isNil: await req.errorReply(Http404, "not on the DAG")
      else: await req.jsonReply(Http200, hit)
    of "claimable": await req.jsonReply(Http200, n.view.claimableJson(req.queryParam("tag")))
    of "trust": await req.jsonReply(Http200, n.view.trustJson(req.queryParam("key")))
    of "keys": await req.jsonReply(Http200, n.view.keysJson(req.queryParam("orcid")))
    of "candidacies":
      let key = req.queryParam("key")
      if not key.isKeyId:
        await req.errorReply(Http400, "key must be a key id"); return
      await req.jsonReply(Http200, n.view.candidaciesJson(key, n.final.len, n.stateRootOf))
    of "blobs":
      if parts.len != 2 or not safeName(parts[1]):
        await req.errorReply(Http400, "blobs/<hash>"); return
      let h = parts[1]
      let path = n.peer.blobPath(h)
      case req.reqMethod
      of HttpHead:
        await req.respond(if fileExists(path): Http200 else: Http404, "")
      of HttpPut:
        if blake2b256(req.body) != h:
          await req.errorReply(Http422, "content does not match its hash"); return
        discard n.peer.putBlob(req.body)
        await req.jsonReply(Http200, %*{"hash": h})
      of HttpGet:
        if not fileExists(path):
          n.peer.wantBlob(h)
          let t0 = epochTime()
          while not fileExists(path) and epochTime() - t0 < blobWait:
            await sleepAsync(100)
        if not fileExists(path):
          await req.errorReply(Http404, "no peer online holds it yet"); return
        await req.respond(Http200, readFile(path),
          newHttpHeaders({"Content-Type": "application/octet-stream"}))
      else:
        await req.errorReply(Http405, "GET, HEAD or PUT")
    of "mailbox":
      if parts.len < 2 or not parts[1].isKeyId:
        await req.errorReply(Http400, "mailbox/<key id>"); return
      let key = parts[1]
      if parts.len == 2 and req.reqMethod == HttpPost:
        let id = $(epochTime() * 1000).int64 & "-" & blake2b256(req.body)[0 ..< 16]
        if key == n.id.keyId:
          createDir(n.mailDir)
          writeFile(n.mailDir / id, req.body)
        else:
          n.outbox.add Mail(to: key, id: id, body: req.body)
          n.saveOutbox()
          n.deliver()
        await req.jsonReply(Http200, %*{"id": id})
      elif key != n.id.keyId:
        await req.errorReply(Http403, "this node holds only its own key's mail")
      elif parts.len == 2 and req.reqMethod == HttpGet:
        var ids: seq[string]
        if dirExists(n.mailDir):
          for k, f in walkDir(n.mailDir):
            if k == pcFile: ids.add f.extractFilename
        await req.jsonReply(Http200, %*{"ids": ids})
      elif parts.len == 3 and safeName(parts[2]):
        let path = n.mailDir / parts[2]
        if not fileExists(path):
          await req.errorReply(Http404, "no such message"); return
        if req.reqMethod == HttpGet:
          await req.respond(Http200, readFile(path),
            newHttpHeaders({"Content-Type": "application/octet-stream"}))
        elif req.reqMethod == HttpDelete:
          let sig = req.headers.getOrDefault("X-Wkb-Signature")
          if not verify(key, "wkb-dag mailbox delete " & key & " " & parts[2], sig):
            await req.errorReply(Http403, "signature does not verify"); return
          removeFile(path)
          await req.jsonReply(Http200, %*{"deleted": parts[2]})
        else:
          await req.errorReply(Http405, "GET or DELETE")
      else:
        await req.errorReply(Http400, "mailbox/<key id>[/<id>]")
    else:
      await req.errorReply(Http404, "unknown path")
  except JsonParsingError, ValueError, KeyError:
    await req.errorReply(Http400, getCurrentExceptionMsg())
  except IOError, OSError:
    await req.errorReply(Http500, getCurrentExceptionMsg())

# -- running --------------------------------------------------------------------------------

proc alive(pid: int): bool =
  pid <= 0 or dirExists("/proc/" & $pid) or not dirExists("/proc/self")

proc saveAll(n: Node) =
  n.peer.save()
  n.lastSave = epochTime()

proc loop(n: Node; parent: int) {.async.} =
  while true:
    n.peer.poll()
    if n.witness: n.witnessStep()
    if n.outbox.len > 0 and epochTime() - n.lastMail > mailRetry: n.deliver()
    if epochTime() - n.lastSave > saveEvery: n.saveAll()
    if n.stopping:
      note "asked to stop; saving"
      n.saveAll()
      quit 0
    if not alive(parent):
      note "Cartouche has quit; saving and stopping"
      n.saveAll()
      quit 0
    await sleepAsync(n.peer.tox.iterationInterval.clamp(5, 50))

proc main() =
  var dir = getDataDir() / "wkb-node"
  var identityPath, networkPath = ""
  var port = defaultPort
  var witness = false
  var public = true
  var orcidApi = "https://pub.orcid.org/v3.0/"
  var parent = 0
  var bootstraps: seq[string]
  var init, verbose = false
  var every = defaultCheckpointEvery
  for kind, key, val in getopt():
    case key
    of "dir": dir = val
    of "identity": identityPath = val
    of "network": networkPath = val
    of "port": port = parseInt(val)
    of "witness": witness = true
    of "orcid-api": orcidApi = (if val.endsWith("/"): val else: val & "/")
    of "parent": parent = parseInt(val)
    of "bootstrap": bootstraps.add val
    of "no-public": public = false
    of "init": init = true
    of "verbose", "v": verbose = true
    of "checkpoint-every": every = parseFloat(val)
    of "help", "h":
      echo "wkbnode --identity=KEYFILE --network=network.json [--dir=DIR] [--port=8470] " &
           "[--witness] [--orcid-api=URL] [--parent=PID] [--bootstrap=HOST:PORT:DHTKEY] [--no-public]"
      quit 0
    else: quit "unknown option: " & key
  if init:
    # make the Tox identity (if new) and say what it is: a witness's Tox ID
    # goes into network.json before the network starts
    let id = if identityPath.len > 0: loadIdentity(identityPath) else: newIdentity("")
    let p = newDagPeer(dir, id)
    p.save()
    echo $(%*{"id": p.toxId, "key": id.keyId})
    quit 0
  if identityPath.len == 0 or networkPath.len == 0:
    quit "wkbnode needs --identity and --network"
  let id = loadIdentity(identityPath)
  let n = Node(id: id, net: loadNetwork(networkPath), dir: dir,
               orcidApi: orcidApi, checkpointEvery: every,
               verbose: verbose)
  n.peer = newDagPeer(dir, id)
  # the genesis funders: the witnesses' fallback (finalView reads them)
  n.peer.ledger.funders = n.net.genesis{"funders"}.getElems.mapIt(it.getStr)
  n.peer.ledger.funderQuorum = n.net.genesis{"funderQuorum"}.getInt
  n.peer.onDirect = proc(fromKey: string; payload: JsonNode) = n.received(fromKey, payload)
  for b in bootstraps:
    let p = b.split(':')
    if p.len == 3: n.peer.tox.bootstrap(p[0], uint16(parseInt(p[1])), p[2])
  if public: n.peer.bootstrapPublic()
  n.loadOutbox()
  n.refresh()            # finds the witness set, befriends it, and whether we are one
  if witness and not n.witness:
    note "this key is not (or no longer) one of the network's witnesses: running as an ordinary node"
  # we have seen what we held before this start
  for author in n.peer.ledger.feeds.keys: n.seenHeads[author] = n.peer.ledger.head(author)
  for h, _ in n.peer.ledger.loose: n.seenLoose.incl h
  note "node " & id.keyId & (if n.witness: " (witness)" else: "") & ", Tox " & n.peer.toxId
  note "on http://127.0.0.1:" & $port & ", " & $n.final.len & " final records"
  writeFile(dir / "port", $port & "\n")    # where a Cartouche finds a node already running
  asyncCheck n.loop(parent)
  let server = newAsyncHttpServer(maxBody = maxBodyBytes)
  proc cb(req: Request): Future[void] {.gcsafe.} =
    {.cast(gcsafe).}: result = n.handle(req)
  waitFor server.serve(Port(port), cb, "127.0.0.1")

when isMainModule:
  main()

## wkbdagtox.nim -- a ledger peer over Tox (docs/design.org).
##
## One Tox instance per Cartouche. Its friends are other peers: co-authors,
## the witnesses, a few others for gossip. A friend request carries a
## hello: the sender's ledger key and its signature over the sender's Tox
## public key, so a peer accepts only requests from someone who holds a
## ledger key, and knows which key is behind each Tox ID. (Whether the key is
## declared on the ledger is for the caller to check: a trimmed peer may not
## hold every declaration.)
##
## Messages are JSON, cut into Tox lossless packets of at most `chunkSize`
## bytes and put back together on arrival:
##   hello    {key, sig}           -- the hello again, once connected
##   heads    {heads, loose}       -- what this peer holds; the other sends
##                                    the entries it lacks, and loose records
##   entries  {entries}            -- feed entries, in order
##   loose    {records}            -- anonymous records, passed on after a
##                                    random delay, never back to the sender
##   fork     {a, b}               -- a fork proof
##   direct   {to, payload}        -- for one key only (co-author rounds,
##                                    already sealed to it)
##   want     {hash}               -- a file by content hash; a friend without
##                                    it asks its other friends, keeps a copy
##                                    and passes it on
##   piece    {hash, index, count, data}  -- part of a file (base64)
##
## The peer keeps its Tox identity, feeds, loose records and fork proofs in
## its state directory (`save`; read back and checked again on start), and
## files in `blobs/`.
## Every `syncEvery` seconds a peer sends its heads to each friend, so
## anything missed is fetched again.

import std/[base64, json, os, random, sets, strutils, tables, times]
import tuntox/[tox, bootstrap]
import wkbidentity, wkbrecords, wkbfeeds

const
  packetKind = 170'u8          ## our custom lossless packet id (160..191)
  headerSize = 9               ## kind, message id (4), chunk (2), chunks (2)
  chunkSize = 1300             ## payload per packet (a lossless packet: 1373)
  batchSize = 64               ## entries per `entries` message
  syncEvery* = 30.0            ## seconds between rounds of heads to every friend
  looseDelayMin = 0.5          ## seconds before a loose record goes on ...
  looseDelayMax = 6.0          ## ... at random in this range
  pieceSize = 48 * 1024        ## bytes of a file per `piece` message

type
  Friend = object
    toxKey: string             ## their Tox public key (64 hex chars)
    keyId: string              ## their ledger key, once their hello checks out
    connected: bool
    queue: seq[seq[byte]]      ## packets waiting to go
    sentLoose: HashSet[string]
    lastHeads: float

  Partial = object
    count: int
    chunks: Table[int, string]

  DagPeer* = ref object
    tox*: ToxInstance
    ledger*: Peer              ## the feeds this peer holds (wkbfeeds)
    id: Identity
    stateDir: string
    friends: Table[uint32, Friend]
    nextMsg: uint32
    partial: Table[(uint32, uint32), Partial]
    delayed: seq[tuple[due: float; friend: uint32; msg: JsonNode]]
    onDirect*: proc(fromKey: string; payload: JsonNode) {.closure.}
      ## a direct message for us arrived
    acceptKey*: proc(keyId: string): bool {.closure.}
      ## whether to take a friend with this ledger key (nil: anyone whose
      ## hello verifies); e.g. "is it declared on the ledger?"
    onBlob*: proc(hash: string) {.closure.}
      ## a file we wanted has arrived (in `blobPath`)
    wanted: HashSet[string]                       ## files we are fetching
    wantedBy: Table[string, HashSet[uint32]]      ## ... and for which friends
    pieces: Table[string, Table[int, string]]     ## parts received so far
    lastWant: float

proc helloText(toxKey: string): string = "wkb-dag-tox hello\ntox " & toxKey.toUpperAscii

proc hello(dp: DagPeer): tuple[key, sig: string] =
  (dp.id.keyId, dp.id.sign(helloText(dp.tox.publicKey)))

proc toxId*(dp: DagPeer): string = dp.tox.address

proc isFriend*(dp: DagPeer; toxId: string): bool =
  ## Whether the peer behind this Tox ID (or public key) is a friend already.
  let pk = toxId[0 ..< min(64, toxId.len)].toUpperAscii
  for _, f in dp.friends:
    if f.toxKey == pk: return true

proc connectedCount*(dp: DagPeer): int =
  for _, f in dp.friends:
    if f.connected and f.keyId.len > 0: inc result
proc keyId*(dp: DagPeer): string = dp.id.keyId

proc friendKeys*(dp: DagPeer): seq[string] =
  ## The ledger keys of the friends whose hello checked out.
  for _, f in dp.friends:
    if f.keyId.len > 0: result.add f.keyId

proc connectedTo*(dp: DagPeer; keyId: string): bool =
  for _, f in dp.friends:
    if f.keyId == keyId and f.connected: return true

# -- packets ------------------------------------------------------------------------------

proc flush(dp: DagPeer; n: uint32) =
  if not dp.friends.hasKey(n) or not dp.friends[n].connected: return
  var f = dp.friends[n]
  var sent = 0
  for p in f.queue:
    if not dp.tox.sendLosslessPacket(n, p): break     # the buffer is full: next poll
    inc sent
  if sent > 0: f.queue = f.queue[sent .. ^1]
  dp.friends[n] = f

proc send(dp: DagPeer; n: uint32; msg: JsonNode) =
  ## Cut a message into packets and queue them for friend `n`.
  if not dp.friends.hasKey(n): return
  let text = $msg
  let count = max(1, (text.len + chunkSize - 1) div chunkSize)
  let id = dp.nextMsg
  inc dp.nextMsg
  for i in 0 ..< count:
    let part = text[i * chunkSize ..< min(text.len, (i + 1) * chunkSize)]
    var p = newSeq[byte](headerSize + part.len)
    p[0] = packetKind
    for k in 0 .. 3: p[1 + k] = byte((id shr (8 * (3 - k))) and 0xff)
    p[5] = byte(i shr 8); p[6] = byte(i and 0xff)
    p[7] = byte(count shr 8); p[8] = byte(count and 0xff)
    if part.len > 0: copyMem(addr p[headerSize], unsafeAddr part[0], part.len)
    dp.friends[n].queue.add p
  dp.flush(n)

proc sendHeads(dp: DagPeer; n: uint32) =
  var hs = newJObject()
  for author, count in dp.ledger.heads: hs[author] = %count
  var ls: seq[string]
  for h, _ in dp.ledger.loose: ls.add h
  dp.send(n, %*{"t": "heads", "heads": hs, "loose": ls})
  dp.friends[n].lastHeads = epochTime()

proc broadcastHeads(dp: DagPeer; skip = high(uint32)) =
  for n, f in dp.friends:
    if f.connected and n != skip: dp.sendHeads(n)

proc announce*(dp: DagPeer) =
  ## Tell every friend what we hold now (after writing to the feeds directly).
  dp.broadcastHeads()

proc scheduleLoose(dp: DagPeer; hash: string; skip = high(uint32)) =
  ## Pass a loose record on to every friend but `except`, each after its own
  ## random delay, so a neighbour cannot tell where it started.
  let record = dp.ledger.loose[hash]
  for n, f in dp.friends:
    if n == skip or hash in f.sentLoose: continue
    dp.friends[n].sentLoose.incl hash
    dp.delayed.add (epochTime() + rand(looseDelayMin .. looseDelayMax), n,
                    %*{"t": "loose", "records": [record]})

# -- files ----------------------------------------------------------------------------------

proc blobPath*(dp: DagPeer; hash: string): string = dp.stateDir / "blobs" / hash

proc sendBlob(dp: DagPeer; n: uint32; hash: string) =
  let data = readFile(dp.blobPath(hash))
  let count = max(1, (data.len + pieceSize - 1) div pieceSize)
  for i in 0 ..< count:
    let part = data[i * pieceSize ..< min(data.len, (i + 1) * pieceSize)]
    dp.send(n, %*{"t": "piece", "hash": hash, "index": i, "count": count,
                  "data": encode(part)})

# -- handling messages ------------------------------------------------------------------------

proc handle(dp: DagPeer; n: uint32; msg: JsonNode) =
  if not dp.friends.hasKey(n): return
  case msg{"t"}.getStr
  of "hello":
    let key = msg{"key"}.getStr
    if verify(key, helloText(dp.friends[n].toxKey), msg{"sig"}.getStr):
      if not dp.acceptKey.isNil and not dp.acceptKey(key):
        try: dp.tox.friendDelete(n)
        except ToxError: discard
        dp.friends.del n
        return
      dp.friends[n].keyId = key
  of "heads":
    var theirs: Table[string, int]
    for author, count in msg{"heads"}.getFields: theirs[author] = count.getInt
    # they hold entries we lack: tell them what we hold, and they send them
    var behind = false
    for author, count in theirs:
      if count > dp.ledger.head(author) and not dp.ledger.forks.hasKey(author): behind = true
    var batch: seq[JsonNode]
    for e in dp.ledger.entriesAfter(theirs):
      batch.add e.toJson
      if batch.len == batchSize:
        dp.send(n, %*{"t": "entries", "entries": batch})
        batch.setLen 0
    if batch.len > 0: dp.send(n, %*{"t": "entries", "entries": batch})
    for _, f in dp.ledger.forks: dp.send(n, %*{"t": "fork", "a": f.a.toJson, "b": f.b.toJson})
    var theirLoose: HashSet[string]
    for h in msg{"loose"}.getElems: theirLoose.incl h.getStr
    for h, _ in dp.ledger.loose:
      if h in theirLoose: dp.friends[n].sentLoose.incl h
      elif h notin dp.friends[n].sentLoose:
        dp.friends[n].sentLoose.incl h
        dp.delayed.add (epochTime() + rand(looseDelayMin .. looseDelayMax), n,
                        %*{"t": "loose", "records": [dp.ledger.loose[h]]})
    if behind: dp.sendHeads(n)
  of "entries":
    var added = 0
    for j in msg{"entries"}.getElems:
      if dp.ledger.add(j.entryOf, now = int64(epochTime())) == arAdded: inc added
    if added > 0: dp.broadcastHeads(skip = n)       # others pull what is new
  of "loose":
    for r in msg{"records"}.getElems:
      let h = r.looseHash
      dp.friends[n].sentLoose.incl h                  # never back to the sender
      if not dp.ledger.loose.hasKey(h):
        discard dp.ledger.addLoose(r)
        dp.scheduleLoose(h, skip = n)
  of "fork":
    let f = msg.forkOf
    let known = dp.ledger.forks.hasKey(f.a.author)
    if dp.ledger.addFork(f) and not known:
      for m, g in dp.friends:
        if m != n and g.connected: dp.send(m, msg)
  of "direct":
    if msg{"to"}.getStr == dp.id.keyId and not dp.onDirect.isNil:
      dp.onDirect(dp.friends[n].keyId, msg{"payload"})
  of "want":
    let h = msg{"hash"}.getStr
    if h.len != 64 or not h.allCharsInSet(HexDigits): return
    if fileExists(dp.blobPath(h)): dp.sendBlob(n, h)
    else:
      dp.wantedBy.mgetOrPut(h, initHashSet[uint32]()).incl n
      if h notin dp.wanted:                          # fetch it for them, keep a copy
        dp.wanted.incl h
        for m, f in dp.friends:
          if m != n and f.connected: dp.send(m, %*{"t": "want", "hash": h})
  of "piece":
    let h = msg{"hash"}.getStr
    if h notin dp.wanted: return
    let count = msg{"count"}.getInt
    var got = dp.pieces.getOrDefault(h)
    try: got[msg{"index"}.getInt] = decode(msg{"data"}.getStr)
    except ValueError: return
    dp.pieces[h] = got
    if got.len < count: return
    var data = ""
    for i in 0 ..< count: data.add got.getOrDefault(i)
    dp.pieces.del h
    if blake2b256(data) != h: return                 # wrong or damaged: ask again later
    createDir(dp.stateDir / "blobs")
    writeFile(dp.blobPath(h), data)
    dp.wanted.excl h
    for m in dp.wantedBy.getOrDefault(h): dp.sendBlob(m, h)
    dp.wantedBy.del h
    if not dp.onBlob.isNil: dp.onBlob(h)
  else: discard

proc receive(dp: DagPeer; n: uint32; data: seq[byte]) =
  if data.len < headerSize or data[0] != packetKind: return
  var id = 0'u32
  for k in 0 .. 3: id = (id shl 8) or uint32(data[1 + k])
  let i = (int(data[5]) shl 8) or int(data[6])
  let count = (int(data[7]) shl 8) or int(data[8])
  var part = newString(data.len - headerSize)
  if part.len > 0: copyMem(addr part[0], unsafeAddr data[headerSize], part.len)
  var pa = dp.partial.getOrDefault((n, id))
  pa.count = count
  pa.chunks[i] = part
  if pa.chunks.len < count:
    dp.partial[(n, id)] = pa
    return
  dp.partial.del (n, id)
  var text = ""
  for k in 0 ..< count: text.add pa.chunks.getOrDefault(k)
  try: dp.handle(n, parseJson(text))
  except JsonParsingError, KeyError, ValueError: discard

# -- the peer -------------------------------------------------------------------------------

proc load(dp: DagPeer)

proc newDagPeer*(stateDir: string; id: Identity): DagPeer =
  ## A peer with the Tox identity kept in `stateDir` (made on first use).
  createDir(stateDir)
  let save = stateDir / "tox.save"
  var data: seq[byte]
  if fileExists(save):
    let s = readFile(save)
    data = newSeq[byte](s.len)
    if s.len > 0: copyMem(addr data[0], unsafeAddr s[0], s.len)
  let dp = DagPeer(tox: newTox(data), id: id, stateDir: stateDir)
  dp.tox.onFriendRequest = proc(pk, message: string) {.gcsafe.} =
    {.cast(gcsafe).}:
      let parts = message.split(' ')
      if parts.len == 3 and parts[0] == "wkb-dag-tox/1" and
         verify(parts[1], helloText(pk), parts[2]) and
         (dp.acceptKey.isNil or dp.acceptKey(parts[1])):
        try:
          let n = dp.tox.friendAddNoRequest(pk)
          dp.friends[n] = Friend(toxKey: pk.toUpperAscii, keyId: parts[1])
        except ToxError: discard
  dp.tox.onFriendConnection = proc(n: uint32; connected: bool) {.gcsafe.} =
    {.cast(gcsafe).}:
      if not dp.friends.hasKey(n): return
      dp.friends[n].connected = connected
      if connected:
        let (key, sig) = dp.hello
        dp.send(n, %*{"t": "hello", "key": key, "sig": sig})
        dp.sendHeads(n)
  dp.tox.onLosslessPacket = proc(n: uint32; data: seq[byte]) {.gcsafe.} =
    {.cast(gcsafe).}: dp.receive(n, data)
  for n in dp.tox.friends:                # friends kept in tox.save
    try: dp.friends[n] = Friend(toxKey: dp.tox.friendPublicKey(n))
    except ToxError: discard
  dp.load()
  dp

proc save*(dp: DagPeer) =
  ## Keep the Tox identity (and its friends), the feeds, loose records and
  ## fork proofs for the next start.
  let d = dp.tox.savedata
  var s = newString(d.len)
  if d.len > 0: copyMem(addr s[0], unsafeAddr d[0], d.len)
  writeFile(dp.stateDir / "tox.save", s)
  var feeds, loose, forks = ""
  for _, f in dp.ledger.feeds:
    for e in f: feeds.add $e.toJson & "\n"
  for _, r in dp.ledger.loose: loose.add $r & "\n"
  for _, f in dp.ledger.forks: forks.add $f.toJson & "\n"
  writeFile(dp.stateDir / "feeds.jsonl", feeds)
  writeFile(dp.stateDir / "loose.jsonl", loose)
  writeFile(dp.stateDir / "forks.jsonl", forks)

proc load(dp: DagPeer) =
  ## What `save` kept, checked again as if it came from a peer.
  for (name, kind) in [("forks.jsonl", 0), ("feeds.jsonl", 1), ("loose.jsonl", 2)]:
    let path = dp.stateDir / name
    if not fileExists(path): continue
    for line in lines(path):
      if line.len == 0: continue
      try:
        let j = parseJson(line)
        case kind
        of 0: discard dp.ledger.addFork(j.forkOf)
        of 1: discard dp.ledger.add(j.entryOf)
        else: discard dp.ledger.addLoose(j)
      except JsonParsingError, KeyError, ValueError: discard

proc bootstrapPublic*(dp: DagPeer) =
  ## Join the Tox network through its public bootstrap nodes.
  bootstrapInto(dp.tox)

proc bootstrapFrom*(dp, other: DagPeer; host = "127.0.0.1") =
  ## Join through another peer directly (a LAN, or peers on one machine).
  dp.tox.bootstrap(host, other.tox.udpPort, other.tox.dhtId)

proc addFriend*(dp: DagPeer; toxId: string) =
  ## Ask the peer behind `toxId` to be friends, with our hello.
  let (key, sig) = dp.hello
  try:
    let n = dp.tox.friendAdd(toxId, "wkb-dag-tox/1 " & key & " " & sig)
    dp.friends[n] = Friend(toxKey: toxId[0 ..< 64].toUpperAscii)
  except ToxError: discard            # already a friend, or a bad ID

proc write*(dp: DagPeer; body: JsonNode; cites: seq[string] = @[];
            at = int64(epochTime())): Entry =
  ## Append to our own feed and tell our friends.
  result = dp.ledger.write(dp.id, body, at, cites)
  dp.broadcastHeads()

proc addLoose*(dp: DagPeer; record: JsonNode): string =
  ## Put an anonymous record into the network: it goes to our friends after
  ## random delays, and on from them the same way.
  result = dp.ledger.addLoose(record)
  dp.scheduleLoose(result)

proc sendDirect*(dp: DagPeer; keyId: string; payload: JsonNode): bool =
  ## A message for one key (a friend of ours); false if no friend has it.
  for n, f in dp.friends:
    if f.keyId == keyId:
      dp.send(n, %*{"t": "direct", "to": keyId, "payload": payload})
      return true

proc putBlob*(dp: DagPeer; data: string): string =
  ## Keep a file to offer to peers; returns its address (content hash).
  result = blake2b256(data)
  createDir(dp.stateDir / "blobs")
  writeFile(dp.blobPath(result), data)

proc wantBlob*(dp: DagPeer; hash: string) =
  ## Fetch a file by its address from our friends (and theirs); `onBlob`
  ## says when it is here. Asked again every `syncEvery` until it comes.
  if fileExists(dp.blobPath(hash)):
    if not dp.onBlob.isNil: dp.onBlob(hash)
    return
  dp.wanted.incl hash
  for n, f in dp.friends:
    if f.connected: dp.send(n, %*{"t": "want", "hash": hash})

proc poll*(dp: DagPeer) =
  ## One step: Tox, delayed loose records, periodic heads and wants, queued
  ## packets.
  dp.tox.iterate()
  let now = epochTime()
  if dp.wanted.len > 0 and now - dp.lastWant > syncEvery:
    dp.lastWant = now
    for h in dp.wanted:
      for n, f in dp.friends:
        if f.connected: dp.send(n, %*{"t": "want", "hash": h})
  var keep: typeof(dp.delayed)
  for d in dp.delayed:
    if d.due <= now and dp.friends.hasKey(d.friend) and dp.friends[d.friend].connected:
      dp.send(d.friend, d.msg)
    else: keep.add d
  dp.delayed = keep
  for n, f in dp.friends:
    if f.connected and now - f.lastHeads > syncEvery: dp.sendHeads(n)
  for n, _ in dp.friends: dp.flush(n)

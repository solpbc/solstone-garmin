# SLV3 Wire & Storage Protocol

`solstone` transfers voice audio from the watch to the paired phone over
Garmin Connect IQ's `Communications.transmit()` channel using a compact,
strictly half-duplex binary framing protocol (`SLV3`), with 24-byte
local link-status frames (`SLVS`). Glow has its own messages (`SLG1`, § 5).

## 1. Design Constraints

- **Universal 8 KiB slab quantum:** Once the staged mono 16 kHz Ogg Opus payload
  reaches `>= 8,192 B` (chunk-aligned to ~9.05 KB average), the slab goes out
  with a 28-byte big-endian header when the next chunk arrives. The newest chunk
  therefore always stays staged, so `FLAG_SEG_END` always has audio to travel
  with and every segment ends in exactly one closing slab; segment-end (`FLAG_SEG_END`) and shutdown
  or interruption tail slabs (`FLAG_SEG_PARTIAL`) may be shorter. This fits
  inside the 64 KB background `ServiceDelegate` memory budget (accounting for
  2-3x transient serialization overhead) while keeping framing overhead low
  enough to transfer faster than real-time 16 kHz Opus audio.
- **Lock-free single-writer `Application.Storage` ring:**
  - Data slots use integer keys `0..959` (`RING_CAP = 960`, ~8.7 MB ceiling,
    ~10.1 MB with glow's slots in § 6, below Connect IQ's 10 MiB (10.5 MB) storage
    limit, holding over half an hour of 16 kHz Opus audio when away from the phone).
  - Key `-1` (`K_FG_META`, foreground sole writer):
    `[headSeq, fgAckedSeq, fgActive, modeId, segId, segEpoch, hbEpoch]`.
  - Key `-2` (`K_BG_META`, background sole writer):
    `[bgAckedSeq, lastSentSeq, wakeCount, lastWakeEpoch, lastErr]`.
  - Key `-3` (`K_HEALTH`):
    `[batStartPct, segsDone, stWriteMaxMs, writeCount, isStalled, modeId]`.
  - Key `-4` (`K_FACE`, foreground sole writer, updated on state transitions only):
    `[phase, reason, lastEnd, startEpochOrZero]`.
  - Key `-5` (`K_SESSION_META`, foreground sole writer):
    `[lastEndReason, lastEndEpoch, phoneProtoVer, phoneEverAcked, lastPhoneAckEpoch, tzLat100, tzLon100]`.
  - Effective confirmed acknowledgement across both VMs is
    `max(fgAckedSeq, bgAckedSeq)`. A `bgAckedSeq` at or above `headSeq` belongs
    to an older numbering and confirms nothing. The foreground resets it before
    it writes another slab.
- **The slots are the truth, the cursor is a hint:** A slab is written before
  `K_FG_META`, so an exit between the two leaves slabs past the saved head. On
  launch the foreground reads on from the saved head until a slot does not hold
  the next sequence. If `K_FG_META` is missing, short, malformed, unreadable or
  all zeros, it rebuilds `headSeq` and `fgAckedSeq` from the one unbroken run in
  the slots, and slabs the phone already has may be sent again. The rebuilt head
  is exact, or `0` for an empty ring: the phone treats `0` as a restart. Long
  runs are read in slices on the master timer.
- **Unreadable is not empty:** If a slot that decides the head cannot be read or
  holds a damaged slab, the watch holds: it writes and clears nothing, does not
  start a session, and tries again every 5 s and at each start press.
- **Room to close:** A clip stops taking audio at 958 waiting slabs. The last two
  slots are kept for its closing slabs. A closing slab that `Storage` refuses
  stays in RAM with its last chunk and its flags, is tried again every 5 s and
  when the app closes, and goes out before any newer clip.
- **Zero-gap empty-window compaction:** Per-slab `Storage.deleteValue()` leaves
  tombstones that trigger multi-second synchronous compaction pauses on flash.
  Instead, after 120 slabs of recordings and glow (~1.05 MB, every ~5 minutes),
  and only while no glow is open or waiting (§ 6), the watch drains its
  pending burst to `0` and calls `Storage.clearValues()` inside the ~2.5-second
  inter-slab window while audio continues uninterrupted in the 32-slot RAM ring,
  rewriting metadata keys immediately. Undelivered slabs are never cleared or
  overwritten.

## 2. `SLV3` Audio Slab Header (28 Bytes, Big-Endian)

| Offset | Size | Type | Field | Description |
|---|---:|---|---|---|
| `0..3` | 4 | ASCII | `magic` | `"SLV3"` (`0x53 0x4C 0x56 0x33`) |
| `4` | 1 | `uint8` | `protoVer` | Protocol version (`1`) |
| `5` | 1 | `uint8` | `flags` | `b0=SEG_START`, `b1=SEG_END`, `b2=ACK_REQ`, `b3=MORE_PENDING`, `b4=BG_ORIGIN`, `b5=SEG_PARTIAL` |
| `6..7` | 2 | `uint16` | `segId` | Monotonic segment counter persisted across restarts |
| `8..11` | 4 | `uint32` | `seq` | Monotonic global slab sequence (idempotency and oldest-first ordering key) |
| `12..15` | 4 | `uint32` | `segEpoch` | Watch UTC epoch seconds at segment start |
| `16..17` | 2 | `int16` | `tzOffsetMin` | Watch local UTC offset in signed minutes at segment start |
| `18..21` | 4 | `uint32` | `relMs` | Milliseconds elapsed since segment start (clamped to delivered audio duration, max 297,000 ms, when delivered audio falls behind wall time and sets `FLAG_SEG_PARTIAL`) |
| `22` | 1 | `uint8` | `rateKhz` | Sample rate in kHz (`16` or `8`) |
| `23` | 1 | `uint8` | `madeWith` | `2` if no other slab was waiting when this one was made, `1` if any was, `0` from watch apps up to 1.2.2. Never changes after that |
| `24..25` | 2 | `uint16` | `payloadLen` | Exact Ogg Opus payload byte count following byte 27 |
| `26..27` | 2 | `uint16` | `tag16` | 16-bit sampled integrity tag over payload bytes |

### `tag16` Algorithm

Samples up to 16 evenly spaced bytes across `payload[0..payloadLen-1]` in
constant time:

```text
h = len & 0xFFFF
if len > 0:
  samples = min(len, 16)
  for k in 0 .. samples-1:
    idx = 0 if samples == 1 else (k * (len - 1)) / (samples - 1)
    b = payload[idx] & 0xFF
    h = ((h * 33) + b + k) & 0xFFFF
return h
```

Test vector: `fastTag16([0x4F, 0x67, 0x67, 0x53, 0x00, 0x02, 0xAB, 0xCD]) == 13358`.

## 3. Strict Half-Duplex Burst-and-ACK Flow

Connect IQ Bluetooth messaging can freeze if watch and phone transmit
simultaneously. Watch and phone therefore alternate strictly:

1. **Watch turn:** Sends up to `K = 8` slabs (`~64-72 KB`), strictly one
   `Communications.transmit(slab, {}, new Listener(weakRef, gen))` in flight at
   a time. Sets `FLAG_ACK_REQ` on the final slab of the burst and enters
   `TX_WAIT_ACK` without sending further messages.
2. **Phone turn:** Validates `"SLV3"` magic, `protoVer`, and `tag16`, writes
   each slab durably to disk by `seq` before acknowledging, and sends
   **nothing** while `FLAG_ACK_REQ` is clear. Only when `FLAG_ACK_REQ` is set
   does the phone send one cumulative acknowledgement
   (`{"a": lastContiguousSeq, "v": 1}` with an optional `"z": [lat100, lon100]`
   system-timezone reference point for the watch sun arc; zero location APIs).
3. **Background drain (`FLAG_BG_ORIGIN`):** When the foreground app exits with
   waiting slabs, `VoiceBgService` wakes on 5-minute temporal events or phone
   wake messages (`onPhoneAppMessage`), drains up to 24 slabs or 22 seconds
   (~180 KB) via callback chaining (zero timers), stamps `FLAG_BG_ORIGIN` on
   each slab and adds `FLAG_ACK_REQ` (plus `FLAG_MORE_PENDING` if more slabs
   wait) on the final slab of the wake, and calls `Background.exit()`. When
   both `FLAG_BG_ORIGIN` and `FLAG_ACK_REQ` are set, the companion waits 2.5
   seconds for the background VM to exit before sending
   `{"a": lastContiguousSeq, "v": 1}` as the next wake doorbell.

### Starting on a phone that has no memory of the watch

An acknowledgement lets the watch go of every slab up to it, so a phone may
only count slabs it has or slabs an earlier phone confirmed. The watch says
which those are:

- **The first-unconfirmed mark:** `FLAG_MORE_PENDING` without `FLAG_ACK_REQ`.
  Both senders set it on the first slab after the last confirmed one, unless
  that slab ends its burst or wake. No earlier version sends the pair.
- **`madeWith = 2`:** The slab was made with nothing waiting, so it was the
  first unconfirmed one. This covers a short clip sent on its own.

Either one tells the phone that every slab before this one is confirmed and
won't come again, so it starts there, or moves on to there if it was away. A
slab with `madeWith = 1` and no mark tells it nothing: the phone keeps the slab
and doesn't answer until a slab says where to start. If the first unconfirmed
slab can't be read, none does, and the watch keeps them all.

A slab with `madeWith = 0` comes from a watch app that can't say. There the
phone has to guess: an unanswered watch goes back to its first unconfirmed slab.

## 4. `SLVS` Local Link-Status Frame (24 Bytes, Big-Endian)

Emitted in foreground on app open, 5-minute segment boundaries, and session
stop inside the same half-duplex channel (strictly local watch-to-phone link
status, zero internet calls). When `pendingSlabs == 0` (idle channel), the
phone companion replies with `{"a": -1, "v": 1, "z": [lat100, lon100]}` so
opening the watch app links both sides and seeds the watch sun arc without a
manual setup tap:

| Offset | Size | Field |
|---|---:|---|
| `0..3` | 4 | Magic `"SLVS"` (`0x53 0x4C 0x56 0x53`) |
| `4` | 1 | `protoVer` (`uint8`, `1`) |
| `5` | 1 | `batPct` (`0..100`) |
| `6..7` | 2 | `segId` (`uint16`) |
| `8..9` | 2 | `freeKb` (`uint16`, watch free heap in KiB) |
| `10..11` | 2 | `stWriteMaxMs` (`uint16`, max `Storage.setValue` duration in ms) |
| `12..13` | 2 | `droppedChunks` (`uint16`) |
| `14..15` | 2 | `bgWakeCount` (`uint16`) |
| `16..17` | 2 | `resetCount` (`uint16`, empty-window compaction count) |
| `18..19` | 2 | `txErrs` (`uint16`) |
| `20..21` | 2 | `pendingSlabs` (`uint16`) |
| `22` | 1 | `statusFlags` (`b0=charging`, `b1=stalled`, `b2=storageFull`, `b3=liveAudio`, `b4=interrupted`) |
| `23` | 1 | `lastEndReason` (`0=none`, `1=user`, `2=full`, `3=micDenied`, `4=micError`, `5=unexpected`) |

## 5. `SLG1` Glow Messages (Big-Endian)

A glow is voice, tapped notes, or both, and it goes into your journal. The
watch keeps it as one or more windows, each a list of items with an end record.
It has its own store, its own messages and its own answers, and never moves the
recording cursor. One message is one part of one item: an 82-byte header, then
the payload.

| Offset | Size | Field |
|---|---:|---|
| `0..3` | 4 | Magic `"SLG1"` (`0x53 0x4C 0x47 0x31`) |
| `4` | 1 | Version (`1`) |
| `5` | 1 | Flags: `4` answer wanted, `16` from the background, `64` continues the voice before it |
| `6` | 1 | Kind: `1` voice, `2` note, `3` end record, `4` hello, `5` words wanted |
| `7` | 1 | `0` |
| `8..23` | 16 | Session id |
| `24..39` | 16 | Window id |
| `40..55` | 16 | Item id |
| `56..63` | 8 | When the window opened, ms since 1970 |
| `64..65` | 2 | UTC offset then, signed minutes |
| `66..67` | 2 | Part, from 0 |
| `68..69` | 2 | Parts |
| `70..73` | 4 | Where the item starts in the window, ms |
| `74..77` | 4 | Item length. Voice: ms from this start to the next clip's start, or to the stop. Otherwise `0` |
| `78..79` | 2 | Payload length |
| `80..81` | 2 | `tag16` of the payload |

- Every id is a UUIDv4, except in kinds `4` and `5`, where all three are `0`. An
  item's id is its window's with the last 16 bits XORed with the item's place in
  the window, from 1. So the newest slab alone says which items a window has.
- The joined parts of a voice item are one Ogg Opus file. A note is JSON. The
  end record is `{"items":[id…],"duration":ms}`, with the items in the order
  they happened. Its duration is the last item's start plus its length. In a
  glow of several windows it is at least 3,000, because the journal takes no
  shorter window of voice alone. An end record made at launch has the plain sum.
- On a resend, only flags `4` and `16` may differ.
- A damaged slab goes as an empty part. An item with nothing else in it goes as
  an empty note, and the phone sets it aside. A damaged end record is made again.
- Up to 8 parts, or 8 items of one part, go in one burst, with an answer wanted
  on the last. A background wake sends up to 24 parts of one item. A pause of
  2 s, doubling up to 5 minutes, follows a burst with no answer or no progress,
  and then one message goes at a time until something gets through.

The phone answers only when asked, with a dictionary that has no `"a"`. That is
how the watch tells it from an answer about recordings.

- `"g": [[item id, next part wanted, done]…]`. *Done* is `1` once the item is
  safe on the phone. Only then may the watch write over its slots.
- `"c": [glow, voice, scene, pairing id, words revision]`: what the watch may
  offer. *Scene* is `garden`; any other value means stars. With no journal paired,
  the first two are `0` and the pairing id is empty. It is left out while the phone
  doesn't know its pairing yet, and one with the wrong types is ignored.
- `"w": [revision, piece, pieces, [[word, kind]…]]`: the answer to words wanted,
  which are the ones the journal picked for glow: people, places, projects and
  things. The piece wanted, from 0, is in *Part*. The watch asks only while
  neither a glow nor a voice session is open, and starts again if the revision
  changes on the way. A word has 1 to 48 characters, no control characters, and
  no space at either end. The watch keeps up to 256 words, or 16,000 bytes.

Glow and recordings take turns, one burst each. While the answer to a status
frame is due, glow waits, for up to 6 s. As with recordings, the phone waits 2.5
seconds before it answers a message from the background.

## 6. Glow Slots

160 slots hold the messages themselves, in order. Four fields are finished when
a slab is sent. Flags `4` and `16` are set then. Byte 7 holds the lap, which is
how many times the slots have been gone round. The parts (`68..69`) and the item
length (`74..77`) are the item's own only on its closing slab. The newest slab
is the last one that holds the lap expected in its slot, so no head is saved.

| Key | Written by | Value |
|---|---|---|
| `2000..2159` | foreground | One message each |
| `-10` | foreground | `[numbering, start, tail, openEpochOrZero]` |
| `-11` | background | `[numbering, tail, next part, last sent (1 recordings, 2 glow), no answer yet, epoch]` |
| `-12` | foreground | `[glow, voice, scene, pairing id, words revision, day]` |
| `-13` | foreground | `[opens in voice, cards seen, pairing id, words revision]` |
| `-14` | foreground | The last 8 notes: `[[text, [id…], kind, word]…]` |
| `-15` | foreground | The journal's words for glow: `[[word, kind]…]` |

- *Numbering* is random. It is new when the slots start again from nothing, and
  when `-10` can't be used and the run is found from the slots. The foreground
  takes the background's tail only when the numbering is its own.
- A slot is written over only once the **saved** tail is past it.
- A slot that can't be read stays, and is tried again. A slab that Storage
  refuses is tried again too, and nothing later is stored before it.
- At launch an item without a closing slab ends at its last one. A window
  without an end record gets it then.
- `-13..-15` belong to the journal with the pairing id in `-13`. When the phone
  names another id, or none, `-14` and `-15` are emptied first and `-13` is
  written last, so a watch that stops halfway does it again. *Cards seen* is `1`
  for the one about notes and `2` for the ones about voice.

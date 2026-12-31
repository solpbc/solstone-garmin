// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Toybox.Application;
import Toybox.Application.Storage;
import Toybox.Lang;
import Toybox.System;
import Toybox.Time;

// Foreground-only SPSC Storage ring writer with compaction-stall defense (OVERWRITE_AND_RESET).
//
// Nothing the phone has not confirmed is overwritten or cleared. Slabs carry their own sequence, so
// the head and ack cursors can be rebuilt from the slots when K_FG_META is behind, blank or unusable.
class VoiceStorageRing {
    // Slots kept back so a full ring can still close its clip: one for a prefix, one for the closing slab.
    private const CLOSING_SLOTS as Number = 2;
    private const RETRY_MS as Number = 5000;
    private const SLOT_EMPTY as Number = -1;
    private const SLOT_UNKNOWN as Number = -2;
    // The walk over the slots that restores the cursors: WALK_FIRST and WALK_OLDEST run only without a saved head.
    private const WALK_DONE as Number = 0;
    private const WALK_FIRST as Number = 1;   // find an occupied slot, which fixes the numbering
    private const WALK_NEWEST as Number = 2;  // follow the sequence up to the head
    private const WALK_OLDEST as Number = 3;  // follow it down to the oldest slab kept
    private const WALK_FINISH as Number = 4;
    private const WALK_START_MS as Number = 500;
    private const WALK_TICK_MS as Number = 100;
    // The watch ends an app that runs too long in one call, counted in steps and not in time. An empty slot
    // costs 1 and a slab about 10 times that, so this covers every slot when all are empty, or 100 slabs.
    private const WALK_MAX_COST as Number = 1000;

    private var _encOpts as { :offset as Number, :endianness as Lang.Endian };
    // The stage always keeps a clip's newest chunk until its closing flush, so FLAG_SEG_END has audio to travel with.
    private var _chunks as Array<ByteArray>;
    private var _chunkBytes as Number = 0;
    private var _stageSegStart as Boolean = false;
    private var _stageRelMs as Number = 0;
    private var _stageRateKhz as Number = 16;
    private var _stageSegId as Number = 0;
    private var _stageSegEpoch as Number = 0;
    private var _stageTzMin as Number = 0;
    private var _owedFlags as Number = 0;      // Closing flags of a flush that has not reached Storage yet
    private var _deferredTryMs as Number = 0;

    private var _headSeq as Number = 0;        // Next monotonic slab seq to write (FG sole writer)
    private var _ackedSeq as Number = -1;      // Highest slab the phone has confirmed, in either process (K_FG_META[1])
    private var _savedAckedSeq as Number = -1; // Highest ackedSeq durably persisted in K_FG_META[1]
    private var _lastSegId as Number = 0;
    private var _lastSegEpoch as Number = 0;
    private var _bgAckStale as Boolean = false; // K_BG_META[0] belongs to an older numbering; reset before the next commit
    // Until the walk is done nothing is written or cleared: the head is not known.
    private var _walk as Number = 0;
    private var _walkFrom as Number = 0;       // WALK_FIRST: slot to look at. After it: oldest seq known
    private var _walkNext as Number = 0;       // One past the newest seq known
    private var _walkRebuild as Boolean = false;
    private var _walkStuck as Boolean = false; // A slot that decides the head could not be read
    private var _clearedForRetry as Boolean = false;
    private var _bgLastWakeEpoch as Number = 0;
    private var _bgWakeCount as Number = 0;
    private var _slabsSinceReset as Number = 0;
    private var _storageFull as Boolean = false;
    private var _writeMaxMs as Number = 0;
    private var _writeCount as Number = 0;
    private var _resetCount as Number = 0;
    private var _glow as GlowStore?; // shares Storage, and so every clear
    private var _faceInit as Boolean = false;
    private var _facePhase as Number = -1;
    private var _faceReason as Number = -1;
    private var _faceLastEnd as Number = -1;
    private var _faceStartEpoch as Number = -1;

    public function initialize() {
        _encOpts = { :offset => 0, :endianness => Lang.ENDIAN_BIG };
        _chunks = [] as Array<ByteArray>;
        restoreFromStorage();
    }

    // Every slab and cursor read or write goes through these, so a test can make them fail.
    protected function readValue(key as Number) as Object? {
        return Storage.getValue(key);
    }

    protected function writeValue(key as Number, value as Storage.ValueType) as Void {
        Storage.setValue(key, value);
    }

    protected function deleteValue(key as Number) as Void {
        Storage.deleteValue(key);
    }

    // Slabs written since the last clear are one unbroken run, each in slot seq % RING_CAP, so the slots
    // give back a head that is behind, blank or unusable. It must come out exact or 0: the phone treats
    // 0 as a restart and drops anything in between.
    private function restoreFromStorage() as Void {
        var fg = null;
        try {
            fg = VoiceProto.asIntArray(readValue(VoiceProto.K_FG_META), 7);
        } catch (_) {}

        if (fg != null && fg[0] > 0 && fg[1] >= -1 && fg[1] < fg[0]) {
            // The slot is written before the cursor, so a kill between the two leaves slabs past the saved head.
            _headSeq = fg[0];
            _ackedSeq = fg[1];
            _savedAckedSeq = fg[1];
            _lastSegId = fg[4];
            _lastSegEpoch = fg[5];
            _walkFrom = _headSeq;
            _walkNext = _headSeq;
            _walk = WALK_NEWEST;
        } else {
            _savedAckedSeq = -1;
            _walkRebuild = true;
            _walk = WALK_FIRST;
        }
        walk(WALK_START_MS);
    }

    // A test makes this 0, so every call reads one slot.
    protected function walkBudget(ms as Number) as Number {
        return ms;
    }

    // Reads whole slabs, so it gives way after budgetMs and goes on at the next tick. True once done.
    private function walk(budgetMs as Number) as Boolean {
        var t0 = System.getTimer();
        var cost = 0;
        _walkStuck = false;
        while (_walk != WALK_DONE) {
            cost += (_walk == WALK_FIRST) ? 1 : 10;
            if (!walkStep()) {
                _walkStuck = true;
                _deferredTryMs = System.getTimer();
                VoiceProto.vlog("SV hold: storage could not be read, step=" + _walk);
                return false;
            }
            if (cost >= WALK_MAX_COST || System.getTimer() - t0 >= walkBudget(budgetMs)) {
                break;
            }
        }
        return _walk == WALK_DONE;
    }

    // One slot. False when it could not be read; the next call looks at the same slot again.
    private function walkStep() as Boolean {
        var cap = VoiceProto.RING_CAP;
        if (_walk == WALK_FINISH) {
            return finishWalk();
        }
        var want = (_walk == WALK_FIRST) ? _walkFrom : ((_walk == WALK_NEWEST) ? _walkNext : (_walkFrom - 1));
        var seq = slotSeq(want % cap);
        if (seq == SLOT_UNKNOWN) {
            return false;
        }
        if (_walk == WALK_FIRST) {
            if (seq != SLOT_EMPTY) {
                _walkFrom = seq;
                _walkNext = seq + 1;
                _walk = WALK_NEWEST;
            } else {
                _walkFrom++;
                if (_walkFrom == cap) {
                    _walkFrom = 0;
                    _walk = WALK_FINISH;
                }
            }
        } else if (_walk == WALK_NEWEST) {
            if (seq == want) {
                _walkNext++;
            } else {
                // Starting in slot 0 past the first lap, the older part of the run may sit in the slots above.
                _walk = (_walkRebuild && _walkFrom > 0 && _walkFrom % cap == 0) ? WALK_OLDEST : WALK_FINISH;
            }
        } else if (seq == want) {
            _walkFrom--;
        } else {
            _walk = WALK_FINISH;
        }
        return true;
    }

    private function finishWalk() as Boolean {
        // Judge the background ack before the head moves: the background only ever saw the saved head, so an
        // ack at or above that one is from an older numbering. A rebuilt cursor trusts none; sending a slab
        // twice is harmless.
        syncBgAck();
        if ((_walkRebuild || _bgAckStale) && !resetBgAck()) {
            return false;
        }
        if ((_walkRebuild || _walkNext > _headSeq) && _walkNext > _walkFrom &&
            !adoptClipOf((_walkNext - 1) % VoiceProto.RING_CAP)) {
            return false;
        }
        _headSeq = _walkNext;
        if (_walkRebuild) {
            _ackedSeq = _walkFrom - 1;
            VoiceProto.vlog("SV rebuilt head=" + _headSeq + " ack=" + _ackedSeq);
        }
        _walk = WALK_DONE;
        _storageFull = isAtOpenCap();
        return true;
    }

    private function adoptClipOf(slot as Number) as Boolean {
        try {
            var v = readValue(slot);
            if (v instanceof ByteArray) {
                var slab = v as ByteArray;
                _encOpts[:offset] = 6;
                _lastSegId = slab.decodeNumber(Lang.NUMBER_FORMAT_UINT16, _encOpts).toNumber();
                _encOpts[:offset] = 12;
                _lastSegEpoch = slab.decodeNumber(Lang.NUMBER_FORMAT_UINT32, _encOpts).toNumber();
                return true;
            }
        } catch (_) {}
        return false;
    }

    // The sequence of the slab in a slot, SLOT_EMPTY, or SLOT_UNKNOWN when the slot failed to read
    // or holds something that is not a whole slab of this ring.
    private function slotSeq(slot as Number) as Number {
        try {
            var v = readValue(slot);
            if (v == null) {
                return SLOT_EMPTY;
            }
            if (v instanceof ByteArray) {
                var slab = v as ByteArray;
                var plen = slab.size() - VoiceProto.HDR_SIZE;
                if (plen > 0 && slab[0] == 0x53 && slab[1] == 0x4C && slab[2] == 0x56 && slab[3] == 0x33 &&
                    slab[4] == VoiceProto.PROTO_VERSION) {
                    _encOpts[:offset] = 24;
                    var storedLen = slab.decodeNumber(Lang.NUMBER_FORMAT_UINT16, _encOpts).toNumber();
                    _encOpts[:offset] = 26;
                    var tag = slab.decodeNumber(Lang.NUMBER_FORMAT_UINT16, _encOpts).toNumber();
                    _encOpts[:offset] = 8;
                    var seq = slab.decodeNumber(Lang.NUMBER_FORMAT_UINT32, _encOpts).toNumber();
                    if (storedLen == plen && seq >= 0 && (seq % VoiceProto.RING_CAP) == slot &&
                        tag == VoiceProto.fastTag16(slab, VoiceProto.HDR_SIZE, plen)) {
                        return seq;
                    }
                }
            }
        } catch (_) {}
        return SLOT_UNKNOWN;
    }

    public function syncBgAck() as Void {
        var bg = null as Array<Number>?;
        try {
            bg = VoiceProto.asIntArray(readValue(VoiceProto.K_BG_META), 5);
        } catch (_) {
            // It can only be judged against the head it was written for, so the head may not move past it.
            _bgAckStale = true;
        }
        if (bg != null) {
            // The background never confirms a slab at or above the head it was given.
            _bgAckStale = (bg[0] >= 0 && bg[0] >= _headSeq);
            if (!_bgAckStale && bg[0] > _ackedSeq) {
                _ackedSeq = bg[0];
                _storageFull = isAtOpenCap();
            }
            _bgWakeCount = bg[2];
            _bgLastWakeEpoch = bg[3];
        }
    }

    private function resetBgAck() as Boolean {
        try {
            var bg = VoiceProto.asIntArray(readValue(VoiceProto.K_BG_META), 5);
            if (bg != null && (bg[0] >= 0 || bg[1] >= 0)) {
                bg[0] = -1;
                bg[1] = -1;
                writeValue(VoiceProto.K_BG_META, bg as Storage.ValueType);
            }
            _bgAckStale = false;
            return true;
        } catch (_) {}
        // Without the key there is no ack, which is all this needs.
        try {
            deleteValue(VoiceProto.K_BG_META);
            _bgAckStale = false;
            return true;
        } catch (_) {}
        return false;
    }

    public function onAckConfirmed(seq as Number) as Boolean {
        if (seq <= _ackedSeq || seq >= _headSeq) {
            return false;
        }
        _ackedSeq = seq;
        _storageFull = isAtOpenCap();
        return true;
    }

    // From the master tick, and at a start press. True when the cursors were restored or an owed closing
    // slab was stored, so the caller refreshes the transport and the saved cursor.
    public function retryDeferred(force as Boolean) as Boolean {
        var due = force || (System.getTimer() - _deferredTryMs) >= RETRY_MS;
        if (isHeld()) {
            return (due || !_walkStuck) && walk(force ? WALK_START_MS : WALK_TICK_MS);
        }
        return _owedFlags != 0 && due && flushOwed();
    }

    (:debug)
    public function testBackdateRetry(deltaMs as Number) as Void {
        _deferredTryMs -= deltaMs;
    }

    public function isHeld() as Boolean { return _walk != WALK_DONE; }
    public function owesClosing() as Boolean { return _owedFlags != 0; }
    public function lastSegId() as Number { return _lastSegId; }
    public function lastSegEpoch() as Number { return _lastSegEpoch; }
    private function isAtOpenCap() as Boolean {
        return pendingCount() >= (VoiceProto.RING_CAP - CLOSING_SLOTS);
    }

    public function headSeq() as Number { return _headSeq; }
    public function ackedSeq() as Number { return _ackedSeq; }
    public function bgWakeCount() as Number { return _bgWakeCount; }
    public function pendingCount() as Number {
        var p = _headSeq - (_ackedSeq + 1);
        return (p > 0) ? p : 0;
    }
    // A walk that is only unfinished is not reported as full; it takes a moment at launch.
    public function isFull() as Boolean { return _storageFull || _walkStuck; }
    public function useGlow(glow as GlowStore) as Void { _glow = glow; }

    public function needsCompaction() as Boolean {
        var glow = _glow;
        if (glow == null) {
            return _slabsSinceReset >= 120;
        }
        return _slabsSinceReset + glow.sinceClear() >= 120 && glow.isAtRest();
    }
    public function writeMaxMs() as Number { return _writeMaxMs; }
    public function writeCount() as Number { return _writeCount; }
    public function resetCount() as Number { return _resetCount; }

    public function persistFgMeta(fgActive as Number, segId as Number, segEpoch as Number) as Boolean {
        if (isHeld()) {
            return false;
        }
        _lastSegId = segId;
        _lastSegEpoch = segEpoch;
        var meta = [
            _headSeq,
            _ackedSeq,
            fgActive,
            VoiceProto.MODE_FG_BURST,
            segId,
            segEpoch,
            Time.now().value()
        ] as Array<Number>;
        try {
            writeValue(VoiceProto.K_FG_META, meta as Storage.ValueType);
            _savedAckedSeq = _ackedSeq;
            return true;
        } catch (_) {}
        return false;
    }

    // Write tiny FG-only glance/complication key K_FACE (-4) ONLY when one of the 4 fields transitions
    public function writeFaceState(phase as Number, reason as Number, lastEnd as Number, startEpoch as Number) as Boolean {
        if (_faceInit && phase == _facePhase && reason == _faceReason && lastEnd == _faceLastEnd && startEpoch == _faceStartEpoch) {
            return false;
        }
        _faceInit = true;
        _facePhase = phase;
        _faceReason = reason;
        _faceLastEnd = lastEnd;
        _faceStartEpoch = startEpoch;
        var face = [phase, reason, lastEnd, startEpoch] as Array<Number>;
        return VoiceProto.writeIntArray(VoiceProto.K_FACE, face);
    }

    // Stage an audio chunk outside onData() (called strictly from the 250ms master Timer)
    public function hasStagedAudio() as Boolean {
        return _chunks.size() > 0;
    }

    public function appendChunk(
        chunk as ByteArray,
        rateKhz as Number,
        segId as Number,
        segEpoch as Number,
        tzOffsetMin as Number,
        relMs as Number,
        isSegStart as Boolean
    ) as Boolean {
        if (chunk.size() == 0) {
            return true;
        }
        if (isHeld() || _storageFull || (_owedFlags != 0 && !flushOwed())) {
            return false;
        }
        // A full stage goes out when the next chunk arrives, never when it fills: see _chunks.
        if (_chunkBytes >= VoiceProto.SLAB_TARGET_BYTES &&
            !commitSlab(0, VoiceProto.RING_CAP - CLOSING_SLOTS)) {
            return false;
        }
        stageChunk(chunk, rateKhz, segId, segEpoch, tzOffsetMin, relMs, isSegStart);
        return true;
    }

    private function stageChunk(
        chunk as ByteArray,
        rateKhz as Number,
        segId as Number,
        segEpoch as Number,
        tzOffsetMin as Number,
        relMs as Number,
        isSegStart as Boolean
    ) as Void {
        if (_chunks.size() == 0) {
            _stageSegStart = isSegStart;
            _stageRelMs = relMs;
            _stageRateKhz = rateKhz;
            _stageSegId = segId;
            _stageSegEpoch = segEpoch;
            _stageTzMin = tzOffsetMin;
        } else if (isSegStart) {
            _stageSegStart = true;
        }
        _chunks.add(chunk);
        _chunkBytes += chunk.size();
    }

    // Append the closing bytes of an Ogg EOS page and seal FLAG_SEG_END in one guaranteed non-empty slab.
    public function appendFinalSegmentChunk(
        chunk as ByteArray,
        rateKhz as Number,
        segId as Number,
        segEpoch as Number,
        tzOffsetMin as Number,
        relMs as Number,
        isSegStart as Boolean,
        reportMs as Number,
        isPartial as Boolean
    ) as Boolean {
        if (isHeld() || (_owedFlags != 0 && !flushOwed())) {
            return false;
        }
        if (chunk.size() > 0) {
            stageChunk(chunk, rateKhz, segId, segEpoch, tzOffsetMin, relMs, isSegStart);
        }
        return flushSegmentTail(reportMs, isPartial);
    }

    // Close the staged clip. If Storage refuses, the audio and its closing flags stay here and retryDeferred() tries again.
    public function flushSegmentTail(relMs as Number, isPartial as Boolean) as Boolean {
        if (_owedFlags == 0) {
            if (_chunks.size() == 0) {
                return true;
            }
            _stageRelMs = relMs;
            _owedFlags = VoiceProto.FLAG_SEG_END;
            if (isPartial) {
                _owedFlags = _owedFlags | VoiceProto.FLAG_SEG_PARTIAL;
            }
        }
        return flushOwed();
    }

    private function flushOwed() as Boolean {
        _deferredTryMs = System.getTimer();
        // A last chunk that arrived on a full stage gets a slab of its own, like any other next chunk.
        var last = _chunks[_chunks.size() - 1];
        if (_chunkBytes - last.size() >= VoiceProto.SLAB_TARGET_BYTES) {
            _chunks = _chunks.slice(0, _chunks.size() - 1);
            _chunkBytes -= last.size();
            var stored = commitSlab(0, VoiceProto.RING_CAP - 1);
            _chunks.add(last);
            _chunkBytes += last.size();
            if (!stored) {
                return false;
            }
        }
        if (!commitSlab(_owedFlags, VoiceProto.RING_CAP)) {
            return false;
        }
        _owedFlags = 0;
        return true;
    }

    // The stage is released only after Storage has the slab.
    private function commitSlab(extraFlags as Number, slotLimit as Number) as Boolean {
        if (isHeld()) {
            return false;
        }
        // Honest full-storage check: never overwrite undelivered slabs
        if (pendingCount() >= slotLimit || (_bgAckStale && !resetBgAck())) {
            _storageFull = true;
            return false;
        }

        // Before overwriting a ring slot from a previous lap, durably persist _ackedSeq in K_FG_META
        // so a crash cannot recover _headSeq past RING_CAP ahead of stale K_FG_META[1].
        if (_headSeq - (_savedAckedSeq + 1) >= VoiceProto.RING_CAP) {
            if (!persistFgMeta(1, _stageSegId, _stageSegEpoch)) {
                _storageFull = true;
                return false;
            }
        }

        // Single-buffer slab assembly: reserve 28B SLV3 header, append chunks, compute fastTag16, stamp header
        var slab = new [VoiceProto.HDR_SIZE]b;
        var n = _chunks.size();
        for (var i = 0; i < n; i++) {
            slab.addAll(_chunks[i]);
        }
        var plen = slab.size() - VoiceProto.HDR_SIZE;
        if (plen <= 0) {
            return true;
        }

        var isSegStart = _stageSegStart;
        var flags = extraFlags;
        if (isSegStart) {
            flags = flags | VoiceProto.FLAG_SEG_START;
        }
        var tag16 = VoiceProto.fastTag16(slab, VoiceProto.HDR_SIZE, plen);
        VoiceProto.writeHeaderInPlace(
            slab, flags, _stageRateKhz, _stageSegId, _headSeq, _stageSegEpoch, _stageTzMin, _stageRelMs, plen, tag16, _encOpts
        );
        // Never changed again: the phone compares every byte of a slab that comes twice.
        slab[23] = (pendingCount() == 0) ? VoiceProto.MADE_WITH_NOTHING_WAITING : VoiceProto.MADE_WITH_OTHERS_WAITING;

        var slot = _headSeq % VoiceProto.RING_CAP;
        var t0 = System.getTimer();
        try {
            writeValue(slot, slab);
        } catch (ex) {
            if (pendingCount() == 0 && !_clearedForRetry) {
                _clearedForRetry = forceCompactEmpty(1, _stageSegId, _stageSegEpoch); // once: again on every retry would not help
                try {
                    writeValue(slot, slab);
                } catch (ex2) {
                    _storageFull = true;
                    VoiceProto.vlog("SV storage full after compact seq=" + _headSeq + " err=" + ex2.getErrorMessage());
                    return false;
                }
            } else {
                // Never clear or overwrite undelivered slabs
                _storageFull = true;
                VoiceProto.vlog("SV storage full seq=" + _headSeq + " err=" + ex.getErrorMessage());
                return false;
            }
        }
        _clearedForRetry = false;
        _chunks = [] as Array<ByteArray>;
        _chunkBytes = 0;
        _stageSegStart = false;
        var dt = System.getTimer() - t0;
        if (dt > _writeMaxMs) {
            _writeMaxMs = dt;
        }
        _writeCount++;
        _headSeq++;
        _slabsSinceReset++;
        _storageFull = isAtOpenCap();
        // Batch K_FG_META writes to cut steady-state flash overwrites ~44%:
        // restoreFromStorage() walks WALK_NEWEST from K_FG_META[0], and wraparound is guarded above.
        if (extraFlags != 0 || isSegStart || (_headSeq % VoiceProto.BURST_SLABS) == 0 || _writeCount == 1) {
            persistFgMeta(1, _stageSegId, _stageSegEpoch);
        }
        return true;
    }

    public function readSlab(seq as Number) as ByteArray? {
        if (seq < 0 || seq >= _headSeq) {
            return null;
        }
        try {
            var v = readValue(seq % VoiceProto.RING_CAP);
            if (v instanceof ByteArray) {
                return v as ByteArray;
            }
        } catch (_) {}
        return null;
    }

    // Compaction-stall defense (OVERWRITE_AND_RESET):
    // When ring drains 100% empty after >=120 slabs (~1 MB), clears Storage cleanly and rewrites metadata cursors.
    public function maybeCompactIfEmpty(fgActive as Number, segId as Number, segEpoch as Number) as Void {
        if (isHeld() || pendingCount() > 0 || !needsCompaction()) {
            return;
        }
        var now = Time.now().value();
        if (_bgLastWakeEpoch > 0 && (now - _bgLastWakeEpoch) < 35) {
            return;
        }
        var glowBg = VoiceProto.readIntArray(GlowProto.K_BG, 6);
        if (glowBg != null && (now - glowBg[5]).abs() < 35) {
            return;
        }
        forceCompactEmpty(fgActive, segId, segEpoch);
    }

    public function reclaimDeliveredOnIdle(segId as Number, segEpoch as Number) as Void {
        if (!isHeld() && _headSeq > 0 && pendingCount() == 0) {
            forceCompactEmpty(0, segId, segEpoch);
            _storageFull = false;
        }
    }

    // False when it wasn't cleared: something in Storage is still waiting for the phone.
    private function forceCompactEmpty(fgActive as Number, segId as Number, segEpoch as Number) as Boolean {
        var glow = _glow;
        if (pendingCount() > 0 || (glow != null && !glow.isAtRest())) {
            return false;
        }
        var offer = null as Object?;
        try {
            offer = Storage.getValue(GlowProto.K_OFFER);
        } catch (_) {}
        // In the order they are written again: what says whose they are goes last.
        var kept = [GlowProto.K_RECENT, GlowProto.K_WORDS, GlowProto.K_KEPT] as Array<Number>;
        var were = [null, null, null] as Array<Object?>;
        for (var i = 0; i < kept.size(); i++) {
            try {
                were[i] = Storage.getValue(kept[i]);
            } catch (_) {
                kept = [] as Array<Number>; // not one without the others
            }
        }
        var bgMeta = VoiceProto.readIntArray(VoiceProto.K_BG_META, 5);
        var health = VoiceProto.readIntArray(VoiceProto.K_HEALTH, 6);
        var face = VoiceProto.readIntArray(VoiceProto.K_FACE, 4);
        var sessMeta = VoiceProto.readIntArray(VoiceProto.K_SESSION_META, 7);
        try {
            Storage.clearValues();
            _savedAckedSeq = -1;
            if (glow != null) {
                glow.onCleared();
            }
            _slabsSinceReset = 0;
            _resetCount++;
            persistFgMeta(fgActive, segId, segEpoch);
            if (bgMeta != null) {
                if (bgMeta[0] >= _headSeq) { // left by an older numbering
                    bgMeta[0] = -1;
                    bgMeta[1] = -1;
                }
                VoiceProto.writeIntArray(VoiceProto.K_BG_META, bgMeta);
            }
            if (health != null) {
                VoiceProto.writeIntArray(VoiceProto.K_HEALTH, health);
            }
            if (face != null) {
                VoiceProto.writeIntArray(VoiceProto.K_FACE, face);
            }
            if (sessMeta != null) {
                VoiceProto.writeIntArray(VoiceProto.K_SESSION_META, sessMeta);
            }
            if (offer != null) {
                Storage.setValue(GlowProto.K_OFFER, offer as Storage.ValueType);
            }
            for (var i = 0; i < kept.size(); i++) {
                if (were[i] != null) {
                    Storage.setValue(kept[i], were[i] as Storage.ValueType);
                }
            }
            VoiceProto.vlog("SV compacted empty ring at seq=" + _headSeq + " resets=" + _resetCount);
        } catch (_) {}
        return true;
    }
}

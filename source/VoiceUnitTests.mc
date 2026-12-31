// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Toybox.Application;
import Toybox.Application.Storage;
import Toybox.Audio.Capture;
import Toybox.Graphics;
import Toybox.Lang;
import Toybox.System;
import Toybox.Test;
import Toybox.Time;
import Toybox.WatchUi;

// Automated Connect IQ Run No Evil unit test suite (--unit-test only; stripped from release builds)

(:test)
function testSlv3HeaderTzAndPatch(logger as Test.Logger) as Boolean {
    var payload = [0x4F, 0x67, 0x67, 0x53, 0x00, 0x02, 0xAB, 0xCD]b;
    var tag = VoiceProto.fastTag16(payload, 0, payload.size());
    var tag2 = VoiceProto.fastTag16(payload, 0, payload.size());
    Test.assertEqual(tag, tag2);
    Test.assertEqual(tag, 13358);

    // Negative UTC offset (-420 min = UTC-07:00) + PARTIAL flag
    var encOpts = { :offset => 0, :endianness => Lang.ENDIAN_BIG };
    var decOpts = { :offset => 0, :endianness => Lang.ENDIAN_BIG };
    var hdr = VoiceProto.buildHeader(
        VoiceProto.FLAG_SEG_START | VoiceProto.FLAG_SEG_PARTIAL,
        16, 42, 1001, 1795651200, -420, 12500, payload.size(), tag, encOpts
    );
    Test.assertEqual(hdr.size(), VoiceProto.HDR_SIZE);
    Test.assertEqual(hdr[0], 0x53); // 'S'
    Test.assertEqual(hdr[1], 0x4C); // 'L'
    Test.assertEqual(hdr[2], 0x56); // 'V'
    Test.assertEqual(hdr[3], 0x33); // '3'
    Test.assertEqual(hdr[4], VoiceProto.PROTO_VERSION);
    Test.assertEqual(hdr[5], VoiceProto.FLAG_SEG_START | VoiceProto.FLAG_SEG_PARTIAL);

    decOpts[:offset] = 6;
    Test.assertEqual(hdr.decodeNumber(Lang.NUMBER_FORMAT_UINT16, decOpts).toNumber(), 42);
    decOpts[:offset] = 8;
    Test.assertEqual(hdr.decodeNumber(Lang.NUMBER_FORMAT_UINT32, decOpts).toNumber(), 1001);
    decOpts[:offset] = 12;
    Test.assertEqual(hdr.decodeNumber(Lang.NUMBER_FORMAT_UINT32, decOpts).toNumber(), 1795651200);
    decOpts[:offset] = 16;
    Test.assertEqual(hdr.decodeNumber(Lang.NUMBER_FORMAT_SINT16, decOpts).toNumber(), -420);
    decOpts[:offset] = 18;
    Test.assertEqual(hdr.decodeNumber(Lang.NUMBER_FORMAT_UINT32, decOpts).toNumber(), 12500);
    Test.assertEqual(hdr[22], 16);
    decOpts[:offset] = 24;
    Test.assertEqual(hdr.decodeNumber(Lang.NUMBER_FORMAT_UINT16, decOpts).toNumber(), payload.size());
    decOpts[:offset] = 26;
    Test.assertEqual(hdr.decodeNumber(Lang.NUMBER_FORMAT_UINT16, decOpts).toNumber(), tag);

    // Positive non-hour UTC offset (+345 min = UTC+05:45 Nepal)
    var hdrPos = VoiceProto.buildHeader(0, 16, 1, 0, 1795651200, 345, 0, 8, tag, encOpts);
    decOpts[:offset] = 16;
    Test.assertEqual(hdrPos.decodeNumber(Lang.NUMBER_FORMAT_SINT16, decOpts).toNumber(), 345);

    // In-place flag patching must mutate byte 5 without touching protoVer byte 4
    VoiceProto.patchHeaderFlags(hdr, VoiceProto.FLAG_ACK_REQ | VoiceProto.FLAG_BG_ORIGIN);
    Test.assertEqual(hdr[4], VoiceProto.PROTO_VERSION);
    Test.assertEqual(
        hdr[5],
        VoiceProto.FLAG_SEG_START | VoiceProto.FLAG_SEG_PARTIAL | VoiceProto.FLAG_ACK_REQ | VoiceProto.FLAG_BG_ORIGIN
    );
    logger.debug("SLV3 28B header, signed tzOffsetMin & in-place flag patch verified tag=" + tag);
    return true;
}

(:test)
function testParseAckAndVersionFormats(logger as Test.Logger) as Boolean {
    Test.assertEqual(VoiceProto.parseAckSeq(null), -1);
    Test.assertEqual(VoiceProto.parseAckSeq(7), 7);
    Test.assertEqual(VoiceProto.parseAckSeq([19]), 19);
    Test.assertEqual(VoiceProto.parseAckSeq({ "a" => 42, "v" => 1 }), 42);
    Test.assertEqual(VoiceProto.parseAckSeq({ "seq" => 108 }), 108);
    Test.assertEqual(VoiceProto.parseAckSeq("bad"), -1);

    Test.assertEqual(VoiceProto.parseAckVersion({ "a" => 42, "v" => 1 }), 1);
    Test.assertEqual(VoiceProto.parseAckVersion({ "a" => 42, "v" => 2 }), 2);
    Test.assertEqual(VoiceProto.parseAckVersion({ "a" => 42 }), -1);
    Test.assertEqual(VoiceProto.parseAckVersion(7), -1);
    logger.debug("ACK sequence + protocol version parser verified");
    return true;
}

(:test)
function testIsrCallbacksRing(logger as Test.Logger) as Boolean {
    var cb = new VoiceCaptureCallbacks();
    for (var i = 0; i < 35; i++) {
        var b = [i & 0xFF]b;
        cb.onData(b);
    }
    Test.assertEqual(cb.dropped, 4);
    for (var j = 0; j < 31; j++) {
        var popped = cb.pop();
        Test.assert(popped != null);
        Test.assertEqual((popped as ByteArray)[0], j & 0xFF);
    }
    Test.assert(cb.pop() == null);
    logger.debug("ISR ring verified (31 FIFO + 4 bounded drops)");
    return true;
}

(:test)
function testStorageRingSpscAndCompaction(logger as Test.Logger) as Boolean {
    Storage.clearValues();
    var ring = new VoiceStorageRing();
    Test.assertEqual(ring.headSeq(), 0);
    Test.assertEqual(ring.ackedSeq(), -1);
    Test.assertEqual(ring.pendingCount(), 0);

    var chunk2k = new [2048]b;
    for (var i = 0; i < 2048; i++) {
        chunk2k[i] = (i * 7 + 3) & 0xFF;
    }
    for (var c = 0; c < 4; c++) {
        Test.assert(ring.appendChunk(chunk2k, 16, 1, 1795651200, -420, c * 500, c == 0));
    }
    Test.assertEqual(ring.headSeq(), 0); // full, and kept until the next chunk arrives

    // Partial tail flush (< 8192 B) stamps FLAG_SEG_END | FLAG_SEG_PARTIAL
    var tail512 = new [512]b;
    Test.assert(ring.appendChunk(tail512, 16, 1, 1795651200, -420, 2000, false));
    Test.assertEqual(ring.headSeq(), 1);
    Test.assertEqual(ring.pendingCount(), 1);

    var s0 = ring.readSlab(0);
    Test.assert(s0 != null);
    Test.assertEqual((s0 as ByteArray).size(), VoiceProto.HDR_SIZE + 8192);
    Test.assertEqual((s0 as ByteArray)[0], 0x53);
    Test.assertEqual((s0 as ByteArray)[3], 0x33);

    Test.assert(ring.flushSegmentTail(2500, true));
    Test.assertEqual(ring.headSeq(), 2);
    var s1 = ring.readSlab(1) as ByteArray;
    Test.assertEqual(s1.size(), VoiceProto.HDR_SIZE + 512);
    Test.assert((s1[5] & VoiceProto.FLAG_SEG_END) != 0);
    Test.assert((s1[5] & VoiceProto.FLAG_SEG_PARTIAL) != 0);

    // Cumulative ACK advances oldest-first cursor cleanly
    Test.assert(ring.onAckConfirmed(0));
    Test.assertEqual(ring.pendingCount(), 1);
    Test.assert(ring.onAckConfirmed(1));
    Test.assertEqual(ring.pendingCount(), 0);
    ring.persistFgMeta(0, 1, 1795651200);

    var ring2 = new VoiceStorageRing();
    Test.assertEqual(ring2.headSeq(), 2);
    Test.assertEqual(ring2.ackedSeq(), 1);
    Test.assertEqual(ring2.pendingCount(), 0);

    Storage.clearValues();
    logger.debug("StorageRing SPSC + SLV3 tz/partial framing + reload verified");
    return true;
}

(:test)
function testFullRingNeverOverwritesUndelivered(logger as Test.Logger) as Boolean {
    Storage.clearValues();
    var open = VoiceProto.RING_CAP - 2; // two slots stay free to close the clip
    var ring = new VoiceStorageRing();
    var chunk8k = new [8192]b;
    for (var i = 0; i <= open; i++) {
        chunk8k = new [8192]b;
        chunk8k[0] = i & 0xFF;
        chunk8k[1] = (i >> 8) & 0xFF;
        Test.assert(!ring.isFull());
        Test.assert(ring.appendChunk(chunk8k, 16, 1, 1795651200, -420, i * 2000, i == 0));
    }
    Test.assertEqual(ring.pendingCount(), open);
    Test.assert(ring.isFull());

    // The next chunk must fail honestly and leave slot 0 untouched
    var extra = new [8192]b;
    extra[0] = 0xEE;
    extra[1] = 0xEE;
    Test.assert(!ring.appendChunk(extra, 16, 1, 1795651200, -420, 999999, false));
    Test.assertEqual(ring.headSeq(), open);

    // The clip still closes, on the last chunk that was accepted
    Test.assert(ring.flushSegmentTail(999999, true));
    Test.assertEqual(ring.headSeq(), open + 1);
    var ends = 0;
    for (var e = 0; e <= open; e++) {
        if (((ring.readSlab(e) as ByteArray)[5] & VoiceProto.FLAG_SEG_END) != 0) {
            ends++;
        }
    }
    Test.assertEqual(ends, 1);
    Test.assert(((ring.readSlab(open) as ByteArray)[5] & VoiceProto.FLAG_SEG_END) != 0);
    var slot0 = ring.readSlab(0) as ByteArray;
    Test.assertEqual(slot0[VoiceProto.HDR_SIZE], 0x00);
    Test.assertEqual(slot0[VoiceProto.HDR_SIZE + 1], 0x00);

    // Acks free room: full clears and writing wraps past the last slot
    Test.assert(ring.onAckConfirmed(3));
    Test.assert(!ring.isFull());
    for (var j = 0; j < 3; j++) {
        Test.assert(ring.appendChunk(new [8192]b, 16, 2, 1795651500, -420, j * 2000, j == 0));
    }
    Test.assertEqual(ring.headSeq(), VoiceProto.RING_CAP + 1);

    Storage.clearValues();
    logger.debug("Full-ring protection, closing slots & post-ACK wraparound verified");
    return true;
}

(:test)
function testCompactionOnlyWhenEmpty(logger as Test.Logger) as Boolean {
    Storage.clearValues();
    var ring = new VoiceStorageRing();
    var chunk8k = new [8192]b;
    for (var i = 0; i < 120; i++) {
        Test.assert(ring.appendChunk(chunk8k, 16, 1, 1795651200, -420, i * 2000, i == 0));
    }
    Test.assert(ring.flushSegmentTail(240000, true));
    Test.assert(ring.needsCompaction());
    // Must NOT compact while slabs remain unacknowledged
    ring.maybeCompactIfEmpty(1, 1, 1795651200);
    Test.assertEqual(ring.resetCount(), 0);
    Test.assertEqual(ring.pendingCount(), 120);

    // Once ACKed empty, compaction runs and preserves K_FACE (-4), K_SESSION_META (-5), and cursors
    Test.assert(ring.writeFaceState(VoiceProto.PHASE_ACTIVE, VoiceProto.REASON_NONE, VoiceProto.END_NONE, 1795651200));
    VoiceProto.writeIntArray(VoiceProto.K_SESSION_META, [VoiceProto.END_USER_STOP, 1795651500, 1, 1, 1795651400, 3974, -10498]);
    Test.assert(ring.onAckConfirmed(119));
    ring.maybeCompactIfEmpty(1, 1, 1795651200);
    Test.assertEqual(ring.resetCount(), 1);
    Test.assert(!ring.needsCompaction());

    var face = VoiceProto.readIntArray(VoiceProto.K_FACE, 4);
    Test.assert(face != null);
    Test.assertEqual((face as Array<Number>)[0], VoiceProto.PHASE_ACTIVE);

    var sm = VoiceProto.readIntArray(VoiceProto.K_SESSION_META, 7);
    Test.assert(sm != null);
    Test.assertEqual((sm as Array<Number>)[0], VoiceProto.END_USER_STOP);
    Test.assertEqual((sm as Array<Number>)[4], 1795651400);
    Test.assertEqual((sm as Array<Number>)[5], 3974);

    Storage.clearValues();
    logger.debug("Empty-window compaction guard & K_SESSION_META preservation verified");
    return true;
}

(:test)
function testSlvsStatusFrame(logger as Test.Logger) as Boolean {
    var encOpts = { :offset => 0, :endianness => Lang.ENDIAN_BIG };
    var decOpts = { :offset => 0, :endianness => Lang.ENDIAN_BIG };
    var frame = VoiceProto.buildStatusFrame(
        87, 12, 742, 48, 0, 5, 2, 1, 14, 9, VoiceProto.END_STORAGE_FULL, encOpts
    );
    Test.assertEqual(frame.size(), VoiceProto.STATUS_SIZE);
    Test.assertEqual(frame[0], 0x53); // 'S'
    Test.assertEqual(frame[1], 0x4C); // 'L'
    Test.assertEqual(frame[2], 0x56); // 'V'
    Test.assertEqual(frame[3], 0x53); // 'S'
    Test.assertEqual(frame[4], VoiceProto.PROTO_VERSION);
    Test.assertEqual(frame[5], 87);
    decOpts[:offset] = 6;
    Test.assertEqual(frame.decodeNumber(Lang.NUMBER_FORMAT_UINT16, decOpts).toNumber(), 12);
    decOpts[:offset] = 20;
    Test.assertEqual(frame.decodeNumber(Lang.NUMBER_FORMAT_UINT16, decOpts).toNumber(), 14);
    Test.assertEqual(frame[22], 9);
    Test.assertEqual(frame[23], VoiceProto.END_STORAGE_FULL);
    logger.debug("SLVS 24B local link-status frame verified");
    return true;
}

(:test)
function testLaunchBlockGuards(logger as Test.Logger) as Boolean {
    Storage.clearValues();
    var cGlance = new VoiceController(VoiceProto.LAUNCH_FROM_GLANCE);
    Test.assert(cGlance.isTimeoutLaunch());
    Test.assertEqual(cGlance.launchBlockReason(), VoiceProto.LAUNCH_FROM_GLANCE);
    cGlance.start();
    Test.assert(!cGlance.isRecording());
    cGlance.testStopTimer();

    var cComp = new VoiceController(VoiceProto.LAUNCH_FROM_COMPLICATION);
    Test.assert(cComp.isTimeoutLaunch());
    cComp.start();
    Test.assert(!cComp.isRecording());
    cComp.testStopTimer();

    var cPost = new VoiceController(VoiceProto.LAUNCH_FROM_POST_INSTALL);
    Test.assert(cPost.isTimeoutLaunch());
    cPost.start();
    Test.assert(!cPost.isRecording());
    cPost.testStopTimer();

    Storage.clearValues();
    logger.debug("Launch block guards (glance, complication, post-install) verified");
    return true;
}

(:test)
function testUnexpectedExitRecovery(logger as Test.Logger) as Boolean {
    Storage.clearValues();
    // Simulate unclean crash/reboot: 3 unacked slabs + fgActive=1 persisted in K_FG_META
    var ring = new VoiceStorageRing();
    var chunk8k = new [8192]b;
    for (var i = 0; i < 3; i++) {
        Test.assert(ring.appendChunk(chunk8k, 16, 7, 1795651200, -420, i * 2000, i == 0));
    }
    Test.assert(ring.flushSegmentTail(6000, true));
    ring.persistFgMeta(1, 7, 1795651200);

    // Fresh VoiceController open must report END_UNEXPECTED, reset fgActive=0, never auto-start, keep 3 slabs
    var ctrl = new VoiceController(VoiceProto.LAUNCH_OK);
    Test.assert(!ctrl.isRecording());
    Test.assertEqual(ctrl.lastEndReason(), VoiceProto.END_UNEXPECTED);
    Test.assertEqual(ctrl.pendingCount(), 3);
    var fgAfter = VoiceProto.readIntArray(VoiceProto.K_FG_META, 7) as Array<Number>;
    Test.assertEqual(fgAfter[2], 0);
    ctrl.dismissLastEndReason();
    Test.assertEqual(ctrl.lastEndReason(), VoiceProto.END_NONE);
    ctrl.testStopTimer();

    Storage.clearValues();
    logger.debug("Unexpected exit recovery (END_UNEXPECTED, no auto-start, slabs preserved) verified");
    return true;
}

(:test)
function testCaptureActiveRequiresFirstChunk(logger as Test.Logger) as Boolean {
    Storage.clearValues();
    var ring = new VoiceStorageRing();
    var eng = new VoiceCaptureEngine();
    eng.testEnterRunning(1, -420);

    // Starting before first chunk: isRecording=true, isStarting=true, hasLiveAudio=false
    Test.assert(eng.isRecording());
    Test.assert(eng.isStarting());
    Test.assert(!eng.hasLiveAudio());

    // Empty 0-byte chunk must NOT flip hasLiveAudio to true
    eng.testCallbacks().onData(new [0]b);
    eng.tick(ring);
    Test.assert(!eng.hasLiveAudio());
    Test.assert(eng.isStarting());

    // Real non-empty audio chunk flips hasLiveAudio to true
    var realChunk = new [2048]b;
    eng.testCallbacks().onData(realChunk);
    eng.tick(ring);
    Test.assert(eng.hasLiveAudio());
    Test.assert(!eng.isStarting());

    Storage.clearValues();
    logger.debug("Active-means-audio (first non-empty chunk + 0-byte guard) verified");
    return true;
}

(:test)
function testInterruptionVsFailure(logger as Test.Logger) as Boolean {
    Storage.clearValues();
    var ring = new VoiceStorageRing();
    var eng = new VoiceCaptureEngine();

    // 1. CAPTURE_ERR_BACKGROUNDED -> temporary interruption: keeps active intent + isInterrupted=true
    eng.testEnterRunning(2, -420);
    eng.testCallbacks().onData(new [2048]b);
    eng.tick(ring);
    Test.assert(eng.hasLiveAudio());

    eng.testCallbacks().onError(Capture.CAPTURE_ERR_BACKGROUNDED);
    eng.tick(ring);
    Test.assert(eng.isRecording());
    Test.assert(eng.isInterrupted());
    Test.assert(!eng.hasLiveAudio());
    Test.assertEqual(ring.pendingCount(), 1); // Partial prefix flushed before interruption!

    // 2. CAPTURE_ERR_INTERNAL -> fatal failure: transitions to stopping -> idle with END_MIC_ERROR
    eng.testEnterRunning(3, -420);
    eng.testCallbacks().onError(Capture.CAPTURE_ERR_INTERNAL);
    eng.tick(ring);
    Test.assertEqual(eng.stopEndReason(), VoiceProto.END_MIC_ERROR);
    eng.testCallbacks().onComplete();
    eng.tick(ring);
    Test.assert(!eng.isRecording());

    Storage.clearValues();
    logger.debug("Interruption (CAPTURE_ERR_BACKGROUNDED) vs fatal failure (END_MIC_ERROR) verified");
    return true;
}

(:test)
function testBgServiceAndTransport(logger as Test.Logger) as Boolean {
    Storage.clearValues();
    var tx = new VoiceTransport();
    Test.assert(tx.isIdle());
    Test.assertEqual(tx.lastPhoneProtoVer(), -1);

    var bg = new VoiceBgService();
    Test.assertNotEqual(bg, null);

    var stats = System.getSystemStats();
    Test.assert(stats.freeMemory > 50000);
    logger.debug("VoiceTransport + VoiceBgService verified; freeMem=" + stats.freeMemory);
    return true;
}

(:test)
function testFaceKeyTzPointAndSnapshot(logger as Test.Logger) as Boolean {
    Storage.clearValues();

    // Verify parseAckTzPoint bounds & validation
    var tzOk = VoiceProto.parseAckTzPoint({ "a" => 7, "v" => 1, "z" => [3974, -10498] });
    Test.assert(tzOk != null);
    if (tzOk != null) {
        Test.assertEqual(tzOk[0], 3974);
        Test.assertEqual(tzOk[1], -10498);
    }
    Test.assert(VoiceProto.parseAckTzPoint({ "a" => 7, "z" => [99999, 0] }) == null);
    Test.assert(VoiceProto.parseAckTzPoint({ "a" => 7, "z" => [3974] }) == null);
    Test.assert(VoiceProto.parseAckTzPoint({ "a" => 7 }) == null);

    // Verify K_FACE (-4) writes on transitions only and survives empty-ring compaction
    var ring = new VoiceStorageRing();
    Test.assert(ring.writeFaceState(VoiceProto.PHASE_READY, VoiceProto.REASON_NONE, VoiceProto.END_NONE, 0));
    Test.assert(!ring.writeFaceState(VoiceProto.PHASE_READY, VoiceProto.REASON_NONE, VoiceProto.END_NONE, 0));
    Test.assert(ring.writeFaceState(VoiceProto.PHASE_ACTIVE, VoiceProto.REASON_NONE, VoiceProto.END_NONE, 1795800000));

    var face = VoiceProto.readIntArray(VoiceProto.K_FACE, 4);
    Test.assert(face != null);
    if (face != null) {
        Test.assertEqual(face[0], VoiceProto.PHASE_ACTIVE);
        Test.assertEqual(face[3], 1795800000);
    }

    // Seed K_SESSION_META (-5) with lastPhoneAckEpoch and tz point and verify snapshot reads them
    VoiceProto.writeIntArray(VoiceProto.K_SESSION_META, [
        VoiceProto.END_STORAGE_FULL, 1795800100, 1, 1, 1795800200, 3974, -10498
    ] as Array<Number>);
    var ctrl = new VoiceController(VoiceProto.LAUNCH_OK);
    ctrl.testStopTimer();
    var snap = ctrl.getSnapshot();
    Test.assertEqual(snap.phase, VoiceProto.PHASE_READY);
    Test.assertEqual(snap.reason, VoiceProto.REASON_NONE);
    Test.assertEqual(snap.lastEnd, VoiceProto.END_STORAGE_FULL);
    Test.assertEqual(snap.capSec, VoiceProto.HOLD_CAP_SEC);
    Test.assert(snap.phoneLinked);
    Test.assert(snap.lastPhoneEpoch == 1795800200);
    Test.assert(snap.tzLat100 == 3974);
    Test.assert(snap.tzLon100 == -10498);

    // Background wake without new ACK timestamp ("t") must NOT fabricate a newer lastPhoneEpoch
    ctrl.onBackgroundData({ "a" => 5, "s" => 0, "m" => 0, "w" => 2 });
    Test.assert(ctrl.lastPhoneEpoch() == 1795800200);
    // Background doorbell ACK with real "t" and "z" updates both
    ctrl.onBackgroundData({ "a" => 6, "t" => 1795800999, "z" => [3565, 13974] });
    Test.assert(ctrl.lastPhoneEpoch() == 1795800999);
    Test.assert(ctrl.tzLat100() == 3565);
    Test.assert(ctrl.tzLon100() == 13974);

    // Timeout launch sets REASON_TIMEOUT_LAUNCH and refuses start()
    var blocked = new VoiceController(VoiceProto.LAUNCH_FROM_GLANCE);
    blocked.testStopTimer();
    var bSnap = blocked.getSnapshot();
    Test.assertEqual(bSnap.reason, VoiceProto.REASON_TIMEOUT_LAUNCH);
    Test.assert(!blocked.start());

    Storage.clearValues();
    logger.debug("K_FACE (-4), tz point ACK, and VoiceSnapshot seam verified");
    return true;
}

(:debug)
function testFacts(phase as Number, reason as Number, locked as Boolean) as FaceFacts {
    var f = new FaceFacts();
    f.phase = phase;
    f.reason = reason;
    f.touchLocked = locked;
    f.phoneAgoSec = 60;
    return f;
}

// [phase, reason, touch locked, top, bottom, top key, top pill, bottom key, bottom pill]
(:test)
function testFaceControlsForEveryState(logger as Test.Logger) as Boolean {
    var none = Face.REASON_NONE;
    var rows = [
        [Face.PHASE_READY, none, 0, Face.CONTROL_START, Face.CONTROL_STOP, 1, 1, 0, 0],
        [Face.PHASE_READY, Face.REASON_NO_PHONE, 0, Face.CONTROL_START, Face.CONTROL_STOP, 1, 1, 0, 0],
        [Face.PHASE_READY, Face.REASON_TIMEOUT_LAUNCH, 0, Face.CONTROL_NONE, Face.CONTROL_NONE, 0, 0, 0, 0],
        [Face.PHASE_READY, Face.REASON_ENDED, 0, Face.CONTROL_DETAILS, Face.CONTROL_STOP, 1, 1, 0, 0],
        [Face.PHASE_READY, Face.REASON_STORAGE_FULL, 0, Face.CONTROL_DETAILS, Face.CONTROL_STOP, 1, 1, 0, 0],
        [Face.PHASE_READY, Face.REASON_MIC_PERMISSION, 0, Face.CONTROL_DETAILS, Face.CONTROL_STOP, 1, 1, 0, 0],
        [Face.PHASE_READY, Face.REASON_MIC_STOPPED, 0, Face.CONTROL_DETAILS, Face.CONTROL_STOP, 1, 1, 0, 0],
        [Face.PHASE_STARTING, none, 0, Face.CONTROL_LOCK, Face.CONTROL_STOP, 1, 1, 1, 1],
        [Face.PHASE_ACTIVE, none, 0, Face.CONTROL_LOCK, Face.CONTROL_STOP, 1, 1, 1, 1],
        [Face.PHASE_ACTIVE, Face.REASON_STORAGE_FULL, 0, Face.CONTROL_LOCK, Face.CONTROL_STOP, 1, 1, 1, 1],
        [Face.PHASE_STARTING, none, 1, Face.CONTROL_DETAILS, Face.CONTROL_UNLOCK, 1, 0, 1, 0],
        [Face.PHASE_ACTIVE, none, 1, Face.CONTROL_DETAILS, Face.CONTROL_UNLOCK, 1, 0, 1, 0],
        [Face.PHASE_ACTIVE, Face.REASON_MIC_STALLED, 1, Face.CONTROL_DETAILS, Face.CONTROL_UNLOCK, 1, 0, 1, 0],
        [Face.PHASE_STOPPING, none, 0, Face.CONTROL_START, Face.CONTROL_STOP, 0, 0, 0, 0],
        [Face.PHASE_STOPPING, Face.REASON_STORAGE_FULL, 0, Face.CONTROL_START, Face.CONTROL_STOP, 0, 0, 0, 0]
    ] as Array<Array<Number>>;
    for (var i = 0; i < rows.size(); i++) {
        var r = rows[i];
        var f = testFacts(r[0], r[1], r[2] == 1);
        Test.assertEqualMessage(f.top(), r[3], "top, row " + i);
        Test.assertEqualMessage(f.bottom(), r[4], "bottom, row " + i);
        Test.assertEqualMessage(f.keyLive(true), r[5] == 1, "top key, row " + i);
        Test.assertEqualMessage(f.pillLive(true), r[6] == 1, "top pill, row " + i);
        Test.assertEqualMessage(f.keyLive(false), r[7] == 1, "bottom key, row " + i);
        Test.assertEqualMessage(f.pillLive(false), r[8] == 1, "bottom pill, row " + i);
    }
    logger.debug("Controls verified in " + rows.size() + " states");
    return true;
}

// Starts without the native microphone, which a simulator host may not have. Everything after
// the start is the real engine, which finds no native capture running and completes its own stop.
(:debug)
class TestCapture extends VoiceCaptureEngine {
    public var resumeFails as Boolean = false;

    public function initialize() {
        VoiceCaptureEngine.initialize();
    }

    public function startSession(startSegId as Number) as Boolean {
        testEnterRunning(startSegId, 0);
        return true;
    }

    public function onAppActive() as Void {
        if (resumeFails) {
            closeNow(new VoiceStorageRing());
        }
    }

    public function stopEndReason() as Number {
        return resumeFails ? VoiceProto.END_MIC_ERROR : VoiceCaptureEngine.stopEndReason();
    }
}

// Sends nothing: a transmit from inside a unit test hangs the simulator.
(:debug)
class TestTransport extends VoiceTransport {
    public var status as ByteArray?;

    public function initialize() {
        VoiceTransport.initialize();
    }

    public function queueStatus(frame as ByteArray) as Void {
        status = frame;
    }

    public function tick(ring as VoiceStorageRing, requireFullBurst as Boolean) as Void {
    }
}

(:debug)
function testFinishStop(ctrl as VoiceController) as Void {
    var t0 = System.getTimer();
    while (ctrl.isRecording() && System.getTimer() - t0 < 2000) {
        ctrl.onMasterTick();
    }
}

(:test)
function testKeysThroughASession(logger as Test.Logger) as Boolean {
    Storage.clearValues();
    var ctrl = new VoiceController(VoiceProto.LAUNCH_OK);
    ctrl.testStopTimer();
    var mic = new TestCapture();
    ctrl.testUseHardware(mic, new TestTransport());
    var made = ctrl.createInitialView() as [VoiceView, VoiceInputDelegate];
    var view = made[0];
    var keys = made[1];

    // Ready: back is not handled, so the watch leaves the app.
    Test.assert(!keys.press(WatchUi.KEY_ESC));

    // One press starts with touch on; a second, before any audio, locks.
    Test.assert(keys.press(WatchUi.KEY_ENTER));
    Test.assertEqual(ctrl.currentPhase(), VoiceProto.PHASE_STARTING);
    Test.assert(!ctrl.isTouchLocked());
    Test.assert(keys.press(WatchUi.KEY_ENTER));
    Test.assertEqual(ctrl.currentPhase(), VoiceProto.PHASE_STARTING);
    Test.assert(ctrl.isTouchLocked());

    // Locked: either key closes the details and does nothing else.
    keys.press(WatchUi.KEY_ENTER);
    Test.assert(view.isDetails());
    keys.press(WatchUi.KEY_ENTER);
    Test.assert(!view.isDetails() && ctrl.isTouchLocked() && ctrl.isRecording());
    keys.press(WatchUi.KEY_ENTER);
    Test.assert(keys.press(WatchUi.KEY_ESC));
    Test.assert(!view.isDetails() && ctrl.isTouchLocked() && ctrl.isRecording());
    keys.press(WatchUi.KEY_ENTER);
    ctrl.applyHighPower(false);
    Test.assert(!view.isDetails() && ctrl.isTouchLocked() && ctrl.isRecording());

    // The first press on a dimmed screen only wakes it; the next acts even if it stays dim.
    keys.press(WatchUi.KEY_ESC);
    Test.assert(ctrl.isTouchLocked());
    keys.press(WatchUi.KEY_ESC);
    Test.assert(!ctrl.isTouchLocked() && ctrl.isRecording());

    // Touch does nothing for as long as it stays dim, whatever the keys did.
    var ds = System.getDeviceSettings();
    var stopY = FaceDraw.keycap(ds.screenWidth, ds.screenHeight, false)[4];
    keys.touch(ds.screenWidth / 2, stopY);
    keys.touch(ds.screenWidth / 2, stopY);
    Test.assert(ctrl.isRecording() && ctrl.currentPhase() == VoiceProto.PHASE_STARTING);
    ctrl.applyHighPower(true);

    // A right swipe closes the details and otherwise does nothing.
    keys.onNextPage();
    Test.assert(view.isDetails());
    Test.assert(keys.swipe(WatchUi.SWIPE_RIGHT));
    Test.assert(!view.isDetails());
    Test.assert(keys.swipe(WatchUi.SWIPE_RIGHT));
    Test.assert(ctrl.currentPhase() == VoiceProto.PHASE_STARTING && !ctrl.isTouchLocked());
    keys.press(WatchUi.KEY_ENTER);
    Test.assert(ctrl.isTouchLocked());

    // Back unlocks, then stops; more presses while it winds down neither restart nor leave.
    Test.assert(keys.press(WatchUi.KEY_ESC));
    Test.assert(!ctrl.isTouchLocked() && ctrl.isRecording());
    Test.assert(keys.press(WatchUi.KEY_ESC));
    Test.assertEqual(ctrl.currentPhase(), VoiceProto.PHASE_STOPPING);
    Test.assert(keys.press(WatchUi.KEY_ESC));
    Test.assert(keys.press(WatchUi.KEY_ENTER));
    Test.assertEqual(ctrl.currentPhase(), VoiceProto.PHASE_STOPPING);
    testFinishStop(ctrl);
    Test.assertEqual(ctrl.currentPhase(), VoiceProto.PHASE_READY);
    Test.assertEqual(ctrl.lastEndReason(), VoiceProto.END_USER_STOP);

    // Unlocked: one press of back stops.
    keys.press(WatchUi.KEY_ENTER);
    mic.testCallbacks().onData(new [2048]b);
    ctrl.onMasterTick();
    Test.assertEqual(ctrl.currentPhase(), VoiceProto.PHASE_ACTIVE);
    Test.assert(keys.press(WatchUi.KEY_ESC));
    Test.assertEqual(ctrl.currentPhase(), VoiceProto.PHASE_STOPPING);
    testFinishStop(ctrl);

    // A session that ends on its own while locked turns touch back on.
    keys.press(WatchUi.KEY_ENTER);
    keys.press(WatchUi.KEY_ENTER);
    Test.assert(ctrl.isTouchLocked());
    mic.testCallbacks().onError(Capture.CAPTURE_ERR_INTERNAL);
    ctrl.onMasterTick();
    testFinishStop(ctrl);
    Test.assertEqual(ctrl.currentPhase(), VoiceProto.PHASE_READY);
    Test.assert(!ctrl.isTouchLocked());

    // Start shows what went wrong before it starts again.
    keys.press(WatchUi.KEY_ENTER);
    Test.assert(view.isDetails() && !ctrl.isRecording());
    Test.assert(keys.press(WatchUi.KEY_ESC));
    Test.assert(!view.isDetails() && !ctrl.isRecording());

    // A microphone that does not come back after an interruption ends the session the same way.
    keys.press(WatchUi.KEY_ENTER);
    keys.press(WatchUi.KEY_ENTER);
    Test.assert(ctrl.isTouchLocked());
    mic.resumeFails = true;
    ctrl.onAppActive();
    Test.assertEqual(ctrl.currentPhase(), VoiceProto.PHASE_READY);
    Test.assertEqual(ctrl.lastEndReason(), VoiceProto.END_MIC_ERROR);
    Test.assert(!ctrl.isTouchLocked());

    Storage.clearValues();
    logger.debug("Start, lock, details, unlock and stop verified on enter and back alone");
    return true;
}

(:test)
function testReadyDetailsAndTaps(logger as Test.Logger) as Boolean {
    var ds = System.getDeviceSettings();
    var top = FaceDraw.keycap(ds.screenWidth, ds.screenHeight, true);
    var bottom = FaceDraw.keycap(ds.screenWidth, ds.screenHeight, false);
    var midX = ds.screenWidth / 2;

    // The microphone would not start on a watch no phone has answered yet.
    Storage.clearValues();
    VoiceProto.writeIntArray(VoiceProto.K_SESSION_META, [
        VoiceProto.END_MIC_DENIED, 1795800100, -1, 0, 0, VoiceProto.TZ_UNSET, VoiceProto.TZ_UNSET
    ] as Array<Number>);
    var ctrl = new VoiceController(VoiceProto.LAUNCH_OK);
    ctrl.testStopTimer();
    var mic = new TestCapture();
    ctrl.testUseHardware(mic, new TestTransport());
    var made = ctrl.createInitialView() as [VoiceView, VoiceInputDelegate];
    var view = made[0];
    var keys = made[1];
    var f = FaceSource.facts(ctrl.getSnapshot());
    Test.assertEqual(f.reason, Face.REASON_MIC_PERMISSION);
    Test.assert(!f.linkLive());
    keys.press(WatchUi.KEY_ENTER);
    Test.assert(view.isDetails() && !ctrl.isRecording());
    ctrl.applyHighPower(false);
    Test.assert(view.isDetails());
    keys.swipe(WatchUi.SWIPE_RIGHT);
    keys.onPreviousPage();
    Test.assert(view.isDetails());
    ctrl.applyHighPower(true);
    keys.press(WatchUi.KEY_ENTER);
    Test.assert(!view.isDetails() && !ctrl.isRecording());

    // That watch can now start again, and its details offer the setup link while a phone is connected.
    f = FaceSource.facts(ctrl.getSnapshot());
    Test.assertEqual(f.top(), Face.CONTROL_START);
    f.phoneConnected = true;
    Test.assert(f.linkLive());
    f.phoneConnected = false;
    Test.assert(!f.linkLive());

    // Taps: the grey control and open sky do nothing, a live control acts.
    keys.touch(midX, bottom[4]);
    keys.touch(midX, ds.screenHeight / 2);
    keys.touch(0, top[4]);
    Test.assert(!ctrl.isRecording());
    keys.touch(midX, top[4]);
    Test.assert(ctrl.isRecording() && !ctrl.isTouchLocked());
    view.showDetails(true);
    keys.touch(midX, bottom[4]);
    Test.assert(!view.isDetails() && ctrl.isRecording());
    keys.touch(midX, top[4]);
    Test.assert(ctrl.isTouchLocked());
    keys.touch(midX, bottom[4]);
    keys.touch(midX, top[4]);
    Test.assert(ctrl.isTouchLocked() && !view.isDetails() && ctrl.isRecording());
    ctrl.setTouchLock(false);
    keys.touch(ds.screenWidth - 1, bottom[4]);
    Test.assertEqual(ctrl.currentPhase(), VoiceProto.PHASE_STOPPING);
    testFinishStop(ctrl);

    // Opened from a surface the watch times out: enter starts nothing, back leaves.
    var blocked = new VoiceController(VoiceProto.LAUNCH_FROM_GLANCE);
    blocked.testStopTimer();
    var blockedKeys = new VoiceInputDelegate(blocked, new VoiceView(blocked));
    blockedKeys.press(WatchUi.KEY_ENTER);
    Test.assert(!blocked.isRecording());
    Test.assert(!blockedKeys.press(WatchUi.KEY_ESC));

    Storage.clearValues();
    logger.debug("Details in ready, retry after a microphone failure, and tap areas verified");
    return true;
}

(:test)
function testStaleFgCrashDrainAndHelloAutoLink(logger as Test.Logger) as Boolean {
    Storage.clearValues();
    var now = Time.now().value();

    // Alive foreground heartbeat (< 300s) vs stale heartbeat after crash/reboot/kill
    Test.assert(VoiceBgService.isFgHeartbeatAlive(1, now - 30, now));
    Test.assert(!VoiceBgService.isFgHeartbeatAlive(0, now - 30, now));
    Test.assert(!VoiceBgService.isFgHeartbeatAlive(1, now - 301, now));
    Test.assert(!VoiceBgService.isFgHeartbeatAlive(1, 0, now));

    // Idle SLVS hello reply {"a": -1, "v": 1, "z": [3974, -10498]} links watch + tz without advancing ring ack
    var ring = new VoiceStorageRing();
    var tx = new VoiceTransport();
    Test.assert(tx.handlePhoneData({ "a" => -1, "v" => 1, "z" => [3974, -10498] }, ring));
    Test.assertEqual(ring.ackedSeq(), -1);
    Test.assertEqual(tx.lastPhoneProtoVer(), 1);
    Test.assert(tx.lastAckEpoch() > 0);
    Test.assertEqual(tx.lastTzLat100(), 3974);
    Test.assertEqual(tx.lastTzLon100(), -10498);

    // BG doorbell ACK persists to K_BG_META immediately before TX (survives 30s ServiceDelegate watchdog)
    var bgSvc = new VoiceBgService();
    Test.assert(bgSvc.testPersistDoorbellAck(12, 20));
    var bgMeta = VoiceProto.readIntArray(VoiceProto.K_BG_META, 5);
    Test.assert(bgMeta != null);
    if (bgMeta != null) {
        Test.assertEqual(bgMeta[0], 12);
    }
    Test.assert(!bgSvc.testPersistDoorbellAck(12, 20));

    Storage.clearValues();
    logger.debug("Stale-FG crash-drain heartbeat guard, SLVS hello auto-link, and BG ACK pre-TX persistence verified");
    return true;
}

(:test)
function testSubRealtimeCaptureDetectionAndHonestPartialSeal(logger as Test.Logger) as Boolean {
    Storage.clearValues();
    var ring = new VoiceStorageRing();
    var eng = new VoiceCaptureEngine();
    var decOpts = { :offset => 18, :endianness => Lang.ENDIAN_BIG };

    // (a) Healthy 60s window (>= 70% of 3,600 B/s = 151,200 B): stays live and never stalls.
    // Feed 216,000 B (27 x 8,000 B chunks across 4 ticks -> 3,600 B/s)
    eng.testEnterRunning(10, -420);
    var chunk8k = new [8000]b;
    for (var i = 0; i < 27; i++) {
        eng.testCallbacks().onData(chunk8k);
        if ((i % 7) == 6) {
            eng.tick(ring);
        }
    }
    eng.tick(ring);
    eng.testBackdateTimers(60000, 60000);
    eng.tick(ring);
    Test.assert(eng.hasLiveAudio());
    Test.assert(!eng.isStalled());
    Test.assert(!eng.isRateDegraded());
    Test.assertEqual(eng.getState(), VoiceCaptureEngine.CAP_RUNNING);

    // (b) Degraded 60s window (~50% realtime = 108,000 B in 60s < 151,200 B):
    // sets isRateDegraded/isStalled, triggers clean stop+seal with FLAG_SEG_PARTIAL and honest relMs (~30s),
    // and persists isRateDegraded across a trickle chunk.
    Storage.clearValues();
    var ring2 = new VoiceStorageRing();
    var eng2 = new VoiceCaptureEngine();
    eng2.testEnterRunning(11, -420);
    // 13 x 8,000 B + 1 x 4,000 B = 108,000 B (exact 30,000 ms of 3,600 B/s audio in 60,000 ms wall time)
    for (var j = 0; j < 13; j++) {
        eng2.testCallbacks().onData(chunk8k);
        if ((j % 7) == 6) {
            eng2.tick(ring2);
        }
    }
    eng2.testCallbacks().onData(new [4000]b);
    eng2.tick(ring2);
    eng2.testBackdateTimers(60000, 60000);
    eng2.tick(ring2);
    Test.assert(eng2.isRateDegraded());
    Test.assert(eng2.isStalled());
    Test.assert(!eng2.hasLiveAudio());
    Test.assertEqual(eng2.getState(), VoiceCaptureEngine.CAP_STOPPING);

    // Trickle chunk arriving while stopping must NOT clear _rateDegraded
    eng2.testCallbacks().onData(new [512]b);
    eng2.testCallbacks().onComplete();
    Test.assert(eng2.tick(ring2));
    Test.assert(eng2.isRateDegraded());
    Test.assert(eng2.isStalled());

    var lastSeq2 = ring2.headSeq() - 1;
    Test.assert(lastSeq2 >= 0);
    var closing2 = ring2.readSlab(lastSeq2) as ByteArray;
    Test.assert((closing2[5] & VoiceProto.FLAG_SEG_END) != 0);
    Test.assert((closing2[5] & VoiceProto.FLAG_SEG_PARTIAL) != 0);
    var closingRelMs2 = closing2.decodeNumber(Lang.NUMBER_FORMAT_UINT32, decOpts).toNumber();
    // 108,512 B / 3,600 B/s = 30,142 ms (not 60,000 ms!)
    Test.assert(closingRelMs2 >= 29500 && closingRelMs2 <= 31500);

    // (c) Short-at-seal check: 300s elapsed with ~75% audio bytes (806,000 B < 85% = 918,000 B)
    // soft-rotates cleanly in CAP_RUNNING with FLAG_SEG_PARTIAL and honest audio-derived relMs (~223,888 ms)
    // without calling Capture.stop() or re-initializing Audio.Capture.
    Storage.clearValues();
    var ring3 = new VoiceStorageRing();
    var eng3 = new VoiceCaptureEngine();
    eng3.testEnterRunning(12, -420);
    // 100 x 8,000 B (97 full slabs) + 1 x 6,000 B staged tail (< 8,192 B) = 806,000 B (~223,888 ms at 3,600 B/s)
    for (var k = 0; k < 100; k++) {
        eng3.testCallbacks().onData(chunk8k);
        if ((k % 7) == 6) {
            eng3.tick(ring3);
        }
    }
    eng3.testCallbacks().onData(new [6000]b);
    eng3.tick(ring3);
    // Backdate ONLY _segStartMs by 300s (leaving _rateWinMs fresh) to exercise seal-time guard directly
    eng3.testBackdateTimers(300000, 0);
    Test.assert(eng3.tick(ring3));
    Test.assertEqual(eng3.getState(), VoiceCaptureEngine.CAP_RUNNING);
    Test.assertEqual(eng3.segId(), 13);
    Test.assertEqual(eng3.segsCompleted(), 1);
    Test.assertEqual(eng3.reinitCount(), 0);

    var lastSeq3 = ring3.headSeq() - 1;
    Test.assert(lastSeq3 >= 0);
    var closing3 = ring3.readSlab(lastSeq3) as ByteArray;
    Test.assert((closing3[5] & VoiceProto.FLAG_SEG_END) != 0);
    Test.assert((closing3[5] & VoiceProto.FLAG_SEG_PARTIAL) != 0);
    var closingRelMs3 = closing3.decodeNumber(Lang.NUMBER_FORMAT_UINT32, decOpts).toNumber();
    // 806,000 B / 3,600 B/s = 223,888 ms (not 300,000 ms!)
    Test.assert(closingRelMs3 >= 223000 && closingRelMs3 <= 225000);

    Storage.clearValues();
    logger.debug("Sub-realtime byte-rate stall detection & honest partial seal verified (closing2=" + closingRelMs2 + "ms closing3=" + closingRelMs3 + "ms)");
    return true;
}

(:test)
function testContinuousSoftRotationAndSafetyValve(logger as Test.Logger) as Boolean {
    Storage.clearValues();
    var ring = new VoiceStorageRing();
    var eng = new VoiceCaptureEngine();
    var decOpts = { :offset => 6, :endianness => Lang.ENDIAN_BIG };
    var relOpts = { :offset => 18, :endianness => Lang.ENDIAN_BIG };
    var chunk8k = new [8000]b;

    // 1. Healthy 5-minute soft-rotation: stays CAP_RUNNING with 0 re-inits, emits non-partial FLAG_SEG_END,
    // increments segId 20 -> 21, and stamps FLAG_SEG_START on the first slab of seg 21.
    eng.testEnterRunning(20, -420);
    for (var i = 0; i < 135; i++) {
        eng.testCallbacks().onData(chunk8k);
        if ((i % 7) == 6) {
            eng.tick(ring);
            if (ring.pendingCount() >= 8) {
                ring.onAckConfirmed(ring.headSeq() - 1);
            }
        }
    }
    eng.tick(ring);
    Test.assert(ring.hasStagedAudio());
    eng.testBackdateTimers(300000, 0);
    Test.assert(eng.tick(ring));
    Test.assertEqual(eng.getState(), VoiceCaptureEngine.CAP_RUNNING);
    Test.assertEqual(eng.segId(), 21);
    Test.assertEqual(eng.segsCompleted(), 1);
    Test.assertEqual(eng.reinitCount(), 0);
    Test.assert(eng.hasLiveAudio());

    var sealSeq = ring.headSeq() - 1;
    var sealSlab = ring.readSlab(sealSeq) as ByteArray;
    Test.assertEqual(sealSlab.decodeNumber(Lang.NUMBER_FORMAT_UINT16, decOpts).toNumber(), 20);
    Test.assert((sealSlab[5] & VoiceProto.FLAG_SEG_END) != 0);
    Test.assert((sealSlab[5] & VoiceProto.FLAG_SEG_PARTIAL) == 0);
    var sealRelMs = sealSlab.decodeNumber(Lang.NUMBER_FORMAT_UINT32, relOpts).toNumber();
    Test.assert(sealRelMs >= 299000 && sealRelMs <= 305000);

    // Next audio chunks open seg 21 with FLAG_SEG_START
    eng.testCallbacks().onData(chunk8k);
    eng.testCallbacks().onData(new [1000]b);
    eng.testCallbacks().onData(new [1000]b); // the full stage goes out with the next chunk
    eng.tick(ring);
    var seg21Slab = ring.readSlab(sealSeq + 1) as ByteArray;
    Test.assertEqual(seg21Slab.decodeNumber(Lang.NUMBER_FORMAT_UINT16, decOpts).toNumber(), 21);
    Test.assert((seg21Slab[5] & VoiceProto.FLAG_SEG_START) != 0);

    // 2. Two-stage safety valve: 1st degraded window attempts settled re-init (CAP_STOPPING -> CAP_SETTLING),
    // 2nd consecutive degraded window stops cleanly with END_MIC_ERROR (-> CAP_IDLE).
    Storage.clearValues();
    var ring2 = new VoiceStorageRing();
    var eng2 = new VoiceCaptureEngine();
    eng2.testEnterRunning(30, -420);
    eng2.testCallbacks().onData(new [20000]b);
    eng2.tick(ring2);
    eng2.testBackdateTimers(60000, 60000);
    eng2.tick(ring2);
    Test.assertEqual(eng2.degradedStreak(), 1);
    Test.assertEqual(eng2.getState(), VoiceCaptureEngine.CAP_STOPPING);
    eng2.testCallbacks().onComplete();
    Test.assert(eng2.tick(ring2));
    Test.assertEqual(eng2.getState(), VoiceCaptureEngine.CAP_SETTLING);

    eng2.testReenterRunningPreservingStreak(31, -420);
    eng2.testCallbacks().onData(new [20000]b);
    eng2.tick(ring2);
    eng2.testBackdateTimers(60000, 60000);
    eng2.tick(ring2);
    Test.assertEqual(eng2.degradedStreak(), 2);
    Test.assertEqual(eng2.stopEndReason(), VoiceProto.END_MIC_ERROR);
    Test.assertEqual(eng2.getState(), VoiceCaptureEngine.CAP_STOPPING);
    eng2.testCallbacks().onComplete();
    Test.assert(eng2.tick(ring2));
    Test.assert(!eng2.isRecording());
    Test.assertEqual(eng2.getState(), VoiceCaptureEngine.CAP_IDLE);

    Storage.clearValues();
    logger.debug("Continuous soft-rotation (0 re-inits) and 2-stage safety valve verified");
    return true;
}

(:debug)
function testOggCrcFull(page as ByteArray, startOff as Number, pageLen as Number) as Number {
    var crc = 0;
    for (var i = 0; i < pageLen; i++) {
        var b = (i >= 22 && i <= 25) ? 0 : (page[startOff + i] & 0xFF);
        crc = crc ^ (b << 24);
        for (var bit = 0; bit < 8; bit++) {
            var neg = (crc < 0);
            crc = crc << 1;
            if (neg) {
                crc = crc ^ 0x04C11DB7;
            }
        }
    }
    return crc;
}

(:debug)
function testBuildSyntheticOggPage(htype as Number, gran as Long, serial as Number, seq as Number, payload as ByteArray) as ByteArray {
    var plen = payload.size();
    var nseg = (plen / 255) + 1;
    var page = new [27 + nseg + plen]b;
    page[0] = 0x4F; // 'O'
    page[1] = 0x67; // 'g'
    page[2] = 0x67; // 'g'
    page[3] = 0x53; // 'S'
    page[4] = 0x00;
    page[5] = htype & 0xFF;
    for (var g = 0; g < 8; g++) {
        page[6 + g] = ((gran >> (g * 8)) & 0xFFl).toNumber();
    }
    for (var s = 0; s < 4; s++) {
        page[14 + s] = (serial >> (s * 8)) & 0xFF;
        page[18 + s] = (seq >> (s * 8)) & 0xFF;
    }
    page[26] = nseg & 0xFF;
    var rem = plen;
    for (var l = 0; l < nseg; l++) {
        if (rem >= 255) {
            page[27 + l] = 255;
            rem -= 255;
        } else {
            page[27 + l] = rem;
            rem = 0;
        }
    }
    for (var p = 0; p < plen; p++) {
        page[27 + nseg + p] = payload[p];
    }
    var crc = testOggCrcFull(page, 0, page.size());
    for (var c = 0; c < 4; c++) {
        page[22 + c] = (crc >> (c * 8)) & 0xFF;
    }
    return page;
}

(:debug)
function testReassembleSegFromRing(ring as VoiceStorageRing, targetSegId as Number) as Dictionary {
    var segOpts = { :offset => 6, :endianness => Lang.ENDIAN_BIG };
    var out = new [0]b;
    var sawStart = false;
    var sawEnd = false;
    var ends = 0;
    var count = 0;
    var head = ring.headSeq();
    var seqOpts = { :offset => 8, :endianness => Lang.ENDIAN_BIG };
    for (var seq = (head > VoiceProto.RING_CAP) ? (head - VoiceProto.RING_CAP) : 0; seq < head; seq++) {
        var slab = ring.readSlab(seq);
        if (slab == null) {
            continue;
        }
        Test.assertEqual(slab.decodeNumber(Lang.NUMBER_FORMAT_UINT32, seqOpts).toNumber(), seq);
        var sid = slab.decodeNumber(Lang.NUMBER_FORMAT_UINT16, segOpts).toNumber();
        if (sid != targetSegId) {
            continue;
        }
        if (count == 0) {
            sawStart = ((slab[5] & VoiceProto.FLAG_SEG_START) != 0);
        }
        sawEnd = ((slab[5] & VoiceProto.FLAG_SEG_END) != 0);
        if (sawEnd) {
            ends++;
        }
        out.addAll(slab.slice(VoiceProto.HDR_SIZE, slab.size()));
        count++;
    }
    Test.assert(ends <= 1);
    Test.assert(ends == 0 || sawEnd); // the one FLAG_SEG_END is on the last slab
    return { "bytes" => out, "start" => sawStart, "end" => sawEnd, "count" => count };
}

(:debug)
function testVerifyStandaloneOgg(blob as ByteArray, expectMinPages as Number, expectEos as Boolean, expectFirstAudioGran as Long) as Number {
    var pos = 0;
    var len = blob.size();
    var pageIdx = 0;
    var lastHtype = 0;
    while (pos < len) {
        Test.assert((pos + 27) <= len);
        Test.assertEqual(blob[pos], 0x4F);
        Test.assertEqual(blob[pos + 1], 0x67);
        Test.assertEqual(blob[pos + 2], 0x67);
        Test.assertEqual(blob[pos + 3], 0x53);
        Test.assertEqual(blob[pos + 4], 0x00);

        var htype = blob[pos + 5] & 0xFF;
        var gran = 0l;
        for (var g = 7; g >= 0; g--) {
            gran = (gran << 8) | ((blob[pos + 6 + g] & 0xFF).toLong());
        }
        var pSeq = (blob[pos + 18] & 0xFF) |
                   ((blob[pos + 19] & 0xFF) << 8) |
                   ((blob[pos + 20] & 0xFF) << 16) |
                   ((blob[pos + 21] & 0xFF) << 24);
        var storedCrc = (blob[pos + 22] & 0xFF) |
                        ((blob[pos + 23] & 0xFF) << 8) |
                        ((blob[pos + 24] & 0xFF) << 16) |
                        ((blob[pos + 25] & 0xFF) << 24);
        var nseg = blob[pos + 26] & 0xFF;
        var bodyLen = 0;
        for (var l = 0; l < nseg; l++) {
            bodyLen += blob[pos + 27 + l] & 0xFF;
        }
        var pageLen = 27 + nseg + bodyLen;
        Test.assert((pos + pageLen) <= len);

        var calcCrc = testOggCrcFull(blob, pos, pageLen);
        Test.assertEqual(storedCrc, calcCrc);
        Test.assertEqual(pSeq, pageIdx);
        if (pageIdx == 0) {
            Test.assert((htype & 0x02) != 0); // BOS OpusHead
            Test.assertEqual(gran, 0l);
            Test.assertEqual(blob[pos + 27 + nseg], 0x4F); // 'O'
            Test.assertEqual(blob[pos + 27 + nseg + 1], 0x70); // 'p'
        } else if (pageIdx == 1) {
            Test.assertEqual(htype, 0); // OpusTags
            Test.assertEqual(gran, 0l);
        } else if (pageIdx == 2) {
            Test.assertEqual(gran, expectFirstAudioGran);
        }

        lastHtype = htype;
        pos += pageLen;
        pageIdx++;
    }
    Test.assertEqual(pos, len);
    Test.assert(pageIdx >= expectMinPages);
    if (expectEos) {
        Test.assert((lastHtype & 0x04) != 0);
    }
    return pageIdx;
}

(:test)
function testOggSplitterBitExactCrcAndRebase(logger as Test.Logger) as Boolean {
    Storage.clearValues();
    var ring = new VoiceStorageRing();
    var eng = new VoiceCaptureEngine();
    eng.testEnterRunning(40, -420);

    // Build RFC 7845 OpusHead (19B) + OpusTags (16B) + audio pages with >20h 64-bit granule offset (> 2^31!)
    var opusHead = [0x4F, 0x70, 0x75, 0x73, 0x48, 0x65, 0x61, 0x64, 1, 1, 0x38, 0x01, 0x80, 0x3E, 0, 0, 0, 0, 0]b;
    var opusTags = [0x4F, 0x70, 0x75, 0x73, 0x54, 0x61, 0x67, 0x73, 4, 0, 0, 0, 0x74, 0x65, 0x73, 0x74]b;
    var serial = 0x12345678;

    var p0 = testBuildSyntheticOggPage(0x02, 0l, serial, 0, opusHead);
    var p1 = testBuildSyntheticOggPage(0x00, 0l, serial, 1, opusTags);

    // 400B audio payloads with deterministic bytes
    var audA = new [400]b;
    var audB = new [420]b;
    var audC = new [450]b;
    var audD = new [380]b;
    for (var i = 0; i < 380; i++) {
        audA[i] = (i * 3 + 1) & 0xFF;
        audB[i] = (i * 5 + 2) & 0xFF;
        audC[i] = (i * 7 + 3) & 0xFF;
        audD[i] = (i * 11 + 4) & 0xFF;
    }

    // 20-hour 64-bit granule base (3,456,000,000 > 2^31) to prove zero 32-bit overflow across 20h+ runs!
    var gran20h = 3456000000l;
    var p2 = testBuildSyntheticOggPage(0x00, 48000l, serial, 2, audA);
    var p3 = testBuildSyntheticOggPage(0x00, gran20h, serial, 3, audB);
    var p4 = testBuildSyntheticOggPage(0x00, gran20h + 48000l, serial, 4, audC);
    var p5 = testBuildSyntheticOggPage(0x00, gran20h + 96000l, serial, 5, audD);
    var p6 = testBuildSyntheticOggPage(0x00, gran20h + 144000l, serial, 6, audA);

    // Feed p0 + p1 + p2 split across awkward mid-header / mid-lacing boundaries (17B, 19B, rest)
    var stream1 = new [0]b;
    stream1.addAll(p0);
    stream1.addAll(p1);
    stream1.addAll(p2);
    eng.testCallbacks().onData(stream1.slice(0, 17));
    eng.testCallbacks().onData(stream1.slice(17, 36));
    eng.testCallbacks().onData(stream1.slice(36, 80));
    eng.testCallbacks().onData(stream1.slice(80, stream1.size()));
    Test.assert(!eng.tick(ring));
    Test.assert(eng.testOggSplitter().isActive());
    Test.assert(eng.testOggSplitter().isHeaderReady());

    // Trigger 5-minute soft-rotation #1: p3 closes seg 40 with EOS, and p4 starts seg 41 with rebased gran=48000!
    eng.testBackdateTimers(300000, 0);
    var stream2 = new [0]b;
    stream2.addAll(p3);
    stream2.addAll(p4);
    eng.testCallbacks().onData(stream2.slice(0, 31)); // straddles p3 header+lacing
    eng.testCallbacks().onData(stream2.slice(31, stream2.size()));
    Test.assert(eng.tick(ring));
    Test.assertEqual(eng.segId(), 41);
    Test.assertEqual(eng.segsCompleted(), 1);
    Test.assertEqual(eng.reinitCount(), 0);
    Test.assert(eng.testOggSplitter().isRebasing());

    // Trigger 5-minute soft-rotation #2: p5 closes seg 41 with EOS (rebased gran=96000, seq=3)
    eng.testBackdateTimers(300000, 0);
    eng.testCallbacks().onData(p5);
    Test.assert(eng.tick(ring));
    Test.assertEqual(eng.segId(), 42);
    Test.assertEqual(eng.segsCompleted(), 2);
    Test.assert(eng.testOggSplitter().isPendingHeaderEmit());

    // Feed p6 into seg 42, then user-stop cleanly (CAP_STOPPING + onComplete) -> seg 42 seals with rebased gran=48000
    eng.testCallbacks().onData(p6);
    eng.tick(ring);
    Test.assert(!eng.testOggSplitter().isPendingHeaderEmit());
    eng.stopSession(VoiceProto.END_USER_STOP);
    eng.testCallbacks().onComplete();
    Test.assert(eng.tick(ring));
    Test.assert(!eng.isRecording());
    Test.assertEqual(eng.segsCompleted(), 3);

    // Verify all 3 reassembled segments are standalone RFC 7845 Ogg Opus files with bit-exact CRC-32!
    var r40 = testReassembleSegFromRing(ring, 40);
    Test.assert(r40["start"] as Boolean);
    Test.assert(r40["end"] as Boolean);
    var n40 = testVerifyStandaloneOgg(r40["bytes"] as ByteArray, 4, true, 48000l);

    var r41 = testReassembleSegFromRing(ring, 41);
    Test.assert(r41["start"] as Boolean);
    Test.assert(r41["end"] as Boolean);
    var n41 = testVerifyStandaloneOgg(r41["bytes"] as ByteArray, 4, true, 48000l);

    var r42 = testReassembleSegFromRing(ring, 42);
    Test.assert(r42["start"] as Boolean);
    Test.assert(r42["end"] as Boolean);
    var n42 = testVerifyStandaloneOgg(r42["bytes"] as ByteArray, 3, false, 48000l);

    // Verify stopping IMMEDIATELY after a soft-rotation (before any audio of the next seg arrives)
    // emits ZERO header-only empty segments!
    Storage.clearValues();
    var ringEmpty = new VoiceStorageRing();
    var engEmpty = new VoiceCaptureEngine();
    engEmpty.testEnterRunning(50, -420);
    engEmpty.testCallbacks().onData(stream1);
    engEmpty.tick(ringEmpty);
    engEmpty.testBackdateTimers(300000, 0);
    engEmpty.testCallbacks().onData(p3);
    Test.assert(engEmpty.tick(ringEmpty));
    Test.assertEqual(engEmpty.segId(), 51);
    Test.assert(engEmpty.testOggSplitter().isPendingHeaderEmit());
    engEmpty.stopSession(VoiceProto.END_USER_STOP);
    engEmpty.testCallbacks().onComplete();
    Test.assert(!engEmpty.tick(ringEmpty)); // no empty seg 51 sealed!
    var r51 = testReassembleSegFromRing(ringEmpty, 51);
    Test.assertEqual(r51["count"] as Number, 0);

    // Verify 5s forced soft-rotation mid-page drops only the interrupted tail and still starts the
    // rotated segment cleanly at byte 0 with BOS OpusHead + OpusTags + next valid Ogg page!
    Storage.clearValues();
    var ringMid = new VoiceStorageRing();
    var engMid = new VoiceCaptureEngine();
    engMid.testEnterRunning(60, -420);
    engMid.testCallbacks().onData(stream1);
    engMid.tick(ringMid);
    // Feed first half of p3 (leaving splitter mid-page in OGG_BODY), then hit 305s forced fallback
    engMid.testCallbacks().onData(p3.slice(0, 120));
    engMid.tick(ringMid);
    engMid.testBackdateTimers(305500, 0);
    Test.assert(engMid.tick(ringMid));
    Test.assertEqual(engMid.segId(), 61);
    // Feed remaining tail of p3 + p4 -> seg 61 must drop p3 tail and start cleanly with OpusHead + p4!
    var tailAndNext = new [0]b;
    tailAndNext.addAll(p3.slice(120, p3.size()));
    tailAndNext.addAll(p4);
    engMid.testCallbacks().onData(tailAndNext);
    engMid.tick(ringMid);
    engMid.stopSession(VoiceProto.END_USER_STOP);
    engMid.testCallbacks().onComplete();
    Test.assert(engMid.tick(ringMid));
    var r61 = testReassembleSegFromRing(ringMid, 61);
    Test.assert(r61["start"] as Boolean);
    Test.assert(r61["end"] as Boolean);
    testVerifyStandaloneOgg(r61["bytes"] as ByteArray, 3, false, 48000l);

    Storage.clearValues();
    logger.debug("Ogg Opus page-boundary splitter & GF(2) CRC-32 rebase verified (pages=" + n40 + "/" + n41 + "/" + n42 + ", 20h Long granule, 0 empty tails, mid-page fallback clean)");
    return true;
}

(:debug)
function testBuildFastOggPage(htype as Number, gran as Long, serial as Number, seq as Number, payload as ByteArray) as ByteArray {
    var plen = payload.size();
    var nseg = (plen / 255) + 1;
    var hdr = new [27 + nseg]b;
    hdr[0] = 0x4F;
    hdr[1] = 0x67;
    hdr[2] = 0x67;
    hdr[3] = 0x53;
    hdr[4] = 0x00;
    hdr[5] = htype & 0xFF;
    for (var g = 0; g < 8; g++) {
        hdr[6 + g] = ((gran >> (g * 8)) & 0xFFl).toNumber();
    }
    for (var s = 0; s < 4; s++) {
        hdr[14 + s] = (serial >> (s * 8)) & 0xFF;
        hdr[18 + s] = (seq >> (s * 8)) & 0xFF;
    }
    hdr[26] = nseg & 0xFF;
    var rem = plen;
    for (var l = 0; l < nseg; l++) {
        if (rem >= 255) {
            hdr[27 + l] = 255;
            rem -= 255;
        } else {
            hdr[27 + l] = rem;
            rem = 0;
        }
    }
    hdr.addAll(payload);
    return hdr;
}

(:test)
function testOggGranuleShortWindowLabelling(logger as Test.Logger) as Boolean {
    var opusHead = [0x4F, 0x70, 0x75, 0x73, 0x48, 0x65, 0x61, 0x64, 1, 1, 0x38, 0x01, 0x80, 0x3E, 0, 0, 0, 0, 0]b;
    var opusTags = [0x4F, 0x70, 0x75, 0x73, 0x54, 0x61, 0x67, 0x73, 4, 0, 0, 0, 0x74, 0x65, 0x73, 0x74]b;
    var serial = 0x2468ACE0;
    var p0 = testBuildSyntheticOggPage(0x02, 0l, serial, 0, opusHead);
    var p1 = testBuildSyntheticOggPage(0x00, 0l, serial, 1, opusTags);
    var relOpts = { :offset => 18, :endianness => Lang.ENDIAN_BIG };

    // (a) Short 278s Ogg window with realistic high byte count (~1,009 KB = 93.4% of 3,600 B/s * 300s,
    // well above the 85% byte-rate fallback): MUST seal with FLAG_SEG_PARTIAL and relMs == 278,000.
    Storage.clearValues();
    var ringShort = new VoiceStorageRing();
    var engShort = new VoiceCaptureEngine();
    engShort.testEnterRunning(70, -420);
    engShort.testCallbacks().onData(p0);
    engShort.testCallbacks().onData(p1);
    engShort.tick(ringShort);

    var bigPayload = new [8136]b;
    for (var idx = 0; idx < 123; idx++) {
        var granStep = ((idx + 1).toLong()) * 96000l;
        engShort.testCallbacks().onData(testBuildFastOggPage(0x00, granStep, serial, idx + 2, bigPayload));
        if ((idx % 4) == 3) {
            engShort.tick(ringShort);
            if (ringShort.pendingCount() >= 8) {
                ringShort.onAckConfirmed(ringShort.headSeq() - 1);
            }
        }
    }
    engShort.tick(ringShort);
    if (ringShort.pendingCount() >= 8) {
        ringShort.onAckConfirmed(ringShort.headSeq() - 1);
    }
    engShort.testBackdateTimers(300000, 0);
    engShort.testCallbacks().onData(testBuildFastOggPage(0x00, 13344000l, serial, 125, new [1200]b));
    Test.assert(engShort.tick(ringShort));
    Test.assertEqual(engShort.getState(), VoiceCaptureEngine.CAP_RUNNING);
    Test.assertEqual(engShort.segId(), 71);
    Test.assertEqual(engShort.reinitCount(), 0);

    var shortSlab = ringShort.readSlab(ringShort.headSeq() - 1) as ByteArray;
    Test.assert((shortSlab[5] & VoiceProto.FLAG_SEG_END) != 0);
    Test.assert((shortSlab[5] & VoiceProto.FLAG_SEG_PARTIAL) != 0);
    var shortRelMs = shortSlab.decodeNumber(Lang.NUMBER_FORMAT_UINT32, relOpts).toNumber();
    Test.assertEqual(shortRelMs, 278000);

    // (b) seg 0 warmup (298s in 300.5s), rebased full (300s in 300s), rebased tolerance twin (296s in 300s),
    // threshold breach (294s in 300s), and delayed-rotation phone +2.5s dead-zone ceiling (298s in 304s -> 297,000).
    Storage.clearValues();
    var ringSeq = new VoiceStorageRing();
    var engSeq = new VoiceCaptureEngine();
    engSeq.testEnterRunning(80, -420);
    var smallAud = new [360]b;
    engSeq.testCallbacks().onData(p0);
    engSeq.testCallbacks().onData(p1);
    engSeq.testCallbacks().onData(testBuildSyntheticOggPage(0x00, 48000l, serial, 2, smallAud));
    engSeq.tick(ringSeq);

    // seg 80 (seg 0 warmup: 298s in 300.5s -> complete)
    engSeq.testBackdateTimers(300500, 0);
    engSeq.testCallbacks().onData(testBuildSyntheticOggPage(0x00, 14304000l, serial, 3, smallAud));
    Test.assert(engSeq.tick(ringSeq));
    var s80 = ringSeq.readSlab(ringSeq.headSeq() - 1) as ByteArray;
    Test.assert((s80[5] & VoiceProto.FLAG_SEG_END) != 0);
    Test.assert((s80[5] & VoiceProto.FLAG_SEG_PARTIAL) == 0);
    var r80 = s80.decodeNumber(Lang.NUMBER_FORMAT_UINT32, relOpts).toNumber();
    Test.assert(r80 >= 295000 && r80 <= 305000);

    // seg 81 (rebased steady-state 300s in 300s, low bytes -> proves Ogg granule beats byte proxy on quiet VBR too)
    var base81 = 14304000l;
    engSeq.testCallbacks().onData(testBuildSyntheticOggPage(0x00, base81 + 48000l, serial, 4, smallAud));
    engSeq.tick(ringSeq);
    engSeq.testBackdateTimers(300000, 0);
    engSeq.testCallbacks().onData(testBuildSyntheticOggPage(0x00, base81 + 14400000l, serial, 5, smallAud));
    Test.assert(engSeq.tick(ringSeq));
    var s81 = ringSeq.readSlab(ringSeq.headSeq() - 1) as ByteArray;
    Test.assert((s81[5] & VoiceProto.FLAG_SEG_END) != 0);
    Test.assert((s81[5] & VoiceProto.FLAG_SEG_PARTIAL) == 0);
    var r81 = s81.decodeNumber(Lang.NUMBER_FORMAT_UINT32, relOpts).toNumber();
    Test.assert(r81 >= 295000 && r81 <= 305000);

    // seg 82 (rebased 296s in 300s = 4s shortfall <= 5s tolerance -> complete)
    var base82 = base81 + 14400000l;
    engSeq.testCallbacks().onData(testBuildSyntheticOggPage(0x00, base82 + 48000l, serial, 6, smallAud));
    engSeq.tick(ringSeq);
    engSeq.testBackdateTimers(300000, 0);
    engSeq.testCallbacks().onData(testBuildSyntheticOggPage(0x00, base82 + 14208000l, serial, 7, smallAud));
    Test.assert(engSeq.tick(ringSeq));
    var s82 = ringSeq.readSlab(ringSeq.headSeq() - 1) as ByteArray;
    Test.assert((s82[5] & VoiceProto.FLAG_SEG_END) != 0);
    Test.assert((s82[5] & VoiceProto.FLAG_SEG_PARTIAL) == 0);
    var r82 = s82.decodeNumber(Lang.NUMBER_FORMAT_UINT32, relOpts).toNumber();
    Test.assert(r82 >= 295000 && r82 <= 305000);

    // seg 83 (rebased 294s in 300s = 6s shortfall > 5s tolerance -> partial, relMs == 294,000)
    var base83 = base82 + 14208000l;
    engSeq.testCallbacks().onData(testBuildSyntheticOggPage(0x00, base83 + 48000l, serial, 8, smallAud));
    engSeq.tick(ringSeq);
    engSeq.testBackdateTimers(300000, 0);
    engSeq.testCallbacks().onData(testBuildSyntheticOggPage(0x00, base83 + 14112000l, serial, 9, smallAud));
    Test.assert(engSeq.tick(ringSeq));
    var s83 = ringSeq.readSlab(ringSeq.headSeq() - 1) as ByteArray;
    Test.assert((s83[5] & VoiceProto.FLAG_SEG_END) != 0);
    Test.assert((s83[5] & VoiceProto.FLAG_SEG_PARTIAL) != 0);
    Test.assertEqual(s83.decodeNumber(Lang.NUMBER_FORMAT_UINT32, relOpts).toNumber(), 294000);

    // seg 84 (delayed rotation: 298s audio in 304s wall time -> capped at 297,000 so phone +2.5s stays _299 < _300)
    var base84 = base83 + 14112000l;
    engSeq.testCallbacks().onData(testBuildSyntheticOggPage(0x00, base84 + 48000l, serial, 10, smallAud));
    engSeq.tick(ringSeq);
    engSeq.testBackdateTimers(304000, 0);
    engSeq.testCallbacks().onData(testBuildSyntheticOggPage(0x00, base84 + 14304000l, serial, 11, smallAud));
    Test.assert(engSeq.tick(ringSeq));
    var s84 = ringSeq.readSlab(ringSeq.headSeq() - 1) as ByteArray;
    Test.assert((s84[5] & VoiceProto.FLAG_SEG_END) != 0);
    Test.assert((s84[5] & VoiceProto.FLAG_SEG_PARTIAL) != 0);
    Test.assertEqual(s84.decodeNumber(Lang.NUMBER_FORMAT_UINT32, relOpts).toNumber(), 297000);

    // (c) 20-hour 64-bit granule rebase (> 2^31): 271s audio in 301s wall time -> FLAG_SEG_PARTIAL + relMs == 271,000
    // with bit-exact standalone Ogg CRC-32 verification.
    Storage.clearValues();
    var ring20h = new VoiceStorageRing();
    var eng20h = new VoiceCaptureEngine();
    eng20h.testEnterRunning(90, -420);
    var gran20h = 3456000000l;
    eng20h.testCallbacks().onData(p0);
    eng20h.testCallbacks().onData(p1);
    eng20h.testCallbacks().onData(testBuildSyntheticOggPage(0x00, 48000l, serial, 2, smallAud));
    eng20h.tick(ring20h);
    eng20h.testBackdateTimers(300000, 0);
    eng20h.testCallbacks().onData(testBuildSyntheticOggPage(0x00, gran20h, serial, 3, smallAud));
    Test.assert(eng20h.tick(ring20h));

    eng20h.testCallbacks().onData(testBuildSyntheticOggPage(0x00, gran20h + 48000l, serial, 4, smallAud));
    eng20h.tick(ring20h);
    eng20h.testBackdateTimers(301000, 0);
    eng20h.testCallbacks().onData(testBuildSyntheticOggPage(0x00, gran20h + 13008000l, serial, 5, smallAud));
    Test.assert(eng20h.tick(ring20h));
    var s91 = ring20h.readSlab(ring20h.headSeq() - 1) as ByteArray;
    Test.assert((s91[5] & VoiceProto.FLAG_SEG_END) != 0);
    Test.assert((s91[5] & VoiceProto.FLAG_SEG_PARTIAL) != 0);
    Test.assertEqual(s91.decodeNumber(Lang.NUMBER_FORMAT_UINT32, relOpts).toNumber(), 271000);
    var r91 = testReassembleSegFromRing(ring20h, 91);
    Test.assert(r91["start"] as Boolean);
    Test.assert(r91["end"] as Boolean);
    testVerifyStandaloneOgg(r91["bytes"] as ByteArray, 4, true, 48000l);

    Storage.clearValues();
    logger.debug("Ogg granule short-window labelling verified (278s=" + shortRelMs + "ms, 298s/300s/296s complete, 294s/304s->297s/20h-271s short)");
    return true;
}

(:test)
function testOggGranuleEdgeCasesAndResets(logger as Test.Logger) as Boolean {
    var opusHead = [0x4F, 0x70, 0x75, 0x73, 0x48, 0x65, 0x61, 0x64, 1, 1, 0x38, 0x01, 0x80, 0x3E, 0, 0, 0, 0, 0]b;
    var opusTags = [0x4F, 0x70, 0x75, 0x73, 0x54, 0x61, 0x67, 0x73, 4, 0, 0, 0, 0x74, 0x65, 0x73, 0x74]b;
    var serial = 0x13579BDF;
    var p0 = testBuildSyntheticOggPage(0x02, 0l, serial, 0, opusHead);
    var p1 = testBuildSyntheticOggPage(0x00, 0l, serial, 1, opusTags);
    var smallAud = new [360]b;
    var relOpts = { :offset => 18, :endianness => Lang.ENDIAN_BIG };

    // (a) CAP_STOPPING drain loop + continuation page (gran == -1l):
    // queued 4,254,264l (88,630 ms) page + continuation page drained during CAP_STOPPING must report exact 88,630 ms.
    Storage.clearValues();
    var ringStop = new VoiceStorageRing();
    var engStop = new VoiceCaptureEngine();
    engStop.testEnterRunning(100, -420);
    engStop.testCallbacks().onData(p0);
    engStop.testCallbacks().onData(p1);
    engStop.testCallbacks().onData(testBuildSyntheticOggPage(0x00, 48000l, serial, 2, smallAud));
    engStop.tick(ringStop);
    engStop.testBackdateTimers(124000, 0);
    engStop.stopSession(VoiceProto.END_USER_STOP);
    // Queue 8 filler pages, which one tick drains, followed by the 4,254,264l (88,630 ms) page + continuation
    // page (-1l), so the clip closes on the next tick.
    var tinyAud = new [16]b;
    for (var fi = 0; fi < 8; fi++) {
        engStop.testCallbacks().onData(testBuildSyntheticOggPage(0x00, ((fi + 2).toLong()) * 48000l, serial, 3 + fi, tinyAud));
    }
    engStop.testCallbacks().onData(testBuildSyntheticOggPage(0x00, 4254264l, serial, 11, smallAud));
    engStop.testCallbacks().onData(testBuildSyntheticOggPage(0x01, -1l, serial, 12, smallAud));
    engStop.testCallbacks().onComplete();
    Test.assert(!engStop.tick(ringStop));
    Test.assert(engStop.tick(ringStop));
    var s100 = ringStop.readSlab(ringStop.headSeq() - 1) as ByteArray;
    Test.assert((s100[5] & VoiceProto.FLAG_SEG_END) != 0);
    Test.assert((s100[5] & VoiceProto.FLAG_SEG_PARTIAL) != 0);
    Test.assertEqual(s100.decodeNumber(Lang.NUMBER_FORMAT_UINT32, relOpts).toNumber(), 88630);

    // (b) Pre-page reset after clean EOS rotation (completeRotation):
    // immediately after rotation, segAudioDurationMs() == 0; sealing next seg after >5s with 0 completed audio pages
    // must report relMs == 0 (never inheriting seg 110's 300,000 ms).
    Storage.clearValues();
    var ringRot = new VoiceStorageRing();
    var engRot = new VoiceCaptureEngine();
    engRot.testEnterRunning(110, -420);
    engRot.testCallbacks().onData(p0);
    engRot.testCallbacks().onData(p1);
    engRot.testCallbacks().onData(testBuildSyntheticOggPage(0x00, 48000l, serial, 2, smallAud));
    engRot.tick(ringRot);
    engRot.testBackdateTimers(300000, 0);
    engRot.testCallbacks().onData(testBuildSyntheticOggPage(0x00, 14400000l, serial, 3, smallAud));
    Test.assert(engRot.tick(ringRot));
    Test.assertEqual(engRot.segId(), 111);
    Test.assertEqual(engRot.testOggSplitter().segAudioDurationMs(), 0);

    // Feed only the first 100 bytes of seg 111's first audio page (emits cached header + incomplete page body)
    var nextPage = testBuildSyntheticOggPage(0x00, 14448000l, serial, 4, smallAud);
    engRot.testCallbacks().onData(nextPage.slice(0, 100));
    engRot.tick(ringRot);
    Test.assertEqual(engRot.testOggSplitter().segAudioDurationMs(), 0);
    engRot.testBackdateTimers(10000, 0);
    engRot.stopSession(VoiceProto.END_USER_STOP);
    engRot.testCallbacks().onComplete();
    Test.assert(engRot.tick(ringRot));
    var s111 = ringRot.readSlab(ringRot.headSeq() - 1) as ByteArray;
    Test.assert((s111[5] & VoiceProto.FLAG_SEG_END) != 0);
    Test.assert((s111[5] & VoiceProto.FLAG_SEG_PARTIAL) != 0);
    Test.assertEqual(s111.decodeNumber(Lang.NUMBER_FORMAT_UINT32, relOpts).toNumber(), 0);

    // (c) Pre-page reset after forced 5s mid-page soft-rotation (forcePrepareNextSegment + _dropUntilNextPage):
    Storage.clearValues();
    var ringForce = new VoiceStorageRing();
    var engForce = new VoiceCaptureEngine();
    engForce.testEnterRunning(120, -420);
    engForce.testCallbacks().onData(p0);
    engForce.testCallbacks().onData(p1);
    engForce.testCallbacks().onData(testBuildSyntheticOggPage(0x00, 13344000l, serial, 2, smallAud));
    var midPage = testBuildSyntheticOggPage(0x00, 13392000l, serial, 3, smallAud);
    engForce.testCallbacks().onData(midPage.slice(0, 100));
    engForce.tick(ringForce);
    engForce.testBackdateTimers(305500, 0);
    Test.assert(engForce.tick(ringForce));
    Test.assertEqual(engForce.segId(), 121);
    var s120 = ringForce.readSlab(ringForce.headSeq() - 1) as ByteArray;
    Test.assert((s120[5] & VoiceProto.FLAG_SEG_END) != 0);
    Test.assert((s120[5] & VoiceProto.FLAG_SEG_PARTIAL) != 0);
    Test.assertEqual(s120.decodeNumber(Lang.NUMBER_FORMAT_UINT32, relOpts).toNumber(), 278000);
    // Immediately after forcePrepareNextSegment(), segAudioDurationMs() must be 0
    Test.assertEqual(engForce.testOggSplitter().segAudioDurationMs(), 0);

    // Finish dropped tail + feed only partial first page of seg 121 (0 completed pages)
    var postDrop = testBuildSyntheticOggPage(0x00, 13440000l, serial, 4, smallAud);
    var dropAndPartial = new [0]b;
    dropAndPartial.addAll(midPage.slice(100, midPage.size()));
    dropAndPartial.addAll(postDrop.slice(0, 80));
    engForce.testCallbacks().onData(dropAndPartial);
    engForce.tick(ringForce);
    Test.assertEqual(engForce.testOggSplitter().segAudioDurationMs(), 0);
    engForce.testBackdateTimers(10000, 0);
    engForce.stopSession(VoiceProto.END_USER_STOP);
    engForce.testCallbacks().onComplete();
    Test.assert(engForce.tick(ringForce));
    var s121 = ringForce.readSlab(ringForce.headSeq() - 1) as ByteArray;
    Test.assert((s121[5] & VoiceProto.FLAG_SEG_END) != 0);
    Test.assert((s121[5] & VoiceProto.FLAG_SEG_PARTIAL) != 0);
    Test.assertEqual(s121.decodeNumber(Lang.NUMBER_FORMAT_UINT32, relOpts).toNumber(), 0);

    // (d) Zero-body Ogg EOS page rotation (finishPageHeader _payloadRem == 0):
    Storage.clearValues();
    var ringZero = new VoiceStorageRing();
    var engZero = new VoiceCaptureEngine();
    engZero.testEnterRunning(130, -420);
    engZero.testCallbacks().onData(p0);
    engZero.testCallbacks().onData(p1);
    engZero.testCallbacks().onData(testBuildSyntheticOggPage(0x00, 48000l, serial, 2, smallAud));
    engZero.tick(ringZero);
    engZero.testBackdateTimers(300000, 0);
    engZero.testCallbacks().onData(testBuildSyntheticOggPage(0x00, 13344000l, serial, 3, new [0]b));
    Test.assert(engZero.tick(ringZero));
    Test.assertEqual(engZero.segId(), 131);
    var s130 = ringZero.readSlab(ringZero.headSeq() - 1) as ByteArray;
    Test.assert((s130[5] & VoiceProto.FLAG_SEG_END) != 0);
    Test.assert((s130[5] & VoiceProto.FLAG_SEG_PARTIAL) != 0);
    Test.assertEqual(s130.decodeNumber(Lang.NUMBER_FORMAT_UINT32, relOpts).toNumber(), 278000);

    // (e) Mid-stream OGG_PASSTHROUGH fallback after _headerReady == true:
    // resets segAudioDurationMs() to -1 and delegates to byte-rate fallback.
    Storage.clearValues();
    var ringPass = new VoiceStorageRing();
    var engPass = new VoiceCaptureEngine();
    engPass.testEnterRunning(140, -420);
    engPass.testCallbacks().onData(p0);
    engPass.testCallbacks().onData(p1);
    engPass.testCallbacks().onData(testBuildSyntheticOggPage(0x00, 14400000l, serial, 2, smallAud));
    engPass.tick(ringPass);
    Test.assertEqual(engPass.testOggSplitter().segAudioDurationMs(), 300000);
    engPass.testCallbacks().onData([0xDE, 0xAD, 0xBE, 0xEF, 0x01, 0x02, 0x03, 0x04]b);
    engPass.tick(ringPass);
    Test.assert(!engPass.testOggSplitter().isActive());
    Test.assertEqual(engPass.testOggSplitter().segAudioDurationMs(), -1);
    engPass.testBackdateTimers(300000, 0);
    Test.assert(engPass.tick(ringPass));
    var s140 = ringPass.readSlab(ringPass.headSeq() - 1) as ByteArray;
    Test.assert((s140[5] & VoiceProto.FLAG_SEG_END) != 0);
    Test.assert((s140[5] & VoiceProto.FLAG_SEG_PARTIAL) != 0);
    var r140 = s140.decodeNumber(Lang.NUMBER_FORMAT_UINT32, relOpts).toNumber();
    // ~487 B / 3,600 B/s = ~135 ms (> 0 and < 5,000 ms, proving byte fallback ran instead of 0 or 300,000)
    Test.assert(r140 > 0 && r140 < 5000);

    Storage.clearValues();
    logger.debug("Ogg granule edge cases verified (CAP_STOPPING+cont=88630ms, pre-page resets=0, zero-body EOS=278000ms, mid-stream passthrough=" + r140 + "ms)");
    return true;
}

// Counts how often the transport asks about the phone, which is never there.
(:debug)
class TestAwayTransport extends VoiceTransport {
    public var asked as Number = 0;

    public function initialize() {
        VoiceTransport.initialize();
    }

    public function phoneConnected() as Boolean {
        asked++;
        return false;
    }
}

(:test)
function testTransportAsksAboutThePhoneOnlyWhenItMatters(logger as Test.Logger) as Boolean {
    Storage.clearValues();
    var ring = new VoiceStorageRing();
    var tx = new TestAwayTransport();
    tx.resetCursor(ring.ackedSeq());

    // Nothing waiting, then less than a full burst during a session.
    tx.tick(ring, false);
    var chunk = new [VoiceProto.SLAB_TARGET_BYTES]b;
    for (var i = 0; i < VoiceProto.BURST_SLABS; i++) { // the newest chunk stays staged
        Test.assert(ring.appendChunk(chunk, 16, 1, 1795651200, 0, i * 2000, i == 0));
    }
    tx.tick(ring, true);
    Test.assertEqual(tx.asked, 0);

    // A full burst, or any slab once batching ends, asks at once and then once a second while away.
    tx.tick(ring, false);
    Test.assertEqual(tx.asked, 1);
    Test.assert(ring.appendChunk(chunk, 16, 1, 1795651200, 0, 14000, false));
    tx.tick(ring, true);
    Test.assertEqual(tx.asked, 1);
    var t0 = System.getTimer();
    while (System.getTimer() - t0 < 1050) {
    }
    tx.tick(ring, true);
    Test.assertEqual(tx.asked, 2);
    Test.assert(tx.isIdle());
    Test.assertEqual(ring.pendingCount(), VoiceProto.BURST_SLABS);

    // A waiting status frame alone is still worth asking for.
    Storage.clearValues();
    var empty = new VoiceStorageRing();
    var hello = new TestAwayTransport();
    hello.queueStatus(new [VoiceProto.STATUS_SIZE]b);
    hello.tick(empty, false);
    Test.assertEqual(hello.asked, 1);
    Storage.clearValues();
    return true;
}

// What each sender says about the slabs it sends: number, the flags a sender adds, and byte 23.
(:debug)
function testWhatItSays(slab as ByteArray) as Array<Number> {
    var seq = slab.decodeNumber(Lang.NUMBER_FORMAT_UINT32, { :offset => 8, :endianness => Lang.ENDIAN_BIG }).toNumber();
    var added = VoiceProto.FLAG_ACK_REQ | VoiceProto.FLAG_MORE_PENDING | VoiceProto.FLAG_BG_ORIGIN;
    return [seq, slab[5] & added, slab[23]] as Array<Number>;
}

(:debug)
class TestSentInApp extends VoiceTransport {
    public var sent as Array<Array<Number>>;

    public function initialize() {
        sent = [] as Array<Array<Number>>;
        VoiceTransport.initialize();
    }

    public function phoneConnected() as Boolean { return true; }
    protected function transmit(message as ByteArray, gen as Number) as Void {
        sent.add(testWhatItSays(message));
        onTxResult(gen, true);
    }
}

(:debug)
class TestSentInBackground extends VoiceBgService {
    public var sent as Array<Array<Number>>;

    public function initialize() {
        sent = [] as Array<Array<Number>>;
        VoiceBgService.initialize();
    }

    protected function phoneConnected() as Boolean { return true; }
    protected function stopClock() as Void {}
    protected function leave(payload as Application.PersistableType) as Void {}
    protected function transmit(message as ByteArray, gen as Number) as Void {
        sent.add(testWhatItSays(message));
        onTxResult(gen, true);
    }
}

(:debug)
function testExpectSent(sent as Array<Array<Number>>, expected as Array<Array<Number>>) as Void {
    Test.assertEqual(sent.size(), expected.size());
    for (var i = 0; i < expected.size(); i++) {
        for (var k = 0; k < 3; k++) {
            Test.assertEqualMessage(sent[i][k], expected[i][k], "slab " + i + ", value " + k);
        }
    }
}

(:debug)
function testOneBurst(ring as VoiceStorageRing) as Array<Array<Number>> {
    var tx = new TestSentInApp();
    tx.resetCursor(ring.ackedSeq());
    for (var t = 0; t < 2 * VoiceProto.BURST_SLABS; t++) {
        tx.tick(ring, false);
    }
    return tx.sent;
}

(:test)
function testBothSendersMarkTheFirstUnconfirmedSlab(logger as Test.Logger) as Boolean {
    var ask = VoiceProto.FLAG_ACK_REQ;
    var mark = VoiceProto.FLAG_MORE_PENDING;
    var back = VoiceProto.FLAG_BG_ORIGIN;
    Storage.clearValues();
    var ring = new TestRing(null);
    for (var i = 0; i < 10; i++) { // 0 is made alone, and 1 to 9 behind it
        testAppendOne(ring, i + 1, i);
    }
    testExpectSent(testOneBurst(ring), [
        [0, mark, 2], [1, 0, 1], [2, 0, 1], [3, 0, 1], [4, 0, 1], [5, 0, 1], [6, 0, 1], [7, ask | mark, 1]
    ] as Array<Array<Number>>);
    testExpectSent([testWhatItSays(ring.readSlab(0) as ByteArray)] as Array<Array<Number>>, [[0, 0, 2]] as Array<Array<Number>>);
    Test.assert(ring.onAckConfirmed(4));
    testExpectSent(testOneBurst(ring), [[5, mark, 1], [6, 0, 1], [7, 0, 1], [8, 0, 1], [9, ask, 1]] as Array<Array<Number>>);
    // Nothing may say that 6 is the first when 5 only can't be read.
    ring.badReadKey = 5;
    testExpectSent(testOneBurst(ring), [[6, 0, 1], [7, 0, 1], [8, 0, 1], [9, ask, 1]] as Array<Array<Number>>);
    ring.badReadKey = null;

    VoiceProto.writeIntArray(VoiceProto.K_FG_META, [10, 4, 0, 0, 10, 1795651900, 0]);
    var bg = new TestSentInBackground();
    bg.onPhoneData({ "a" => 5, "v" => 1 }); // the background's own number counts too
    testExpectSent(bg.sent, [[6, back | mark, 1], [7, back, 1], [8, back, 1], [9, back | ask, 1]] as Array<Array<Number>>);
    Storage.deleteValue(6);
    bg = new TestSentInBackground();
    bg.onPhoneData({ "a" => 5, "v" => 1 });
    testExpectSent(bg.sent, [[7, back, 1], [8, back, 1], [9, back | ask, 1]] as Array<Array<Number>>);

    // A short clip on its own asks at once, so it can only say so by how it was made.
    Test.assert(ring.onAckConfirmed(9));
    testAppendOne(ring, 11, 10);
    testExpectSent(testOneBurst(ring), [[10, ask, 2]] as Array<Array<Number>>);
    Storage.clearValues();
    logger.debug("Both senders mark the first unconfirmed slab, and no other");
    return true;
}

(:test)
function testScreenIsStaleOnlyWhenItWouldChange(logger as Test.Logger) as Boolean {
    Storage.clearValues();
    var ctrl = new VoiceController(VoiceProto.LAUNCH_OK);
    ctrl.testStopTimer();
    var mic = new TestCapture();
    ctrl.testUseHardware(mic, new TestTransport());
    var view = (ctrl.createInitialView() as [VoiceView, VoiceInputDelegate])[0];
    var ds = System.getDeviceSettings();
    var bmp = Graphics.createBufferedBitmap({ :width => ds.screenWidth, :height => ds.screenHeight }).get() as Graphics.BufferedBitmap;
    var dc = bmp.getDc();

    Test.assert(view.isStale());
    testDrawFresh(view, dc);

    // Every step an owner can see makes it stale; drawing settles it.
    Test.assert(ctrl.start());
    Test.assert(view.isStale());
    testDrawFresh(view, dc);
    mic.testCallbacks().onData(new [900]b);
    ctrl.onMasterTick();
    Test.assertEqual(ctrl.currentPhase(), VoiceProto.PHASE_ACTIVE);
    Test.assert(view.isStale());
    testDrawFresh(view, dc);
    ctrl.setTouchLock(true);
    Test.assert(view.isStale());
    testDrawFresh(view, dc);
    ctrl.onBackgroundData({ "a" => -1, "z" => [3974, -10498] });
    Test.assert(view.isStale());
    testDrawFresh(view, dc);
    view.showDetails(true);
    Test.assert(view.isStale());
    testDrawFresh(view, dc);

    // The running time counts seconds on the details page, and only there.
    var t0 = System.getTimer();
    while (System.getTimer() - t0 < 1050) {
    }
    Test.assert(view.isStale());
    testDrawFresh(view, dc);

    // Coming back from another screen always draws.
    view.onShow();
    Test.assert(view.isStale());

    ctrl.stop();
    testFinishStop(ctrl);
    Storage.clearValues();
    return true;
}

// Draws, then expects nothing left to draw. A minute or second can turn between the two, so it tries again.
(:debug)
function testDrawFresh(view as VoiceView, dc as Graphics.Dc) as Void {
    for (var i = 0; i < 3; i++) {
        view.onUpdate(dc);
        if (!view.isStale()) {
            return;
        }
    }
    Test.assert(false);
}

(:debug)
function testFinishWalk(ring as VoiceStorageRing) as Boolean {
    var t0 = System.getTimer();
    while (ring.isHeld() && System.getTimer() - t0 < 5000) {
        ring.retryDeferred(true);
    }
    return !ring.isHeld();
}

// Storage that can refuse one key's reads, or slab writes after the first few.
(:debug)
class TestRing extends VoiceStorageRing {
    public var badReadKey as Number?;
    public var refuseSlabs as Boolean = false;
    public var refuseBgMeta as Boolean = false;
    public var refuseFgMeta as Boolean = false;
    public var allowSlabs as Number = 0;
    public var fgMetaWrites as Number = 0;
    public var logWrites as Boolean = false;
    public var writeLog as Array<Number>;

    public function initialize(key as Number?) {
        badReadKey = key;
        writeLog = [] as Array<Number>;
        VoiceStorageRing.initialize();
    }

    protected function readValue(key as Number) as Object? {
        if (badReadKey != null && key == badReadKey) {
            throw new Lang.Exception();
        }
        return VoiceStorageRing.readValue(key);
    }

    protected function deleteValue(key as Number) as Void {
        if (refuseBgMeta) {
            throw new Lang.Exception();
        }
        VoiceStorageRing.deleteValue(key);
    }

    protected function writeValue(key as Number, value as Storage.ValueType) as Void {
        if (refuseBgMeta && key == VoiceProto.K_BG_META) {
            throw new Lang.Exception();
        }
        if (refuseFgMeta && key == VoiceProto.K_FG_META) {
            throw new Lang.Exception();
        }
        if (refuseSlabs && key >= 0) {
            if (allowSlabs == 0) {
                throw new Lang.Exception();
            }
            allowSlabs--;
        }
        if (key == VoiceProto.K_FG_META) {
            fgMetaWrites++;
        }
        if (logWrites) {
            writeLog.add(key);
        }
        VoiceStorageRing.writeValue(key, value);
    }
}

(:debug)
function testPutSlab(seq as Number, segId as Number) as Void {
    var slab = new [VoiceProto.HDR_SIZE + 32]b;
    for (var i = 0; i < 32; i++) {
        slab[VoiceProto.HDR_SIZE + i] = (seq * 31 + i) & 0xFF;
    }
    VoiceProto.writeHeaderInPlace(slab, VoiceProto.FLAG_SEG_START, 16, segId, seq, 1795651200 + segId, 0, 0, 32,
        VoiceProto.fastTag16(slab, VoiceProto.HDR_SIZE, 32), { :offset => 0, :endianness => Lang.ENDIAN_BIG });
    Storage.setValue(seq % VoiceProto.RING_CAP, slab);
}

(:debug)
function testAppendOne(ring as VoiceStorageRing, segId as Number, marker as Number) as Void {
    var chunk = new [64]b;
    chunk[0] = marker;
    Test.assert(ring.appendChunk(chunk, 16, segId, 1795651900, 0, 0, true));
    Test.assert(ring.flushSegmentTail(1000, true));
}

(:test)
function testSlabsPastTheSavedHeadAreKept(logger as Test.Logger) as Boolean {
    for (var behind = 1; behind <= 3; behind += 2) {
        Storage.clearValues();
        for (var seq = 0; seq < 5; seq++) {
            testPutSlab(seq, 11 + seq);
        }
        // The slots were written; the saved head was not.
        Test.assert(VoiceProto.writeIntArray(VoiceProto.K_FG_META, [5 - behind, -1, 1, 0, 11, 1795651211, 0]));
        var ring = new VoiceStorageRing();
        Test.assertEqual(ring.headSeq(), 5);
        Test.assertEqual(ring.ackedSeq(), -1);
        Test.assertEqual(ring.lastSegId(), 15);
        testAppendOne(ring, 16, 99);
        var again = new VoiceStorageRing();
        Test.assertEqual(again.headSeq(), 6);
        Test.assertEqual(again.pendingCount(), 6);
        for (var k = 0; k < 5; k++) {
            Test.assertEqual((again.readSlab(k) as ByteArray)[VoiceProto.HDR_SIZE + 1], (k * 31 + 1) & 0xFF);
        }
        Test.assertEqual((again.readSlab(5) as ByteArray)[VoiceProto.HDR_SIZE], 99);
    }
    Storage.clearValues();
    logger.debug("Saved head 1 and 3 behind: every slab kept");
    return true;
}

(:test)
function testLostCursorIsRebuiltExactly(logger as Test.Logger) as Boolean {
    var cap = VoiceProto.RING_CAP;
    // first seq still in Storage, how many
    var runs = [[0, 5], [130, 7], [959, 1], [959, 2], [960, 3], [700, 600], [500, 960], [0, 960]] as Array<Array<Number>>;
    var slowest = 0;
    for (var i = 0; i < runs.size(); i++) {
        var from = runs[i][0];
        var head = from + runs[i][1];
        Storage.clearValues();
        for (var seq = from; seq < head; seq++) {
            testPutSlab(seq, 7);
        }
        for (var kind = (runs[i][1] > 100) ? 4 : 0; kind < 6; kind++) {
            var bad = null;
            if (kind == 0) {
                Storage.deleteValue(VoiceProto.K_FG_META);
            } else if (kind == 1) {
                VoiceProto.writeIntArray(VoiceProto.K_FG_META, [head, -1]);
            } else if (kind == 2) {
                Storage.setValue(VoiceProto.K_FG_META, "head");
            } else if (kind == 3) {
                VoiceProto.writeIntArray(VoiceProto.K_FG_META, [0, -1, 0, 0, 0, 0, 1795651200]);
            } else if (kind == 4) {
                VoiceProto.writeIntArray(VoiceProto.K_FG_META, [2, 9, 0, 0, 0, 0, 1795651200]);
            } else {
                bad = VoiceProto.K_FG_META;
            }
            var t0 = System.getTimer();
            var ring = new TestRing(bad);
            var dt = System.getTimer() - t0;
            slowest = (dt > slowest) ? dt : slowest;
            var where = "run " + i + " kind " + kind;
            Test.assertMessage(testFinishWalk(ring), where);
            Test.assertEqualMessage(ring.headSeq(), head, where);
            Test.assertEqualMessage(ring.ackedSeq(), from - 1, where);
            Test.assertMessage(!ring.isHeld(), where);
            Test.assertEqualMessage(ring.lastSegId(), 7, where);
            Test.assertEqualMessage(ring.isFull(), runs[i][1] >= cap - 2, where);
            ring.persistFgMeta(0, 7, 1795651207);
            var saved = Storage.getValue(VoiceProto.K_FG_META) as Array;
            if (!(saved[0] instanceof Number)) { // a Long would fail every later read
                Test.assertMessage(false, where);
            }
            Test.assertEqualMessage(new VoiceStorageRing().headSeq(), head, where);
        }
        if (runs[i][1] < cap - 2) {
            var next = new VoiceStorageRing();
            testAppendOne(next, 8, 99);
            Test.assertEqual((next.readSlab(from) as ByteArray)[VoiceProto.HDR_SIZE + 1], (from * 31 + 1) & 0xFF);
            Test.assertEqual((next.readSlab(head - 1) as ByteArray)[VoiceProto.HDR_SIZE + 1], ((head - 1) * 31 + 1) & 0xFF);
        }
    }
    // An older run from 130, then one slab of a new numbering whose cursor was never saved.
    Storage.clearValues();
    for (var old = 130; old < 200; old++) {
        testPutSlab(old, 3);
    }
    testPutSlab(0, 4);
    VoiceProto.writeIntArray(VoiceProto.K_FG_META, [0, -1, 0, 0, 0, 0, 1795651200]);
    var two = new VoiceStorageRing();
    Test.assert(testFinishWalk(two));
    Test.assertEqual(two.headSeq(), 1); // never 200: the phone would wait for 1 through 129 for ever
    Test.assertEqual(two.ackedSeq(), -1);

    Storage.clearValues();
    logger.debug("Rebuilt " + runs.size() + " runs from six kinds of unusable cursor, slowest " + slowest + " ms");
    return true;
}

(:test)
function testRestoreControls(logger as Test.Logger) as Boolean {
    Storage.clearValues();
    // A new install, then a second launch with nothing recorded.
    for (var launch = 0; launch < 2; launch++) {
        var ctrl = new VoiceController(VoiceProto.LAUNCH_OK);
        ctrl.testStopTimer();
        Test.assertEqual(ctrl.headSeq(), 0);
        Test.assertEqual(ctrl.ackedSeq(), -1);
        Test.assert(!ctrl.isStorageFull());
        ctrl.testUseHardware(new TestCapture(), new TestTransport());
        Test.assert(launch == 0 || ctrl.start());
    }
    // A delivered slab one lap back sits in the head slot and is not new.
    Storage.clearValues();
    testPutSlab(3, 1);
    VoiceProto.writeIntArray(VoiceProto.K_FG_META, [963, 960, 0, 0, 1, 1795651200, 0]);
    VoiceProto.writeIntArray(VoiceProto.K_BG_META, [961, 961, 4, 1795651200, 0]);
    var ring = new VoiceStorageRing();
    Test.assertEqual(ring.headSeq(), 963);
    Test.assertEqual(ring.ackedSeq(), 961); // a background ack below the head counts
    Storage.clearValues();
    logger.debug("New install, idle relaunch, lapped slab and background ack controls verified");
    return true;
}

(:test)
function testOldBackgroundAckNeverConfirmsNewSlabs(logger as Test.Logger) as Boolean {
    // Cursor and slabs gone, ack from the old numbering still there.
    Storage.clearValues();
    VoiceProto.writeIntArray(VoiceProto.K_BG_META, [3, 3, 9, 1795651200, 0]);
    var ring = new VoiceStorageRing();
    Test.assertEqual(ring.headSeq(), 0);
    for (var i = 0; i < 5; i++) {
        testAppendOne(ring, i + 1, i);
    }
    var fresh = new VoiceStorageRing();
    Test.assertEqual(fresh.pendingCount(), 5);
    Test.assert(fresh.readSlab(0) != null);
    Test.assertEqual(new VoiceBgService().testNextToSend(5, -1), 0);

    // Saved head below the old ack: nothing counts, and nothing counts later when the head passes it.
    Storage.clearValues();
    for (var seq = 0; seq < 4; seq++) {
        testPutSlab(seq, 1);
    }
    VoiceProto.writeIntArray(VoiceProto.K_FG_META, [4, -1, 0, 0, 1, 1795651200, 0]);
    VoiceProto.writeIntArray(VoiceProto.K_BG_META, [6, 6, 9, 1795651200, 0]);
    Test.assertEqual(new VoiceBgService().testNextToSend(4, -1), 0);
    var held = new VoiceStorageRing();
    Test.assertEqual(held.pendingCount(), 4);
    // A background wake that was already running writes it back.
    VoiceProto.writeIntArray(VoiceProto.K_BG_META, [6, 6, 9, 1795651200, 0]);
    held.syncBgAck();
    held.reclaimDeliveredOnIdle(1, 1795651200);
    Test.assertEqual(held.pendingCount(), 4);
    for (var j = 0; j < 5; j++) {
        testAppendOne(held, 2 + j, j);
    }
    Test.assertEqual((VoiceProto.readIntArray(VoiceProto.K_BG_META, 5) as Array<Number>)[1], -1);
    held.syncBgAck();
    Test.assertEqual(held.pendingCount(), 9);
    Test.assertEqual(new VoiceStorageRing().pendingCount(), 9);
    Test.assertEqual(new VoiceBgService().testNextToSend(9, -1), 0);

    // While the old ack cannot be replaced, nothing is written that it could later confirm.
    Storage.clearValues();
    VoiceProto.writeIntArray(VoiceProto.K_BG_META, [6, 6, 9, 1795651200, 0]);
    var stuck = new TestRing(null);
    VoiceProto.writeIntArray(VoiceProto.K_BG_META, [6, 6, 9, 1795651200, 0]);
    stuck.syncBgAck();
    stuck.refuseBgMeta = true;
    Test.assert(stuck.appendChunk(new [16]b, 16, 9, 1795651900, 0, 0, true));
    Test.assert(!stuck.flushSegmentTail(100, true));
    Test.assert(Storage.getValue(0) == null);
    stuck.refuseBgMeta = false;
    Test.assert(stuck.retryDeferred(true));
    Test.assertEqual(new VoiceStorageRing().pendingCount(), 1);
    Storage.clearValues();
    logger.debug("An ack from an older numbering confirms nothing, before or after the head passes it");
    return true;
}

(:test)
function testBadSlotNeverSetsTheHead(logger as Test.Logger) as Boolean {
    // [slot that throws, or holds a damaged slab]. The run is 940..1009, so slot 0 holds 960 and 50 is empty.
    var slots = [0, 1, 20, 49, 50, 940, 959] as Array<Number>;
    for (var i = 0; i < slots.size(); i++) {
        for (var how = 0; how < 2; how++) {
            Storage.clearValues();
            for (var seq = 940; seq < 1010; seq++) {
                testPutSlab(seq, 7);
            }
            var whole = Storage.getValue(slots[i]);
            if (how == 1) {
                var damaged = (Storage.getValue(49) as ByteArray).slice(0, 40);
                Storage.setValue(slots[i], damaged);
            }
            VoiceProto.writeIntArray(VoiceProto.K_BG_META, [5, 5, 9, 1795651200, 0]);
            var ring = new TestRing((how == 0) ? slots[i] : null);
            var where = "slot " + slots[i] + " how " + how;
            for (var t = 0; t < 20; t++) {
                ring.retryDeferred(true);
            }
            Test.assertMessage(ring.isHeld(), where);
            Test.assertMessage(!ring.appendChunk(new [16]b, 16, 9, 1795651900, 0, 0, true), where);
            Test.assertMessage(Storage.getValue(VoiceProto.K_FG_META) == null, where);
            Test.assertMessage(slots[i] == 50 || Storage.getValue(50) == null, where);

            ring.badReadKey = null;
            if (whole == null) {
                Storage.deleteValue(slots[i]);
            } else {
                Storage.setValue(slots[i], whole);
            }
            Test.assertMessage(testFinishWalk(ring), where);
            Test.assertEqualMessage(ring.headSeq(), 1010, where);
            Test.assertEqualMessage(ring.ackedSeq(), 939, where);
        }
    }
    Storage.clearValues();
    logger.debug("A bad slot anywhere in the run is waited for, never guessed past");
    return true;
}

// Reads one slot per call, like a watch whose storage is slow.
(:debug)
class TestSlowRing extends TestRing {
    public function initialize() {
        TestRing.initialize(null);
    }

    protected function walkBudget(ms as Number) as Number {
        return 0;
    }
}

(:test)
function testTheMasterTickFinishesASlowRestore(logger as Test.Logger) as Boolean {
    Storage.clearValues();
    var ctrl = new VoiceController(VoiceProto.LAUNCH_OK);
    ctrl.testStopTimer();
    var tx = new TestTransport();
    ctrl.testUseHardware(new TestCapture(), tx);
    Storage.clearValues();
    for (var seq = 0; seq < 5; seq++) {
        testPutSlab(seq, 4);
    }
    var ring = new TestSlowRing();
    ctrl.testUseRing(ring);
    Test.assert(ring.isHeld());
    Test.assert(!ctrl.isStorageFull());
    var end = ctrl.lastEndReason();
    Test.assert(!ctrl.start());
    Test.assertEqual(ctrl.lastEndReason(), end); // a moment later, not a full watch
    var ticks = 0;
    while (ring.isHeld() && ticks < 20) {
        ctrl.onMasterTick();
        ticks++;
    }
    Test.assert(ticks > 3);
    Test.assert(!ring.isHeld());
    Test.assertEqual(ring.headSeq(), 5);
    Test.assertEqual((VoiceProto.readIntArray(VoiceProto.K_FG_META, 7) as Array<Number>)[0], 5);
    // The phone hears what is waiting, and never that the watch was full.
    var status = tx.status as ByteArray;
    Test.assertEqual(status[22] & 4, 0);
    Test.assertEqual(status[21], 5);
    Test.assert(ctrl.start());
    Storage.clearValues();
    logger.debug("A slow restore finishes on the master tick, in " + ticks + " ticks");
    return true;
}

(:test)
function testOneRestorePassIsShort(logger as Test.Logger) as Boolean {
    // The watch ends an app at 240,000 steps in one call. The simulator does not count them in a test.
    Storage.clearValues();
    for (var seq = 0; seq < 300; seq++) {
        testPutSlab(seq, 1);
    }
    var ring = new VoiceStorageRing();
    Test.assert(ring.isHeld());
    Test.assertEqual(ring.headSeq(), 0);
    Test.assert(testFinishWalk(ring));
    Test.assertEqual(ring.headSeq(), 300);
    Test.assertEqual(ring.pendingCount(), 300);
    Storage.clearValues();
    logger.debug("A long restore is split into passes");
    return true;
}

(:test)
function testOldAckBetweenTheSavedAndRealHeadConfirmsNothing(logger as Test.Logger) as Boolean {
    // The background saw head 4. Slabs 4 to 6 reached Storage without the cursor.
    for (var ack = 3; ack <= 6; ack++) {
        Storage.clearValues();
        for (var seq = 0; seq < 7; seq++) {
            testPutSlab(seq, 1);
        }
        VoiceProto.writeIntArray(VoiceProto.K_FG_META, [4, -1, 0, 0, 1, 1795651201, 0]);
        VoiceProto.writeIntArray(VoiceProto.K_BG_META, [ack, ack, 9, 1795651200, 0]);
        var ring = new TestSlowRing();
        while (ring.isHeld()) {
            ring.syncBgAck(); // a background change during the walk
            ring.retryDeferred(false);
        }
        var where = "ack " + ack;
        Test.assertEqualMessage(ring.headSeq(), 7, where);
        Test.assertEqualMessage(ring.pendingCount(), (ack == 3) ? 3 : 7, where);
        ring.reclaimDeliveredOnIdle(1, 1795651201);
        Test.assertMessage(Storage.getValue(0) != null, where);
        ring.persistFgMeta(0, 1, 1795651201);
        Test.assertEqualMessage(new VoiceStorageRing().pendingCount(), (ack == 3) ? 3 : 7, where);
    }
    // The same ack, unreadable at first beside a good cursor. It must not count once it reads again.
    Storage.clearValues();
    for (var k = 0; k < 7; k++) {
        testPutSlab(k, 1);
    }
    VoiceProto.writeIntArray(VoiceProto.K_FG_META, [4, -1, 0, 0, 1, 1795651201, 0]);
    VoiceProto.writeIntArray(VoiceProto.K_BG_META, [6, 6, 9, 1795651200, 0]);
    var late = new TestRing(VoiceProto.K_BG_META);
    late.badReadKey = null;
    late.syncBgAck();
    Test.assertEqual(late.headSeq(), 7);
    Test.assertEqual(late.pendingCount(), 7);
    late.reclaimDeliveredOnIdle(1, 1795651201);
    Test.assert(Storage.getValue(0) != null);

    // A background ack is saved with the cursor, so a kill while an empty ring is cleared leaves no gap.
    Storage.clearValues();
    var kept = new VoiceStorageRing();
    for (var n = 0; n < 3; n++) {
        testPutSlab(n, 1);
    }
    VoiceProto.writeIntArray(VoiceProto.K_FG_META, [3, -1, 0, 0, 1, 1795651201, 0]);
    VoiceProto.writeIntArray(VoiceProto.K_BG_META, [2, 2, 9, 1795651200, 0]);
    kept = new VoiceStorageRing();
    kept.reclaimDeliveredOnIdle(1, 1795651201);
    Test.assert(Storage.getValue(0) == null);
    Storage.deleteValue(VoiceProto.K_BG_META); // the kill: the cursor was written, the ack was not
    Test.assertEqual(new VoiceStorageRing().pendingCount(), 0);

    // The same ack arriving with an old wake's payload.
    Storage.clearValues();
    for (var j = 0; j < 7; j++) {
        testPutSlab(j, 1);
    }
    VoiceProto.writeIntArray(VoiceProto.K_FG_META, [4, -1, 0, 0, 1, 1795651201, 0]);
    var ctrl = new VoiceController(VoiceProto.LAUNCH_OK);
    ctrl.testStopTimer();
    ctrl.testUseHardware(new TestCapture(), new TestTransport());
    ctrl.onBackgroundData({ "a" => 6, "s" => 0, "m" => 0, "w" => 9 });
    Test.assertEqual(ctrl.headSeq(), 7);
    Test.assertEqual(ctrl.ackedSeq(), -1);

    // An ack nobody can read or replace is removed, so the watch does not wait on it.
    VoiceProto.writeIntArray(VoiceProto.K_FG_META, [4, -1, 0, 0, 1, 1795651201, 0]);
    VoiceProto.writeIntArray(VoiceProto.K_BG_META, [6, 6, 9, 1795651200, 0]);
    Storage.deleteValue(VoiceProto.K_FG_META);
    var bad = new TestRing(VoiceProto.K_BG_META);
    Test.assert(testFinishWalk(bad));
    Test.assertEqual(bad.pendingCount(), 7);
    Test.assert(Storage.getValue(VoiceProto.K_BG_META) == null);
    Storage.clearValues();
    logger.debug("Only an ack below the saved head counts");
    return true;
}

(:test)
function testUnreadableSlotHoldsEverything(logger as Test.Logger) as Boolean {
    Storage.clearValues();
    var ctrl = new VoiceController(VoiceProto.LAUNCH_OK);
    ctrl.testStopTimer();
    var mic = new TestCapture();
    ctrl.testUseHardware(mic, new TestTransport());
    for (var seq = 0; seq < 3; seq++) {
        testPutSlab(seq, 4);
    }
    var cursor = [2, -1, 0, 0, 4, 1795651204, 1795651200] as Array<Number>;
    VoiceProto.writeIntArray(VoiceProto.K_FG_META, cursor);
    var ring = new TestRing(2); // is slot 2 a new slab or not?
    ctrl.testUseRing(ring);
    Test.assert(ring.isHeld());
    Test.assert(ctrl.isStorageFull());

    VoiceProto.writeIntArray(VoiceProto.K_BG_META, [0, 0, 9, 1795651200, 0]);
    Test.assert(ring.onAckConfirmed(1)); // everything known is confirmed, and still nothing may be cleared
    Test.assertEqual(ring.pendingCount(), 0);
    for (var t = 0; t < 250; t++) {
        ctrl.onMasterTick();
    }
    Test.assert(!ctrl.start());
    Test.assert(!ring.appendChunk(new [16]b, 16, 9, 1795651900, 0, 0, true));
    ctrl.shutdown();
    var now = VoiceProto.readIntArray(VoiceProto.K_FG_META, 7) as Array<Number>;
    for (var f = 0; f < 7; f++) {
        Test.assertEqual(now[f], cursor[f]);
    }
    for (var k = 0; k < 3; k++) {
        Test.assertEqual((Storage.getValue(k) as ByteArray)[VoiceProto.HDR_SIZE + 1], (k * 31 + 1) & 0xFF);
    }
    Test.assert(Storage.getValue(3) == null);
    Test.assertEqual((VoiceProto.readIntArray(VoiceProto.K_BG_META, 5) as Array<Number>)[0], 0);

    ring.badReadKey = null;
    Test.assert(ctrl.start());
    Test.assert(!ring.isHeld());
    Test.assertEqual(ring.headSeq(), 3);
    Test.assertEqual(ring.ackedSeq(), 1); // what was confirmed meanwhile still is
    Test.assertEqual(mic.segId(), 5);
    Storage.clearValues();
    logger.debug("Unreadable slot: nothing written or cleared until it reads again");
    return true;
}

// Ogg Opus, 20 ms mono silence packets with Opus code 3 padding, one per audio page.
(:debug)
function testSilentOgg(n as Number, lastExtra as Number, serial as Number) as ByteArray {
    var head = [79,112,117,115,72,101,97,100,1,1,56,1,128,62,0,0,0,0,0]b;
    var tags = [79,112,117,115,84,97,103,115,4,0,0,0,116,101,115,116,0,0,0,0]b;
    var stream = testBuildSyntheticOggPage(2, 0l, serial, 0, head);
    stream.addAll(testBuildSyntheticOggPage(0, 0l, serial, 1, tags));
    for (var i = 1; i <= n; i++) {
        var extra = (i == n) ? lastExtra : 0;
        var silence = new [706 + extra]b;
        silence[0] = 251;
        silence[1] = 65;
        silence[2] = 255;
        silence[3] = 255;
        silence[4] = 191 + extra;
        silence[5] = 255;
        silence[6] = 254;
        stream.addAll(testBuildSyntheticOggPage((i == n) ? 4 : 0, i.toLong()*960l, serial, i + 1, silence));
    }
    return stream;
}

(:debug)
function testExpectClip(ring as VoiceStorageRing, segId as Number, bytes as ByteArray) as Number {
    var clip = testReassembleSegFromRing(ring, segId);
    Test.assertEqual(clip["start"] as Boolean, true);
    Test.assertEqual(clip["end"] as Boolean, true);
    Test.assert((clip["bytes"] as ByteArray).equals(bytes));
    return clip["count"] as Number;
}

(:test)
function testStopClosesTheClipAtEverySize(logger as Test.Logger) as Boolean {
    for (var extra = 0; extra <= 2; extra++) {
        Storage.clearValues();
        var ring = new VoiceStorageRing();
        var e = new VoiceCaptureEngine();
        e.testEnterRunning(42, 0);
        var bytes = testSilentOgg(11, extra, 101);
        Test.assertEqual(bytes.size(), 8191 + extra);
        for (var i = 0; i < 6144; i += 2048) {
            e.testCallbacks().onData(bytes.slice(i, i + 2048));
            e.tick(ring);
        }
        e.stopSession(VoiceProto.END_USER_STOP);
        e.testCallbacks().onData(bytes.slice(6144, bytes.size())); // 2047, 2048, 2049
        e.testCallbacks().onComplete();
        Test.assert(e.tick(ring));
        Test.assert(!e.isRecording());
        Test.assert(!ring.hasStagedAudio());
        Test.assertEqual(testExpectClip(new VoiceStorageRing(), 42, bytes), 1);
        Test.assertEqual(testVerifyStandaloneOgg(bytes, 13, true, 960l), 13);
    }
    Storage.clearValues();
    logger.debug("Stop at 8191, 8192 and 8193 bytes: one closing slab each");
    return true;
}

(:test)
function testEndingAClipKeepsItsBacklog(logger as Test.Logger) as Boolean {
    // 0 stop, 1 stop that times out, 2 the app closes, 3 the OS takes the microphone
    for (var how = 0; how < 4; how++) {
        Storage.clearValues();
        var ctrl = new VoiceController(VoiceProto.LAUNCH_OK);
        ctrl.testStopTimer();
        var e = new TestCapture();
        ctrl.testUseHardware(e, new TestTransport());
        var ring = new VoiceStorageRing();
        ctrl.testUseRing(ring);
        Test.assert(ctrl.start());
        var segId = e.segId();
        var bytes = testSilentOgg((how == 3) ? 7 : 23, 0, 201);
        e.testCallbacks().onData(bytes.slice(0, 47));
        e.testCallbacks().onData(bytes.slice(47, 95));
        for (var i = 95; i < bytes.size(); i += 736) {
            e.testCallbacks().onData(bytes.slice(i, i + 736)); // 25 callbacks, or 9
        }
        if (how == 0) {
            ctrl.stop();
            e.testCallbacks().onComplete();
        } else if (how == 1) {
            ctrl.stop();
            e.testCallbacks().completeFlag = false;
            e.testBackdateState(3001);
        } else if (how == 2) {
            ctrl.shutdown();
        } else {
            e.testCallbacks().onError(Capture.CAPTURE_ERR_BACKGROUNDED);
        }
        // Eight callbacks a tick.
        for (var t = 0; t < 4 && (how == 3 ? !e.isInterrupted() : e.isRecording()); t++) {
            ctrl.onMasterTick();
        }
        Test.assertEqual(e.isInterrupted(), how == 3);
        Test.assertEqual(e.isRecording(), how == 3);
        testExpectClip(new VoiceStorageRing(), segId, bytes);

        // A late chunk belongs to no clip.
        var dropped = e.droppedChunks();
        e.testCallbacks().onData(bytes.slice(0, 47));
        e.tick(ring);
        Test.assertEqual(e.droppedChunks(), dropped + 1);
        Test.assertEqual(e.isInterrupted(), how == 3);
        Test.assert(!ring.hasStagedAudio());

        e.testEnterRunning(segId + 1, 0);
        var next = testSilentOgg(1, 0, 202);
        e.testCallbacks().onData(next);
        e.stopSession(VoiceProto.END_USER_STOP);
        e.testCallbacks().onComplete();
        Test.assert(e.tick(ring));
        testExpectClip(new VoiceStorageRing(), segId + 1, next);
    }
    Storage.clearValues();
    logger.debug("Stop, stop timeout, app close and interruption keep every callback in its own clip");
    return true;
}

(:test)
function testRotationKeepsQueuedCallbacks(logger as Test.Logger) as Boolean {
    Storage.clearValues();
    var ring = new VoiceStorageRing();
    var e = new VoiceCaptureEngine();
    e.testEnterRunning(5, 0);
    var bytes = testSilentOgg(23, 0, 301);
    var sent = 0;
    for (var i = 0; i < bytes.size(); i += 700) {
        var end = (i + 700 < bytes.size()) ? (i + 700) : bytes.size();
        e.testCallbacks().onData(bytes.slice(i, end));
        sent++;
    }
    e.testBackdateTimers(VoiceProto.SEG_DURATION_MS, 0);
    for (var t = 0; t < 4; t++) {
        e.tick(ring);
    }
    Test.assertEqual(e.segId(), 6);
    e.stopSession(VoiceProto.END_USER_STOP);
    e.testCallbacks().onComplete();
    Test.assert(e.tick(ring));
    Test.assertEqual(e.droppedChunks(), 0);
    var fresh = new VoiceStorageRing();
    var one = testReassembleSegFromRing(fresh, 5);
    var two = testReassembleSegFromRing(fresh, 6);
    Test.assertEqual(one["end"] as Boolean, true);
    Test.assertEqual(two["end"] as Boolean, true);
    // Two header pages each, and all 23 audio pages between them.
    var pages = testVerifyStandaloneOgg(one["bytes"] as ByteArray, 3, true, 960l);
    pages += testVerifyStandaloneOgg(two["bytes"] as ByteArray, 3, true, 960l);
    Test.assertEqual(pages, 27);
    Storage.clearValues();
    logger.debug("Rotation with " + sent + " callbacks queued loses none");
    return true;
}

(:test)
function testALongQueueNeverClosesInOneCall(logger as Test.Logger) as Boolean {
    // 0 stop, 1 the app closes. The clip is past a rotation, where a page costs most.
    for (var how = 0; how < 2; how++) {
        Storage.clearValues();
        var ring = new VoiceStorageRing();
        var e = new VoiceCaptureEngine();
        e.testEnterRunning(5, 0);
        var bytes = testSilentOgg(33, 0, 401);
        var at = 95 + 2 * 736;
        e.testCallbacks().onData(bytes.slice(0, 95 + 736));
        e.tick(ring);
        e.testBackdateTimers(VoiceProto.SEG_DURATION_MS, 0);
        e.testCallbacks().onData(bytes.slice(95 + 736, at));
        e.tick(ring);
        Test.assertEqual(e.segId(), 6);
        while (at < bytes.size()) {
            e.testCallbacks().onData(bytes.slice(at, at + 736));
            at += 736;
        }
        if (how == 0) {
            e.stopSession(VoiceProto.END_USER_STOP);
            e.testCallbacks().onComplete();
            for (var t = 0; t < 3; t++) {
                Test.assert(!e.tick(ring));
                Test.assert(e.isRecording());
            }
            Test.assert(e.tick(ring));
        } else {
            e.closeNow(ring);
        }
        Test.assert(!e.isRecording());
        Test.assertEqual(e.droppedChunks(), (how == 0) ? 0 : 17);
        var clip = testReassembleSegFromRing(new VoiceStorageRing(), 6);
        Test.assertEqual(clip["end"] as Boolean, true);
        var pages = testVerifyStandaloneOgg(clip["bytes"] as ByteArray, 3, how == 0, 960l);
        Test.assertEqual(pages, (how == 0) ? 33 : 16);
    }
    Storage.clearValues();
    logger.debug("A stop drains over several ticks, and closing the app stores what fits in one call");
    return true;
}

(:test)
function testClipClosesInTheKeptSlots(logger as Test.Logger) as Boolean {
    var open = VoiceProto.RING_CAP - 2;
    // 0 stop once full, 1 a five-minute rotation that needs both slots
    for (var how = 0; how < 2; how++) {
        Storage.clearValues();
        for (var seq = 0; seq < open - 1; seq++) {
            testPutSlab(seq, 1);
        }
        VoiceProto.writeIntArray(VoiceProto.K_FG_META, [open - 1, -1, 0, 0, 1, 1795651201, 0]);
        var ring = new VoiceStorageRing();
        Test.assert(!ring.isFull());
        for (var i = 0; i < 2; i++) {
            Test.assert(ring.appendChunk(new [8192]b, 16, 2, 1795651900, 0, i * 2000, i == 0));
        }
        Test.assertEqual(ring.pendingCount(), open);
        Test.assert(ring.isFull());
        Test.assert(!ring.appendChunk(new [8192]b, 16, 2, 1795651900, 0, 4000, false));
        if (how == 0) {
            Test.assert(ring.flushSegmentTail(4000, true));
            Test.assertEqual(ring.headSeq(), open + 1);
        } else {
            Test.assert(ring.appendFinalSegmentChunk(new [600]b, 16, 2, 1795651900, 0, 4000, false, 4000, false));
            Test.assertEqual(ring.headSeq(), open + 2);
            Test.assert(!ring.appendChunk(new [16]b, 16, 3, 1795652200, 0, 0, true));
            Test.assert(!ring.hasStagedAudio());
        }
        var fresh = new VoiceStorageRing();
        Test.assert(fresh.isFull());
        var clip = testReassembleSegFromRing(fresh, 2);
        Test.assertEqual(clip["start"] as Boolean, true);
        Test.assertEqual(clip["end"] as Boolean, true);
        Test.assertEqual((clip["bytes"] as ByteArray).size(), (how == 0) ? 16384 : 16984);
        for (var k = 0; k < open - 1; k += 119) {
            Test.assertEqual((fresh.readSlab(k) as ByteArray)[VoiceProto.HDR_SIZE + 1], (k * 31 + 1) & 0xFF);
        }
    }
    Storage.clearValues();
    logger.debug("A full ring still closes its clip and changes no earlier slab");
    return true;
}

(:test)
function testRefusedClosingSlabIsKeptAndRetried(logger as Test.Logger) as Boolean {
    // 0 nothing waiting, 1 slabs waiting and one confirmed meanwhile
    for (var how = 0; how < 2; how++) {
        Storage.clearValues();
        var ctrl = new VoiceController(VoiceProto.LAUNCH_OK);
        ctrl.testStopTimer();
        var e = new TestCapture();
        ctrl.testUseHardware(e, new TestTransport());
        var ring = new TestRing(null);
        ctrl.testUseRing(ring);
        if (how == 1) {
            testAppendOne(ring, 1, 1);
            testAppendOne(ring, 2, 2);
        }
        ring.persistFgMeta(0, 2, 1795651900);
        Test.assert(ctrl.start());
        var bytes = testSilentOgg(3, 0, 401);
        e.testCallbacks().onData(bytes);
        ctrl.onMasterTick();
        ring.refuseSlabs = true;
        ctrl.stop();
        e.testCallbacks().onComplete();
        ctrl.onMasterTick();
        Test.assert(!ctrl.isRecording());
        Test.assert(ring.owesClosing());
        Test.assertEqual(e.segsCompleted(), 0);
        if (how == 1) {
            Test.assert(ring.onAckConfirmed(0));
        }
        Test.assert(!ctrl.start()); // still refused: the owed clip comes first
        Test.assert(!ring.appendChunk(new [16]b, 16, 9, 1795651999, 0, 0, true));
        ring.refuseSlabs = false;
        if (how == 0) { // nobody presses anything
            ctrl.onMasterTick();
            Test.assert(ring.owesClosing()); // not yet: one try every 5 s
            ring.testBackdateRetry(5000);
            ctrl.onMasterTick();
            Test.assert(!ring.owesClosing());
            Test.assertEqual((VoiceProto.readIntArray(VoiceProto.K_FG_META, 7) as Array<Number>)[2], 0);
        }
        Test.assert(ctrl.start());
        Test.assert(!ring.owesClosing());
        testExpectClip(ring, 3, bytes);
        Test.assertEqual(e.segId(), 4);
    }
    Storage.clearValues();
    logger.debug("A refused closing slab is kept and stored under its own clip");
    return true;
}

// The microphone is still delivering after a stop, until the test calls onComplete().
(:debug)
class TestSlowStop extends VoiceCaptureEngine {
    public function initialize() {
        VoiceCaptureEngine.initialize();
    }

    public function stopSession(reason as Number) as Void {
        var first = (getState() == VoiceCaptureEngine.CAP_RUNNING);
        VoiceCaptureEngine.stopSession(reason);
        if (first) {
            testCallbacks().completeFlag = false;
        }
    }
}

(:test)
function testNothingJoinsAClipAfterARefusedChunk(logger as Test.Logger) as Boolean {
    Storage.clearValues();
    var ring = new TestRing(null);
    testAppendOne(ring, 1, 1);
    var e = new TestSlowStop();
    e.testEnterRunning(2, 0);
    var bytes = testSilentOgg(23, 0, 701);
    var pos = 0;
    ring.refuseSlabs = true;
    while (e.droppedChunks() == 0 && pos + 736 < bytes.size()) {
        e.testCallbacks().onData(bytes.slice(pos, pos + 736));
        pos += 736;
        e.tick(ring);
    }
    Test.assertEqual(e.droppedChunks(), 1);
    Test.assertEqual(e.stopEndReason(), VoiceProto.END_STORAGE_FULL);

    // Room again before the microphone has stopped: later chunks would leave a hole.
    ring.refuseSlabs = false;
    Test.assert(ring.onAckConfirmed(0));
    Test.assert(!ring.isFull());
    while (pos < bytes.size()) {
        var end = (pos + 736 < bytes.size()) ? (pos + 736) : bytes.size();
        e.testCallbacks().onData(bytes.slice(pos, end));
        pos = end;
    }
    e.testCallbacks().onComplete();
    Test.assert(e.tick(ring));
    var clip = testReassembleSegFromRing(new VoiceStorageRing(), 2);
    var kept = clip["bytes"] as ByteArray;
    Test.assertEqual(clip["end"] as Boolean, true);
    Test.assert(kept.size() >= VoiceProto.SLAB_TARGET_BYTES && kept.size() < pos);
    Test.assert(kept.equals(bytes.slice(0, kept.size())));
    Test.assert(e.droppedChunks() > 1);
    Storage.clearValues();
    logger.debug("A clip that lost a chunk ends there, with no hole");
    return true;
}

(:test)
function testRotationOwesItsLastChunkToo(logger as Test.Logger) as Boolean {
    for (var allowed = 0; allowed < 2; allowed++) { // the prefix is refused, then only the closing slab
        Storage.clearValues();
        var ring = new TestRing(null);
        var bytes = testSilentOgg(12, 0, 501);
        var cut = 8400; // four chunks, a full stage
        for (var i = 0; i < cut; i += 2100) {
            var end = (i + 2100 < cut) ? (i + 2100) : cut;
            Test.assert(ring.appendChunk(bytes.slice(i, end), 16, 3, 1795651200, 0, i, i == 0));
        }
        Test.assertEqual(ring.headSeq(), 0);
        ring.refuseSlabs = true;
        ring.allowSlabs = allowed;
        Test.assert(!ring.appendFinalSegmentChunk(bytes.slice(cut, bytes.size()), 16, 3, 1795651200, 0, 2000, false, 2000, false));
        Test.assert(ring.owesClosing());
        Test.assert(!ring.appendChunk(new [16]b, 16, 4, 1795651500, 0, 0, true)); // the next clip waits its turn
        Test.assert(!ring.retryDeferred(true));
        Test.assertEqual(ring.resetCount(), 1 - allowed); // cleared once at most, not on every retry
        ring.refuseSlabs = false;
        Test.assert(ring.retryDeferred(true));
        Test.assertEqual(testExpectClip(new VoiceStorageRing(), 3, bytes), 2);
    }
    Storage.clearValues();
    logger.debug("A refused rotation keeps the prefix, the last chunk and the closing flag");
    return true;
}

(:test)
function testClosingTheAppAfterStopStoresTheClip(logger as Test.Logger) as Boolean {
    // 0 stop pressed, then the app closes at once; 1 the closing slab was refused until the app closes
    for (var how = 0; how < 2; how++) {
        Storage.clearValues();
        var ctrl = new VoiceController(VoiceProto.LAUNCH_OK);
        ctrl.testStopTimer();
        var e = new TestCapture();
        ctrl.testUseHardware(e, new TestTransport());
        var ring = new TestRing(null);
        ctrl.testUseRing(ring);
        Test.assert(ctrl.start());
        var bytes = testSilentOgg(3, 0, 601);
        e.testCallbacks().onData(bytes);
        ctrl.stop();
        if (how == 1) {
            ring.refuseSlabs = true;
            e.testCallbacks().onComplete();
            ctrl.onMasterTick();
            Test.assert(ring.owesClosing());
            ring.refuseSlabs = false;
        }
        ctrl.shutdown();
        testExpectClip(new VoiceStorageRing(), e.segId(), bytes);
        Test.assertEqual((VoiceProto.readIntArray(VoiceProto.K_FG_META, 7) as Array<Number>)[2], 0);
    }
    Storage.clearValues();
    logger.debug("Closing the app right after stop keeps the clip");
    return true;
}

(:test)
function testEmptyLastChunkStillClosesTheClip(logger as Test.Logger) as Boolean {
    Storage.clearValues();
    var ring = new VoiceStorageRing();
    for (var i = 0; i < 4; i++) {
        Test.assert(ring.appendChunk(new [2048]b, 16, 3, 1795651200, 0, i * 500, i == 0));
    }
    Test.assert(ring.appendFinalSegmentChunk(new [0]b, 16, 3, 1795651200, 0, 2000, false, 2000, false));
    testExpectClip(new VoiceStorageRing(), 3, new [8192]b);
    Storage.clearValues();
    logger.debug("An empty last chunk leaves the closing slab its audio");
    return true;
}

(:debug)
class TestOggCollectSink {
    public var out as ByteArray;
    public var chunks as Number = 0;
    public var refuseNext as Boolean = false;
    public var rotated as Number = 0;
    public var segs as Array<ByteArray>;

    public function initialize() {
        out = new [0]b;
        segs = [] as Array<ByteArray>;
    }

    public function emitHeaderBytes(ring as VoiceStorageRing, hdr as ByteArray, now as Number) as Boolean {
        if (refuseNext) { return false; }
        chunks++;
        out.addAll(hdr);
        return true;
    }

    public function emitAudioBytes(ring as VoiceStorageRing, b as ByteArray, now as Number) as Boolean {
        if (refuseNext) { return false; }
        chunks++;
        out.addAll(b);
        return true;
    }

    public function emitFinalSegmentChunk(ring as VoiceStorageRing, b as ByteArray, now as Number) as Boolean {
        if (refuseNext) { return false; }
        chunks++;
        out.addAll(b);
        segs.add(out);
        out = new [0]b;
        return true;
    }

    public function onOggSegmentRotated(now as Number) as Void {
        rotated++;
    }
}

(:test)
function testOggSplitterFastCrcAndCoalescing(logger as Test.Logger) as Boolean {
    Storage.clearValues();
    var ring = new VoiceStorageRing();
    var opusHead = [0x4F, 0x70, 0x75, 0x73, 0x48, 0x65, 0x61, 0x64, 1, 1, 0x38, 0x01, 0x80, 0x3E, 0, 0, 0, 0, 0]b;
    var opusTags = [0x4F, 0x70, 0x75, 0x73, 0x54, 0x61, 0x67, 0x73, 4, 0, 0, 0, 0x74, 0x65, 0x73, 0x74]b;
    var serial = -0x12345679; // MSB set (signed negative 32-bit)
    var p0 = testBuildSyntheticOggPage(0x02, 0l, serial, 0, opusHead);
    var p1 = testBuildSyntheticOggPage(0x00, 0l, serial, 1, opusTags);

    // Build stream with: normal pages, -1l continuation page, 0-payload page (_nseg=0), and max-lace page (_nseg=255)
    var body = new [0]b;
    var gran20h = 3456000000l; // > 2^31
    for (var i = 0; i < 12; i++) {
        var pay = new [700]b;
        pay[0] = (i * 19 + 5) & 0xFF;
        pay[699] = (i * 37 + 11) & 0xFF;
        var g = (i == 4) ? -1l : (gran20h + (i + 1).toLong() * 48000l);
        body.addAll(testBuildSyntheticOggPage(0x00, g, serial, i + 2, pay));
    }
    // 0-payload page (_nseg == 0)
    var pZero = testBuildSyntheticOggPage(0x00, gran20h + 624000l, serial, 14, new [0]b);
    // Max-lacing page (_nseg == 255: 254 * 255 + 1 = 64771 B? Keep 255 x 1B = 255B lacing with _nseg=255!)
    var pMax = new [27 + 255 + 255]b;
    pMax[0] = 0x4F; pMax[1] = 0x67; pMax[2] = 0x67; pMax[3] = 0x53; pMax[4] = 0x00; pMax[5] = 0x00;
    var gMax = gran20h + 672000l;
    for (var gi = 0; gi < 8; gi++) { pMax[6 + gi] = ((gMax >> (gi * 8)) & 0xFFl).toNumber(); }
    for (var si = 0; si < 4; si++) { pMax[14 + si] = (serial >> (si * 8)) & 0xFF; }
    pMax[18] = 15;
    pMax[26] = 255;
    for (var li = 0; li < 255; li++) { pMax[27 + li] = 1; pMax[27 + 255 + li] = (li * 7) & 0xFF; }
    var crcMax = testOggCrcFull(pMax, 0, pMax.size());
    for (var ci = 0; ci < 4; ci++) { pMax[22 + ci] = (crcMax >> (ci * 8)) & 0xFF; }
    body.addAll(pZero);
    body.addAll(pMax);

    // 1. Non-rebasing coalescing: 2048 B chunks produce strictly fewer output chunks than page count * 2,
    //    and -1l continuation page preserves segAudioDurationMs().
    var spFast = new VoiceOggSplitter();
    var skFast = new TestOggCollectSink();
    var hdrAll = p0.slice(0, null) as ByteArray;
    hdrAll.addAll(p1);
    Test.assert(spFast.feed(hdrAll, false, skFast, ring, 0));
    skFast.chunks = 0;
    for (var off = 0; off < body.size(); off += 2048) {
        var end = (off + 2048 < body.size()) ? (off + 2048) : body.size();
        Test.assert(spFast.feed(body.slice(off, end) as ByteArray, false, skFast, ring, off));
    }
    Test.assert(skFast.chunks < 12); // coalesced 14 pages across ~5 2048B chunks (without coalescing >= 28)
    Test.assertEqual(spFast.segAudioDurationMs(), (gMax / 48l).toNumber());

    // Refused chunk in non-rebasing fast-path must NOT advance segAudioDurationMs()
    var beforeMs = spFast.segAudioDurationMs();
    skFast.refuseNext = true;
    var pNext = testBuildSyntheticOggPage(0x00, gMax + 48000l, serial, 16, new [300]b);
    Test.assert(!spFast.feed(pNext, false, skFast, ring, 9999));
    Test.assertEqual(spFast.segAudioDurationMs(), beforeMs);

    // 2. Differential check: 1 B, 17 B, 512 B, and 2048 B chunking across rotation + rebasing + _nseg=0/255
    //    must produce byte-for-byte identical segments with bit-exact RFC 3533 CRC-32.
    var partA = hdrAll.slice(0, null) as ByteArray;
    var cutOff = 0;
    for (var pi = 0; pi < 3; pi++) {
        var nsA = body[cutOff + 26] & 0xFF;
        var blA = 0;
        for (var liA = 0; liA < nsA; liA++) { blA += body[cutOff + 27 + liA] & 0xFF; }
        cutOff += 27 + nsA + blA;
    }
    partA.addAll(body.slice(0, cutOff) as ByteArray);
    var partB = body.slice(cutOff, body.size()) as ByteArray;
    var sizes = [1, 17, 512, 2048] as Array<Number>;
    var refSeg0 = null as ByteArray?;
    var refSeg1 = null as ByteArray?;
    for (var si2 = 0; si2 < sizes.size(); si2++) {
        var step = sizes[si2];
        var sp = new VoiceOggSplitter();
        var sk = new TestOggCollectSink();
        for (var pos = 0; pos < partA.size(); pos += step) {
            var end = (pos + step < partA.size()) ? (pos + step) : partA.size();
            Test.assert(sp.feed(partA.slice(pos, end) as ByteArray, false, sk, ring, pos));
        }
        for (var pos2 = 0; pos2 < partB.size(); pos2 += step) {
            var end2 = (pos2 + step < partB.size()) ? (pos2 + step) : partB.size();
            Test.assert(sp.feed(partB.slice(pos2, end2) as ByteArray, sk.rotated == 0, sk, ring, partA.size() + pos2));
        }
        Test.assertEqual(sk.rotated, 1);
        Test.assertEqual(sk.segs.size(), 1);
        var seg0 = sk.segs[0];
        var seg1 = sk.out;
        testVerifyStandaloneOgg(seg0, 3, true, gran20h + 48000l);
        // Verify every page CRC in rebased seg1 (includes -1l continuation, _nseg=0, _nseg=255!)
        var pOff = 0;
        var pages1 = 0;
        while (pOff < seg1.size()) {
            var ns = seg1[pOff + 26] & 0xFF;
            var bl = 0;
            for (var ll = 0; ll < ns; ll++) { bl += seg1[pOff + 27 + ll] & 0xFF; }
            var pl = 27 + ns + bl;
            var sc = (seg1[pOff + 22] & 0xFF) | ((seg1[pOff + 23] & 0xFF) << 8) | ((seg1[pOff + 24] & 0xFF) << 16) | ((seg1[pOff + 25] & 0xFF) << 24);
            Test.assertEqual(sc, testOggCrcFull(seg1, pOff, pl));
            pOff += pl;
            pages1++;
        }
        Test.assertEqual(pOff, seg1.size());
        Test.assert(pages1 >= 5);
        if (refSeg0 == null) {
            refSeg0 = seg0;
            refSeg1 = seg1;
        } else {
            Test.assert(seg0.equals(refSeg0 as ByteArray));
            Test.assert(seg1.equals(refSeg1 as ByteArray));
        }
    }

    // 3. Straddling header with wantRotate flip (false on chunk 1, true on chunk 2) + corrupt magic fallback
    var spStrad = new VoiceOggSplitter();
    var skStrad = new TestOggCollectSink();
    Test.assert(spStrad.feed(hdrAll, false, skStrad, ring, 0));
    var pA = testBuildSyntheticOggPage(0x00, 48000l, serial, 2, new [400]b);
    var pB = testBuildSyntheticOggPage(0x00, 96000l, serial, 3, new [400]b);
    var ab = pA.slice(0, null) as ByteArray;
    ab.addAll(pB);
    Test.assert(spStrad.feed(ab.slice(0, pA.size() + 10) as ByteArray, false, skStrad, ring, 100)); // 10B of pB header
    Test.assert(spStrad.feed(ab.slice(pA.size() + 10, ab.size()) as ByteArray, true, skStrad, ring, 200)); // flips wantRotate!
    Test.assertEqual(skStrad.rotated, 1);
    testVerifyStandaloneOgg(skStrad.segs[0], 4, true, 48000l);

    var spBad = new VoiceOggSplitter();
    var skBad = new TestOggCollectSink();
    Test.assert(spBad.feed(hdrAll, false, skBad, ring, 0));
    var bad = pA.slice(0, null) as ByteArray;
    bad.addAll([0x4F, 0x67, 0xFF, 0x53, 0x00, 0xAA, 0xBB]b);
    Test.assert(spBad.feed(bad.slice(0, pA.size() + 2) as ByteArray, false, skBad, ring, 100));
    Test.assert(spBad.feed(bad.slice(pA.size() + 2, bad.size()) as ByteArray, false, skBad, ring, 200));
    Test.assert(!spBad.isActive());
    Test.assertEqual(skBad.out.size(), hdrAll.size() + bad.size());

    // 4. Coalesced 2048 B chunks into VoiceStorageRing stay within slab ceiling (<= 10,270 B)
    Storage.clearValues();
    var ringSz = new VoiceStorageRing();
    var spSz = new VoiceOggSplitter();
    var engSz = new VoiceCaptureEngine();
    engSz.testEnterRunning(1, 0);
    Test.assert(spSz.feed(hdrAll, false, engSz, ringSz, 0));
    for (var k = 0; k < 20; k++) {
        var pg = testBuildSyntheticOggPage(0x00, (k + 1).toLong() * 48000l, serial, k + 2, new [1200]b);
        for (var o = 0; o < pg.size(); o += 2048) {
            var e2 = (o + 2048 < pg.size()) ? (o + 2048) : pg.size();
            Test.assert(spSz.feed(pg.slice(o, e2) as ByteArray, false, engSz, ringSz, k * 500));
        }
    }
    Test.assert(ringSz.flushSegmentTail(10000, false));
    for (var sq = 0; sq < ringSz.headSeq(); sq++) {
        var sl = ringSz.readSlab(sq) as ByteArray;
        Test.assert(sl.size() <= VoiceProto.HDR_SIZE + VoiceProto.SLAB_TARGET_BYTES + 2048);
    }
    Storage.clearValues();
    logger.debug("Fast CRC-32, base-16 GF2, coalescing, straddling headers & slab ceiling verified");
    return true;
}

(:test)
function testBatchedFgMetaAndWraparoundSafety(logger as Test.Logger) as Boolean {
    Storage.clearValues();
    var ring = new TestRing(null);
    var c8k = new [8192]b;

    // Slab 1 (writeCount==1, isSegStart==true): writes K_FG_META (count=1)
    // Slabs 2..7: skipped (count stays 1)
    // Slab 8 (headSeq % 8 == 0): writes K_FG_META (count=2)
    // Slabs 9..10 (segment 1): skipped; slab 11 (segment 2, isSegStart==true, headSeq==11 % 8 != 0): writes K_FG_META (count=3)!
    for (var i = 0; i < 10; i++) {
        Test.assert(ring.appendChunk(c8k, 16, 1, 1795651200, 0, i * 2000, i == 0));
    }
    // At this point 9 slabs committed (10th sits in stage): headSeq == 9
    Test.assertEqual(ring.headSeq(), 9);
    Test.assertEqual(ring.fgMetaWrites, 2); // slab 1 and slab 8 only!
    // Start segment 2 on slab 10 (committed when next chunk arrives)
    Test.assert(ring.appendChunk(c8k, 16, 2, 1795651500, 0, 0, true));
    Test.assert(ring.appendChunk(c8k, 16, 2, 1795651500, 0, 2000, false));
    Test.assertEqual(ring.headSeq(), 11);
    Test.assertEqual(ring.fgMetaWrites, 3); // segment 2 first slab (headSeq=11, not multiple of 8) persisted!

    // Crash after slab 13 (before slab 16): WALK_NEWEST recovers all 13 slabs + END_UNEXPECTED!
    Test.assert(ring.appendChunk(c8k, 16, 2, 1795651500, 0, 4000, false));
    Test.assert(ring.appendChunk(c8k, 16, 2, 1795651500, 0, 6000, false));
    Test.assertEqual(ring.headSeq(), 13);
    Test.assertEqual(ring.fgMetaWrites, 3); // K_FG_META[0] is still 11 (< 13)
    var recRing = new VoiceStorageRing();
    Test.assertEqual(recRing.headSeq(), 13);
    Test.assertEqual(recRing.pendingCount(), 13);
    var recCtrl = new VoiceController(VoiceProto.LAUNCH_OK);
    recCtrl.testStopTimer();
    Test.assertEqual(recCtrl.lastEndReason(), VoiceProto.END_UNEXPECTED);
    Test.assertEqual(recCtrl.pendingCount(), 13);

    // Start / seal / stop K_FG_META persistence verification
    Storage.clearValues();
    var pCtrl = new VoiceController(VoiceProto.LAUNCH_OK);
    pCtrl.testStopTimer();
    var pCap = new TestCapture();
    var pTx = new TestTransport();
    var pRing = new TestRing(null);
    pCtrl.testUseHardware(pCap, pTx);
    pCtrl.testUseRing(pRing);
    pRing.fgMetaWrites = 0;
    Test.assert(pCtrl.start());
    Test.assert(pRing.fgMetaWrites >= 1); // start persisted K_FG_META
    var wAfterStart = pRing.fgMetaWrites;
    var clipBytes = testSilentOgg(2, 0, 811);
    pCap.testCallbacks().onData(clipBytes);
    pCtrl.onMasterTick();
    pRing.fgMetaWrites = 0;
    pCtrl.stop();
    pCap.testCallbacks().onComplete();
    pCtrl.onMasterTick();
    Test.assert(pRing.fgMetaWrites >= 2); // seal (extraFlags!=0) AND finalizeStoppedSession (fgActive=0) persisted!
    Test.assertEqual((VoiceProto.readIntArray(VoiceProto.K_FG_META, 7) as Array<Number>)[2], 0);
    Test.assert(wAfterStart >= 1);

    // Wraparound safety: headSeq == RING_CAP (960) with RAM _ackedSeq=5 > _savedAckedSeq=-1
    Storage.clearValues();
    for (var s = 0; s < VoiceProto.RING_CAP; s++) {
        testPutSlab(s, 1);
    }
    VoiceProto.writeIntArray(VoiceProto.K_FG_META, [VoiceProto.RING_CAP, -1, 1, 0, 1, 1795651200, 1795651200] as Array<Number>);
    var wRing = new TestRing(null);
    Test.assertEqual(wRing.headSeq(), VoiceProto.RING_CAP);
    Test.assert(wRing.onAckConfirmed(5)); // RAM ack=5, K_FG_META[1] still -1!
    // Stage 8 KB, then next chunk triggers commitSlab for seq 960 (slot 0).
    Test.assert(wRing.appendChunk(c8k, 16, 2, 1795651900, 0, 0, true));
    // If K_FG_META write throws, slot 0 MUST remain untouched (still seq 0)!
    wRing.refuseFgMeta = true;
    Test.assert(!wRing.appendChunk(c8k, 16, 2, 1795651900, 0, 2000, false));
    var s0Before = wRing.readSlab(0) as ByteArray;
    Test.assertEqual(GlowProto.u32(s0Before, 8), 0);
    // Fresh ring with same state: log write order — K_FG_META (-1) MUST be written BEFORE slot 0!
    var wRing2 = new TestRing(null);
    Test.assert(wRing2.onAckConfirmed(5));
    Test.assert(wRing2.appendChunk(c8k, 16, 2, 1795651900, 0, 0, true));
    wRing2.logWrites = true;
    Test.assert(wRing2.appendChunk(c8k, 16, 2, 1795651900, 0, 2000, false)); // commits 960 -> slot 0
    Test.assert(wRing2.appendChunk(c8k, 16, 2, 1795651900, 0, 4000, false)); // commits 961 -> slot 1 (961 % 8 != 0)
    Test.assert(wRing2.writeLog.size() >= 2);
    Test.assertEqual(wRing2.writeLog[0], VoiceProto.K_FG_META);
    Test.assertEqual(wRing2.writeLog[1], 0);
    // Crash right after 961 (without persisting 961): restore keeps pendingCount <= RING_CAP and matching seqs!
    var afterWrap = new VoiceStorageRing();
    Test.assertEqual(afterWrap.headSeq(), VoiceProto.RING_CAP + 2);
    Test.assert(afterWrap.pendingCount() <= VoiceProto.RING_CAP);
    var sl960 = afterWrap.readSlab(VoiceProto.RING_CAP) as ByteArray;
    var sl961 = afterWrap.readSlab(VoiceProto.RING_CAP + 1) as ByteArray;
    Test.assertEqual(GlowProto.u32(sl960, 8), VoiceProto.RING_CAP);
    Test.assertEqual(GlowProto.u32(sl961, 8), VoiceProto.RING_CAP + 1);

    // forceCompactEmpty() MUST reset _savedAckedSeq = -1: if K_FG_META write fails during
    // reclaimDeliveredOnIdle() at headSeq >= RING_CAP, the next wraparound commitSlab MUST refuse
    // while refuseFgMeta==true, and pre-flush K_FG_META before writing the slot once re-enabled!
    Storage.clearValues();
    VoiceProto.writeIntArray(VoiceProto.K_FG_META, [VoiceProto.RING_CAP, VoiceProto.RING_CAP - 1, 0, 0, 2, 1795651900, 1795651900] as Array<Number>);
    var cRing = new TestRing(null);
    Test.assertEqual(cRing.headSeq(), VoiceProto.RING_CAP);
    Test.assertEqual(cRing.pendingCount(), 0);
    cRing.refuseFgMeta = true;
    cRing.reclaimDeliveredOnIdle(2, 1795651900); // Storage.clearValues() succeeds; persistFgMeta throws -> _savedAckedSeq == -1!
    Test.assertEqual(cRing.resetCount(), 1);
    Test.assert(cRing.appendChunk(c8k, 16, 3, 1795652000, 0, 0, true));
    Test.assert(!cRing.appendChunk(c8k, 16, 3, 1795652000, 0, 2000, false)); // MUST refuse commit without K_FG_META!
    Test.assert(Storage.getValue(0) == null); // slot 0 untouched!
    cRing.refuseFgMeta = false;
    cRing.logWrites = true;
    Test.assert(cRing.flushSegmentTail(2000, false));
    Test.assert(cRing.writeLog.size() >= 2);
    Test.assertEqual(cRing.writeLog[0], VoiceProto.K_FG_META);
    Test.assertEqual(cRing.writeLog[1], 0);
    Storage.clearValues();
    logger.debug("Batched K_FG_META, lifecycle persists & wraparound/compact pre-flush verified");
    return true;
}

(:debug)
class TestDimView extends VoiceView {
    public function initialize(ctrl as VoiceController) { VoiceView.initialize(ctrl); }
    protected function style() as SunArc.Style { return SunArc.STYLE_DIM; }
}

(:debug)
class TestStaleCtrl extends VoiceController {
    public var fakeNow as Number = -50000; // negative timer (25-day rollover)
    public var fakePhone as Boolean = true;
    public var linkReads as Number = 0;
    public var overrideFields as Boolean = false;
    public var ovLastEnd as Number = VoiceProto.END_NONE;
    public var ovElapSec as Number = 0;
    public var ovPending as Number = 0;
    public var ovLinked as Boolean = false;
    public var ovPhoneAgo as Number = -1;
    public var ovGlowHeld as Boolean = false;
    public var ovGlowEnded as Boolean = false;

    public function initialize() { VoiceController.initialize(VoiceProto.LAUNCH_OK); }
    protected function timerMs() as Number { return fakeNow; }
    protected function readPhoneConnected() as Boolean {
        linkReads++;
        return fakePhone;
    }

    public function effectiveLastEnd() as Number {
        return overrideFields ? ovLastEnd : VoiceController.effectiveLastEnd();
    }

    public function sessionStartEpoch() as Number {
        if (!overrideFields) { return VoiceController.sessionStartEpoch(); }
        return (ovElapSec > 0) ? (Time.now().value() - ovElapSec) : 0;
    }

    public function pendingCount() as Number {
        return overrideFields ? ovPending : VoiceController.pendingCount();
    }

    public function isPhoneLinked() as Boolean {
        return overrideFields ? ovLinked : VoiceController.isPhoneLinked();
    }

    public function lastPhoneAckEpoch() as Number {
        if (!overrideFields) { return VoiceController.lastPhoneAckEpoch(); }
        return (ovLinked && ovPhoneAgo >= 0) ? (Time.now().value() - ovPhoneAgo) : 0;
    }

    public function isGlowHeld() as Boolean {
        return overrideFields ? ovGlowHeld : VoiceController.isGlowHeld();
    }

    public function isGlowEnded() as Boolean {
        return overrideFields ? ovGlowEnded : VoiceController.isGlowEnded();
    }

    public function getSnapshot() as VoiceSnapshot {
        var s = VoiceController.getSnapshot();
        if (!overrideFields) {
            return s;
        }
        var now = Time.now().value();
        var startEp = (ovElapSec > 0) ? (now - ovElapSec) : null;
        var phoneEp = (ovLinked && ovPhoneAgo >= 0) ? (now - ovPhoneAgo) : null;
        var heldSec = (ovPending * 9050) / 3700;
        return new VoiceSnapshot(
            s.phase, s.reason, ovLastEnd, s.lastEndEpoch, startEp, heldSec,
            s.capSec, ovPending, cachedPhoneConnected(), ovLinked, phoneEp,
            s.tzLat100, s.tzLon100, s.touchLocked, s.interrupted,
            s.launchBlockReason, ovGlowHeld, ovGlowEnded
        );
    }
}

(:test)
function testVoiceViewIsStaleFullMatrix(logger as Test.Logger) as Boolean {
    Storage.clearValues();
    var ctrl = new TestStaleCtrl();
    ctrl.testStopTimer();
    var cap = new TestCapture();
    var tx = new TestTransport();
    ctrl.testUseHardware(cap, tx);
    var view = new VoiceView(ctrl);
    var ds = System.getDeviceSettings();
    var dc = (Graphics.createBufferedBitmap({ :width => ds.screenWidth, :height => ds.screenHeight }).get() as Graphics.BufferedBitmap).getDc();

    // Negative timerMs() 1 Hz phoneConnected cache test
    var r0 = ctrl.linkReads;
    Test.assert(ctrl.cachedPhoneConnected());
    Test.assertEqual(ctrl.linkReads, r0 + 1);
    ctrl.fakeNow += 500;
    ctrl.fakePhone = false;
    Test.assert(ctrl.cachedPhoneConnected()); // still cached within 1000 ms
    Test.assertEqual(ctrl.linkReads, r0 + 1);
    ctrl.fakeNow += 600; // 1100 ms elapsed (still negative!)
    Test.assert(!ctrl.cachedPhoneConnected());
    Test.assertEqual(ctrl.linkReads, r0 + 2);
    ctrl.fakePhone = true;
    ctrl.fakeNow += 1100;
    Test.assert(ctrl.cachedPhoneConnected());

    // STYLE_DIM MUST always return isStale() == true even immediately after onUpdate()
    var dimView = new TestDimView(ctrl);
    dimView.onUpdate(dc);
    Test.assert(dimView.isStale());

    // Initial unrendered view is stale; after draw it is fresh
    Test.assert(view.isStale());
    testDrawFresh(view, dc);
    Test.assert(!view.isStale());

    // _details toggle
    view.showDetails(true);
    Test.assert(view.isStale());
    testDrawFresh(view, dc);
    Test.assert(!view.isStale());

    // phoneConnected flip
    ctrl.fakePhone = false;
    ctrl.fakeNow += 1100;
    Test.assert(view.isStale());
    testDrawFresh(view, dc);
    Test.assert(!view.isStale());

    // onShow() invalidates
    view.onShow();
    Test.assert(view.isStale());
    testDrawFresh(view, dc);

    // Phase & touch lock transitions
    Test.assert(ctrl.start());
    Test.assert(view.isStale());
    testDrawFresh(view, dc);
    ctrl.setTouchLock(true);
    Test.assert(view.isStale());
    testDrawFresh(view, dc);

    // Interrupted transition
    cap.testCallbacks().onError(Capture.CAPTURE_ERR_BACKGROUNDED);
    ctrl.onMasterTick();
    Test.assert(view.isStale());
    testDrawFresh(view, dc);

    // Stop & dismissLastEndReason on first screen: END_USER_STOP -> END_NONE MUST mark stale!
    view.showDetails(false);
    testDrawFresh(view, dc);
    ctrl.stop();
    cap.testCallbacks().onComplete();
    ctrl.onMasterTick();
    Test.assert(view.isStale());
    testDrawFresh(view, dc);
    ctrl.dismissLastEndReason();
    Test.assert(view.isStale());
    testDrawFresh(view, dc);

    // First screen (!_details): glow end with _glow.isOwing() clearing (END_STORAGE_FULL -> END_MIC_ERROR)
    ctrl.overrideFields = true;
    ctrl.ovLastEnd = VoiceProto.END_STORAGE_FULL;
    Test.assert(view.isStale());
    testDrawFresh(view, dc);
    ctrl.ovLastEnd = VoiceProto.END_MIC_ERROR;
    Test.assert(view.isStale());
    testDrawFresh(view, dc);
    ctrl.ovLastEnd = VoiceProto.END_NONE;
    Test.assert(view.isStale());
    testDrawFresh(view, dc);

    // Details page (_details == true): elapsedBucket, heldBucket, phoneBucket, quietPhone, glowHeld, glowEnded
    view.showDetails(true);
    ctrl.ovElapSec = 59;
    ctrl.ovPending = 0;
    ctrl.ovLinked = true;
    ctrl.ovPhoneAgo = 119;
    ctrl.ovGlowHeld = false;
    ctrl.ovGlowEnded = false;
    testDrawFresh(view, dc);
    // elapsedBucket: 59 -> 60 (stale), 60 -> 61 (fresh, same minute!), 61 -> 120 (stale)
    ctrl.ovElapSec = 60;
    Test.assert(view.isStale());
    testDrawFresh(view, dc);
    ctrl.ovElapSec = 61;
    Test.assert(!view.isStale());
    ctrl.ovElapSec = 120;
    Test.assert(view.isStale());
    testDrawFresh(view, dc);
    // heldBucket: 0 -> 1 slab (2s, UnderAMinute: stale), 1 -> 10 slabs (24s, still UnderAMinute: fresh), 10 -> 20 slabs (48s, 1 min: stale)
    ctrl.ovPending = 1;
    Test.assert(view.isStale());
    testDrawFresh(view, dc);
    ctrl.ovPending = 10;
    Test.assert(!view.isStale());
    ctrl.ovPending = 20;
    Test.assert(view.isStale());
    testDrawFresh(view, dc);
    // phoneBucket: 119 -> 120 (stale), 120 -> 179 (fresh, still 2m ago), 179 -> 180 (stale, 3m ago)
    ctrl.ovPhoneAgo = 120;
    Test.assert(view.isStale());
    testDrawFresh(view, dc);
    ctrl.ovPhoneAgo = 179;
    Test.assert(!view.isStale());
    ctrl.ovPhoneAgo = 180;
    Test.assert(view.isStale());
    testDrawFresh(view, dc);
    // quietPhone: 1799 -> 1801 flips quietPhone (false -> true) inside the same 30m bucket -> stale!
    ctrl.ovPhoneAgo = 1799;
    testDrawFresh(view, dc);
    ctrl.ovPhoneAgo = 1801;
    Test.assert(view.isStale());
    testDrawFresh(view, dc);
    // glowHeld & glowEnded toggles
    ctrl.ovGlowHeld = true;
    Test.assert(view.isStale());
    testDrawFresh(view, dc);
    ctrl.ovGlowEnded = true;
    Test.assert(view.isStale());
    testDrawFresh(view, dc);
    ctrl.overrideFields = false;

    // VoiceTransport 1 Hz cache works at negative timerMs too (even when connected!)
    var txNeg = new TestNegLinkTransport();
    var rNeg = new VoiceStorageRing();
    txNeg.queueStatus(new [VoiceProto.STATUS_SIZE]b);
    txNeg.tick(rNeg, false);
    Test.assertEqual(txNeg.asked, 1);
    txNeg.fakeMs += 400; // still within 1000 ms, negative!
    txNeg.queueStatus(new [VoiceProto.STATUS_SIZE]b);
    txNeg.tick(rNeg, false);
    Test.assertEqual(txNeg.asked, 1); // cached even when phoneConnected()==true!
    txNeg.fakeMs += 700; // 1100 ms elapsed, still negative!
    txNeg.queueStatus(new [VoiceProto.STATUS_SIZE]b);
    txNeg.tick(rNeg, false);
    Test.assertEqual(txNeg.asked, 2);
    Storage.clearValues();
    logger.debug("VoiceView zero-alloc isStale full matrix, STYLE_DIM & negative timer cache verified");
    return true;
}

(:debug)
class TestNegLinkTransport extends VoiceTransport {
    public var fakeMs as Number = -50000;
    public var asked as Number = 0;

    public function initialize() { VoiceTransport.initialize(); }
    protected function timerMs() as Number { return fakeMs; }
    protected function transmit(message as ByteArray, gen as Number) as Void {
        onTxResult(gen, true);
    }
    public function phoneConnected() as Boolean {
        asked++;
        return true;
    }
}

(:debug)
class TestPacedCapture extends TestCapture {
    public var ctrl as TestPacedCtrl?;
    public var tickCostMs as Number = 0;
    public var forceSeal as Boolean = false;

    public function initialize() { TestCapture.initialize(); }

    public function tick(ring as VoiceStorageRing) as Boolean {
        var c = ctrl;
        if (c != null) {
            c.fakeNow += tickCostMs;
        }
        var r = TestCapture.tick(ring);
        if (forceSeal) {
            forceSeal = false;
            return true;
        }
        return r;
    }
}

(:debug)
class TestPacedTransport extends TestTransport {
    public var tickCalls as Number = 0;
    public var lastRequireFull as Boolean = true;
    public var hadStatusAtTick as Boolean = false;

    public function initialize() { TestTransport.initialize(); }

    public function tick(ring as VoiceStorageRing, requireFullBurst as Boolean) as Void {
        tickCalls++;
        lastRequireFull = requireFullBurst;
        hadStatusAtTick = (status != null);
        TestTransport.tick(ring, requireFullBurst);
    }
}

(:debug)
class TestPacedCtrl extends VoiceController {
    public var fakeNow as Number = 10000;

    public function initialize() { VoiceController.initialize(VoiceProto.LAUNCH_OK); }
    protected function timerMs() as Number { return fakeNow; }
}

(:debug)
class TestCountingStaleView extends VoiceView {
    public var staleCalls as Number = 0;

    public function initialize(ctrl as VoiceController) { VoiceView.initialize(ctrl); }

    public function isStale() as Boolean {
        staleCalls++;
        return false;
    }
}

(:test)
function testControllerStickyTickPacing(logger as Test.Logger) as Boolean {
    Storage.clearValues();
    var ctrl = new TestPacedCtrl();
    ctrl.testStopTimer();
    var cap = new TestPacedCapture();
    cap.ctrl = ctrl;
    var tx = new TestPacedTransport();
    var ring = new TestRing(null);
    ctrl.testUseHardware(cap, tx);
    ctrl.testUseRing(ring);
    Test.assert(ctrl.start());
    tx.status = null;
    tx.tickCalls = 0;

    // 1. Over-budget (70ms >= 60ms) segSealed tick defers BLE & SLVS on tick N,
    //    then tick N+1 flushes with batchOnly==false BEFORE queueing SLVS!
    cap.tickCostMs = 70;
    cap.forceSeal = true;
    ctrl.onMasterTick();
    Test.assertEqual(tx.tickCalls, 0);
    Test.assert(tx.status == null); // SLVS not queued yet!

    cap.tickCostMs = 0;
    ctrl.onMasterTick();
    Test.assertEqual(tx.tickCalls, 1);
    Test.assert(!tx.lastRequireFull); // sticky _flushPending preserved batchOnly=false!
    Test.assert(!tx.hadStatusAtTick); // tail burst ran BEFORE SLVS was queued!
    Test.assert(tx.status != null);   // SLVS queued right after takeTurns!

    // 2. Consecutive over-budget ticks (70ms < 180ms): tick 1 defers, tick 2 still runs BLE (no starvation!).
    tx.tickCalls = 0;
    cap.tickCostMs = 70;
    ctrl.onMasterTick();
    Test.assertEqual(tx.tickCalls, 0);
    ctrl.onMasterTick();
    Test.assertEqual(tx.tickCalls, 1);

    // 3. Hard over-budget (200ms >= 180ms) keeps deferring, AND leaves _tickDeferred armed so
    //    the very next 70ms tick runs BLE immediately!
    tx.tickCalls = 0;
    cap.tickCostMs = 200;
    ctrl.onMasterTick();
    ctrl.onMasterTick();
    Test.assertEqual(tx.tickCalls, 0);
    cap.tickCostMs = 70;
    ctrl.onMasterTick();
    Test.assertEqual(tx.tickCalls, 1);

    // 4. Latched _refreshDue respects dim: latch on over-budget % 4 == 0 tick, then dim -> MUST NOT run refreshIfStale()!
    var cView = new TestCountingStaleView(ctrl);
    ctrl.testSetView(cView);
    ctrl.applyHighPower(true);
    cap.tickCostMs = 0;
    // Advance until next tick will be % 4 == 0
    for (var s = 0; s < 4; s++) {
        cView.staleCalls = 0;
        ctrl.onMasterTick();
        if (cView.staleCalls > 0) {
            break; // just ran % 4 == 0; next 3 are %4==1,2,3 and 4th is %4==0
        }
    }
    ctrl.onMasterTick(); // %4 == 1
    ctrl.onMasterTick(); // %4 == 2
    ctrl.onMasterTick(); // %4 == 3
    cView.staleCalls = 0;
    cap.tickCostMs = 70;
    ctrl.onMasterTick(); // %4 == 0 over-budget: latches _refreshDue = true, does NOT refresh yet
    Test.assertEqual(cView.staleCalls, 0);
    ctrl.applyHighPower(false); // dims before next tick!
    cap.tickCostMs = 0;
    ctrl.onMasterTick(); // clears _refreshDue without calling refreshIfStale() because !_highPower!
    Test.assertEqual(cView.staleCalls, 0);
    // Positive twin: while lit, latched _refreshDue DOES run on tick N+1
    ctrl.applyHighPower(true);
    ctrl.onMasterTick(); // %4 == 2
    ctrl.onMasterTick(); // %4 == 3
    cView.staleCalls = 0;
    cap.tickCostMs = 70;
    ctrl.onMasterTick(); // %4 == 0 over-budget: latches _refreshDue = true
    Test.assertEqual(cView.staleCalls, 0);
    cap.tickCostMs = 0;
    ctrl.onMasterTick(); // %4 == 1 under-budget: executes latched _refreshDue!
    Test.assertEqual(cView.staleCalls, 1);

    // 5. Sticky 60s heartbeat retries on failed persistFgMeta() and succeeds once storage recovers.
    cap.tickCostMs = 0;
    ring.fgMetaWrites = 0;
    ring.refuseFgMeta = true;
    for (var i = 0; i < 245; i++) {
        ctrl.onMasterTick();
    }
    Test.assertEqual(ring.fgMetaWrites, 0);
    ring.refuseFgMeta = false;
    ctrl.onMasterTick();
    Test.assert(ring.fgMetaWrites >= 1);

    ctrl.stop();
    cap.testCallbacks().onComplete();
    ctrl.onMasterTick();
    Storage.clearValues();
    logger.debug("Sticky event-loop pacing, tail-before-SLVS order, dim refresh guard & non-starvation verified");
    return true;
}

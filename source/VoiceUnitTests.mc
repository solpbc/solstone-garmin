// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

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
    Test.assertEqual(ring.headSeq(), 1);
    Test.assertEqual(ring.pendingCount(), 1);

    var s0 = ring.readSlab(0);
    Test.assert(s0 != null);
    Test.assertEqual((s0 as ByteArray).size(), VoiceProto.HDR_SIZE + 8192);
    Test.assertEqual((s0 as ByteArray)[0], 0x53);
    Test.assertEqual((s0 as ByteArray)[3], 0x33);

    // Partial tail flush (< 8192 B) stamps FLAG_SEG_END | FLAG_SEG_PARTIAL
    var tail512 = new [512]b;
    Test.assert(ring.appendChunk(tail512, 16, 1, 1795651200, -420, 2000, false));
    Test.assert(ring.flushSegmentTail(16, 1, 1795651200, -420, 2500, true));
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
    var ring = new VoiceStorageRing();
    var chunk8k = new [8192]b;
    for (var i = 0; i < VoiceProto.RING_CAP; i++) {
        chunk8k[0] = i & 0xFF;
        chunk8k[1] = (i >> 8) & 0xFF;
        Test.assert(ring.appendChunk(chunk8k, 16, 1, 1795651200, -420, i * 2000, i == 0));
    }
    Test.assertEqual(ring.pendingCount(), VoiceProto.RING_CAP);
    Test.assert(!ring.isFull());

    // Slab RING_CAP + 1 must fail honestly and leave slot 0 untouched
    chunk8k[0] = 0xEE;
    chunk8k[1] = 0xEE;
    Test.assert(!ring.appendChunk(chunk8k, 16, 1, 1795651200, -420, 999999, false));
    Test.assert(ring.isFull());
    Test.assertEqual(ring.headSeq(), VoiceProto.RING_CAP);

    var slot0 = ring.readSlab(0) as ByteArray;
    Test.assertEqual(slot0[VoiceProto.HDR_SIZE], 0x00);
    Test.assertEqual(slot0[VoiceProto.HDR_SIZE + 1], 0x00);

    // After ACK frees slot 0, full flag clears and wraparound write succeeds
    Test.assert(ring.onAckConfirmed(0));
    Test.assert(!ring.isFull());
    Test.assert(ring.appendChunk(chunk8k, 16, 1, 1795651200, -420, 999999, false));
    Test.assertEqual(ring.headSeq(), VoiceProto.RING_CAP + 1);

    Storage.clearValues();
    logger.debug("Full-ring protection & post-ACK wraparound verified across RING_CAP+1 slabs");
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
            forceStopImmediate();
        }
    }

    public function stopEndReason() as Number {
        return resumeFails ? VoiceProto.END_MIC_ERROR : VoiceCaptureEngine.stopEndReason();
    }
}

// Sends nothing: a transmit from inside a unit test hangs the simulator.
(:debug)
class TestTransport extends VoiceTransport {
    public function initialize() {
        VoiceTransport.initialize();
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
    var count = 0;
    var head = ring.headSeq();
    for (var seq = 0; seq < head; seq++) {
        var slab = ring.readSlab(seq);
        if (slab == null) {
            continue;
        }
        var sid = slab.decodeNumber(Lang.NUMBER_FORMAT_UINT16, segOpts).toNumber();
        if (sid != targetSegId) {
            continue;
        }
        if (count == 0) {
            sawStart = ((slab[5] & VoiceProto.FLAG_SEG_START) != 0);
        }
        sawEnd = ((slab[5] & VoiceProto.FLAG_SEG_END) != 0);
        out.addAll(slab.slice(VoiceProto.HDR_SIZE, slab.size()));
        count++;
    }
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
    // Queue 8 filler pages (consumed by tick()'s top-of-tick drained < 8 loop) followed by the
    // 4,254,264l (88,630 ms) page + continuation page (-1l) so CAP_STOPPING's drain loop genuinely drains them.
    var tinyAud = new [16]b;
    for (var fi = 0; fi < 8; fi++) {
        engStop.testCallbacks().onData(testBuildSyntheticOggPage(0x00, ((fi + 2).toLong()) * 48000l, serial, 3 + fi, tinyAud));
    }
    engStop.testCallbacks().onData(testBuildSyntheticOggPage(0x00, 4254264l, serial, 11, smallAud));
    engStop.testCallbacks().onData(testBuildSyntheticOggPage(0x01, -1l, serial, 12, smallAud));
    engStop.testCallbacks().onComplete();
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
    for (var i = 0; i < VoiceProto.BURST_SLABS - 1; i++) {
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

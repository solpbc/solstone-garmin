// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Toybox.Application.Storage;
import Toybox.Audio.Capture;
import Toybox.Lang;
import Toybox.System;
import Toybox.Test;

// Glow's microphone against a pretend one: numbered pages of any length, at any speed, in chunks of an eighth
// of a second. No sound is in them. A second is 300 bytes here, not 3,600, so that eleven minutes fit.

// Where a watch's timer is when a glow begins. It counts up from zero for 25 days, then from the lowest number there is.
(:debug)
var testClock as Number = 5000;
(:debug)
function testClocks() as Array<Number> { return [5000, -1500000000, 2147483647 - 20000] as Array<Number>; }

(:debug)
class TestGlowMic extends GlowMic {
    public var clock as Number = testClock;
    public var wall as Number = 1795651200;   // at clock 0
    private var _from as Number = testClock;
    public var zone as Number = 60;
    public var queue as GlowMicQueue?;        // while it runs, and until it has said it is done
    public var registeredQueue as GlowMicQueue?;
    public var initCalls as Number = 0;
    public var simState as Number = Capture.CAPTURE_UNINITIALIZED;
    public var stopLeavesUninitialized as Boolean = false;
    public var failOnStart as Boolean = false;
    public var hangStop as Boolean = false;
    public var starts as Number = 0;
    public var refuses as Boolean = false;
    public var pageMs as Number = 1000;
    public var rate as Number = 300;          // bytes a second
    public var speed as Number = 100;         // per cent
    public var silent as Boolean = false;
    public var next as Number = 0;            // the number of the next page
    public var pagesOf as Array<Number>;      // the first page of every start
    private var _running as Boolean = false;
    private var _sound as Number = 0;         // ms since the start, times 100
    private var _paged as Number = 0;         // pages since the start
    private var _bytes as ByteArray;
    private var _stopping as Number = 0;
    private var _offAt as Number = testClock - 60000;

    public function initialize(store as GlowStore, recorder as VoiceCaptureEngine, ring as VoiceStorageRing) {
        GlowMic.initialize(store, recorder, ring);
        _bytes = []b;
        pagesOf = [] as Array<Number>;
    }

    protected function nowMs() as Number { return clock; }
    protected function epoch() as Number { return wall + 5 + (clock - _from) / 1000; }
    protected function zoneMin() as Number { return zone; }
    protected function bytesPerSec() as Number { return rate; }

    protected function captureState() as Number {
        return _running ? Capture.CAPTURE_CAPTURING : simState;
    }

    protected function initCapture(pQueue as GlowMicQueue) as Void {
        if (refuses && !failOnStart) {
            throw new Lang.Exception();
        }
        initCalls++;
        registeredQueue = pQueue;
        simState = Capture.CAPTURE_STOPPED;
    }

    protected function doStartCapture() as Void {
        Test.assert(!_running && queue == null); // never while the last one is still going off, or right after
        Test.assert(clock - _offAt >= 1000);
        if (refuses || failOnStart) {
            throw new Lang.Exception();
        }
        starts++;
        pagesOf.add(next);
        clock += 105;
        queue = registeredQueue;
        _running = true;
        _sound = 0;
        _paged = 0;
        _bytes = testBuildFastOggPage(2, 0l, 7, 0, [79,112,117,115,72,101,97,100,1,1,56,1,128,62,0,0,0,0,0]b);
        _bytes.addAll(testBuildFastOggPage(0, 0l, 7, 1, [79,112,117,115,84,97,103,115,4,0,0,0,116,101,115,116,0,0,0,0]b));
    }

    protected function stopCapture() as Boolean {
        if (!_running) {
            return false;
        }
        _running = false;
        simState = stopLeavesUninitialized ? Capture.CAPTURE_UNINITIALIZED : Capture.CAPTURE_STOPPED;
        clock += 300;
        _stopping = 2;
        return true;
    }

    public function isRunning() as Boolean { return _running; }

    private function page(eos as Boolean) as Void {
        _paged++;
        var size = rate * pageMs / 1000 - 28;
        var payload = new [size]b;
        payload[0] = next >> 8;
        payload[1] = next & 0xFF;
        next++;
        _bytes.addAll(testBuildFastOggPage(eos ? 4 : 0, _paged.toLong() * pageMs * 48l, 7, _paged + 1, payload));
    }

    // An eighth of a second goes by.
    public function pass() as Void {
        clock += 125;
        var q = queue;
        if (q == null) {
            return;
        }
        if (_running) {
            if (!silent) {
                _sound += 125 * speed;
                while (_sound >= (_paged + 1) * pageMs * 100) {
                    page(false);
                }
                var most = rate / 8 + 1;
                var n = (_bytes.size() > most) ? most : _bytes.size();
                if (_bytes.size() > pageMs * rate / 1000 + 120) {
                    n = _bytes.size() - pageMs * rate / 1000;
                }
                if (n > 0) {
                    q.onData(_bytes.slice(0, n) as ByteArray);
                    _bytes = _bytes.slice(n, null) as ByteArray;
                }
            }
        } else if (!hangStop) {
            _stopping--;
            if (_stopping == 0) {
                page(true); // what was in it at the stop
                q.onData(_bytes);
                q.onComplete();
                queue = null;
                _offAt = clock;
            }
        }
    }
}

(:debug)
class GlowRecord {
    public var window as String;
    public var opened as Long;
    public var kind as Number;
    public var at as Number;
    public var length as Number;
    public var continues as Boolean;
    public var parts as Number = 0;
    public var bytes as ByteArray;

    public function initialize(b as ByteArray) {
        window = glowId(b, 24);
        opened = (GlowProto.u32(b, 56).toLong() << 32) | (GlowProto.u32(b, 60).toLong() & 0xFFFFFFFFl);
        kind = b[6];
        at = GlowProto.u32(b, 70);
        length = 0;
        continues = (b[5] & GlowProto.FLAG_CONTINUES) != 0;
        bytes = []b;
    }

    public function text() as String { return glowText(bytes); }
}

(:debug)
class GlowMicBench {
    public var disk as GlowDisk;
    public var store as TestGlowStore;
    public var recorder as VoiceCaptureEngine;
    public var mic as TestGlowMic;
    public var draws as Boolean = true;       // the page shows a change within a tick
    public var cutOff as Boolean = false;     // a clip may end in the middle of a page
    public var frozen as Number = 0;          // a clip is that much longer by the clock than its sound

    public function initialize(pageMs as Number) {
        Storage.clearValues();
        disk = new GlowDisk();
        disk.logs = false;
        store = new TestGlowStore(disk);
        store.slab = 1600;
        for (var i = 0; i < 20 && !store.isReady(); i++) {
            store.tick(true);
        }
        recorder = new VoiceCaptureEngine();
        mic = new TestGlowMic(store, recorder, new VoiceStorageRing());
        mic.pageMs = pageMs;
    }

    public function run(ms as Number) as Void {
        for (var i = 0; i < ms / 250; i++) {
            mic.pass();
            mic.pass();
            mic.tick();
            if (draws) {
                mic.shown();
            }
            store.tick(false);
        }
    }

    // The app stands still. What the microphone does meanwhile comes before the next tick, or after it.
    public function freeze(ms as Number, tickFirst as Boolean) as Void {
        var at = mic.clock;
        if (tickFirst) {
            mic.clock += ms;
            mic.tick();
            mic.clock = at;
        }
        for (var i = 0; i < ms / 125; i++) {
            mic.pass();
        }
        mic.tick();
    }

    public function note(text as String) as Boolean { return mic.addNote(glowBytes(text)); }

    public function close() as Void {
        mic.close();
        run(6000);
        Test.assert(!mic.isBusy() && !mic.isRunning() && !store.isWindowOpen());
    }

    // What is in the store, put together again, in order.
    public function records() as Array<GlowRecord> {
        var out = [] as Array<GlowRecord>;
        for (var slot = 0; slot < GlowProto.SLOTS; slot++) {
            var b = disk.data[GlowProto.FIRST_KEY + slot] as ByteArray?;
            if (b == null) {
                break;
            }
            Test.assert(GlowProto.isWhole(b));
            if (GlowProto.u16(b, 66) == 0) {
                out.add(new GlowRecord(b));
            }
            var r = out[out.size() - 1];
            Test.assertEqual(GlowProto.u16(b, 66), r.parts);
            r.parts++;
            r.length = GlowProto.u32(b, 74);
            r.bytes.addAll(b.slice(GlowProto.HDR_SIZE, null));
        }
        return out;
    }

    // The pages in one clip: a whole file by itself, and the numbers go on from the last. Returns the next number.
    public function readClip(r as GlowRecord, from as Number) as Number {
        var b = r.bytes;
        var pos = 0;
        var pages = 0;
        var next = from;
        var ends = 0;
        while (pos < b.size()) {
            if (cutOff && (pos + 27 > b.size() || pos + 27 + b[pos + 26] > b.size())) {
                return next;
            }
            Test.assertMessage(b[pos] == 0x4F && b[pos + 1] == 0x67 && b[pos + 2] == 0x67 && b[pos + 3] == 0x53, "page " + pages);
            var segs = b[pos + 26];
            var size = 0;
            for (var i = 0; i < segs; i++) {
                size += b[pos + 27 + i];
            }
            var at = pos + 27 + segs;
            if (cutOff && at + size > b.size()) {
                return next; // the phone takes the rest of a page away
            }
            Test.assertEqual(ends, 0);
            Test.assertEqual(b[pos + 5] & 2, (pages == 0) ? 2 : 0);
            if (pages >= 2) {
                Test.assertEqual((b[at] << 8) | b[at + 1], next);
                next++;
                var sound = 0l;
                for (var k = 7; k >= 0; k--) {
                    sound = (sound << 8) | b[pos + 6 + k].toLong();
                }
                Test.assertEqual(sound, (pages - 1).toLong() * mic.pageMs * 48l);
                Test.assertEqual(b[pos + 18] | (b[pos + 19] << 8), pages);
            }
            ends = b[pos + 5] & 4;
            pages++;
            pos = at + size;
        }
        Test.assertEqual(pos, b.size());
        Test.assertMessage(ends == 4 || cutOff, "no end after " + pages);
        Test.assert(pages > 2 && (pages - 2) * mic.pageMs <= 60000);
        return next;
    }

    public function clipsClosed() as Number {
        var n = 0;
        var items = store.items();
        for (var i = 0; i < items.size(); i++) {
            n += (items[i].kind == GlowProto.KIND_VOICE && items[i].closed) ? 1 : 0;
        }
        return n;
    }

    // Everything that has to hold for any glow. Returns the number of the page after the last.
    public function check() as Number {
        var all = records();
        var next = 0;
        var end = 0;          // of the item before, in its window
        var items = 0;
        var openWindow = "";
        var windowEnds = 0l;
        for (var i = 0; i < all.size(); i++) {
            var r = all[i];
            if (r.kind == GlowProto.KIND_END) {
                Test.assertEqual(r.window, openWindow);
                Test.assertEqual(r.text().find("\"duration\":" + ((end > 3000 || i + 1 == all.size() && windowEnds == 0l) ? end : 3000) + "}") != null, true);
                windowEnds = r.opened + end;
                openWindow = "";
                continue;
            }
            if (!r.window.equals(openWindow)) {
                Test.assertEqual(openWindow, ""); // the last one has its end record
                openWindow = r.window;
                items = 0;
                end = 0;
                Test.assertMessage(r.opened >= windowEnds, "window begins " + (windowEnds - r.opened) + " early");
                Test.assert(!r.continues);
            }
            Test.assertMessage(items == 0 || (r.continues ? r.at == end : r.at > end), "item " + i + " at " + r.at + " after " + end);
            if (r.kind == GlowProto.KIND_VOICE) {
                Test.assertMessage(r.length <= 61000 + frozen && r.at + r.length < 300000, "clip " + r.at + "+" + r.length);
                next = readClip(r, next);
            }
            end = r.at + r.length;
            items++;
        }
        Test.assertEqual(openWindow, "");
        return next;
    }
}

(:test)
function testGlowElevenMinutes(logger as Test.Logger) as Boolean {
    var lengths = [120, 500, 1000] as Array<Number>;
    for (var c = 0; c < lengths.size(); c++) {
        var t = new GlowMicBench(lengths[c]);
        t.mic.open(true);
        t.run(660000);
        Test.assertEqual(t.mic.voice(), GlowMic.VOICE_ON);
        t.close();
        Test.assertEqual(t.mic.ended(), GlowMic.END_NONE);
        Test.assertEqual(t.check(), t.mic.next);
        Test.assertEqual(t.mic.starts, 1);
        var all = t.records();
        var windows = 0;
        var alone = 0;
        for (var i = 0; i < all.size(); i++) {
            windows += (all[i].kind == GlowProto.KIND_END) ? 1 : 0;
            alone += (all[i].kind == GlowProto.KIND_VOICE && !all[i].continues) ? 1 : 0;
        }
        logger.debug("pages of " + lengths[c] + ": " + t.disk.writes + " writes, " + all.size() + " items, " + windows + " windows");
        Test.assertEqual(windows, 3);
        Test.assertEqual(alone, 3); // only the first clip of a window doesn't go on from another
    }
    return true;
}

// Every record of one kind.
(:debug)
function glowOf(all as Array<GlowRecord>, kind as Number) as Array<GlowRecord> {
    var out = [] as Array<GlowRecord>;
    for (var i = 0; i < all.size(); i++) {
        if (all[i].kind == kind) {
            out.add(all[i]);
        }
    }
    return out;
}

(:debug)
const GLOW_PAGES as Array<Number> = [120, 500, 1000];

// A microphone that gives three quarters of the sound; a new day; the wall clock put right either way.
(:test)
function testGlowTimeGoesWrong(logger as Test.Logger) as Boolean {
    for (var c = 0; c < 12; c++) {
        var t = new GlowMicBench(GLOW_PAGES[c % 3]);
        var kind = c / 3;
        if (kind == 0) {
            t.mic.speed = 75;
        } else if (kind == 1) {
            t.mic.wall += 86400 - (t.mic.wall + 3600) % 86400 - 5 - 2; // opened 2 s before midnight
        }
        t.mic.open(true);
        t.run(320000);
        if (kind >= 2) {
            t.mic.wall += (kind == 2) ? 3000 : -3000;
        }
        t.run(320000);
        Test.assertEqual(t.mic.voice(), GlowMic.VOICE_ON);
        t.close();
        Test.assertEqual(t.check(), t.mic.next);
        var ends = glowOf(t.records(), GlowProto.KIND_END);
        Test.assertEqualMessage(ends.size(), (kind == 1) ? 4 : 3, "case " + c);
        if (kind == 1) {
            Test.assert(ends[0].text().find("\"duration\":" ) != null && ends[0].at < 6000);
        }
    }
    return true;
}

// What is said just after a cut is kept however short it is, and a tap too long on its own isn't.
(:test)
function testGlowShortStretches(logger as Test.Logger) as Boolean {
    for (var c = 0; c < 12; c++) {
        var t = new GlowMicBench(GLOW_PAGES[c % 3]);
        t.mic.open(true);
        var cuts = (c < 6) ? 1 : 5; // the fifth ends the window
        while (t.clipsClosed() < cuts) {
            t.run(250);
        }
        t.run((c % 6 < 3) ? 500 : 2000);
        t.close();
        var all = t.records();
        Test.assertEqual(t.check(), t.mic.next);
        Test.assertEqual(glowOf(all, GlowProto.KIND_VOICE).size(), cuts + 1);
        Test.assertEqual(glowOf(all, GlowProto.KIND_END).size(), (c < 6) ? 1 : 2);
    }

    var u = new GlowMicBench(120);
    u.mic.open(true);
    u.run(1000);
    Test.assertEqual(u.mic.voice(), GlowMic.VOICE_ON);
    u.mic.want(false);
    u.run(3000);
    u.note("{}");
    u.close();
    Test.assertEqual(u.records().size(), 2);
    Test.assertEqual(u.records()[0].kind, GlowProto.KIND_NOTE);

    // Nothing at all: nothing is stored.
    u = new GlowMicBench(120);
    u.mic.open(false);
    u.run(2000);
    u.close();
    Test.assertEqual(u.records().size(), 0);
    return true;
}

// Voice, a long time in the notes, voice: what comes back begins a new window, because the old one is too long.
(:test)
function testGlowBackAfterLongNotes(logger as Test.Logger) as Boolean {
    var t = new GlowMicBench(500);
    t.mic.open(true);
    t.run(20000);
    t.mic.want(false);
    t.run(5000);
    Test.assert(t.note("{\"n\":1}"));
    t.run(225000);
    t.mic.want(true);
    t.run(20000);
    t.close();
    var all = t.records();
    Test.assertEqual(all.size(), 5);
    Test.assertEqual(all[1].kind, GlowProto.KIND_NOTE);
    Test.assert(!all[1].window.equals(all[3].window));
    Test.assert(all[3].opened - all[1].opened > 220000l);
    Test.assertEqual(t.check(), t.mic.next);
    Test.assertEqual(t.mic.starts, 2);
    return true;
}

// A watch that has been on for weeks: its timer is below zero, or goes there while glow is open.
(:test)
function testGlowOnAWatchLeftOn(logger as Test.Logger) as Boolean {
    var clocks = testClocks();
    for (var c = 0; c < clocks.size(); c++) {
        testClock = clocks[c];
        var t = new GlowMicBench(1000);
        testClock = 5000;
        t.mic.open(true);
        t.run(3000);
        Test.assertEqualMessage(t.mic.voice(), GlowMic.VOICE_ON, "clock " + clocks[c]);
        t.run(30000);
        t.mic.want(false);
        t.run(6000);
        Test.assert(t.note("{}"));
        t.mic.want(true);
        t.run(20000);
        Test.assertEqual(t.mic.voice(), GlowMic.VOICE_ON);
        t.disk.refuseTail = true;
        t.close();
        t.disk.refuseTail = false;
        Test.assertEqual(t.check(), t.mic.next);
        var all = t.records();
        Test.assertEqual(all.size(), 4); // one window
        Test.assert(all[2].at > 30000 && all[2].at < 70000);
    }
    return true;
}

// Storage refuses a piece while something is still on its way there. Everything that was taken is kept, in its
// order, and the glow ends and says why.
(:test)
function testGlowARefusedPieceLosesNothing(logger as Test.Logger) as Boolean {
    for (var k = 0; k < 8; k++) {
        var c = (k == 7) ? 5 : k; // and glow is opened again at once
        var t = new GlowMicBench(1000);
        t.draws = false;
        var notes = 4;
        if (c == 3) {        // a note by itself
            t.mic.open(false);
            t.disk.refuseSlabsOver = 0;
            Test.assert(t.note("{\"n\":0}"));
            notes = 1;
        } else {
            t.mic.open(c < 5);
            for (var n = 0; c >= 5 && n < 98; n++) {
                Test.assert(t.note("{}"));
                t.run(250);
            }
            t.mic.want(true);
            t.run(12000);
            if (c == 1) {
                t.store.slab = 40; // every chunk of sound is a piece, so one comes while the microphone goes off
            }
            if (c == 2 || c == 4) {
                notes = 0;
                t.mic.close();
            } else {
                t.mic.want(false);
                for (var n = 0; n < 4; n++) {
                    Test.assert(t.note("{\"n\":" + n + "}"));
                }
            }
            t.disk.refuseSlabsOver = (c == 6) ? 100000 : 0;
            if (c == 4) {    // the app is stopped
                t.mic.finishNow();
            } else if (k == 7) {
                t.mic.open(false);
                Test.assert(t.mic.isOpen());
                t.mic.close();
            }
        }
        t.run(5000);
        Test.assertEqualMessage(t.mic.ended(), (c == 6) ? GlowMic.END_NONE : GlowMic.END_FULL, "case " + c);
        Test.assertEqualMessage(t.mic.isWhole(), c != 5, "case " + c);
        Test.assertEqual(t.mic.isOpen(), c == 6);
        Test.assertEqual(t.store.isOwing(), c != 6);
        t.disk.refuseSlabsOver = 100000;
        t.store.tick(true);
        t.close();
        Test.assert(!t.store.isOwing());
        var all = glowOf(t.records(), GlowProto.KIND_NOTE);
        var from = all.size() - notes;
        if (c == 5) {        // the window had two places left, and a new one can't begin
            from = 98;
            notes = 1;
        }
        Test.assertEqualMessage(all.size(), from + notes, "case " + c);
        Test.assertEqual(from, (c >= 5) ? 98 : 0);
        for (var n = 0; n < notes; n++) {
            Test.assertEqual(all[from + n].text(), "{\"n\":" + n + "}");
        }
        t.cutOff = k == 4 || k == 7; // nobody waited for the microphone's last page
        var next = t.check();
        Test.assertMessage(t.cutOff || next == t.mic.next, "case " + k + " has sound up to " + next + " of " + t.mic.next);
    }
    return true;
}

// One was lost when glow was opened again. The next glow ends itself with all of its own stored, and doesn't hide that.
(:test)
function testGlowTheNextEndHidesNoLoss(logger as Test.Logger) as Boolean {
    var t = new GlowMicBench(1000);
    t.draws = false;
    t.mic.open(false);
    for (var n = 0; n < 98; n++) {
        Test.assert(t.note("{}"));
        t.run(250);
    }
    t.mic.want(true);
    t.run(5000);
    t.mic.want(false);
    Test.assert(t.note("{}") && t.note("{}"));
    t.disk.refuseSlabsOver = 0;
    t.mic.open(false);
    Test.assert(t.mic.isOpen() && !t.mic.isWhole());
    t.disk.refuseSlabsOver = 100000;
    t.store.tick(true);
    Test.assert(t.note("{}"));
    t.disk.refuseSlabsOver = 0;
    Test.assert(t.note("{}"));
    t.run(1000);
    Test.assert(!t.mic.isOpen() && !t.mic.isWhole());
    Test.assertEqual(t.mic.ended(), GlowMic.END_FULL);
    return true;
}

// Storage refuses the piece that closes a clip. What came in after the cut is kept behind it, and in 1, where the
// window ends there too, it isn't, and nothing says it is.
(:test)
function testGlowRefusedAtACut(logger as Test.Logger) as Boolean {
    for (var c = 0; c < 2; c++) {
        var t = new GlowMicBench(1000);
        t.store.slab = 20000; // so that only a cut stores anything
        t.mic.open(true);
        t.run((c == 0) ? 20000 : 215000);
        Test.assertEqual(t.clipsClosed(), (c == 0) ? 0 : 4);
        t.disk.refuseSlabsOver = 0;
        t.run(60000);
        Test.assert(!t.mic.isOpen() && t.store.isOwing());
        Test.assertEqual(t.mic.ended(), GlowMic.END_FULL);
        Test.assertEqual(t.mic.isWhole(), c == 0);
        t.disk.refuseSlabsOver = 100000;
        t.store.tick(true);
        t.close();
        t.cutOff = c == 1;
        var next = t.check();
        Test.assertEqual(t.clipsClosed(), (c == 0) ? 2 : 5);
        Test.assertMessage((next == t.mic.next) == (c == 0), "case " + c + " has sound up to " + next + " of " + t.mic.next);
    }
    return true;
}

// Notes tapped before the microphone has gone off: right after the clip, in the order they were tapped.
(:test)
function testGlowNotesWaitForTheClip(logger as Test.Logger) as Boolean {
    for (var c = 0; c < 4; c++) {
        var t = new GlowMicBench(1000);
        t.draws = false;
        t.mic.open(true);
        t.run((c == 3) ? 239500 : 12000);
        t.mic.want(false);
        for (var n = 0; n < 4; n++) {
            Test.assert(t.note("{\"n\":" + n + "}"));
        }
        Test.assert(!t.mic.takesNote() && !t.note("{\"n\":4}"));
        if (c == 1) {
            t.cutOff = true;
            t.mic.finishNow(); // the app is stopped
        } else if (c == 2) {
            t.mic.want(true);  // too soon: the notes go first
            t.run(8000);
            Test.assertEqual(t.mic.starts, 2);
            Test.assertEqual(t.mic.voice(), GlowMic.VOICE_ON);
        }
        t.close();
        var all = t.records();
        var notes = glowOf(all, GlowProto.KIND_NOTE);
        Test.assertEqual(notes.size(), 4);
        for (var n = 0; n < 4; n++) {
            Test.assertEqual(notes[n].text(), "{\"n\":" + n + "}");
        }
        t.check();
    }

    // Back before anything was tapped or the microphone went off: it just goes on.
    var u = new GlowMicBench(1000);
    u.draws = false;
    u.mic.open(true);
    u.run(5000);
    u.mic.want(false);
    Test.assert(u.mic.isLeaving() && u.mic.voice() == GlowMic.VOICE_OFF);
    u.run(500);
    u.mic.want(true);
    u.run(5000);
    Test.assertEqual(u.mic.starts, 1);
    u.close();
    Test.assertEqual(u.check(), u.mic.next);
    return true;
}

// What makes it falter, each just outside its limit, and just inside.
(:test)
function testGlowMicrophoneFalters(logger as Test.Logger) as Boolean {
    for (var c = 0; c < 9; c++) {
        var t = new GlowMicBench(500);
        t.mic.open(true);
        t.run(10000);
        var fine = false;
        if (c == 0) {
            t.mic.silent = true;
            t.run(4500);
            t.mic.silent = false;
            fine = true;
        } else if (c == 1) {
            t.mic.silent = true;
            t.run(5500);
        } else if (c == 2) {
            t.mic.speed = 72;
            t.run(130000);
            fine = true;
        } else if (c == 3) {
            t.mic.speed = 66;
            t.run(130000);
        } else if (c == 4) {
            (t.mic.queue as GlowMicQueue).onError(Capture.CAPTURE_ERR_BACKGROUNDED);
            t.run(500);
        } else if (c == 5 || c == 6) {
            t.freeze(6000, c == 6);
            fine = true;
        } else if (c == 7) {
            t.freeze(20000, false);
            t.run(5000);
        } else {
            t.disk.refuseSlabsOver = 0;
            t.run(10000);
            Test.assertEqual(t.mic.ended(), GlowMic.END_FULL);
            t.disk.refuseSlabsOver = 100000;
            t.store.tick(true);
        }
        t.run(3000);
        Test.assertEqual(t.mic.isOpen(), fine);
        Test.assertEqual(t.mic.ended(), fine ? GlowMic.END_NONE : ((c == 8) ? GlowMic.END_FULL : GlowMic.END_FALTERED));
        Test.assertEqual(t.mic.isWhole(), c != 7);
        t.close();
        t.store.tick(true);
        var got = (c >= 7) ? t.records() : null;
        if (got == null) {
            Test.assertEqual(t.check(), t.mic.next);
        } else {
            // Everything before the hole, nothing after it, and an end record.
            t.cutOff = true;
            Test.assert(t.readClip(got[0], 0) > 20);
            Test.assertEqual(got.size(), 2);
            Test.assertEqual(got[1].kind, GlowProto.KIND_END);
        }
    }

    // It stands still in the moment the owner closes it.
    var v = new GlowMicBench(500);
    v.mic.open(true);
    v.run(10000);
    v.mic.close();
    v.freeze(20000, false);
    v.run(5000);
    Test.assertEqual(v.mic.ended(), GlowMic.END_FALTERED);
    Test.assert(!v.mic.isWhole());

    // It never gives a sound, or doesn't start at all: notes go on.
    for (var c = 0; c < 2; c++) {
        var t = new GlowMicBench(500);
        t.mic.silent = c == 0;
        t.mic.refuses = c == 1;
        t.mic.open(true);
        Test.assertEqual(t.mic.voice(), GlowMic.VOICE_WAITING);
        t.run(9000);
        Test.assertEqual(t.mic.voice(), GlowMic.VOICE_FAILED);
        Test.assert(t.mic.isOpen() && !t.mic.isRunning() && !t.mic.isBusy());
        Test.assert(t.note("{\"n\":1}"));
        t.mic.silent = false;
        t.mic.refuses = false;
        t.mic.want(true);
        Test.assertEqual(t.mic.voice(), GlowMic.VOICE_WAITING);
        t.run(3000);
        Test.assertEqual(t.mic.voice(), GlowMic.VOICE_ON);
        t.close();
        Test.assertEqual(t.check(), t.mic.next);
        Test.assertEqual(t.records().size(), (c == 0) ? 4 : 3); // what it hands over at the stop is kept
    }
    return true;
}

// The store fills up while the owner talks. What they tap in the moment it closes still fits.
(:test)
function testGlowFillsTheStore(logger as Test.Logger) as Boolean {
    // From the fifth on its window is too old for another item, and in the last two it is another day as well.
    for (var c = 0; c < 8; c++) {
        var t = new GlowMicBench(1000);
        t.cutOff = true;
        t.store.slab = (c < 4) ? 400 : 480;
        t.mic.open(true);
        for (var i = 0; i < 2000 && t.disk.writes < 151 - 2 * (c % 4); i++) {
            t.run(250);
        }
        Test.assert(t.mic.isOpen());
        t.mic.want(false);
        for (var n = 0; n < 4; n++) {
            Test.assert(t.note("{\"n\":" + n + "}"));
        }
        if (c >= 6) {
            t.mic.wall += 86400;
        }
        if (c % 2 == 1) {
            t.mic.finishNow();
        }
        t.close();
        var notes = glowOf(t.records(), GlowProto.KIND_NOTE);
        Test.assertEqual(notes.size(), 4);
        Test.assertEqual(notes[3].window, glowOf(t.records(), GlowProto.KIND_VOICE)[0].window);
        Test.assert(c < 4 || notes[0].at > 220000);
        Test.assert(t.check() > t.mic.next - 4); // the last of the sound may find no room
    }
    // It ends by itself, wherever the last pieces fall, with slabs as long as the watch's. In the later cases a window
    // ends when there isn't a minute left.
    for (var c = 0; c < 9; c++) {
        var u = new GlowMicBench(GLOW_PAGES[c % 3]);
        u.store.slab = 680;
        u.mic.open(false);
        for (var n = 0; n < [0, 14, 22][c / 3]; n++) {
            Test.assert(u.note("{}"));
            u.run(250); // a glow of more than 3 s, as check() wants of one with another behind it
        }
        u.mic.close();
        u.mic.open(true);
        u.run(400000);
        Test.assertEqual(u.mic.ended(), GlowMic.END_FULL);
        Test.assert(!u.mic.isBusy() && u.mic.isWhole());
        Test.assertEqual(u.check(), u.mic.next);
        logger.debug("page " + u.mic.pageMs + ": " + u.mic.clock + ", " + u.disk.writes + " writes");
    }
    return true;
}

// The app stands still for as long as the queue lasts, in the last clip of a window.
(:test)
function testGlowWindowAfterAFreeze(logger as Test.Logger) as Boolean {
    for (var c = 0; c < 6; c++) {
        var t = new GlowMicBench(GLOW_PAGES[c % 3]);
        t.mic.speed = 72;
        t.mic.open(false);
        Test.assert(t.note("{}")); // so that the last cut comes just before 220 s, or before 239 s
        t.run((c < 3) ? 52000 : 14000);
        t.mic.want(true);
        t.run((c < 3) ? 220500 : 274500);
        t.freeze(15000, false);
        t.frozen = 15000;
        t.run(120000);
        t.close();
        Test.assertEqual(t.mic.ended(), GlowMic.END_NONE);
        Test.assertEqual(t.check(), t.mic.next);
        var all = t.records();
        for (var i = 0; i < all.size(); i++) {
            if (all[i].kind == GlowProto.KIND_END) {
                logger.debug("case " + c + ": window until " + (all[i - 1].at + all[i - 1].length) + ", last clip at " + all[i - 1].at);
            }
        }
    }
    return true;
}

// Notes with a store almost full, in a window that is over: the tap is refused before it is shown as taken.
(:test)
function testGlowNoRoomForAnotherWindow(logger as Test.Logger) as Boolean {
    var t = new GlowMicBench(1000);
    t.mic.open(false);
    var n = 0;
    while (t.mic.takesNote()) {
        Test.assert(t.note("{}"));
        n++;
        t.run((n > 140) ? 60000 : 250);
        Test.assert(n < 170);
    }
    Test.assert(!t.note("{}"));
    t.close();
    t.check();
    Test.assertEqual(glowOf(t.records(), GlowProto.KIND_NOTE).size(), n);
    Test.assert(n > 140);
    return true;
}

// Opened again while the last one is still closing, or the app stopped at any moment.
(:test)
function testGlowClosesInOneCall(logger as Test.Logger) as Boolean {
    for (var c = 0; c < 6; c++) {
        var t = new GlowMicBench(GLOW_PAGES[c % 3]);
        t.mic.open(true);
        t.run(60000);
        if (c < 3) {
            t.mic.close();
            t.run(250 * c);
        }
        for (var i = 0; i < 6; i++) {
            t.mic.pass(); // with some still in the queue
        }
        var first = t.mic.next;
        t.mic.open(true);
        Test.assertEqual(t.mic.voice(), GlowMic.VOICE_WAITING);
        t.run(10000);
        Test.assertEqual(t.mic.starts, 2);
        Test.assertEqual(t.mic.voice(), GlowMic.VOICE_ON);
        t.close();
        var all = t.records();
        var ends = glowOf(all, GlowProto.KIND_END);
        Test.assertEqual(ends.size(), 2);
        Test.assert(!ends[0].window.equals(ends[1].window));
        t.cutOff = true; // the first was closed before the microphone had handed over its last page
        var clips = glowOf(all, GlowProto.KIND_VOICE);
        Test.assertEqual(clips.size(), 3);
        Test.assertEqual(clips[1].window, ends[0].window);
        Test.assertEqual(t.readClip(clips[2], t.mic.pagesOf[1]), t.mic.next);
        logger.debug("case " + c + ": first page of the second start " + t.mic.pagesOf[1] + ", last before " + first);
    }

    // It stood still, and more waits than one call has time for, or than there was room for. That isn't kept, and it
    // says so. What the microphone hands over after that says nothing about the glow that follows.
    var waiting = [80, 20, 150] as Array<Number>;
    for (var c = 0; c < 6; c++) {
        var kept = c % 3 == 1;
        var t = new GlowMicBench(500);
        t.mic.open(true);
        t.run(10000);
        for (var i = 0; i < waiting[c % 3]; i++) {
            t.mic.pass();
        }
        if (c < 3) {
            t.mic.finishNow();
        } else {
            t.mic.open(true);
        }
        Test.assertEqual(t.mic.isWhole(), kept);
        Test.assertEqual(t.mic.ended(), kept ? GlowMic.END_NONE : GlowMic.END_FALTERED);
        t.mic.open(true); // told
        t.run(10000);
        Test.assertEqual(t.mic.voice(), GlowMic.VOICE_ON);
        Test.assert(t.mic.isWhole());
        t.close();
    }
    return true;
}

(:test)
function testGlowMicReuseAndTimeoutRecovery(logger as Test.Logger) as Boolean {
    // 1. Repeated starts with CAPTURE_STOPPED reuse init #1 and its callback queue (initCalls == 1).
    var t = new GlowMicBench(1000);
    t.mic.open(true);
    t.run(5000);
    Test.assertEqual(t.mic.voice(), GlowMic.VOICE_ON);
    Test.assertEqual(t.mic.initCalls, 1);
    var q1 = t.mic.registeredQueue;
    Test.assert(q1 != null);
    t.mic.want(false);
    t.run(3000);
    Test.assertEqual((q1 as GlowMicQueue).testHeldChunks(), 0); // zero ByteArrays retained on close!
    t.mic.want(true);
    t.run(5000);
    Test.assertEqual(t.mic.voice(), GlowMic.VOICE_ON);
    Test.assertEqual(t.mic.starts, 2);
    Test.assertEqual(t.mic.initCalls, 1); // reused without re-init!
    Test.assert(t.mic.registeredQueue == q1);
    t.close();
    Test.assertEqual((q1 as GlowMicQueue).testHeldChunks(), 0);
    Test.assert(t.check() > 0);

    // 2. CAPTURE_UNINITIALIZED after stop forces re-init (initCalls == 2).
    var t2 = new GlowMicBench(1000);
    t2.mic.stopLeavesUninitialized = true;
    t2.mic.open(true);
    t2.run(5000);
    t2.mic.want(false);
    t2.run(3000);
    t2.mic.want(true);
    t2.run(5000);
    Test.assertEqual(t2.mic.initCalls, 2);
    t2.close();

    // 3. initCapture succeeds, doStartCapture throws -> resets _initialized so next start re-inits.
    var t3 = new GlowMicBench(1000);
    t3.mic.failOnStart = true;
    t3.mic.open(true);
    t3.run(2000);
    Test.assertEqual(t3.mic.voice(), GlowMic.VOICE_FAILED);
    Test.assertEqual(t3.mic.initCalls, 1);
    t3.mic.failOnStart = false;
    t3.mic.want(true);
    t3.run(5000);
    Test.assertEqual(t3.mic.voice(), GlowMic.VOICE_ON);
    Test.assertEqual(t3.mic.initCalls, 2);
    t3.close();

    // 4. STOPPING timeout drops late callbacks on reused queue and resets _initialized.
    var t4 = new GlowMicBench(1000);
    t4.mic.open(true);
    t4.run(5000);
    var q4 = t4.mic.registeredQueue as GlowMicQueue;
    t4.mic.hangStop = true; // OS never fires onComplete -> triggers STOP_MS timeout
    t4.mic.want(false);
    t4.run(6000); // DRAW_MS (1000) + STOP_MS (3000) + REST_MS (1000) -> OFF!
    t4.mic.queue = null;
    t4.mic.hangStop = false;
    // Late callbacks arriving after timeout must be dropped cleanly
    q4.onData(new [128]b);
    q4.onComplete();
    Test.assertEqual(q4.testHeldChunks(), 0);
    Test.assert(!q4.done);
    t4.mic.want(true);
    t4.run(5000);
    Test.assertEqual(t4.mic.voice(), GlowMic.VOICE_ON);
    Test.assertEqual(t4.mic.initCalls, 2); // forced re-init after STOPPING timeout!
    t4.close();
    logger.debug("GlowMic persistent queue reuse, zero retention & timeout recovery verified");
    return true;
}

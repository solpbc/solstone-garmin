// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Toybox.Application.Storage;
import Toybox.Graphics;
import Toybox.Lang;
import Toybox.System;
import Toybox.Test;
import Toybox.WatchUi;

// The glow page in the whole app, with a pretend microphone, recorder and phone, on the microphone's clock.

(:debug)
class TestRecorder extends TestCapture {
    public var refuses as Boolean = false;
    public var forgets as Number = 0;

    public function initialize() { TestCapture.initialize(); }

    public function startSession(startSegId as Number) as Boolean {
        return refuses ? false : TestCapture.startSession(startSegId);
    }

    public function stopEndReason() as Number {
        return refuses ? VoiceProto.END_MIC_DENIED : TestCapture.stopEndReason();
    }

    public function forgetSetup() as Void {
        forgets++;
        TestCapture.forgetSetup();
    }
}

(:debug)
class TestGlowPage extends GlowPage {
    private var _app as TestGlowApp;
    public var redraws as Number = 0;
    public var failCacheAlloc as Boolean = false;
    public var cacheAllocCalls as Number = 0;

    public function initialize(app as TestGlowApp, scene as String) {
        _app = app;
        GlowPage.initialize(app, scene);
    }

    protected function nowMs() as Number { return (_app.testMic as TestGlowMic).clock; }
    protected function isLit() as Boolean { return _app.lit; }
    protected function pop(slide as WatchUi.SlideType) as Void { _app.pops++; }
    protected function requestRedraw() as Void { redraws++; }
    protected function createNotesCache() as Graphics.BufferedBitmapReference {
        cacheAllocCalls++;
        if (failCacheAlloc) {
            throw new Graphics.OutOfGraphicsMemoryException("pool full");
        }
        return GlowPage.createNotesCache();
    }
}

(:debug)
class TestGlowApp extends VoiceController {
    public var testMic as TestGlowMic?;
    public var lit as Boolean = true;
    public var pops as Number = 0;
    public var buzzes as Number = 0;
    public var glowAllowed as Boolean = GLOW_ENABLED;
    public var voiceWatch as Boolean = true;

    public function initialize(block as Number) { VoiceController.initialize(block); }

    protected function newPage(scene as String) as GlowPage { return new TestGlowPage(self, scene); }
    protected function isGlowEnabled() as Boolean { return glowAllowed; }
    protected function hasGlowVoice() as Boolean { return voiceWatch; }
    protected function buzz() as Void { buzzes++; }
}

(:debug)
class TestHomeKeys extends VoiceInputDelegate {
    public var page as TestGlowPage?;

    public function initialize(ctrl as VoiceController, view as VoiceView) { VoiceInputDelegate.initialize(ctrl, view); }

    protected function show(pPage as GlowPage) as Void {
        page = pPage as TestGlowPage;
        pPage.onShow();
    }
}

(:debug)
class GlowAppBench {
    public var glow as GlowMicBench;
    public var app as TestGlowApp;
    public var tx as TestGlowSender;
    public var recorder as TestRecorder;
    public var view as VoiceView;
    public var home as TestHomeKeys;
    public var draws as Boolean = true;
    public var covered as Boolean = false;
    private var _dc as Graphics.Dc;
    private var _w as Number;
    private var _h as Number;

    public function initialize(offer as Array<Object>?, block as Number) {
        glow = new GlowMicBench(500);
        if (offer != null) {
            Storage.setValue(GlowProto.K_OFFER, offer as Storage.ValueType);
        }
        recorder = new TestRecorder();
        app = new TestGlowApp(block);
        app.testStopTimer();
        app.testUseHardware(recorder, new TestTransport());
        tx = new TestGlowSender(glow.store);
        useStore(glow.store);
        view = new VoiceView(app);
        home = new TestHomeKeys(app, view);
        var s = System.getDeviceSettings();
        _w = s.screenWidth;
        _h = s.screenHeight;
        _dc = (Graphics.createBufferedBitmap({ :width => _w, :height => _h }).get() as Graphics.BufferedBitmap).getDc();
        run(1000);
    }

    public function useStore(store as TestGlowStore) as Void {
        var clock = glow.mic.clock;
        glow.store = store;
        glow.mic = new TestGlowMic(store, recorder, new VoiceStorageRing());
        glow.mic.clock = clock;
        glow.mic.pageMs = 500;
        app.testMic = glow.mic;
        tx = new TestGlowSender(store);
        tx.connected = false;
        tx.testNoHello();
        app.testUseGlow(store, glow.mic, tx);
    }

    public function page() as TestGlowPage { return home.page as TestGlowPage; }
    public function isUp() as Boolean { return home.page != null; }
    public function dc() as Graphics.Dc { return _dc; }

    public function run(ms as Number) as Void {
        for (var i = 0; i < ms / 250; i++) {
            glow.mic.pass();
            beat();
            glow.mic.pass();
            beat();
            tx.clock = glow.mic.clock;
            app.onMasterTick();
            afterwards();
        }
    }

    private function beat() as Void {
        var p = home.page;
        if (p != null && p.isMoving()) {
            p.beat();
        }
    }

    // What the system does between two ticks: it draws, and takes a popped page away.
    public function afterwards() as Void {
        var p = home.page;
        if (p == null) {
            return;
        }
        if (app.pops > 0) {
            app.pops--;
            Test.assertEqual(app.pops, 0); // never twice
            p.onHide();
            Test.assert(!p.isMoving() && !p.holdsPictures() && p.isClosing());
            home.page = null;
            return;
        }
        if (draws && !covered) {
            p.onUpdate(_dc);
        }
    }

    public function open() as Void {
        home.pageBack(true);
        Test.assert(isUp());
        afterwards();
    }

    // One of the four places for a choice.
    public function choice(i as Number) as Void {
        page().touch(_w / 2 + ((i % 2 == 0) ? -_w : _w) * 19 / 100, _h / 2 + ((i < 2) ? -_h : _h) * 11 / 100);
        afterwards();
    }

    public function tap(xPct as Number, yPct as Number) as Void {
        page().touch(_w * xPct / 100, _h * yPct / 100);
        afterwards();
    }

    public function key(k as WatchUi.Key) as Void {
        page().press(k);
        afterwards();
    }

    public function swipeUp(fromPct as Number) as Void {
        page().swipeUp(_h * fromPct / 100);
        afterwards();
    }

    public function closeAndSettle() as Void {
        page().leave();
        afterwards();
        run(6000);
        Test.assert(!isUp() && !glow.mic.isBusy() && !glow.mic.isRunning() && !glow.store.isWindowOpen());
    }

    public function facts() as FaceFacts { return FaceSource.facts(app.getSnapshot()); }

    // Voice, as an owner has it from the second glow on.
    public function toVoice() as Void {
        app.glowKept().setGuided(true);
        open();
        run(3000);
        Test.assertEqual(page().shows(), GlowPage.SHOWS_VOICE);
        Test.assertEqual(glow.mic.voice(), GlowMic.VOICE_ON);
    }
}

(:debug)
function testGlowOffer(glow as Number, voice as Number, mark as String) as Array<Object> {
    return [glow, voice, "stars", mark, "", 20000] as Array<Object>;
}

(:test)
function testGlowOneWalk(logger as Test.Logger) as Boolean {
    glowWalk();
    return true;
}

// The same on a watch that has been on for weeks: its timer is below zero, or goes there on the way.
(:test)
function testGlowOneWalkOnAWatchLeftOn(logger as Test.Logger) as Boolean {
    var clocks = testClocks();
    for (var c = 1; c < clocks.size(); c++) {
        testClock = clocks[c] - 20000;
        glowWalk();
    }
    testClock = 5000;
    return true;
}

(:debug)
function glowWalk() as Void {
    var t = new GlowAppBench(testGlowOffer(1, 1, "a"), VoiceProto.LAUNCH_OK);
    t.open();
    var p = t.page();
    Test.assertEqual(p.shows(), GlowPage.SHOWS_GUIDE);
    t.run(3000);
    t.tap(50, 40); // reading isn't agreeing
    t.tap(50, 83);
    t.tap(50, 83);
    t.run(35000); // take your time: nothing is on
    Test.assertEqual(p.shows(), GlowPage.SHOWS_GUIDE);
    Test.assertEqual(t.glow.mic.starts, 0);
    Test.assert(!t.app.glowKept().isGuided(false));
    t.tap(50, 83);
    Test.assertEqual(p.shows(), GlowPage.SHOWS_VOICE); // paper immediately with microphone is starting
    Test.assertEqual(t.glow.mic.voice(), GlowMic.VOICE_WAITING);
    Test.assert(new GlowKept().isGuided(true));
    t.run(5000);
    Test.assertEqual(p.shows(), GlowPage.SHOWS_VOICE);
    Test.assertEqual(t.glow.mic.voice(), GlowMic.VOICE_ON);
    // Taps outside the bottom-centre `notes` target leave voice on (middle, edges, above 0.72h).
    t.tap(50, 50);
    t.tap(10, 83);
    t.tap(90, 83);
    t.tap(50, 70);
    Test.assertEqual(p.shows(), GlowPage.SHOWS_VOICE);
    Test.assertEqual(t.glow.mic.voice(), GlowMic.VOICE_ON);
    t.tap(50, 83);
    Test.assertEqual(p.shows(), GlowPage.SHOWS_NOTES);
    t.choice(0);
    t.choice(0);
    var note = p.taken() as String;
    Test.assert(note.find("i feel ") == 0);
    t.run(3000);
    Test.assert(p.taken() == null && !t.glow.mic.isRunning());
    t.tap(50, 83);
    Test.assertEqual(p.shows(), GlowPage.SHOWS_VOICE); // return to voice shows paper immediately
    Test.assertEqual(t.glow.mic.voice(), GlowMic.VOICE_WAITING);
    t.run(5000);
    Test.assertEqual(p.shows(), GlowPage.SHOWS_VOICE);
    Test.assertEqual(t.glow.mic.voice(), GlowMic.VOICE_ON);
    t.swipeUp(60);
    Test.assert(!t.isUp() && t.glow.mic.isRunning()); // it slides away first
    t.run(6000);
    Test.assert(!t.glow.mic.isBusy());
    Test.assertEqual(t.app.buzzes, 0);
    Test.assert(!t.facts().needsReading());
    t.glow.check();
    var all = t.glow.records();
    Test.assertEqual(all.size(), 4);
    Test.assertEqual(all[0].kind, GlowProto.KIND_VOICE);
    Test.assert(all[1].text().find("\"text\":\"" + note + "\"") != null);
    Test.assertEqual(all[2].kind, GlowProto.KIND_VOICE);
    Test.assertEqual(all[3].kind, GlowProto.KIND_END);

    // The next one opens as this one was left, and knows the note.
    t.open();
    p = t.page();
    Test.assertEqual(p.shows(), GlowPage.SHOWS_VOICE);
    t.run(2000);
    t.key(WatchUi.KEY_ENTER);
    t.swipeUp(60);
    Test.assertEqual(p.firstRow(), 4);
    Test.assertEqual(p.rows()[4].label, note);
    t.tap(50, 83); // only the four have a way back to voice under them
    t.tap(50, 18);
    Test.assert(p.firstRow() == 4 && p.shows() == GlowPage.SHOWS_NOTES);
    t.key(WatchUi.KEY_ESC);
    Test.assert(t.isUp() && p.firstRow() == 0);
    t.swipeUp(60);
    t.choice(0);
    Test.assertEqual(p.taken() as String, note);
    t.run(2000);
    t.key(WatchUi.KEY_ESC);
    t.run(6000);
    Test.assert(!t.isUp());
    all = t.glow.records();
    Test.assert(all[all.size() - 2].text().find("\"via_recent\":true") != null);
    t.open();
    Test.assertEqual(t.page().shows(), GlowPage.SHOWS_NOTES);
    t.closeAndSettle();
}

(:test)
function testGlowOpensOnlyWhenItMay(logger as Test.Logger) as Boolean {
    var t = new GlowAppBench(testGlowOffer(1, 1, "a"), VoiceProto.LAUNCH_OK);
    t.home.pageBack(false); // the UP key
    t.home.onNextPage();
    Test.assert(t.view.isDetails());
    t.home.pageBack(true); // a swipe down leaves the details
    Test.assert(!t.view.isDetails() && !t.isUp());
    t.view.onPowerChanged(false);
    t.home.pageBack(true); // it lit the screen
    Test.assert(!t.isUp());
    t.view.onPowerChanged(true);

    // Never over a recording.
    Test.assert(t.app.start());
    Test.assertEqual(t.app.currentPhase(), VoiceProto.PHASE_STARTING);
    Test.assert(!t.app.canOpenGlow());
    t.recorder.testCallbacks().onData(testSilentOgg(3, 0, 601));
    t.app.onMasterTick();
    Test.assertEqual(t.app.currentPhase(), VoiceProto.PHASE_ACTIVE);
    Test.assert(!t.app.canOpenGlow());
    t.app.stop();
    if (t.recorder.isRecording()) {
        Test.assert(!t.app.canOpenGlow());
    }
    testFinishStop(t.app);
    Test.assert(t.app.canOpenGlow());

    var offers = [null, testGlowOffer(0, 1, "a")];
    for (var i = 0; i < offers.size(); i++) {
        t = new GlowAppBench(offers[i], VoiceProto.LAUNCH_OK);
        t.home.pageBack(true);
        Test.assert(!t.isUp());
    }
    // Not while it can't read whether there is more. It isn't full, it just doesn't know yet.
    t = new GlowAppBench(testGlowOffer(1, 1, "a"), VoiceProto.LAUNCH_OK);
    t.toVoice();
    t.closeAndSettle();
    var end = GlowProto.FIRST_KEY;
    while (t.glow.disk.data[end] != null) {
        end++;
    }
    t.glow.disk.badKeys = [end] as Array<Number>;
    t.app.testUseGlow(new TestGlowStore(t.glow.disk), t.glow.mic, t.tx);
    t.home.pageBack(true);
    Test.assert(!t.isUp());
    t = new GlowAppBench(testGlowOffer(1, 1, "a"), VoiceProto.LAUNCH_FROM_GLANCE);
    t.home.pageBack(true);
    Test.assert(!t.isUp());
    return true;
}

// 0 the journal is behind, 1 the watch can't, 2 room for notes only, 3 the microphone doesn't start, 4 no room at all
(:test)
function testGlowWithoutVoice(logger as Test.Logger) as Boolean {
    for (var c = 0; c < 6; c++) {
        var t = new GlowAppBench(testGlowOffer(1, (c == 0) ? 0 : 1, "a"), VoiceProto.LAUNCH_OK);
        t.app.voiceWatch = c != 1;
        t.app.glowKept().setGuided(true);
        t.glow.mic.refuses = c == 3;
        if (c == 2 || c == 4) {
            var full = (c == 2) ? GlowStore.ROOM_NOTE : GlowStore.ROOM_NONE;
            while (t.glow.store.room() != full) {
                t.glow.store.beginWindow(t.glow.store.newId(), 1795651200123l, 60);
                t.glow.store.addNote(10, glowBytes("{}"));
                t.glow.store.endWindow(0);
            }
        }
        if (c == 5) { // something of the last glow isn't stored yet
            t.glow.disk.refuseSlabsOver = 10;
            t.glow.store.beginWindow(t.glow.store.newId(), 1795651200123l, 60);
            t.glow.store.addNote(10, glowBytes("{}"));
            t.glow.store.endWindow(0);
            Test.assert(t.glow.store.isOwing());
        }
        t.open();
        var p = t.page();
        if (c == 3) {
            Test.assertEqual(p.shows(), GlowPage.SHOWS_VOICE);
            t.run(3000);
        }
        Test.assertEqual(p.shows(), (c >= 4) ? GlowPage.SHOWS_NO_ROOM : GlowPage.SHOWS_NOTES);
        var whys = [GlowPage.NO_VOICE_JOURNAL, GlowPage.NO_VOICE_WATCH, GlowPage.NO_VOICE_ROOM, GlowPage.NO_VOICE_MIC, GlowPage.NO_ROOM, GlowPage.NO_ROOM];
        Test.assertEqual(p.noVoice(), whys[c]);
        t.tap(50, 83); // nothing to go back to
        Test.assertEqual(p.shows(), (c >= 4) ? GlowPage.SHOWS_NO_ROOM : GlowPage.SHOWS_NOTES);
        if (c == 3) { // but the next try may work
            t.run(5000);
            Test.assertEqual(p.noVoice(), GlowPage.HAS_VOICE);
            t.tap(50, 83);
            Test.assertEqual(p.shows(), GlowPage.SHOWS_VOICE);
        }
        t.run(3000);
        Test.assertMessage(t.isUp(), "case " + c);
        Test.assertEqual(p.noVoice(), whys[c]);
        Test.assertEqual(p.shows(), (c >= 4) ? GlowPage.SHOWS_NO_ROOM : GlowPage.SHOWS_NOTES);
        Test.assertEqual(t.glow.mic.starts, 0);
        if (c < 4) {
            t.choice(0);
            t.choice(1);
            Test.assert(p.taken() != null);
        } else {
            t.choice(0);
            Test.assert(p.taken() == null);
        }
        t.closeAndSettle();
        Test.assertEqual(t.app.buzzes, 0);
        if (c < 4) {
            t.app.voiceWatch = true;
            Test.assert(c == 3 || new GlowKept().isVoice()); // nobody chose notes
        }
    }
    return true;
}

(:test)
function testGlowNotesCloseByThemselves(logger as Test.Logger) as Boolean {
    for (var c = 0; c < 4; c++) {
        var t = new GlowAppBench(testGlowOffer(1, 0, "a"), VoiceProto.LAUNCH_OK);
        t.app.glowKept().setGuided(true);
        t.open();
        t.run(5000);
        if (c % 2 == 1) {
            t.app.lit = false;
            t.app.applyHighPower(false);
            Test.assert(!t.page().isMoving());
        }
        for (var i = 0; i < 3; i++) {
            t.run(24000);
            Test.assert(t.isUp());
            if (c < 2) {
                t.tap(50, 40);
            } else {
                t.key(WatchUi.KEY_DOWN);
            }
        }
        t.run(29000);
        Test.assert(t.isUp());
        t.run(1500);
        Test.assert(!t.isUp());
        Test.assertEqual(t.app.buzzes, 0);
        Test.assertEqual(t.glow.records().size(), 0); // nothing was in it
    }

    // Voice stays, also in the dark. A touch in the dark only lights the screen.
    var t = new GlowAppBench(testGlowOffer(1, 1, "a"), VoiceProto.LAUNCH_OK);
    t.toVoice();
    t.app.lit = false;
    t.app.applyHighPower(false);
    Test.assert(!t.page().isMoving());
    t.run(600000);
    Test.assert(t.isUp());
    Test.assertEqual(t.glow.mic.voice(), GlowMic.VOICE_ON);
    t.tap(50, 50);
    t.swipeUp(50);
    Test.assertEqual(t.page().shows(), GlowPage.SHOWS_VOICE);
    t.app.lit = true;
    t.app.applyHighPower(true);
    t.run(500);
    t.tap(50, 83); // the touch that lit it (even on the notes target!)
    Test.assertEqual(t.page().shows(), GlowPage.SHOWS_VOICE);
    t.run(1000);
    t.tap(50, 50); // middle tap still leaves voice on
    Test.assertEqual(t.page().shows(), GlowPage.SHOWS_VOICE);
    t.tap(50, 83);
    Test.assertEqual(t.page().shows(), GlowPage.SHOWS_NOTES);
    t.closeAndSettle();
    t.glow.check();

    // A key does something in the dark from the second press on.
    t.app.glowKept().setVoice(true);
    t.toVoice();
    t.app.lit = false;
    t.app.applyHighPower(false);
    t.key(WatchUi.KEY_ESC);
    Test.assert(t.isUp());
    t.key(WatchUi.KEY_ESC);
    Test.assert(!t.isUp());
    return true;
}

(:test)
function testGlowLongList(logger as Test.Logger) as Boolean {
    for (var c = 0; c < 2; c++) { // a finger, or keys
        var t = new GlowAppBench(testGlowOffer(1, 0, "a"), VoiceProto.LAUNCH_OK);
        t.app.glowKept().setGuided(true);
        t.open();
        t.choice(0);
        var p = t.page();
        var n = p.rows().size();
        Test.assertEqual(n, 23);
        var taken = {} as Dictionary;
        for (var i = 0; i < n; i++) {
            if (c == 0) {
                while (p.firstRow() + 4 <= i) {
                    t.swipeUp(60);
                }
                t.choice(i % 4);
            } else {
                for (var k = 0; k <= i; k++) {
                    t.key(WatchUi.KEY_DOWN);
                    Test.assertEqual(p.mark() as Number, k);
                    Test.assertEqual(p.firstRow(), k / 4 * 4);
                }
                t.key(WatchUi.KEY_ENTER);
            }
            taken[p.taken() as String] = true;
            t.run(2000);
            t.choice(0);
        }
        Test.assertEqual(taken.size(), n);
        if (c == 0) {
            for (var i = 0; i < 9; i++) { // past the end, and past the start
                t.swipeUp(80);
            }
            Test.assertEqual(p.firstRow(), 20);
            t.choice(3); // no fourth choice there
            Test.assert(p.taken() == null);
            for (var i = 0; i < 9; i++) {
                p.swipeDown();
            }
            Test.assertEqual(p.firstRow(), 0);
            Test.assert(t.isUp());
            t.tap(50, 50); // between the choices
            Test.assertEqual(p.rows().size(), n);
            t.swipeUp(90); // from the edge
        } else {
            t.key(WatchUi.KEY_UP); // the last on this page
            Test.assertEqual(p.mark() as Number, 3);
            for (var i = 0; i < 4; i++) { // round the start
                t.key(WatchUi.KEY_UP);
            }
            Test.assertEqual(p.mark() as Number, n - 1);
            Test.assertEqual(p.firstRow(), 20);
            t.key(WatchUi.KEY_DOWN);
            Test.assert((p.mark() as Number) == 0 && p.firstRow() == 0);
            t.key(WatchUi.KEY_ESC);
            Test.assertEqual(p.rows().size(), 4 + GlowKept.MOST_RECENT);
            Test.assert(t.isUp());
            t.key(WatchUi.KEY_ESC);
        }
        Test.assert(!t.isUp());
        t.run(6000);
        t.glow.check();
        Test.assertEqual(glowOf(t.glow.records(), GlowProto.KIND_NOTE).size(), n);
        Test.assertEqual(new GlowKept().recent().size(), GlowKept.MOST_RECENT);
    }
    return true;
}

// 0 the microphone goes quiet, 1 a note is refused, 2 the store fills up with notes, 3 closed by the owner in the same moment,
// 4 the store fills up with voice
(:test)
function testGlowEndsItself(logger as Test.Logger) as Boolean {
    for (var c = 0; c < 8; c++) {
        var t = new GlowAppBench(testGlowOffer(1, (c == 1 || c == 2) ? 0 : 1, "a"), VoiceProto.LAUNCH_OK);
        t.app.glowKept().setGuided(true);
        t.draws = c != 2;
        if (c == 4) {
            t.glow.mic.rate = 3600;
            t.glow.store.slab = 8192;
            t.toVoice();
            t.draws = false;
            var s = 0;
            while (t.isUp() && s < 600) {
                t.run(1000);
                s++;
            }
            logger.debug("away from the phone it holds " + s + " s");
            Test.assert(s > 330 && s < 420);
            t.run(5000);
            Test.assertEqual(t.glow.check(), t.glow.mic.next); // to the last page
        } else if (c >= 5) { // sound the storage doesn't take yet: while it comes in, then with a note, then at the close
            t.toVoice();
            t.run(8000);
            if (c == 6) {
                t.draws = false;
                t.tap(50, 83);
                t.choice(0);
                t.choice(1);
                Test.assert(t.page().taken() != null);
                t.draws = true;
            } else if (c == 7) {
                t.page().leave();
                t.afterwards();
            }
            t.glow.disk.refuseSlabsOver = 10;
            for (var i = 0; i < 240 && (t.isUp() || t.glow.mic.isBusy()); i++) {
                t.run(250);
                Test.assert(!t.glow.mic.isBusy() || !t.facts().glowEnded); // more may come
            }
            Test.assert(!t.isUp() && t.glow.store.isOwing());
            Test.assert(!t.facts().glowEnded && t.facts().reason == Face.REASON_STORAGE_FULL);
            t.glow.disk.refuseSlabsOver = 100000;
            t.glow.store.tick(true);
            t.run(3000);
            Test.assert(!t.glow.store.isOwing());
        } else if (c == 0 || c == 3) {
            t.toVoice();
            t.glow.mic.silent = true;
            t.run(4000);
            Test.assert(t.isUp());
            if (c == 3) {
                t.page().leave();
                t.afterwards();
            }
            for (var i = 0; i < 40; i++) {
                t.run(250);
                Test.assert(!t.glow.mic.isBusy() || !t.facts().glowEnded);
            }
        } else {
            t.open();
            t.run(1000);
            t.glow.disk.refuseSlabsOver = (c == 1) ? 10 : 100000;
            for (var i = 0; i < 200 && t.isUp(); i++) {
                t.choice(0);
                t.choice(1);
                t.run(2000);
            }
            if (c == 1) { // not stored yet, so nothing says it is
                Test.assert(t.glow.store.isOwing() && !t.facts().glowEnded && t.facts().reason == Face.REASON_STORAGE_FULL);
            }
            t.glow.disk.refuseSlabsOver = 100000;
            t.glow.store.tick(true); // it tries again by the real clock
            t.run(3000);
        }
        Test.assertMessage(!t.isUp(), "case " + c);
        Test.assertEqual(t.app.buzzes, (c == 3) ? 0 : 1);
        Test.assertEqual(t.facts().reason == Face.REASON_MIC_STOPPED, c == 0);
        Test.assertEqual(t.facts().reason == Face.REASON_STORAGE_FULL, c == 1 || c == 2 || c >= 4);
        Test.assertEqualMessage(t.facts().glowEnded, c != 2 && c != 3, "case " + c + ", " + t.glow.mic.ended()); // in 2 the last note is lost
        Test.assertEqual(t.app.currentPhase(), VoiceProto.PHASE_READY);
        t.glow.check();
        Test.assertEqualMessage(glowOf(t.glow.records(), GlowProto.KIND_END).size(), (c == 2 || c == 4) ? 2 : 1, "case " + c + ": " + t.glow.records().size() + " items"); // a window holds a hundred notes
        if (c != 3) {
            t.app.dismissLastEndReason(); // the owner has read it
            Test.assert(!t.facts().needsReading());
        }
    }
    return true;
}

(:test)
function testGlowUnderANotification(logger as Test.Logger) as Boolean {
    var t = new GlowAppBench(testGlowOffer(1, 1, "a"), VoiceProto.LAUNCH_OK);
    t.toVoice();
    t.page().onHide();
    t.covered = true;
    Test.assert(!t.page().isMoving() && t.page().holdsPictures());
    t.run(20000);
    Test.assertEqual(t.glow.mic.voice(), GlowMic.VOICE_ON);
    t.page().onShow();
    t.covered = false;
    Test.assert(t.page().isMoving());
    t.run(2000);
    Test.assertEqual(t.glow.mic.starts, 1);
    t.closeAndSettle();
    t.glow.check();
    Test.assertEqual(glowOf(t.glow.records(), GlowProto.KIND_VOICE).size(), 1);
    return true;
}

(:test)
function testGlowOpensAgainAndAgain(logger as Test.Logger) as Boolean {
    // While the last one is still closing.
    var t = new GlowAppBench(testGlowOffer(1, 1, "a"), VoiceProto.LAUNCH_OK);
    t.toVoice();
    t.page().leave();
    t.afterwards();
    t.run(250);
    Test.assert(!t.isUp() && t.glow.mic.isBusy());
    t.open();
    t.run(6000);
    Test.assertEqual(t.glow.mic.voice(), GlowMic.VOICE_ON);
    t.closeAndSettle();
    var ends = glowOf(t.glow.records(), GlowProto.KIND_END);
    Test.assertEqual(ends.size(), 2);
    var clips = glowOf(t.glow.records(), GlowProto.KIND_VOICE);
    Test.assert(clips[0].window.equals(ends[0].window) && clips[1].window.equals(ends[1].window));

    // Forty times: nothing is left of any of them.
    t = new GlowAppBench(testGlowOffer(1, 1, "a"), VoiceProto.LAUNCH_OK);
    t.app.glowKept().setGuided(true);
    var used = 0;
    for (var i = 0; i < 40; i++) {
        t.open();
        var last = t.page().weak();
        t.run((i % 3) * 500);
        t.page().leave();
        t.afterwards(); // takes the page away, and checks its timer and pictures
        t.run(3000);
        Test.assert(!last.stillAlive() && !t.glow.mic.isBusy());
        if (i == 4) {
            used = System.getSystemStats().usedMemory;
        }
    }
    var more = System.getSystemStats().usedMemory - used;
    logger.debug("after 35 more: " + more + " bytes");
    Test.assert(more < 1000);
    Test.assertEqual(t.app.buzzes, 0);
    return true;
}

(:test)
function testGlowBesideTheRecorder(logger as Test.Logger) as Boolean {
    var t = new GlowAppBench(testGlowOffer(1, 1, "a"), VoiceProto.LAUNCH_OK);
    // One recording after another starts at once, as ever.
    for (var i = 0; i < 2; i++) {
        Test.assert(t.app.start());
        Test.assert(t.recorder.isRecording());
        t.app.stop();
        testFinishStop(t.app);
    }
    // A glow waits until the microphone has rested.
    var at = t.glow.mic.clock;
    t.app.glowKept().setGuided(true);
    t.open();
    while (t.glow.mic.starts == 0) {
        t.run(250);
    }
    Test.assert(t.glow.mic.clock - at >= 1000);
    Test.assertEqual(t.recorder.forgets, 1); // so its next start sets the microphone up again
    t.run(3000);
    Test.assert(!t.app.start()); // not from under the page

    // 0 START while the glow is closing, 1 taken back, 2 it can't start
    for (var c = 0; c < 3; c++) {
        t.page().leave();
        t.afterwards();
        t.recorder.refuses = c == 2;
        Test.assert(t.app.start());
        Test.assertEqual(t.app.currentPhase(), VoiceProto.PHASE_STARTING);
        Test.assert(t.facts().keyLive(false) && !t.app.canOpenGlow());
        Test.assert(!t.recorder.isRecording() && !t.app.start());
        t.run(500);
        Test.assert(!t.recorder.isRecording());
        if (c == 1) {
            Test.assert(t.home.back());
            Test.assertEqual(t.app.currentPhase(), VoiceProto.PHASE_READY);
        }
        var waited = 0;
        while (t.glow.mic.isBusy()) {
            Test.assert(!t.recorder.isRecording());
            t.run(250);
            waited++;
            Test.assert(waited < 40);
        }
        t.run(250);
        Test.assertEqual(t.recorder.isRecording(), c == 0);
        Test.assertEqual(t.facts().reason == Face.REASON_MIC_PERMISSION, c == 2);
        t.app.stop();
        testFinishStop(t.app);
        t.recorder.refuses = false;
        t.run(3000);
        Test.assert(!t.recorder.isRecording());
        if (c < 2) {
            t.app.dismissLastEndReason();
            t.open();
            t.run(5000);
            Test.assertEqual(t.glow.mic.voice(), GlowMic.VOICE_ON);
        }
    }

    // Its set-up works and its start throws: the recorder has to set up its own again all the same.
    t.app.dismissLastEndReason();
    t.glow.mic.refuses = true;
    var before = t.recorder.forgets;
    t.open();
    t.run(3000);
    Test.assertEqual(t.recorder.forgets, before + 1);
    t.closeAndSettle();
    return true;
}

(:debug)
function testGlowSays(t as GlowAppBench, glow as Number, mark as String, revision as String) as Void {
    t.tx.onPhoneData({ "v" => 1, "c" => [glow, 1, "stars", mark, revision] });
    t.run(1250);
}

(:test)
function testGlowOfAnotherJournal(logger as Test.Logger) as Boolean {
    var marks = ["b", ""] as Array<String>;
    for (var c = 0; c < 2; c++) {
        var t = new GlowAppBench(testGlowOffer(1, 1, "a"), VoiceProto.LAUNCH_OK);
        t.app.glowKept().keepWords("r1", TEST_WORDS);
        t.toVoice();
        t.run(5000);
        t.tap(50, 83);
        t.choice(0);
        t.choice(0);
        t.run(3000);
        t.tx.onPhoneData({ "v" => 1, "g" => [] }); // says nothing about a journal
        t.run(1000);
        Test.assert(t.isUp() && t.app.glowKept().words().size() == 4);
        testGlowSays(t, 1, "a", "r1");
        Test.assert(t.isUp());
        testGlowSays(t, 1 - c, marks[c], "");
        Test.assert(!t.isUp());
        t.run(6000);
        t.glow.check();
        Test.assertEqual(glowOf(t.glow.records(), GlowProto.KIND_END).size(), 1);
        Test.assert(t.glow.store.isWaiting()); // what was said still goes out
        var kept = new GlowKept();
        Test.assert(kept.isOf(marks[c]) && !kept.isGuided(false) && kept.isVoice());
        Test.assert(kept.words().size() == 0 && kept.recent().size() == 0);
        Test.assertEqual(t.app.canOpenGlow(), c == 0);
        if (c == 0) {
            t.open();
            Test.assertEqual(t.page().shows(), GlowPage.SHOWS_GUIDE);
        }
    }
    return true;
}

(:test)
function testGlowFetchesWordsAtHome(logger as Test.Logger) as Boolean {
    var words = [] as GlowRaw;
    for (var i = 0; i < 45; i++) {
        words.add(["Name " + i, "person"]);
    }
    var t = new GlowAppBench(testGlowOffer(1, 1, "a"), VoiceProto.LAUNCH_OK);
    t.app.glowKept().setVoice(false);
    t.open();
    testGlowSays(t, 1, "a", "r1");
    t.tx.connected = true;
    t.run(5000);
    Test.assert(t.tx.out == null); // not while a glow is open
    t.tx.connected = false;
    t.closeAndSettle();
    t.tx.connected = true;
    var pieces = 0;
    for (var i = 0; i < 200 && t.app.glowKept().revision().equals(""); i++) {
        t.run(500);
        var out = t.tx.out;
        if (out == null) {
            continue;
        }
        t.tx.out = null;
        t.tx.onTxResult(t.tx.gen, true);
        Test.assertEqual(out[6] as Number, GlowProto.KIND_WORDS);
        Test.assertEqual(GlowProto.u16(out, 66), pieces);
        Test.assertEqual(out[5] & GlowProto.FLAG_REPLY, GlowProto.FLAG_REPLY);
        t.tx.onPhoneData({ "v" => 1, "w" => testWordsReply(words, "r1", pieces) });
        pieces++;
    }
    Test.assertEqual(pieces, 3);
    var kept = new GlowKept();
    Test.assertEqual(kept.words().size(), 45);
    Test.assertEqual(kept.revision(), "r1");
    t.run(120000);
    Test.assert(t.tx.out == null); // once is enough
    return true;
}

// What Storage hasn't taken goes with the app, and the next launch says so. 0 a piece of sound, 1 a note that waited for
// the microphone, 2 stored in the end, and read by the owner, 3 a note there was no place for, 4 the same, and read, 5 the
// same, with all the rest stored since, 6 the same as 5, and glow was opened again before it had closed.
(:test)
function testGlowWhatIsLostWithTheAppIsSaid(logger as Test.Logger) as Boolean {
    for (var c = 0; c < 7; c++) {
        var t = new GlowAppBench(testGlowOffer(1, 1, "a"), VoiceProto.LAUNCH_OK);
        if (c < 3) {
            t.toVoice();
        } else {
            t.app.glowKept().setGuided(true);
            t.app.glowKept().setVoice(false);
            t.open();
            t.draws = false;
            for (var i = 0; i < 98; i++) {
                Test.assert(t.glow.note("{}"));
            }
            t.glow.mic.want(true);
        }
        t.run((c < 3) ? 5000 : 3000);
        if (c >= 3) { // two places are left in the window
            t.glow.mic.want(false);
            Test.assert(t.glow.note("{}") && t.glow.note("{}"));
        }
        t.glow.disk.refuseSlabsOver = 10;
        if (c == 1) {
            t.tap(50, 83);
            t.choice(0);
            t.choice(1);
        } else if (c == 2 || c == 4) {
            for (var i = 0; i < 240 && (t.isUp() || t.glow.mic.isBusy()); i++) {
                t.run(250);
            }
            Test.assertEqual(t.glow.mic.isWhole(), c != 4);
            t.glow.disk.refuseSlabsOver = 100000;
            t.glow.store.tick(true);
            t.app.dismissLastEndReason();
        } else if (c >= 5) {
            if (c == 6) {
                t.page().leave();
                t.afterwards();
                t.run(250);
                Test.assert(t.glow.mic.isBusy());
                t.open();
            } else {
                t.run(6000);
            }
            t.glow.disk.refuseSlabsOver = 100000;
            t.glow.store.tick(true);
            Test.assert(t.isUp() == (c == 6));
        }
        t.app.shutdown();
        Test.assertEqual(t.glow.store.isOwing(), c < 2 || c == 3);
        Test.assertEqual(t.glow.mic.isWhole(), c < 3);
        var next = new TestGlowApp(VoiceProto.LAUNCH_OK);
        next.testStopTimer();
        var facts = FaceSource.facts(next.getSnapshot());
        Test.assertEqualMessage(facts.reason == Face.REASON_STORAGE_FULL, c != 2 && c != 4, "case " + c);
        Test.assert(!facts.glowEnded);
    }
    return true;
}

// A slot that couldn't be read is read again only once no glow is open: meanwhile there is no room for a note.
(:test)
function testGlowOverASlotThatCouldNotBeRead(logger as Test.Logger) as Boolean {
    var t = new GlowAppBench(testGlowOffer(1, 1, "a"), VoiceProto.LAUNCH_OK);
    t.app.glowKept().setGuided(true);
    t.app.glowKept().setVoice(false);
    t.open();
    for (var i = 0; i < 4; i++) {
        Test.assert(t.glow.note("{}"));
    }
    t.closeAndSettle();
    t.glow.disk.badKeys = [GlowProto.FIRST_KEY + 1] as Array<Number>;
    var store = new TestGlowStore(t.glow.disk);
    for (var i = 0; i < 20 && !store.isReady(); i++) {
        store.tick(true);
    }
    t.useStore(store);
    t.glow.disk.badTimes = 0; // from here on it can be
    t.open();
    var clock = System.getTimer(); // the store has gone by it so far
    for (var i = 0; i < 60; i++) {
        clock += 250;
        store.clock = clock;
        t.run(250);
        Test.assertMessage(store.room() != GlowStore.ROOM_NOT_READY && t.isUp(), "after " + i);
    }
    Test.assert(t.glow.note("{}"));
    t.closeAndSettle();
    Test.assert(store.items()[1].held);
    store.clock = clock + 10000;
    t.run(5000); // it goes through all slots, a few at a time
    Test.assert(store.isReady());
    Test.assert(!store.items()[1].held);
    return true;
}

(:test)
function testGlowWhenTheAppIsStopped(logger as Test.Logger) as Boolean {
    var t = new GlowAppBench(testGlowOffer(1, 1, "a"), VoiceProto.LAUNCH_OK);
    t.toVoice();
    t.run(5000);
    t.tap(50, 83);
    for (var i = 0; i < 3; i++) {
        t.choice(0);
        t.choice(i);
        t.tap(50, 50); // the note goes
    }
    Test.assertEqual(t.app.pops, 0);
    t.app.shutdown();
    Test.assert(!t.page().isMoving() && !t.glow.mic.isRunning());
    Test.assertEqual(t.app.pops, 0); // nothing to slide away from
    t.glow.cutOff = true;
    t.glow.check();
    var all = t.glow.records();
    Test.assertEqual(all.size(), 5);
    Test.assertEqual(all[4].kind, GlowProto.KIND_END);
    var kept = new GlowKept();
    Test.assert(!kept.isVoice() && kept.recent().size() == 3);
    return true;
}

(:debug)
function testMarks(t as GlowAppBench, key as WatchUi.Key, marks as Array<Number>) as Void {
    for (var i = 0; i < marks.size(); i++) {
        t.key(key);
        Test.assertEqual(t.page().mark() as Number, marks[i]);
    }
}

// The keys go over the four, the way back to voice and the recent notes.
(:test)
function testGlowMarkAtTheTop(logger as Test.Logger) as Boolean {
    var back = GlowPage.MARK_RETURN;
    for (var c = 0; c < 3; c++) { // nothing recent, two pages of it, no voice
        var t = new GlowAppBench(testGlowOffer(1, (c == 2) ? 0 : 1, "a"), VoiceProto.LAUNCH_OK);
        t.app.glowKept().setGuided(true);
        t.app.glowKept().setVoice(false);
        if (c > 0) {
            var recent = [] as Array<GlowNote>;
            for (var i = 0; i < 6; i++) {
                recent.add(["note " + i, ["feel", "calm"] as Array<String>, "", ""] as GlowNote);
            }
            t.app.glowKept().keepRecent(recent);
        }
        t.open();
        t.run(1000);
        var p = t.page();
        t.key(WatchUi.KEY_ENTER); // no mark, so it picks nothing
        Test.assert(p.rows().size() == ((c == 0) ? 4 : 10) && p.shows() == GlowPage.SHOWS_NOTES && p.taken() == null);
        if (c == 0) {
            testMarks(t, WatchUi.KEY_DOWN, [0, 1, 2, 3, back, 0]);
            testMarks(t, WatchUi.KEY_UP, [back, 3, 2]);
        } else if (c == 1) {
            testMarks(t, WatchUi.KEY_DOWN, [0, 1, 2, 3, back, 4, 5, 6, 7, 8]);
            Test.assertEqual(p.firstRow(), 8);
            testMarks(t, WatchUi.KEY_DOWN, [9, 0]);
            testMarks(t, WatchUi.KEY_UP, [9, 8, 7, 6, 5, 4, back, 3]);
            Test.assertEqual(p.firstRow(), 0);
        } else {
            testMarks(t, WatchUi.KEY_DOWN, [0, 1, 2, 3, 4]);
            testMarks(t, WatchUi.KEY_UP, [3, 2]);
        }
        t.tap(1, 50); // a touch takes it away
        Test.assert(p.mark() == null);
        testMarks(t, WatchUi.KEY_UP, [(c == 2) ? 3 : back]);
        t.key(WatchUi.KEY_ENTER);
        if (c < 2) {
            Test.assert(p.shows() == GlowPage.SHOWS_VOICE && p.mark() == null);
            t.key(WatchUi.KEY_UP); // keys don't mark on paper
            Test.assert(p.mark() == null);
            t.run(4000);
            Test.assertEqual(p.shows(), GlowPage.SHOWS_VOICE);
            Test.assert(p.mark() == null);
        } else {
            Test.assertEqual(p.rows()[0].label, "an idea …"); // mind
        }
        t.closeAndSettle();
    }
    return true;
}

(:debug)
function glowThinksAgainOnce(how as Number) as Void {
    var t = new GlowAppBench(testGlowOffer(1, 1, "a"), VoiceProto.LAUNCH_OK);
    t.app.glowKept().setGuided(true);
    t.app.glowKept().setVoice(false);
    t.open();
    t.run(1000);
    t.glow.mic.silent = true;
    t.tap(50, 83);
    t.run(1000);
    var p = t.page();
    Test.assert(p.shows() == GlowPage.SHOWS_VOICE && t.glow.mic.isRunning());
    t.tap(50, 50); // stray tap while waiting stays on paper
    Test.assert(p.shows() == GlowPage.SHOWS_VOICE && t.glow.mic.isRunning());
    if (how == 0) {
        t.tap(50, 83); // tap `notes` target while waiting
    } else {
        t.key(WatchUi.KEY_ENTER); // START while waiting
    }
    Test.assert(p.shows() == GlowPage.SHOWS_NOTES && t.glow.mic.voice() == GlowMic.VOICE_OFF);
    t.choice(0);
    t.choice(0);
    var note = p.taken();
    Test.assert(note != null);
    t.run(5000);
    Test.assertEqual(p.shows(), GlowPage.SHOWS_NOTES);
    Test.assert(!t.glow.mic.isBusy());
    t.closeAndSettle();
    t.glow.check();
    Test.assertEqual(glowOf(t.glow.records(), GlowProto.KIND_VOICE).size(), 0);
    Test.assertEqual(glowOf(t.glow.records(), GlowProto.KIND_NOTE).size(), 1);
    Test.assert(!new GlowKept().isVoice() && t.app.buzzes == 0);
}

// Notes instead, while the microphone is still starting (via tapping `notes` or pressing START).
(:test)
function testGlowThinksAgain(logger as Test.Logger) as Boolean {
    glowThinksAgainOnce(0);
    glowThinksAgainOnce(1);
    return true;
}

// The first glow has no voice, and says so on one card. The cards about voice come before the first voice.
(:test)
function testGlowFirstWithoutVoice(logger as Test.Logger) as Boolean {
    var t = new GlowAppBench(testGlowOffer(1, 0, "a"), VoiceProto.LAUNCH_OK);
    t.open();
    var p = t.page();
    Test.assertEqual(p.shows(), GlowPage.SHOWS_GUIDE);
    t.run(3000);
    t.key(WatchUi.KEY_ENTER);
    Test.assertEqual(p.shows(), GlowPage.SHOWS_NOTES);
    var kept = new GlowKept();
    Test.assert(kept.isGuided(false) && !kept.isGuided(true));
    testGlowSays(t, 1, "a", ""); // the journal has been updated
    Test.assertEqual(p.noVoice(), GlowPage.HAS_VOICE);
    t.tap(50, 83);
    Test.assertEqual(p.shows(), GlowPage.SHOWS_GUIDE);
    t.run(2000);
    for (var i = 0; i < 3; i++) {
        Test.assertEqual(p.shows(), GlowPage.SHOWS_GUIDE);
        Test.assertEqual(t.glow.mic.starts, 0);
        t.tap(50, 83);
    }
    Test.assert(p.shows() == GlowPage.SHOWS_VOICE && new GlowKept().isGuided(true));
    t.run(4000);
    Test.assertEqual(p.shows(), GlowPage.SHOWS_VOICE);
    t.closeAndSettle();
    t.app.glowKept().setVoice(false);
    t.open();
    Test.assertEqual(t.page().shows(), GlowPage.SHOWS_NOTES); // never again
    t.closeAndSettle();
    return true;
}

(:debug)
function testLabelsFit(p as GlowPage, notes as GlowNotes, logger as Test.Logger, out as Array<Number>) as Void {
    var rows = notes.rows();
    for (var i = 0; i < rows.size(); i++) {
        var chars = p.fitted(rows[i].label).toCharArray();
        var line = "";
        var breaks = 0;
        for (var k = 0; k < chars.size(); k++) {
            line += (chars[k] == '\n') ? " " : chars[k].toString();
            breaks += (chars[k] == '\n') ? 1 : 0;
        }
        out[0]++;
        if (!line.equals(rows[i].label) || breaks > 1) {
            out[1]++;
            logger.debug("cut: " + rows[i].label + " > " + line);
        }
        if (rows[i].note == null) {
            notes.choose(rows[i]);
            testLabelsFit(p, notes, logger, out);
            notes.back();
        }
    }
}

(:test)
function testGlowLabelsFit(logger as Test.Logger) as Boolean {
    var t = new GlowAppBench(testGlowOffer(1, 0, "a"), VoiceProto.LAUNCH_OK);
    t.open();
    var out = [0, 0] as Array<Number>;
    testLabelsFit(t.page(), testNotes([] as GlowRaw, [] as Array<GlowNote>), logger, out);
    logger.debug(out[0] + " labels");
    Test.assertEqual(out[1], 0);
    Test.assertEqual(t.page().fitted("today is a hard day"), "today is\na hard day");
    Test.assertEqual(t.page().fitted("happy"), "happy");
    var cut = t.page().fitted("Bartholomew Featherstonehaugh"); // its second half is too long for a line
    logger.debug(cut);
    Test.assert(cut.find("…") != null);
    return true;
}

// What the main screen's details say of a glow.
(:test)
function testGlowOnTheDetails(logger as Test.Logger) as Boolean {
    var t = new GlowAppBench(testGlowOffer(1, 1, "a"), VoiceProto.LAUNCH_OK);
    Test.assert(!t.facts().glowHeld && !t.facts().glowEnded);
    t.toVoice();
    t.run(5000);
    t.glow.mic.silent = true;
    t.run(20000);
    Test.assert(!t.isUp());
    var f = t.facts();
    Test.assert(f.glowHeld && f.glowEnded && f.heldSec == 0);
    Test.assertEqual(f.heldText(), Face.str(Rez.Strings.HeldGlow));
    Test.assertEqual(f.nextStep() as String, Face.str(Rez.Strings.StepGlowStopped));
    f.reason = Face.REASON_STORAGE_FULL;
    Test.assertEqual(f.nextStep() as String, Face.str(Rez.Strings.StepGlowFull));
    f.glowEnded = false;
    Test.assertEqual(f.nextStep() as String, Face.str(Rez.Strings.StepStorageFull));
    f.heldSec = 720;
    Test.assertEqual(f.heldText(), "12 min, plus glow");
    f.heldSec = -1;
    Test.assertEqual(f.heldText(), Face.str(Rez.Strings.CouldntCheck));
    t.app.dismissLastEndReason();
    f = t.facts();
    Test.assert(f.glowHeld && !f.glowEnded);
    f.heldSec = 0;
    f.phoneAgoSec = 1900;
    Test.assert(f.quietPhone());
    f.glowHeld = false;
    Test.assert(!f.quietPhone());
    return true;
}

(:debug)
function testGlowPageGuideRingCleanup() as Void {
    var t = new GlowAppBench(testGlowOffer(1, 0, "a"), VoiceProto.LAUNCH_OK);
    t.open(); // SHOWS_GUIDE (not guided yet)
    var p = t.page();
    Test.assertEqual(p.shows(), GlowPage.SHOWS_GUIDE);
    t.run(1000); // pass WAKE_MS (900ms)
    t.tap(50, 20); // above 72% so guide card stays up, ring starts!
    Test.assertEqual(p.shows(), GlowPage.SHOWS_GUIDE);
    Test.assertEqual(p.testPeriod(), 50);
    p.onUpdate(t.dc());
    for (var b = 0; b < 27; b++) { // 27 * 50ms = 1350ms (< RING_MS 1400ms)
        t.glow.mic.clock += 50;
        p.beat();
        p.onUpdate(t.dc());
    }
    var rb = p.redraws;
    t.glow.mic.clock += 50; // 1400ms == RING_MS: ring just ended on SHOWS_GUIDE!
    p.beat();
    Test.assertEqual(p.redraws, rb + 1); // final cleanup redraw fired solely because _drawnRing was true!
    p.onUpdate(t.dc()); // clears _drawnRing = false
    var rbAfter = p.redraws;
    t.glow.mic.clock += 50;
    p.beat();
    Test.assertEqual(p.redraws, rbAfter); // no extra redraw once ring is cleared!
    t.closeAndSettle();
}

(:debug)
function testGlowPageVoiceWordCycle() as Void {
    var t = new GlowAppBench(testGlowOffer(1, 1, "a"), VoiceProto.LAUNCH_OK);
    t.app.glowKept().keepWords("r1", TEST_WORDS);
    t.toVoice();
    var p = t.page();
    Test.assertEqual(p.shows(), GlowPage.SHOWS_VOICE);
    Test.assertEqual(t.glow.mic.voice(), GlowMic.VOICE_ON);
    p.onUpdate(t.dc());
    var sawAppear = false;
    var sawErase = false;
    for (var wStep = 0; wStep < 30; wStep++) {
        var beforeKey = p.testDrawnWordKey();
        var rw = p.redraws;
        t.glow.mic.clock += 500;
        p.beat();
        if (p.redraws > rw) {
            p.onUpdate(t.dc());
            var afterKey = p.testDrawnWordKey();
            if (beforeKey < 0 && afterKey >= 0) {
                sawAppear = true;
            } else if (sawAppear && beforeKey >= 0 && afterKey < 0) {
                sawErase = true;
                break;
            }
        }
    }
    Test.assert(sawAppear && sawErase);
    // Rapid double-tap on the shared 0.82h target (notes -> return to voice before mic stops):
    // _wordsAt is -1 while VOICE_ON, so immediate onUpdate() MUST NOT flash a stray word!
    tvCheckDoubleTap(t, p);
    t.closeAndSettle();
}

(:debug)
function tvCheckDoubleTap(t as GlowAppBench, p as TestGlowPage) as Void {
    t.tap(50, 83); // notes (mic starts leaving, still RUNNING)
    Test.assertEqual(p.shows(), GlowPage.SHOWS_NOTES);
    t.tap(50, 83); // return to voice immediately (cancels leaving -> VOICE_ON with _wordsAt == -1)
    Test.assertEqual(p.shows(), GlowPage.SHOWS_VOICE);
    Test.assertEqual(t.glow.mic.voice(), GlowMic.VOICE_ON);
    p.onUpdate(t.dc());
    Test.assertEqual(p.testDrawnWordKey(), -1);
}

(:debug)
function testGlowPageTimerReuseLeak() as Void {
    var t = new GlowAppBench(testGlowOffer(1, 0, "a"), VoiceProto.LAUNCH_OK);
    t.app.glowKept().setGuided(true);
    var memAfter1 = 0;
    for (var cyc = 0; cyc < 20; cyc++) {
        t.open();
        t.run(500);
        t.page().onUpdate(t.dc());
        t.page().leave();
        t.afterwards();
        t.run(500);
        if (cyc == 1) {
            memAfter1 = System.getSystemStats().usedMemory;
        }
    }
    var memAfter20 = System.getSystemStats().usedMemory;
    Test.assertEqual(memAfter20, memAfter1);
}

(:debug)
function testGlowPageNotesOcclusionAndDirty(logger as Test.Logger) as Void {
    var skipped = 0;
    var fired = 0;
    var t = new GlowAppBench(testGlowOffer(1, 0, "a"), VoiceProto.LAUNCH_OK);
    t.app.glowKept().setGuided(true);
    t.open();
    t.run(2000); // settled in SHOWS_NOTES with 4 boxes (feel/body/moment/mind)
    var p = t.page();
    p.onUpdate(t.dc());
    // Core #2 near b2's rounded corner MUST NOT be occluded (-1); every occluded core MUST have drawnRadius == -1!
    Test.assertEqual(p.testCoreBox(2), -1);
    var occCount = 0;
    for (var ci = 0; ci < 12; ci++) {
        if (p.testCoreBox(ci) >= 0) {
            occCount++;
            Test.assertEqual(p.testDrawnRadius(ci), -1);
        }
    }
    Test.assert(occCount >= 3);

    for (var step = 0; step < 40; step++) {
        var r0 = p.redraws;
        t.glow.mic.clock += 500;
        p.beat();
        if (p.redraws > r0) {
            fired++;
            p.onUpdate(t.dc());
        } else {
            skipped++;
        }
    }
    Test.assert(skipped > 0 && fired > 0);

    // 3. Key-picked static _note (no ring): does NOT run at FAST_MS (50ms), and expires cleanly!
    t.key(WatchUi.KEY_DOWN); // mark "feel"
    t.key(WatchUi.KEY_ENTER); // open feel
    t.key(WatchUi.KEY_DOWN); // mark first feel note
    t.key(WatchUi.KEY_ENTER); // pick note via keys (no touch ring!)
    Test.assert(p.taken() != null);
    Test.assert(p.testPeriod() > 50); // NOT running 20 FPS FAST_MS!
    p.onUpdate(t.dc());
    t.run(2000);
    Test.assert(p.taken() == null);

    // 4. Dimmed onUpdate() invalidates _drawnValid so next lit beat() triggers a redraw!
    p.onUpdate(t.dc());
    t.app.lit = false;
    p.onUpdate(t.dc());
    t.app.lit = true;
    var rd = p.redraws;
    t.glow.mic.clock += 50;
    p.beat();
    Test.assert(p.redraws > rd);

    // 5. Short page (< 4 items): navigate to 1-item recent page (4 top + 1 recent = 5 rows -> page 2 has 1 item!)
    t.swipeUp(60); // page 2 of top has only 1 recent item!
    Test.assertEqual(p.firstRow(), 4);
    p.onUpdate(t.dc());
    var box23Drawn = false;
    for (var cj = 0; cj < 12; cj++) {
        var bIdx = p.testCoreBox(cj);
        if (bIdx >= 2 && p.testDrawnRadius(cj) >= 0) {
            box23Drawn = true;
        }
    }
    Test.assert(box23Drawn);

    // 6. stop() nulls _timer (zero reference cycle when closed).
    p.leave();
    t.afterwards();
    Test.assert(!p.isMoving() && p.testTimerNull());
    logger.debug("GlowPage dirty-check (" + skipped + " skipped/" + fired + " fired), ring/word/occlusion & 20-cycle timer leak verified");
}

(:test)
function testGlowPageDirtyCheckOcclusionAndTimer(logger as Test.Logger) as Boolean {
    // 1. Touch ring crossing RING_MS on SHOWS_GUIDE (0 stars!) MUST fire final cleanup redraw via _drawnRing,
    //    and subsequent beat MUST NOT redraw (non-vacuous falsification of _drawnRing!).
    testGlowPageGuideRingCleanup();

    // 2..6. Occlusion geometry, dirty-check skip/fire, static _note pace, dim invalidation, short page & timer null.
    testGlowPageNotesOcclusionAndDirty(logger);

    // 7. SHOWS_VOICE word appear & word erase redraw check (_drawnWordKey transitions -1 -> >=0 -> -1).
    testGlowPageVoiceWordCycle();

    // 8. 20 open/close cycles with reused Timer: zero heap growth between cycle 1 and cycle 20!
    testGlowPageTimerReuseLeak();
    return true;
}

(:test)
function testGlowMicStartsScreenDark(logger as Test.Logger) as Boolean {
    // 1. Voice opened while display is OFF (zero onUpdate calls): mic MUST start after SETTLE_MS without
    //    allocating bitmaps, capture full voice, and load pictures cleanly once the screen wakes.
    var t = new GlowAppBench(testGlowOffer(1, 1, "a"), VoiceProto.LAUNCH_OK);
    t.app.glowKept().setGuided(true);
    t.app.glowKept().setVoice(true);
    t.draws = false;
    t.app.lit = false;
    t.open();
    t.run(5000);
    Test.assertEqual(t.glow.mic.voice(), GlowMic.VOICE_ON);
    Test.assertEqual(t.glow.mic.starts, 1);
    Test.assert(!t.page().holdsPictures());
    // Waking the screen paints and loads both pictures without restarting the mic.
    t.app.lit = true;
    t.draws = true;
    t.page().onPowerChanged(true);
    t.run(1500);
    Test.assert(t.page().holdsPictures());
    Test.assertEqual(t.glow.mic.starts, 1);
    t.closeAndSettle();
    t.glow.check();
    Test.assertEqual(glowOf(t.glow.records(), GlowProto.KIND_VOICE).size(), 1);

    // 2. Notes opened while display is OFF still auto-close after IDLE_MS (never stranded open).
    t.app.glowKept().setVoice(false);
    t.draws = false;
    t.app.lit = false;
    t.open();
    t.run(32000);
    Test.assert(!t.isUp());
    logger.debug("GlowPage screen-dark mic start & idle close verified");
    return true;
}

(:test)
function testGlowDisabledBlocksOpenAndBle(logger as Test.Logger) as Boolean {
    // Construct an offer with glow=1, voice=1, matching mark "a", and a NEWER words revision "r2" (offer[4])
    // so both KIND_WORDS (revision mismatch) and KIND_HELLO (when day advances to 20001) are genuinely due!
    var offer = [1, 1, "stars", "a", "r2", 20000] as Array<Object>;
    var t = new GlowAppBench(offer, VoiceProto.LAUNCH_OK);
    // Reset kept to mark "a" with revision "" so offer[4]="r2" genuinely triggers words.want("r2") when enabled.
    t.app.glowKept().follow("a");

    // 1. Disabled: stale day (KIND_HELLO due) AND newer revision "r2" (KIND_WORDS due) -> ZERO BLE frames,
    //    canOpenGlow()==false, openGlow()==null, swipe-down no-op.
    var txDisabled = new TestGlowSender(t.glow.store);
    txDisabled.glowAllowed = false;
    txDisabled.connected = true;
    txDisabled.day = 20001; // makes offer[5]=20000 stale so KIND_HELLO is genuinely due!
    t.tx = txDisabled;
    t.app.glowAllowed = false;
    t.app.testUseGlow(t.glow.store, t.glow.mic, txDisabled);

    Test.assert(!t.app.canOpenGlow());
    Test.assert(t.app.openGlow() == null);
    t.home.pageBack(true);
    Test.assert(!t.isUp());
    t.run(10000);
    Test.assert(txDisabled.out == null);
    Test.assert(!t.app.isGlowHeld() && !t.app.isGlowEnded());

    // 2. Positive control A (KIND_HELLO): same stale-day setup with glowAllowed=true MUST emit KIND_HELLO.
    var txHello = new TestGlowSender(t.glow.store);
    txHello.glowAllowed = true;
    txHello.connected = true;
    txHello.day = 20001;
    t.tx = txHello;
    t.app.glowAllowed = true;
    t.app.testUseGlow(t.glow.store, t.glow.mic, txHello);
    t.run(2000);
    Test.assert(txHello.out != null);
    Test.assertEqual((txHello.out as ByteArray)[6], GlowProto.KIND_HELLO);

    // 3. Positive control B (KIND_WORDS): fresh day (20000) with offer[4]="r2" vs kept "" MUST emit KIND_WORDS
    //    when enabled, and MUST emit nothing when disabled!
    var txWordsOff = new TestGlowSender(t.glow.store);
    txWordsOff.glowAllowed = false;
    txWordsOff.connected = true;
    txWordsOff.day = 20000;
    t.tx = txWordsOff;
    t.app.glowAllowed = false;
    t.app.testUseGlow(t.glow.store, t.glow.mic, txWordsOff);
    t.run(3000);
    Test.assert(txWordsOff.out == null);

    var txWordsOn = new TestGlowSender(t.glow.store);
    txWordsOn.glowAllowed = true;
    txWordsOn.connected = true;
    txWordsOn.day = 20000;
    t.tx = txWordsOn;
    t.app.glowAllowed = true;
    t.app.testUseGlow(t.glow.store, t.glow.mic, txWordsOn);
    t.run(3000);
    Test.assert(txWordsOn.out != null);
    Test.assertEqual((txWordsOn.out as ByteArray)[6], GlowProto.KIND_WORDS);

    // 4. Ordinary recorder path stays fully operational with glow disabled.
    t.app.glowAllowed = false;
    txWordsOff.glowAllowed = false;
    t.tx = txWordsOff;
    t.app.testUseGlow(t.glow.store, t.glow.mic, txWordsOff);
    Test.assert(t.app.start());
    t.run(1000);
    t.app.stop();
    t.run(2000);
    Test.assertEqual(t.app.currentPhase(), VoiceProto.PHASE_READY);
    logger.debug("GLOW_ENABLED=false guarantee + KIND_HELLO/KIND_WORDS positive controls verified");
    return true;
}

(:test)
function testGlowPageNotesCacheLifecycle(logger as Test.Logger) as Boolean {
    var t = new GlowAppBench(testGlowOffer(1, 1, "a"), VoiceProto.LAUNCH_OK);
    t.app.glowKept().setGuided(true);
    t.app.glowKept().setVoice(false);
    t.draws = false;
    t.open();
    var p = t.page();

    if (Face.isMip()) {
        p.onUpdate(t.dc());
        Test.assert(!p.testHasNotesCache());
        Test.assertEqual(p.testNotesCacheBuilds(), 0);
    } else {
        // First draw builds cache once; repeated star/ring frames reuse it (0 rebuilds).
        p.onUpdate(t.dc());
        Test.assert(p.testHasNotesCache());
        Test.assertEqual(p.testNotesCacheBuilds(), 1);
        for (var i = 0; i < 5; i++) {
            t.glow.mic.clock += 500;
            p.onUpdate(t.dc());
        }
        Test.assertEqual(p.testNotesCacheBuilds(), 1);

        // Moving mark invalidates cache -> rebuilds on next draw.
        p.press(WatchUi.KEY_DOWN);
        p.onUpdate(t.dc());
        Test.assertEqual(p.testNotesCacheBuilds(), 2);

        // Touch clearing mark invalidates cache -> rebuilds on next draw.
        p.touch(20, 20);
        p.onUpdate(t.dc());
        Test.assertEqual(p.testNotesCacheBuilds(), 3);

        // Entering voice drops cache immediately so it never shares Graphics Pool with paper.
        t.tap(50, 82);
        Test.assertEqual(p.shows(), GlowPage.SHOWS_VOICE);
        Test.assert(!p.testHasNotesCache());

        // Switching back to notes recreates cache cleanly, and onHide() frees it.
        t.tap(50, 82);
        Test.assertEqual(p.shows(), GlowPage.SHOWS_NOTES);
        p.onUpdate(t.dc());
        Test.assert(p.testHasNotesCache());
        p.onHide();
        Test.assert(!p.testHasNotesCache());

        // Pool exhaustion fallback: OutOfGraphicsMemoryException falls back cleanly to direct draw
        // without crashing and latches _notesCacheFailed so subsequent frames don't retry-thrash.
        p.onShow();
        p.failCacheAlloc = true;
        var allocsBefore = p.cacheAllocCalls;
        p.onUpdate(t.dc());
        Test.assert(!p.testHasNotesCache());
        Test.assertEqual(p.cacheAllocCalls, allocsBefore + 1);
        p.onUpdate(t.dc());
        Test.assertEqual(p.cacheAllocCalls, allocsBefore + 1);
    }
    p.leave();
    t.afterwards();
    Test.assert(!p.testHasNotesCache() && !p.holdsPictures());
    logger.debug("GlowPage _notesCache hit/invalidation/drop/pool-fallback lifecycle verified");
    return true;
}

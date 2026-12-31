// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Toybox.Application;
import Toybox.Application.Storage;
import Toybox.Background;
import Toybox.Cryptography;
import Toybox.Lang;
import Toybox.StringUtil;
import Toybox.System;
import Toybox.Test;
import Toybox.Time;

// Glow's store, sender and background part, against a pretend phone that follows docs/protocol.md § 5.

// Storage in memory. It can refuse writes, throw on reads, and stop for good after any write, as a kill does.
(:debug)
class GlowDisk {
    public var data as Dictionary<Number, Object>;
    public var log as Array<ByteArray>; // every slab that got there
    public var logs as Boolean = true;
    public var writes as Number = 0;
    public var killAt as Number = -1;
    public var dead as Boolean = false;
    public var refuseSlabsOver as Number = 100000;
    public var refuseTail as Boolean = false;
    public var badKeys as Array<Number>;
    public var badTimes as Number = 1000000; // how many more reads of them throw
    public var overwrote as Number = 0;      // slabs of the run written over
    private var _seed as Number = 7;

    public function initialize() {
        data = {} as Dictionary<Number, Object>;
        log = [] as Array<ByteArray>;
        badKeys = [] as Array<Number>;
    }

    public function get(key as Number) as Object? {
        if (badKeys.indexOf(key) >= 0 && badTimes > 0) {
            badTimes--;
            throw new Lang.Exception();
        }
        var v = data[key];
        return (v instanceof ByteArray) ? (v as ByteArray).slice(0, null) : ((v instanceof Array) ? (v as Array).slice(0, null) : v);
    }

    public function put(key as Number, value as Object) as Void {
        if (dead || (key == GlowProto.K_FG && refuseTail) || (value instanceof ByteArray && (value as ByteArray).size() > refuseSlabsOver)) {
            throw new Lang.Exception();
        }
        if (value instanceof ByteArray) {
            if (badKeys.indexOf(key) >= 0) {
                overwrote++;
            }
            data[key] = (value as ByteArray).slice(0, null) as Object;
            if (logs) {
                log.add((value as ByteArray).slice(0, null) as ByteArray);
            }
        } else {
            data[key] = (value as Array).slice(0, null) as Object;
        }
        writes++;
        if (writes == killAt) {
            dead = true;
        }
    }

    public function random(size as Number) as ByteArray {
        var b = new [size]b;
        for (var i = 0; i < size; i++) {
            _seed = (_seed * 1103515 + 12345) & 0x7FFFFFFF;
            b[i] = (_seed >> 12) & 0xFF;
        }
        return b;
    }
}

(:debug)
var testStoreClock as Number? = null;

(:debug)
class TestGlowStore extends GlowStore {
    private var _disk as GlowDisk?; // the watch's own Storage when null
    public var slab as Number = 64;
    public var clock as Number? = testStoreClock; // the watch's own timer when null

    public function initialize(disk as GlowDisk?) {
        _disk = disk;
        GlowStore.initialize();
    }

    protected function readValue(key as Number) as Object? {
        var disk = _disk;
        return (disk != null) ? disk.get(key) : GlowStore.readValue(key);
    }

    protected function writeValue(key as Number, value as Storage.ValueType) as Void {
        var disk = _disk;
        if (disk != null) {
            disk.put(key, value as Object);
        } else {
            GlowStore.writeValue(key, value);
        }
    }

    protected function random(size as Number) as ByteArray {
        var disk = _disk;
        return (disk != null) ? disk.random(size) : GlowStore.random(size);
    }

    protected function slabBytes() as Number { return slab; }
    protected function nowMs() as Number {
        var at = clock;
        return (at != null) ? at : GlowStore.nowMs();
    }
}

(:debug)
class TestGlowSender extends GlowSender {
    public var clock as Number = 1000;
    public var connected as Boolean = true;
    public var day as Number = 20000;
    public var glowAllowed as Boolean = GLOW_ENABLED;
    public var out as ByteArray?;
    public var gen as Number = 0;

    public function initialize(store as GlowStore) {
        GlowSender.initialize(store);
    }

    protected function transmit(message as ByteArray, pGen as Number) as Void {
        Test.assert(out == null); // one thing on the air at a time
        out = message.slice(0, null) as ByteArray;
        gen = pGen;
    }
    protected function phoneConnected() as Boolean { return connected; }
    protected function timerMs() as Number { return clock; }
    protected function today() as Number { return day; }
    protected function isGlowEnabled() as Boolean { return glowAllowed; }
}

(:debug)
class GlowTestItem {
    public var window as String;
    public var head as ByteArray;
    public var parts as Dictionary<Number, ByteArray>;
    public var times as Number = 0; // messages
    public var done as Boolean = false;

    public function initialize(b as ByteArray) {
        window = glowId(b, 24);
        head = b.slice(0, GlowProto.HDR_SIZE) as ByteArray;
        parts = {} as Dictionary<Number, ByteArray>;
    }

    public function count() as Number { return GlowProto.u16(head, 68); }
    public function kind() as Number { return head[6] as Number; }
    public function bytes() as ByteArray {
        var all = []b;
        for (var i = 0; i < count(); i++) {
            if (parts[i] != null) {
                all.addAll(parts[i] as ByteArray);
            }
        }
        return all;
    }
}

(:debug)
function glowId(b as ByteArray, at as Number) as String {
    var hex = StringUtil.convertEncodedString(b.slice(at, at + 16), {
        :fromRepresentation => StringUtil.REPRESENTATION_BYTE_ARRAY,
        :toRepresentation => StringUtil.REPRESENTATION_STRING_HEX
    }) as String;
    var out = "";
    var from = 0;
    var ends = [8, 12, 16, 20, 32];
    for (var i = 0; i < 5; i++) {
        out += ((i > 0) ? "-" : "") + hex.substring(from, ends[i]);
        from = ends[i];
    }
    return out;
}

(:debug)
function glowSpoil(disk as GlowDisk, seq as Number, at as Number) as Void {
    var b = disk.data[GlowProto.key(seq)] as ByteArray;
    b[at] = b[at] ^ 0x5A;
    Test.assert(!GlowProto.isWhole(b));
}

(:debug)
function glowText(b as ByteArray) as String {
    return StringUtil.convertEncodedString(b, {
        :fromRepresentation => StringUtil.REPRESENTATION_BYTE_ARRAY,
        :toRepresentation => StringUtil.REPRESENTATION_STRING_PLAIN_TEXT,
        :encoding => StringUtil.CHAR_ENCODING_UTF8
    }) as String;
}

(:debug)
function glowBytes(text as String) as ByteArray {
    return StringUtil.convertEncodedString(text, {
        :fromRepresentation => StringUtil.REPRESENTATION_STRING_PLAIN_TEXT,
        :toRepresentation => StringUtil.REPRESENTATION_BYTE_ARRAY,
        :encoding => StringUtil.CHAR_ENCODING_UTF8
    }) as ByteArray;
}

// The phone's side of the format. It keeps what it confirmed, and holds every resend to the same bytes.
(:debug)
class GlowTestPhone {
    public var items as Dictionary<String, GlowTestItem>;
    public var order as Array<String>;       // the id of every message, as they came
    public var messages as Array<ByteArray>;
    public var keep as Boolean = false;      // keep the messages too
    public var hellos as Number = 0;
    public var mute as Boolean = false;
    public var never as Array<String>;       // items it can't confirm
    public var loseEvery as Number = 0;
    public var loseReplyEvery as Number = 0;
    public var withOffer as Boolean = true;
    private var _heard as Array<String>;
    private var _n as Number = 0;
    private var _r as Number = 0;

    public function initialize() {
        items = {} as Dictionary<String, GlowTestItem>;
        order = [] as Array<String>;
        messages = [] as Array<ByteArray>;
        never = [] as Array<String>;
        _heard = [] as Array<String>;
    }

    public function receive(b as ByteArray) as Dictionary? {
        _n++;
        if (loseEvery > 0 && _n % loseEvery == 0) {
            return null;
        }
        Test.assertEqual(b.slice(0, 4), [0x53, 0x4C, 0x47, 0x31]b);
        Test.assertEqual(b[4], 1);
        Test.assertEqual(b[7], 0);
        Test.assertEqual(GlowProto.u16(b, 78), b.size() - 82);
        Test.assertEqual(GlowProto.u16(b, 80), VoiceProto.fastTag16(b, 82, b.size() - 82));
        var body = { "v" => 1 } as Dictionary;
        if (keep) {
            messages.add(b.slice(0, null) as ByteArray);
        }
        if (b[6] == 4) {
            hellos++;
        } else {
            var id = glowId(b, 40);
            order.add(id);
            Test.assertEqual(b[46] & 0xF0, 0x40); // a UUIDv4
            Test.assertEqual(b[48] & 0xC0, 0x80);
            var part = GlowProto.u16(b, 66);
            var item = items[id];
            if (item == null) {
                item = new GlowTestItem(b);
                items[id] = item;
            }
            item.times++;
            // Flags 4 and 16 may differ on a resend, and the part. Nothing else.
            var same = b.slice(0, 82) as ByteArray;
            same[5] = same[5] & 64;
            GlowProto.put16(same, 66, 0);
            GlowProto.put32(same, 78, 0);
            var was = item.head;
            was[5] = was[5] & 64;
            GlowProto.put16(was, 66, 0);
            GlowProto.put32(was, 78, 0);
            Test.assertMessage(same.equals(was), id + " part " + part);
            Test.assert(part < item.count() && item.count() <= 64);
            var payload = b.slice(82, null) as ByteArray;
            if (item.parts[part] != null) {
                Test.assertMessage(payload.equals(item.parts[part]), "other bytes, part " + part);
            }
            item.parts[part] = payload;
            item.done = never.indexOf(id) < 0 && item.parts.size() == item.count();
            _heard.remove(id);
            _heard.add(id);
            if (_heard.size() > 8) {
                _heard = _heard.slice(1, null);
            }
        }
        if ((b[5] & 4) == 0) {
            return null;
        }
        _r++;
        if (mute || (loseReplyEvery > 0 && _r % loseReplyEvery == 0)) {
            return null;
        }
        if (_heard.size() > 0) {
            var g = [] as Array<Array>;
            for (var i = 0; i < _heard.size(); i++) {
                g.add(standing(_heard[i], GlowProto.u16(b, 66)));
            }
            body["g"] = g;
            _heard = [] as Array<String>;
        }
        if (withOffer) {
            body["c"] = [1, 1, "stars", "0123456789abcdef", "r1"];
        }
        return body;
    }

    private function standing(id as String, part as Number) as Array {
        var item = items[id] as GlowTestItem;
        if (item.done) {
            return [id, item.count(), 1];
        }
        for (var i = 0; i < item.count(); i++) {
            if (item.parts[i] == null) {
                return [id, i, 0];
            }
        }
        return [id, part, 0];
    }

    public function ofWindow(window as String, kind as Number) as Array<GlowTestItem> {
        var out = [] as Array<GlowTestItem>;
        var ids = items.keys();
        for (var i = 0; i < ids.size(); i++) {
            var it = items[ids[i]] as GlowTestItem;
            if (it.window.equals(window) && it.kind() == kind) {
                out.add(it);
            }
        }
        return out;
    }
}

(:debug)
class GlowBench {
    public var disk as GlowDisk;
    public var store as TestGlowStore;
    public var tx as TestGlowSender;
    public var phone as GlowTestPhone;
    public var voice as VoiceTransport;
    public var ring as VoiceStorageRing;
    public var recording as Boolean = false;

    public function initialize() {
        Storage.clearValues();
        disk = new GlowDisk();
        store = new TestGlowStore(disk);
        tx = new TestGlowSender(store);
        phone = new GlowTestPhone();
        voice = new TestTransport();
        ring = new VoiceStorageRing();
        ready();
    }

    public function ready() as Void {
        for (var i = 0; i < 20 && !store.isReady(); i++) {
            store.tick(true);
        }
    }

    // The app is opened again, on what is on disk.
    public function reopen() as Void {
        disk.dead = false;
        disk.killAt = -1;
        store = new TestGlowStore(disk);
        tx = new TestGlowSender(store);
        ready();
    }

    public function step() as Void {
        tx.clock += 250;
        tx.takeTurns(voice, ring, false, recording);
        var out = tx.out;
        if (out != null) {
            tx.out = null;
            var reply = disk.dead ? null : phone.receive(out);
            tx.onTxResult(tx.gen, true);
            if (reply != null) {
                tx.onPhoneData(reply);
            }
        }
    }

    public function steps(n as Number) as Void {
        for (var i = 0; i < n; i++) {
            step();
        }
    }

    // Until everything is delivered. Hours can pass on this clock, and the store tries again as it goes.
    public function drain() as Void {
        for (var i = 0; i < 6000 && !store.isAtRest(); i++) {
            step();
            if (i % 20 == 0) {
                store.tick(true);
            }
        }
        steps(2);
    }

    // Two clips, the second going on from the first, two notes and the end: 8 slabs.
    public function story(sending as Boolean) as String? {
        if (!store.beginWindow(store.newId(), 1795651200123l, -420)) {
            return null;
        }
        store.beginClip(0, false, false);
        for (var i = 0; i < 5; i++) {
            store.append(sound(40), 600 * (i + 1));
        }
        store.closeClip(3100);
        steps(sending ? 6 : 0);
        store.beginClip(3100, true, true);
        for (var i = 0; i < 3; i++) {
            store.append(sound(40), 3100 + 600 * (i + 1));
        }
        store.closeClip(5000);
        store.addNote(6000, glowBytes("{\"text\":\"tired\",\"category\":\"body\",\"parts\":[\"body\",\"tired\"]}"));
        steps(sending ? 9 : 0);
        store.addNote(7000, glowBytes("{\"text\":\"calm\",\"category\":\"feel\",\"parts\":[\"feel\",\"calm\"]}"));
        store.endWindow(0);
        return "";
    }

    public function sound(size as Number) as ByteArray { return disk.random(size); }

    // Every slab that got to the disk is with the phone as it was, and every window has its one end record.
    public function check(what as String) as Void {
        var last = {} as Dictionary<String, ByteArray>;
        for (var i = 0; i < disk.log.size(); i++) {
            var b = disk.log[i];
            var item = phone.items[glowId(b, 40)];
            Test.assertMessage(item != null && item.done, what + ": item of slab " + i + " missing");
            Test.assertMessage((b.slice(82, null) as ByteArray).equals((item as GlowTestItem).parts[GlowProto.u16(b, 66)]), what + ": slab " + i);
            var w = glowId(b, 24);
            if (b[6] != 3 && (last[w] == null || GlowProto.place(b) >= GlowProto.place(last[w] as ByteArray))) {
                last[w] = b;
            }
        }
        var windows = last.keys();
        for (var i = 0; i < windows.size(); i++) {
            var newest = last[windows[i]] as ByteArray;
            var ends = phone.ofWindow(windows[i] as String, 3);
            Test.assertMessage(ends.size() == 1, what + ": " + ends.size() + " end records");
            var text = "{\"items\":[";
            var id = newest.slice(24, 40) as ByteArray;
            var low = GlowProto.u16(id, 14);
            for (var p = 1; p <= GlowProto.place(newest); p++) {
                GlowProto.put16(id, 14, low ^ p);
                text += ((p > 1) ? ",\"" : "\"") + glowId(id, 0) + "\"";
            }
            text += "],\"duration\":" + (GlowProto.u32(newest, 70) + GlowProto.u32(newest, 74)) + "}";
            Test.assertMessage(glowText(ends[0].bytes()).equals(text), what + ": end record " + glowText(ends[0].bytes()) + " for " + text);
        }
        disk.log = [] as Array<ByteArray>;
    }
}

(:test)
function testGlowKilledAfterEveryWrite(logger as Test.Logger) as Boolean {
    var t = new GlowBench();
    var stopped = 0;
    // 8 slabs a window, so this goes round the ring more than twice.
    for (var k = 0; k < 77; k++) {
        t.phone.loseEvery = (k % 3 == 1) ? 5 : 0;
        t.phone.loseReplyEvery = (k % 3 == 2) ? 3 : 0;
        t.disk.killAt = t.disk.writes + 1 + k % 11;
        t.story(k % 2 == 1);
        if (k % 4 < 2) {
            t.steps(40);
        }
        if (t.disk.dead) {
            stopped++;
        }
        t.reopen();
        t.drain();
        Test.assertMessage(!t.store.isWaiting() && t.store.isAtRest(), "run " + k);
        t.check("run " + k);
        // Nothing left behind: the next launch has nothing to send.
        var sent = t.phone.order.size();
        t.reopen();
        t.steps(10);
        Test.assertEqual(t.phone.order.size(), sent);
        t.phone.items = {} as Dictionary<String, GlowTestItem>;
    }
    Test.assertMessage(stopped > 65, "stopped " + stopped);
    Test.assertMessage(t.store.sinceClear() > 320, "slabs " + t.store.sinceClear());
    return true;
}

(:test)
function testGlowTailThatCannotBeSaved(logger as Test.Logger) as Boolean {
    var t = new GlowBench();
    t.disk.refuseTail = true;
    // The window's own start is refused too. 20 windows are the whole ring, and the phone takes them all.
    for (var k = 0; k < 30; k++) {
        t.story(false);
        t.steps(60);
        t.store.tick(true);
        if (t.disk.log.size() == 160) { // the phone has it all, but a restart would begin at the first slot
            Test.assertEqual(t.store.room(), GlowStore.ROOM_NONE);
        }
    }
    // Nothing is at rest without its key, and nothing unconfirmed is written over once the ring is full.
    Test.assertEqual(t.store.room(), GlowStore.ROOM_NONE);
    Test.assert(t.disk.log.size() <= 160);
    t.reopen(); // killed: the saved tail is where it began
    t.disk.refuseTail = false;
    t.store.tick(true);
    t.drain();
    t.check("tail");
    Test.assertEqual(t.store.room(), GlowStore.ROOM_VOICE);
    t.story(false);
    t.drain();
    t.check("after");
    return true;
}

(:test)
function testGlowRebuildsWithoutAUsableKey(logger as Test.Logger) as Boolean {
    var names = ["missing", "short", "newer lap", "past the end", "first slot damaged"];
    for (var c = 0; c < 5; c++) {
        var t = new GlowBench();
        for (var k = 0; k < 23; k++) { // into the second lap
            t.story(false);
            t.drain();
        }
        t.check("before");
        t.phone.items = {} as Dictionary<String, GlowTestItem>;
        var old = (t.disk.data[GlowProto.K_FG] as Array).slice(0, null) as Array<Number>;
        t.story(false);
        t.story(false);
        if (c == 0) {
            t.disk.data.remove(GlowProto.K_FG);
        } else if (c == 1) {
            t.disk.data[GlowProto.K_FG] = [1, 2];
        } else if (c == 2) {
            t.disk.data[GlowProto.K_FG] = [old[0], old[1], old[2] - 160, 0];
        } else if (c == 3) {
            // As if the ring had been cleared under an old key.
            for (var s = 0; s < 160; s++) {
                if (s < old[2] % 160 || s >= old[2] % 160 + 16) {
                    t.disk.data.remove(GlowProto.FIRST_KEY + s);
                }
            }
            t.disk.data[GlowProto.K_FG] = [old[0], old[1], old[2] + 40, 0];
        } else {
            for (var s = 0; s < 160; s++) {
                if (s < old[2] % 160 || s >= old[2] % 160 + 16) {
                    t.disk.data.remove(GlowProto.FIRST_KEY + s);
                }
            }
            glowSpoil(t.disk, old[2], 82);
            t.disk.data[GlowProto.K_FG] = [1, 2];
        }
        t.reopen();
        t.drain();
        Test.assertMessage(!t.store.isWaiting(), names[c]);
        if (c == 4) {
            // The clip's first part went with its slot. The rest of it is there, and so is everything else.
            var first = t.disk.log[0];
            t.disk.log = t.disk.log.slice(1, null);
            var clip = t.phone.items[glowId(first, 40)] as GlowTestItem;
            Test.assert(clip.done && (clip.parts[0] as ByteArray).size() == 0 && (clip.parts[1] as ByteArray).size() > 0);
        }
        t.check(names[c]);
        // A rebuild is saved, so it happens once.
        var sent = t.phone.order.size();
        t.reopen();
        t.steps(10);
        Test.assertEqual(t.phone.order.size(), sent);
        t.story(false);
        t.drain();
        t.check(names[c] + ", next");
    }
    return true;
}

(:test)
function testGlowBackgroundKeyOfAnotherRun(logger as Test.Logger) as Boolean {
    for (var c = 0; c < 4; c++) {
        var t = new GlowBench();
        t.story(false);
        var fg = t.disk.data[GlowProto.K_FG] as Array<Number>;
        if (c == 0) { // an older numbering
            t.disk.data[GlowProto.K_BG] = [fg[0] + 1, fg[2] + 5, 0, 2, 0, 0];
        } else if (c == 1) { // past the end
            t.disk.data[GlowProto.K_BG] = [fg[0], fg[2] + 50, 0, 2, 0, 0];
        } else if (c == 2) { // the app was put on again: no key of the foreground's
            t.disk.data.remove(GlowProto.K_FG);
            t.disk.data[GlowProto.K_BG] = [fg[0], fg[2] + 5, 0, 2, 0, 0];
        } else { // its own: the first clip is with the phone
            t.disk.data[GlowProto.K_BG] = [fg[0], fg[2] + 3, 0, 2, 0, 0];
        }
        t.reopen();
        t.drain();
        if (c == 3) {
            Test.assertEqual(t.phone.items.size(), 4);
            Test.assert(t.phone.items[glowId(t.disk.log[0], 40)] == null);
        } else {
            t.check("key " + c);
        }
    }
    return true;
}

(:test)
function testGlowEndRecordAfterItsItemsAreGone(logger as Test.Logger) as Boolean {
    var t = new GlowBench();
    // A long window whose first items are confirmed, and their slots used again, before it is cut off.
    Test.assert(t.store.beginWindow(t.store.newId(), 1795651200123l, 60));
    for (var i = 0; i < 90; i++) {
        t.store.beginClip(i * 1000, i > 0, i > 0);
        t.store.append(t.sound(70), i * 1000 + 500);
        t.store.append(t.sound(70), i * 1000 + 900);
        t.store.closeClip(i * 1000 + 1000);
        t.steps(12);
    }
    Test.assert(t.store.sinceClear() > 170);
    t.store.beginClip(90000, true, true);
    for (var i = 0; i < 3; i++) {
        t.store.append(t.sound(70), 90500 + i * 500);
    }
    t.reopen();
    t.drain();
    t.check("cut off");
    var w = t.phone.items.keys();
    Test.assertEqual(t.phone.ofWindow((t.phone.items[w[0]] as GlowTestItem).window, 1).size(), 91);

    // Cut off when everything it had is confirmed: only the slab before the tail is left to say so.
    t.story(false);
    t.drain();
    t.store.beginWindow(t.store.newId(), 1795651200123l, 60);
    t.store.addNote(1500, glowBytes("{}"));
    t.steps(20);
    Test.assertEqual(t.store.items().size(), 0);
    t.reopen();
    t.drain();
    t.check("all confirmed");
    return true;
}

(:test)
function testGlowEndRecordIsAlwaysTheSame(logger as Test.Logger) as Boolean {
    var made = [] as Array<ByteArray>;
    for (var c = 0; c < 3; c++) {
        var t = new GlowBench(); // the same ids each time
        t.store.beginWindow(t.store.newId(), 1795651200123l, 60);
        t.store.beginClip(100, false, false);
        t.store.append(t.sound(40), 900);
        t.store.closeClip(1700);
        t.store.addNote(2500, glowBytes("{}"));
        // Half a minute goes by with nothing said or tapped. Then it closes, or the app is killed.
        if (c != 1) {
            t.store.endWindow(0);
        }
        if (c == 1) {
            t.reopen();
        } else if (c == 2) { // its slab is damaged, and another window follows, so it is made again
            t.story(false);
            glowSpoil(t.disk, 162, 82);
            t.reopen();
        }
        t.phone.keep = true;
        t.phone.loseReplyEvery = 2; // and so it is sent again, which the phone holds to the same bytes
        t.drain();
        var w = (t.phone.items[t.phone.order[0]] as GlowTestItem).window;
        var ends = t.phone.ofWindow(w, 3);
        Test.assertEqual(ends.size(), 1);
        made.add((ends[0].head as ByteArray).addAll(ends[0].bytes()));
        Test.assert(glowText(ends[0].bytes()).find("\"duration\":2500}") != null);
    }
    Test.assertEqual(made[0], made[1]);
    Test.assertEqual(made[0], made[2]);
    return true;
}

// What couldn't be saved is tried again by itself, wherever the watch's timer is.
(:test)
function testGlowSavesAgainOnAWatchLeftOn(logger as Test.Logger) as Boolean {
    var clocks = testClocks();
    for (var c = 0; c < clocks.size(); c++) {
        testStoreClock = clocks[c];
        var t = new GlowBench();
        testStoreClock = null;
        t.story(false);
        var tail = (t.disk.data[GlowProto.K_FG] as Array<Number>)[2];
        t.disk.refuseTail = true;
        t.drain();
        t.disk.refuseTail = false;
        Test.assertEqual((t.disk.data[GlowProto.K_FG] as Array<Number>)[2], tail);
        for (var i = 0; i < 40; i++) {
            t.store.tick(false);
            t.store.clock = (t.store.clock as Number) + 250;
        }
        Test.assertEqualMessage((t.disk.data[GlowProto.K_FG] as Array<Number>)[2], tail + t.disk.log.size(), "clock " + clocks[c]);
    }
    return true;
}

(:test)
function testGlowNothingIsStoredBeforeAWriteThatWasRefused(logger as Test.Logger) as Boolean {
    for (var c = 0; c < 6; c++) {
        var t = new GlowBench();
        t.store.beginWindow(t.store.newId(), 1795651200123l, 60);
        t.store.beginClip(0, false, false);
        for (var i = 0; i < 4; i++) {
            Test.assert(t.store.append(t.sound(60), 500 * (i + 1)));
        }
        if (c < 4) {
            t.disk.refuseSlabsOver = 160; // sound has no room, and a note or the end record would
        }
        t.store.closeClip(2400);
        var stored = t.disk.log.size();
        if (c < 4) {
            Test.assert(t.store.isOwing());
            Test.assertEqual(t.store.room(), GlowStore.ROOM_NONE);
            Test.assert(!t.store.addNote(2500, glowBytes("{}")));
            Test.assert(!t.store.beginClip(2400, false, false)); // only what is already coming in goes on
            t.store.tick(true);
        } else {
            Test.assert(t.store.addNote(2500, glowBytes("{}")));
            t.disk.refuseSlabsOver = 100; // the end record is refused
        }
        t.store.endWindow(0);
        Test.assertEqual(t.disk.log.size(), (c < 4) ? stored : stored + 1);
        Test.assert(!t.store.beginWindow(t.store.newId(), 1795651200123l, 60));
        t.steps(30);
        if (c % 2 == 1) {
            t.reopen(); // killed with it unsaved
        }
        t.disk.refuseSlabsOver = 100000;
        t.store.tick(true);
        t.drain();
        t.check("refused " + c);
        if (c == 0) {
            var clip = t.phone.items[t.phone.order[0]] as GlowTestItem;
            Test.assertEqual(clip.bytes().size(), 240); // kept in memory, and all there
        }
        t.story(false);
        t.drain();
        t.check("after " + c);
    }

    // Each write in turn, the keys too, is refused for a while.
    for (var at = 0; at < 12; at++) {
        var t = new GlowBench();
        t.disk.killAt = t.disk.writes + at;
        if (at == 0) {
            t.disk.dead = true;
        }
        t.story(true);
        t.disk.dead = false; // no kill: Storage has room again
        t.store.tick(true);
        t.drain();
        Test.assert(!t.store.isWaiting());
        t.check("refused from " + at);
    }
    return true;
}

(:test)
function testGlowSlotsThatAreDamagedOrCannotBeRead(logger as Test.Logger) as Boolean {
    // The story's slabs: clip 0 1 2, clip 3 4, notes 5 6, end 7. The last run is of a window that was cut off.
    for (var slot = 0; slot < 8; slot++) {
        for (var c = 0; c < 4; c++) {
            var what = "slot " + slot + " case " + c;
            var t = new GlowBench();
            if (c == 3) {
                t.story(false);
                t.drain();
                t.check(what);
                t.phone.items = {} as Dictionary<String, GlowTestItem>;
            }
            var seq = (t.disk.data[GlowProto.K_FG] as Array<Number>)[2] + slot;
            t.story(false);
            var bad = t.disk.log[slot];
            var key = GlowProto.key(seq);
            if (c == 0 || c == 3) { // damaged
                glowSpoil(t.disk, seq, (slot % 2 == 0) ? 80 : 82);
                if (c == 3) {
                    t.story(false);
                }
            } else { // it throws, for good or for a while
                t.disk.badKeys = [key] as Array<Number>;
                t.disk.badTimes = (c == 1) ? 1000000 : 3;
            }
            t.reopen();
            if (c == 1) {
                Test.assertEqual(t.store.room() == GlowStore.ROOM_NOT_READY, slot == 7);
                t.steps(400);
                // All of the other items are there, and new glows too.
                for (var i = 0; i < 8; i++) {
                    var other = t.phone.items[glowId(t.disk.log[i], 40)];
                    var mine = glowId(t.disk.log[i], 40).equals(glowId(bad, 40));
                    if (slot != 7 || i < 7) {
                        Test.assertMessage(mine ? other == null : (other != null && other.done), what + " item " + i);
                    }
                }
                if (slot != 7) {
                    for (var k = 0; k < 25; k++) {
                        t.story(false);
                        t.steps(80);
                    }
                    Test.assertEqual(t.disk.overwrote, 0);
                    Test.assert(t.disk.log.size() > 120);
                }
                Test.assert(!t.store.isAtRest());
                t.disk.badTimes = 0; // it reads again
                var ready = t.store.isReady();
                t.store.inUse = true; // but not under an open glow, which would see a store without room
                t.store.tick(true);
                Test.assertEqual(t.store.isReady(), ready);
                Test.assert(!t.store.isAtRest());
                t.store.inUse = false;
                t.store.tick(true);
                t.ready();
                t.drain();
                t.check(what);
            } else if (c == 2) {
                t.drain();
                t.check(what);
            } else {
                t.drain();
                Test.assertMessage(!t.store.isWaiting() && t.store.isAtRest(), what);
                // The phone has every item the window had, so it doesn't wait a day. This one is short of a part.
                var end = t.phone.ofWindow(glowId(bad, 24), 3);
                Test.assertMessage(end.size() == 1, what + " ends " + end.size());
                var text = glowText(end[0].bytes());
                for (var p = 1; p <= 4; p++) {
                    var id = bad.slice(24, 40) as ByteArray;
                    GlowProto.put16(id, 14, GlowProto.u16(id, 14) ^ p);
                    var item = t.phone.items[glowId(id, 0)];
                    Test.assertMessage(item != null && item.done && text.find(glowId(id, 0)) != null, what + " place " + p);
                }
                var log = t.disk.log;
                t.disk.log = [] as Array<ByteArray>;
                for (var i = 0; i < log.size(); i++) {
                    if (!glowId(log[i], 40).equals(glowId(bad, 40))) {
                        t.disk.log.add(log[i]);
                    } else if (i != slot && i < 8) {
                        var part = (t.phone.items[glowId(bad, 40)] as GlowTestItem).parts[GlowProto.u16(log[i], 66)];
                        Test.assertMessage((log[i].slice(82, null) as ByteArray).equals(part), what + " part of slab " + i);
                    }
                }
                if (slot < 7) {
                    var others = t.disk.log;
                    for (var i = 0; i < others.size(); i++) {
                        var item = t.phone.items[glowId(others[i], 40)];
                        Test.assertMessage(item != null && item.done, what + " other " + i);
                    }
                }
            }
        }
    }
    return true;
}

// The key and the oldest slab can't be read. Nothing is decided without them, and nothing is lost.
(:test)
function testGlowStartThatCannotBeRead(logger as Test.Logger) as Boolean {
    for (var c = 0; c < 3; c++) {
        var t = new GlowBench();
        t.story(false);
        t.disk.badKeys = [GlowProto.K_FG, 2000] as Array<Number>;
        t.disk.badTimes = 2;
        if (c > 0) {
            t.disk.data.remove(GlowProto.K_FG);
            t.disk.badKeys = ((c == 1) ? [2000] : [2000, 2001, 2002, 2003, 2004, 2005, 2006, 2007]) as Array<Number>;
            t.disk.badTimes = 100000;
        }
        var writes = t.disk.writes;
        t.reopen();
        if (c > 0) {
            Test.assert(!t.store.isReady() && !t.store.isAtRest());
            Test.assertEqual(t.store.room(), GlowStore.ROOM_NOT_READY);
            Test.assertEqual(t.disk.writes, writes);
            t.disk.badTimes = 0;
        }
        t.drain();
        t.check("start " + c);
        Test.assertEqual(t.phone.items.size(), 5);
    }
    return true;
}

(:test)
function testGlowRoom(logger as Test.Logger) as Boolean {
    var t = new GlowBench();
    Test.assertEqual(t.store.room(), GlowStore.ROOM_VOICE);
    t.store.beginWindow(t.store.newId(), 1795651200123l, 60);
    t.store.beginClip(0, false, false);
    var n = 0;
    var voiceEnds = 0;
    while (n < 1000 && t.store.append(t.sound(70), n * 100)) {
        n++;
        voiceEnds += t.store.isFilling() ? 0 : 1;
    }
    // 154 slabs of voice. The piece it stopped at is kept too, and closing still fits, with four notes and the end.
    Test.assertEqual(t.disk.log.size(), 154);
    Test.assert(n - voiceEnds > 2 * t.store.slab / 70); // room for more than two slabs when it says that
    Test.assert(!t.store.append(t.sound(70), n * 100 + 100));
    Test.assert(t.store.closeClip(n * 100 + 50));
    Test.assert(!t.store.beginClip(n * 100 + 50, false, false));
    Test.assert(!t.store.beginClip(n * 100 + 50, true, true));
    for (var k = 0; k < 4; k++) {
        Test.assert(t.store.addNote(n * 100 + 60, glowBytes("{}")));
    }
    t.store.endWindow(0);
    Test.assertEqual(t.disk.log.size(), 160);
    Test.assertEqual(t.store.room(), GlowStore.ROOM_NONE);
    Test.assert(!t.store.beginWindow(t.store.newId(), 1795651200123l, 60));
    // A clip of more parts than the phone takes at once can't be made by the page. Here it is only for the room.
    t.reopen();
    Test.assertEqual(t.store.items().size(), 6);
    Test.assertEqual(t.store.items()[0].length, n * 100 + 50);
    Test.assertEqual(t.store.items()[0].parts, 155);

    // While the table is being made it says so, which isn't the same as full.
    var s = new TestGlowStore(t.disk);
    Test.assert(!s.isReady());
    Test.assertEqual(s.room(), GlowStore.ROOM_NOT_READY);
    Test.assert(!s.beginWindow(s.newId(), 1795651200123l, 60));

    // A note still fits where a minute of voice doesn't, and 100 items are the most in one window. The last slot
    // is for the end record.
    var u = new GlowBench();
    for (var k = 0; k < 2; k++) {
        u.store.beginWindow(u.store.newId(), 1795651200123l, 60);
        var notes = 0;
        while (notes < 200 && u.store.addNote(notes * 10, glowBytes("{}"))) {
            notes++;
            if (k == 1 && notes == 30) {
                Test.assertEqual(u.store.room(), GlowStore.ROOM_NOTE);
                Test.assert(!u.store.beginClip(400, false, false));
            }
        }
        Test.assertEqual(notes, (k == 0) ? 100 : 58);
        u.store.endWindow(0);
    }
    Test.assertEqual(u.disk.log.size(), 160);
    u.drain();
    u.check("notes");
    return true;
}

// One window as it goes on the air. The Android app's own tests read these same messages, and hold them to the
// same hash. Printed, so they can be saved there when the format changes. The clips are three made-up packets each.
(:test)
function testGlowWindowForThePhone(logger as Test.Logger) as Boolean {
    var clips = [
        "T2dnUwACAAAAAAAAAAAHAAAAAAAAAMoJdv0BE09wdXNIZWFkAQE4AYA+AAAAAABPZ2dTAAAAAAAAAAAAAAcAAAABAAAA8S0osQEIT3B1c1RhZ3NPZ2dTAACABwAAAAAAAAcAAAACAAAAeyZHGQIEBHgBAgN4AQIDT2dnUwAAQAsAAAAAAAAHAAAAAwAAAOzALM0BBHgBAgM=",
        "T2dnUwACAAAAAAAAAAAIAAAAAAAAANL5Nu0BE09wdXNIZWFkAQE4AYA+AAAAAABPZ2dTAAAAAAAAAAAAAAgAAAABAAAA1P514AEIT3B1c1RhZ3NPZ2dTAACABwAAAAAAAAgAAAACAAAA1kbLZwIEBHgEBQZ4BwgJT2dnUwAAQAsAAAAAAAAIAAAAAwAAAIiu0DIBBHgKCww="
    ];
    var t = new GlowBench();
    t.tx.testNoHello();
    t.phone.keep = true;
    t.store.beginWindow(t.store.newId(), 1795651200123l, -420);
    for (var c = 0; c < 2; c++) {
        var clip = StringUtil.convertEncodedString(clips[c], {
            :fromRepresentation => StringUtil.REPRESENTATION_STRING_BASE64,
            :toRepresentation => StringUtil.REPRESENTATION_BYTE_ARRAY
        }) as ByteArray;
        t.store.beginClip(60 * c, c == 1, c == 1);
        for (var at = 0; at < clip.size(); at += 40) {
            t.store.append(clip.slice(at, (at + 40 < clip.size()) ? at + 40 : clip.size()) as ByteArray, 60 * c + at / 3);
        }
        t.store.closeClip(60 * c + 60);
    }
    t.store.addNote(2000, glowBytes("{\"text\":\"thinking of Zoe\",\"category\":\"mind\",\"parts\":[\"mind\",\"thinking\"],\"word\":{\"kind\":\"person\",\"value\":\"Zoe\"}}"));
    t.store.endWindow(0);
    t.drain();
    t.check("window");
    var hash = new Cryptography.Hash({ :algorithm => Cryptography.HASH_SHA256 });
    for (var i = 0; i < t.phone.messages.size(); i++) {
        hash.update(t.phone.messages[i]);
        System.println("GLOW " + StringUtil.convertEncodedString(t.phone.messages[i], {
            :fromRepresentation => StringUtil.REPRESENTATION_BYTE_ARRAY,
            :toRepresentation => StringUtil.REPRESENTATION_STRING_BASE64
        }));
    }
    var hex = StringUtil.convertEncodedString(hash.digest(), {
        :fromRepresentation => StringUtil.REPRESENTATION_BYTE_ARRAY,
        :toRepresentation => StringUtil.REPRESENTATION_STRING_HEX
    }) as String;
    Test.assertMessage(hex.equals("6065e5865007c1fa6461d3d36a6a4ac20234fb098ad2d654a0ddf93c9838d737"), hex);
    return true;
}

// ---- sending ----

(:debug)
class GlowSendTest {
    public var t as GlowBench;
    public var ids as Array<String>;

    // Notes of one part, or clips of three.
    public function initialize(notes as Number, clips as Number) {
        t = new GlowBench();
        ids = [] as Array<String>;
        t.store.beginWindow(t.store.newId(), 1795651200123l, 60);
        for (var i = 0; i < clips; i++) {
            t.store.beginClip(i * 1000, false, false);
            for (var k = 0; k < 5; k++) {
                t.store.append(t.sound(40), i * 1000 + 100 * k);
            }
            t.store.closeClip(i * 1000 + 700);
        }
        for (var i = 0; i < notes; i++) {
            t.store.addNote(20000 + i, glowBytes("{}"));
        }
        for (var i = 0; i < t.store.items().size(); i++) {
            ids.add(t.store.items()[i].id());
        }
        // The hello is another test's.
        t.tx.testNoHello();
    }

    // The next message, with its result, and no answer from the phone. Null when nothing goes for a while.
    public function next(ms as Number) as ByteArray? {
        for (var i = 0; i < ms; i += 250) {
            t.tx.clock += 250;
            t.tx.takeTurns(t.voice, t.ring, false, false);
            var out = t.tx.out;
            if (out != null) {
                t.tx.out = null;
                t.tx.onTxResult(t.tx.gen, true);
                return out;
            }
        }
        return null;
    }

    public function burst() as Array<ByteArray> {
        var all = [] as Array<ByteArray>;
        var b = next(250);
        while (b != null) {
            all.add(b);
            b = ((b[5] & 4) != 0) ? null : next(250);
        }
        return all;
    }

    public function say(g as Array?, c as Boolean, a as Number?) as Void {
        var d = { "v" => 1 } as Dictionary;
        if (g != null) {
            d["g"] = g;
        }
        if (c) {
            d["c"] = [1, 1, "stars", "m", "r"];
        }
        if (a != null) {
            d["a"] = a;
        }
        if (GlowProto.isGlow(d)) {
            t.tx.onPhoneData(d);
        }
    }
}

(:test)
function testGlowAnswers(logger as Test.Logger) as Boolean {
    var s = new GlowSendTest(12, 0);
    var b = s.burst();
    Test.assertEqual(b.size(), 8);
    Test.assertEqual(glowId(b[7], 40), s.ids[7]);
    Test.assertEqual(b[7][5], 4);
    Test.assertEqual(b[0][5], 0);
    // Done for the third of eight only, with an unknown id and nonsense beside it.
    s.say([["nobody", 1, 1], 5, [s.ids[2], 1, 1], ["x"], [null, null, null], [s.ids[7], 0, 0]], true, null);
    Test.assert(s.next(250) != null); // progress, so the next burst goes at once
    Test.assertEqual(s.t.store.items().size(), 12);
    Test.assert(s.t.store.items()[2].done);
    Test.assert(!s.t.store.items()[1].done && !s.t.store.items()[7].done);
    Test.assertEqual((s.t.disk.data[GlowProto.K_FG] as Array<Number>)[2], 160); // the tail is before the first

    // No answer, or one with no progress: 2 s, doubling to 5 minutes, and one message each time. Ordinary
    // replies come all the while, and the glow ones carry an offer.
    s = new GlowSendTest(12, 0);
    s.burst();
    var wait = 2000;
    for (var i = 0; i < 12; i++) {
        if (i % 2 == 0) {
            for (var k = 0; k < 24; k++) {
                s.say(null, false, 40);
                Test.assert(s.next(250) == null); // the 6 s an answer may take
            }
        } else {
            s.say([[last(s), 0, 0]], true, null);
            s.say([[last(s), 0, 0]], true, null); // and a late one, that carries an offer too
            s.say([[s.ids[0], 0, 0]], true, 41);
        }
        var waited = 0;
        var m = null as ByteArray?;
        while (m == null && waited < 700000) {
            s.say(null, false, 42);
            m = s.next(250);
            waited += 250;
        }
        Test.assertMessage(waited > wait - 500 && waited <= wait + 750, "wait " + i + ": " + waited + " for " + wait);
        Test.assertEqual((m as ByteArray)[5], 4);
        s.t.phone.order.add(glowId(m as ByteArray, 40));
        wait = (wait * 2 > 300000) ? 300000 : wait * 2;
    }
    // Then an offer alone, or the phone coming back, ends the wait. Still one message, until something gets through.
    s.next(6250);
    s.say(null, true, null);
    var one = s.next(500);
    Test.assert(one != null);
    s.say([[glowId(one as ByteArray, 40), 1, 1]], true, null);
    Test.assertEqual(s.burst().size(), 8);
    s.next(6250);
    s.t.tx.connected = false;
    Test.assert(s.next(20000) == null);
    s.t.tx.connected = true;
    Test.assert(s.next(1500) != null);
    return true;
}

(:debug)
function last(s as GlowSendTest) as String {
    var order = s.t.phone.order;
    return (order.size() > 0) ? order[order.size() - 1] : s.ids[7];
}

(:test)
function testGlowPartsAnswered(logger as Test.Logger) as Boolean {
    var s = new GlowSendTest(0, 2);
    var b = s.burst();
    Test.assertEqual(b.size(), 3);
    Test.assertEqual(GlowProto.u16(b[2], 66), 2);
    Test.assertEqual(GlowProto.u16(b[0], 68), 3); // the parts and the length are on every part
    Test.assertEqual(GlowProto.u32(b[0], 74), 700);
    // Part 1 is missing: it goes on from there. Then the phone wants it from the start.
    s.say([[s.ids[0], 1, 0]], true, null);
    b = s.burst();
    Test.assertEqual(b.size(), 2);
    Test.assertEqual(GlowProto.u16(b[0], 66), 1);
    s.say([[s.ids[0], 0, 0]], true, null);
    Test.assert(s.next(1500) == null);
    b = s.burst();
    while (b.size() == 0) {
        b = s.burst();
    }
    // The other clip hasn't had a turn yet, so it goes first. Then this one, a part at a time until it moves.
    Test.assertEqual(glowId(b[0], 40), s.ids[1]);
    s.say([[s.ids[1], 1, 0]], true, null);
    Test.assertEqual(s.burst().size(), 2);
    s.say([[s.ids[1], 3, 1]], true, null);
    b = s.burst();
    Test.assertEqual(glowId(b[0], 40), s.ids[0]);
    Test.assertEqual(b.size(), 3);
    // A late answer about the other one frees nothing and ends nothing.
    s.say([[s.ids[1], 0, 0]], true, null);
    Test.assert(s.next(500) == null);
    Test.assertEqual(s.t.store.items().size(), 2);
    s.say([[s.ids[0], 3, 1]], true, null);
    s.next(250);
    Test.assertEqual(s.t.store.items().size(), 0);
    Test.assertEqual((s.t.disk.data[GlowProto.K_FG] as Array<Number>)[2], 166);

    // A send that fails, and one that never ends.
    s = new GlowSendTest(3, 0);
    s.t.tx.clock += 250;
    s.t.tx.takeTurns(s.t.voice, s.t.ring, false, false);
    s.t.tx.out = null;
    s.t.tx.onTxResult(s.t.tx.gen, false);
    Test.assert(!s.t.tx.isBusy());
    Test.assert(s.next(1500) == null);
    Test.assert(s.next(1000) != null);
    s = new GlowSendTest(3, 0);
    s.t.tx.clock += 250;
    s.t.tx.takeTurns(s.t.voice, s.t.ring, false, false);
    var gen = s.t.tx.gen;
    s.t.tx.out = null;
    Test.assert(s.next(4750) == null);
    Test.assert(s.t.tx.isBusy());
    Test.assert(s.next(500) == null);
    Test.assert(!s.t.tx.isBusy());
    s.t.tx.onTxResult(gen, true); // too late to count
    Test.assert(!s.t.tx.isBusy());
    Test.assert(s.next(3000) != null);
    return true;
}

(:test)
function testGlowOneClipThePhoneNeverConfirms(logger as Test.Logger) as Boolean {
    var t = new GlowBench();
    t.story(false);
    var stuck = t.store.items()[0].id();
    t.phone.never.add(stuck);
    for (var i = 0; i < 9; i++) {
        t.story(false);
    }
    t.steps(1500);
    Test.assertEqual(t.store.items().size(), 50); // the first is in the way of the tail, and all of them are done
    var log = t.disk.log;
    for (var i = 0; i < log.size(); i++) {
        var id = glowId(log[i], 40);
        var item = t.phone.items[id];
        Test.assertMessage(item != null && (item.done || id.equals(stuck)), "slab " + i);
    }
    // It went once, and its last part again, which is what the phone asked for. Then only after all the others.
    var order = t.phone.order;
    var again = -1;
    for (var i = 4; i < order.size() && again < 0; i++) {
        if (order[i].equals(stuck)) {
            again = i;
        }
    }
    Test.assertMessage(again >= log.size(), "again at " + again + " of " + order.size());
    // From then on a part now and then, and not in a hurry.
    var before = order.size();
    t.steps(4800);
    Test.assertMessage(t.phone.order.size() - before < 12, "" + (t.phone.order.size() - before));
    t.phone.never = [] as Array<String>;
    t.drain();
    t.check("in the end");
    return true;
}

(:test)
function testGlowHellos(logger as Test.Logger) as Boolean {
    var t = new GlowBench();
    t.phone.mute = true;
    t.recording = true;
    t.steps(200);
    Test.assertEqual(t.phone.hellos, 0); // not while recording
    t.recording = false;
    t.tx.connected = false;
    t.steps(1000);
    Test.assertEqual(t.phone.hellos, 0); // out of range, and none used up
    t.tx.connected = true;
    var at = [] as Array<Number>;
    for (var i = 0; i < 2000; i++) {
        var n = t.phone.hellos;
        t.step();
        if (t.phone.hellos > n) {
            at.add(i);
        }
    }
    Test.assertEqual(at.size(), 4);
    Test.assertEqual(at[1] - at[0], 120); // 30 s, 60 s and 120 s after the first
    Test.assertEqual(at[2] - at[0], 240);
    Test.assertEqual(at[3] - at[0], 480);

    // An answer is kept, for the day.
    t.phone.mute = false;
    t.reopen();
    t.steps(10);
    Test.assertEqual(t.phone.hellos, 5);
    var o = t.tx.offer() as Array<Object>;
    Test.assertEqual(o[2], "stars");
    Test.assertEqual(o[5], 20000);
    t.reopen();
    t.steps(1000);
    Test.assertEqual(t.phone.hellos, 5);
    Test.assert(t.tx.offer() != null);
    t.tx.day++;
    t.steps(10);
    Test.assertEqual(t.phone.hellos, 6);
    // The phone doesn't know its journal yet: no offer, and it asks again.
    t.phone.withOffer = false;
    t.tx.day++;
    t.steps(250);
    Test.assertEqual(t.phone.hellos, 8); // 30 s and 60 s after the first of this launch
    Test.assertEqual((t.tx.offer() as Array<Object>)[5], 20001);
    Storage.setValue(GlowProto.K_OFFER, [1, "x"]);
    Test.assert(new GlowSender(t.store).offer() == null);
    return true;
}

// ---- with the recorder ----

// The recorder's sender, to a pretend phone and on the same clock as glow's.
(:debug)
class TestVoiceAir extends VoiceTransport {
    public var clock as Number = 1000;
    public var out as ByteArray?;
    public var gen as Number = 0;

    public function initialize() { VoiceTransport.initialize(); }
    public function phoneConnected() as Boolean { return true; }
    protected function timerMs() as Number { return clock; }
    protected function transmit(message as ByteArray, pGen as Number) as Void {
        Test.assert(out == null);
        out = message.slice(0, null) as ByteArray;
        gen = pGen;
    }
}

// Both kinds, one phone.
(:debug)
class GlowAirTest {
    public var t as GlowBench;
    public var air as TestVoiceAir;
    public var order as String = "";         // v or g for every message, h for a hello, s for a status frame
    public var answerVoice as Boolean = true;
    public var stuckAck as Number?;          // the same answer every time
    public var hang as Boolean = false;      // a send of the recorder's never completes

    public function initialize(slabs as Number, windows as Number) {
        t = new GlowBench();
        t.tx.testNoHello();
        for (var i = 0; i < windows; i++) {
            t.story(false);
        }
        var chunk = new [VoiceProto.SLAB_TARGET_BYTES]b;
        for (var i = 0; i < slabs + (slabs > 0 ? 1 : 0); i++) {
            Test.assert(t.ring.appendChunk(chunk, 16, 1, 1795651200, 0, i * 2000, i == 0));
        }
        Test.assertEqual(t.ring.pendingCount(), slabs);
        air = new TestVoiceAir();
        air.resetCursor(t.ring.ackedSeq());
    }

    public function step(batchOnly as Boolean) as Void {
        t.tx.clock += 250;
        air.clock = t.tx.clock;
        t.tx.takeTurns(air, t.ring, batchOnly, false);
        var v = air.out;
        var g = t.tx.out;
        Test.assert(v == null || g == null);
        if (v != null) {
            if (hang) {
                air.out = null;
                order += "v";
                return;
            }
            air.out = null;
            var status = v[3] == 0x53;
            order += status ? "s" : "v";
            air.onTxResult(air.gen, true);
            if (!status && (v[5] & 4) != 0 && answerVoice) {
                var seq = (stuckAck != null) ? stuckAck : GlowProto.u32(v, 8);
                air.onHeard();
                air.handlePhoneData({ "a" => seq, "v" => 1 }, t.ring);
            }
        }
        if (g != null) {
            t.tx.out = null;
            order += (g[6] == 4) ? "h" : "g";
            var reply = t.phone.receive(g);
            t.tx.onTxResult(t.tx.gen, true);
            if (reply != null) {
                air.onHeard();
                t.tx.onPhoneData(reply);
            }
        }
    }

    public function steps(n as Number) as Void {
        for (var i = 0; i < n; i++) {
            step(false);
        }
    }
}

(:test)
function testGlowAndRecordingsTakeTurns(logger as Test.Logger) as Boolean {
    // Both waiting: one burst each.
    var a = new GlowAirTest(24, 3);
    a.steps(60);
    Test.assertMessage((a.order.substring(0, 24) as String).equals("vvvvvvvvgggvvvvvvvvggvvv"), a.order);
    Test.assertEqual(a.t.ring.pendingCount(), 0);
    Test.assertEqual(a.t.store.items().size(), 0);
    a.t.check("turns");

    // The phone never answers glow: the recordings still go, and the other way round.
    a = new GlowAirTest(24, 1);
    a.t.phone.mute = true;
    a.steps(200);
    Test.assertEqual(a.t.ring.pendingCount(), 0);
    a.t.phone.mute = false;
    a.steps(100);
    Test.assertEqual(a.t.store.items().size(), 0);
    a = new GlowAirTest(8, 3);
    a.answerVoice = false;
    a.steps(400);
    Test.assertEqual(a.t.store.items().size(), 0);
    Test.assertEqual(a.t.ring.pendingCount(), 8);
    // It answers the recordings with the same number again and again.
    a = new GlowAirTest(8, 3);
    a.stuckAck = 0;
    a.steps(400);
    Test.assertEqual(a.t.store.items().size(), 0);
    // A send of the recorder's that never completes.
    a = new GlowAirTest(8, 1);
    a.hang = true;
    a.steps(200);
    Test.assertEqual(a.t.store.items().size(), 0);

    // While recording, fewer than 8 slabs don't take a turn.
    a = new GlowAirTest(5, 2);
    for (var i = 0; i < 40; i++) {
        a.step(true);
    }
    Test.assert(a.order.find("v") == null);
    Test.assertEqual(a.t.store.items().size(), 0);

    // An ordinary launch with nothing waiting: the hello goes after the phone's answer to the status frame,
    // or 6 s after it.
    for (var c = 0; c < 2; c++) {
        a = new GlowAirTest(0, 0);
        a.t.reopen();
        a.air.queueStatus([0x53, 0x4C, 0x56, 0x53, 1, 0, 0, 0]b);
        a.steps(20);
        Test.assertEqual(a.order, "s");
        if (c == 0) {
            a.air.onHeard();
            a.air.handlePhoneData({ "a" => -1, "v" => 1 }, a.t.ring);
            a.steps(1);
        } else {
            a.steps(6);
        }
        Test.assertEqual(a.order, "sh");
        Test.assert(a.t.tx.offer() == null || a.t.phone.hellos == 1);
    }
    return true;
}

(:debug)
class TestSharedStore extends TestGlowStore {
    public function initialize() { TestGlowStore.initialize(null); }
}

(:test)
function testGlowSharesTheClear(logger as Test.Logger) as Boolean {
    // The ways to a clear: enough slabs, a new recording, and a write with no room. Each with something of
    // glow's in the way, and then without.
    for (var c = 0; c < 6; c++) {
        Storage.clearValues();
        Storage.setValue(GlowProto.K_OFFER, [1, 1, "stars", "m", "r", 5]);
        var ring = new TestRing(null);
        var glow = new TestSharedStore();
        ring.useGlow(glow);
        var phone = new GlowTestPhone();
        var tx = new TestGlowSender(glow);
        var chunk = new [VoiceProto.SLAB_TARGET_BYTES]b;
        var n = 0;
        while (n < ((c < 5) ? 121 : 9)) {
            Test.assert(ring.appendChunk(chunk, 16, 1, 1795651200, 0, n * 2000, n == 0));
            ring.onAckConfirmed(ring.headSeq() - 1);
            n++;
        }
        Test.assert(ring.needsCompaction() == (c < 5));
        if (c < 4 || c == 5) {
            glow.beginWindow(glow.newId(), 1795651200123l, 60);
            glow.addNote(10, glowBytes("{}"));
        }
        if (c == 0 || c == 3 || c == 5) { // waiting, and closed
            glow.endWindow(0);
        }
        if (c == 3) { // the table isn't made
            for (var i = 0; i < 40; i++) {
                glow.beginWindow(glow.newId(), 1795651200123l, 60);
                glow.addNote(10, glowBytes("{}"));
                glow.endWindow(0);
            }
            glow = new TestSharedStore();
            Test.assert(!glow.isReady());
            ring.useGlow(glow);
            tx = new TestGlowSender(glow);
        }
        if (c == 4) {
            Test.assert(ring.needsCompaction());
            ring.maybeCompactIfEmpty(0, 1, 1795651200);
            Test.assertEqual(ring.resetCount(), 1);
            Test.assert(!ring.needsCompaction());
        } else {
            Test.assert(!ring.needsCompaction()); // so ordinary slabs still go in bursts of 8
            ring.maybeCompactIfEmpty(0, 1, 1795651200);
            ring.reclaimDeliveredOnIdle(1, 1795651200);
            Test.assertEqual(ring.resetCount(), 0);
            // A write with no room: no clear, and the slab is kept to try again.
            ring.refuseSlabs = true;
            Test.assert(!ring.appendChunk(chunk, 16, 1, 1795651200, 0, n * 2000, false));
            Test.assertEqual(ring.resetCount(), 0);
            ring.refuseSlabs = false;
            Test.assert(Storage.getValue(GlowProto.K_FG) != null);
            // It is delivered, and then the clear comes.
            if (c == 1 || c == 2) {
                glow.endWindow(0);
            }
            var voice = new TestTransport();
            for (var i = 0; i < 4000 && !glow.isAtRest(); i++) {
                glow.tick(true);
                tx.clock += 250;
                tx.takeTurns(voice, ring, false, true);
                var out = tx.out;
                if (out != null) {
                    tx.out = null;
                    tx.onTxResult(tx.gen, true);
                    var r = phone.receive(out);
                    if (r != null) {
                        tx.onPhoneData(r);
                    }
                }
            }
            Test.assert(glow.isAtRest());
            Test.assertEqual(phone.items.size(), (c == 3) ? 82 : 2);
            ring.onAckConfirmed(ring.headSeq() - 1);
            ring.reclaimDeliveredOnIdle(1, 1795651200);
            Test.assertEqual(ring.resetCount(), 1);
        }
        // The offer is still there, and the next glow and recording work.
        Test.assert("stars".equals((Storage.getValue(GlowProto.K_OFFER) as Array)[2] as Object));
        Test.assertEqual(glow.sinceClear(), 0);
        Test.assertEqual(glow.room(), GlowStore.ROOM_VOICE);
        Test.assert(glow.beginWindow(glow.newId(), 1795651200123l, 60) && glow.addNote(10, glowBytes("{}")));
        glow.endWindow(0);
        glow = glowShared();
        Test.assertEqual(glow.items().size(), 2);
    }

    // Short glows over several launches come to a clear on their own.
    Storage.clearValues();
    var ring = new VoiceStorageRing();
    for (var k = 0; k < 60; k++) {
        var glow = new TestSharedStore();
        ring = new VoiceStorageRing();
        ring.useGlow(glow);
        Test.assertEqual(ring.needsCompaction(), false);
        glow.beginWindow(glow.newId(), 1795651200123l, 60);
        glow.addNote(10, glowBytes("{}"));
        glow.endWindow(0);
        for (var i = 0; i < glow.items().size(); i++) {
            glow.items()[i].done = true;
        }
        glow.onDone();
        Test.assertEqual(ring.needsCompaction(), k == 59);
    }
    ring.maybeCompactIfEmpty(0, 0, 0);
    Test.assertEqual(ring.resetCount(), 1);
    Test.assert(!ring.needsCompaction());
    return true;
}

// ---- in the background ----

(:debug)
class TestGlowBg extends GlowBg {
    public function initialize() { GlowBg.initialize(); }
    protected function write(value as Array<Number>) as Boolean { return false; }
}

(:debug)
class TestBgWake extends VoiceBgService {
    public var phone as GlowTestPhone;
    public var got as Array<Number>;        // ordinary slabs, in the order they came
    public var acked as Number = -1;
    public var reply as Object?;            // what wakes it next
    public var left as Boolean = false;
    public var told as Object?;
    public var refuse as Boolean = false;
    public var clockStopped as Boolean = false;
    public var epoch as Number = 1795660000;
    public var killAfter as Number = 1000;  // messages in one wake
    public var glowSent as Number = 0;
    public var voiceSent as Number = 0;
    private var _dead as Boolean = false;

    public function initialize(pPhone as GlowTestPhone, pGot as Array<Number>) {
        VoiceBgService.initialize();
        phone = pPhone;
        got = pGot;
    }

    protected function phoneConnected() as Boolean { return true; }
    protected function nowEpoch() as Number { return epoch; }
    protected function stopClock() as Void { clockStopped = true; }
    protected function leave(payload as Application.PersistableType) as Void {
        left = true;
        told = payload;
    }
    protected function openGlow() as GlowBg { return refuse ? new TestGlowBg() : new GlowBg(); }
    protected function transmit(b as ByteArray, gen as Number) as Void {
        if (_dead) {
            return;
        }
        var m = b.slice(0, null) as ByteArray;
        if (glowSent + voiceSent >= killAfter) {
            _dead = true; // ended by the watch: nothing more runs
            return;
        }
        Test.assertEqual(m[5] & 16, 16);
        if (m[2] == 0x47) {
            glowSent++;
            var r = phone.receive(m);
            if (r != null) {
                reply = r;
            }
        } else {
            voiceSent++;
            var seq = GlowProto.u32(m, 8);
            got.add(seq);
            if (seq == acked + 1) {
                acked = seq;
            }
            if ((m[5] & 4) != 0) {
                reply = { "a" => acked, "v" => 1 };
            }
        }
        onTxResult(gen, true);
    }
}

// Wakes it on the clock, and by every answer, until nothing is left or it has had so many on the clock.
(:debug)
class GlowBgTest {
    public var phone as GlowTestPhone;
    public var got as Array<Number>;
    public var acked as Number = -1;
    public var onClock as Number = 0;
    public var onClockGlow as Number = 0;
    public var epoch as Number = 1795660000;
    public var stopped as Boolean = false;
    public var refuse as Boolean = false;
    public var wakes as Number = 0;

    public function initialize() {
        phone = new GlowTestPhone();
        got = [] as Array<Number>;
    }

    public function wake(data as Object?, killAfter as Number) as TestBgWake {
        var w = new TestBgWake(phone, got);
        w.acked = acked;
        w.epoch = epoch;
        w.killAfter = killAfter;
        w.refuse = refuse;
        if (data == null) {
            onClock++;
            w.onTemporalEvent();
            if (w.glowSent > 0) {
                onClockGlow++;
            }
        } else {
            w.onPhoneData(data);
        }
        wakes++;
        acked = w.acked;
        stopped = w.clockStopped;
        return w;
    }

    public function run(most as Number, killEvery as Number) as Void {
        for (var n = 0; n < most && !stopped; n++) {
            var data = null as Object?;
            do {
                var w = wake(data, (killEvery > 0 && wakes % killEvery == 1) ? 3 : 1000);
                data = w.reply;
                epoch += 4;
            } while (data != null && !stopped && wakes < 2000);
            epoch += 300;
        }
    }
}

(:debug)
function glowShared() as TestSharedStore {
    var glow = new TestSharedStore();
    for (var i = 0; i < 20 && !glow.isReady(); i++) {
        glow.tick(true);
    }
    return glow;
}

(:debug)
function glowBgStart(slabs as Number, windows as Number) as TestSharedStore {
    Storage.clearValues();
    var glow = new TestSharedStore();
    for (var i = 0; i < windows; i++) {
        glow.beginWindow(glow.newId(), 1795651200123l, 60);
        glow.beginClip(0, false, false);
        for (var k = 0; k < 5; k++) {
            glow.append(glow.newId().addAll(glow.newId()).addAll(glow.newId()), 100 * k + 100);
        }
        glow.closeClip(600);
        glow.addNote(700, glowBytes("{\"n\":1}"));
        glow.addNote(800, glowBytes("{\"n\":2}"));
        glow.endWindow(0);
    }
    for (var i = 0; i < slabs; i++) {
        testPutSlab(i, 1);
    }
    VoiceProto.writeIntArray(VoiceProto.K_FG_META, [slabs, -1, 0, 0, 1, 1795651200, 1795651200] as Array<Number>);
    return glow;
}

(:debug)
function glowAllInOrder(got as Array<Number>, n as Number) as Boolean {
    var want = 0;
    for (var i = 0; i < got.size(); i++) {
        if (got[i] == want) {
            want++;
        } else if (got[i] > want) {
            return false;
        }
    }
    return want == n;
}

(:test)
function testGlowInTheBackground(logger as Test.Logger) as Boolean {
    // Both kinds, all of it, with wakes ended half way and without.
    for (var c = 0; c < 3; c++) {
        glowBgStart(60, 4);
        var b = new GlowBgTest();
        b.phone.loseReplyEvery = (c == 2) ? 3 : 0;
        b.run(60, (c == 1) ? 3 : 0);
        Test.assertMessage(b.stopped, "case " + c);
        Test.assertMessage(glowAllInOrder(b.got, 60), "order " + c);
        Test.assertEqual(b.phone.items.size(), 16);
        var ids = b.phone.items.keys();
        for (var i = 0; i < ids.size(); i++) {
            Test.assert((b.phone.items[ids[i]] as GlowTestItem).done);
        }
        if (c == 0) {
            Test.assertEqual(b.onClock, 1); // each answer starts the next wake
        }
        // The app opens, and has nothing to send again.
        var glow = glowShared();
        Test.assert(glow.isAtRest());
    }

    // The phone answers recordings and never glow.
    glowBgStart(100, 2);
    var b = new GlowBgTest();
    b.phone.mute = true;
    for (var n = 0; n < 20 && b.acked < 99; n++) {
        b.run(1, 0);
    }
    Test.assertEqual(b.acked, 99);
    Test.assertMessage(b.onClockGlow <= 2, "on the clock " + b.onClockGlow);
    Test.assert(b.onClock <= 4);
    Test.assert(!b.stopped); // glow still waits, so the clock goes on
    Test.assertEqual((Storage.getValue(VoiceProto.K_BG_META) as Array<Number>)[0], 99);
    b.run(6, 0);
    Test.assertEqual(b.got.size(), 100); // and no recording goes twice
    b.phone.mute = false;
    b.run(10, 0);
    Test.assert(b.stopped && glowShared().isAtRest());

    // A glow that was cut off can't go from here. It holds up nothing, and with nothing else the clock stops.
    glowBgStart(30, 0);
    var glow = glowShared();
    glow.beginWindow(glow.newId(), 1795651200123l, 60);
    glow.beginClip(0, false, false);
    for (var k = 0; k < 4; k++) {
        glow.append(new [40]b, 100 * k);
    }
    Storage.setValue(GlowProto.K_FG, [(Storage.getValue(GlowProto.K_FG) as Array<Number>)[0], 160, 160, 0]);
    b = new GlowBgTest();
    b.run(5, 0);
    Test.assert(b.stopped && b.acked == 29);
    Test.assertEqual(b.phone.items.size(), 0);
    glow = glowShared();
    Test.assertEqual(glow.items().size(), 2); // the clip, and an end for its window

    // The turn can't be saved: glow stays, and the recordings go.
    glowBgStart(30, 3);
    b = new GlowBgTest();
    b.refuse = true;
    b.run(4, 0);
    Test.assertEqual(b.acked, 29);
    Test.assertEqual(b.phone.items.size(), 0);
    b.refuse = false;
    b.run(10, 0);
    Test.assert(b.stopped && glowShared().isAtRest());

    // What the phone says with an answer about recordings gets to the app when that wake sends glow, too.
    glowBgStart(30, 2);
    b = new GlowBgTest();
    var told = b.wake(b.wake(b.wake(null, 1000).reply, 1000).reply, 1000);
    Test.assert(told.glowSent > 0 && (told.told as Dictionary).hasKey("t"));

    // An open glow: the wake leaves at once. An old mark, or a clock set back, doesn't stop it.
    glowBgStart(5, 1);
    var fg = Storage.getValue(GlowProto.K_FG) as Array<Number>;
    b = new GlowBgTest();
    Storage.setValue(GlowProto.K_FG, [fg[0], fg[1], fg[2], b.epoch - 20]);
    var w = b.wake(null, 1000);
    Test.assert(w.left && !w.clockStopped && w.glowSent + w.voiceSent == 0);
    Storage.setValue(GlowProto.K_FG, [fg[0], fg[1], fg[2], b.epoch - 301]);
    Test.assert(b.wake(null, 1000).glowSent > 0);
    Storage.setValue(GlowProto.K_FG, [fg[0], fg[1], fg[2], b.epoch + 5000]);
    Test.assert(b.wake(null, 1000).voiceSent == 5); // the other kind's turn
    return true;
}

(:test)
function testGlowRepliesNeverMoveTheRecorder(logger as Test.Logger) as Boolean {
    var replies = [{ "g" => [["x", 0, 0]], "v" => 1 }, { "c" => [1, 1, "stars", "m", "r"], "v" => 1 },
        { "w" => ["r", 0, 1, []], "v" => 1 }, { "v" => 1 }];
    for (var c = 0; c < 4; c++) {
        glowBgStart(60, 0);
        var b = new GlowBgTest();
        // An ordinary wake whose answer is lost, and then one of these moments later.
        b.wake(null, 1000);
        Test.assertEqual(b.got.size(), 24);
        b.acked = -1;
        b.epoch += 5;
        b.wake(replies[c], 1000);
        Test.assertEqual(b.got[24], 0);
        b.run(20, 0);
        Test.assert(glowAllInOrder(b.got, 60));
    }

    // Where the background had got to in a clip counts for that clip alone.
    var glow = glowBgStart(0, 1);
    var b = new GlowBgTest();
    b.wake({ "g" => [[glow.items()[0].id(), 2, 0]], "v" => 1 }, 0);
    b.wake({ "g" => [[glow.items()[0].id(), 3, 1]], "v" => 1 }, 0);
    var bg = Storage.getValue(GlowProto.K_BG) as Array<Number>;
    Test.assertEqual(bg[1], 163);
    Test.assertEqual(bg[2], 0);
    glow = glowBgStart(0, 2);
    b = new GlowBgTest();
    var w = b.wake(null, 2); // two parts of three, and no answer wanted yet
    Test.assertEqual(w.glowSent, 2);
    var id = glow.items()[0].id();
    b.wake({ "g" => [[id, 2, 0]], "v" => 1 }, 0);
    Test.assertEqual((Storage.getValue(GlowProto.K_BG) as Array<Number>)[2], 2);
    glow = glowShared();
    for (var i = 0; i < 4; i++) {
        glow.items()[i].done = true;
    }
    glow.onDone();
    b = new GlowBgTest();
    b.phone.keep = true;
    b.wake(null, 1000);
    Test.assertEqual(glowId(b.phone.messages[0], 24), glowId(glow.items()[0].window, 24));
    Test.assertEqual(GlowProto.u16(b.phone.messages[0], 66), 0);
    return true;
}

(:test)
function testGlowWakesTheBackgroundWhenTheAppCloses(logger as Test.Logger) as Boolean {
    Storage.clearValues();
    Background.deleteTemporalEvent();
    var ctrl = new VoiceController(VoiceProto.LAUNCH_OK);
    ctrl.testStopTimer();
    ctrl.shutdown();
    Test.assert(Background.getTemporalEventRegisteredTime() == null);
    var glow = glowShared();
    glow.beginWindow(glow.newId(), 1795651200123l, 60);
    glow.addNote(10, glowBytes("{}"));
    glow.endWindow(0);
    ctrl = new VoiceController(VoiceProto.LAUNCH_OK);
    ctrl.testStopTimer();
    ctrl.shutdown();
    Test.assert(Background.getTemporalEventRegisteredTime() != null);
    Background.deleteTemporalEvent();
    return true;
}

(:debug)
class CountingGlowBg extends GlowBg {
    public var reads as Number = 0;
    public var tailReads as Number = 0;
    public var watchKey as Number = -1;

    public function initialize() { GlowBg.initialize(); }

    protected function readSlot(key as Number) as Object? {
        reads++;
        if (key == watchKey) {
            tailReads++;
        }
        return GlowBg.readSlot(key);
    }
}

(:test)
function testGlowBgReadReductionAndCorruptTail(logger as Test.Logger) as Boolean {
    // 1. 1-part burst: onStanding(done=1 on note 0) -> hasAny() -> prepare() reads note 1's _tail slot ONCE!
    Storage.clearValues();
    var store = new TestGlowStore(null);
    store.slab = 8192;
    for (var r = 0; r < 20 && !store.isReady(); r++) { store.tick(true); }
    store.beginWindow(store.newId(), 1795651200123l, 60);
    store.addNote(100, glowBytes("{\"text\":\"a\"}"));
    store.addNote(200, glowBytes("{\"text\":\"b\"}"));
    store.addNote(300, glowBytes("{\"text\":\"c\"}"));
    store.endWindow(300);
    var id0 = store.items()[0].id();
    var tail1Key = GlowProto.key(store.items()[1].base);

    var bg1 = new CountingGlowBg();
    bg1.watchKey = tail1Key;
    bg1.onStanding({ "g" => [[id0, 1, 1]], "v" => 1 });
    Test.assert(bg1.hasAny());
    Test.assert(bg1.prepare());
    Test.assertEqual(bg1.tailReads, 1); // zero duplicate read of surviving _tail across onStanding -> hasAny -> prepare!
    var sent1 = 0;
    while (bg1.hasNext()) {
        Test.assert(bg1.message(!bg1.hasMore()) != null);
        bg1.onSent();
        sent1++;
    }
    Test.assertEqual(sent1, 3); // note b, note c, end record

    // Calling prepare() a second time after the 1-part burst (before _tail advances) MUST still
    // measure note b from cached _tailHdr (reading part/parts/length from _tailHdr, not 0/0/0)
    // without re-reading _tail from Storage!
    var readsAfterFirst = bg1.tailReads;
    Test.assert(bg1.prepare());
    Test.assertEqual(bg1.tailReads, readsAfterFirst);
    var sent1Again = 0;
    while (bg1.hasNext()) {
        Test.assert(bg1.message(!bg1.hasMore()) != null);
        bg1.onSent();
        sent1Again++;
    }
    Test.assertEqual(sent1Again, 3);

    // 2. 22-part clip: onStanding(partial next=8, done=0) -> hasAny() -> prepare() reads _tail slot ONCE!
    Storage.clearValues();
    var store2 = new TestGlowStore(null);
    store2.slab = 8192;
    for (var r2 = 0; r2 < 20 && !store2.isReady(); r2++) { store2.tick(true); }
    store2.beginWindow(store2.newId(), 1795651200123l, 60);
    store2.beginClip(0, false, false);
    var c2k = new [2048]b;
    for (var s = 0; s < 22; s++) {
        for (var k = 0; k < 4; k++) { store2.append(c2k, (s * 4 + k + 1) * 500); }
    }
    store2.closeClip(50000);
    store2.endWindow(50000);
    var clipId = store2.items()[0].id();
    var clipTailKey = GlowProto.key(store2.items()[0].base);

    var bg2 = new CountingGlowBg();
    bg2.watchKey = clipTailKey;
    bg2.onStanding({ "g" => [[clipId, 8, 0]], "v" => 1 });
    Test.assert(bg2.hasAny());
    Test.assert(bg2.prepare());
    Test.assertEqual(bg2.tailReads, 1); // _tail read once, not 3 times!
    var m8 = bg2.message(false);
    Test.assert(m8 != null);
    Test.assertEqual(GlowProto.u16(m8 as ByteArray, 66), 8);

    // 3. Negative twin: stray closing slab (part > 0, parts != 0) at _tail -> hasAny()==true, prepare()==false!
    var tailSeq = store2.items()[0].base;
    var closingSeq = store2.items()[0].to - 1;
    var stray = Storage.getValue(GlowProto.key(closingSeq)) as ByteArray;
    Test.assert(GlowProto.u16(stray, 66) > 0 && GlowProto.u16(stray, 68) != 0);
    stray[7] = GlowProto.lap(tailSeq);
    Storage.setValue(GlowProto.key(tailSeq), stray);
    var bgBad = new CountingGlowBg();
    Test.assert(bgBad.hasAny());
    Test.assert(!bgBad.prepare()); // MUST reject stray part > 0 slab, never emit parts=1!

    Storage.clearValues();
    logger.debug("GlowBg read reduction & stray part>0 negative twin verified");
    return true;
}

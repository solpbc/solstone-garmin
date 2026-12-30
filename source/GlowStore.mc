// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Toybox.Application.Storage;
import Toybox.Cryptography;
import Toybox.Lang;
import Toybox.StringUtil;
import Toybox.System;
import Toybox.Time;

// One stretch of voice, one note or one end record that waits for the phone.
class GlowItem {
    public var window as ByteArray;    // a header of its window
    public var kind as Number;
    public var place as Number;
    public var at as Number;
    public var continues as Boolean;
    public var parts as Number = 1;
    public var length as Number = 0;
    public var base as Number;         // where part 0 is, or was
    public var from as Number;         // the slots it holds
    public var to as Number;
    public var closed as Boolean = false;
    public var held as Boolean = false; // beside a slot that can't be read: what it says may not be all
    public var done as Boolean = false;
    public var sent as Boolean = false;
    public var next as Number = 0;     // the part the phone wants
    public var tries as Number = 0;    // bursts that got it nowhere
    private var _id as String?;

    public function initialize(slab as ByteArray, pKind as Number, pPlace as Number, seq as Number) {
        window = slab.slice(0, GlowProto.HDR_SIZE) as ByteArray;
        kind = pKind;
        place = pPlace;
        at = GlowProto.u32(slab, 70);
        continues = (slab[5] & GlowProto.FLAG_CONTINUES) != 0;
        base = seq;
        from = seq;
        to = seq + 1;
    }

    public function id() as String {
        var id = _id;
        if (id == null) {
            id = GlowProto.idOf(GlowProto.idPrefix(window), window, place);
            _id = id;
        }
        return id;
    }
}

// Makes the messages a window is stored as.
module GlowMake {
    // Everything but the parts, the length and the payload, in a copy of a header of the same window.
    function header(
        window as ByteArray, kind as Number, place as Number, part as Number, at as Number, continues as Boolean
    ) as ByteArray {
        var b = window.slice(0, GlowProto.HDR_SIZE) as ByteArray;
        b[5] = continues ? GlowProto.FLAG_CONTINUES : 0;
        b[6] = kind;
        b[7] = 0;
        for (var i = 0; i < 14; i++) {
            b[40 + i] = b[24 + i];
        }
        GlowProto.put16(b, 54, GlowProto.u16(b, 38) ^ place);
        GlowProto.put16(b, 66, part);
        GlowProto.put16(b, 68, 0);
        GlowProto.put32(b, 70, at);
        GlowProto.put32(b, 74, 0);
        return b;
    }

    function seal(b as ByteArray) as Void {
        var len = b.size() - GlowProto.HDR_SIZE;
        GlowProto.put16(b, 78, len);
        GlowProto.put16(b, 80, VoiceProto.fastTag16(b, GlowProto.HDR_SIZE, len));
    }

    // Items 1 to last, in the order they happened. The same bytes whenever it is made.
    function endRecord(window as ByteArray, last as Number, until as Number) as ByteArray {
        var prefix = GlowProto.idPrefix(window);
        var text = "{\"items\":[";
        for (var i = 1; i <= last; i++) {
            text += ((i > 1) ? ",\"" : "\"") + GlowProto.idOf(prefix, window, i) + "\"";
        }
        text += "],\"duration\":" + until + "}";
        var b = header(window, GlowProto.KIND_END, last + 1, 0, until, false);
        b.addAll(StringUtil.convertEncodedString(text, {
            :fromRepresentation => StringUtil.REPRESENTATION_STRING_PLAIN_TEXT,
            :toRepresentation => StringUtil.REPRESENTATION_BYTE_ARRAY,
            :encoding => StringUtil.CHAR_ENCODING_UTF8
        }) as ByteArray);
        GlowProto.put16(b, 68, 1);
        seal(b);
        return b;
    }
}

// The watch's only copy of a glow, until the phone has it. Foreground only.
//
// The slots are the truth: they are written in order, each says which lap of the ring it belongs to, and the
// run ends where the lap isn't the expected one. A slot is written over only once the saved tail is past it.
class GlowStore {
    enum Room {
        ROOM_NOT_READY,
        ROOM_NONE,
        ROOM_NOTE,
        ROOM_VOICE
    }

    public static const MAX_ITEMS as Number = 100; // in one window
    private const KEPT as Number = 6;        // for closing: the last voice, four notes that waited for it, the end record
    private const TAIL as Number = 3;        // slabs for what still comes in once voice has to end
    private const MINUTE as Number = 24;     // slabs of voice
    private const RETRY_MS as Number = 5000;
    private const SLICE as Number = 192;     // what one call may cost, for the step limit: 24 slabs, or every slot when empty
    private const SLAB_COST as Number = 8;
    private const NONE as Number = -1;
    private const DAMAGED as Number = -2;
    private const UNKNOWN as Number = -3;

    private var _numbering as Number = 0;
    private var _start as Number = 0;
    private var _tail as Number = 0;         // the oldest slab the phone hasn't confirmed
    private var _savedTail as Number = 0;
    private var _end as Number = 0;          // one past the newest slab stored
    private var _items as Array<GlowItem>;
    private var _owed as Array<ByteArray>;   // slabs Storage refused, oldest first; nothing later goes before them
    private var _triedMs as Number;
    public var inUse as Boolean = false; // a glow is open, so the slots aren't read through again

    // Launch
    private var _ready as Boolean = false;
    private var _held as Boolean = false;    // the start of the run can't be read: nothing is decided until it can
    private var _cost as Number = 0;
    private var _laps as Array<Number>?;     // while the run is being looked for
    private var _gap as Number = 0;          // damaged slabs since the last whole one
    private var _unknown as Number = 0;      // slots whose read throws, since then
    private var _unknownAll as Array<Number>;
    private var _last as GlowItem?;          // the newest item, delivered or not
    private var _endKnown as Boolean = true; // false while the newest slab isn't

    // The open window and clip
    private var _window as ByteArray?;
    private var _place as Number = 0;
    private var _until as Number = 0;
    private var _clip as Boolean = false;
    private var _clipAt as Number = 0;
    private var _clipContinues as Boolean = false;
    private var _part as Number = 0;
    private var _chunks as Array<ByteArray>;
    private var _bytes as Number = 0;
    private var _chunkAt as Number = 0;
    private var _full as Boolean = false;    // the clip has to be closed

    public function initialize() {
        _items = [] as Array<GlowItem>;
        _owed = [] as Array<ByteArray>;
        _chunks = [] as Array<ByteArray>;
        _unknownAll = [] as Array<Number>;
        _triedMs = nowMs() - RETRY_MS;
        restart();
        launch();
    }

    // Every read and write goes through these, so a test can make them fail.
    protected function readValue(key as Number) as Object? {
        return Storage.getValue(key);
    }

    protected function writeValue(key as Number, value as Storage.ValueType) as Void {
        Storage.setValue(key, value);
    }

    protected function nowMs() as Number { return System.getTimer(); }

    protected function random(size as Number) as ByteArray {
        return Cryptography.randomBytes(size);
    }

    // Small ones let a test fill every slot.
    protected function slabBytes() as Number { return VoiceProto.SLAB_TARGET_BYTES; }

    // ---- launch ----

    private function restart() as Void {
        _ready = false;
        _held = false;
        _items = [] as Array<GlowItem>;
        _unknownAll = [] as Array<Number>;
        _gap = 0;
        _unknown = 0;
        _last = null;
        _endKnown = true;
        _laps = null;
        var fg = null as Array<Number>?;
        try {
            fg = VoiceProto.asIntArray(readValue(GlowProto.K_FG), 4);
        } catch (_) {}
        if (fg != null && fg[1] >= 0 && fg[2] >= fg[1]) {
            _numbering = fg[0];
            _start = fg[1];
            _tail = fg[2];
            _savedTail = fg[2];
            _end = fg[2];
            if (!tailFits()) {
                _laps = [] as Array<Number>;
            } else {
                if (fg[3] != 0) {
                    save();
                }
                lookBack();
            }
        } else {
            _laps = [] as Array<Number>;
        }
    }

    // What a slot holds: its lap, NONE, DAMAGED or UNKNOWN.
    private function look(slot as Number) as Number {
        try {
            var v = readValue(GlowProto.FIRST_KEY + slot);
            _cost++;
            if (v == null) {
                return NONE;
            }
            _cost += SLAB_COST;
            if (v instanceof ByteArray && GlowProto.isWhole(v as ByteArray)) {
                return (v as ByteArray)[7] & 0xFF;
            }
            return DAMAGED;
        } catch (_) {}
        return UNKNOWN;
    }

    // False when the saved tail can't be the start of the run any more.
    private function tailFits() as Boolean {
        var here = look(_tail % GlowProto.SLOTS);
        if (here >= 0) {
            return here == GlowProto.lap(_tail) || here == ((GlowProto.lap(_tail) + 0xFF) & 0xFF);
        }
        if (here != NONE || _tail == _start) {
            return true;
        }
        var before = look((_tail - 1) % GlowProto.SLOTS);
        return before == DAMAGED || before == UNKNOWN || before == GlowProto.lap(_tail - 1);
    }

    // The slab before the tail belongs to the last item freed. It says where its window had got to.
    private function lookBack() as Void {
        if (_tail == _start) {
            return;
        }
        try {
            var v = readValue(GlowProto.key(_tail - 1));
            if (v instanceof ByteArray && GlowProto.isWhole(v as ByteArray)) {
                var slab = v as ByteArray;
                var item = new GlowItem(slab, slab[6], GlowProto.place(slab), _tail - 1);
                item.length = GlowProto.u32(slab, 74);
                item.closed = true;
                _last = item;
            }
        } catch (_) {
            _endKnown = false; // unless something newer is found
        }
    }

    // A slice of the way to a table of what waits. True once it is made.
    private function launch() as Boolean {
        _cost = 0;
        while (_cost < SLICE && !_ready && !_held) {
            var laps = _laps;
            if (laps != null) {
                if (laps.size() < GlowProto.SLOTS) {
                    laps.add(look(laps.size()));
                } else {
                    findRun(laps);
                    _laps = null;
                    _cost += SLAB_COST;
                }
            } else {
                walk();
            }
        }
        return _ready;
    }

    // Without a usable key: the newest slab by its lap, and back from it as far as the run holds. A slot that
    // can't be read just before that may hold more of it, and a tail saved past it would give it up.
    private function findRun(laps as Array<Number>) as Void {
        _numbering = GlowProto.u32(random(4), 0);
        var newest = -1;
        var unread = laps.indexOf(UNKNOWN) >= 0;
        for (var i = 0; i < GlowProto.SLOTS; i++) {
            if (laps[i] >= 0 && laps.indexOf((laps[i] + 1) & 0xFF) < 0) {
                newest = i;
            }
        }
        if (newest < 0) {
            _start = GlowProto.SLOTS;
        } else {
            var seq = (laps[newest] + 256) * GlowProto.SLOTS + newest;
            _start = seq;
            unread = false;
            for (var back = 1; back < GlowProto.SLOTS; back++) {
                var it = laps[(seq - back) % GlowProto.SLOTS];
                if (it == GlowProto.lap(seq - back)) {
                    _start = seq - back;
                    unread = false;
                } else if (it == UNKNOWN) {
                    unread = true;
                } else if (it != DAMAGED) {
                    break;
                }
            }
        }
        if (unread) {
            _held = true;
            _triedMs = nowMs();
            return;
        }
        _tail = _start;
        _end = _start;
        _savedTail = -1; // nothing has room until this numbering is saved
        save();
    }

    // Looks at the slab at _end, and adds it to the table if it belongs to the run.
    private function walk() as Void {
        _cost += SLAB_COST;
        if (_end >= _tail + GlowProto.SLOTS) {
            finishWalk();
            return;
        }
        try {
            var v = readValue(GlowProto.key(_end));
            if (v == null) {
                finishWalk();
                return;
            }
            if (v instanceof ByteArray && GlowProto.isWhole(v as ByteArray)) {
                var slab = v as ByteArray;
                if ((slab[7] & 0xFF) != GlowProto.lap(_end)) {
                    finishWalk();
                    return;
                }
                fill(slab);
                take(slab, _end);
                _endKnown = true;
            } else {
                _gap++;
            }
        } catch (_) {
            _unknown++;
            _unknownAll.add(_end);
        }
        _end++;
    }

    // One stored slab, in order. The same for a slab just written and for one found at launch.
    private function take(slab as ByteArray, seq as Number) as Void {
        var place = GlowProto.place(slab);
        var part = GlowProto.u16(slab, 66);
        var item = _last;
        if (item == null || item.closed || item.place != place || !GlowProto.sameWindow(item.window, slab)) {
            if (item != null) {
                item.closed = true; // cut off, and what it holds is all there is
            }
            item = new GlowItem(slab, slab[6], place, seq);
            item.base = seq - part;
            _items.add(item);
            _last = item;
        }
        item.to = seq + 1;
        item.length = GlowProto.u32(slab, 74);
        item.parts = part + 1;
        if (GlowProto.u16(slab, 68) != 0) {
            item.closed = true;
        }
    }

    // Damaged slabs, or ones that can't be read, came before this one. It and the last whole one before them
    // say what is missing. Slabs of a clip go as empty parts, and anything else as an empty note.
    private function fill(slab as ByteArray) as Void {
        var missing = _gap + _unknown;
        if (missing == 0) {
            return;
        }
        var held = _unknown > 0;
        _gap = 0;
        _unknown = 0;
        var part = GlowProto.u16(slab, 66);
        var place = GlowProto.place(slab);
        var seq = _end - missing;
        var before = _last;
        var same = before != null && GlowProto.sameWindow(before.window, slab);
        if (before != null && !before.closed) {
            if (same && before.place == place) {
                before.held = before.held || held;
                return;
            }
            cut(before, held);
            seq++;
        }
        var until = _end - part; // where its own item starts
        if (before != null && !same && before.kind != GlowProto.KIND_END && seq < until - (place - 1)) {
            seq = lost(before.window, GlowProto.KIND_END, before.place + 1, seq, until - (place - 1), held, before.at + before.length);
        }
        var p = (before != null && same) ? before.place + 1 : 1;
        if (p < place - (until - seq)) {
            p = place - (until - seq); // the ones before these were freed long ago
        }
        for (; p < place && seq < until; p++) {
            seq = lost(slab, GlowProto.KIND_NOTE, p, seq, (p == place - 1) ? until : seq + 1, held, GlowProto.u32(slab, 70));
        }
        if (part > 0) {
            var item = new GlowItem(slab, slab[6], place, until);
            item.from = seq;
            item.held = held;
            _items.add(item);
            _last = item;
        }
    }

    // A clip whose closing slab is gone: an empty part tells the phone that more was there.
    private function cut(item as GlowItem, held as Boolean) as Void {
        item.parts++;
        item.to++;
        item.closed = true;
        item.held = item.held || held;
    }

    private function lost(
        window as ByteArray, kind as Number, place as Number, seq as Number, to as Number, held as Boolean, at as Number
    ) as Number {
        var item = new GlowItem(window, kind, place, seq);
        item.at = at;
        item.continues = false;
        item.to = to;
        item.closed = true;
        item.held = held;
        _items.add(item);
        _last = item;
        return to;
    }

    private function finishWalk() as Void {
        var last = _last;
        if (_unknown > 0) {
            _endKnown = false; // nothing past them says whether they are in the run
        }
        if (last != null) {
            if (!_endKnown) {
                last.held = !last.closed;
            } else if (_gap > 0) {
                if (!last.closed) {
                    cut(last, false);
                    last.to = _end;
                } else if (last.kind != GlowProto.KIND_END) {
                    lost(last.window, GlowProto.KIND_NOTE, last.place + 1, _end - _gap, _end, false, last.at + last.length);
                }
            }
            if (_endKnown) {
                last.closed = true;
            }
        }
        _gap = 0;
        _unknown = 0;
        _ready = true;
        last = _last;
        if (_endKnown && last != null && last.kind != GlowProto.KIND_END) {
            store(GlowMake.endRecord(last.window, last.place, last.at + last.length));
        }
        syncBackground();
        advance();
    }

    // ---- once a tick ----

    // What was put off: the table, slabs Storage refused, and the tail.
    public function tick(force as Boolean) as Void {
        if (!_ready) {
            if (_held) {
                if (!force && nowMs() - _triedMs < RETRY_MS) {
                    return;
                }
                restart();
            }
            launch();
            return;
        }
        if (_owed.size() == 0 && _tail == _savedTail && _unknownAll.size() == 0 && _endKnown) {
            return;
        }
        var now = nowMs();
        if (!force && now - _triedMs < RETRY_MS) {
            return;
        }
        _triedMs = now;
        if (_tail != _savedTail) {
            save(); // first, because it makes room
        }
        while (_owed.size() > 0 && write(_owed[0])) {
            _owed = _owed.slice(1, null);
        }
        if (!inUse && _window == null && _owed.size() == 0 && (_unknownAll.size() > 0 || !_endKnown)) {
            for (var i = 0; i < _unknownAll.size(); i++) {
                if (look(_unknownAll[i] % GlowProto.SLOTS) != UNKNOWN) {
                    restart(); // it reads again, so look at all of it once more
                    return;
                }
            }
            if (_unknownAll.size() == 0) {
                restart();
            }
        }
    }

    private function save() as Void {
        var fg = [_numbering, _start, _tail, (_window != null) ? Time.now().value() : 0] as Array<Number>;
        try {
            writeValue(GlowProto.K_FG, fg as Storage.ValueType);
            _savedTail = _tail;
        } catch (_) {}
    }

    // ---- what waits ----

    public function isReady() as Boolean { return _ready; }
    public function items() as Array<GlowItem> { return _items; }

    // Slabs written since the last clear, over any number of launches.
    public function sinceClear() as Number { return _end - _start; }

    public function isWaiting() as Boolean { return !_ready || _items.size() > 0 || _owed.size() > 0; }

    // Nothing here would be lost if Storage were cleared.
    public function isAtRest() as Boolean {
        return !isWaiting() && _endKnown && _unknownAll.size() == 0 && _window == null;
    }

    // Storage was cleared: every slot is empty.
    public function onCleared() as Void {
        _numbering = GlowProto.u32(random(4), 0);
        _start = GlowProto.SLOTS;
        _tail = _start;
        _end = _start;
        _savedTail = -1;
        _last = null;
        save();
    }

    // Null when the slot can't be read just now. A damaged slab goes as an empty part, or is made again.
    public function message(item as GlowItem, part as Number, flags as Number) as ByteArray? {
        var seq = item.base + part;
        var b = null as ByteArray?;
        if (seq >= item.from && seq < item.to) {
            try {
                var v = readValue(GlowProto.key(seq));
                if (v instanceof ByteArray && GlowProto.isWhole(v as ByteArray) && GlowProto.place(v as ByteArray) == item.place &&
                    GlowProto.sameWindow(v as ByteArray, item.window)) {
                    b = v as ByteArray;
                }
            } catch (_) {
                item.held = true;
                _unknownAll.add(seq);
                return null;
            }
        }
        if (b == null && item.kind == GlowProto.KIND_END) {
            b = GlowMake.endRecord(item.window, item.place - 1, item.at);
        } else if (b == null) {
            b = GlowMake.header(item.window, item.kind, item.place, part, item.at, item.continues);
            GlowMake.seal(b);
        }
        GlowProto.finish(b, item.parts, item.length, flags);
        return b;
    }

    // The phone has the ones marked done.
    public function onDone() as Void { advance(); }

    // The background's word for what was confirmed while the app was closed, or just before it opened.
    public function syncBackground() as Void {
        var bg = null as Array<Number>?;
        try {
            bg = VoiceProto.asIntArray(readValue(GlowProto.K_BG), 6);
        } catch (_) {}
        if (_ready && bg != null && bg[0] == _numbering && bg[1] > _tail && bg[1] <= _end) {
            for (var i = 0; i < _items.size() && _items[i].to <= bg[1]; i++) {
                _items[i].done = true;
            }
            advance();
        }
    }

    // Moves the tail over what is done, in order.
    private function advance() as Void {
        var n = 0;
        while (n < _items.size() && _items[n].done) {
            n++;
        }
        if (n > 0) {
            _items = _items.slice(n, null);
        }
        var tail = (_items.size() > 0) ? _items[0].from : _end;
        for (var i = 0; i < _unknownAll.size(); i++) {
            if (_unknownAll[i] < tail) {
                tail = _unknownAll[i];
            }
        }
        if (tail > _tail) {
            _tail = tail;
            save();
        }
    }

    // ---- writing ----

    private function free() as Number {
        return GlowProto.SLOTS - (_end + _owed.size() - _savedTail);
    }

    public function room() as Room {
        if (!_ready || !_endKnown) {
            return ROOM_NOT_READY;
        }
        if (_owed.size() > 0 || free() <= ((_window != null) ? 1 : KEPT)) {
            return ROOM_NONE; // an open window takes notes as long as its end record still fits
        }
        return (free() >= KEPT + TAIL + MINUTE) ? ROOM_VOICE : ROOM_NOTE;
    }

    // Voice has to end now. What the microphone still hands over has room.
    public function isFilling() as Boolean { return free() <= KEPT + TAIL; }

    // Whether the open window can end and another begin with a note.
    public function hasRoomForNext() as Boolean { return room() != ROOM_NOT_READY && _owed.size() == 0 && free() > KEPT + 1; }

    public function isOwing() as Boolean { return _owed.size() > 0; }

    private function store(slab as ByteArray) as Void {
        var seq = _end + _owed.size();
        slab[7] = GlowProto.lap(seq);
        if (_owed.size() > 0 || !write(slab)) {
            _owed.add(slab);
            _triedMs = nowMs();
        }
    }

    private function write(slab as ByteArray) as Boolean {
        if (_end - _savedTail >= GlowProto.SLOTS) {
            return false;
        }
        try {
            writeValue(GlowProto.key(_end), slab);
        } catch (_) {
            return false;
        }
        take(slab, _end);
        _end++;
        return true;
    }

    // A new random id, as the 16 bytes of a UUIDv4.
    public function newId() as ByteArray {
        var id = random(16);
        id[6] = (id[6] & 0x0F) | 0x40;
        id[8] = (id[8] & 0x3F) | 0x80;
        return id;
    }

    // openedMs since 1970. False when nothing can be stored.
    public function beginWindow(session as ByteArray, openedMs as Long, zoneMin as Number) as Boolean {
        if (_window != null || room() == ROOM_NOT_READY || room() == ROOM_NONE) {
            return false;
        }
        var w = [0x53, 0x4C, 0x47, 0x31, GlowProto.VERSION, 0, 0, 0]b;
        w.addAll(session);
        w.addAll(newId());
        w.addAll(new [GlowProto.HDR_SIZE - 40]b);
        GlowProto.put32(w, 56, (openedMs >> 32).toNumber());
        GlowProto.put32(w, 60, (openedMs & 0xFFFFFFFFl).toNumber());
        GlowProto.put16(w, 64, zoneMin);
        _window = w;
        _place = 0;
        _until = 0;
        save();
        return true;
    }

    public function isWindowOpen() as Boolean { return _window != null; }
    public function placesLeft() as Number { return MAX_ITEMS - _place; }
    // How far the window's items go.
    public function windowLength() as Number { return _until; }

    // Sound that goes on from the clip before is kept however little it is. In the same window this clip also
    // continues that one.
    public function beginClip(at as Number, goesOn as Boolean, continues as Boolean) as Boolean {
        var r = room();
        if (_window == null || _clip || placesLeft() <= 0 || !(r == ROOM_VOICE || (goesOn && r != ROOM_NOT_READY && free() >= KEPT))) {
            return false;
        }
        _full = false;
        _clip = true;
        _clipAt = continues ? _until : next(at);
        _clipContinues = continues;
        _part = 0;
        _chunks = [] as Array<ByteArray>;
        _bytes = 0;
        return true;
    }

    // Sound that arrived at a time in the window. A full stage goes out when the next piece arrives, so that
    // closing always has sound to store. False when the clip has to be closed. This piece is still in it.
    public function append(chunk as ByteArray, at as Number) as Boolean {
        if (!_clip || _full) {
            return false;
        }
        if (_bytes >= slabBytes()) {
            _full = free() <= KEPT;
            if (!_full) {
                storeVoice(_chunkAt - _clipAt, false); // refused, it is owed and the sound goes on behind it
            }
        }
        _chunks.add(chunk);
        _bytes += chunk.size();
        _chunkAt = at;
        return !_full;
    }

    // Every item starts after the one before it, so that the phone has them in this order too.
    private function next(at as Number) as Number {
        return (_place > 0 && at <= _until) ? _until + 1 : at;
    }

    // A clip that isn't worth keeping. False once some of it is stored.
    public function dropClip() as Boolean {
        if (!_clip || _part > 0) {
            return false;
        }
        _clip = false;
        _chunks = [] as Array<ByteArray>;
        _bytes = 0;
        return true;
    }

    // The start of what follows, or the stop. True when the clip had any sound.
    public function closeClip(at as Number) as Boolean {
        if (!_clip) {
            return false;
        }
        _clip = false;
        if (_chunks.size() == 0) {
            return false;
        }
        storeVoice((at > _clipAt) ? at - _clipAt : 0, true);
        return true;
    }

    private function storeVoice(length as Number, closing as Boolean) as Void {
        var w = _window;
        if (w == null) {
            return;
        }
        if (_part == 0) {
            _place++;
        }
        var slab = GlowMake.header(w, GlowProto.KIND_VOICE, _place, _part, _clipAt, _clipContinues);
        for (var i = 0; i < _chunks.size(); i++) {
            slab.addAll(_chunks[i]);
        }
        _part++;
        GlowProto.put16(slab, 68, closing ? _part : 0);
        GlowProto.put32(slab, 74, length);
        GlowMake.seal(slab);
        _chunks = [] as Array<ByteArray>;
        _bytes = 0;
        _until = _clipAt + length;
        store(slab);
    }

    // False when it can't be kept, and then nothing was.
    public function addNote(at as Number, json as ByteArray) as Boolean {
        var r = room();
        return (r == ROOM_NOTE || r == ROOM_VOICE) && putNote(at, json);
    }

    // One that was taken while a clip was open. When Storage refused the clip, it is owed behind that.
    public function addWaiting(at as Number, json as ByteArray) as Boolean { return free() > 1 && putNote(at, json); }

    private function putNote(at as Number, json as ByteArray) as Boolean {
        var w = _window;
        if (w == null || _clip || placesLeft() <= 0) {
            return false;
        }
        at = next(at);
        _place++;
        var slab = GlowMake.header(w, GlowProto.KIND_NOTE, _place, 0, at, false);
        slab.addAll(json);
        GlowProto.put16(slab, 68, 1);
        GlowMake.seal(slab);
        _until = at;
        store(slab); // refused, it is owed and still kept
        return true;
    }

    // The journal takes no window of voice alone under three seconds. A piece of a longer glow says it is that
    // long, so that it isn't lost.
    public function endWindow(atLeast as Number) as Void {
        var w = _window;
        if (w == null) {
            return;
        }
        if (_clip) {
            closeClip(_chunkAt);
        }
        if (_place > 0) {
            store(GlowMake.endRecord(w, _place, (_until > atLeast) ? _until : atLeast));
        }
        _window = null;
        save(); // no longer open
    }
}

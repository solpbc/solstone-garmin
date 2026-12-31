// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Toybox.Application.Storage;
import Toybox.Lang;

// What a background wake can send of the glow store: the oldest item, or up to eight oldest ones of one part
// each. It reads the slots and the foreground's key, and writes only its own.
(:background)
class GlowBg {
    private const VOICE as Number = 1;
    private const GLOW as Number = 2;
    private const BURST as Number = 8;

    private var _used as Boolean = false;
    private var _open as Number = 0;
    private var _numbering as Number = 0;
    private var _tail as Number = 0;
    private var _next as Number = 0;       // the part wanted of the item at the tail
    private var _last as Number = 0;       // the kind the last wake sent
    private var _silent as Boolean = false; // glow went and nothing came of it
    private var _dirty as Boolean = false;

    // The item at the tail, once it is looked at (header-only cache, never holds 9 KB payload in 64 KB BG VM).
    private var _end as Number = 0;        // one past its last slab
    private var _parts as Number = 0;
    private var _length as Number = 0;
    private var _tailSeq as Number = -1;
    private var _tailHdr as ByteArray?;
    private var _measuredSeq as Number = -1;

    private var _at as Number = 0;         // the slab to send next
    private var _until as Number = 0;      // one past the last

    public function initialize() {
        var fg = VoiceProto.readIntArray(GlowProto.K_FG, 4);
        if (fg == null) {
            return;
        }
        _used = true;
        _numbering = fg[0];
        _tail = fg[2];
        _open = fg[3];
        var bg = VoiceProto.readIntArray(GlowProto.K_BG, 6);
        if (bg != null) {
            _last = bg[3];
            _silent = bg[4] == 1;
            if (bg[0] == _numbering && bg[1] >= _tail) {
                _tail = bg[1];
                _next = bg[2];
            }
        }
    }

    // A glow is open on the watch, or was moments ago. The foreground has the radio.
    public function isOpen(epoch as Number) as Boolean {
        return _open != 0 && VoiceBgService.isFgHeartbeatAlive(1, _open, epoch);
    }

    // A test can count reads or inject errors.
    protected function readSlot(key as Number) as Object? {
        return Storage.getValue(key);
    }

    private function clearTailCache() as Void {
        _tailSeq = -1;
        _tailHdr = null;
        _measuredSeq = -1;
    }

    private function read(seq as Number) as ByteArray? {
        try {
            var v = readSlot(GlowProto.key(seq));
            if (v instanceof ByteArray && GlowProto.isWhole(v as ByteArray) && ((v as ByteArray)[7] & 0xFF) == GlowProto.lap(seq)) {
                return v as ByteArray;
            }
        } catch (_) {}
        return null;
    }

    // Finds the end of the item that starts here from an already-extracted 82B header (zero 9 KB live retention).
    private function measureFromHdr(seq as Number, window as ByteArray, part0 as Number, parts0 as Number, len0 as Number) as Boolean {
        if (part0 != 0) {
            _measuredSeq = -1;
            return false;
        }
        if (parts0 != 0) {
            _parts = 1;
            _length = len0;
            _end = seq + 1;
            _measuredSeq = seq;
            return true;
        }
        var place = GlowProto.place(window);
        for (var part = 1; part < GlowProto.SLOTS; part++) {
            var slab = read(seq + part);
            if (slab == null || GlowProto.place(slab) != place || GlowProto.u16(slab, 66) != part || !GlowProto.sameWindow(slab, window)) {
                _measuredSeq = -1;
                return false;
            }
            if (GlowProto.u16(slab, 68) != 0) {
                _parts = part + 1;
                _length = GlowProto.u32(slab, 74);
                _end = seq + _parts;
                _measuredSeq = seq;
                return true;
            }
            slab = null; // a slab is 9 KB, and there is room for few
        }
        _measuredSeq = -1;
        return false;
    }

    // Finds the end of the item that starts here. False when it isn't one to send: nothing is there, it was
    // never closed, or a slab of it can't be used. That is left for the next time the app opens.
    private function measure(seq as Number) as Boolean {
        if (seq == _measuredSeq) {
            return true;
        }
        if (seq == _tailSeq && _tailHdr != null) {
            var h = _tailHdr as ByteArray;
            return measureFromHdr(seq, h, GlowProto.u16(h, 66), GlowProto.u16(h, 68), GlowProto.u32(h, 74));
        }
        var slab = read(seq);
        if (slab == null) {
            _measuredSeq = -1;
            return false;
        }
        var part0 = GlowProto.u16(slab, 66);
        var parts0 = GlowProto.u16(slab, 68);
        var len0 = GlowProto.u32(slab, 74);
        var hdr = (part0 == 0) ? (slab.slice(0, GlowProto.HDR_SIZE) as ByteArray) : null;
        slab = null;
        if (hdr == null) {
            _measuredSeq = -1;
            return false;
        }
        return measureFromHdr(seq, hdr, part0, parts0, len0);
    }

    // The phone's answer. Moves the tail over what it has.
    public function onStanding(data as Object?) as Void {
        var g = (data instanceof Dictionary) ? (data as Dictionary)["g"] : null;
        if (!_used || !(g instanceof Array)) {
            return;
        }
        var entries = g as Array;
        var progress = true;
        while (progress) {
            progress = false;
            var slab = read(_tail);
            if (slab == null) {
                clearTailCache();
                return;
            }
            var id = GlowProto.idOf(GlowProto.idPrefix(slab), slab, GlowProto.place(slab));
            var part0 = GlowProto.u16(slab, 66);
            var parts0 = GlowProto.u16(slab, 68);
            var len0 = GlowProto.u32(slab, 74);
            var hdr = (part0 == 0) ? (slab.slice(0, GlowProto.HDR_SIZE) as ByteArray) : null;
            slab = null; // drop 9 KB payload before scanning any remaining parts
            if (hdr != null) {
                _tailSeq = _tail;
                _tailHdr = hdr;
                if (parts0 != 0) {
                    _parts = 1;
                    _length = len0;
                    _end = _tail + 1;
                    _measuredSeq = _tail;
                } else {
                    _measuredSeq = -1;
                }
            } else {
                clearTailCache();
            }
            for (var i = 0; i < entries.size(); i++) {
                var e = entries[i];
                if (!(e instanceof Array) || (e as Array).size() < 3 || !((e as Array)[0] instanceof String) ||
                    !((e as Array)[0] as String).equals(id) || !((e as Array)[1] instanceof Number)) {
                    continue;
                }
                var next = (e as Array)[1] as Number;
                if ((e as Array)[2] instanceof Number && (e as Array)[2] as Number == 1) {
                    if (hdr != null && measureFromHdr(_tail, hdr, part0, parts0, len0)) {
                        _tail = _end;
                        _next = 0;
                        _silent = false;
                        _dirty = true;
                        clearTailCache();
                        progress = true;
                    }
                } else if (next != _next) {
                    _silent = _silent && next < _next;
                    _next = next;
                    _dirty = true;
                }
                break;
            }
        }
    }

    // Something is in the slot at the tail, whether it can be sent from here or not.
    public function hasAny() as Boolean {
        if (!_used) {
            return false;
        }
        if (_tailSeq == _tail) {
            return true;
        }
        var slab = read(_tail);
        if (slab == null) {
            clearTailCache();
            return false;
        }
        var part0 = GlowProto.u16(slab, 66);
        var parts0 = GlowProto.u16(slab, 68);
        var len0 = GlowProto.u32(slab, 74);
        if (part0 == 0) {
            _tailSeq = _tail;
            _tailHdr = slab.slice(0, GlowProto.HDR_SIZE) as ByteArray;
            if (parts0 != 0) {
                _parts = 1;
                _length = len0;
                _end = _tail + 1;
                _measuredSeq = _tail;
            } else {
                _measuredSeq = -1;
            }
        } else {
            clearTailCache();
        }
        slab = null;
        return true;
    }

    // A wake that sent glow and got nothing leaves the next ones to the recordings, except on the clock. An
    // answer is what starts the next wake at once, and without one the recordings would wait too.
    public function mayGo(onClock as Boolean) as Boolean { return _used && (onClock || !_silent); }
    public function wentLast() as Boolean { return _last == GLOW; }

    // Finds what to send. False when there is nothing it can.
    public function prepare() as Boolean {
        if (!_used || !measure(_tail)) {
            return false;
        }
        if (_parts > 1) {
            _at = _tail + ((_next > 0 && _next < _parts) ? _next : 0);
            _until = _end;
            return true;
        }
        _at = _tail;
        _until = _end;
        while (_until - _at < BURST && measure(_until) && _parts == 1) {
            _until++;
        }
        _parts = 1;
        _measuredSeq = -1;
        return true;
    }

    public function hasNext() as Boolean { return _at < _until; }
    public function hasMore() as Boolean { return _at + 1 < _until; }

    public function message(last as Boolean) as ByteArray? {
        var b = read(_at);
        if (b != null) {
            GlowProto.finish(b, _parts, (_parts > 1) ? _length : GlowProto.u32(b, 74),
                GlowProto.FLAG_BG | (last ? GlowProto.FLAG_REPLY : 0));
        }
        return b;
    }

    public function onSent() as Void { _at++; }

    // Before the first send of a wake, because the wake may be ended at any moment. False when it couldn't be
    // saved. Glow doesn't go then: the next wake would send the same again, and never give up its turn.
    public function saveTurn(glow as Boolean, epoch as Number) as Boolean {
        var kind = glow ? GLOW : VOICE;
        if (_used && (_dirty || _last != kind || (glow && !_silent))) {
            var last = _last;
            var silent = _silent;
            _last = kind;
            _silent = _silent || glow;
            if (!save(epoch)) {
                _last = last;
                _silent = silent;
                return false;
            }
        }
        return true;
    }

    public function saveChanges(epoch as Number) as Void {
        if (_dirty) {
            save(epoch);
        }
    }

    // A test makes it fail.
    protected function write(value as Array<Number>) as Boolean { return VoiceProto.writeIntArray(GlowProto.K_BG, value); }

    private function save(epoch as Number) as Boolean {
        var saved = write([_numbering, _tail, _next, _last, _silent ? 1 : 0, epoch] as Array<Number>);
        _dirty = _dirty && !saved;
        return saved;
    }
}

// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Toybox.Application.Storage;
import Toybox.Communications;
import Toybox.Lang;
import Toybox.System;
import Toybox.Time;

class GlowTxListener extends Communications.ConnectionListener {
    private var _ownerWeak as WeakReference;
    private var _gen as Number;

    public function initialize(ownerWeak as WeakReference, gen as Number) {
        ConnectionListener.initialize();
        _ownerWeak = ownerWeak;
        _gen = gen;
    }

    public function onComplete() as Void { tell(true); }
    public function onError() as Void { tell(false); }

    private function tell(ok as Boolean) as Void {
        var owner = _ownerWeak.get() as GlowSender?;
        if (owner != null) {
            owner.onTxResult(_gen, ok);
        }
    }
}

// Sends what the glow store holds and hears what the phone says of it. Foreground only.
//
// It shares the air with VoiceTransport: one of them at a time, and one burst each in turn.
class GlowSender {
    private enum State {
        IDLE,
        SENDING,
        WAITING
    }

    private const BURST as Number = 8;
    private const SEND_MS as Number = 5000;
    private const ANSWER_MS as Number = 6000;
    private const PAUSE_MS as Number = 2000;
    private const PAUSE_MAX_MS as Number = 300000;
    private const LINK_MS as Number = 1000;       // between two looks at whether the phone is there
    private const LINK_PAUSE_MS as Number = 5000; // the same during a pause
    private const DAY as Number = 86400;

    private var _store as GlowStore;
    private var _state as State = IDLE;
    private var _gen as Number = 0;
    private var _sinceMs as Number = 0;
    private var _heard as Array<Dictionary>;      // from the phone, and not looked at yet

    private var _burst as Array<GlowItem>;        // one item in parts, or items of one part each
    private var _at as Number = 0;                // the part or the item to send next
    private var _until as Number = 0;             // one past the last in this burst
    private var _hello as Boolean = false;        // this burst only asks: a hello, or for words
    private var _asksWords as Boolean = false;

    private var _pauseMs as Number = 0;           // 0 when nothing is wrong
    private var _pausedMs as Number = 0;          // since when
    private var _pauseOver as Boolean = false;

    private var _linked as Boolean = false;
    private var _linkMs as Number = 0;
    private var _linkSeen as Boolean = false;

    private var _hellos as Number = 0;
    private var _helloMs as Number = 0;
    private var _offer as Array<Object>?;
    private var _offerDirty as Boolean = false;
    private var _words as GlowWords;
    private var _voiceWasLast as Boolean = false; // so its status frame goes first at launch

    public function initialize(store as GlowStore) {
        _store = store;
        _heard = [] as Array<Dictionary>;
        _burst = [] as Array<GlowItem>;
        _words = new GlowWords();
        try {
            _offer = checkOffer(Storage.getValue(GlowProto.K_OFFER), 6);
        } catch (_) {}
    }

    // A test sends to a pretend phone, on a pretend clock.
    protected function transmit(message as ByteArray, gen as Number) as Void {
        Communications.transmit(message, {}, new GlowTxListener(self.weak(), gen));
    }
    protected function phoneConnected() as Boolean { return System.getDeviceSettings().phoneConnected; }
    protected function timerMs() as Number { return System.getTimer(); }
    protected function today() as Number { return Time.now().value() / DAY; }
    protected function isGlowEnabled() as Boolean { return GLOW_ENABLED; }

    // [glow, voice, scene, pairing mark, words revision, day]
    public function offer() as Array<Object>? { return _offer; }
    public function words() as GlowWords { return _words; }
    public function forgetWords() as Void { _words.drop(timerMs()); }

    private function checkOffer(raw as Object?, size as Number) as Array<Object>? {
        if (!(raw instanceof Array) || (raw as Array).size() < size) {
            return null;
        }
        var o = raw as Array<Object>;
        for (var i = 0; i < size; i++) {
            if ((i >= 2 && i < 5) ? !(o[i] instanceof String) : !(o[i] instanceof Number)) {
                return null;
            }
        }
        return o;
    }

    // A real send from inside a unit test hangs the simulator.
    (:debug)
    public function testNoHello() as Void { _hellos = 4; }

    // ---- the air ----

    // Also between the parts of a burst.
    public function isBusy() as Boolean { return _state != IDLE || _at < _until; }

    // Once a tick, for both kinds. A burst that has begun goes on; otherwise the kind that didn't go last
    // may, and if it has nothing to send now, the other.
    public function takeTurns(voice as VoiceTransport, ring as VoiceStorageRing, batchOnly as Boolean, recording as Boolean) as Void {
        listen();
        if (isBusy()) {
            tick(recording);
            if (isBusy()) {
                return;
            }
        }
        if (!voice.isBetweenBursts() || !_voiceWasLast) {
            voice.tick(ring, batchOnly);
            if (!voice.isBetweenBursts()) {
                _voiceWasLast = true;
                return;
            }
        }
        // The phone answers a status frame. Both sides sending at once can freeze the link.
        if (!voice.isAnswerDue()) {
            tick(recording);
            if (isBusy()) {
                _voiceWasLast = false;
                return;
            }
        }
        if (_voiceWasLast) {
            voice.tick(ring, batchOnly);
        }
    }

    // Goes on with a burst, or starts one when there is something to send now.
    private function tick(recording as Boolean) as Void {
        var now = timerMs();
        if (_state == SENDING) {
            if (now - _sinceMs >= SEND_MS) {
                _gen++;
                fail();
            }
            return;
        }
        if (_state == WAITING) {
            if (now - _sinceMs >= ANSWER_MS) {
                fail();
            }
            return;
        }
        if (_at < _until) {
            sendNext(now);
            return;
        }
        if (!start(now, recording)) {
            return;
        }
        sendNext(now);
    }

    private function start(now as Number, recording as Boolean) as Boolean {
        var enabled = isGlowEnabled();
        var waiting = _store.isReady() && _store.items().size() > 0;
        var hello = enabled && !recording && isHelloDue(now);
        if (!waiting && !hello && (!enabled || recording || !_words.isDue(now))) {
            return false;
        }
        var paused = _pauseMs != 0 && !_pauseOver && now - _pausedMs < _pauseMs;
        if (!isLinked(now, paused)) {
            return false;
        }
        paused = paused && !_pauseOver;
        _hello = false;
        if (waiting && !paused && pick()) {
            return true;
        }
        if (hello) {
            if (_hellos == 0) {
                _helloMs = now;
            }
            _hellos++;
        } else if (!enabled || recording || paused || !_words.isDue(now)) {
            return false;
        }
        _asksWords = !hello;
        _hello = true;
        _burst = [] as Array<GlowItem>;
        _at = 0;
        _until = 1;
        return true;
    }

    // The item that got nowhere the fewest times, and the oldest of those. So one the phone can't take
    // goes again only when all the others have had a turn.
    private function pick() as Boolean {
        var items = _store.items();
        var first = null as GlowItem?;
        for (var i = 0; i < items.size(); i++) {
            var it = items[i];
            if (it.closed && !it.held && !it.done && (first == null || it.tries < first.tries)) {
                first = it;
            }
        }
        if (first == null) {
            return false;
        }
        var most = (_pauseMs != 0) ? 1 : BURST; // nothing got through last time, so only a small try
        _burst = [first] as Array<GlowItem>;
        if (first.parts > 1) {
            _at = first.next;
            _until = (first.parts - _at > most) ? _at + most : first.parts;
            return true;
        }
        for (var pass = 0; pass < 2; pass++) { // the ones that went less often come first
            for (var i = 0; i < items.size() && _burst.size() < most; i++) {
                var it = items[i];
                if (it != first && it.parts == 1 && it.closed && !it.held && !it.done && (it.tries == first.tries) == (pass == 0)) {
                    _burst.add(it);
                }
            }
        }
        _at = 0;
        _until = _burst.size();
        return true;
    }

    private function sendNext(now as Number) as Void {
        var last = _at + 1 >= _until;
        var flags = last ? GlowProto.FLAG_REPLY : 0;
        var b = null as ByteArray?;
        if (_hello) {
            b = new [GlowProto.HDR_SIZE]b;
            b[0] = 0x53;
            b[1] = 0x4C;
            b[2] = 0x47;
            b[3] = 0x31;
            b[4] = GlowProto.VERSION;
            b[6] = _asksWords ? GlowProto.KIND_WORDS : GlowProto.KIND_HELLO;
            if (_asksWords) {
                GlowProto.put16(b, 66, _words.ask(now));
            }
            GlowProto.put16(b, 80, VoiceProto.fastTag16(b, GlowProto.HDR_SIZE, 0));
            GlowProto.finish(b, 0, 0, flags);
        } else {
            var parted = _burst[0].parts > 1;
            var item = _burst[parted ? 0 : _at];
            b = _store.message(item, parted ? _at : 0, flags);
            if (b == null) {
                _until = 0; // the store tries that slot again later
                return;
            }
            item.sent = true;
        }
        _gen++;
        _state = SENDING;
        _sinceMs = now;
        try {
            transmit(b, _gen);
        } catch (_) {
            _gen++;
            fail();
        }
    }

    public function onTxResult(gen as Number, ok as Boolean) as Void {
        if (gen != _gen || _state != SENDING) {
            return;
        }
        if (!ok) {
            fail();
            return;
        }
        _at++;
        if (_at < _until) {
            _state = IDLE;
        } else {
            _state = WAITING;
            _sinceMs = timerMs();
        }
    }

    // Nothing came of this burst.
    private function fail() as Void {
        _state = IDLE;
        _until = 0;
        if (_hello) {
            return;
        }
        for (var i = 0; i < _burst.size(); i++) {
            _burst[i].tries++;
        }
        var longer = _pauseMs * 2;
        _pauseMs = (longer < PAUSE_MS) ? PAUSE_MS : ((longer > PAUSE_MAX_MS) ? PAUSE_MAX_MS : longer);
        _pausedMs = timerMs();
        _pauseOver = false;
    }

    // Asking builds a large object, so not every tick, and in a pause less often still.
    private function isLinked(now as Number, paused as Boolean) as Boolean {
        if (!_linkSeen || now - _linkMs >= ((_linked && paused) ? LINK_PAUSE_MS : LINK_MS)) {
            var was = _linked;
            _linked = phoneConnected();
            _linkMs = now;
            if (_linked && !was && _linkSeen) {
                _pauseOver = true;
            }
            _linkSeen = true;
        }
        return _linked;
    }

    private function isHelloDue(now as Number) as Boolean {
        if (_hellos >= 4 || isOfferFresh()) {
            return false;
        }
        return _hellos == 0 || now - _helloMs >= (15000 << _hellos);
    }

    private function isOfferFresh() as Boolean {
        var o = _offer;
        return o != null && (o[5] as Number) == today();
    }

    // ---- what the phone says ----

    // In the phone's callback: only kept, and looked at in the next tick.
    public function onPhoneData(data as Object?) as Void {
        if (data instanceof Dictionary && _heard.size() < BURST) {
            _heard.add(data as Dictionary);
        }
    }

    private function listen() as Void {
        if (_heard.size() == 0) {
            if (_offerDirty) {
                saveOffer();
            }
            return;
        }
        var heard = _heard;
        _heard = [] as Array<Dictionary>;
        for (var i = 0; i < heard.size(); i++) {
            var c = checkOffer(heard[i]["c"] as Object?, 5);
            if (c != null) {
                onOffer(c);
            }
            _words.onReply(heard[i]["w"] as Object?);
            var g = heard[i]["g"] as Object?;
            if (g instanceof Array) {
                onStanding(g as Array);
            } else {
                if (c != null) {
                    _pauseOver = true; // it is there after all
                }
                if (_hello && _state == WAITING) {
                    _state = IDLE;
                    _until = 0;
                }
            }
        }
    }

    private function onStanding(g as Array) as Void {
        var items = _store.items();
        var progress = false;
        var answered = false;
        var last = (_state == WAITING && !_hello) ? _burst[_burst.size() - 1] : null;
        for (var i = 0; i < g.size(); i++) {
            if (!(g[i] instanceof Array) || (g[i] as Array).size() < 3) {
                continue;
            }
            var e = g[i] as Array;
            var id = e[0];
            var next = e[1];
            if (!(id instanceof String) || !(next instanceof Number)) {
                continue;
            }
            for (var k = 0; k < items.size(); k++) {
                var it = items[k];
                if (!it.sent || it.done || !it.id().equals(id as String)) {
                    continue;
                }
                answered = answered || it == last;
                var n = next as Number;
                if (e[2] instanceof Number && (e[2] as Number) == 1) {
                    it.done = true;
                    progress = true;
                } else if (n >= 0 && n < it.parts) {
                    progress = progress || n > it.next;
                    it.next = n;
                }
                break;
            }
        }
        if (progress) {
            _pauseMs = 0;
            _store.onDone();
        }
        if (answered) {
            _state = IDLE;
            _until = 0;
            if (!progress) {
                fail();
            }
        }
    }

    private function onOffer(c as Array<Object>) as Void {
        var o = _offer;
        var day = today();
        var same = o != null && (o[5] as Number) == day;
        for (var i = 0; same && o != null && i < 5; i++) {
            var was = o[i] as Object;
            same = (c[i] as Object).equals(was);
        }
        if (!same) {
            _offer = [c[0], c[1], c[2], c[3], c[4], day] as Array<Object>;
            saveOffer();
        }
    }

    private function saveOffer() as Void {
        try {
            Storage.setValue(GlowProto.K_OFFER, _offer as Storage.ValueType);
            _offerDirty = false;
        } catch (_) {
            _offerDirty = true;
        }
    }
}

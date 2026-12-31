// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Toybox.Application;
import Toybox.Application.Storage;
import Toybox.Background;
import Toybox.Communications;
import Toybox.Lang;
import Toybox.System;
import Toybox.Time;

// Cycle-free background ConnectionListener holding ONLY a WeakReference + generation guard
(:background)
class VoiceBgTxListener extends Communications.ConnectionListener {
    private var _ownerWeak as WeakReference;
    private var _gen as Number;

    public function initialize(ownerWeak as WeakReference, gen as Number) {
        ConnectionListener.initialize();
        _ownerWeak = ownerWeak;
        _gen = gen;
    }

    public function onComplete() as Void {
        if (_ownerWeak.stillAlive()) {
            var owner = _ownerWeak.get() as VoiceBgService?;
            if (owner != null) {
                owner.onTxResult(_gen, true);
            }
        }
    }

    public function onError() as Void {
        if (_ownerWeak.stillAlive()) {
            var owner = _ownerWeak.get() as VoiceBgService?;
            if (owner != null) {
                owner.onTxResult(_gen, false);
            }
        }
    }
}

// Isolated 64 KB Background ServiceDelegate:
// - ZERO Timer usage (Timer has disableBackground = true)
// - Passive phoneConnected check -> exits in <15ms with zero radio if phone out of range
// - Callback-chained 22s burst drain (~180 KB per wake, 8 KB slabs) with iterative sync-callback trampoline
// - Delivers waiting slabs oldest-first after the watch app closes (never starts audio capture)
(:background)
class VoiceBgService extends System.ServiceDelegate {
    private const SLICE_BUDGET_MS as Number = 22000; // Leave 8s margin under 30s OS hard kill
    private const MAX_SLABS_PER_WAKE as Number = 24;

    public static function isFgHeartbeatAlive(fgActive as Number, fgHbEpoch as Number, nowEpoch as Number) as Boolean {
        if (fgActive != 1 || fgHbEpoch <= 0) {
            return false;
        }
        var age = nowEpoch - fgHbEpoch;
        return (age >= -60) && (age < VoiceProto.FG_STALE_SEC);
    }

    private var _wakeStartMs as Number = 0;
    private var _wakeEpoch as Number = 0;
    private var _headSeq as Number = 0;
    private var _fgAckedSeq as Number = -1;
    private var _bgAckedSeq as Number = -1;
    private var _lastSentSeq as Number = -1;
    private var _wakeCount as Number = 0;
    private var _prevWakeEpoch as Number = 0;
    private var _lastErr as Number = 0;

    private var _cursor as Number = 0;
    private var _sentThisWake as Number = 0;
    private var _gen as Number = 0;
    private var _inDispatch as Boolean = false;
    private var _syncCompleted as Boolean = false;
    private var _endingSlice as Boolean = false;
    private var _exited as Boolean = false;
    private var _ackEpoch as Number = 0;
    private var _ackTz as Array<Number>?;
    private var _glow as GlowBg?;
    private var _glowTurn as Boolean = false; // this wake sends glow

    public function initialize() {
        ServiceDelegate.initialize();
    }

    // A test sends to a pretend phone and wakes it again.
    protected function transmit(message as ByteArray, gen as Number) as Void {
        Communications.transmit(message, {}, new VoiceBgTxListener(self.weak(), gen));
    }
    protected function leave(payload as Application.PersistableType) as Void { Background.exit(payload); }
    protected function phoneConnected() as Boolean { return System.getDeviceSettings().phoneConnected; }
    protected function stopClock() as Void { Background.deleteTemporalEvent(); }
    protected function nowEpoch() as Number { return Time.now().value(); }
    protected function openGlow() as GlowBg { return new GlowBg(); }

    public function onTemporalEvent() as Void {
        beginWake(false, -1, null, null);
    }

    public function onPhoneAppMessage(msg as Communications.PhoneAppMessage) as Void {
        onPhoneData((msg != null) ? msg.data : null);
    }

    public function onPhoneData(data as Object?) as Void {
        if (GlowProto.isGlow(data)) {
            // It says nothing about ordinary slabs, so those go on from the last one confirmed.
            beginWake(false, -1, null, data);
        } else {
            beginWake(true, VoiceProto.parseAckSeq(data), VoiceProto.parseAckTzPoint(data), null);
        }
    }

    private function beginWake(
        fromDoorbell as Boolean, parsedAck as Number, parsedTz as Array<Number>?, glowData as Object?
    ) as Void {
        _wakeStartMs = System.getTimer();
        _wakeEpoch = nowEpoch();
        _exited = false;
        _sentThisWake = 0;
        _ackEpoch = (fromDoorbell && parsedAck >= 0) ? _wakeEpoch : 0;
        _ackTz = parsedTz;

        var fg = VoiceProto.readIntArray(VoiceProto.K_FG_META, 7);
        if (fg == null) {
            leave(null);
            return;
        }
        var glow = openGlow();
        _glow = glow;
        _glowTurn = false;
        glow.onStanding(glowData);
        _headSeq = fg[0];
        _fgAckedSeq = fg[1];
        var fgAlive = VoiceBgService.isFgHeartbeatAlive(fg[2], fg[6], _wakeEpoch);

        loadBgMeta();
        _wakeCount++;

        var ackChanged = false;
        if (parsedAck > _bgAckedSeq && parsedAck < _headSeq) {
            _bgAckedSeq = parsedAck;
            ackChanged = true;
        }

        // Foreground owns the radio while actively running with a fresh heartbeat; exit cleanly without touching BLE.
        // If fgActive==1 has a stale heartbeat (>= FG_STALE_SEC), the foreground crashed/rebooted/was killed —
        // drain surviving held slabs without modifying K_FG_META so next open still reports END_UNEXPECTED.
        if (fgAlive || glow.isOpen(_wakeEpoch)) {
            if (ackChanged) {
                persistBgMeta(0);
            }
            glow.saveChanges(_wakeEpoch);
            leave(null);
            return;
        }

        var confirmedAck = confirmedSeq();

        if (fromDoorbell && parsedAck < 0 && _lastSentSeq > confirmedAck && _lastSentSeq < _headSeq && (_wakeEpoch - _prevWakeEpoch) <= 30) {
            _cursor = _lastSentSeq + 1;
        } else {
            _cursor = confirmedAck + 1;
        }

        var waiting = _cursor < _headSeq;
        var glowWaiting = glow.hasAny();
        if (!waiting && !glowWaiting) {
            onDrained(ackChanged);
            return;
        }

        if (!phoneConnected()) {
            if (ackChanged) {
                persistBgMeta(0);
            }
            glow.saveChanges(_wakeEpoch);
            leave(null);
            return;
        }

        // One kind a wake, and the one the last wake didn't send, if there is some it can.
        var onClock = !fromDoorbell && glowData == null;
        if (glowWaiting && glow.mayGo(onClock) && (!waiting || !glow.wentLast())) {
            _glowTurn = glow.prepare();
        }
        if (!waiting && !_glowTurn) {
            if (glow.mayGo(onClock)) {
                onDrained(ackChanged); // what is left can go only once the app has been open
            } else {
                settle(ackChanged);
            }
            return;
        }

        // Persist confirmed doorbell ACK before transmitting so a 30s OS watchdog kill
        // (when ConnectionListener.onComplete does not fire in ServiceDelegate) never
        // loses progress if the phone later leaves range.
        if (ackChanged) {
            persistBgMeta(0);
        }

        var stats = System.getSystemStats();
        VoiceProto.vlog("SV BG wake=" + _wakeCount + " door=" + fromDoorbell + " cur=" + _cursor + "/" + _headSeq + " free=" + stats.freeMemory);

        _endingSlice = false;
        if (!glowWaiting) {
            glow.saveChanges(_wakeEpoch);
        } else if (!glow.saveTurn(_glowTurn, _wakeEpoch) && _glowTurn) {
            _glowTurn = false;
            if (!waiting) {
                settle(ackChanged);
                return;
            }
        }
        if (_glowTurn) {
            driveGlow();
        } else {
            driveLoop();
        }
    }

    // Queue completely drained: stop 5-minute temporal wakes until next session leaves waiting audio
    private function onDrained(ackChanged as Boolean) as Void {
        try {
            stopClock();
        } catch (_) {}
        settle(ackChanged);
    }

    // Nothing goes in this wake. What the phone said is kept.
    private function settle(ackChanged as Boolean) as Void {
        var glow = _glow;
        if (glow != null) {
            glow.saveChanges(_wakeEpoch);
        }
        if (ackChanged || _ackEpoch > 0 || _ackTz != null) {
            persistBgMeta(0);
            finishWake(0, 0);
        } else {
            leave(null);
        }
    }

    // As driveLoop, for glow. Its cursors are its own, and K_BG_META stays as it is.
    private function driveGlow() as Void {
        var glow = _glow as GlowBg;
        while (!_exited) {
            if (_endingSlice || !glow.hasNext() || !phoneConnected()) {
                leaveGlow();
                return;
            }
            var last = _sentThisWake + 1 >= MAX_SLABS_PER_WAKE || (System.getTimer() - _wakeStartMs) >= (SLICE_BUDGET_MS - 1500);
            var slab = glow.message(last || !glow.hasMore());
            if (slab == null) {
                leaveGlow();
                return;
            }
            _endingSlice = last;
            _gen++;
            var callGen = _gen;
            _inDispatch = true;
            _syncCompleted = false;
            try {
                transmit(slab, callGen);
            } catch (_) {
                _inDispatch = false;
                leaveGlow();
                return;
            }
            _inDispatch = false;
            if (!_syncCompleted) {
                return;
            }
        }
    }

    private function leaveGlow() as Void {
        if (!_exited) {
            _exited = true;
            leave((_ackEpoch > 0 || _ackTz != null) ? summary(0) : null);
        }
    }

    // Call once _headSeq is known.
    private function loadBgMeta() as Void {
        var bg = VoiceProto.readIntArray(VoiceProto.K_BG_META, 5);
        if (bg != null) {
            // At or above the head, a saved ack belongs to an older numbering and confirms nothing here.
            var current = bg[0] < _headSeq;
            _bgAckedSeq = current ? bg[0] : -1;
            _lastSentSeq = (current && bg[1] < _headSeq) ? bg[1] : -1;
            _wakeCount = bg[2];
            _prevWakeEpoch = bg[3];
            _lastErr = bg[4];
        }
    }

    private function confirmedSeq() as Number {
        return (_fgAckedSeq > _bgAckedSeq) ? _fgAckedSeq : _bgAckedSeq;
    }

    private function driveLoop() as Void {
        while (!_exited) {
            var elapsed = System.getTimer() - _wakeStartMs;
            if (_endingSlice || elapsed >= SLICE_BUDGET_MS || _sentThisWake >= MAX_SLABS_PER_WAKE || _cursor >= _headSeq) {
                var more = (_cursor < _headSeq) ? 1 : 0;
                finishWake(more, 0);
                return;
            }
            if (!phoneConnected()) {
                finishWake((_cursor < _headSeq) ? 1 : 0, 1);
                return;
            }

            var slab = null;
            while (_cursor < _headSeq) {
                try {
                    var raw = Storage.getValue(_cursor % VoiceProto.RING_CAP);
                    if (raw instanceof ByteArray) {
                        slab = raw as ByteArray;
                        break;
                    }
                } catch (_) {}
                _cursor++;
            }
            if (slab == null) {
                finishWake(0, 0);
                return;
            }

            var moreAfter = (_cursor + 1) < _headSeq;
            var isLastOfSlice =
                ((_sentThisWake + 1) >= MAX_SLABS_PER_WAKE) ||
                (!moreAfter) ||
                ((System.getTimer() - _wakeStartMs) >= (SLICE_BUDGET_MS - 1500));

            var patchFlags = VoiceProto.FLAG_BG_ORIGIN;
            if (isLastOfSlice) {
                patchFlags = patchFlags | VoiceProto.FLAG_ACK_REQ;
                if (moreAfter) {
                    patchFlags = patchFlags | VoiceProto.FLAG_MORE_PENDING;
                }
            } else if (_cursor == confirmedSeq() + 1) {
                patchFlags = patchFlags | VoiceProto.FLAG_MORE_PENDING; // the first-unconfirmed mark
            }
            VoiceProto.patchHeaderFlags(slab, patchFlags);
            _endingSlice = isLastOfSlice;

            _gen++;
            var callGen = _gen;
            _inDispatch = true;
            _syncCompleted = false;
            try {
                transmit(slab, callGen);
            } catch (_) {
                _inDispatch = false;
                finishWake((_cursor < _headSeq) ? 1 : 0, 2);
                return;
            }
            _inDispatch = false;

            if (!_syncCompleted) {
                return;
            }
        }
    }

    public function onTxResult(gen as Number, ok as Boolean) as Void {
        if (_exited || gen != _gen) {
            return;
        }
        if (_glowTurn) {
            if (!ok) {
                leaveGlow();
                return;
            }
            (_glow as GlowBg).onSent();
            _sentThisWake++;
            if (_inDispatch) {
                _syncCompleted = true;
            } else {
                driveGlow();
            }
            return;
        }
        if (ok) {
            _lastSentSeq = _cursor;
            _cursor++;
            _sentThisWake++;
            if (_inDispatch) {
                _syncCompleted = true;
            } else {
                driveLoop();
            }
        } else {
            finishWake((_cursor < _headSeq) ? 1 : 0, 3);
        }
    }

    private function persistBgMeta(errCode as Number) as Void {
        _lastErr = errCode;
        var meta = [
            _bgAckedSeq,
            _lastSentSeq,
            _wakeCount,
            _wakeEpoch,
            _lastErr
        ] as Array<Number>;
        VoiceProto.writeIntArray(VoiceProto.K_BG_META, meta);
    }

    private function finishWake(more as Number, errCode as Number) as Void {
        if (_exited) {
            return;
        }
        _exited = true;
        persistBgMeta(errCode);
        leave(summary(more));
    }

    // What the app is told of this wake when it opens.
    private function summary(more as Number) as Dictionary<Application.PropertyKeyType, Application.PropertyValueType> {
        var payload = {
            "a" => _bgAckedSeq,
            "s" => _sentThisWake,
            "m" => more,
            "w" => _wakeCount
        } as Dictionary<Application.PropertyKeyType, Application.PropertyValueType>;
        if (_ackEpoch > 0) {
            payload["t"] = _ackEpoch;
        }
        if (_ackTz != null) {
            payload["z"] = _ackTz as Array<Application.PropertyValueType>;
        }
        return payload;
    }

    (:debug)
    public function testNextToSend(headSeq as Number, fgAckedSeq as Number) as Number {
        _headSeq = headSeq;
        _fgAckedSeq = fgAckedSeq;
        loadBgMeta();
        return confirmedSeq() + 1;
    }

    (:debug)
    public function testPersistDoorbellAck(parsedAck as Number, headSeq as Number) as Boolean {
        _headSeq = headSeq;
        _wakeEpoch = Time.now().value();
        loadBgMeta();
        _wakeCount++;
        if (parsedAck > _bgAckedSeq && parsedAck < _headSeq) {
            _bgAckedSeq = parsedAck;
            persistBgMeta(0);
            return true;
        }
        return false;
    }
}

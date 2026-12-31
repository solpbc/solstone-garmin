// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Toybox.Graphics;
import Toybox.Lang;
import Toybox.System;
import Toybox.Time;
import Toybox.WatchUi;

// Reads the controller's snapshot into FaceFacts. The only place the face touches session state.
module FaceSource {
    function facts(snap as VoiceSnapshot) as FaceFacts {
        var f = new FaceFacts();
        f.phase = snap.phase;
        var engaged = snap.phase != VoiceProto.PHASE_READY;
        var now = Time.now().value();
        var start = snap.startEpoch;
        f.elapsedSec = start != null && now >= start ? now - start : 0;
        f.heldSec = snap.heldSec;
        f.glowHeld = snap.glowHeld;
        f.glowEnded = snap.glowEnded;
        f.capSec = snap.capSec;
        f.phoneConnected = snap.phoneLink;
        f.launchBlockReason = snap.launchBlockReason;
        f.touchLocked = snap.touchLocked && engaged;
        f.phoneAgoSec = -1;
        if (snap.phoneLinked) {
            var at = snap.lastPhoneEpoch;
            f.phoneAgoSec = at != null && now >= at ? now - at : -2;
        }

        // Worst first: the launch, then live audio, then storage and the microphone, then what
        // ended the last session, then versions, then a phone that has never answered.
        var r = snap.reason;
        var end = snap.lastEnd;
        if (r == VoiceProto.REASON_TIMEOUT_LAUNCH && !engaged) {
            f.reason = Face.REASON_TIMEOUT_LAUNCH;
        } else if (engaged && (r == VoiceProto.REASON_MIC_STALLED || snap.interrupted)) {
            f.reason = Face.REASON_MIC_STALLED;
        } else if (r == VoiceProto.REASON_STORAGE_FULL || (!engaged && end == VoiceProto.END_STORAGE_FULL)) {
            f.reason = Face.REASON_STORAGE_FULL;
        } else if (r == VoiceProto.REASON_MIC_PERMISSION || (!engaged && end == VoiceProto.END_MIC_DENIED)) {
            f.reason = Face.REASON_MIC_PERMISSION;
        } else if (!engaged && end == VoiceProto.END_MIC_ERROR) {
            f.reason = Face.REASON_MIC_STOPPED;
        } else if (!engaged && end == VoiceProto.END_UNEXPECTED) {
            f.reason = Face.REASON_ENDED;
        } else if (r == VoiceProto.REASON_PHONE_TOO_OLD) {
            f.reason = Face.REASON_PHONE_TOO_OLD;
        } else if (r == VoiceProto.REASON_WATCH_TOO_OLD) {
            f.reason = Face.REASON_WATCH_TOO_OLD;
        } else if (!engaged && !snap.phoneLinked) {
            f.reason = Face.REASON_NO_PHONE;
        }
        return f;
    }

    // The paired phone's time-zone reference point, in hundredths of a degree, once it has sent one.
    function sunPoint(snap as VoiceSnapshot) as Array<Number>? {
        var lat = snap.tzLat100;
        var lon = snap.tzLon100;
        return lat != null && lon != null ? [lat, lon] : null;
    }
}

// The face and its details page. Every action works on the enter and back keys alone:
// some watches have no others, and the owner can lock the touchscreen during a session.
class VoiceView extends WatchUi.View {
    private var _ctrl as VoiceController;
    private var _details as Boolean = false;
    private var _dim as Boolean = false;
    private var _pressedDim as Boolean = false;
    private var _hasDrawn as Boolean = false;
    private var _dDetails as Boolean = false;
    private var _dMin as Number = -1;
    private var _dPhase as Number = -1;
    private var _dReason as Number = -1;
    private var _dLastEnd as Number = -1;
    private var _dInter as Boolean = false;
    private var _dLock as Boolean = false;
    private var _dLink as Boolean = false;
    private var _dLinked as Boolean = false;
    private var _dLat as Number = VoiceProto.TZ_UNSET;
    private var _dLon as Number = VoiceProto.TZ_UNSET;
    private var _dGlowEnded as Boolean = false;
    private var _dGlowHeld as Boolean = false;
    private var _dQuiet as Boolean = false;
    private var _dElap as Number = -1;
    private var _dHeld as Number = -1;
    private var _dPhone as Number = -1;
    private var _pairDay as Number = -1;
    private var _pair as Array<Float> = [390.0f, 1170.0f];

    public function initialize(ctrl as VoiceController) {
        View.initialize();
        _ctrl = ctrl;
    }

    public function showDetails(on as Boolean) as Void {
        _details = on;
        WatchUi.requestUpdate();
    }

    public function isDetails() as Boolean {
        return _details;
    }

    public function onShow() as Void {
        _hasDrawn = false;
    }

    private function elapsedBucket(sec as Number) as Number {
        var s = (sec < 0) ? 0 : sec;
        return (s < 60) ? s : (60 + s / 60);
    }

    private function heldBucket(heldSec as Number) as Number {
        if (heldSec < 0) {
            return -1;
        }
        if (heldSec == 0) {
            return 0;
        }
        var m = (heldSec + 30) / 60;
        return (m < 1) ? 1 : (m + 1);
    }

    private function phoneBucket(agoSec as Number) as Number {
        if (agoSec < 0) {
            return agoSec;
        }
        if (agoSec < 120) {
            return 0;
        }
        if (agoSec < 3600) {
            return 1 + (agoSec / 60);
        }
        return 100 + (agoSec / 3600);
    }

    // True when a redraw would change the screen. Zero heap allocations on steady-state 1 Hz checks.
    // A dimmed screen always counts: the watch can dim before it tells the app, and the full face must not stay up.
    public function isStale() as Boolean {
        if (!_hasDrawn || style() == SunArc.STYLE_DIM) {
            return true;
        }
        if (_dDetails != _details) {
            return true;
        }
        var min = SunArc.nowMinute().toNumber();
        var phase = _ctrl.currentPhase();
        var reason = _ctrl.currentReason();
        var lastEnd = _ctrl.effectiveLastEnd();
        var inter = _ctrl.isInterrupted();
        var engaged = phase != VoiceProto.PHASE_READY;
        var lock = _ctrl.isTouchLocked() && engaged;
        var link = _ctrl.cachedPhoneConnected();
        var linked = _ctrl.isPhoneLinked();
        var lat = _ctrl.tzLatRaw();
        var lon = _ctrl.tzLonRaw();
        if (min != _dMin || phase != _dPhase || reason != _dReason || lastEnd != _dLastEnd ||
            inter != _dInter || lock != _dLock || link != _dLink || linked != _dLinked ||
            lat != _dLat || lon != _dLon) {
            return true;
        }
        if (!_details) {
            return false;
        }
        var now = Time.now().value();
        var startEp = _ctrl.sessionStartEpoch();
        var elap = (startEp > 0 && now >= startEp) ? (now - startEp) : 0;
        var heldSec = (_ctrl.pendingCount() * 9050) / 3700;
        var glowHeld = _ctrl.isGlowHeld();
        var glowEnded = _ctrl.isGlowEnded();
        var agoSec = -1;
        if (linked) {
            var ackEp = _ctrl.lastPhoneAckEpoch();
            agoSec = (ackEp > 0 && now >= ackEp) ? (now - ackEp) : -2;
        }
        var quiet = (heldSec > 0 || glowHeld) && agoSec > 1800;
        return glowEnded != _dGlowEnded || glowHeld != _dGlowHeld || quiet != _dQuiet ||
            elapsedBucket(elap) != _dElap || heldBucket(heldSec) != _dHeld || phoneBucket(agoSec) != _dPhone;
    }

    // During a session the details are a quick look: they close when the screen dims.
    public function onPowerChanged(high as Boolean) as Void {
        _dim = !high;
        _pressedDim = false;
        if (_dim && _details && _ctrl.currentPhase() != VoiceProto.PHASE_READY) {
            showDetails(false);
        }
    }

    // A dimmed screen shows no controls, so touches do nothing until they are back in view.
    public function ignoresTouch() as Boolean {
        return _dim;
    }

    // The first key press on a dimmed screen only wakes it. The next one always acts: some watches
    // are set not to light up for a key, and stop must still work.
    public function takesWakePress() as Boolean {
        var wake = _dim && !_pressedDim;
        _pressedDim = _dim;
        return wake;
    }

    protected function style() as SunArc.Style {
        if (!(System has :getDisplayMode)) {
            return SunArc.STYLE_OUTLINE;
        }
        return System.getDisplayMode() == System.DISPLAY_MODE_HIGH_POWER ? SunArc.STYLE_FULL : SunArc.STYLE_DIM;
    }

    // Sunrise and sunset, recomputed once a day and whenever the point changes.
    private function pair(snap as VoiceSnapshot) as Array<Float> {
        var day = Time.today().value() / 86400;
        var point = FaceSource.sunPoint(snap);
        var key = day + (point != null ? point[0] * 7 + point[1] : 0);
        if (key != _pairDay) {
            _pair = SunArc.solarPair(point, null);
            _pairDay = key;
        }
        return _pair;
    }

    public function onUpdate(dc as Graphics.Dc) as Void {
        _hasDrawn = false;
        if (System has :getDisplayMode && System.getDisplayMode() == System.DISPLAY_MODE_OFF) {
            return;
        }
        var st = style();
        var snap = _ctrl.getSnapshot();
        var minute = SunArc.nowMinute();
        SunArc.draw(dc, st, minute, pair(snap));
        if (st == SunArc.STYLE_DIM) {
            return;
        }
        _dim = false;
        var f = FaceSource.facts(snap);
        if (_details) {
            FaceDraw.details(dc, f);
        } else {
            FaceDraw.first(dc, f);
        }
        _dDetails = _details;
        _dMin = minute.toNumber();
        _dPhase = snap.phase;
        _dReason = snap.reason;
        _dLastEnd = snap.lastEnd;
        _dInter = snap.interrupted;
        _dLock = f.touchLocked;
        _dLink = snap.phoneLink;
        _dLinked = snap.phoneLinked;
        _dLat = (snap.tzLat100 != null) ? (snap.tzLat100 as Number) : VoiceProto.TZ_UNSET;
        _dLon = (snap.tzLon100 != null) ? (snap.tzLon100 as Number) : VoiceProto.TZ_UNSET;
        _dGlowEnded = f.glowEnded;
        _dGlowHeld = f.glowHeld;
        _dQuiet = f.quietPhone();
        _dElap = elapsedBucket(f.elapsedSec);
        _dHeld = heldBucket(f.heldSec);
        _dPhone = phoneBucket(f.phoneAgoSec);
        _hasDrawn = true;
    }
}

// onSelect and onBack stay unhandled on purpose: they fold a key press together with a tap or a
// right swipe. Left alone, each arrives here as what it was: onKey, onTap or onSwipe.
class VoiceInputDelegate extends WatchUi.BehaviorDelegate {
    private var _ctrl as VoiceController;
    private var _view as VoiceView;
    private var _finger as Finger;

    public function initialize(ctrl as VoiceController, view as VoiceView) {
        BehaviorDelegate.initialize();
        _finger = new Finger();
        _ctrl = ctrl;
        _view = view;
    }

    private function facts() as FaceFacts {
        return FaceSource.facts(_ctrl.getSnapshot());
    }

    public function onKey(evt as WatchUi.KeyEvent) as Boolean {
        return press(evt.getKey());
    }

    public function onTap(evt as WatchUi.ClickEvent) as Boolean {
        var at = evt.getCoordinates();
        return touch(at[0], at[1]);
    }

    public function onSwipe(evt as WatchUi.SwipeEvent) as Boolean {
        return swipe(evt.getDirection());
    }

    public function press(key as Number) as Boolean {
        if (key != WatchUi.KEY_ENTER && key != WatchUi.KEY_ESC) {
            return false;
        }
        if (_view.takesWakePress()) {
            return true;
        }
        return key == WatchUi.KEY_ENTER ? enter() : back();
    }

    public function touch(x as Number, y as Number) as Boolean {
        return _view.ignoresTouch() ? true : tap(x, y);
    }

    // A sleeve can swipe right, so during a session the swipe itself never stops it or leaves. Some
    // watches report a right swipe as the BACK key instead; locking the touchscreen covers those.
    public function swipe(direction as Number) as Boolean {
        if (direction != WatchUi.SWIPE_RIGHT) {
            return false;
        }
        if (_view.ignoresTouch()) {
            return true;
        }
        if (_view.isDetails()) {
            leaveDetails();
            return true;
        }
        return facts().engaged();
    }

    public function enter() as Boolean {
        var f = facts();
        if (_view.isDetails()) {
            if (f.linkLive()) {
                _ctrl.requestLinkPhone();
            } else {
                leaveDetails();
            }
        } else if (f.keyLive(true)) {
            perform(f.top());
        }
        return true;
    }

    // False only when there is nothing to do here, which lets the watch leave the app. During a
    // session it is always handled: on some watches leaving ends the session.
    public function back() as Boolean {
        if (_view.isDetails()) {
            leaveDetails();
            return true;
        }
        var f = facts();
        if (f.keyLive(false)) {
            perform(f.bottom());
        }
        return f.engaged();
    }

    public function tap(x as Number, y as Number) as Boolean {
        var f = facts();
        if (_view.isDetails()) {
            if (f.linkLive() && FaceDraw.hitsLink(y)) {
                _ctrl.requestLinkPhone();
            } else {
                leaveDetails();
            }
        } else if (f.pillLive(true) && FaceDraw.hitsPill(true, x, y)) {
            perform(f.top());
        } else if (f.pillLive(false) && FaceDraw.hitsPill(false, x, y)) {
            perform(f.bottom());
        }
        return true;
    }

    private function perform(control as Number) as Void {
        switch (control) {
            case Face.CONTROL_START:
                _ctrl.start();
                break;
            case Face.CONTROL_LOCK:
                _ctrl.setTouchLock(true);
                break;
            case Face.CONTROL_UNLOCK:
                _ctrl.setTouchLock(false);
                break;
            case Face.CONTROL_STOP:
                _ctrl.stop();
                break;
            case Face.CONTROL_DETAILS:
                _view.showDetails(true);
                break;
        }
    }

    public function onNextPage() as Boolean {
        if (!_view.takesWakePress()) {
            _view.showDetails(true);
        }
        return true;
    }

    // The UP key, or a swipe down. Only the swipe opens a glow, and never from the details.
    public function onPreviousPage() as Boolean {
        pageBack(_finger.lifted() != null);
        return true;
    }

    // False, or the swipe never arrives.
    public function onDrag(evt as WatchUi.DragEvent) as Boolean {
        _finger.onDrag(evt);
        return false;
    }

    public function pageBack(swiped as Boolean) as Void {
        if (_view.takesWakePress()) {
            return;
        }
        var page = (swiped && !_view.isDetails()) ? _ctrl.openGlow() : null;
        if (page != null) {
            show(page);
        } else {
            leaveDetails();
        }
    }

    // A test has no screen to push it on.
    protected function show(page as GlowPage) as Void {
        WatchUi.pushView(page, new GlowPageDelegate(page), WatchUi.SLIDE_DOWN);
    }

    // Once the owner has read why the last session ended, the face goes back to start.
    private function leaveDetails() as Void {
        if (_view.isDetails() && !facts().engaged()) {
            _ctrl.dismissLastEndReason();
        }
        _view.showDetails(false);
    }

    public function onMenu() as Boolean {
        if (facts().linkLive()) {
            _ctrl.requestLinkPhone();
        }
        return true;
    }
}

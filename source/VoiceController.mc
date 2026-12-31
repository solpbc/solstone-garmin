// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Toybox.Application;
import Toybox.Attention;
import Toybox.Background;
import Toybox.Communications;
import Toybox.Lang;
import Toybox.System;
import Toybox.Time;
import Toybox.Timer;
import Toybox.WatchUi;

// Pure Foreground coordinator (never compiled into the 64 KB Background VM).
// Owns the single 250ms master Timer, Storage ring, Audio.Capture engine, FG half-duplex transport,
// session end-reason persistence, and read-only view state seam.
class VoiceController {
    private const COMPANION_LINK_URL as String = "https://go.solstone.app/garmin";
    private const LINK_CACHE_MS as Number = 1000;
    private const TICK_BUDGET_MS as Number = 60;
    private const TICK_HARD_MS as Number = 180;

    private var _launchBlockReason as Number;
    private var _ring as VoiceStorageRing;
    private var _capture as VoiceCaptureEngine;
    private var _tx as VoiceTransport;
    private var _glow as GlowStore;
    private var _glowTx as GlowSender;
    private var _mic as GlowMic;
    private var _kept as GlowKept;
    private var _page as WeakReference?;          // the glow page, which holds this controller
    private var _glowOpen as Boolean = false;     // until its end has been seen here
    private var _glowEnd as Number = VoiceProto.END_NONE; // why the last glow ended itself, until it is read
    private var _startHeld as Boolean = false;    // a recording waits for glow's microphone to be off
    private var _timer as Timer.Timer;

    private var _sessionStartMs as Number = 0;
    private var _sessionStartEpoch as Number = 0;
    private var _stopping as Boolean = false;
    private var _batStartPct as Number = 0;
    private var _uiTick as Number = 0;
    private var _highPower as Boolean = true;
    private var _phoneRegistered as Boolean = false;
    private var _touchDisabled as Boolean = false;
    private var _view as WeakReference?; // the view already holds this controller
    private var _lastEndReason as Number = VoiceProto.END_NONE;
    private var _lastEndEpoch as Number = 0;
    private var _phoneProtoVer as Number = -1;
    private var _phoneEverAcked as Number = 0;
    private var _lastPhoneAckEpoch as Number = 0;
    private var _tzLat100 as Number = VoiceProto.TZ_UNSET;
    private var _tzLon100 as Number = VoiceProto.TZ_UNSET;
    private var _statusEncOpts as { :offset as Number, :endianness as Lang.Endian };
    private var _sessionMetaDirty as Boolean = false;
    private var _fgMetaDirty as Boolean = false;
    private var _linkCached as Boolean = false;
    private var _linkCachedSeen as Boolean = false;
    private var _linkCachedMs as Number = 0;
    private var _flushPending as Boolean = false;
    private var _sealPersistDue as Boolean = false;
    private var _hbDue as Boolean = false;
    private var _refreshDue as Boolean = false;
    private var _tickDeferred as Boolean = false;

    public function initialize(launchBlockReason as Number) {
        _launchBlockReason = launchBlockReason;
        _statusEncOpts = { :offset => 0, :endianness => Lang.ENDIAN_BIG };
        _ring = new VoiceStorageRing();
        _capture = new VoiceCaptureEngine();
        _tx = new VoiceTransport();
        _glow = new GlowStore();
        _glowTx = new GlowSender(_glow);
        _ring.useGlow(_glow);
        _mic = new GlowMic(_glow, _capture, _ring);
        _kept = new GlowKept();
        _timer = new Timer.Timer();

        restoreSessionMeta();

        // Detect unclean previous exit (crash, watch reboot, OS eviction, palm cover, firmware update).
        // Record END_UNEXPECTED and reset fgActive=0 without ever auto-restarting audio capture.
        var fg = VoiceProto.readIntArray(VoiceProto.K_FG_META, 7);
        if (fg != null && fg[2] == 1) {
            _lastEndReason = VoiceProto.END_UNEXPECTED;
            _lastEndEpoch = (fg[6] > 0) ? fg[6] : Time.now().value();
            persistSessionMeta();
        }
        if (_ring.ackedSeq() >= 0 && _phoneEverAcked == 0) {
            _phoneEverAcked = 1;
            persistSessionMeta();
        }

        _tx.resetCursor(_ring.ackedSeq());
        _highPower = isDisplayHighPower();
        configureForegroundBindings();
        _ring.persistFgMeta(0, _ring.lastSegId(), _ring.lastSegEpoch());
        syncFaceState();
        queueLocalStatusFrame();
        _timer.start(method(:onMasterTick), 250, true);

        var stats = System.getSystemStats();
        VoiceProto.vlog("SV FG start head=" + _ring.headSeq() + " ack=" + _ring.ackedSeq() + " end=" + _lastEndReason + " free=" + stats.freeMemory);
    }

    public function createInitialView() as [WatchUi.Views] or [WatchUi.Views, WatchUi.InputDelegates] {
        var view = new VoiceView(self);
        _view = view.weak();
        return [view, new VoiceInputDelegate(self, view)];
    }

    // Overridden in unit tests for deterministic tick-budget and cache tests without wall-clock spinning.
    protected function timerMs() as Number { return System.getTimer(); }
    protected function readPhoneConnected() as Boolean { return System.getDeviceSettings().phoneConnected; }

    public function cachedPhoneConnected() as Boolean {
        var now = timerMs();
        if (!_linkCachedSeen || (now - _linkCachedMs) >= LINK_CACHE_MS || (now - _linkCachedMs) < 0) {
            _linkCached = readPhoneConnected();
            _linkCachedMs = now;
            _linkCachedSeen = true;
        }
        return _linkCached;
    }

    public function effectiveLastEnd() as Number {
        return (_glowEnd == VoiceProto.END_NONE) ? _lastEndReason : (_glow.isOwing() ? VoiceProto.END_STORAGE_FULL : _glowEnd);
    }

    public function sessionStartEpoch() as Number {
        return (_sessionStartEpoch > 0 && _capture.isRecording()) ? _sessionStartEpoch : 0;
    }

    public function lastPhoneAckEpoch() as Number { return _lastPhoneAckEpoch; }
    public function tzLatRaw() as Number { return _tzLat100; }
    public function tzLonRaw() as Number { return _tzLon100; }
    public function isGlowHeld() as Boolean { return _glow.isReady() && _glow.isWaiting(); }
    public function isGlowEnded() as Boolean {
        return _glowEnd != VoiceProto.END_NONE && _mic.isWhole() && !_mic.isBusy() && !_glow.isOwing();
    }

    // Single read-only view snapshot for WatchUi layer (never exposes Capture, Storage, or Communications)
    public function getSnapshot() as VoiceSnapshot {
        var pending = _ring.pendingCount();
        var heldSec = (pending * 9050) / 3700;
        var startEp = (_sessionStartEpoch > 0 && _capture.isRecording()) ? _sessionStartEpoch : null;
        var phoneEp = (_lastPhoneAckEpoch > 0) ? _lastPhoneAckEpoch : null;
        var tzLat = (_tzLat100 != VoiceProto.TZ_UNSET) ? _tzLat100 : null;
        var tzLon = (_tzLon100 != VoiceProto.TZ_UNSET) ? _tzLon100 : null;
        return new VoiceSnapshot(
            currentPhase(),
            currentReason(),
            effectiveLastEnd(),
            _lastEndEpoch,
            startEp,
            heldSec,
            VoiceProto.HOLD_CAP_SEC,
            pending,
            cachedPhoneConnected(),
            isPhoneLinked(),
            phoneEp,
            tzLat,
            tzLon,
            _touchDisabled,
            _capture.isInterrupted(),
            _launchBlockReason,
            isGlowHeld(),
            isGlowEnded()
        );
    }

    public function currentPhase() as Number {
        if (_stopping) {
            return VoiceProto.PHASE_STOPPING;
        }
        if (_startHeld) {
            return VoiceProto.PHASE_STARTING;
        }
        if (_capture.hasLiveAudio()) {
            return VoiceProto.PHASE_ACTIVE;
        }
        if (_capture.isStarting()) {
            return VoiceProto.PHASE_STARTING;
        }
        if (_capture.isRecording()) {
            return _capture.sessionHasAudio() ? VoiceProto.PHASE_ACTIVE : VoiceProto.PHASE_STARTING;
        }
        return VoiceProto.PHASE_READY;
    }

    // Worst-first single attention reason
    public function currentReason() as Number {
        if (_launchBlockReason != VoiceProto.LAUNCH_OK) {
            return VoiceProto.REASON_TIMEOUT_LAUNCH;
        }
        if (_lastEndReason == VoiceProto.END_MIC_DENIED && !_capture.isRecording()) {
            return VoiceProto.REASON_MIC_PERMISSION;
        }
        if (_ring.isFull()) {
            return VoiceProto.REASON_STORAGE_FULL;
        }
        if (_capture.isStalled()) {
            return VoiceProto.REASON_MIC_STALLED;
        }
        var mm = phoneProtoMismatch();
        if (mm > 0) {
            return VoiceProto.REASON_WATCH_TOO_OLD;
        }
        if (mm < 0) {
            return VoiceProto.REASON_PHONE_TOO_OLD;
        }
        return VoiceProto.REASON_NONE;
    }

    public function lastPhoneEpoch() as Number? { return (_lastPhoneAckEpoch > 0) ? _lastPhoneAckEpoch : null; }
    public function tzLat100() as Number? { return (_tzLat100 != VoiceProto.TZ_UNSET) ? _tzLat100 : null; }
    public function tzLon100() as Number? { return (_tzLon100 != VoiceProto.TZ_UNSET) ? _tzLon100 : null; }

    // Delegate actions for WatchUi layer
    public function start() as Boolean {
        if (_launchBlockReason != VoiceProto.LAUNCH_OK || _capture.isRecording() || _startHeld || _mic.isOpen()) {
            return false;
        }
        if (_mic.isBusy()) {
            _startHeld = true;
            syncFaceState();
            requestUiRefresh();
            return true;
        }
        return startRecording();
    }

    public function stop() as Void {
        if (_startHeld) {
            _startHeld = false;
            syncFaceState();
            requestUiRefresh();
            return;
        }
        if (_capture.isRecording() && !_stopping) {
            stopRecording(VoiceProto.END_USER_STOP);
        }
    }

    public function setTouchLock(locked as Boolean) as Void {
        setTouchEnabled(!locked);
        requestUiRefresh();
    }

    // Read-only state seam for WatchUi View / Glance / Complication layers
    public function isTimeoutLaunch() as Boolean { return _launchBlockReason != VoiceProto.LAUNCH_OK; }
    public function launchBlockReason() as Number { return _launchBlockReason; }
    public function isRecording() as Boolean { return _capture.isRecording(); }
    public function hasLiveAudio() as Boolean { return _capture.hasLiveAudio(); }
    public function isStarting() as Boolean { return _capture.isStarting(); }
    public function isInterrupted() as Boolean { return _capture.isInterrupted(); }
    public function isStalled() as Boolean { return _capture.isStalled(); }
    public function isStorageFull() as Boolean { return _ring.isFull(); }
    public function lastCaptureError() as Number { return _capture.lastError(); }
    public function lastEndReason() as Number { return _lastEndReason; }
    public function lastEndEpoch() as Number { return _lastEndEpoch; }
    public function segId() as Number { return _capture.segId(); }
    public function segsCompleted() as Number { return _capture.segsCompleted(); }
    public function pendingCount() as Number { return _ring.pendingCount(); }
    public function headSeq() as Number { return _ring.headSeq(); }
    public function ackedSeq() as Number { return _ring.ackedSeq(); }
    public function bgWakeCount() as Number { return _ring.bgWakeCount(); }
    public function isTouchLocked() as Boolean { return _touchDisabled; }
    public function phoneConnected() as Boolean { return System.getDeviceSettings().phoneConnected; }
    public function isPhoneLinked() as Boolean { return (_phoneEverAcked != 0) || (_ring.ackedSeq() >= 0); }

    // Returns -1 if phone is older than watch protocol, +1 if watch is older than phone, 0 if matching or unknown
    public function phoneProtoMismatch() as Number {
        if (_phoneProtoVer < 0) {
            return 0;
        }
        if (_phoneProtoVer < VoiceProto.PROTO_VERSION) {
            return -1;
        }
        if (_phoneProtoVer > VoiceProto.PROTO_VERSION) {
            return 1;
        }
        return 0;
    }

    public function elapsedSec() as Number {
        if (!_capture.isRecording() || _sessionStartMs == 0) {
            return 0;
        }
        var dt = System.getTimer() - _sessionStartMs;
        return (dt > 0) ? (dt / 1000) : 0;
    }

    public function dismissLastEndReason() as Void {
        _glowEnd = VoiceProto.END_NONE;
        if (_lastEndReason != VoiceProto.END_NONE) {
            _lastEndReason = VoiceProto.END_NONE;
            _lastEndEpoch = 0;
            persistSessionMeta();
            syncFaceState();
            requestUiRefresh();
        }
    }

    // Owner-initiated one-time companion activation link (never called automatically in background)
    public function requestLinkPhone() as Boolean {
        if (!System.getDeviceSettings().phoneConnected) {
            return false;
        }
        try {
            Communications.openWebPage(COMPANION_LINK_URL, null, null);
            return true;
        } catch (_) {}
        return false;
    }

    public function onAppInactive() as Void {
        _capture.onAppInactive();
        requestUiRefresh();
    }

    public function onAppActive() as Void {
        var wasRecording = _capture.isRecording();
        _capture.onAppActive();
        if (wasRecording && !_capture.isRecording()) {
            // The microphone did not come back: end the session here, which also turns touch back on.
            finalizeStoppedSession(_capture.stopEndReason());
            return;
        }
        requestUiRefresh();
    }

    // The ring finished a restore or a closing slab it had to put off.
    private function retryDeferred(force as Boolean) as Void {
        var wasHeld = _ring.isHeld();
        if (_ring.retryDeferred(force)) {
            if (wasHeld) {
                queueLocalStatusFrame(); // the launch frame did not know what is waiting
            }
            if (_capture.isRecording()) {
                _ring.persistFgMeta(1, _capture.segId(), _capture.segEpoch());
            } else {
                _ring.persistFgMeta(0, _ring.lastSegId(), _ring.lastSegEpoch());
            }
        }
    }

    private function startRecording() as Boolean {
        retryDeferred(true);
        _ring.syncBgAck();
        _ring.reclaimDeliveredOnIdle(_capture.segId(), _capture.segEpoch());
        if (_ring.isHeld() && !_ring.isFull()) {
            return false; // still finding its place, for a moment; the next press starts
        }
        if (_ring.isFull() || _ring.owesClosing()) {
            recordEndReason(VoiceProto.END_STORAGE_FULL);
            syncFaceState();
            requestUiRefresh();
            return false;
        }

        _glowEnd = VoiceProto.END_NONE;
        _lastEndReason = VoiceProto.END_NONE;
        _lastEndEpoch = 0;
        persistSessionMeta();

        _sessionStartMs = System.getTimer();
        _sessionStartEpoch = Time.now().value();
        _stopping = false;
        _batStartPct = System.getSystemStats().battery.toNumber();

        // Monotonic segment id persisted across restarts/crashes (never reuse a crashed segId)
        var nextSeg = _ring.lastSegId() + 1;

        configureForegroundBindings();

        // Ordinary recorder is about to initialize Audio.Capture; ensure glow re-initializes next time.
        _mic.forgetSetup();
        var started = _capture.startSession(nextSeg);
        if (started) {
            _ring.persistFgMeta(1, _capture.segId(), _capture.segEpoch());
            // Keep the 5-minute background temporal wake disarmed during active Audio.Capture
            // (configureForegroundBindings already deleted it) so the 64 KB background VM never
            // competes with foreground capture and Storage writes. shutdown() arms background
            // drain whenever waiting slabs remain after the app closes.
        } else {
            _sessionStartEpoch = 0;
            var reason = _capture.stopEndReason();
            recordEndReason((reason != VoiceProto.END_NONE) ? reason : VoiceProto.END_MIC_DENIED);
        }
        syncFaceState();
        requestUiRefresh();
        return started;
    }

    private function stopRecording(reason as Number) as Void {
        _stopping = true;
        syncFaceState();
        _capture.stopSession(reason);
        if (!_capture.isRecording()) {
            finalizeStoppedSession(reason);
        } else {
            requestUiRefresh();
        }
    }

    private function finalizeStoppedSession(reason as Number) as Void {
        _stopping = false;
        _sessionStartEpoch = 0;
        _mic.restFirst();
        setTouchEnabled(true);
        recordEndReason(reason);
        _ring.persistFgMeta(0, _capture.segId(), _capture.segEpoch());
        _fgMetaDirty = false;
        syncFaceState();
        persistHealthAndQueueStatus();
        requestUiRefresh();
    }

    // ---- glow ----

    // Only what the page itself uses.
    public function glowMic() as GlowMic { return _mic; }
    public function glowKept() as GlowKept { return _kept; }

    // Whether the page may open: glow is enabled in this build, the phone says there is glow, what is kept belongs
    // to its journal, and nothing else has the microphone or is about to.
    public function canOpenGlow() as Boolean {
        if (!isGlowEnabled()) {
            return false;
        }
        var offer = _glowTx.offer();
        return _launchBlockReason == VoiceProto.LAUNCH_OK && currentPhase() == VoiceProto.PHASE_READY && !_mic.isOpen()
            && offer != null && (offer[0] as Number) == 1 && _kept.isOf(offer[3] as String)
            && _glow.room() != GlowStore.ROOM_NOT_READY;
    }

    // Null when it can't open.
    public function openGlow() as GlowPage? {
        if (!canOpenGlow()) {
            return null;
        }
        _glowEnd = VoiceProto.END_NONE;
        _mic.open(false); // the page asks for the microphone once it can be seen
        var page = newPage((_glowTx.offer() as Array<Object>)[2] as String);
        _page = page.weak();
        _glowOpen = true;
        return page;
    }

    protected function newPage(scene as String) as GlowPage { return new GlowPage(self, scene); }
    protected function isGlowEnabled() as Boolean { return GLOW_ENABLED; }
    protected function hasGlowVoice() as Boolean { return GLOW_HAS_VOICE; }

    public function glowNoVoice() as GlowPage.NoVoice {
        var offer = _glowTx.offer();
        if (!hasGlowVoice()) {
            return GlowPage.NO_VOICE_WATCH;
        }
        if (offer == null || (offer[1] as Number) != 1) {
            return GlowPage.NO_VOICE_JOURNAL;
        }
        var room = _glow.room();
        if (room == GlowStore.ROOM_VOICE) {
            return GlowPage.HAS_VOICE;
        }
        return (room == GlowStore.ROOM_NOTE) ? GlowPage.NO_VOICE_ROOM : GlowPage.NO_ROOM;
    }

    private function glowPage() as GlowPage? {
        var ref = _page;
        return (ref != null) ? ref.get() as GlowPage? : null;
    }

    private function glowTick() as Void {
        _mic.tick();
        var page = glowPage();
        if (page != null) {
            page.tick();
        }
        var offer = _glowTx.offer();
        var follows = offer == null || _kept.isOf(offer[3] as String);
        if (_mic.isOpen() && page == null) {
            _mic.close(); // no page, no glow, whatever took it away
        } else if (_mic.isOpen() && page != null && !follows) {
            page.leave(); // it belongs to the journal of before
        }
        // Storage can refuse the last of it after the owner has closed it.
        if (_glowOpen && !_mic.isOpen() && (_mic.ended() != GlowMic.END_NONE || !_mic.isBusy())) {
            _glowOpen = false;
            onGlowClosed();
        }
        if (_startHeld && !_mic.isBusy() && (!_ring.isHeld() || _ring.isFull())) {
            _startHeld = false;
            startRecording();
        }
        if (!isGlowEnabled() || offer == null || _mic.isOpen()) {
            return;
        }
        var words = _glowTx.words();
        if (!follows) {
            if (_uiTick % 4 == 0 && _kept.follow(offer[3] as String)) {
                _glowTx.forgetWords();
            }
            return;
        }
        if (!(offer[4] as String).equals(_kept.revision())) {
            words.want(offer[4] as String);
        }
        var got = words.take();
        if (got != null) {
            _kept.keepWords(got[0] as String, got[1] as GlowRaw);
        }
    }

    // By the owner, or by itself. Then the owner has to know.
    private function onGlowClosed() as Void {
        if (_mic.ended() == GlowMic.END_NONE) {
            return;
        }
        _glowEnd = (_mic.ended() == GlowMic.END_FALTERED) ? VoiceProto.END_MIC_ERROR : VoiceProto.END_STORAGE_FULL;
        var page = glowPage();
        if (page != null) {
            page.leave();
        }
        buzz();
        requestUiRefresh();
    }

    // A test counts them.
    protected function buzz() as Void {
        if (Attention has :vibrate) {
            Attention.vibrate([new Attention.VibeProfile(75, 500)]);
        }
    }

    private function syncFaceState() as Void {
        var startEp = (_capture.isRecording() && _sessionStartEpoch > 0) ? _sessionStartEpoch : 0;
        _ring.writeFaceState(currentPhase(), currentReason(), _lastEndReason, startEp);
    }

    private function recordEndReason(reason as Number) as Void {
        _lastEndReason = reason;
        _lastEndEpoch = Time.now().value();
        persistSessionMeta();
    }

    private function restoreSessionMeta() as Void {
        var sm = VoiceProto.readIntArray(VoiceProto.K_SESSION_META, 7);
        if (sm != null) {
            _lastEndReason = sm[0];
            _lastEndEpoch = sm[1];
            _phoneProtoVer = sm[2];
            _phoneEverAcked = sm[3];
            _lastPhoneAckEpoch = sm[4];
            _tzLat100 = sm[5];
            _tzLon100 = sm[6];
        }
    }

    private function persistSessionMeta() as Void {
        var sm = [
            _lastEndReason,
            _lastEndEpoch,
            _phoneProtoVer,
            _phoneEverAcked,
            _lastPhoneAckEpoch,
            _tzLat100,
            _tzLon100
        ] as Array<Number>;
        VoiceProto.writeIntArray(VoiceProto.K_SESSION_META, sm);
        _sessionMetaDirty = false;
    }

    private function configureForegroundBindings() as Void {
        disarmBackgroundTemporal();
        if (!_phoneRegistered) {
            try {
                Communications.registerForPhoneAppMessages(method(:onPhoneMessage));
                Communications.registerForPhoneAppMessageErrors(method(:onPhoneMessageError));
                _phoneRegistered = true;
            } catch (_) {}
        }
    }

    private function armBackgroundDrain() as Void {
        try {
            Background.registerForTemporalEvent(new Time.Duration(300));
        } catch (_) {}
        try {
            Background.registerForPhoneAppMessageEvent();
        } catch (_) {}
    }

    private function disarmBackgroundTemporal() as Void {
        try {
            Background.deleteTemporalEvent();
        } catch (_) {}
    }

    private function setTouchEnabled(enabled as Boolean) as Void {
        if (enabled && !_touchDisabled) {
            return;
        }
        if (!enabled && _touchDisabled) {
            return;
        }
        try {
            if (WatchUi has :configureTouchEvents) {
                WatchUi.configureTouchEvents({ :enabled => enabled });
                _touchDisabled = !enabled;
            }
        } catch (_) {}
        if (enabled) {
            // Even if the watch refused: back must go on to stop, not try to unlock again.
            _touchDisabled = false;
        }
    }

    // Strictly RAM-only inside BLE PhoneAppMessage callback: ZERO Storage I/O and ZERO Storage.clearValues() here.
    public function onPhoneMessage(msg as Communications.PhoneAppMessage) as Void {
        _tx.onHeard();
        if (GlowProto.isGlow(msg.data)) {
            _glowTx.onPhoneData(msg.data);
            return;
        }
        if (_tx.onPhoneMessage(msg, _ring)) {
            var ver = _tx.lastPhoneProtoVer();
            var ackEp = _tx.lastAckEpoch();
            var tzLat = _tx.lastTzLat100();
            var tzLon = _tx.lastTzLon100();
            if (ver >= 0 && ver != _phoneProtoVer) {
                _phoneProtoVer = ver;
                _sessionMetaDirty = true;
            }
            if (ackEp > _lastPhoneAckEpoch) {
                _lastPhoneAckEpoch = ackEp;
                _sessionMetaDirty = true;
            }
            if (tzLat != VoiceProto.TZ_UNSET && (tzLat != _tzLat100 || tzLon != _tzLon100)) {
                _tzLat100 = tzLat;
                _tzLon100 = tzLon;
                _sessionMetaDirty = true;
            }
            if (_phoneEverAcked == 0 && ackEp > 0) {
                _phoneEverAcked = 1;
                _sessionMetaDirty = true;
            }
            _fgMetaDirty = true; // the next once-a-second check redraws if this changed the screen
        }
    }

    public function onPhoneMessageError(err as Communications.PhoneAppMessageError) as Void {
        _tx.onPhoneMsgError();
        VoiceProto.vlog("SV phoneMsgErr");
    }

    public function onBackgroundData(data as Application.PersistableType) as Void {
        _ring.syncBgAck();
        _glow.syncBackground();
        var sessionDirty = false;
        if (data instanceof Dictionary) {
            var d = data as Dictionary;
            var rawA = d["a"];
            // The wake saved this ack before it ended, and syncBgAck() has just read and checked it.
            if (rawA instanceof Number && (rawA as Number) >= 0 && _phoneEverAcked == 0) {
                _phoneEverAcked = 1;
                sessionDirty = true;
            }
            var rawT = d["t"];
            if (rawT instanceof Number) {
                var ackEp = rawT as Number;
                if (ackEp > _lastPhoneAckEpoch) {
                    _lastPhoneAckEpoch = ackEp;
                    sessionDirty = true;
                }
            }
            var tz = VoiceProto.parseAckTzPoint(d);
            if (tz != null && (tz[0] != _tzLat100 || tz[1] != _tzLon100)) {
                _tzLat100 = tz[0];
                _tzLon100 = tz[1];
                sessionDirty = true;
            }
        }
        if (sessionDirty) {
            persistSessionMeta();
        }
        _tx.resetCursor(_ring.ackedSeq());
        syncFaceState();
        requestUiRefresh();
    }

    public function onStorageChanged() as Void {
        _ring.syncBgAck();
        _glow.syncBackground();
        requestUiRefresh();
    }

    private function isDisplayHighPower() as Boolean {
        if (System has :getDisplayMode) {
            return System.getDisplayMode() == System.DISPLAY_MODE_HIGH_POWER;
        }
        return true;
    }

    public function onDisplayModeChanged() as Void {
        applyHighPower(isDisplayHighPower());
    }

    public function applyHighPower(high as Boolean) as Void {
        _highPower = high;
        var ref = _view;
        var view = ref != null ? ref.get() as VoiceView? : null;
        if (view != null) {
            view.onPowerChanged(high);
        }
        var page = glowPage();
        if (page != null) {
            page.onPowerChanged(high);
        }
        if (high) {
            WatchUi.requestUpdate();
        }
    }

    public function onMasterTick() as Void {
        var t0 = timerMs();
        var wasRecording = _capture.isRecording();
        var segSealed = _capture.tick(_ring);

        if (wasRecording && !_capture.isRecording()) {
            var endR = _capture.stopEndReason();
            if (endR == VoiceProto.END_NONE) {
                endR = _ring.isFull() ? VoiceProto.END_STORAGE_FULL : VoiceProto.END_USER_STOP;
            }
            finalizeStoppedSession(endR);
        }
        retryDeferred(false);
        glowTick();
        _glow.inUse = _mic.isOpen() || _mic.isBusy();
        _glow.tick(false);
        syncFaceState();

        // Latch edge and modulo work before checking the tick budget so nothing is silently dropped.
        if (segSealed) {
            _flushPending = true;
            _sealPersistDue = true;
        }
        _uiTick++;
        if ((_uiTick % 240 == 0) && (_capture.isRecording() || _fgMetaDirty)) {
            _hbDue = true;
        }
        if (_highPower && (_uiTick % 4 == 0)) {
            _refreshDue = true;
        }

        var dt = timerMs() - t0;
        var overBudget = dt >= TICK_BUDGET_MS;
        if (overBudget) {
            if (_tickDeferred && dt < TICK_HARD_MS) {
                var batchOnlyD = _capture.isRecording() && !_flushPending && !_ring.needsCompaction();
                _glowTx.takeTurns(_tx, _ring, batchOnlyD, _capture.isRecording() || _mic.isOpen());
                _flushPending = false;
                _tickDeferred = false;
            } else {
                _tickDeferred = true;
            }
            return;
        }

        // Strictly off-callback compaction: only on the 250ms master timer when BLE transport is idle and ring is empty
        if (_tx.isIdle() && _ring.pendingCount() == 0 && _ring.needsCompaction() && !_mic.isOpen() && !_mic.isBusy()) {
            if (_sessionMetaDirty) {
                persistSessionMeta();
            }
            _ring.maybeCompactIfEmpty(_capture.isRecording() ? 1 : 0, _capture.segId(), _capture.segEpoch());
            if (!_ring.needsCompaction()) {
                _fgMetaDirty = false;
            }
        }

        // Batch into K=8 bursts while recording; flush down to 0 on segment seal, stop, or compaction
        var batchOnly = _capture.isRecording() && !_flushPending && !_ring.needsCompaction();
        _glowTx.takeTurns(_tx, _ring, batchOnly, _capture.isRecording() || _mic.isOpen());
        _flushPending = false;
        _tickDeferred = false;

        if (_sealPersistDue) {
            _sealPersistDue = false;
            if (_sessionMetaDirty) {
                persistSessionMeta();
            }
            if (_capture.isRecording()) {
                if (_ring.persistFgMeta(1, _capture.segId(), _capture.segEpoch())) {
                    _fgMetaDirty = false;
                }
            }
            persistHealthAndQueueStatus();
        }
        // Keep K_FG_META[6] heartbeat fresh every 60s while recording (or flush dirty ACK cursor when idle)
        if (_hbDue) {
            if (_ring.persistFgMeta(_capture.isRecording() ? 1 : 0, _capture.segId(), _capture.segEpoch())) {
                _hbDue = false;
                _fgMetaDirty = false;
            }
        }

        if (_refreshDue) {
            _refreshDue = false;
            if (_highPower) {
                refreshIfStale();
            }
        }
    }

    // Once a second: draw only when the screen would look different. MIP screens never dim, so
    // drawing every second would run for the whole session.
    private function refreshIfStale() as Void {
        var ref = _view;
        var view = ref != null ? ref.get() as VoiceView? : null;
        if (view != null && !_mic.isOpen() && view.isStale()) {
            WatchUi.requestUpdate();
        }
    }

    private function queueLocalStatusFrame() as Void {
        var st = System.getSystemStats();
        var batPct = st.battery.toNumber();
        var freeKb = st.freeMemory / 1024;
        var sFlags = (st.charging ? 1 : 0) |
                     (_capture.isStalled() ? 2 : 0) |
                     (_ring.isFull() ? 4 : 0) |
                     (_capture.hasLiveAudio() ? 8 : 0) |
                     (_capture.isInterrupted() ? 16 : 0);
        var frame = VoiceProto.buildStatusFrame(
            batPct, _capture.segId(), freeKb,
            _ring.writeMaxMs(), _capture.droppedChunks(),
            _ring.bgWakeCount(), _ring.resetCount(),
            _tx.totalTxErr(), _ring.pendingCount(),
            sFlags, _lastEndReason, _statusEncOpts
        );
        _tx.queueStatus(frame);
    }

    private function persistHealthAndQueueStatus() as Void {
        var health = [
            _batStartPct,
            _capture.segsCompleted(),
            _ring.writeMaxMs(),
            _ring.writeCount(),
            _capture.isStalled() ? 1 : 0,
            VoiceProto.MODE_FG_BURST
        ] as Array<Number>;
        VoiceProto.writeIntArray(VoiceProto.K_HEALTH, health);
        queueLocalStatusFrame();
    }

    private function requestUiRefresh() as Void {
        if (_highPower) {
            WatchUi.requestUpdate();
        }
    }

    public function shutdown() as Void {
        _timer.stop();
        var wasRec = _capture.isRecording();
        _capture.closeNow(_ring);
        retryDeferred(true); // last chance for a closing slab Storage refused
        var page = glowPage();
        if (page != null) {
            page.stop();
        }
        var read = !_mic.isWhole() && !_glowOpen && _glowEnd == VoiceProto.END_NONE; // the owner knows of that loss
        _mic.finishNow();
        _glow.tick(true);
        if (_glow.isOwing() || (!_mic.isWhole() && !read)) {
            recordEndReason(VoiceProto.END_STORAGE_FULL); // what isn't stored goes with the app
        }
        if (wasRec && _lastEndReason == VoiceProto.END_NONE) {
            recordEndReason(VoiceProto.END_USER_STOP);
        }
        if (_sessionMetaDirty) {
            persistSessionMeta();
        }
        _sessionStartEpoch = 0;
        _stopping = false;
        setTouchEnabled(true);
        _ring.persistFgMeta(0, _capture.segId(), _capture.segEpoch());
        _fgMetaDirty = false;
        syncFaceState();
        persistHealthAndQueueStatus();

        if (_ring.pendingCount() > 0 || _glow.isWaiting()) {
            armBackgroundDrain();
        } else {
            disarmBackgroundTemporal();
        }
        VoiceProto.vlog("SV FG stop pending=" + _ring.pendingCount() + " maxW=" + _ring.writeMaxMs() + "ms");
    }

    (:debug)
    public function testUseHardware(capture as VoiceCaptureEngine, tx as VoiceTransport) as Void {
        _capture = capture;
        _tx = tx;
        _glowTx.testNoHello();
        _mic = new GlowMic(_glow, _capture, _ring);
    }

    (:debug)
    public function testUseGlow(glow as GlowStore, mic as GlowMic, glowTx as GlowSender) as Void {
        _glow = glow;
        _mic = mic;
        _glowTx = glowTx;
        _ring.useGlow(glow);
    }

    (:debug)
    public function testUseRing(ring as VoiceStorageRing) as Void {
        _ring = ring;
        _tx.resetCursor(ring.ackedSeq());
    }

    (:debug)
    public function testStopTimer() as Void {
        _timer.stop();
    }

    (:debug)
    public function testSetView(v as VoiceView) as Void {
        _view = v.weak();
    }
}

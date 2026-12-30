// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Toybox.Audio;
import Toybox.Audio.Capture;
import Toybox.Lang;
import Toybox.System;
import Toybox.Time;

// Tiny 3-method ISR-minimal Capture.Callbacks object — ZERO back-reference to app/controller,
// ZERO Storage I/O, ZERO BLE calls, ZERO Capture.* calls, ZERO allocations.
class VoiceCaptureCallbacks {
    private const CAP as Number = 32; // Power-of-2 ring (~16s of 500ms Opus chunks in RAM)
    public var ring as Array<ByteArray?>;
    public var rIdx as Number = 0;
    public var wIdx as Number = 0;
    public var dropped as Number = 0;
    public var completeFlag as Boolean = false;
    public var errFlag as Boolean = false;
    public var lastErr as Number = -1;

    public function initialize() {
        ring = new Array<ByteArray?>[CAP];
    }

    public function onData(audioData as ByteArray) as Void {
        try {
            var next = (wIdx + 1) & 31;
            if (next != rIdx) {
                ring[wIdx] = audioData;
                wIdx = next;
            } else {
                dropped++;
            }
        } catch (_) {}
    }

    public function onComplete() as Void {
        completeFlag = true;
    }

    public function onError(error as Capture.Error) as Void {
        lastErr = error as Number;
        errFlag = true;
    }

    public function pop() as ByteArray? {
        if (rIdx == wIdx) {
            return null;
        }
        var item = ring[rIdx];
        ring[rIdx] = null;
        rIdx = (rIdx + 1) & 31;
        return item;
    }

    public function hasPending() as Boolean { return rIdx != wIdx; }

    // Chunks with no open clip to belong to. Counted, never carried into the next clip.
    public function discardPending() as Void {
        while (rIdx != wIdx) {
            pop();
            dropped++;
        }
    }

    public function resetFlags() as Void {
        completeFlag = false;
        errFlag = false;
        lastErr = -1;
    }
}

// Timer-driven capture controller: initializes Audio.Capture ONCE per session and keeps capture
// running continuously across 5-minute segments by splitting standalone RFC 7845 Ogg Opus segments
// at Ogg page boundaries (avoiding firmware re-init churn; never calling Capture.* inside any callback).
class VoiceCaptureEngine {
    public enum CapState {
        CAP_IDLE,
        CAP_RUNNING,
        CAP_STOPPING,
        CAP_SETTLING,
        CAP_INTERRUPTED
    }

    private const STALL_TIMEOUT_MS as Number = 45000; // < 60s attention bound, > 20s flash pause margin
    private const RATE_WINDOW_MS as Number = 60000;   // 60s sliding byte-rate window for sub-realtime capture detection
    private const RATE_MIN_PCT as Number = 70;        // < 70% of nominal Opus byte rate flags degraded capture
    private const SHORT_AUDIO_TOLERANCE_MS as Number = 5000; // > 5s audio shortfall behind wall clock marks window short
    private const SHORT_PARTIAL_MAX_MS as Number = 297000;   // Cap clamped partial relMs so phone +2.5s rounding stays < 300s
    // The watch ends an app at 240,000 steps in one call, and the clip's end would go with it. In the simulator
    // 18 rewritten pages fit and 24 do not. Only the app closing with a long queue ever reaches this.
    private const CLOSE_MAX_PAGES as Number = 14;
    private const SEAL_MIN_PCT as Number = 85;        // Non-Ogg passthrough fallback: < 85% expected bytes forces partial seal
    private const SETTLE_MS as Number = 300;
    private const REINIT_SETTLE_MS as Number = 1000;
    private const STOP_TIMEOUT_MS as Number = 3000;
    private const INTERRUPT_RETRY_MS as Number = 2000;

    private var _cb as VoiceCaptureCallbacks;
    private var _ogg as VoiceOggSplitter;
    private var _state as CapState = CAP_IDLE;
    private var _initialized as Boolean = false;
    private var _rateKhz as Number = 16;

    private var _segId as Number = 0;
    private var _segEpoch as Number = 0;
    private var _tzOffsetMin as Number = 0;
    private var _segStartMs as Number = 0;
    private var _segBytes as Number = 0;
    private var _rateWinStarted as Boolean = false;
    private var _rateWinMs as Number = 0;
    private var _rateWinBytes as Number = 0;
    private var _sessionHasFirstChunk as Boolean = false;
    private var _segHasFirstChunk as Boolean = false;
    private var _lastChunkMs as Number = 0;
    private var _stateMs as Number = 0;
    private var _stalled as Boolean = false;
    private var _rateDegraded as Boolean = false;
    private var _interrupted as Boolean = false;
    private var _segRecoveryDone as Boolean = false;
    private var _segRefused as Boolean = false; // Storage refused a chunk: nothing later may join this clip after the hole
    private var _degradedStreak as Number = 0;
    private var _pendingReinit as Boolean = false;
    private var _reinitCount as Number = 0;
    private var _segSealedInTick as Boolean = false;
    private var _segsCompleted as Number = 0;
    private var _wantStopAll as Boolean = false;
    private var _stopEndReason as Number = VoiceProto.END_NONE;
    private var _lastFailureErr as Number = -1;

    public function initialize() {
        _cb = new VoiceCaptureCallbacks();
        _ogg = new VoiceOggSplitter();
    }

    public function getState() as CapState { return _state; }
    public function isRecording() as Boolean { return _state != CAP_IDLE; }
    public function sessionHasAudio() as Boolean { return _sessionHasFirstChunk; }
    public function hasLiveAudio() as Boolean {
        return (_state != CAP_IDLE) && !_wantStopAll && _sessionHasFirstChunk && !_stalled && !_rateDegraded && !_interrupted;
    }
    public function isStarting() as Boolean {
        return (_state != CAP_IDLE) && !_wantStopAll && !_sessionHasFirstChunk && !_stalled && !_rateDegraded && !_interrupted;
    }
    public function isInterrupted() as Boolean { return _interrupted; }
    public function isStalled() as Boolean { return _stalled || _rateDegraded; }
    public function isRateDegraded() as Boolean { return _rateDegraded; }
    public function segId() as Number { return _segId; }
    public function segEpoch() as Number { return _segEpoch; }
    public function segsCompleted() as Number { return _segsCompleted; }
    public function degradedStreak() as Number { return _degradedStreak; }
    public function reinitCount() as Number { return _reinitCount; }
    public function droppedChunks() as Number { return _cb.dropped; }
    public function lastError() as Number { return _lastFailureErr; }
    public function stopEndReason() as Number { return _stopEndReason; }

    public function nominalBytesPerSec() as Number {
        return (_rateKhz == 8) ? 2700 : 3600;
    }

    // Clamp reported segment duration to delivered audio duration when capture fell behind wall time.
    // Primary path uses exact RFC 7845 48 kHz Ogg Opus granule duration; byte-rate fallback runs only
    // when the splitter has no active Ogg granule state (e.g. non-Ogg passthrough).
    public function honestSegDurationMs(relMs as Number) as Number {
        var oggMs = _ogg.segAudioDurationMs();
        if (oggMs >= 0) {
            if (relMs > SHORT_AUDIO_TOLERANCE_MS && oggMs < (relMs - SHORT_AUDIO_TOLERANCE_MS)) {
                return (oggMs > SHORT_PARTIAL_MAX_MS) ? SHORT_PARTIAL_MAX_MS : oggMs;
            }
            return relMs;
        }
        var bps = nominalBytesPerSec();
        if (relMs >= 10000 && _segBytes > 0) {
            var sealMinBytes = (relMs / 1000) * ((bps * SEAL_MIN_PCT) / 100);
            if (_segBytes < sealMinBytes) {
                var estMs = ((_segBytes / bps) * 1000) + (((_segBytes % bps) * 1000) / bps);
                if (estMs > 0 && estMs < relMs) {
                    return (estMs > SHORT_PARTIAL_MAX_MS) ? SHORT_PARTIAL_MAX_MS : estMs;
                }
            }
        }
        return relMs;
    }

    public function startSession(startSegId as Number) as Boolean {
        _segId = startSegId;
        _wantStopAll = false;
        _sessionHasFirstChunk = false;
        _stalled = false;
        _rateDegraded = false;
        _interrupted = false;
        _degradedStreak = 0;
        _pendingReinit = false;
        _stopEndReason = VoiceProto.END_NONE;
        _lastFailureErr = -1;
        return beginSegment();
    }

    public function stopSession(reason as Number) as Void {
        _wantStopAll = true;
        _interrupted = false;
        if (_stopEndReason == VoiceProto.END_NONE) {
            _stopEndReason = reason;
        }
        if (_state == CAP_RUNNING) {
            requestStopCapture();
        } else if (_state != CAP_STOPPING) {
            _state = CAP_IDLE;
        }
    }

    // The app is closing: stop the microphone and store what it delivered before going idle.
    public function closeNow(ring as VoiceStorageRing) as Void {
        var open = (_state == CAP_RUNNING || _state == CAP_STOPPING);
        _wantStopAll = true;
        try {
            if (Capture.getState() == Capture.CAPTURE_CAPTURING) {
                Capture.stop();
            }
        } catch (_) {}
        if (open) {
            closeSegment(ring, System.getTimer());
        }
        _interrupted = false;
        _state = CAP_IDLE;
    }

    // Temporary OS overlay interruption (notification, alarm, call): keep active intent and recover on return
    public function onAppInactive() as Void {
        if (_state == CAP_RUNNING) {
            _interrupted = true;
        }
    }

    public function onAppActive() as Void {
        if (_state == CAP_INTERRUPTED && !_wantStopAll) {
            _segId++;
            if (beginSegment()) {
                _interrupted = false;
            }
        }
    }

    private function captureLocalTzOffsetMin() as Number {
        try {
            var clk = System.getClockTime();
            return clk.timeZoneOffset / 60;
        } catch (_) {}
        return 0;
    }

    // Glow sets the microphone up for itself, so the next session has to do it again.
    public function forgetSetup() as Void { _initialized = false; }

    private function ensureInitialized() as Boolean {
        if (_initialized && Capture.getState() != Capture.CAPTURE_UNINITIALIZED) {
            return true;
        }
        var filters = [] as Array<Capture.Filter>;
        try {
            var sup = Capture.getSupportedFilters();
            for (var i = 0; i < sup.size(); i++) {
                if (sup[i] == Capture.FILTER_NREC) {
                    filters.add(Capture.FILTER_NREC);
                    break;
                }
            }
        } catch (_) {}

        try {
            Capture.initializeAudioCapture(_cb, {
                :format => {
                    :containerFormat => Audio.CONTAINER_OGG,
                    :codec => Audio.CODEC_OPUS,
                    :frequency => (_rateKhz == 8) ? Audio.FREQ_8_KHZ : Audio.FREQ_16_KHZ,
                    :channels => Audio.CHANNEL_MONO
                },
                :windowSize => 2048,
                :windowFilledBehavior => Capture.WINDOW_FILLED_CONTINUE,
                :filters => filters
            });
            _initialized = true;
            _reinitCount++;
            return true;
        } catch (ex) {
            VoiceProto.vlog("SV initAudio err=" + ex.getErrorMessage());
            _initialized = false;
            _stopEndReason = VoiceProto.END_MIC_DENIED;
            return false;
        }
    }

    private function beginSegment() as Boolean {
        if (!ensureInitialized()) {
            _state = CAP_IDLE;
            return false;
        }
        _cb.resetFlags();
        _ogg.reset();
        _segHasFirstChunk = false;
        _segRecoveryDone = false;
        _segRefused = false;
        _segBytes = 0;
        _rateWinStarted = false;
        _rateWinMs = 0;
        _rateWinBytes = 0;
        _segEpoch = Time.now().value();
        _tzOffsetMin = captureLocalTzOffsetMin();
        _segStartMs = System.getTimer();
        _lastChunkMs = _segStartMs;
        // Preserve _stalled, _rateDegraded, and _degradedStreak across recovery restarts until real full-rate audio resumes.
        _cb.discardPending();
        try {
            Capture.start();
            _state = CAP_RUNNING;
            _stateMs = _segStartMs;
            VoiceProto.vlog("SV seg start id=" + _segId + " tzMin=" + _tzOffsetMin);
            return true;
        } catch (ex) {
            VoiceProto.vlog("SV Capture.start err=" + ex.getErrorMessage());
            _initialized = false;
            _stopEndReason = VoiceProto.END_MIC_DENIED;
            _state = CAP_IDLE;
            return false;
        }
    }

    private function requestStopCapture() as Void {
        _state = CAP_STOPPING;
        _stateMs = System.getTimer();
        try {
            if (Capture.getState() == Capture.CAPTURE_CAPTURING) {
                Capture.stop();
            } else {
                _cb.completeFlag = true;
            }
        } catch (_) {
            _cb.completeFlag = true;
        }
    }

    // Sink callbacks invoked strictly synchronously from VoiceOggSplitter.feed() during tick()
    public function emitHeaderBytes(ring as VoiceStorageRing, hdr as ByteArray, now as Number) as Boolean {
        var isFirst = !_segHasFirstChunk;
        _segHasFirstChunk = true;
        _segBytes += hdr.size();
        return ring.appendChunk(hdr, _rateKhz, _segId, _segEpoch, _tzOffsetMin, now - _segStartMs, isFirst);
    }

    public function emitAudioBytes(ring as VoiceStorageRing, bytes as ByteArray, now as Number) as Boolean {
        var isFirst = !_segHasFirstChunk;
        _segHasFirstChunk = true;
        _segBytes += bytes.size();
        return ring.appendChunk(bytes, _rateKhz, _segId, _segEpoch, _tzOffsetMin, now - _segStartMs, isFirst);
    }

    public function emitFinalSegmentChunk(ring as VoiceStorageRing, bytes as ByteArray, now as Number) as Boolean {
        var isFirst = !_segHasFirstChunk;
        _segHasFirstChunk = true;
        _segBytes += bytes.size();
        var relEnd = now - _segStartMs;
        var reportMs = honestSegDurationMs(relEnd);
        var shortAudio = (reportMs < relEnd);
        var isPartial = _stalled || _rateDegraded || shortAudio || (relEnd < (VoiceProto.SEG_DURATION_MS - 5000));
        return ring.appendFinalSegmentChunk(
            bytes, _rateKhz, _segId, _segEpoch, _tzOffsetMin, relEnd, isFirst, reportMs, isPartial
        );
    }

    public function onOggSegmentRotated(now as Number) as Void {
        _segsCompleted++;
        _segSealedInTick = true;
        _segId++;
        _segEpoch = Time.now().value();
        _tzOffsetMin = captureLocalTzOffsetMin();
        _segStartMs = now;
        _segBytes = 0;
        _segHasFirstChunk = false;
        _segRecoveryDone = false;
        _rateWinStarted = false;
        _rateWinMs = 0;
        _rateWinBytes = 0;
        VoiceProto.vlog("SV soft seg id=" + _segId + " tzMin=" + _tzOffsetMin);
    }

    private function performRawSoftRotation(ring as VoiceStorageRing, now as Number) as Void {
        var relEnd = now - _segStartMs;
        var reportMs = honestSegDurationMs(relEnd);
        var shortAudio = (reportMs < relEnd);
        var isPartial = _stalled || _rateDegraded || shortAudio || (relEnd < (VoiceProto.SEG_DURATION_MS - 5000));
        ring.flushSegmentTail(reportMs, isPartial);
        _ogg.forcePrepareNextSegment();
        onOggSegmentRotated(now);
    }

    private function takeChunk(chunk as ByteArray, rotate as Boolean, ring as VoiceStorageRing, now as Number) as Boolean {
        if (!_segRefused && _ogg.feed(chunk, rotate, self, ring, now)) {
            return true;
        }
        _segRefused = true;
        _cb.dropped++;
        return false;
    }

    // Store everything the microphone has handed over for the open clip, then seal it with FLAG_SEG_END.
    // False when there was no audio, or Storage refused and the ring still owes the closing slab.
    private function closeSegment(ring as VoiceStorageRing, now as Number) as Boolean {
        var rewritten = _ogg.pagesRewritten();
        var c = _cb.pop();
        while (c != null) {
            if (_ogg.pagesRewritten() - rewritten >= CLOSE_MAX_PAGES) {
                _segRefused = true; // the rest is counted as dropped
            }
            if (c.size() > 0) {
                _sessionHasFirstChunk = true;
                takeChunk(c, false, ring, now);
            }
            c = _cb.pop();
        }
        if (!_segHasFirstChunk && !ring.hasStagedAudio()) {
            return false;
        }
        var relEnd = now - _segStartMs;
        var reportMs = honestSegDurationMs(relEnd);
        var shortAudio = (reportMs < relEnd);
        var isPartial = _wantStopAll || _interrupted || _stalled || _rateDegraded || shortAudio || (relEnd < (VoiceProto.SEG_DURATION_MS - 5000));
        return ring.flushSegmentTail(reportMs, isPartial);
    }

    // Master 250ms tick: drains ISR ring through VoiceOggSplitter into Storage, enforces continuous
    // 5m segment rotation at Ogg page boundaries, distinguishes temporary OS interruptions from
    // capture failures, and runs the 45s stall + 60s sub-realtime watchdogs with a 2-stage safety valve.
    // Returns true when a segment just sealed cleanly.
    public function tick(ring as VoiceStorageRing) as Boolean {
        var now = System.getTimer();
        _segSealedInTick = false;

        // 1. Drain buffered chunks from ISR-minimal ring through VoiceOggSplitter (bounded to <=8 chunks/tick)
        if (_state != CAP_RUNNING && _state != CAP_STOPPING) {
            _cb.discardPending();
        }
        var drained = 0;
        while (drained < 8) {
            var chunk = _cb.pop();
            if (chunk == null) {
                break;
            }
            drained++;
            // Empty 0-byte chunks must never mark live audio or reset the stall watchdog
            if (chunk.size() == 0) {
                continue;
            }
            _lastChunkMs = now;
            _stalled = false;
            _interrupted = false;
            _sessionHasFirstChunk = true;
            if (!_rateWinStarted) {
                _rateWinStarted = true;
                _rateWinMs = now;
                _rateWinBytes = 0;
            }
            _rateWinBytes += chunk.size();
            var wantOggRotate = (_state == CAP_RUNNING) && ((now - _segStartMs) >= VoiceProto.SEG_DURATION_MS);
            if (!takeChunk(chunk, wantOggRotate, ring, now)) {
                stopSession(VoiceProto.END_STORAGE_FULL);
                break;
            }
        }

        // A clip closes only once its queue is empty, over as many ticks as that takes.
        if (_cb.hasPending() && !_segRefused) {
            return _segSealedInTick;
        }

        // 2. State machine transitions (never called inside Capture.Callbacks)
        if (_state == CAP_RUNNING) {
            if (_cb.errFlag) {
                var err = _cb.lastErr;
                _lastFailureErr = err;
                _cb.errFlag = false;
                VoiceProto.vlog("SV cap err=" + err);
                if (err == (Capture.CAPTURE_ERR_BACKGROUNDED as Number)) {
                    // Temporary OS interruption: seal partial prefix, keep session active & interrupted, retry when active
                    _interrupted = true;
                    closeSegment(ring, now);
                    _state = CAP_INTERRUPTED;
                    _stateMs = now;
                    return _segSealedInTick;
                }
                // Fatal capture failure: end session cleanly without auto-retry
                _wantStopAll = true;
                _stopEndReason = VoiceProto.END_MIC_ERROR;
                requestStopCapture();
                return _segSealedInTick;
            }
            if ((now - _lastChunkMs) >= STALL_TIMEOUT_MS) {
                _stalled = true;
                if (!_segRecoveryDone) {
                    _segRecoveryDone = true;
                    _degradedStreak++;
                    VoiceProto.vlog("SV stall recovery seg=" + _segId + " ds=" + _degradedStreak);
                    if (_degradedStreak >= 2) {
                        stopSession(VoiceProto.END_MIC_ERROR);
                    } else {
                        _pendingReinit = true;
                        _initialized = false;
                        requestStopCapture();
                    }
                }
                return _segSealedInTick;
            }
            // Sub-realtime byte-rate guard: catches firmware PCM under-run where chunks keep arriving at ~40-60% speed.
            if (_segHasFirstChunk && _rateWinStarted && ((now - _rateWinMs) >= RATE_WINDOW_MS)) {
                var winSec = (now - _rateWinMs) / 1000;
                var minBytesPerSec = (nominalBytesPerSec() * RATE_MIN_PCT) / 100;
                var expectedMin = winSec * minBytesPerSec;
                if (_rateWinBytes < expectedMin) {
                    _rateDegraded = true;
                    VoiceProto.vlog("SV slow capture seg=" + _segId + " bytes=" + _rateWinBytes + " in " + winSec + "s");
                    _rateWinMs = now;
                    _rateWinBytes = 0;
                    if (!_segRecoveryDone) {
                        _segRecoveryDone = true;
                        _degradedStreak++;
                        if (_degradedStreak >= 2) {
                            stopSession(VoiceProto.END_MIC_ERROR);
                        } else {
                            _pendingReinit = true;
                            _initialized = false;
                            requestStopCapture();
                        }
                        return _segSealedInTick;
                    }
                } else {
                    _rateDegraded = false;
                    _degradedStreak = 0;
                    _rateWinMs = now;
                    _rateWinBytes = 0;
                }
            }
            // Continuous soft-rotation fallback: active Ogg streams normally rotate cleanly on the first
            // EOS-eligible Ogg page boundary above; non-Ogg streams or 5s safety deadline fall back here.
            var segElapsed = now - _segStartMs;
            if (segElapsed >= VoiceProto.SEG_DURATION_MS) {
                if ((!_ogg.isActive() && ring.hasStagedAudio()) ||
                    segElapsed >= (VoiceProto.SEG_DURATION_MS + 5000)) {
                    performRawSoftRotation(ring, now);
                }
            }
        } else if (_state == CAP_STOPPING) {
            if (_cb.completeFlag || _cb.errFlag || ((now - _stateMs) >= STOP_TIMEOUT_MS)) {
                if (closeSegment(ring, now)) {
                    _segsCompleted++;
                    _segSealedInTick = true;
                }

                if (_wantStopAll) {
                    _state = CAP_IDLE;
                } else {
                    _state = CAP_SETTLING;
                    _stateMs = now;
                }
            }
        } else if (_state == CAP_SETTLING) {
            var settleTarget = _pendingReinit ? REINIT_SETTLE_MS : SETTLE_MS;
            if ((now - _stateMs) >= settleTarget) {
                _pendingReinit = false;
                if (_wantStopAll) {
                    _state = CAP_IDLE;
                } else {
                    _segId++;
                    beginSegment();
                }
            }
        } else if (_state == CAP_INTERRUPTED) {
            if (_wantStopAll) {
                _state = CAP_IDLE;
                _interrupted = false;
            } else if ((now - _stateMs) >= INTERRUPT_RETRY_MS) {
                _stateMs = now;
                _segId++;
                if (beginSegment()) {
                    _interrupted = false;
                } else {
                    // Still backgrounded or blocked; keep interrupted until foreground returns or owner stops
                    _state = CAP_INTERRUPTED;
                    _interrupted = true;
                    _stopEndReason = VoiceProto.END_NONE;
                }
            }
        }

        return _segSealedInTick;
    }

    // Deterministic unit-test entry points (stripped from release builds via (:debug))
    (:debug)
    public function testEnterRunning(segId as Number, tzOffsetMin as Number) as Void {
        _segId = segId;
        _segEpoch = Time.now().value();
        _tzOffsetMin = tzOffsetMin;
        _segStartMs = System.getTimer();
        _lastChunkMs = _segStartMs;
        _segBytes = 0;
        _rateWinStarted = false;
        _rateWinMs = 0;
        _rateWinBytes = 0;
        _sessionHasFirstChunk = false;
        _segHasFirstChunk = false;
        _segRecoveryDone = false;
        _segRefused = false;
        _stalled = false;
        _rateDegraded = false;
        _interrupted = false;
        _degradedStreak = 0;
        _pendingReinit = false;
        _wantStopAll = false;
        _stopEndReason = VoiceProto.END_NONE;
        _state = CAP_RUNNING;
        _cb.resetFlags();
        _ogg.reset();
    }

    (:debug)
    public function testReenterRunningPreservingStreak(segId as Number, tzOffsetMin as Number) as Void {
        var streak = _degradedStreak;
        testEnterRunning(segId, tzOffsetMin);
        _degradedStreak = streak;
    }

    (:debug)
    public function testOggSplitter() as VoiceOggSplitter {
        return _ogg;
    }

    (:debug)
    public function testBackdateTimers(segDeltaMs as Number, winDeltaMs as Number) as Void {
        _segStartMs -= segDeltaMs;
        if (_rateWinStarted) {
            _rateWinMs -= winDeltaMs;
        }
    }

    (:debug)
    public function testBackdateState(deltaMs as Number) as Void {
        _stateMs -= deltaMs;
    }

    (:debug)
    public function testCallbacks() as VoiceCaptureCallbacks {
        return _cb;
    }
}

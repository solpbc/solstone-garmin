// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Toybox.Audio;
import Toybox.Audio.Capture;
import Toybox.Lang;
import Toybox.System;
import Toybox.Time;

// What the microphone hands over, until the next tick. After a chunk that found no room it takes nothing
// more, so what is kept has no hole in it.
class GlowMicQueue {
    private const CAP as Number = 128; // ~64 s at 2048 B chunks
    private var _chunks as Array<ByteArray?>;
    private var _read as Number = 0;
    private var _write as Number = 0;
    private var _armed as Boolean = false;
    private var _takingData as Boolean = false;
    public var dropped as Boolean = false;
    public var done as Boolean = false;
    public var failed as Boolean = false;

    public function initialize() {
        _chunks = new Array<ByteArray?>[CAP];
    }

    public function arm() as Void {
        clear();
        _armed = true;
        _takingData = true;
    }

    // Drop any queued audio chunks and stop retaining new onData payloads while STOPPING waits for onComplete().
    public function clearData() as Void {
        _takingData = false;
        for (var i = 0; i < CAP; i++) {
            _chunks[i] = null;
        }
        _read = 0;
        _write = 0;
    }

    public function disarmAndClear() as Void {
        _armed = false;
        _takingData = false;
        clear();
    }

    private function clear() as Void {
        for (var i = 0; i < CAP; i++) {
            _chunks[i] = null;
        }
        _read = 0;
        _write = 0;
        dropped = false;
        done = false;
        failed = false;
    }

    public function onData(data as ByteArray) as Void {
        if (!_takingData) {
            return;
        }
        var next = (_write + 1) % CAP;
        if (dropped || next == _read) {
            dropped = true;
            return;
        }
        _chunks[_write] = data;
        _write = next;
    }

    (:debug)
    public function testHeldChunks() as Number {
        var n = 0;
        for (var i = 0; i < CAP; i++) {
            if (_chunks[i] != null) {
                n++;
            }
        }
        return n;
    }

    public function onComplete() as Void {
        if (_armed) {
            done = true;
        }
    }

    public function onError(error as Capture.Error) as Void {
        if (_armed) {
            failed = true;
        }
    }

    public function isEmpty() as Boolean { return _read == _write; }

    public function pop() as ByteArray? {
        if (_read == _write) {
            return null;
        }
        var chunk = _chunks[_read];
        _chunks[_read] = null;
        _read = (_read + 1) % CAP;
        return chunk;
    }
}

// One glow at a time: its microphone, what goes into the store and when, and why it ends. It runs from the
// master tick whether or not the page shows, and does nothing while no glow is open. Foreground only.
class GlowMic {
    enum End {
        END_NONE,     // open, or closed by the owner
        END_FALTERED, // the microphone
        END_FULL      // no room, or Storage refused
    }

    enum Voice {
        VOICE_OFF,
        VOICE_WAITING, // no sound has come yet
        VOICE_ON,
        VOICE_FAILED   // it didn't start; notes still work
    }

    private enum Hardware {
        OFF,
        RUNNING,
        STOPPING,
        RESTING
    }

    public static const NOTES_WAITING as Number = 4; // as many as the store always has slots for

    private const CLIP_SOUND_MS as Number = 50000;
    private const CLIP_MS as Number = 55000;
    private const WINDOW_MS as Number = 220000;   // from here on the next item starts a new one, so none gets to 300 s
    private const LEAST_WINDOW_MS as Number = 3000;
    private const LEAST_VOICE_MS as Number = 1000;
    private const PATIENCE_MS as Number = 5000;   // for the first sound, the next one, and a page to cut at
    private const RATE_MS as Number = 60000;
    private const RATE_MIN_PCT as Number = 70;
    private const STOP_MS as Number = 3000;
    private const REST_MS as Number = 1000;
    private const DRAW_MS as Number = 1000;       // for the page to show that the microphone goes off
    private const SLIDE_MS as Number = 700;       // for the page to leave
    private const LATE_MS as Number = 1000;       // a tick this far from the last one says nothing about the microphone
    // For the step limit: 18 rewritten pages fit in one call, and 24 don't.
    private const TICK_CHUNKS as Number = 16;
    private const TICK_PAGES as Number = 8;
    private const CLOSE_PAGES as Number = 8;      // the call that closes everything has more to do
    private const CLOSE_CHUNKS as Number = 32;    // ~16 s of sound at 2048 B chunks; more waits only when the app has stood still

    private var _store as GlowStore;
    private var _recorder as VoiceCaptureEngine;
    private var _ring as VoiceStorageRing;        // for the splitter, which passes it on
    private var _ogg as VoiceOggSplitter;

    // The glow
    private var _open as Boolean = false;
    private var _session as ByteArray;
    private var _want as Boolean = false;         // voice, not notes
    private var _failed as Boolean = false;
    private var _end as End = END_NONE;
    private var _whole as Boolean = true;         // what came in is kept, or still owed. If not, _end says why
    private var _bornMs as Number = 0;
    private var _bornEpochMs as Long = 0l;
    private var _windows as Number = 0;           // ended, with something in them
    private var _windowMs as Number = 0;
    private var _windowDay as Number = 0;
    private var _notes as Array<[Number, ByteArray]>; // tapped before the clip has closed

    // The microphone
    private var _queue as GlowMicQueue;
    private var _initialized as Boolean = false;
    private var _hardware as Hardware = OFF;
    private var _sinceMs as Number = 0;           // when it got there
    private var _tickMs as Number = 0;
    private var _leaving as Boolean = false;      // it goes off at _leaveMs
    private var _leaveMs as Number = 0;
    private var _askedMs as Number = 0;           // when that was asked for
    private var _notBeforeMs as Number;           // the recorder has just let go of it
    private var _taking as Boolean = false;       // what it hands over belongs to this glow
    private var _heard as Boolean = false;        // a page of sound, not only the file's header
    private var _heardMs as Number = 0;
    private var _rateMs as Number = 0;            // since when _rateBytes counts; 0 before the first chunk
    private var _rateBytes as Number = 0;
    private var _clip as Boolean = false;         // the store has it open
    private var _clipMs as Number = 0;
    private var _wasCut as Boolean = false;       // it follows a cut, so no sound is missing before it
    private var _cutMs as Number = 0;             // since when a cut is wanted
    private var _cutWanted as Boolean = false;

    public function initialize(store as GlowStore, recorder as VoiceCaptureEngine, ring as VoiceStorageRing) {
        _store = store;
        _recorder = recorder;
        _ring = ring;
        _ogg = new VoiceOggSplitter();
        _queue = new GlowMicQueue();
        _notes = [] as Array<[Number, ByteArray]>;
        _session = []b;
        _notBeforeMs = nowMs(); // the timer can be below zero
    }

    // ---- a test replaces these ----

    protected function nowMs() as Number { return System.getTimer(); }
    protected function epoch() as Number { return Time.now().value(); }
    protected function zoneMin() as Number { return System.getClockTime().timeZoneOffset / 60; }
    protected function bytesPerSec() as Number { return 3600; }

    protected function captureState() as Number { return Capture.getState(); }

    protected function initCapture(queue as GlowMicQueue) as Void {
        var filters = [] as Array<Capture.Filter>;
        var supported = Capture.getSupportedFilters();
        if (supported.indexOf(Capture.FILTER_NREC) >= 0) {
            filters.add(Capture.FILTER_NREC);
        }
        Capture.initializeAudioCapture(queue, {
            :format => {
                :containerFormat => Audio.CONTAINER_OGG,
                :codec => Audio.CODEC_OPUS,
                :frequency => Audio.FREQ_16_KHZ,
                :channels => Audio.CHANNEL_MONO
            },
            :windowSize => 2048, // 512 only emits the empty Ogg header earlier; first audio takes ~3.15 s either way while 512 quadruples callbacks
            :windowFilledBehavior => Capture.WINDOW_FILLED_CONTINUE,
            :filters => filters
        });
    }

    protected function doStartCapture() as Void {
        Capture.start();
    }

    // False when it wasn't running.
    protected function stopCapture() as Boolean {
        if (captureState() != Capture.CAPTURE_CAPTURING) {
            return false;
        }
        Capture.stop();
        return true;
    }

    // The ordinary recorder took over Audio.Capture, so glow must initialize again on its next start.
    public function forgetSetup() as Void { _initialized = false; }

    // ---- what the page asks for ----

    public function open(voice as Boolean) as Void {
        var was = _whole;
        finishNow();
        if (!was || _whole) { // otherwise nobody has been told of that yet
            _end = END_NONE;
            _whole = true;
        }
        _open = true;
        _session = _store.newId();
        _want = voice;
        _failed = false;
        _windows = 0;
        _bornMs = nowMs();
        _bornEpochMs = epoch().toLong() * 1000l;
    }

    public function isOpen() as Boolean { return _open; }
    public function ended() as End { return _end; }
    public function isWhole() as Boolean { return _whole; }

    // Whether a recording has to wait for the microphone.
    public function isBusy() as Boolean { return _hardware != OFF; }

    // Between the tap and the microphone going off. The page stands still, or it would be seen to stop.
    public function isLeaving() as Boolean { return _leaving && _hardware == RUNNING; }

    // The recorder has let go of the microphone, which rests before glow has it.
    public function restFirst() as Void { _notBeforeMs = nowMs() + REST_MS; }

    public function voice() as Voice {
        if (_failed) {
            return VOICE_FAILED;
        }
        if (!_open || !_want) {
            return VOICE_OFF;
        }
        return (_hardware == RUNNING && !_leaving && _heard) ? VOICE_ON : VOICE_WAITING;
    }

    // Voice, or notes. The microphone goes off only after the page has shown it, because the stop freezes the app.
    public function want(voice as Boolean) as Void {
        _want = voice;
        _failed = false;
        if (_hardware != RUNNING) {
            return;
        }
        if (!voice) {
            leaveIn(DRAW_MS);
        } else if (_notes.size() == 0) {
            _leaving = false; // back before it went off
        }
    }

    // The page has drawn itself since want().
    public function shown() as Void {
        if (_leaving && _open) {
            _leaveMs = nowMs();
        }
    }

    // As many notes wait for the clip to close as may. The next one has to wait for that itself.
    public function isCrowded() as Boolean { return _notes.size() >= NOTES_WAITING; }

    // A note that was tapped can't be kept.
    public function closeFull() as Void {
        if (_open) {
            _end = END_FULL;
            _whole = false;
            close();
        }
    }

    // Whether a note has room now, waiting ones included.
    public function takesNote() as Boolean {
        if (!_open || _want || isCrowded()) {
            return false;
        }
        if (isMicOpen()) {
            return true;
        }
        if (_store.isWindowOpen() && isOver(nowMs())) {
            return _store.hasRoomForNext();
        }
        return _store.room() == GlowStore.ROOM_NOTE || _store.room() == GlowStore.ROOM_VOICE;
    }

    // False when it can't be kept, and then nothing was.
    public function addNote(json as ByteArray) as Boolean {
        if (!takesNote()) {
            return false;
        }
        var now = nowMs();
        if (isMicOpen()) {
            _notes.add([now, json]);
            return true;
        }
        return openWindow(now) && _store.addNote(now - _windowMs, json);
    }

    // The owner closed it, or the notes were left alone.
    public function close() as Void {
        if (!_open) {
            return;
        }
        _open = false;
        if (_hardware == RUNNING) {
            leaveIn(SLIDE_MS);
        } else if (_hardware != STOPPING) {
            endWindow(false); // otherwise once the microphone has gone off
        }
    }

    // In one call, because no tick may come: the app is stopped, or the next glow opens.
    public function finishNow() as Void {
        _open = false;
        if (_hardware == RUNNING) {
            stop(nowMs());
        }
        if (_hardware == STOPPING) {
            var rewritten = _ogg.pagesRewritten();
            for (var i = 0; i < CLOSE_CHUNKS && _taking && !_queue.isEmpty() && _ogg.pagesRewritten() - rewritten < CLOSE_PAGES; i++) {
                take(_queue.pop(), nowMs());
            }
            closeVoice();
        }
        endWindow(false);
    }

    // ---- once a tick ----

    public function tick() as Void {
        if (_open && !isMicOpen() && _store.isWindowOpen() && _store.isOwing()) {
            finish(END_FULL); // something of this glow is not in Storage
        }
        if (_hardware == OFF && (!_open || !_want || _failed)) {
            return;
        }
        var now = nowMs();
        var late = now - _tickMs >= LATE_MS;
        _tickMs = now;
        if (_hardware == RUNNING || _hardware == STOPPING) {
            if (!drain(now)) {
                return; // the rest in the next tick, and nothing is judged before that
            }
        }
        if (_hardware == RUNNING) {
            if (_leaving) {
                if (now - _leaveMs >= 0) {
                    stop(now);
                }
            } else {
                watch(now, late);
            }
        } else if (_hardware == STOPPING) {
            var timedOut = now - _sinceMs >= STOP_MS;
            if (_queue.done || _queue.failed || timedOut) {
                if (timedOut || _queue.failed) {
                    _initialized = false;
                }
                closeVoice();
                _queue.disarmAndClear();
                if (!_open) {
                    endWindow(false);
                }
                turn(RESTING, now);
            }
        } else if (_hardware == RESTING) {
            if (now - _sinceMs >= REST_MS) {
                turn(OFF, now);
            }
        }
        if (_hardware == OFF && _open && _want && !_failed && now - _notBeforeMs >= 0) {
            start();
        }
    }

    private function turn(to as Hardware, now as Number) as Void {
        _hardware = to;
        _sinceMs = now;
    }

    private function isMicOpen() as Boolean { return _hardware == RUNNING || _hardware == STOPPING; }

    private function leaveIn(ms as Number) as Void {
        if (!_leaving) {
            _leaving = true;
            _askedMs = nowMs();
            _leaveMs = _askedMs + ms;
        }
    }

    private function start() as Void {
        _queue.arm();
        _ogg.reset();
        _leaving = false;
        _heard = false;
        _rateMs = 0;
        _clip = false;
        _wasCut = false;
        _cutWanted = false;
        try {
            if (!_initialized || captureState() == Capture.CAPTURE_UNINITIALIZED) {
                _recorder.forgetSetup();
                initCapture(_queue);
                _initialized = true;
            }
            doStartCapture();
        } catch (_) {
            _initialized = false;
            _queue.disarmAndClear();
            _failed = true;
            _want = false;
            turn(RESTING, nowMs());
            return;
        }
        var now = nowMs(); // it freezes the app for a moment
        _tickMs = now;
        _taking = true;
        _clipMs = now;
        _heardMs = now;
        turn(RUNNING, now);
    }

    private function stop(now as Number) as Void {
        leaveIn(0);
        turn(STOPPING, now);
        try {
            if (!stopCapture()) {
                _queue.done = true;
            }
        } catch (_) {
            _queue.done = true;
        }
        _sinceMs = nowMs(); // this freezes the app too, and the sound goes on to here
        _tickMs = _sinceMs;
    }

    // Everything the microphone handed over. False when some of it has to wait for the next tick.
    private function drain(now as Number) as Boolean {
        var rewritten = _ogg.pagesRewritten();
        for (var i = 0; i < TICK_CHUNKS && _ogg.pagesRewritten() - rewritten < TICK_PAGES; i++) {
            var chunk = _queue.pop();
            if (chunk == null) {
                return true;
            }
            take(chunk, now);
        }
        return _queue.isEmpty();
    }

    private function take(chunk as ByteArray?, now as Number) as Void {
        if (!_taking || chunk == null || chunk.size() == 0) {
            return;
        }
        if (_rateMs == 0) {
            _rateMs = now;
            _rateBytes = 0;
        }
        _rateBytes += chunk.size();
        if (!_leaving && !_cutWanted && isCutDue(now)) {
            _cutWanted = true;
            _cutMs = now;
        }
        if (!_ogg.feed(chunk, _cutWanted && !_leaving, self, _ring, now)) {
            _taking = false;
            finish(END_FULL);
            _whole = false;
        }
        _heard = _heard || _ogg.segAudioDurationMs() > 0;
        if (_heard) {
            _heardMs = now;
        }
    }

    private function isCutDue(now as Number) as Boolean {
        if (now - _clipMs >= CLIP_MS || _ogg.segAudioDurationMs() >= CLIP_SOUND_MS) {
            return true;
        }
        return _clip && now - _windowMs >= LEAST_WINDOW_MS && today() != _windowDay;
    }

    // Whether the microphone is doing what it should. Everything it handed over has been taken.
    private function watch(now as Number, late as Boolean) as Void {
        if (late) {
            _heardMs = now;
            _cutMs = now;
        }
        if (_store.isOwing() || _store.isFilling()) {
            finish(END_FULL);
        } else if (_queue.failed || now - _heardMs >= PATIENCE_MS) {
            if (_heard) {
                finish(END_FALTERED);
            } else {
                _failed = true;
                _want = false;
                stop(now);
            }
        } else if (_queue.dropped || !_ogg.isActive() || (_cutWanted && now - _cutMs >= PATIENCE_MS)) {
            finish(END_FALTERED);
        } else if (_heard && now - _rateMs >= RATE_MS) {
            if (_rateBytes < (now - _rateMs) / 1000 * bytesPerSec() / 100 * RATE_MIN_PCT) {
                finish(END_FALTERED);
            }
            _rateMs = now;
            _rateBytes = 0;
        }
    }

    // The glow ends itself. What it has is stored as always.
    private function finish(why as End) as Void {
        if (_open || _end == END_NONE) { // closed by the owner, who still has to know
            _open = false;
            _end = why;
        }
        if (_hardware == RUNNING) {
            stop(nowMs());
        } else if (_hardware != STOPPING) {
            endWindow(false);
        }
    }

    // ---- what goes into the store ----

    private function today() as Number { return (epoch() + zoneMin() * 60) / 86400; }

    // The next item starts a new window.
    private function isOver(ms as Number) as Boolean {
        return ms - _windowMs >= WINDOW_MS || _store.placesLeft() <= 0 || today() != _windowDay;
    }

    private function openWindow(ms as Number) as Boolean {
        if (_store.isWindowOpen()) {
            if (!isOver(ms)) {
                return true;
            }
            endWindow(true);
        }
        if (!_store.beginWindow(_session, _bornEpochMs + (ms - _bornMs), zoneMin())) {
            return false;
        }
        _windowMs = ms;
        _windowDay = today();
        return true;
    }

    private function endWindow(more as Boolean) as Void {
        if (!_store.isWindowOpen()) {
            return;
        }
        var empty = _store.placesLeft() == GlowStore.MAX_ITEMS;
        _store.endWindow((more || _windows > 0) ? LEAST_WINDOW_MS : 0);
        if (!empty) {
            _windows++;
        }
        if (!_open && _end == END_NONE && _store.isOwing()) {
            _end = END_FULL; // the owner closed it, and still has to know
        }
    }

    // The microphone has said all it had to say.
    private function closeVoice() as Void {
        if (_taking && (_queue.dropped || !_queue.isEmpty())) { // more than there was time for
            _end = (_end == END_NONE) ? END_FALTERED : _end;
            _whole = false;
        }
        _taking = false;
        _queue.clearData();
        if (_clip) {
            _clip = false;
            if (_wasCut || _askedMs - _clipMs >= LEAST_VOICE_MS || !_store.dropClip()) {
                _store.closeClip(_sinceMs - _windowMs);
            }
        }
        // Into the window of that clip, whatever its age: only there have they room for certain.
        for (var i = 0; i < _notes.size(); i++) {
            var ms = _notes[i][0];
            var fits = _store.isWindowOpen();
            if (fits && _store.placesLeft() <= 0) {
                fits = false;
                var until = _windowMs + _store.windowLength();
                ms = (until - ms > 0) ? until : ms; // the next one begins after all of it
            }
            if (!(fits || openWindow(ms)) || !_store.addWaiting(ms - _windowMs, _notes[i][1])) {
                _open = false;
                _end = END_FULL;
                _whole = false; // the page has shown it as taken
            }
        }
        _notes = [] as Array<[Number, ByteArray]>;
    }

    // ---- what the splitter makes ----

    private function append(bytes as ByteArray, now as Number) as Boolean {
        if (!_clip) {
            var had = _store.isWindowOpen();
            var was = _windowMs;
            if (!openWindow(_clipMs)) {
                return false;
            }
            if (!_store.beginClip(_clipMs - _windowMs, _wasCut, _wasCut && had && was == _windowMs)) {
                return false;
            }
            _clip = true;
        }
        return _store.append(bytes, now - _windowMs);
    }

    public function emitHeaderBytes(ring as VoiceStorageRing, hdr as ByteArray, now as Number) as Boolean {
        return append(hdr, now);
    }

    public function emitAudioBytes(ring as VoiceStorageRing, bytes as ByteArray, now as Number) as Boolean {
        return append(bytes, now);
    }

    public function emitFinalSegmentChunk(ring as VoiceStorageRing, bytes as ByteArray, now as Number) as Boolean {
        return append(bytes, now);
    }

    public function onOggSegmentRotated(now as Number) as Void {
        _store.closeClip(now - _windowMs);
        _clip = false;
        _clipMs = now;
        _wasCut = true;
        _cutWanted = false;
    }
}

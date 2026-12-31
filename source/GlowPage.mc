// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Toybox.Graphics;
import Toybox.Lang;
import Toybox.Math;
import Toybox.System;
import Toybox.Timer;
import Toybox.WatchUi;

(:glowVoice)
const GLOW_HAS_VOICE as Boolean = true;
(:glowNotesOnly)
const GLOW_HAS_VOICE as Boolean = false;

(:glowEnabled)
const GLOW_ENABLED as Boolean = true;
(:glowDisabled)
const GLOW_ENABLED as Boolean = false;

// The glow page: paper while it is about the owner's voice, night for the notes. It shows what GlowMic does and
// asks it for things. Each scene is two ready-made pictures, because drawing one takes the watch 0.2 s, and only a few
// stars and the ring of a touch move over them. Everything it holds goes when it closes.
class GlowPage extends WatchUi.View {
    enum NoVoice {
        HAS_VOICE,
        NO_VOICE_WATCH,
        NO_VOICE_JOURNAL,
        NO_VOICE_ROOM,
        NO_ROOM,       // for a note either
        NO_VOICE_MIC   // it didn't start
    }

    enum Shows {
        SHOWS_GUIDE,
        SHOWS_VOICE,
        SHOWS_NOTES,
        SHOWS_NO_ROOM
    }

    public static const MARK_RETURN as Number = -1; // the mark is on the way back to voice, not on a row

    private const IDLE_MS as Number = 30000;     // notes close this long after the last touch
    private const SETTLE_MS as Number = 300;     // the page has slid in, before more pictures load
    private const WAKE_MS as Number = 900;       // a touch this soon after the screen lit up is the one that lit it
    private const FAST_MS as Number = 50;
    private const SLOW_MS as Number = 500;
    private const RING_MS as Number = 1400;
    private const NOTE_MS as Number = 1600;
    private const WHY_MS as Number = 6000;
    private const WORD_MS as Number = 9000;      // from one word to the next
    private const WORD_LIVES_MS as Number = 7000;
    private const DIM_MOVES_MS as Number = 60000;
    private const PER_PAGE as Number = 4;
    private const MOST_DOTS as Number = 8;       // more don't fit beside the choices on a round screen
    private const STAR_ABOVE as Number = 5;      // in glow-cores.json
    private const STAR_BELOW as Number = 8;
    private const EDGE as Number = 2;            // around words on a picture, in pixels
    private const CENTRE as Number = Graphics.TEXT_JUSTIFY_CENTER | Graphics.TEXT_JUSTIFY_VCENTER;
    private const STARS_SPOTS as Array<Array<Number>> = [[50, 38], [42, 58], [58, 30], [54, 64]];
    private const GARDEN_SPOTS as Array<Array<Number>> = [[50, 33], [44, 40], [57, 27], [52, 43]]; // in its sky

    private var _ctrl as VoiceController;
    private var _mic as GlowMic;
    private var _shows as Shows = SHOWS_NOTES;
    private var _why as NoVoice = HAS_VOICE;     // why there is no voice
    private var _whyMs as Number = 0;
    private var _chosen as Boolean?;             // the mode the owner chose last on this page
    private var _closing as Boolean = false;
    private var _hidden as Boolean = false;

    private var _cards as Array<ResourceId>;     // of the guide
    private var _card as Number = 0;
    private var _text as Array<String>?;         // the lines of the page that is only text, once they are laid out
    private var _textY as Number = 0;

    private var _notes as GlowNotes;
    private var _recent as Array<GlowNote>;
    private var _recentNew as Boolean = false;
    private var _rows as Array<GlowRow>;
    private var _first as Number = 0;            // the row at the top of this page of the list
    private var _lines as Array<String>;         // the rows of this page, broken to fit their boxes
    private var _mark as Number?;                // the row the keys are on, or MARK_RETURN
    private var _note as String?;                // just taken
    private var _noteFitSrc as String?;          // cached fitted text for _note
    private var _noteFit as String?;

    private var _words as Array<String>;
    private var _wordFit as Array<Number>;       // 0 unknown, 1 fits, -1 too wide
    private var _scene as String;
    private var _paper as Graphics.BitmapType?;
    private var _night as Graphics.BitmapType?;
    private var _notesCache as Graphics.BufferedBitmapReference?;
    private var _notesCacheValid as Boolean = false;
    private var _notesCacheFailed as Boolean = false;
    private var _notesCacheBuilds as Number = 0;
    private var _loads as Number = 0;            // of the two pictures, dealt with; the microphone starts after both
    private var _boxes as Array<Array<Number>>;  // precomputed 4 button rects
    private var _coreCount as Number = 0;
    private var _coreX as Array<Number>;
    private var _coreY as Array<Number>;
    private var _coreC2 as Array<Number>;
    private var _coreC3 as Array<Number>;
    private var _corePeriod as Array<Number>;
    private var _coreColPaper as Array<Number>;
    private var _coreColNight as Array<Number>;
    private var _coreBox as Array<Number>;       // 0..3 if wholly inside box[i] incl. rounded corners, else -1
    private var _side as Number = 0;
    private var _strings as Dictionary<ResourceId, String>;
    private var _w as Number;
    private var _h as Number;
    private var _mip as Boolean;

    private var _timer as Timer.Timer?;
    private var _period as Number = 0;
    private var _beatMs as Number = 0;
    private var _clock as Number = 0;            // of everything that moves; it stands still while the app does
    private var _ringAt as Number = -RING_MS;    // on that clock, like the two below
    private var _ringX as Number = 0;
    private var _ringY as Number = 0;
    private var _noteAt as Number = 0;
    private var _wordsAt as Number = -1;         // -1 before the first sound
    private var _drawnValid as Boolean = false;
    private var _drawnShows as Shows = SHOWS_NOTES;
    private var _drawnRing as Boolean = false;
    private var _drawnNote as String?;
    private var _drawnWordKey as Number = -1;
    private var _drawnRadii as Array<Number>;

    private var _openedMs as Number = 0;
    private var _drawn as Boolean = false;
    private var _drawnMs as Number = 0;          // first
    private var _touchMs as Number = 0;
    private var _litMs as Number;
    private var _dim as Boolean = false;
    private var _dimMinute as Number = 0;
    private var _pressedDim as Boolean = false;
    private var _voiceDrawn as Number = -1;

    public function initialize(ctrl as VoiceController, scene as String) {
        View.initialize();
        _ctrl = ctrl;
        _mic = ctrl.glowMic();
        _scene = scene;
        _strings = {} as Dictionary<ResourceId, String>;
        _w = Face.screenWidth();
        _h = Face.screenHeight();
        _side = (_w > _h) ? _w : _h;
        _mip = Face.isMip();
        var bw = _w * ((_w == _h) ? 43 : 45) / 100;
        var bh = _h * 20 / 100;
        var gap = _w * 3 / 100;
        _boxes = new Array<Array<Number>>[PER_PAGE];
        for (var bi = 0; bi < PER_PAGE; bi++) {
            _boxes[bi] = [_w / 2 + ((bi % 2 == 0) ? -bw - gap / 2 : gap / 2), _h / 2 + ((bi < 2) ? -bh - gap / 2 : gap / 2), bw, bh] as Array<Number>;
        }
        var kept = ctrl.glowKept();
        var words = kept.words();
        _recent = kept.recent();
        _notes = new GlowNotes(words, _recent);
        _rows = [] as Array<GlowRow>;
        _lines = [] as Array<String>;
        _cards = [] as Array<ResourceId>;
        _words = [] as Array<String>;
        _wordFit = new Array<Number>[words.size()];
        for (var i = 0; i < words.size(); i++) {
            _words.add((words[i] as GlowRaw)[0] as String);
            _wordFit[i] = 0;
        }
        var coresMap = WatchUi.loadResource(Rez.JsonData.GlowCores) as Dictionary<String, Array<Array<Number>>>;
        var rawCores = coresMap[isGarden() ? "garden" : "stars"] as Array<Array<Number>>;
        _coreCount = rawCores.size();
        _coreX = new Array<Number>[_coreCount];
        _coreY = new Array<Number>[_coreCount];
        _coreC2 = new Array<Number>[_coreCount];
        _coreC3 = new Array<Number>[_coreCount];
        _corePeriod = new Array<Number>[_coreCount];
        _coreColPaper = new Array<Number>[_coreCount];
        _coreColNight = new Array<Number>[_coreCount];
        _coreBox = new Array<Number>[_coreCount];
        _drawnRadii = new Array<Number>[_coreCount];
        var ox = (_w - _side) / 2;
        var oy = (_h - _side) / 2;
        var mipPad = _mip ? 0 : 1;
        for (var ci = 0; ci < _coreCount; ci++) {
            var c = rawCores[ci];
            var cx = ox + c[0] * _side / 3200;
            var cy = oy + c[1] * _side / 3200;
            var rMax = c[3] * _side / 3200 + mipPad;
            _coreX[ci] = cx;
            _coreY[ci] = cy;
            _coreC2[ci] = c[2];
            _coreC3[ci] = c[3];
            _corePeriod[ci] = 7000 + 900 * (ci % 5);
            _coreColPaper[ci] = c[4];
            _coreColNight[ci] = c[5];
            _coreBox[ci] = coveringBox(cx, cy, rMax + 1);
            _drawnRadii[ci] = -1;
        }
        _touchMs = nowMs();
        _openedMs = _touchMs;
        _litMs = _touchMs - WAKE_MS;
        _dim = !isLit();

        _why = ctrl.glowNoVoice();
        var voice = _why == HAS_VOICE && kept.isVoice();
        if (_why == NO_ROOM) {
            _shows = SHOWS_NO_ROOM;
        } else if (!kept.isGuided(voice)) {
            guide(voice);
        } else if (voice) {
            _shows = SHOWS_VOICE;
        }
        relist();
    }

    // ---- a test replaces these ----

    protected function nowMs() as Number { return System.getTimer(); }
    protected function isLit() as Boolean {
        return !(System has :getDisplayMode) || System.getDisplayMode() == System.DISPLAY_MODE_HIGH_POWER;
    }
    protected function pop(slide as WatchUi.SlideType) as Void { WatchUi.popView(slide); }
    protected function requestRedraw() as Void { WatchUi.requestUpdate(); }

    // ---- what it shows ----

    public function shows() as Shows { return _shows; }
    public function isClosing() as Boolean { return _closing; }
    public function noVoice() as NoVoice { return _why; }
    public function isMoving() as Boolean { return _period > 0; }
    public function holdsPictures() as Boolean { return _paper != null || _night != null || _notesCache != null; }
    public function firstRow() as Number { return _first; }
    public function rows() as Array<GlowRow> { return _rows; }
    public function mark() as Number? { return _mark; }
    public function taken() as String? { return _note; }

    (:debug)
    public function testPeriod() as Number { return _period; }
    (:debug)
    public function testTimerNull() as Boolean { return _timer == null; }
    (:debug)
    public function testCoreBox(i as Number) as Number { return _coreBox[i]; }
    (:debug)
    public function testDrawnRadius(i as Number) as Number { return _drawnRadii[i]; }
    (:debug)
    public function testDrawnWordKey() as Number { return _drawnWordKey; }
    (:debug)
    public function testNotesCacheBuilds() as Number { return _notesCacheBuilds; }
    (:debug)
    public function testHasNotesCache() as Boolean { return _notesCache != null; }

    private function isGarden() as Boolean { return _scene.equals("garden"); }
    private function wantsVoice() as Boolean { return _shows == SHOWS_VOICE; }
    private function isTheFour() as Boolean { return _notes.isTop() && _first == 0; }

    // Whether `return to voice` stands under the four.
    private function canReturn() as Boolean { return _notes.isTop() && _why == HAS_VOICE; }

    private function say(id as ResourceId) as String {
        var s = _strings[id];
        if (s == null) {
            s = WatchUi.loadResource(id) as String;
            _strings[id] = s;
        }
        return s;
    }

    // The first glow says what glow does before it takes anything in. Without voice that is one card, and the ones
    // about voice still come before the first return to it.
    private function guide(voice as Boolean) as Void {
        _shows = SHOWS_GUIDE;
        _card = 0;
        _text = null;
        if (voice) {
            _cards = [Rez.Strings.GlowGuide1, Rez.Strings.GlowGuide2, Rez.Strings.GlowGuide3] as Array<ResourceId>;
        } else {
            _cards = [(_why == NO_VOICE_WATCH) ? Rez.Strings.GlowGuideNoVoice : Rez.Strings.GlowGuideNotes] as Array<ResourceId>;
        }
    }

    private function relist() as Void {
        _rows = _notes.rows();
        _mark = null;
        goTo(0);
    }

    private function goTo(first as Number) as Void {
        _first = first;
        _notesCacheValid = false;
        _lines = [] as Array<String>;
        for (var i = first; i < first + PER_PAGE && i < _rows.size(); i++) {
            _lines.add(isTheFour() ? _rows[i].label : fitted(_rows[i].label));
        }
    }

    // A label in at most two lines for its box, of about the same length if they fit. Only an owner's own long words
    // don't fit whole.
    public function fitted(label as String) as String {
        var b = box(0);
        var w = b[2] - _w / 50;
        var fit = Graphics.fitTextToArea(label, Graphics.FONT_XTINY, w, b[3], true);
        if (fit == null) {
            return label;
        }
        if (fit.find("\n") != null) {
            var two = FaceDraw.split(label);
            if (two.size() == 2 && isLine(two[0], w, b[3] / 2) && isLine(two[1], w, b[3] / 2)) {
                return two[0] + "\n" + two[1];
            }
        }
        return fit;
    }

    private function isLine(text as String, w as Number, h as Number) as Boolean {
        return Graphics.fitTextToArea(text, Graphics.FONT_XTINY, w, h, false) != null;
    }

    // [x, y, width, height] of one of the four places for a choice.
    private function box(i as Number) as Array<Number> {
        return _boxes[i];
    }

    // Returns 0..3 iff the entire circle (x, y, pad) lies strictly inside _boxes[i] including its bh/3 rounded corners.
    private function coveringBox(x as Number, y as Number, pad as Number) as Number {
        for (var i = 0; i < PER_PAGE; i++) {
            var b = _boxes[i];
            var bx = b[0];
            var by = b[1];
            var bw = b[2];
            var bh = b[3];
            if (x - pad < bx || x + pad > bx + bw || y - pad < by || y + pad > by + bh) {
                continue;
            }
            var cr = bh / 3;
            var inLeft = x < bx + cr;
            var inRight = x > bx + bw - cr;
            var inTop = y < by + cr;
            var inBot = y > by + bh - cr;
            if ((inLeft || inRight) && (inTop || inBot)) {
                if (cr <= pad) {
                    continue;
                }
                var cx = inLeft ? (bx + cr) : (bx + bw - cr);
                var cy = inTop ? (by + cr) : (by + bh - cr);
                var dx = x - cx;
                var dy = y - cy;
                var lim = cr - pad;
                if (dx * dx + dy * dy > lim * lim) {
                    continue;
                }
            }
            return i;
        }
        return -1;
    }

    // ---- what the owner does ----

    // False when it only woke the screen.
    private function isTouch() as Boolean {
        var now = nowMs();
        var counts = !_dim && now - _litMs >= WAKE_MS;
        _touchMs = now;
        pace();
        return counts && !_closing;
    }

    // A finger is on the screen.
    public function onFinger() as Void { _touchMs = nowMs(); }

    public function touch(x as Number, y as Number) as Void {
        var counts = isTouch();
        if (_closing) {
            return;
        }
        _ringAt = _clock;
        _ringX = x;
        _ringY = y;
        pace();
        requestRedraw();
        if (!counts) {
            return;
        }
        if (_mark != null) {
            _mark = null;
            _notesCacheValid = false;
        }
        if (_shows == SHOWS_VOICE) {
            if (x >= _w / 4 && x < _w * 3 / 4 && y >= _h * 72 / 100) {
                toNotes();
            }
        } else if (_shows == SHOWS_GUIDE) {
            if (y > _h * 72 / 100) {
                onGuide();
            }
        } else if (_shows == SHOWS_NOTES) {
            if (_note != null) {
                _note = null;
            } else {
                touchList(x, y);
            }
        }
    }

    // Between the choices and beside them a touch does nothing, or a missed one would turn the microphone on.
    private function touchList(x as Number, y as Number) as Void {
        var last = box(PER_PAGE - 1);
        if (y < box(0)[1]) {
            if (!_notes.isTop()) {
                back();
            }
        } else if (y >= last[1] + last[3]) {
            if (isTheFour() && canReturn()) {
                toVoice();
            }
        } else {
            for (var i = 0; i < _lines.size(); i++) {
                var b = box(i);
                if (x >= b[0] && x < b[0] + b[2] && y >= b[1] && y < b[1] + b[3]) {
                    choose(_rows[_first + i]);
                    return;
                }
            }
        }
    }

    private function choose(row as GlowRow) as Void {
        if (row.note != null && !_mic.takesNote()) {
            if (!_mic.isCrowded()) {
                _mic.closeFull();
            }
            return;
        }
        var note = _notes.choose(row);
        if (note != null) {
            if (!_mic.addNote(GlowText.json(note, row.isRecent))) {
                _mic.closeFull();
                return;
            }
            _note = note[0];
            _noteAt = _clock;
            _recent = GlowKept.withNote(_recent, note);
            _recentNew = true;
            _notes.setRecent(_recent);
        }
        relist();
    }

    private function toNotes() as Void {
        _shows = SHOWS_NOTES;
        _chosen = false;
        _mic.want(false);
    }

    // Paper comes at once with `microphone is starting`; if the microphone fails, followMic flips back to night.
    private function toVoice() as Void {
        var no = _ctrl.glowNoVoice();
        if (no != HAS_VOICE) {
            var nextWhy = (no == NO_ROOM) ? NO_VOICE_ROOM : no;
            if (nextWhy != _why) {
                _why = nextWhy;
                _notesCacheValid = false;
            }
            return;
        }
        if (!_ctrl.glowKept().isGuided(true)) {
            guide(true);
            return;
        }
        _shows = SHOWS_VOICE;
        _mark = null;
        _note = null;
        _chosen = true;
        _wordsAt = -1;
        dropNotesCache();
        if (_loads == 2 || !_drawn) {
            _mic.want(true);
        }
        pace();
    }

    private function onGuide() as Void {
        _card++;
        _text = null;
        if (_card == _cards.size()) {
            var voice = _card > 1;
            _ctrl.glowKept().setGuided(voice);
            _shows = SHOWS_NOTES;
            if (voice) {
                toVoice();
            }
        }
    }

    // A finger went up, from this height.
    public function swipeUp(fromY as Number) as Void {
        if (!isTouch()) {
            return;
        }
        if (_shows != SHOWS_NOTES || _rows.size() <= PER_PAGE || fromY >= _h * 5 / 6) {
            leave();
        } else {
            turnPage(PER_PAGE);
        }
    }

    public function swipeDown() as Void {
        if (isTouch()) {
            turnPage(-PER_PAGE);
        }
    }

    private function turnPage(by as Number) as Void {
        if (_shows == SHOWS_NOTES && _first + by >= 0 && _first + by < _rows.size()) {
            _mark = null;
            _note = null;
            goTo(_first + by);
            requestRedraw();
        }
    }

    // The keys move a mark in reading order, over the pages and round. The way back to voice comes after the four.
    private function moveMark(by as Number) as Void {
        var n = _rows.size();
        var m = _mark;
        var canReturn = canReturn();
        if (m == null) {
            m = (by > 0) ? _first : _first + _lines.size() - 1;
            if (by < 0 && _first == 0 && canReturn) {
                m = MARK_RETURN;
            }
        } else if (m == MARK_RETURN) {
            m = (by < 0) ? PER_PAGE - 1 : ((n > PER_PAGE) ? PER_PAGE : 0);
        } else if (canReturn && ((by > 0) ? m == PER_PAGE - 1 : m == ((n > PER_PAGE) ? PER_PAGE : 0))) {
            m = MARK_RETURN;
        } else {
            m = (m + by + n) % n;
        }
        _note = null;
        _mark = m;
        _notesCacheValid = false;
        var first = (m == MARK_RETURN) ? 0 : m / PER_PAGE * PER_PAGE;
        if (first != _first) {
            goTo(first);
        }
    }

    private function pickMarked() as Void {
        var m = _mark;
        if (m == null || _note != null) {
            return;
        }
        _mark = null;
        _notesCacheValid = false;
        if (m != MARK_RETURN) {
            choose(_rows[m]);
        } else if (canReturn()) {
            toVoice();
        }
    }

    // The first press on a dimmed screen only wakes it. The next always acts: some watches don't light up for a key.
    private function isPress() as Boolean {
        var wakes = _dim && !_pressedDim;
        _pressedDim = _dim;
        _touchMs = nowMs();
        pace();
        return !wakes && !_closing;
    }

    public function press(key as WatchUi.Key) as Void {
        if (!isPress()) {
            return;
        }
        if (key == WatchUi.KEY_ESC) {
            back();
        } else if (key == WatchUi.KEY_ENTER) {
            if (_shows == SHOWS_VOICE) {
                toNotes();
            } else if (_shows == SHOWS_GUIDE) {
                onGuide();
            } else if (_shows == SHOWS_NOTES) {
                pickMarked();
            }
        } else if (_shows == SHOWS_NOTES && (key == WatchUi.KEY_DOWN || key == WatchUi.KEY_UP)) {
            moveMark((key == WatchUi.KEY_DOWN) ? 1 : -1);
        }
        requestRedraw();
    }

    // Up a level in the lists, and from the recent notes to the four. Anywhere else it closes.
    private function back() as Void {
        if (_shows != SHOWS_NOTES || isTheFour()) {
            leave();
            return;
        }
        _notes.back();
        _note = null;
        relist();
    }

    // Slides away. The microphone goes off only when it has gone, because that stops the app for a moment.
    public function leave() as Void {
        if (_closing) {
            return;
        }
        stop();
        _mic.close();
        pop(isLit() ? WatchUi.SLIDE_UP : WatchUi.SLIDE_IMMEDIATE);
    }

    // The app is stopped, or the page closes. What is remembered is written only now, so that no tap waits for it.
    public function stop() as Void {
        if (_closing) {
            return;
        }
        _closing = true;
        pace();
        var kept = _ctrl.glowKept();
        var chosen = _chosen;
        if (chosen != null) {
            kept.setVoice(chosen);
        }
        kept.flush();
        if (_recentNew) {
            kept.keepRecent(_recent);
        }
    }

    // ---- as time goes by ----

    // Four times a second, lit or dark, from the app's own timer.
    public function tick() as Void {
        if (_closing) {
            return;
        }
        var now = nowMs();
        if (_drawn) {
            if (_loads < 2) {
                if (now - _drawnMs < SETTLE_MS) {
                    if (_mic.voice() == GlowMic.VOICE_OFF) {
                        return;
                    }
                } else if (isLoading()) {
                    return;
                }
            }
        } else if (now - _openedMs < SETTLE_MS) {
            return;
        }
        if (wantsVoice()) {
            followMic(now);
        } else if (_shows != SHOWS_GUIDE && now - _touchMs >= IDLE_MS) {
            leave();
            return;
        }
        if (_why == NO_VOICE_MIC) {
            if (now - _whyMs >= WHY_MS) {
                _why = HAS_VOICE; // the next try may work
                _notesCacheValid = false;
                requestRedraw();
            }
        } else if (_why == NO_VOICE_JOURNAL || _why == NO_VOICE_ROOM) {
            var no = _ctrl.glowNoVoice();
            if (no != _why && no != NO_ROOM) {
                _why = no;
                _notesCacheValid = false;
                requestRedraw();
            }
        }
        if (_dim && wantsVoice() && dimMinute() != _dimMinute) {
            requestRedraw();
        }
    }

    private function dimMinute() as Number { return (nowMs() & 0x7FFFFFFF) / DIM_MOVES_MS; } // never below zero

    // One picture a tick, because each stops the app for a moment.
    private function isLoading() as Boolean {
        while (_loads < 2) {
            var paper = _loads == 1;
            _loads++;
            if (_shows != SHOWS_NO_ROOM && (!paper || _why == HAS_VOICE) && (paper ? _paper : _night) == null) {
                load(paper);
                return true;
            }
        }
        return false;
    }

    private function followMic(now as Number) as Void {
        var voice = _mic.voice();
        if (voice == GlowMic.VOICE_FAILED) {
            _shows = SHOWS_NOTES;
            _touchMs = now;
            _why = NO_VOICE_MIC;
            _whyMs = now;
            while (!_notes.isTop()) {
                _notes.back();
            }
            relist();
        } else if (voice == GlowMic.VOICE_OFF) {
            _mic.want(true);
        } else if (voice == GlowMic.VOICE_ON && _wordsAt < 0) {
            _shows = SHOWS_VOICE;
            _note = null;
            _wordsAt = _clock;
            while (!_notes.isTop()) {
                _notes.back();
            }
            relist(); // the notes begin at the four again
        } else if (voice == _voiceDrawn) {
            return;
        }
        pace();
        requestRedraw();
    }

    public function onPowerChanged(high as Boolean) as Void {
        if (high && _dim) {
            _litMs = nowMs();
        }
        _dim = !high;
        _pressedDim = false;
        if (high) {
            _drawnValid = false;
        }
        pace();
        requestRedraw();
    }

    // Runs the timer only while something should move, and as slowly as that allows.
    private function pace() as Void {
        var period = 0;
        if (!_closing && !_hidden && !_dim) {
            if (_clock - _ringAt < RING_MS) {
                period = FAST_MS;
            } else if (_note != null) {
                var rem = NOTE_MS - (_clock - _noteAt);
                if (rem < FAST_MS) {
                    rem = FAST_MS;
                }
                period = (rem < SLOW_MS) ? rem : SLOW_MS;
            } else if ((_shows == SHOWS_VOICE || _shows == SHOWS_NOTES)
                    && ((System has :getDisplayMode) || nowMs() - _touchMs < IDLE_MS)) {
                period = SLOW_MS;
            }
        }
        if (period == _period) {
            return;
        }
        var timer = _timer;
        if (timer != null) {
            timer.stop();
        }
        _period = period;
        if (period > 0) {
            if (timer == null) {
                timer = new Timer.Timer();
                _timer = timer;
            }
            timer.start(method(:beat), period, true);
            _beatMs = nowMs();
        } else {
            _timer = null;
        }
    }

    public function beat() as Void {
        var now = nowMs();
        var ms = now - _beatMs;
        _beatMs = now;
        if (_mic.isLeaving()) {
            return; // the app is about to stand still, and the ring would be seen to stop
        }
        _clock += (ms > 2 * _period) ? 2 * _period : ms;
        if (_note != null && _clock - _noteAt >= NOTE_MS) {
            _note = null;
            _noteFit = null;
            _noteFitSrc = null;
        }
        if (isBeatDirty()) {
            requestRedraw();
        }
        pace();
    }

    private function coreRadius(i as Number) as Number {
        var period = _corePeriod[i];
        var at = (_clock + i * 1300) % period * 2;
        if (at > period) {
            at = 2 * period - at;
        }
        var c2 = _coreC2[i];
        return (c2 + (_coreC3[i] - c2) * at / period) * _side / 3200 + (_mip ? 0 : 1);
    }

    private function voiceWordKey() as Number {
        if (_wordsAt < 0) {
            return -1;
        }
        var ms = _clock - _wordsAt - WORD_MS / 4;
        var wn = _words.size();
        if (wn == 0 || ms < 0 || ms % WORD_MS >= WORD_LIVES_MS) {
            return -1;
        }
        var idx = (ms / WORD_MS) % wn;
        if (_wordFit[idx] == -1) {
            return -1;
        }
        var age = ms % WORD_MS;
        var a = _mip ? 100 : ((age < 1200) ? 30 + age * 70 / 1200 : ((age > WORD_LIVES_MS - 1600) ? 30 + (WORD_LIVES_MS - age) * 70 / 1600 : 100));
        return (idx << 8) | a;
    }

    private function isBeatDirty() as Boolean {
        if (!_drawnValid || _drawnShows != _shows) {
            return true;
        }
        if (_drawnRing || (_clock - _ringAt) < RING_MS) {
            return true;
        }
        if (_drawnNote != _note) {
            return true;
        }
        var plain = _shows == SHOWS_GUIDE || _shows == SHOWS_NO_ROOM;
        if (plain) {
            return false;
        }
        var paper = _shows == SHOWS_VOICE;
        if (paper && _mic.voice() == GlowMic.VOICE_ON) {
            if (voiceWordKey() != _drawnWordKey) {
                return true;
            }
        }
        var skip = paper ? null : starByWords();
        var hideInBox = !paper && _note == null;
        var lineCount = _lines.size();
        for (var i = 0; i < _coreCount; i++) {
            var r = -1;
            if (i != skip) {
                var bIdx = _coreBox[i];
                if (!hideInBox || bIdx < 0 || bIdx >= lineCount) {
                    r = coreRadius(i);
                }
            }
            if (r != _drawnRadii[i]) {
                return true;
            }
        }
        return false;
    }

    public function onShow() as Void {
        _hidden = false;
        _drawnValid = false;
        pace();
    }

    // Also when a notification lies on top, and then everything stays.
    public function onHide() as Void {
        _hidden = true;
        _drawnValid = false;
        dropNotesCache();
        pace();
        if (_closing) {
            _paper = null;
            _night = null;
        }
    }

    private function dropNotesCache() as Void {
        _notesCache = null;
        _notesCacheValid = false;
    }

    // ---- pictures ----

    private function load(paper as Boolean) as Void {
        if ((paper ? _paper : _night) != null) {
            return;
        }
        try {
            var id = isGarden() ? (paper ? Rez.Drawables.GlowGardenPaper : Rez.Drawables.GlowGardenNight)
                : (paper ? Rez.Drawables.GlowStarsPaper : Rez.Drawables.GlowStarsNight);
            var pic = WatchUi.loadResource(id) as Graphics.BitmapType;
            if (paper) {
                _paper = pic;
            } else {
                _night = pic;
            }
        } catch (_) {} // the plain ground will do
    }

    public function onUpdate(dc as Graphics.Dc) as Void {
        var voice = _mic.voice();
        _voiceDrawn = voice; // in the dark too, or every tick would ask for it again
        _dimMinute = dimMinute();
        if (System has :getDisplayMode && System.getDisplayMode() == System.DISPLAY_MODE_OFF) {
            _drawnValid = false;
            return;
        }
        if (!isLit()) {
            _drawnValid = false;
            drawDim(dc, voice);
        } else {
            draw(dc, voice);
        }
        if (!_drawn) {
            _drawn = true;
            _drawnMs = nowMs();
        }
        if (_shows != SHOWS_VOICE) {
            _mic.shown();
        }
    }

    // The palette: words, the ground, and the edge of a choice.
    private function ink(paper as Boolean) as Number { return paper ? (_mip ? 0x000000 : 0x382E26) : (_mip ? 0xFFFFFF : 0xE8F8F3); }
    private function ground(paper as Boolean) as Number { return paper ? (_mip ? 0xFFFFFF : 0xFDF5E7) : (_mip ? 0x000000 : 0x04101C); }
    private function edge() as Number { return _mip ? 0x55AAAA : 0x2E6E66; }

    // Black, as the main screen is. It has to say that the microphone is on, and it can stand there for an hour, so
    // the line moves a little every minute.
    private function drawDim(dc as Graphics.Dc, voice as GlowMic.Voice) as Void {
        dc.setColor(Graphics.COLOR_BLACK, Graphics.COLOR_BLACK);
        dc.clear();
        if (wantsVoice()) {
            dc.setColor(0x8A8278, Graphics.COLOR_TRANSPARENT);
            dc.drawText(_w / 2 + (_dimMinute % 3 - 1) * _w / 60, _h / 2 + (_dimMinute % 5 - 2) * _h / 60, Graphics.FONT_XTINY,
                say((voice == GlowMic.VOICE_ON) ? Rez.Strings.GlowOn : Rez.Strings.GlowWaiting), CENTRE);
        }
    }

    private function draw(dc as Graphics.Dc, voice as GlowMic.Voice) as Void {
        var paper = _shows == SHOWS_VOICE;
        var plain = _shows == SHOWS_GUIDE || _shows == SHOWS_NO_ROOM;
        if (!_closing && !plain) {
            load(paper);
        }
        var pic = plain ? null : (paper ? _paper : _night);
        if (pic == null || pic.getWidth() < _w) {
            dc.setColor(ground(paper), ground(paper));
            dc.clear();
        }
        if (pic != null) {
            dc.drawBitmap((_w - pic.getWidth()) / 2, (_h - pic.getHeight()) / 2, pic);
        }
        dc.setAntiAlias(true);
        if (!plain) {
            drawCores(dc, paper);
        }
        drawRing(dc, paper);
        dc.setPenWidth(1);
        _drawnWordKey = -1;
        if (paper) {
            if (voice == GlowMic.VOICE_ON) {
                drawWord(dc);
            } else {
                onPicture(dc, _w / 2, _h * 42 / 100, Graphics.FONT_XTINY, say(Rez.Strings.GlowWaiting), ink(true), true);
            }
            drawPaperNotes(dc);
        } else if (_shows == SHOWS_GUIDE) {
            drawText(dc, say(_cards[_card]), 15, 70);
            if (_cards.size() > 1) {
                for (var i = 0; i < _cards.size(); i++) {
                    dot(dc, _w / 2 + (2 * i - _cards.size() + 1) * _w / 48, _h * 735 / 1000, i == _card);
                }
            }
            var b = [_w * 31 / 100, _h * 775 / 1000, _w * 38 / 100, _h * 135 / 1000];
            button(dc, b, say((_card == _cards.size() - 1) ? Rez.Strings.GlowGotIt : Rez.Strings.GlowNext), Graphics.FONT_XTINY, false);
        } else if (_shows == SHOWS_NO_ROOM) {
            drawText(dc, say(Rez.Strings.GlowNoRoom), 20, 80);
        } else {
            drawNotesCached(dc);
        }
        _drawnShows = _shows;
        _drawnRing = (_clock - _ringAt) < RING_MS;
        _drawnNote = _note;
        _drawnValid = true;
    }

    // [x, y, smallest radius, largest, colour on paper, on night], precomputed in initialize().
    private function drawCores(dc as Graphics.Dc, paper as Boolean) as Void {
        var skip = paper ? null : starByWords();
        var hideInBox = !paper && _note == null;
        var lineCount = _lines.size();
        for (var i = 0; i < _coreCount; i++) {
            if (i == skip) {
                _drawnRadii[i] = -1;
                continue;
            }
            if (hideInBox) {
                var bIdx = _coreBox[i];
                if (bIdx >= 0 && bIdx < lineCount) {
                    _drawnRadii[i] = -1;
                    continue;
                }
            }
            var r = coreRadius(i);
            _drawnRadii[i] = r;
            dc.setColor(paper ? _coreColPaper[i] : _coreColNight[i], Graphics.COLOR_TRANSPARENT);
            dc.fillCircle(_coreX[i], _coreY[i], r);
        }
    }

    // In Stars one core is beside the words at the top and one beside those at the bottom, where they read as a comma
    // or a full stop. The one that would now is not drawn.
    private function starByWords() as Number? {
        if (isGarden() || _note != null) {
            return null;
        }
        return isTheFour() ? (canReturn() ? STAR_BELOW : null) : STAR_ABOVE;
    }

    private function drawRing(dc as Graphics.Dc, paper as Boolean) as Void {
        var age = _clock - _ringAt;
        if (age >= RING_MS) {
            return;
        }
        var r = (age < RING_MS / 2) ? 2 + 43 * age / (RING_MS / 2) : 45 + 17 * (age - RING_MS / 2) / (RING_MS / 2);
        dc.setPenWidth(2);
        dc.setColor(paper ? (_mip ? 0xFFAA00 : 0xF4B23E) : (_mip ? 0x55FFAA : 0x58F8A8), Graphics.COLOR_TRANSPARENT);
        dc.drawCircle(_ringX, _ringY, r * _w / 200);
    }

    // Words straight on a picture have an edge in the colour of its ground, or its lines run through the letters.
    private function onPicture(dc as Graphics.Dc, x as Number, y as Number, font as Graphics.FontDefinition, text as String, color as Number, paper as Boolean) as Void {
        dc.setColor(ground(paper), Graphics.COLOR_TRANSPARENT);
        for (var i = 0; i < 4; i++) {
            dc.drawText(x + ((i % 2 == 0) ? -EDGE : EDGE), y + ((i < 2) ? -EDGE : EDGE), font, text, CENTRE);
        }
        dc.setColor(color, Graphics.COLOR_TRANSPARENT);
        dc.drawText(x, y, font, text, CENTRE);
    }

    // One of the owner's words at a time. Ink comes and goes through a warm tan, because white would show on the stars.
    private function drawWord(dc as Graphics.Dc) as Void {
        if (_wordsAt < 0) {
            return;
        }
        var ms = _clock - _wordsAt - WORD_MS / 4;
        var wn = _words.size();
        if (wn == 0 || ms < 0 || ms % WORD_MS >= WORD_LIVES_MS) {
            return;
        }
        var idx = (ms / WORD_MS) % wn;
        var word = _words[idx];
        var wf = _wordFit[idx];
        if (wf == 0) {
            wf = (dc.getTextWidthInPixels(word, Graphics.FONT_SMALL) <= _w * 6 / 10) ? 1 : -1;
            _wordFit[idx] = wf;
        }
        if (wf < 0) {
            return;
        }
        var age = ms % WORD_MS;
        var a = (age < 1200) ? 30 + age * 70 / 1200 : ((age > WORD_LIVES_MS - 1600) ? 30 + (WORD_LIVES_MS - age) * 70 / 1600 : 100);
        var b = 100 - a;
        var color = _mip ? 0x000000 : ((0x38 * a + 0xE6 * b) / 100 << 16) | ((0x2E * a + 0xC8 * b) / 100 << 8) | ((0x26 * a + 0x9C * b) / 100);
        var spots = isGarden() ? GARDEN_SPOTS : STARS_SPOTS;
        var spot = spots[(ms / WORD_MS) % spots.size()];
        onPicture(dc, _w * spot[0] / 100, _h * spot[1] / 100, Graphics.FONT_SMALL, word, color, true);
        _drawnWordKey = (idx << 8) | (_mip ? 100 : a);
    }

    // Nothing but text, in the middle between two heights, each line as wide as the screen is there.
    private function drawText(dc as Graphics.Dc, text as String, topPct as Number, bottomPct as Number) as Void {
        var step = FaceDraw.lineStep(dc.getFontHeight(Graphics.FONT_XTINY));
        var lines = _text;
        if (lines == null) {
            var n = 0;
            do {
                n++;
                _textY = (_h * (topPct + bottomPct) / 100 - n * step) / 2;
                lines = FaceDraw.wrap(dc, text, Graphics.FONT_XTINY, _textY, _h, _w / 20);
            } while (lines.size() > n && n < 12);
            _text = lines;
        }
        dc.setColor(ink(false), Graphics.COLOR_TRANSPARENT);
        for (var i = 0; i < lines.size(); i++) {
            dc.drawText(_w / 2, _textY + i * step, Graphics.FONT_XTINY, lines[i], Graphics.TEXT_JUSTIFY_CENTER);
        }
    }

    // One that is marked is turned inside out, which reads on every screen.
    private function button(dc as Graphics.Dc, b as Array<Number>, text as String, font as Graphics.FontDefinition, marked as Boolean) as Void {
        dc.setColor(marked ? ink(false) : 0x000000, Graphics.COLOR_TRANSPARENT);
        dc.fillRoundedRectangle(b[0], b[1], b[2], b[3], b[3] / 3);
        if (!marked) {
            dc.setPenWidth(2);
            dc.setColor(edge(), Graphics.COLOR_TRANSPARENT);
            dc.drawRoundedRectangle(b[0], b[1], b[2], b[3], b[3] / 3);
            dc.setPenWidth(1);
        }
        dc.setColor(marked ? 0x000000 : ink(false), Graphics.COLOR_TRANSPARENT);
        dc.drawText(b[0] + b[2] / 2, b[1] + b[3] / 2, font, text, CENTRE);
    }

    private function dot(dc as Graphics.Dc, x as Number, y as Number, isThis as Boolean) as Void {
        dc.setColor(isThis ? ink(false) : edge(), Graphics.COLOR_TRANSPARENT);
        dc.fillCircle(x, y, isThis ? (_w + 40) / 80 : (_w + 70) / 140);
    }

    // The pages turn up and down, so their dots stand on the left, by those keys. The picture goes behind them, or a
    // star reads as one more page. A list with more pages than dots shows about where it is.
    private function drawPages(dc as Graphics.Dc) as Void {
        var of = (_rows.size() + PER_PAGE - 1) / PER_PAGE;
        var at = _first / PER_PAGE;
        if (of > MOST_DOTS) {
            at = (at == 0) ? 0 : ((at == of - 1) ? MOST_DOTS - 1 : 1 + (at - 1) * (MOST_DOTS - 2) / (of - 2));
            of = MOST_DOTS;
        }
        var round = _w == _h;
        var half = (of + 1) * _w / 48;
        if (half < _h * 15 / 100) {
            half = _h * 15 / 100;
        }
        var r = _w * 17 / 1000;
        dc.setColor(ground(false), Graphics.COLOR_TRANSPARENT);
        dc.fillRoundedRectangle(-r, _h / 2 - half, r + _w * (round ? 54 : 34) / 1000, 2 * half, r);
        for (var i = 0; i < of; i++) {
            dot(dc, _w * (round ? 34 : 18) / 1000, _h / 2 + (2 * i - of + 1) * _w / 48, i == at);
        }
    }

    // Seam for unit-testing Graphics Pool exhaustion fallback without overflowing the simulator pool.
    protected function createNotesCache() as Graphics.BufferedBitmapReference {
        return Graphics.createBufferedBitmap({ :width => _w, :height => _h });
    }

    // Caches the static notes foreground (rounded buttons, labels, page dots, strip) onto a transparent
    // BufferedBitmap on AMOLED watches so 2 Hz star breathing and 20 FPS touch rings blit in ~1 ms instead of
    // re-rasterizing shapes and outlined text. Falls back directly to drawNotes(dc) on MIP or pool exhaustion.
    private function drawNotesCached(dc as Graphics.Dc) as Void {
        if (_mip || _closing || _note != null || _notesCacheFailed) {
            drawNotes(dc);
            return;
        }
        try {
            var cache = _notesCache;
            if (cache == null) {
                cache = createNotesCache();
                _notesCache = cache;
                _notesCacheValid = false;
            }
            var bmp = cache.get() as Graphics.BufferedBitmap?;
            if (bmp == null) {
                dropNotesCache();
                _notesCacheFailed = true;
                drawNotes(dc);
                return;
            }
            if (!_notesCacheValid || !bmp.isCached()) {
                var bdc = bmp.getDc();
                bdc.setColor(Graphics.COLOR_TRANSPARENT, Graphics.COLOR_TRANSPARENT);
                bdc.clear();
                bdc.setAntiAlias(true);
                bdc.setPenWidth(1);
                drawNotes(bdc);
                _notesCacheValid = true;
                _notesCacheBuilds++;
            }
            dc.drawBitmap(0, 0, bmp);
        } catch (_) {
            dropNotesCache();
            _notesCacheFailed = true;
            drawNotes(dc);
        }
    }

    private function drawNotes(dc as Graphics.Dc) as Void {
        var note = _note;
        if (note != null) {
            if (_noteFitSrc != note) {
                var fit = Graphics.fitTextToArea(note, Graphics.FONT_SMALL, _w * 74 / 100, 4 * dc.getFontHeight(Graphics.FONT_SMALL) - 1, true); // three lines
                _noteFit = (fit != null) ? fit : note;
                _noteFitSrc = note;
            }
            onPicture(dc, _w / 2, _h * 40 / 100, Graphics.FONT_SMALL, _noteFit as String, ink(false), false);
            return;
        }
        var four = isTheFour();
        for (var i = 0; i < _lines.size(); i++) {
            button(dc, box(i), _lines[i], four ? Graphics.FONT_TINY : Graphics.FONT_XTINY, _first + i == _mark);
        }
        if (_rows.size() > PER_PAGE) {
            drawPages(dc);
        }
        var title = _notes.title();
        if (!four) {
            onPicture(dc, _w / 2, _h * 19 / 100, Graphics.FONT_XTINY, (title != null) ? "‹ " + title : say(Rez.Strings.GlowRecent), ink(false), false);
        } else {
            drawStrip(dc);
        }
    }

    // Quiet `notes` target at the bottom of paper, mirroring `return to voice` on night.
    private function drawPaperNotes(dc as Graphics.Dc) as Void {
        var y = _h * 82 / 100;
        var text = say(Rez.Strings.GlowToNotes);
        if (_mip) {
            var lh = dc.getFontHeight(Graphics.FONT_XTINY);
            var w = dc.getTextWidthInPixels(text, Graphics.FONT_XTINY) + _w / 12;
            dc.setColor(0xFFFFFF, Graphics.COLOR_TRANSPARENT);
            dc.fillRoundedRectangle((_w - w) / 2, y - lh / 2, w, lh, lh / 3);
        }
        onPicture(dc, _w / 2, y, Graphics.FONT_XTINY, text, ink(true), true);
    }

    // Under the four: the way back to voice, or why there is none, in two lines where the dot is.
    private function drawStrip(dc as Graphics.Dc) as Void {
        var y = _h * 82 / 100;
        var lh = dc.getFontHeight(Graphics.FONT_XTINY);
        if (canReturn()) {
            var text = say(Rez.Strings.GlowReturn);
            var w = dc.getTextWidthInPixels(text, Graphics.FONT_XTINY) + _w / 12;
            if (_mark == MARK_RETURN) {
                button(dc, [(_w - w) / 2, y - lh / 2, w, lh], text, Graphics.FONT_XTINY, true);
                return;
            }
            if (_mip) { // 64 colours have no soft stars, so the words need more than an edge
                dc.setColor(0x000000, Graphics.COLOR_TRANSPARENT);
                dc.fillRoundedRectangle((_w - w) / 2, y - lh / 2, w, lh, lh / 3);
            }
            onPicture(dc, _w / 2, y, Graphics.FONT_XTINY, text, ink(false), false);
            return;
        }
        var why = whyText();
        if (why == null) {
            return;
        }
        var at = why.find(" · ");
        if (at != null) {
            y = _h * 77 / 100;
            onPicture(dc, _w / 2, y + lh * 92 / 100, Graphics.FONT_XTINY, why.substring(at + 3, why.length()) as String, ink(false), false);
            why = why.substring(0, at) as String;
        }
        onPicture(dc, _w / 2, y, Graphics.FONT_XTINY, why, ink(false), false);
    }

    private function whyText() as String? {
        switch (_why) {
            case NO_VOICE_MIC: return say(Rez.Strings.GlowMicFailed);
            case NO_VOICE_JOURNAL: return say(Rez.Strings.GlowOldJournal);
            case NO_VOICE_ROOM: return say(Rez.Strings.GlowFewRoom);
        }
        return null; // the card of a watch without voice has said so
    }
}

// A swipe up or down arrives as the behaviour of the DOWN or UP key. Only a finger sends drags first.
class GlowPageDelegate extends WatchUi.BehaviorDelegate {
    private var _page as GlowPage;
    private var _finger as Finger;

    public function initialize(page as GlowPage) {
        BehaviorDelegate.initialize();
        _page = page;
        _finger = new Finger();
    }

    // False, or the swipe never arrives.
    public function onDrag(evt as WatchUi.DragEvent) as Boolean {
        _finger.onDrag(evt);
        _page.onFinger();
        return false;
    }

    public function onTap(evt as WatchUi.ClickEvent) as Boolean {
        var at = evt.getCoordinates();
        _page.touch(at[0], at[1]);
        return true;
    }

    public function onNextPage() as Boolean {
        var from = _finger.lifted();
        if (from != null) {
            _page.swipeUp(from);
        } else {
            _page.press(WatchUi.KEY_DOWN);
        }
        return true;
    }

    public function onPreviousPage() as Boolean {
        if (_finger.lifted() != null) {
            _page.swipeDown();
        } else {
            _page.press(WatchUi.KEY_UP);
        }
        return true;
    }

    // The key, or a swipe to the right.
    public function onBack() as Boolean {
        _page.press(WatchUi.KEY_ESC);
        return true;
    }

    public function onKey(evt as WatchUi.KeyEvent) as Boolean {
        if (evt.getKey() == WatchUi.KEY_ENTER) {
            _page.press(WatchUi.KEY_ENTER);
        }
        return true;
    }

    public function onMenu() as Boolean { return true; }
}

// Tells a swipe from a key.
class Finger {
    private const RECENT_MS as Number = 600;
    private var _fromY as Number = 0;
    private var _ms as Number?;

    public function onDrag(evt as WatchUi.DragEvent) as Void {
        if (evt.getType() == WatchUi.DRAG_TYPE_START) {
            _fromY = evt.getCoordinates()[1];
        }
        _ms = System.getTimer();
    }

    // Where the finger that has just been lifted came down, once, or null when there was none.
    public function lifted() as Number? {
        var ms = _ms;
        _ms = null;
        return (ms != null && System.getTimer() - ms < RECENT_MS) ? _fromY : null;
    }
}

// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Toybox.Application.Storage;
import Toybox.Lang;
import Toybox.StringUtil;
import Toybox.WatchUi;

// What the owner taps, and what the journal gets for it.
// A note is [text, path in the list, the kind of the owner's own word or "", that word or ""].
typedef GlowNote as [String, Array<String>, String, String];

// What came out of a file, Storage or a message: only some of it may be there.
typedef GlowRaw as Array<Object?>;

// One line of a list: its words, and the note it is, or the list it opens.
class GlowRow {
    public var label as String;
    public var note as GlowNote?;
    public var opens as GlowRaw or Number or Null; // a list, or the number of a category
    public var isRecent as Boolean;

    public function initialize(pLabel as String, pNote as GlowNote?, pOpens as GlowRaw or Number or Null, pRecent as Boolean) {
        label = pLabel;
        note = pNote;
        opens = pOpens;
        isRecent = pRecent;
    }
}

module GlowText {
    // The note as the journal wants it.
    function json(note as GlowNote, viaRecent as Boolean) as ByteArray {
        var parts = note[1];
        var text = "{\"text\":" + quoted(note[0]) + ",\"category\":" + quoted(parts[0]) + ",\"parts\":[";
        for (var i = 0; i < parts.size(); i++) {
            text += (i > 0) ? "," + quoted(parts[i]) : quoted(parts[i]);
        }
        text += "]";
        if (note[3].length() > 0) {
            text += ",\"word\":{\"kind\":" + quoted(note[2]) + ",\"value\":" + quoted(note[3]) + "}";
        }
        text += viaRecent ? ",\"via_recent\":true}" : "}";
        return StringUtil.convertEncodedString(text, {
            :fromRepresentation => StringUtil.REPRESENTATION_STRING_PLAIN_TEXT,
            :toRepresentation => StringUtil.REPRESENTATION_BYTE_ARRAY,
            :encoding => StringUtil.CHAR_ENCODING_UTF8
        }) as ByteArray;
    }

    function quoted(text as String) as String {
        var out = "\"";
        var from = 0;
        var chars = text.toCharArray();
        for (var i = 0; i < chars.size(); i++) {
            if (chars[i] == '"' || chars[i] == '\\') {
                out += text.substring(from, i) + "\\";
                from = i;
            }
        }
        return out + text.substring(from, chars.size()) + "\"";
    }

    // Whether the phone would take it as a word: nothing to trim, no control characters, not too long.
    function isWord(text as String) as Boolean {
        var chars = text.toCharArray();
        var n = chars.size();
        if (n == 0 || n > 48 || chars[0] == ' ' || chars[n - 1] == ' ') {
            return false;
        }
        for (var i = 0; i < n; i++) {
            var c = chars[i].toNumber();
            if (c < 0x20 || (c >= 0x7F && c < 0xA0)) {
                return false;
            }
        }
        return true;
    }
}

// The lists, while the page is open. The list itself is made from the Apple Watch's by scripts/glow-notes.py.
// A choice is [id, label, note], or [id, label, tile, choices, template, kind of word, row] where a null is
// something this choice doesn't have. {x} is the owner's word.
class GlowNotes {
    private const CATEGORIES as Array<String> = ["feel", "body", "moment", "mind"];
    private const WORDS_AT as Number = 4; // the owner's own words come after the first four, as on the other watches

    private var _words as GlowRaw;
    private var _recent as Array<GlowNote>;
    private var _path as Array<GlowRaw>;

    public function initialize(words as GlowRaw, recent as Array<GlowNote>) {
        _words = words;
        _recent = recent;
        _path = [] as Array<GlowRaw>;
    }

    // One category is in memory at a time.
    private function category(i as Number) as GlowRaw {
        var from = [Rez.JsonData.GlowFeel, Rez.JsonData.GlowBody, Rez.JsonData.GlowMoment, Rez.JsonData.GlowMind];
        return WatchUi.loadResource(from[i] as ResourceId) as GlowRaw;
    }

    public function isTop() as Boolean { return _path.size() == 0; }

    public function setRecent(recent as Array<GlowNote>) as Void { _recent = recent; }

    // What the list is under, or null at the top.
    public function title() as String? {
        if (_path.size() == 0) {
            return null;
        }
        var at = _path[_path.size() - 1];
        return ((at[2] != null) ? at[2] : at[1]) as String;
    }

    // At the top the four, and then the recent notes.
    public function rows() as Array<GlowRow> {
        var out = [] as Array<GlowRow>;
        if (_path.size() == 0) {
            for (var i = 0; i < CATEGORIES.size(); i++) {
                out.add(new GlowRow(CATEGORIES[i], null, i, false));
            }
            for (var i = 0; i < _recent.size(); i++) {
                out.add(new GlowRow(_recent[i][0], _recent[i], null, true));
            }
            return out;
        }
        var ids = [] as Array<String>;
        for (var i = 0; i < _path.size(); i++) {
            ids.add(_path[i][0] as String);
        }
        var at = _path[_path.size() - 1];
        var choices = at[3] as Array<GlowRaw>;
        for (var i = 0; i < choices.size(); i++) {
            var c = choices[i];
            if (c.size() == 3) {
                out.add(new GlowRow(c[1] as String, [c[2], ids.slice(0, null).add(c[0] as String), "", ""] as GlowNote, null, false));
            } else {
                out.add(new GlowRow(((c[2] != null) ? c[2] : c[1]) as String, null, c, false));
            }
        }
        if (at[5] != null) {
            var own = ownWords(at, ids);
            out = (out.size() > WORDS_AT) ? out.slice(0, WORDS_AT).addAll(own).addAll(out.slice(WORDS_AT, null)) : out.addAll(own);
        }
        return out;
    }

    private function ownWords(at as GlowRaw, ids as Array<String>) as Array<GlowRow> {
        var out = [] as Array<GlowRow>;
        for (var i = 0; i < _words.size(); i++) {
            var word = (_words[i] as GlowRaw)[0] as String;
            var kind = (_words[i] as GlowRaw)[1] as String;
            if (kind.equals(at[5] as String)) {
                var note = [filled(at[4] as String, word), ids, kind, word] as GlowNote;
                out.add(new GlowRow((at[6] != null) ? filled(at[6] as String, word) : word, note, null, false));
            }
        }
        return out;
    }

    private function filled(template as String, word as String) as String {
        var at = template.find("{x}") as Number;
        return template.substring(0, at) + word + template.substring(at + 3, template.length());
    }

    // The note, or null when it opened a list.
    public function choose(row as GlowRow) as GlowNote? {
        var note = row.note;
        if (note != null) {
            _path = [] as Array<GlowRaw>;
            return note;
        }
        var opens = row.opens;
        _path.add((opens instanceof Number) ? category(opens) : opens as GlowRaw);
        return null;
    }

    public function back() as Void {
        if (_path.size() > 0) {
            _path = _path.slice(0, _path.size() - 1);
        }
    }
}

// What stays on the watch between glows, and belongs to one journal: the mark says which. With another mark, or
// with none, all of it goes. A glow that still waits for the phone never does.
class GlowKept {
    public static const MOST_RECENT as Number = 8;
    public static const MOST_WORDS as Number = 256;
    public static const MOST_BYTES as Number = 16000; // of words; Storage takes 32 KB a value

    private var _voice as Boolean = true;
    private var _dirty as Boolean = false;
    private var _guided as Number = 0;           // 1 the card about notes was seen, 2 the ones about voice
    private var _mark as String = "";
    private var _revision as String = "";

    public function initialize() {
        var v = array(read(GlowProto.K_KEPT), 4);
        if (v != null && v[0] instanceof Number && v[1] instanceof Number && v[2] instanceof String && v[3] instanceof String) {
            _voice = (v[0] as Number) == 1;
            _guided = v[1] as Number;
            _mark = v[2] as String;
            _revision = v[3] as String;
        }
    }

    // An array of that size, or of any size for -1.
    public static function array(v as Object?, size as Number) as GlowRaw? {
        return (v instanceof Array && (size < 0 || (v as GlowRaw).size() == size)) ? v as GlowRaw : null;
    }

    // A test makes these fail.
    protected function read(key as Number) as Object? {
        try {
            return Storage.getValue(key);
        } catch (_) {}
        return null;
    }

    protected function write(key as Number, value as Storage.ValueType) as Boolean {
        try {
            Storage.setValue(key, value);
            return true;
        } catch (_) {}
        return false;
    }

    public function isVoice() as Boolean { return _voice; }
    public function isGuided(voice as Boolean) as Boolean { return _guided >= (voice ? 2 : 1); }
    public function revision() as String { return _revision; }

    // Written when the glow closes, so that no tap waits for Storage.
    public function setVoice(voice as Boolean) as Void {
        _dirty = _dirty || voice != _voice;
        _voice = voice;
    }

    public function flush() as Void {
        if (_dirty) {
            save();
        }
    }

    public function setGuided(voice as Boolean) as Void {
        if (!isGuided(voice)) {
            _guided = voice ? 2 : 1;
            save();
        }
    }

    private function save() as Boolean {
        _dirty = false;
        return write(GlowProto.K_KEPT, [_voice ? 1 : 0, _guided, _mark, _revision] as Array<Object> as Storage.ValueType);
    }

    public function isOf(mark as String) as Boolean { return _mark.equals(mark); }

    // The new mark goes last. So wherever this is cut short, the next launch does it again. False when it has
    // to be done again.
    public function follow(mark as String) as Boolean {
        if (isOf(mark)) {
            return true;
        }
        if (!write(GlowProto.K_RECENT, [] as Array<Object> as Storage.ValueType) || !write(GlowProto.K_WORDS, [] as Array<Object> as Storage.ValueType)) {
            return false;
        }
        var was = _mark;
        _voice = true;
        _guided = 0;
        _revision = "";
        _mark = mark;
        if (!save()) {
            _mark = was;
            return false;
        }
        return true;
    }

    public function recent() as Array<GlowNote> {
        var out = [] as Array<GlowNote>;
        var v = array(read(GlowProto.K_RECENT), -1);
        for (var i = 0; v != null && i < v.size() && i < MOST_RECENT; i++) {
            var n = array(v[i], 4);
            var path = (n != null) ? array(n[1], -1) : null;
            if (n != null && path != null && path.size() > 0 && n[0] instanceof String && n[2] instanceof String && n[3] instanceof String) {
                out.add(n as GlowNote);
            }
        }
        return out;
    }

    // Newest first, each once.
    public static function withNote(recent as Array<GlowNote>, note as GlowNote) as Array<GlowNote> {
        var out = [note] as Array<GlowNote>;
        for (var i = 0; i < recent.size() && out.size() < MOST_RECENT; i++) {
            if (!recent[i].toString().equals(note.toString())) {
                out.add(recent[i]);
            }
        }
        return out;
    }

    public function keepRecent(recent as Array<GlowNote>) as Void {
        write(GlowProto.K_RECENT, recent as Array<Object> as Storage.ValueType);
    }

    public function words() as GlowRaw {
        var v = array(read(GlowProto.K_WORDS), -1);
        return (v != null && !_revision.equals("")) ? v : [] as GlowRaw;
    }

    // The revision goes last, for the same reason.
    public function keepWords(revision as String, words as GlowRaw) as Void {
        _revision = "";
        if (save() && write(GlowProto.K_WORDS, words as Storage.ValueType)) {
            _revision = revision;
            save();
        }
    }
}

// Gets the owner's words from the phone, 20 at a time, on the main screen.
class GlowWords {
    private const ASKS as Number = 6; // in one launch, that got nowhere

    private var _wanted as String = "";
    private var _fetched as String = "";       // the last one asked for that came whole
    private var _piece as Number = 0;
    private var _got as Array<Object>;
    private var _bytes as Number = 0;
    private var _revision as String = "";      // of the first piece
    private var _whole as Boolean = false;
    private var _asking as Boolean = false;
    private var _asks as Number = 0;
    private var _askedMs as Number = 0;

    public function initialize() {
        _got = [] as Array<Object>;
    }

    public function want(revision as String) as Void {
        if (!revision.equals(_wanted) && !revision.equals(_fetched)) {
            _wanted = revision;
            again();
        }
    }

    // Another journal, or none. An answer that is still on its way belongs to the old one.
    public function drop(now as Number) as Void {
        _asks = _asking ? 1 : 0;
        _askedMs = now;
        _wanted = "";
        _fetched = "";
        _whole = false;
        again();
    }

    private function again() as Void {
        _piece = 0;
        _got = [] as Array<Object>;
        _bytes = 0;
        _asking = false;
    }

    public function isDue(now as Number) as Boolean {
        return !_wanted.equals("") && !_whole && _asks < ASKS && (_asks == 0 || now - _askedMs >= (15000 << _asks));
    }

    // Returns the piece to ask for.
    public function ask(now as Number) as Number {
        _asking = true;
        _asks++;
        _askedMs = now;
        return _piece;
    }

    public function onReply(reply as Object?) as Void {
        var w = GlowKept.array(reply, 4);
        if (!_asking || w == null || !_piece.equals(w[1])) {
            return;
        }
        var words = GlowKept.array(w[3], -1);
        if (!(w[0] instanceof String) || !(w[2] instanceof Number) || words == null) {
            return;
        }
        _asking = false;
        var revision = w[0] as String;
        if (_piece == 0) {
            _revision = revision;
        } else if (!_revision.equals(revision)) {
            again(); // they changed on the way
            return;
        }
        var room = true;
        for (var i = 0; i < words.size() && room; i++) {
            var v = GlowKept.array(words[i], 2);
            if (v != null && v[0] instanceof String && v[1] instanceof String && GlowText.isWord(v[0] as String)) {
                _bytes += (v[0] as String).length() * 3 + 16;
                room = _got.size() < GlowKept.MOST_WORDS && _bytes <= GlowKept.MOST_BYTES;
                if (room) {
                    _got.add(v);
                }
            }
        }
        _asks = 0;
        _piece++;
        _whole = !room || _piece >= (w[2] as Number);
    }

    // [revision, words], once, when all of it is here.
    public function take() as GlowRaw? {
        if (!_whole) {
            return null;
        }
        var out = [_revision, _got] as GlowRaw;
        _fetched = _wanted;
        _wanted = "";
        _whole = false;
        again();
        return out;
    }
}

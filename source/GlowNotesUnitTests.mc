// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Toybox.Application.Storage;
import Toybox.Lang;
import Toybox.Test;

(:debug)
function testNotes(words as GlowRaw, recent as Array<GlowNote>) as GlowNotes {
    return new GlowNotes(words, recent);
}

(:debug)
function testRow(notes as GlowNotes, label as String) as GlowRow {
    var rows = notes.rows();
    for (var i = 0; i < rows.size(); i++) {
        if (rows[i].label.equals(label)) {
            return rows[i];
        }
    }
    Test.assertMessage(false, "no " + label);
    return rows[0];
}

(:debug)
function testPick(notes as GlowNotes, labels as Array<String>) as GlowNote? {
    var note = null as GlowNote?;
    for (var i = 0; i < labels.size(); i++) {
        Test.assert(note == null);
        note = notes.choose(testRow(notes, labels[i]));
    }
    return note;
}

(:debug)
const TEST_WORDS as GlowRaw = [["Ana", "person"], ["Joe's \"Diner\"", "place"], ["東京 \\ é", "place"], ["glow", "project"]];

(:test)
function testGlowNoteBytes(logger as Test.Logger) as Boolean {
    var notes = testNotes(TEST_WORDS, [] as Array<GlowNote>);
    Test.assert(notes.isTop() && notes.title() == null);
    Test.assertEqual(notes.rows().size(), 4);
    var calm = testPick(notes, ["feel", "calm"]) as GlowNote;
    Test.assertEqual(glowText(GlowText.json(calm, false)), "{\"text\":\"i feel calm\",\"category\":\"feel\",\"parts\":[\"feel\",\"calm\"]}");
    Test.assertEqual(glowText(GlowText.json(calm, true)), "{\"text\":\"i feel calm\",\"category\":\"feel\",\"parts\":[\"feel\",\"calm\"],\"via_recent\":true}");
    Test.assert(notes.isTop()); // a note is a way back to the start

    Test.assert(testPick(notes, ["moment", "i'm at …"]) == null);
    var rows = notes.rows();
    Test.assertEqual(rows[4].label, "Joe's \"Diner\""); // after the first four
    Test.assertEqual(rows[5].label, "東京 \\ é");
    Test.assertEqual(glowText(GlowText.json(rows[4].note as GlowNote, false)),
        "{\"text\":\"i'm at Joe's \\\"Diner\\\"\",\"category\":\"moment\",\"parts\":[\"moment\",\"i_m_at\"],\"word\":{\"kind\":\"place\",\"value\":\"Joe's \\\"Diner\\\"\"}}");
    Test.assertEqual(glowText(GlowText.json(rows[5].note as GlowNote, false)),
        "{\"text\":\"i'm at 東京 \\\\ é\",\"category\":\"moment\",\"parts\":[\"moment\",\"i_m_at\"],\"word\":{\"kind\":\"place\",\"value\":\"東京 \\\\ é\"}}");
    notes.back();
    Test.assertEqual(notes.title() as String, "moment");
    notes.back();
    Test.assert(notes.isTop());
    Test.assert(testPick(notes, ["mind", "remember to …"]) == null);
    Test.assertEqual((testRow(notes, "call Ana").note as GlowNote)[0], "remember to call Ana");
    return true;
}

// Every note in the list has what the phone asks of one, and every list leads somewhere.
(:debug)
function testEveryNote(notes as GlowNotes, seen as Dictionary, out as Array<Number>) as Void {
    var rows = notes.rows();
    Test.assert(rows.size() > 1);
    for (var i = 0; i < rows.size(); i++) {
        var row = rows[i];
        var note = row.note;
        Test.assert(row.label.length() > 0);
        if (note != null) {
            Test.assert(note[1].size() >= 2 && note[1].size() <= 8);
            var key = note.toString();
            Test.assert(!seen.hasKey(key));
            seen[key] = true;
            out[0]++;
            if (note[0].length() > out[1]) {
                out[1] = note[0].length();
            }
        } else {
            notes.choose(row);
            Test.assertEqual(notes.title() as String, row.label);
            testEveryNote(notes, seen, out);
            notes.back();
        }
    }
}

(:test)
function testGlowEveryNote(logger as Test.Logger) as Boolean {
    var seen = {} as Dictionary;
    var out = [0, 0] as Array<Number>;
    testEveryNote(testNotes([] as GlowRaw, [] as Array<GlowNote>), seen, out);
    Test.assertEqual(out[0], 151);
    Test.assert(out[1] < 256);
    return true;
}

(:test)
function testGlowRecentNotes(logger as Test.Logger) as Boolean {
    Storage.clearValues();
    var kept = new GlowKept();
    var notes = testNotes(TEST_WORDS, kept.recent());
    var rows = [] as Array<GlowRow>;
    testPick(notes, ["feel"]);
    rows = notes.rows();
    var recent = kept.recent();
    for (var i = 0; i < 10; i++) {
        recent = GlowKept.withNote(recent, rows[i].note as GlowNote);
    }
    kept.keepRecent(GlowKept.withNote(recent, rows[5].note as GlowNote));
    recent = new GlowKept().recent(); // as the next launch reads it
    Test.assertEqual(recent.size(), GlowKept.MOST_RECENT);
    Test.assertEqual(recent[0][0], (rows[5].note as GlowNote)[0]);
    Test.assertEqual(recent[1][0], (rows[9].note as GlowNote)[0]);
    Test.assertEqual(recent[7][0], (rows[2].note as GlowNote)[0]);
    notes = testNotes(TEST_WORDS, recent);
    Test.assertEqual(notes.rows().size(), 4 + GlowKept.MOST_RECENT); // they come after the four
    Test.assert(!notes.rows()[3].isRecent && notes.rows()[4].isRecent && notes.isTop());
    Test.assertEqual((notes.choose(notes.rows()[4]) as GlowNote)[0], recent[0][0]);
    Test.assert(notes.isTop());
    return true;
}

(:debug)
class TestKept extends GlowKept {
    public var writes as Number = 0;
    public var killAt as Number = 1000;

    public function initialize() { GlowKept.initialize(); }

    protected function write(key as Number, value as Storage.ValueType) as Boolean {
        writes++;
        return (writes < killAt) ? GlowKept.write(key, value) : false;
    }
}

// Another journal, or none: nothing of the old one is left, wherever it was cut short.
(:test)
function testGlowKeptBelongsToOneJournal(logger as Test.Logger) as Boolean {
    var marks = ["b", ""] as Array<String>;
    for (var c = 0; c < 10; c++) {
        Storage.clearValues();
        var kept = new GlowKept();
        Test.assert(kept.isVoice() && !kept.isGuided(false) && kept.isOf(""));
        Test.assert(kept.follow("a"));
        kept.setVoice(false);
        kept.flush();
        kept.setGuided(false);
        Test.assert(kept.isGuided(false) && !new GlowKept().isGuided(true));
        kept.setGuided(true);
        kept.setGuided(false); // takes nothing back
        kept.keepWords("r1", TEST_WORDS);
        kept.keepRecent([["i feel calm", ["feel", "calm"], "", ""]] as Array<GlowNote>);
        kept = new TestKept();
        Test.assert(kept.isOf("a") && kept.follow("a"));
        Test.assert(!kept.isVoice() && kept.isGuided(true) && kept.isGuided(false) && kept.words().size() == 4 && kept.revision().equals("r1"));
        Test.assertEqual(kept.writes, 0);
        kept.killAt = c / 2 + 1;
        var done = kept.follow(marks[c % 2]);
        Test.assertEqual(done, kept.writes == 3 && kept.killAt > 3);
        kept = new GlowKept(); // the next launch
        Test.assert(kept.follow(marks[c % 2]));
        Test.assert(kept.isOf(marks[c % 2]) && kept.isVoice() && !kept.isGuided(false));
        Test.assert(kept.words().size() == 0 && kept.recent().size() == 0 && kept.revision().equals(""));
        Test.assertEqual((Storage.getValue(GlowProto.K_WORDS) as GlowRaw).size(), 0);
        Test.assertEqual((Storage.getValue(GlowProto.K_RECENT) as GlowRaw).size(), 0);
    }

    // New words cut short: they are fetched again, and none is shown until then.
    for (var c = 1; c <= 3; c++) {
        Storage.clearValues();
        var kept = new TestKept();
        kept.follow("a");
        kept.keepWords("r1", TEST_WORDS);
        kept.writes = 0;
        kept.killAt = c;
        kept.keepWords("r2", [["Ben", "person"]]);
        kept = new GlowKept();
        Test.assertEqual(kept.revision(), (c == 1) ? "r1" : "");
        Test.assertEqual(kept.words().size(), (c == 1) ? 4 : 0);
    }
    return true;
}

(:test)
function testGlowClearKeepsWhatItKeeps(logger as Test.Logger) as Boolean {
    Storage.clearValues();
    var glow = glowShared();
    var kept = new GlowKept();
    kept.follow("a");
    kept.setGuided(true);
    kept.keepWords("r1", TEST_WORDS);
    kept.keepRecent([["i feel calm", ["feel", "calm"], "", ""]] as Array<GlowNote>);
    var ring = new VoiceStorageRing();
    ring.useGlow(glow);
    testAppendOne(ring, 1, 5);
    ring.flushSegmentTail(1000, false);
    ring.onAckConfirmed(ring.headSeq() - 1);
    ring.reclaimDeliveredOnIdle(1, 1795651200);
    Test.assert(Storage.getValue(0) == null); // it was cleared
    kept = new GlowKept();
    Test.assert(kept.isOf("a") && kept.isGuided(true) && kept.revision().equals("r1"));
    Test.assertEqual(kept.words().size(), 4);
    Test.assertEqual(kept.recent().size(), 1);
    return true;
}

// The phone's answer to one ask.
(:debug)
function testWordsReply(words as GlowRaw, revision as String, piece as Number) as GlowRaw {
    return [revision, piece, (words.size() + 19) / 20, words.slice(piece * 20, (piece + 1) * 20)];
}

(:test)
function testGlowWordsArrive(logger as Test.Logger) as Boolean {
    var many = [] as GlowRaw;
    for (var i = 0; i < 300; i++) {
        many.add(["name " + i, "person"]);
    }
    // One answer lost, one twice, and they change halfway.
    var w = new GlowWords();
    var now = 1000;
    var asks = 0;
    var revision = "r1";
    w.want("");
    Test.assert(!w.isDue(now));
    w.want("r1");
    var got = null as GlowRaw?;
    while (got == null && asks < 60) {
        while (!w.isDue(now)) {
            now += 1000;
        }
        var piece = w.ask(now);
        asks++;
        Test.assert(!w.isDue(now + 29000));
        if (asks == 8) {
            revision = "r2";
        }
        if (asks != 3) {
            w.onReply(testWordsReply(many, revision, piece));
            w.onReply(testWordsReply(many, revision, piece));
        }
        got = w.take();
        w.want("r1"); // the offer is as old as it was
    }
    got = got as GlowRaw;
    Test.assertEqual(got[0] as String, "r2");
    Test.assertEqual((got[1] as GlowRaw).size(), GlowKept.MOST_WORDS);
    Test.assertEqual((((got[1] as GlowRaw)[255] as GlowRaw)[0]) as String, "name 255");
    Test.assertEqual(asks, 1 + 7 + 13);
    now += 10000000;
    Test.assert(!w.isDue(now)); // and not again for the same offer
    w.want("r3");
    Test.assert(w.isDue(now));
    w.ask(now);
    w.onReply(["r3", 0, 0, []]); // none is an answer
    got = w.take() as GlowRaw;
    Test.assertEqual((got[1] as GlowRaw).size(), 0);

    // No answer, or one without words: six times, further and further apart.
    w = new GlowWords();
    w.want("r1");
    var last = 0;
    now = 0;
    for (asks = 0; now < 20000000; now += 1000) {
        if (w.isDue(now)) {
            Test.assert(asks == 0 || now - last >= (15000 << asks));
            w.ask(now);
            w.onReply(null);
            asks++;
            last = now;
        }
    }
    Test.assertEqual(asks, 6);

    // Another journal while an answer is on its way.
    w = new GlowWords();
    w.want("r1");
    w.ask(1000);
    w.drop(1100);
    w.want("r1");
    w.onReply(testWordsReply([["Ana", "person"]], "r1", 0));
    Test.assert(w.take() == null);
    Test.assert(!w.isDue(1200) && w.isDue(40000));

    // What the phone wouldn't take back in a note is left out.
    w = new GlowWords();
    w.want("r1");
    w.ask(0);
    w.onReply(["r1", 0, 1, [["", "person"], [" a", "person"], ["a\nb", "person"], ["ok", "place"], "x", ["b"]]]);
    Test.assertEqual(((w.take() as GlowRaw)[1] as GlowRaw).toString(), "[[ok, place]]");
    return true;
}

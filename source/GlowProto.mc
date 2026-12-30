// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Toybox.Lang;
import Toybox.StringUtil;

// The glow messages of docs/protocol.md § 5, and the slots they wait in. A slot holds the message itself.
// Four fields are finished when it is sent: two flags, byte 7, which holds the lap, the number of parts and the length.
(:background)
module GlowProto {
    const VERSION as Number = 1;
    const HDR_SIZE as Number = 82;

    const KIND_VOICE as Number = 1;
    const KIND_NOTE as Number = 2;
    const KIND_END as Number = 3;
    const KIND_HELLO as Number = 4;
    const KIND_WORDS as Number = 5;

    const FLAG_REPLY as Number = 4;
    const FLAG_BG as Number = 16;
    const FLAG_CONTINUES as Number = 64;

    const SLOTS as Number = 160;
    const FIRST_KEY as Number = 2000;
    // Each has one writer.
    const K_FG as Number = -10;    // [numbering, start, tail, openEpoch]
    const K_BG as Number = -11;    // [numbering, tail, next, last, silent, epoch]
    const K_OFFER as Number = -12; // [glow, voice, scene, mark, revision, day]
    // These belong to the journal the mark stands for.
    const K_KEPT as Number = -13;   // [voice, cards seen, mark, words revision]
    const K_RECENT as Number = -14; // [note…], see GlowNotes.mc
    const K_WORDS as Number = -15;  // [[word, kind]…]

    function key(seq as Number) as Number { return FIRST_KEY + (seq % SLOTS); }
    function lap(seq as Number) as Number { return (seq / SLOTS) & 0xFF; }

    function u16(b as ByteArray, at as Number) as Number {
        return ((b[at] & 0xFF) << 8) | (b[at + 1] & 0xFF);
    }

    function put16(b as ByteArray, at as Number, v as Number) as Void {
        b[at] = (v >> 8) & 0xFF;
        b[at + 1] = v & 0xFF;
    }

    function u32(b as ByteArray, at as Number) as Number {
        return (u16(b, at) << 16) | u16(b, at + 2);
    }

    function put32(b as ByteArray, at as Number, v as Number) as Void {
        put16(b, at, (v >> 16) & 0xFFFF);
        put16(b, at + 2, v & 0xFFFF);
    }

    // One of ours, and its payload is what was written.
    function isWhole(b as ByteArray) as Boolean {
        var len = b.size() - HDR_SIZE;
        return len >= 0 && b[0] == 0x53 && b[1] == 0x4C && b[2] == 0x47 && b[3] == 0x31 && b[4] == VERSION &&
            b[6] >= KIND_VOICE && b[6] <= KIND_END && u16(b, 78) == len &&
            u16(b, 80) == VoiceProto.fastTag16(b, HDR_SIZE, len);
    }

    // An item's id is its window's, with the last 16 bits XORed with its place in the window, from 1.
    function place(b as ByteArray) as Number { return u16(b, 54) ^ u16(b, 38); }

    function sameWindow(a as ByteArray, b as ByteArray) as Boolean {
        for (var i = 39; i >= 24; i--) {
            if (a[i] != b[i]) {
                return false;
            }
        }
        return true;
    }

    // All but the last four characters of the ids in a slab's window.
    function idPrefix(b as ByteArray) as String {
        var hex = StringUtil.convertEncodedString(b.slice(24, 38), {
            :fromRepresentation => StringUtil.REPRESENTATION_BYTE_ARRAY,
            :toRepresentation => StringUtil.REPRESENTATION_STRING_HEX
        }) as String;
        return (hex.substring(0, 8) as String) + "-" + (hex.substring(8, 12) as String) + "-" +
            (hex.substring(12, 16) as String) + "-" + (hex.substring(16, 20) as String) + "-" + (hex.substring(20, 28) as String);
    }

    function idOf(prefix as String, b as ByteArray, place as Number) as String {
        return prefix + (u16(b, 38) ^ place).format("%04x");
    }

    // A slab as it goes out. The parts and the length are the item's, on every part of it.
    function finish(b as ByteArray, parts as Number, length as Number, flags as Number) as Void {
        b[5] = (b[5] & FLAG_CONTINUES) | flags;
        b[7] = 0;
        put16(b, 68, parts);
        put32(b, 74, length);
    }

    // Everything the phone says about ordinary slabs has an "a", or the older "seq". Nothing about glow does.
    function isGlow(data as Object?) as Boolean {
        return data instanceof Dictionary && !(data as Dictionary).hasKey("a") && !(data as Dictionary).hasKey("seq");
    }
}

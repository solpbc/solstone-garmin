// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Toybox.Graphics;
import Toybox.Lang;
import Toybox.Math;
import Toybox.System;
import Toybox.WatchUi;

// What the face shows, from facts alone. Nothing here touches the microphone,
// storage or the phone link; VoiceView fills FaceFacts from the controller.
module Face {
    enum Phase {
        PHASE_READY = 0,
        PHASE_STARTING = 1,
        PHASE_ACTIVE = 2,
        PHASE_STOPPING = 3
    }

    // The one reason the owner is asked to look, worst first.
    enum Reason {
        REASON_NONE = 0,
        REASON_TIMEOUT_LAUNCH = 1,
        REASON_MIC_PERMISSION = 2,
        REASON_MIC_STALLED = 3,
        REASON_STORAGE_FULL = 4,
        REASON_ENDED = 5,
        REASON_PHONE_TOO_OLD = 6,
        REASON_WATCH_TOO_OLD = 7,
        REASON_MIC_STOPPED = 8,
        REASON_NO_PHONE = 9
    }

    enum Control {
        CONTROL_NONE = 0,
        CONTROL_START = 1,
        CONTROL_LOCK = 2,
        CONTROL_STOP = 3,
        CONTROL_UNLOCK = 4,
        CONTROL_DETAILS = 5
    }

    // Usage tokens for the watch face (dark watch roles over the sun).
    const CREAM = 0xF4EEE4;
    const CALM = 0xD9D9E1;
    const LIVE = 0xFED0A7;
    const ALERT = 0xFECEC7;
    const ALERT_DOT = 0xFF6B5E;
    const UNDERLAY = 0x2E241C;
    const ORANGE = 0xE8913A;
    const INK = 0x1A1A1A;
    // A control that is off: its fill, its edge, and its label when inert or only touch is off.
    const OFF_FILL = 0x191410;
    const OFF_EDGE = 0x4A433B;
    const OFF_INK = 0x7A7269;
    const LOCKED_INK = 0xC4BEB7;

    var _devCached as Boolean = false;
    var _isRectCache as Boolean = false;
    var _screenWCache as Number = 0;
    var _screenHCache as Number = 0;
    var _strCache as Dictionary<ResourceId, String>?;

    function ensureDevice() as Void {
        if (!_devCached) {
            var ds = System.getDeviceSettings();
            _isRectCache = ds.screenShape == System.SCREEN_SHAPE_RECTANGLE;
            _screenWCache = ds.screenWidth;
            _screenHCache = ds.screenHeight;
            _devCached = true;
        }
    }

    function isRect() as Boolean {
        ensureDevice();
        return _isRectCache;
    }

    function screenWidth() as Number {
        ensureDevice();
        return _screenWCache;
    }

    function screenHeight() as Number {
        ensureDevice();
        return _screenHCache;
    }

    // A MIP screen has 64 colours, where the warm underlay lands on dark red: panels go black with a grey edge.
    function isMip() as Boolean {
        return !(System has :getDisplayMode);
    }

    function underlay() as Number {
        return isMip() ? 0x000000 : UNDERLAY;
    }

    function str(id as ResourceId) as String {
        var cache = _strCache;
        if (cache == null) {
            cache = {} as Dictionary<ResourceId, String>;
            _strCache = cache;
        }
        var s = cache[id];
        if (s == null) {
            s = WatchUi.loadResource(id) as String;
            cache[id] = s;
        }
        return s;
    }

    function fmt(id as ResourceId, value as String) as String {
        return Lang.format(str(id), [value]);
    }

    function elapsedText(sec as Number) as String {
        var s = sec < 0 ? 0 : sec;
        if (s < 60) {
            return fmt(Rez.Strings.SecondsShort, s.toString());
        }
        var m = s / 60;
        if (m < 60) {
            return fmt(Rez.Strings.MinutesShort, m.toString());
        }
        return Lang.format(str(Rez.Strings.HoursMinutesShort), [(m / 60).toString(), (m % 60).toString()]);
    }

    function minutesText(sec as Number) as String {
        var m = (sec + 30) / 60;
        if (sec > 0 && m < 1) {
            return str(Rez.Strings.UnderAMinute);
        }
        return fmt(Rez.Strings.MinutesHeld, m.toString());
    }
}

class FaceFacts {
    public var phase as Number = Face.PHASE_READY;
    public var reason as Number = Face.REASON_NONE;
    public var elapsedSec as Number = 0;
    // About how much audio waits on the watch, in seconds; -1 when it couldn't be read.
    public var heldSec as Number = -1;
    // About how much the watch can hold away from the phone, in seconds.
    public var capSec as Number = 2160;
    // Seconds since the phone last confirmed something; -1 when it never has, -2 when it has but the time is unknown.
    public var phoneAgoSec as Number = -1;
    public var phoneConnected as Boolean = true;
    public var launchBlockReason as Number = VoiceProto.LAUNCH_OK;
    // Touch is off for now, by the owner's choice; only ever true during a session.
    public var touchLocked as Boolean = false;
    // A glow waits on the watch too.
    public var glowHeld as Boolean = false;
    // What ended was a glow, and all that came in before is stored.
    public var glowEnded as Boolean = false;

    public function initialize() {
    }

    public function engaged() as Boolean {
        return phase == Face.PHASE_STARTING || phase == Face.PHASE_ACTIVE || phase == Face.PHASE_STOPPING;
    }

    public function canLink() as Boolean {
        return phoneAgoSec == -1 && !engaged() && reason != Face.REASON_TIMEOUT_LAUNCH && reason != Face.REASON_MIC_PERMISSION;
    }

    // The setup link's button on the details page.
    public function linkLive() as Boolean {
        return canLink() && phoneConnected;
    }

    // Something ended the last session, or will stop the next: read about it before starting.
    public function needsReading() as Boolean {
        return !engaged() && (reason == Face.REASON_ENDED || reason == Face.REASON_STORAGE_FULL
            || reason == Face.REASON_MIC_PERMISSION || reason == Face.REASON_MIC_STOPPED);
    }

    // Starting or running, and not yet stopping.
    private function live() as Boolean {
        return phase == Face.PHASE_STARTING || phase == Face.PHASE_ACTIVE;
    }

    // The upper control, beside the enter key.
    public function top() as Number {
        if (reason == Face.REASON_TIMEOUT_LAUNCH && !engaged()) {
            return Face.CONTROL_NONE;
        }
        if (live()) {
            return touchLocked ? Face.CONTROL_DETAILS : Face.CONTROL_LOCK;
        }
        return needsReading() ? Face.CONTROL_DETAILS : Face.CONTROL_START;
    }

    // The lower control, beside the back key.
    public function bottom() as Number {
        if (reason == Face.REASON_TIMEOUT_LAUNCH && !engaged()) {
            return Face.CONTROL_NONE;
        }
        return live() && touchLocked ? Face.CONTROL_UNLOCK : Face.CONTROL_STOP;
    }

    // Whether the control's key does what its label says. Stop has nothing to stop until a session runs.
    public function keyLive(isTop as Boolean) as Boolean {
        return live() || (isTop && !engaged() && top() != Face.CONTROL_NONE);
    }

    // Whether a tap does it too.
    public function pillLive(isTop as Boolean) as Boolean {
        return keyLive(isTop) && !touchLocked;
    }

    // The first screen's attention pill, or null when nothing needs the owner.
    public function pill() as String? {
        switch (reason) {
            case Face.REASON_TIMEOUT_LAUNCH: return Face.str(Rez.Strings.PillTimeout);
            case Face.REASON_MIC_PERMISSION: return Face.str(Rez.Strings.PillMicPermission);
            case Face.REASON_MIC_STALLED: return Face.str(Rez.Strings.PillMicStalled);
            case Face.REASON_STORAGE_FULL: return Face.str(Rez.Strings.PillStorageFull);
            case Face.REASON_ENDED: return Face.str(Rez.Strings.PillEnded);
            case Face.REASON_PHONE_TOO_OLD: return Face.str(Rez.Strings.PillPhoneTooOld);
            case Face.REASON_WATCH_TOO_OLD: return Face.str(Rez.Strings.PillWatchTooOld);
            case Face.REASON_MIC_STOPPED: return Face.str(Rez.Strings.PillMicStopped);
            case Face.REASON_NO_PHONE: return Face.str(Rez.Strings.PillNoPhone);
        }
        return null;
    }

    public function quietPhone() as Boolean {
        return (heldSec > 0 || glowHeld) && phoneAgoSec > 1800;
    }

    // The details page's next step, or null.
    public function nextStep() as String? {
        switch (reason) {
            case Face.REASON_TIMEOUT_LAUNCH:
                return Face.str(launchBlockReason == VoiceProto.LAUNCH_FROM_POST_INSTALL ? Rez.Strings.StepTimeoutPostInstall : Rez.Strings.StepTimeout);
            case Face.REASON_MIC_PERMISSION: return Face.str(Rez.Strings.StepMicPermission);
            case Face.REASON_MIC_STALLED: return Face.str(Rez.Strings.StepMicStalled);
            case Face.REASON_STORAGE_FULL: return Face.str(glowEnded ? Rez.Strings.StepGlowFull : Rez.Strings.StepStorageFull);
            case Face.REASON_ENDED: return Face.str(Rez.Strings.StepEnded);
            case Face.REASON_PHONE_TOO_OLD: return Face.str(Rez.Strings.StepPhoneTooOld);
            case Face.REASON_WATCH_TOO_OLD: return Face.str(Rez.Strings.StepWatchTooOld);
            case Face.REASON_MIC_STOPPED: return Face.str(glowEnded ? Rez.Strings.StepGlowStopped : Rez.Strings.StepMicStopped);
        }
        if (phoneAgoSec == -1) {
            return Face.str(touchLocked ? Rez.Strings.StepNoPhoneLink : Rez.Strings.StepNoPhone);
        }
        if (quietPhone()) {
            return Face.str(Rez.Strings.StepQuietPhone);
        }
        return null;
    }

    public function heldText() as String {
        if (heldSec < 0) {
            return Face.str(Rez.Strings.CouldntCheck);
        }
        if (!glowHeld) {
            return Face.minutesText(heldSec);
        }
        return heldSec == 0 ? Face.str(Rez.Strings.HeldGlow) : Face.fmt(Rez.Strings.HeldPlusGlow, Face.minutesText(heldSec));
    }

    public function phoneText() as String {
        if (phoneAgoSec == -1) {
            return Face.str(Rez.Strings.NotYet);
        }
        if (phoneAgoSec < 0) {
            return Face.str(Rez.Strings.CouldntCheck);
        }
        if (phoneAgoSec < 120) {
            return Face.str(Rez.Strings.JustNow);
        }
        if (phoneAgoSec < 3600) {
            return Face.fmt(Rez.Strings.MinutesAgo, (phoneAgoSec / 60).toString());
        }
        return Face.fmt(Rez.Strings.HoursAgo, (phoneAgoSec / 3600).toString());
    }
}

// Draws the first screen and the details page over the sun.
module FaceDraw {
    function textWidth(dc as Graphics.Dc, text as String, font as Graphics.FontType) as Number {
        return dc.getTextWidthInPixels(text, font);
    }

    function roundRect(dc as Graphics.Dc, x as Number, y as Number, w as Number, h as Number, fill as Number) as Void {
        panel(dc, x, y, w, h, h / 2, fill);
    }

    // An opaque panel; on MIP, a black one with a grey edge.
    function panel(dc as Graphics.Dc, x as Number, y as Number, w as Number, h as Number, r as Number, fill as Number) as Void {
        var mip = Face.isMip();
        dc.setColor(mip && fill == Face.UNDERLAY ? 0x000000 : fill, Graphics.COLOR_TRANSPARENT);
        dc.fillRoundedRectangle(x, y, w, h, r);
        if (mip && fill == Face.UNDERLAY) {
            dc.setColor(0x555555, Graphics.COLOR_TRANSPARENT);
            dc.setPenWidth(2);
            dc.drawRoundedRectangle(x, y, w, h, r);
            dc.setPenWidth(1);
        }
    }

    // How wide a line may be at height y: the chord of a round screen, less a margin.
    function widthAt(dc as Graphics.Dc, y as Number, lineH as Number, margin as Number) as Number {
        var w = dc.getWidth();
        if (Face.isRect()) {
            return w - margin * 2;
        }
        var r = w / 2;
        var cy = dc.getHeight() / 2;
        var dyTop = (y - cy).abs();
        var dyBot = (y + lineH - cy).abs();
        var dy = dyTop > dyBot ? dyTop : dyBot;
        if (dy >= r) {
            return 0;
        }
        return (2 * Math.sqrt(r * r - dy * dy)).toNumber() - margin * 2;
    }

    function lineStep(lh as Number) as Number {
        return Face.isMip() ? lh : (lh * 82) / 100;
    }

    // Draws text centred, wrapped word by word to the screen's shape, from y down to at most maxY.
    // Returns the y below the last line drawn.
    function block(dc as Graphics.Dc, text as String, font as Graphics.FontType, color as Number, y as Number, maxY as Number, margin as Number) as Number {
        var sy = lineStep(dc.getFontHeight(font));
        var lines = wrap(dc, text, font, y, maxY, margin);
        dc.setColor(color, Graphics.COLOR_TRANSPARENT);
        for (var i = 0; i < lines.size(); i++) {
            dc.drawText(dc.getWidth() / 2, y, font, lines[i], Graphics.TEXT_JUSTIFY_CENTER);
            y += sy;
        }
        return y;
    }

    // The lines that block() draws.
    function wrap(dc as Graphics.Dc, text as String, font as Graphics.FontType, y as Number, maxY as Number, margin as Number) as Array<String> {
        var out = [] as Array<String>;
        var lh = dc.getFontHeight(font);
        var sy = lineStep(lh);
        var words = [] as Array<String>;
        var chars = text.toCharArray();
        var n = chars.size();
        var start = -1;
        for (var i = 0; i < n; i++) {
            var c = chars[i];
            if (c == ' ' || c == '\n') {
                if (start >= 0) {
                    words.add(text.substring(start, i) as String);
                    start = -1;
                }
                if (c == '\n') {
                    words.add("\n");
                }
            } else if (start < 0) {
                start = i;
            }
        }
        if (start >= 0) {
            words.add(text.substring(start, n) as String);
        }
        var line = "";
        var k = 0;
        var maxW = widthAt(dc, y, lh, margin);
        while (k <= words.size()) {
            var word = k < words.size() ? words[k] : null;
            var newline = word != null && word.equals("\n");
            var trial = (word == null || newline) ? line : (line.length() == 0 ? word : line + " " + word);
            if (word != null && !newline && (line.length() == 0 || textWidth(dc, trial, font) <= maxW)) {
                line = trial;
                k++;
                continue;
            }
            if (y + lh > maxY) {
                return out;
            }
            if (line.length() > 0) {
                out.add(line);
                y += sy;
                maxW = widthAt(dc, y, lh, margin);
            }
            line = "";
            if (word == null) {
                break;
            }
            if (newline) {
                k++;
            }
        }
        return out;
    }

    // Whether wrap() had no room for all of it. Every line but the last has given up one space.
    function isCut(text as String, lines as Array<String>) as Boolean {
        var n = lines.size() - 1;
        for (var i = 0; i < lines.size(); i++) {
            n += lines[i].length();
        }
        return n < text.length();
    }

    // Splits a line at the space nearest its middle.
    function split(text as String) as Array<String> {
        var chars = text.toCharArray();
        var mid = chars.size() / 2;
        var best = -1;
        for (var i = 0; i < chars.size(); i++) {
            if (chars[i] == ' ' && (best < 0 || (i - mid).abs() < (best - mid).abs())) {
                best = i;
            }
        }
        if (best < 0) {
            return [text];
        }
        return [text.substring(0, best) as String, text.substring(best + 1, chars.size()) as String];
    }

    // The attention pill: a dot and a few words on an opaque underlay, on two lines if it must.
    function pill(dc as Graphics.Dc, text as String, cy as Number) as Void {
        var w = dc.getWidth();
        var font = Graphics.FONT_XTINY;
        var th = dc.getFontHeight(font);
        var dot = th / 4;
        var lines = [text];
        var maxText = (w * 80) / 100 - th - dot * 2;
        if (textWidth(dc, text, font) > maxText) {
            lines = split(text);
        }
        var tw = 0;
        for (var i = 0; i < lines.size(); i++) {
            var lw = textWidth(dc, lines[i], font);
            tw = lw > tw ? lw : tw;
        }
        var ph = (th * 14) / 10 + (lines.size() - 1) * th;
        var pw = tw + th + dot * 2;
        var x = (w - pw) / 2;
        panel(dc, x, cy - ph / 2, pw, ph, (th * 7) / 10, Face.UNDERLAY);
        dc.setColor(Face.ALERT_DOT, Graphics.COLOR_TRANSPARENT);
        dc.fillCircle(x + (th * 7) / 10, cy - ((lines.size() - 1) * th) / 2, dot);
        dc.setColor(Face.ALERT, Graphics.COLOR_TRANSPARENT);
        for (var j = 0; j < lines.size(); j++) {
            var ly = cy + (j * 2 - (lines.size() - 1)) * th / 2;
            dc.drawText(x + (th * 7) / 10 + dot * 2, ly, font, lines[j], Graphics.TEXT_JUSTIFY_LEFT | Graphics.TEXT_JUSTIFY_VCENTER);
        }
    }

    // Where a control sits: [pill left, pill top, pill width, pill height, centre y, rim x, rim thickness].
    // The rim highlight lies along the glass beside the control's key; a stem joins it to the pill.
    function keycap(w as Number, h as Number, isTop as Boolean) as Array<Number> {
        var rect = Face.isRect();
        var cy = (h * (rect ? (isTop ? 265 : 735) : (isTop ? 285 : 715))) / 1000;
        var rim = (w * 32) / 1000;
        if (rim < 6) {
            rim = 6;
        }
        var rimX = w - rim / 2 - 1;
        if (!rect) {
            var r = rimRadius(w, rim);
            var dy = cy - h / 2;
            rimX = w / 2 + Math.sqrt(r * r - dy * dy).toNumber();
        }
        var left = (w * (rect ? 140 : 175)) / 1000;
        var bh = (h * 18) / 100;
        return [left, cy - bh / 2, rimX - (w * 105) / 1000 - left, bh, cy, rimX, rim];
    }

    function rimRadius(w as Number, rim as Number) as Number {
        return w / 2 - (rim * 55) / 100;
    }

    // A tap counts from the pill's left edge to the edge of the glass.
    function hitsPill(isTop as Boolean, x as Number, y as Number) as Boolean {
        var k = keycap(Face.screenWidth(), Face.screenHeight(), isTop);
        return x >= k[0] && y >= k[1] && y <= k[1] + k[3];
    }

    function label(control as Number) as String {
        switch (control) {
            case Face.CONTROL_START: return Face.str(Rez.Strings.Start);
            case Face.CONTROL_LOCK: return Face.str(Rez.Strings.Lock);
            case Face.CONTROL_STOP: return Face.str(Rez.Strings.Stop);
            case Face.CONTROL_UNLOCK: return Face.str(Rez.Strings.Unlock);
            case Face.CONTROL_DETAILS: return Face.str(Rez.Strings.Details);
        }
        return "";
    }

    // One of the two controls. Orange is live and grey is off, said twice: the pill for the
    // touchscreen, the stem and rim for the key beside it.
    function control(dc as Graphics.Dc, f as FaceFacts, isTop as Boolean) as Void {
        var w = dc.getWidth();
        var h = dc.getHeight();
        var mip = Face.isMip();
        var k = keycap(w, h, isTop);
        var right = k[0] + k[2];
        var rim = k[6];
        var edge = mip ? 0x555555 : Face.OFF_EDGE;
        var keyLive = f.keyLive(isTop);
        var pillLive = f.pillLive(isTop);

        dc.setColor(keyLive ? Face.ORANGE : edge, Graphics.COLOR_TRANSPARENT);
        var stem = (h * 28) / 1000;
        if (stem < 5) {
            stem = 5;
        }
        dc.fillRectangle(right - 4, k[4] - stem / 2, k[5] - right + 4, stem);
        if (Face.isRect()) {
            var tall = (h * 21) / 100;
            dc.fillRoundedRectangle(w - rim - 1, k[4] - tall / 2, rim, tall, rim / 2);
        } else {
            var r = rimRadius(w, rim);
            var from = isTop ? 14 : 322;
            dc.setPenWidth(rim);
            dc.drawArc(w / 2, h / 2, r, Graphics.ARC_COUNTER_CLOCKWISE, from, from + 24);
            dc.setPenWidth(1);
            for (var i = 0; i < 2; i++) {
                var a = Math.toRadians(from + 24 * i);
                dc.fillCircle(w / 2 + (r * Math.cos(a)).toNumber(), h / 2 - (r * Math.sin(a)).toNumber(), rim / 2 - 1);
            }
        }

        dc.setColor(pillLive ? Face.ORANGE : (mip ? 0x000000 : Face.OFF_FILL), Graphics.COLOR_TRANSPARENT);
        dc.fillRoundedRectangle(k[0], k[1], k[2], k[3], k[3] / 2);
        if (!pillLive) {
            dc.setColor(edge, Graphics.COLOR_TRANSPARENT);
            dc.setPenWidth(w < 280 ? 2 : 3);
            dc.drawRoundedRectangle(k[0], k[1], k[2], k[3], k[3] / 2);
            dc.setPenWidth(1);
        }
        var ink = pillLive ? Face.INK : (mip ? 0xAAAAAA : (keyLive ? Face.LOCKED_INK : Face.OFF_INK));
        dc.setColor(ink, Graphics.COLOR_TRANSPARENT);
        dc.drawText(k[0] + k[2] / 2, k[4], Graphics.FONT_SMALL, label(isTop ? f.top() : f.bottom()),
            Graphics.TEXT_JUSTIFY_CENTER | Graphics.TEXT_JUSTIFY_VCENTER);
    }

    // Says touch is off, on a black strip so the sun behind never crosses the words.
    function lockedLabel(dc as Graphics.Dc, cy as Number) as Void {
        var w = dc.getWidth();
        var font = Graphics.FONT_XTINY;
        var text = Face.str(Rez.Strings.TouchscreenLocked);
        var th = dc.getFontHeight(font);
        var bw = textWidth(dc, text, font) + th / 2;
        dc.setColor(Graphics.COLOR_BLACK, Graphics.COLOR_TRANSPARENT);
        dc.fillRoundedRectangle((w - bw) / 2, cy - th / 2, bw, th, th / 4);
        dc.setColor(Face.CALM, Graphics.COLOR_TRANSPARENT);
        dc.drawText(w / 2, cy, font, text, Graphics.TEXT_JUSTIFY_CENTER | Graphics.TEXT_JUSTIFY_VCENTER);
    }

    function first(dc as Graphics.Dc, f as FaceFacts) as Void {
        var h = dc.getHeight();
        var w = dc.getWidth();
        var p = f.pill();
        if (f.top() == Face.CONTROL_NONE) {
            // Opened in a way Garmin closes after about two minutes: say so under the pill.
            if (p != null) {
                pill(dc, p, (h * 32) / 100);
            }
            var font = Graphics.FONT_XTINY;
            var lh = dc.getFontHeight(font);
            var top = (h * 46) / 100;
            var pad = lh / 2;
            panel(dc, (w * 10) / 100, top - pad, (w * 80) / 100, lh * 4 + pad * 2, lh, Face.UNDERLAY);
            var panelId = f.launchBlockReason == VoiceProto.LAUNCH_FROM_POST_INSTALL ? Rez.Strings.TimeoutPanelPostInstall : Rez.Strings.TimeoutPanel;
            block(dc, Face.str(panelId), font, Face.CREAM, top, top + lh * 4, w / 8);
            return;
        }
        control(dc, f, true);
        control(dc, f, false);
        if (f.touchLocked) {
            // Centred, or just above the upper control when an attention pill has the centre.
            lockedLabel(dc, p == null ? h / 2 : keycap(w, h, true)[1] - dc.getFontHeight(Graphics.FONT_XTINY) / 2 - h / 90);
        }
        if (p != null) {
            pill(dc, p, h / 2);
        }
    }

    // The setup link's button at the foot of the details page.
    function linkHeight() as Number {
        return (Graphics.getFontHeight(Graphics.FONT_XTINY) * 14) / 10;
    }

    function linkTop(h as Number) as Number {
        return h - linkHeight() / 2 * 2 - (Face.isRect() ? h / 14 + h / 60 : h / 9);
    }

    // The foot of the page holds nothing else, so the whole strip counts.
    function hitsLink(y as Number) as Boolean {
        return y >= linkTop(Face.screenHeight());
    }

    function linkButton(dc as Graphics.Dc) as Void {
        var w = dc.getWidth();
        var font = Graphics.FONT_XTINY;
        var text = Face.str(Rez.Strings.OpenOnPhone);
        var bh = linkHeight();
        var bw = textWidth(dc, text, font) + dc.getFontHeight(font) * 2;
        var minW = (w * 46) / 100;
        if (bw < minW) {
            bw = minW;
        }
        var y = linkTop(dc.getHeight());
        roundRect(dc, (w - bw) / 2, y, bw, bh, Face.ORANGE);
        dc.setColor(Face.INK, Graphics.COLOR_TRANSPARENT);
        dc.drawText(w / 2, y + bh / 2, font, text, Graphics.TEXT_JUSTIFY_CENTER | Graphics.TEXT_JUSTIFY_VCENTER);
    }

    // One fact centred on a line when it fits inside the panel/chord, else stacked label over value.
    function row(dc as Graphics.Dc, label as String, value as String, y as Number, margin as Number) as Number {
        var font = Graphics.FONT_XTINY;
        var lh = dc.getFontHeight(font);
        var sy = lineStep(lh);
        var gap = lh / 3;
        var lw = textWidth(dc, label, font);
        var vw = textWidth(dc, value, font);
        var avail = widthAt(dc, y, lh, margin);
        if (lw + gap + vw <= avail) {
            var x = (dc.getWidth() - lw - gap - vw) / 2;
            dc.setColor(Face.CALM, Graphics.COLOR_TRANSPARENT);
            dc.drawText(x, y, font, label, Graphics.TEXT_JUSTIFY_LEFT);
            dc.setColor(Face.CREAM, Graphics.COLOR_TRANSPARENT);
            dc.drawText(x + lw + gap, y, font, value, Graphics.TEXT_JUSTIFY_LEFT);
            return y + sy;
        }
        var cx = dc.getWidth() / 2;
        dc.setColor(Face.CALM, Graphics.COLOR_TRANSPARENT);
        dc.drawText(cx, y, font, label, Graphics.TEXT_JUSTIFY_CENTER);
        dc.setColor(Face.CREAM, Graphics.COLOR_TRANSPARENT);
        dc.drawText(cx, y + sy, font, value, Graphics.TEXT_JUSTIFY_CENTER);
        return y + sy * 2;
    }

    // Below the fold: the time running, what waits on the watch, the phone, the next step.
    function details(dc as Graphics.Dc, f as FaceFacts) as Void {
        var w = dc.getWidth();
        var h = dc.getHeight();
        var rect = Face.isRect();
        var inset = rect ? w / 14 : w / 12;
        var top = rect ? h / 14 : h / 18;
        panel(dc, inset / 2, top, w - inset, h - top * 2, h / 10, Face.UNDERLAY);

        var margin = rect ? inset / 2 + w / 30 : inset / 2 + 2;
        var rowMargin = rect ? inset / 2 + w / 40 : inset / 2 + 1;
        var y = top + h / 90;
        // Locked, the line under the time takes two rows on a small screen, so the time gives some up.
        // The longest step needs a little more.
        var big = Graphics.FONT_MEDIUM;
        if (f.touchLocked && w < 300) {
            big = f.quietPhone() && f.reason == Face.REASON_NONE ? Graphics.FONT_XTINY : Graphics.FONT_SMALL;
        }
        var running = f.phase == Face.PHASE_ACTIVE;
        var starting = f.phase == Face.PHASE_STARTING;
        var stopping = f.phase == Face.PHASE_STOPPING;
        var activeAlert = f.engaged() && (f.reason == Face.REASON_MIC_STALLED || f.reason == Face.REASON_STORAGE_FULL);
        var failed = f.needsReading() || f.reason == Face.REASON_TIMEOUT_LAUNCH || (!running && activeAlert);
        var header = running ? Face.elapsedText(f.elapsedSec)
            : (failed ? f.pill() as String
            : (starting ? Face.str(Rez.Strings.Starting)
            : (stopping ? Face.str(Rez.Strings.Stopping) : Face.str(Rez.Strings.Ready))));
        var headerColor = running ? Face.CREAM : (failed ? Face.ALERT : ((starting || stopping) ? (Face.isMip() ? 0xFFAA55 : Face.LIVE) : Face.CALM));
        var hf = running ? big : Graphics.FONT_SMALL;
        var headerAvail = widthAt(dc, y, dc.getFontHeight(hf), rowMargin);
        if (textWidth(dc, header, hf) > headerAvail) {
            hf = Graphics.FONT_XTINY;
        }
        y = block(dc, header, hf, headerColor, y, h / 2, rowMargin);
        if (running) {
            var sub = activeAlert ? f.pill() as String : Face.str(f.touchLocked ? Rez.Strings.RunningLocked : Rez.Strings.Running);
            var subColor = activeAlert ? Face.ALERT : (Face.isMip() ? 0xFFAA55 : Face.LIVE);
            y = block(dc, sub, Graphics.FONT_XTINY, subColor, y, h / 2, rowMargin);
            if (activeAlert && f.touchLocked) {
                y = block(dc, Face.str(Rez.Strings.TouchscreenLocked), Graphics.FONT_XTINY, headerColor, y, h / 2, rowMargin);
            }
        } else if (starting && f.touchLocked && !failed) {
            y = block(dc, Face.str(Rez.Strings.TouchscreenLocked), Graphics.FONT_XTINY, headerColor, y, h / 2, rowMargin);
        }
        y += h / 90;
        var lines = [] as Array<String>;
        var canLink = f.canLink();
        var link = f.linkLive();
        // With the phone-link button below (or disconnected notice), the step needs only its first sentence.
        var step = canLink && f.reason == Face.REASON_NO_PHONE ? Face.str(Rez.Strings.StepNoPhoneLink) : f.nextStep();
        if (step != null) {
            lines.add(step);
        }
        if (canLink && !f.phoneConnected && f.reason == Face.REASON_NO_PHONE) {
            lines.add(Face.str(Rez.Strings.StepPhoneDisconnected));
        }
        if (step == null) {
            lines.add(f.engaged() ? Face.str(Rez.Strings.HopLine) : Face.fmt(Rez.Strings.HoldsAbout, (f.capSec / 60).toString()));
        }
        var text = "";
        for (var i = 0; i < lines.size(); i++) {
            text += (i > 0 ? "\n" : "") + lines[i];
        }
        var bottom = h - top;
        if (link) {
            bottom = linkTop(h) - h / 60;
        }
        // Nothing held and nothing running: the row would only say zero.
        if (f.engaged() || f.heldSec != 0 || f.glowHeld) {
            y = row(dc, Face.str(Rez.Strings.HeldOnWatch), f.heldText(), y, rowMargin);
        }
        // On a small screen what happened to a glow needs the room of the phone's row.
        var below = y + 2 * lineStep(dc.getFontHeight(Graphics.FONT_XTINY)) + h / 90;
        if (!f.glowEnded || !isCut(text, wrap(dc, text, Graphics.FONT_XTINY, below, bottom, margin))) {
            y = row(dc, Face.str(Rez.Strings.PhoneCheckedIn), f.phoneText(), y, rowMargin);
        }
        y += h / 90;

        block(dc, text, Graphics.FONT_XTINY, Face.CALM, y, bottom, margin);
        if (link) {
            linkButton(dc);
        }
    }
}

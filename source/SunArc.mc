// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Toybox.Graphics;
import Toybox.Lang;
import Toybox.Math;
import Toybox.System;
import Toybox.Time;
import Toybox.Time.Gregorian;

// The sun, all day: the face's decorative sky. It reads only the clock and a
// time-zone reference point the paired phone shares; it never asks the watch
// for a position. Without a point it uses 06:30 / 19:30.
module SunArc {
    const PHI = 1.6180339887f;
    const GOLD = 0xFFCC33;
    const ORANGE = 0xE8913A;
    // The sun's peak over black. With no halo under it, 0.38 keeps the brightness the sun had over one.
    const SUN_PEAK = 0.38f;

    enum Style {
        STYLE_FULL = 0,     // AMOLED, display on: the full sky over black
        STYLE_OUTLINE = 1,  // MIP always-on: the sun's outline in one warm ink
        STYLE_DIM = 2       // AMOLED low power: a grey outline, nothing else
    }

    // [t, night, envelope, weight, extended, twilight, minute, rise, set]
    typedef Frame as Array<Float>;

    function wrap(x as Numeric, n as Numeric) as Float {
        var xf = x.toFloat();
        var nf = n.toFloat();
        return (xf - nf * Math.floor(xf / nf)).toFloat();
    }

    function clamp(x as Numeric, lo as Numeric, hi as Numeric) as Float {
        var v = x.toFloat();
        return v < lo ? lo.toFloat() : (v > hi ? hi.toFloat() : v);
    }

    // Sunrise and sunset in local minutes for a day of the year, or null in polar day or night.
    function solar(n as Float, offsetMin as Float, lat as Float, lon as Float) as Array<Float>? {
        var rise = crossing(n, offsetMin, lat, lon, true);
        var set = crossing(n, offsetMin, lat, lon, false);
        if (rise == null || set == null) {
            return null;
        }
        if (set < rise) {
            set += 1440.0f;
        }
        return [rise, set];
    }

    function crossing(n as Float, offsetMin as Float, lat as Float, lon as Float, rising as Boolean) as Float? {
        var t = n + ((rising ? 6.0f : 18.0f) - lon / 15.0f) / 24.0f;
        var m = 0.9856f * t - 3.289f;
        var mr = Math.toRadians(m);
        var l = wrap(m + 1.916f * Math.sin(mr) + 0.020f * Math.sin(2 * mr) + 282.634f, 360.0f);
        var lr = Math.toRadians(l);
        var ra = wrap(Math.toDegrees(Math.atan(0.91764f * Math.tan(lr))).toFloat(), 360.0f);
        ra = (ra + Math.floor(l / 90.0f) * 90.0f - Math.floor(ra / 90.0f) * 90.0f) / 15.0f;
        var sd = 0.39782f * Math.sin(lr);
        var cd = Math.cos(Math.asin(sd));
        var latr = Math.toRadians(lat);
        var ch = (Math.cos(Math.toRadians(90.833f)) - sd * Math.sin(latr)) / (cd * Math.cos(latr));
        if (ch < -1.0f || ch > 1.0f) {
            return null;
        }
        var acosDeg = Math.toDegrees(Math.acos(ch)).toFloat();
        var ha = (rising ? 360.0f - acosDeg : acosDeg) / 15.0f;
        return wrap(wrap((ha + ra - 0.06571f * t - 6.622f - lon / 15.0f).toFloat(), 24.0f) * 60.0f + offsetMin, 1440.0f);
    }

    function dayOfYear(info as Gregorian.Info) as Number {
        var days = [0, 31, 59, 90, 120, 151, 181, 212, 243, 273, 304, 334];
        var month = info.month as Number;
        var year = info.year as Number;
        var doy = days[month - 1] + (info.day as Number);
        var leap = (year % 4 == 0 && year % 100 != 0) || year % 400 == 0;
        if (leap && month > 2) {
            doy += 1;
        }
        return doy;
    }

    // Walks back to the most recent day that has a sunrise and a sunset (polar day and night).
    function solarPair(point as Array<Number>?, offsetOverride as Float?) as Array<Float> {
        if (point == null) {
            return [390.0f, 1170.0f];
        }
        var lat = (point[0] as Number) / 100.0f;
        var lon = (point[1] as Number) / 100.0f;
        var info = Gregorian.info(Time.now(), Time.FORMAT_SHORT);
        var doy = dayOfYear(info);
        var offset = offsetOverride != null ? offsetOverride : System.getClockTime().timeZoneOffset / 60.0f;
        for (var back = 0; back < 184; back++) {
            var d = doy - back;
            if (d < 1) {
                d += 365;
            }
            var pair = solar(d.toFloat(), offset, lat, lon);
            if (pair != null) {
                return pair;
            }
        }
        return [390.0f, 1170.0f];
    }

    function frame(minute as Float, rise as Float, rawSet as Float) as Frame {
        var set = rawSet < rise ? rawSet + 1440.0f : rawSet;
        var dawn = rise - 30.0f;
        var dusk = set + 30.0f;
        var m = minute;
        if (dusk > 1440.0f && minute < dusk - 1440.0f) {
            m = minute + 1440.0f;
        } else if (dawn < 0.0f && minute >= dawn + 1440.0f) {
            m = minute - 1440.0f;
        }
        var t = (m - dawn) / (dusk - dawn);
        var night;
        if (m < dawn) {
            night = 1.0f;
        } else if (m < rise) {
            night = 1.0f - (m - dawn) / 30.0f;
        } else if (m <= set) {
            night = 0.0f;
        } else if (m < dusk) {
            night = (m - set) / 30.0f;
        } else {
            night = 1.0f;
        }
        var u = clamp(t, 0.0f, 1.0f);
        var envelope = 1.0f;
        if (u < 0.22f) {
            envelope = Math.sin(u / 0.22f * Math.PI / 2).toFloat();
        } else if (u > 0.78f) {
            envelope = Math.sin((1.0f - u) / 0.22f * Math.PI / 2).toFloat();
        }
        var weight = 1.0f - envelope;
        var extended = t;
        var twilight = 0.0f;
        if (m < dawn || m > dusk) {
            var span = wrap(dawn - dusk, 1440.0f);
            var ms = wrap(m - dusk, 1440.0f);
            var mid = span / 2.0f;
            var half = clamp(span - 120.0f, 0.0f, 180.0f) / 2.0f;
            var from = mid - half;
            var to = mid + half;
            if (ms <= from && from > 0) {
                twilight = ms / from;
                weight = Math.pow(clamp(1.0f - twilight * twilight, 0.0f, 1.0f), 1.5f).toFloat();
                extended = 1.0f + 0.1f * twilight;
            } else if (ms >= to && span > to) {
                twilight = (span - ms) / (span - to);
                weight = Math.pow(clamp(1.0f - twilight * twilight, 0.0f, 1.0f), 1.5f).toFloat();
                extended = -0.1f * twilight;
            } else {
                weight = 0.0f;
                extended = ms < mid ? 1.1f : -0.1f;
                twilight = 1.0f;
            }
        }
        return [t, night, envelope, weight, extended, twilight, m, rise, set];
    }

    function scale(rgb as Number, a as Numeric) as Number {
        var k = clamp(a, 0.0f, 1.0f);
        var r = ((rgb >> 16) & 0xFF) * k;
        var g = ((rgb >> 8) & 0xFF) * k;
        var b = (rgb & 0xFF) * k;
        return (r.toNumber() << 16) | (g.toNumber() << 8) | b.toNumber();
    }

    // The arc a sun travels on a w×h screen: [ox, oy, arcRadius, startAngle, sweep, sunRadius].
    var _sceneW as Number = -1;
    var _sceneH as Number = -1;
    var _sceneCache as Array<Float>?;
    var _beamsR as Float = -1.0f;
    var _beamsRel as Array<Array<Float>>?;
    var _polyBuf as Array<[Numeric, Numeric]>?;

    function scene(w as Number, h as Number) as Array<Float> {
        var cached = _sceneCache;
        if (cached != null && w == _sceneW && h == _sceneH) {
            return cached;
        }
        var mn = (w < h ? w : h).toFloat();
        var radius = PHI * mn / 2;
        var d = radius / Math.sqrt(2).toFloat();
        var dx = w + 2 * d;
        var dy = h + 2 * d;
        var chord = Math.sqrt(dx * dx + dy * dy).toFloat();
        var sag = (Math.tan(Math.PI / 20) / 2 * chord).toFloat();
        var arc = chord * chord / (8 * sag) + sag / 2;
        var ox = w / 2.0f - dy / chord * (arc - sag);
        var oy = h / 2.0f + dx / chord * (arc - sag);
        var a = Math.atan2(-d - oy, -d - ox).toFloat();
        var delta = Math.atan2(h + d - oy, w + d - ox).toFloat() - a;
        while (delta > Math.PI) {
            delta -= 2 * Math.PI;
        }
        while (delta < -Math.PI) {
            delta += 2 * Math.PI;
        }
        var sc = [ox, oy, arc, a, delta.toFloat(), radius] as Array<Float>;
        _sceneW = w;
        _sceneH = h;
        _sceneCache = sc;
        return sc;
    }

    function pointAt(sc as Array<Float>, t as Float) as Array<Float> {
        var ang = sc[3] + sc[4] * t;
        return [sc[0] + sc[2] * Math.cos(ang).toFloat(), sc[1] + sc[2] * Math.sin(ang).toFloat()];
    }

    const BOW_CX = 1.057687783f;
    const BOW_CY = -10.992189457f;

    // A point on a beam's edge from the tip (t = 0) to its base corner (t = 1); side -1 mirrors it.
    function bowAt(t as Float, bxn as Numeric, byn as Numeric, side as Float) as Array<Float> {
        var bx = bxn.toFloat();
        var by = byn.toFloat();
        var u = 1.0f - t;
        var x = 2 * u * t * BOW_CX + t * t * bx;
        var y = u * u * -13.5f + 2 * u * t * BOW_CY + t * t * by;
        return [(x * side).toFloat(), y.toFloat()];
    }

    // Precompute the 10 beams' 12 relative (dx, dy) offsets once per sun radius (zero per-draw trig or alloc).
    function cachedBeams(r as Float) as Array<Array<Float>> {
        var cached = _beamsRel;
        if (cached != null && r == _beamsR) {
            return cached;
        }
        var s = r / 13.5f;
        var base = 8.5f + 1 / PHI;
        var half = Math.toRadians(16.5f);
        var bx = base * Math.sin(half);
        var by = -base * Math.cos(half);
        var raw = [] as Array<Array<Float>>;
        raw.add([0.0f, -13.5f]);
        for (var i = 1; i <= 4; i++) {
            raw.add(bowAt(i / 4.0f, bx, by, 1.0f));
        }
        for (var j = 1; j < 4; j++) {
            var ang = -Math.PI / 2 + half - (2 * half) * j / 4.0f;
            raw.add([(base * Math.cos(ang)).toFloat(), (base * Math.sin(ang)).toFloat()]);
        }
        for (var i2 = 4; i2 >= 1; i2--) {
            raw.add(bowAt(i2 / 4.0f, bx, by, -1.0f));
        }
        var beams = new Array<Array<Float>>[10];
        var n = raw.size();
        for (var k = 0; k < 10; k++) {
            var rot = Math.toRadians(36.0f * k);
            var cr = Math.cos(rot);
            var sr = Math.sin(rot);
            var rel = new Array<Float>[n * 2];
            for (var p = 0; p < n; p++) {
                var x = raw[p][0] * s;
                var y = raw[p][1] * s;
                rel[p * 2] = (x * cr - y * sr).toFloat();
                rel[p * 2 + 1] = (x * sr + y * cr).toFloat();
            }
            beams[k] = rel;
        }
        var buf = new Array<[Numeric, Numeric]>[n];
        for (var m = 0; m < n; m++) {
            buf[m] = [0, 0] as [Numeric, Numeric];
        }
        _beamsR = r;
        _beamsRel = beams;
        _polyBuf = buf;
        return beams;
    }

    // The mark: ten beams on a base circle around a ring, tip radius r.
    function beamPoints(cx as Float, cy as Float, r as Float, k as Number) as Array<[Numeric, Numeric]> {
        var rel = cachedBeams(r)[k];
        var n = rel.size() / 2;
        var pts = new Array<[Numeric, Numeric]>[n];
        for (var p = 0; p < n; p++) {
            pts[p] = [(cx + rel[p * 2]).toNumber(), (cy + rel[p * 2 + 1]).toNumber()] as [Numeric, Numeric];
        }
        return pts;
    }

    function drawSun(dc as Graphics.Dc, cx as Float, cy as Float, r as Float, beam as Number, ring as Number, outline as Boolean) as Void {
        var beams = cachedBeams(r);
        var pts = _polyBuf as Array<[Numeric, Numeric]>;
        var n = pts.size();
        dc.setColor(beam, Graphics.COLOR_TRANSPARENT);
        for (var k = 0; k < 10; k++) {
            var rel = beams[k];
            for (var p = 0; p < n; p++) {
                var pt = pts[p];
                pt[0] = (cx + rel[p * 2]).toNumber();
                pt[1] = (cy + rel[p * 2 + 1]).toNumber();
            }
            if (outline) {
                for (var i = 0; i < n; i++) {
                    var a = pts[i];
                    var b = pts[(i + 1) % n];
                    dc.drawLine(a[0], a[1], b[0], b[1]);
                }
            } else {
                dc.fillPolygon(pts);
            }
        }
        var s = r / 13.5f;
        dc.setColor(ring, Graphics.COLOR_TRANSPARENT);
        var pen = ((2 / PHI + 0.5f) * s).toNumber();
        dc.setPenWidth(outline ? 2 : (pen < 1 ? 1 : pen));
        dc.drawCircle(cx.toNumber(), cy.toNumber(), (6.5f * s).toNumber());
        dc.setPenWidth(1);
    }

    function smooth(x as Float) as Float {
        var v = clamp(x, 0.0f, 1.0f);
        return v * v * (3 - 2 * v);
    }

    // The mark's ten points as a night constellation around the arc's midpoint.
    function drawConstellation(dc as Graphics.Dc, sc as Array<Float>, f as Frame, w as Number, h as Number, ink as Number?) as Void {
        var visibility = clamp(f[1] * (1 - 0.62f * f[3]), 0.0f, 1.0f);
        var cv = smooth((visibility - 0.3f) / 0.35f);
        if (cv < 0.01f) {
            return;
        }
        var dusk = f[8] + 30;
        var dawn = f[7] - 30;
        var span = wrap(dawn - dusk, 1440.0f);
        var elapsed = wrap(f[6] - dusk, 1440.0f);
        var u = elapsed <= span ? elapsed / span : (f[0] < 0 ? 0.0f : 1.0f);
        var angle = sc[4] * (u - 0.5f);
        var ca = Math.cos(angle);
        var sa = Math.sin(angle);
        var centre = pointAt(sc, 0.5f);
        var k = (w < h ? w : h) / 227.0f;
        var levels = [0, 1, 0, 0, 1, 0, 0, 1, 0, 1];
        for (var i = 0; i < 10; i++) {
            var q = Math.toRadians(-90.0f + 36 * i);
            var px = centre[0] + sc[5] / PHI * Math.cos(q);
            var py = centre[1] + sc[5] / PHI * Math.sin(q);
            var rx = sc[0] + (px - sc[0]) * ca - (py - sc[1]) * sa;
            var ry = sc[1] + (px - sc[0]) * sa + (py - sc[1]) * ca;
            if (rx < -3 || ry < -3 || rx > w + 3 || ry > h + 3) {
                continue;
            }
            var level = levels[i];
            var op = Math.pow(PHI, -0.75f * level) * 0.92f * 1.25f;
            op = (op > 1 ? 1.0f : op) * cv;
            var rr = (1.75f * Math.pow(PHI, -0.5f * level) * 1.35f + 0.4f) * 0.8f * k;
            if (ink != null) {
                dc.setColor(ink, Graphics.COLOR_TRANSPARENT);
                dc.fillCircle(rx.toNumber(), ry.toNumber(), rr < 2 ? 2 : rr.toNumber());
            } else {
                dc.setColor(scale(GOLD, op), Graphics.COLOR_TRANSPARENT);
                dc.fillCircle(rx.toNumber(), ry.toNumber(), rr < 1 ? 1 : rr.toNumber());
            }
        }
    }

    function nowMinute() as Float {
        var c = System.getClockTime();
        return (c.hour * 60 + c.min).toFloat();
    }

    // Draws the whole background. minute and pair let a caller pin the clock.
    function draw(dc as Graphics.Dc, style as Style, minute as Float, pair as Array<Float>) as Void {
        var w = dc.getWidth();
        var h = dc.getHeight();
        dc.setColor(Graphics.COLOR_BLACK, Graphics.COLOR_BLACK);
        dc.clear();
        if (dc has :setAntiAlias) {
            dc.setAntiAlias(style == STYLE_FULL);
        }
        var sc = scene(w, h);
        var f = frame(minute, pair[0], pair[1]);
        var t = f[0];
        var night = f[1];
        var env = f[2];
        var p = pointAt(sc, clamp(t, 0.0f, 1.0f));
        var up = t > -0.02f && t < 1.02f;
        if (style == STYLE_FULL) {
            // No halo and no twilight glow: these screens show 16-bit colour, and a glow this dim gets
            // only a handful of shades, so it shows as rings rather than light. The sun and the stars carry it,
            // each a flat shape.
            drawConstellation(dc, sc, f, w, h, null);
            if (up) {
                var a = SUN_PEAK * env * (1 - night);
                drawSun(dc, p[0], p[1], sc[5], scale(GOLD, a), scale(ORANGE, a), false);
            }
        } else {
            var ink = style == STYLE_OUTLINE ? 0xAA5500 : 0x555555;
            if (up && night < 1) {
                drawSun(dc, p[0], p[1], sc[5], ink, ink, true);
            } else if (style == STYLE_OUTLINE) {
                drawConstellation(dc, sc, f, w, h, ink);
            }
        }
    }
}

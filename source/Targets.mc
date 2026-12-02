// Works out what the treadmill should be set to for a Garmin workout step.
//   1. Step notes (and name): "12.0 km/h", "12 kph", "7.5 mph", "1% incline", "-1 %" ...
//   2. Otherwise the step's pace/speed target: the middle of the range.
// Pure functions; mirrored in tests/ftms_logic.py.

using Toybox.Activity;
using Toybox.Math;

module Targets {

    const C_SPACE = 32;
    const C_PERCENT = 37;
    const C_MINUS = 45;
    const C_DOT = 46;
    const C_COMMA = 44;
    const C_0 = 48;
    const C_9 = 57;

    // km/h from free text, or null
    function speedFromText(text) {
        if (text == null) {
            return null;
        }
        var t = text.toLower();
        var v = numberBefore(t, "km/h");
        if (v == null) { v = numberBefore(t, "kph"); }
        if (v == null) { v = numberBefore(t, "kmh"); }
        if (v == null) {
            var m = numberBefore(t, "mph");
            if (m != null) {
                v = m * 1.609344;
            }
        }
        if (v != null && (v < 0.5 || v > 30.0)) {
            return null;                   // not a treadmill speed
        }
        return v;
    }

    // Words that say a "%" is an incline, before or after it ("incline", "grade", "gradient").
    const INCLINE_WORDS = ["incl", "grad", "slope"];

    // incline % from free text, or null. Every "%" is looked at. One that says what it is
    // ("1% incline", "grade 2 %") wins. A bare "%" counts only when no word follows it and it
    // is at most 15, so "80% effort" or "HR under 35%" never tilt the deck.
    function inclineFromText(text) {
        if (text == null) {
            return null;
        }
        var chars = text.toLower().toCharArray();
        var bare = null;
        for (var i = 0; i < chars.size(); i++) {
            if (chars[i].toNumber() != C_PERCENT) {
                continue;
            }
            var n = numberAt(chars, i, true);
            if (n == null || n[1] < -10.0 || n[1] > 40.0) {
                continue;
            }
            if (namedIncline(chars, n[0], i + 1)) {
                return n[1];
            }
            if (bare == null && n[1] <= 15.0 && !isLetter(charAfterSpaces(chars, i + 1))) {
                bare = n[1];
            }
        }
        return bare;
    }

    // Is the number at chars[start, after) called an incline, by the word after it or before it?
    function namedIncline(chars, start, after) {
        while (after < chars.size() && chars[after].toNumber() == C_SPACE) {
            after += 1;
        }
        var e = start;                     // back over "incline: " / "grade = "
        while (e > 0 && !isLetter(chars[e - 1].toNumber()) && !isDigit(chars[e - 1].toNumber())
                && chars[e - 1].toNumber() != C_PERCENT) {
            e -= 1;
        }
        var b = e;
        while (b > 0 && isLetter(chars[b - 1].toNumber())) {
            b -= 1;
        }
        for (var i = 0; i < INCLINE_WORDS.size(); i++) {
            var w = INCLINE_WORDS[i].toCharArray();
            if (startsWith(chars, after, w) || (b < e && startsWith(chars, b, w))) {
                return true;
            }
        }
        return false;
    }

    function startsWith(chars, at, w) {
        if (at + w.size() > chars.size()) {
            return false;
        }
        for (var i = 0; i < w.size(); i++) {
            if (chars[at + i].toNumber() != w[i].toNumber()) {
                return false;
            }
        }
        return true;
    }

    // Code of the first character at or after index at that is not a space; 0 at the end.
    function charAfterSpaces(chars, at) {
        while (at < chars.size() && chars[at].toNumber() == C_SPACE) {
            at += 1;
        }
        return at < chars.size() ? chars[at].toNumber() : 0;
    }

    function isLetter(c) {
        return c >= 97 && c <= 122;        // the text is lower case already
    }

    // The speed written just before the first occurrence of unit ("13.3 km/h" -> 13.3).
    function numberBefore(t, unit) {
        var idx = t.find(unit);
        if (idx == null) {
            return null;
        }
        var n = numberAt(t.toCharArray(), idx, false);
        return (n != null) ? n[1] : null;
    }

    // The number written just before chars[idx]: [index where it starts, value], or null.
    // Accepts a decimal comma. Spaces between number and unit are allowed.
    // A range gives its middle: "12-13 km/h" -> 12.5, "5-7%" -> 6. A dash counts as a range
    // only when a digit touches it ("5-7"), so "Step 3 -1%" is still minus one.
    // signed (inclines): a leading minus makes the value negative. Unsigned (speeds): a dash
    // is only punctuation, and a range must read like one, so "Rep 2-12 km/h" and
    // "4x400-16 km/h" give 12 and 16.
    function numberAt(chars, idx, signed) {
        var n = numberEndingAt(chars, idx);
        if (n == null) {
            return null;
        }
        var start = n[0];
        var v = n[1];
        if (start > 0 && chars[start - 1].toNumber() == C_MINUS) {
            if (start > 1 && isDigit(chars[start - 2].toNumber())) {
                var lo = numberEndingAt(chars, start - 1);
                if (lo != null && (signed || (lo[1] <= v && lo[1] * 2.0 >= v))) {
                    return [lo[0], (lo[1] + v) / 2.0];
                }
                if (lo != null) {
                    return [start, v];
                }
            }
            if (signed) {
                return [start - 1, -v];
            }
        }
        return [start, v];
    }

    // The unsigned number that ends at chars[end - 1] (spaces before end skipped):
    // [index of its first digit, value], or null.
    function numberEndingAt(chars, end) {
        while (end > 0 && chars[end - 1].toNumber() == C_SPACE) {
            end -= 1;
        }
        var start = end;
        while (start > 0) {
            var ch = chars[start - 1].toNumber();
            if (isDigit(ch) || ch == C_DOT || ch == C_COMMA) {
                start -= 1;
            } else {
                break;
            }
        }
        // drop separators that are not decimal points, e.g. "(2 km, 13.3" or "1." at a sentence end
        while (start < end && !isDigit(chars[start].toNumber())) {
            start += 1;
        }
        while (end > start && !isDigit(chars[end - 1].toNumber())) {
            end -= 1;
        }
        if (start >= end) {
            return null;
        }
        var s = "";
        for (var i = start; i < end; i++) {
            s += (chars[i].toNumber() == C_COMMA) ? "." : chars[i].toString();
        }
        var v = s.toFloat();
        if (v == null) {
            return null;
        }
        return [start, v];
    }

    function isDigit(c) {
        return c >= C_0 && c <= C_9;
    }

    // km/h from the step's speed/pace target, or null when the step has none.
    // Pace targets are stored by Garmin as a speed range in m/s.
    function speedFromStep(info) {
        var s = info.step;
        if (s == null) {
            return null;
        }
        if (s instanceof Activity.WorkoutIntervalStep) {
            var it = info.intensity;
            // 1 = rest, 4 = recovery (numbers on purpose: the enum names have crashed on some firmware)
            s = (it == 1 || it == 4) ? s.restStep : s.activeStep;
            if (s == null) {
                return null;
            }
        }
        if (!(s instanceof Activity.WorkoutStep)) {
            return null;
        }
        return speedFromTarget(s.targetType, s.targetValueLow, s.targetValueHigh);
    }

    // targetType 0 = speed. lo/hi in m/s (mm/s also accepted, defensively).
    function speedFromTarget(targetType, lo, hi) {
        if (targetType != 0) {
            return null;
        }
        var a = toMps(lo);
        var b = toMps(hi);
        if (a <= 0.0 || b <= 0.0) {
            return null;                   // open-ended or missing: don't guess a speed
        }
        if (a == b && a <= 10.0 && a == a.toNumber().toFloat()) {
            return null;                   // looks like a pace zone number, not a speed
        }
        var mps = (a + b) / 2.0;
        if (mps < 0.3 || mps > 8.5) {
            return null;
        }
        return mps * 3.6;
    }

    function toMps(v) {
        if (v == null) {
            return 0.0;
        }
        var f = v.toFloat();
        if (f > 50.0) {
            f = f / 1000.0;
        }
        return f;
    }

    function roundTo(v, inc) {
        if (inc <= 0.0) {
            return v;
        }
        return Math.round(v / inc) * inc;
    }

    // Clamp to the machine range and the user's own limit, then snap to the machine's step size.
    function clampSpeed(v, st, userMax) {
        var mx = st.maxSpeed < userMax ? st.maxSpeed : userMax;
        var r = roundTo(clamp(v, st.minSpeed, mx), st.speedInc);
        if (r > mx + 0.001) {
            r -= st.speedInc;
        }
        return r;
    }

    function clampIncline(v, st, userMax) {
        var mx = st.maxIncline < userMax ? st.maxIncline : userMax;
        var r = roundTo(clamp(v, st.minIncline, mx), st.inclineInc);
        if (r > mx + 0.001) {
            r -= st.inclineInc;
        }
        if (r < st.minIncline - 0.001) {
            r += st.inclineInc;
        }
        return r;
    }

    function clamp(v, lo, hi) {
        if (v < lo) {
            return lo;
        }
        if (v > hi) {
            return hi;
        }
        return v;
    }
}

module Fmt {

    function pace(kmh) {
        if (kmh == null || kmh < 0.5) {
            return "--:--";
        }
        var secs = Math.round(3600.0 / kmh).toNumber();
        return (secs / 60).format("%d") + ":" + (secs % 60).format("%02d");
    }

    function one(v) {
        return v.format("%.1f");
    }
}

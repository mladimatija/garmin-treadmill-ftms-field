using Toybox.System as Sys;

// Live values reported by the treadmill, plus the totals this field accumulates
// while the watch timer is running (session and current lap).
class TreadmillState {

    // ---- live values (Treadmill Data notifications) ----
    var hasSpeed = false;
    var speedKmh = 0.0;
    var hasIncline = false;
    var incline = 0.0;            // %
    var hasMachineDistance = false;
    var hasMachineElevation = false;
    var lastPacketMs = 0;

    // ---- machine status ----
    var stoppedByUser = false;
    var safetyKey = false;

    // ---- supported ranges (defaults = Matrix Endurance: 0.8-20 km/h, 0-15 % in 0.5 % steps) ----
    var minSpeed = 0.8;
    var maxSpeed = 20.0;
    var speedInc = 0.1;
    var minIncline = 0.0;
    var maxIncline = 15.0;
    var inclineInc = 0.5;

    // ---- totals while the watch timer runs ----
    var timerOn = false;
    var sessDist = 0.0;           // m
    var sessTime = 0.0;           // s with the belt moving
    var sessAscent = 0.0;         // m
    var sessInclineDist = 0.0;    // sum of incline x distance, for a distance-weighted average
    var lapDist = 0.0;
    var lapTime = 0.0;
    var lapAscent = 0.0;
    var lapInclineDist = 0.0;

    hidden var distBase = -1;
    hidden var distChangeMs = 0;      // when the machine's distance counter last moved
    hidden var distSeenMs = 0;        // when it was last received
    hidden var distOwed = 0.0;        // m run (from the speed) since the counter last moved
    hidden var distStuck = false;     // the counter doesn't count: use the speed instead
    hidden var elevBase = -1.0;
    hidden var elevOwed = 0.0;        // same for the elevation gain counter
    hidden var elevStuck = false;
    hidden var elapsedLast = -1;      // the machine's elapsed time (s)
    hidden var elapsedSame = 0;       // packets in a row in which it did not change
    hidden var elapsedChangeMs = 0;
    hidden var elapsedLive = false;   // it has been seen counting, so standing still means paused

    function initialize() {
    }

    function isFresh() {
        return lastPacketMs != 0 && Sys.getTimer() - lastPacketMs < 5000;
    }

    function beltRunning() {
        return isFresh() && hasSpeed && speedKmh > 0.3 && !safetyKey && !elapsedStalled();
    }

    // Some consoles keep sending the last speed after the belt has stopped. Their elapsed
    // time gives it away: it was counting and now stands still.
    hidden function elapsedStalled() {
        return elapsedLive && elapsedSame >= 3 && Sys.getTimer() - elapsedChangeMs > 3000;
    }

    function onMachineElapsed(v) {
        if (elapsedLast >= 0 && v != elapsedLast) {
            if (elapsedStalled()) {        // counting again = the belt was restarted
                stoppedByUser = false;
                safetyKey = false;
            }
            elapsedLive = true;
            elapsedSame = 0;
            elapsedChangeMs = Sys.getTimer();
        } else if (elapsedSame < 3) {
            elapsedSame += 1;
        }
        elapsedLast = v;
    }

    function setSpeed(v) {
        // A stop/safety-key flag is cleared only when the belt starts moving again, not by
        // the packets that still show speed while the belt slows down after the stop.
        // "Again" = last speed was ~0, or the machine went quiet for a while (some stop sending).
        var gap = lastPacketMs != 0 && Sys.getTimer() - lastPacketMs > 5000;
        if (v > 0.3 && (!hasSpeed || speedKmh <= 0.3 || gap)) {
            stoppedByUser = false;
            safetyKey = false;
        }
        hasSpeed = true;
        speedKmh = v;
        lastPacketMs = Sys.getTimer();
    }

    function setIncline(v) {
        hasIncline = true;
        incline = v;
        lastPacketMs = Sys.getTimer();
    }

    // The machine's own distance counter (m). Only the increase while the watch
    // timer runs is added, so time on the belt before pressing Start is ignored.
    function onMachineDistance(total) {
        hasMachineDistance = true;
        var now = Sys.getTimer();
        lastPacketMs = now;
        var quiet = (now - distSeenMs) / 1000.0;      // s without this counter (link lost)
        distSeenMs = now;
        if (distBase < 0) {
            distBase = total;
            distChangeMs = now;
            return;
        }
        var d = total - distBase;
        distBase = total;
        if (d == 0) {
            return;
        }
        var since = (now - distChangeMs) / 1000.0;
        distChangeMs = now;
        distOwed = 0.0;
        // negative = machine reset; more than a belt covers in that time (25 km/h) = glitch.
        // What was run while the link was lost still counts, however long that took.
        if (d < 0 || d > since * 7.0 + 50.0 || !timerOn || distStuck) {
            return;
        }
        if (quiet > 6.0) {                 // tick() stopped the clock 5 s after the last packet
            sessTime += quiet - 5.0;
            lapTime += quiet - 5.0;
        }
        addDistance(d.toFloat());
    }

    // The machine's own positive elevation gain counter (m).
    function onMachineElevation(total) {
        hasMachineElevation = true;
        if (elevBase < 0.0) {
            elevBase = total;
            return;
        }
        var d = total - elevBase;
        elevBase = total;
        if (d > 0.0) {
            elevOwed = 0.0;
        }
        if (d > 0.0 && d < 100.0 && timerOn && !elevStuck) {
            sessAscent += d;
            lapAscent += d;
        }
    }

    // Called once per second from compute().
    function tick(isTimerOn, dt) {
        timerOn = isTimerOn;
        if (!timerOn || !beltRunning() || dt <= 0.0) {
            return;
        }
        sessTime += dt;
        lapTime += dt;
        var step = speedKmh / 3.6 * dt;
        if (!hasMachineDistance || distStuck) {
            addDistance(step);             // no (working) distance counter: integrate the speed
        } else {
            // Some consoles send a distance that never moves, or only in big steps. 30 m on
            // the belt without a change: stop trusting it for the rest of the activity.
            distOwed += step;
            if (distOwed > 30.0) {
                distStuck = true;
                addDistance(distOwed);
                distOwed = 0.0;
            }
        }
    }

    hidden function addDistance(d) {
        sessDist += d;
        lapDist += d;
        var inc = hasIncline ? incline : 0.0;
        sessInclineDist += inc * d;
        lapInclineDist += inc * d;
        if (inc <= 0.0) {
            return;
        }
        var up = d * inc / 100.0;
        if (hasMachineElevation && !elevStuck) {
            elevOwed += up;                // the machine counts the climb itself...
            if (elevOwed <= 2.0) {
                return;
            }
            elevStuck = true;              // ...or not: 2 m climbed and its counter never moved
            up = elevOwed;
            elevOwed = 0.0;
        }
        sessAscent += up;
        lapAscent += up;
    }

    function sessAvgSpeed() {
        return sessTime > 0.0 ? sessDist / sessTime * 3.6 : 0.0;
    }

    function lapAvgSpeed() {
        return lapTime > 0.0 ? lapDist / lapTime * 3.6 : 0.0;
    }

    function sessAvgIncline() {
        return sessDist > 0.0 ? sessInclineDist / sessDist : 0.0;
    }

    function lapAvgIncline() {
        return lapDist > 0.0 ? lapInclineDist / lapDist : 0.0;
    }

    function lapReset() {
        lapDist = 0.0;
        lapTime = 0.0;
        lapAscent = 0.0;
        lapInclineDist = 0.0;
    }

    function sessionReset() {
        lapReset();
        sessDist = 0.0;
        sessTime = 0.0;
        sessAscent = 0.0;
        sessInclineDist = 0.0;
    }
}

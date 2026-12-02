using Toybox.BluetoothLowEnergy as Ble;
using Toybox.System as Sys;
using Toybox.Lang;

// Owns the Bluetooth link to the treadmill:
//   register FTMS profile -> scan -> pick the closest treadmill -> connect -> discover
//   -> read features and ranges -> enable notifications/indications -> ready.
// All GATT operations go through one queue, one at a time (Connect IQ allows only one
// outstanding request). Data fields have no Timer, so tick() is driven by compute() ~1 Hz.
class FtmsManager extends Ble.BleDelegate {

    enum {
        LINK_REGISTERING,
        LINK_SCANNING,
        LINK_CONNECTING,
        LINK_DISCOVERING,
        LINK_SETUP,
        LINK_READY,
        LINK_RECONNECTING,
        LINK_ERROR
    }

    enum {
        OP_READ,
        OP_CCCD,
        OP_CP
    }

    var link = LINK_REGISTERING;
    var deviceName = "";
    var problem = "";            // last thing that went wrong, for the display
    var follower = null;         // WorkoutFollower, set by the view

    // what the machine can do (assumed until it tells us otherwise)
    var profileLevel = 0;        // 3 = everything, 2 = data + control, 1 = data only
    var targetFeatures = 0;
    var speedSupported = true;
    var inclineSupported = true;
    var hasControl = false;
    var controlDenied = false;

    hidden var st;
    hidden var cfg;
    hidden var svcUuid;
    hidden var featUuid;
    hidden var dataUuid;
    hidden var speedRangeUuid;
    hidden var inclRangeUuid;
    hidden var cpUuid;
    hidden var statusUuid;

    hidden var device = null;
    hidden var linkSince = 0;
    hidden var scanStart = 0;
    hidden var scanning = false;
    // [scanResult, rssi, name, rank]. rank 2: advertises FTMS, matches the name filter or was already
    // confirmed; 1: treadmill-like name; 0: blind probe (nothing in its advert, just a strong signal).
    hidden var candidates = [];
    hidden var seen = [];        // every advertiser heard, for the diagnostic line: [scanResult, rssi, name, ms]
    hidden var excluded = [];    // guesses we connected to that turned out not to have FTMS
    hidden var doubted = [];     // name guesses whose first setup timed out: one more try, then excluded
    hidden var confirmed = [];   // devices that turned out to be FTMS treadmills this session
    hidden var target = null;    // scan result of the device being connected
    hidden var targetRank = 2;
    hidden var targetRssi = 0;
    hidden var reachedSetup = false;  // the current target showed the Treadmill Data characteristic
    hidden var probes = 0;       // blind probes in the current search
    hidden var searchSince = 0;  // when the current search began (periodic scan restarts don't reset it)

    hidden var queue = [];       // [type, uuid, payload, tries]
    hidden var busy = false;
    hidden var busyOp = null;
    hidden var busySince = 0;
    hidden var cpWaiting = -1;   // op code waiting for its Control Point response
    hidden var cpSince = 0;
    hidden var noIndications = false;
    hidden var cpSubscribed = false;   // Control Point indications were asked for on this link
    hidden var cpTimeouts = 0;   // Control Point responses missed in a row
    hidden var setupProblem = "";  // kept as the problem once the link is ready
    hidden var controlRequested = false;
    hidden var notPermittedRetries = 0;
    hidden var resumeTried = false;
    hidden var lastSpeedCmd = null;
    hidden var lastInclineCmd = null;

    function initialize(state, settings) {
        BleDelegate.initialize();
        st = state;
        cfg = settings;
        svcUuid = Ble.stringToUuid("00001826-0000-1000-8000-00805f9b34fb");
        featUuid = Ble.stringToUuid("00002acc-0000-1000-8000-00805f9b34fb");
        dataUuid = Ble.stringToUuid("00002acd-0000-1000-8000-00805f9b34fb");
        speedRangeUuid = Ble.stringToUuid("00002ad4-0000-1000-8000-00805f9b34fb");
        inclRangeUuid = Ble.stringToUuid("00002ad5-0000-1000-8000-00805f9b34fb");
        cpUuid = Ble.stringToUuid("00002ad9-0000-1000-8000-00805f9b34fb");
        statusUuid = Ble.stringToUuid("00002ada-0000-1000-8000-00805f9b34fb");
    }

    // ------------------------------------------------------------------ public

    function start() {
        setLink(LINK_REGISTERING);
        registerProfile(3);
    }

    function shutdown() {
        setScan(false);
        unpairAll();
        device = null;
    }

    function isReady() {
        return link == LINK_READY;
    }

    function isError() {
        return link == LINK_ERROR;
    }

    // The machine can be driven at all (control point present, speed or incline accepted).
    function controllable() {
        return profileLevel >= 2 && (speedSupported || inclineSupported) && getChar(cpUuid) != null;
    }

    // ... and right now.
    function canControl() {
        return link == LINK_READY && cfg.controlEnabled && !controlDenied && controllable();
    }

    // Called by the follower at every new workout step: a refusal is worth one more try.
    function clearControlDenied() {
        controlDenied = false;
        notPermittedRetries = 0;
        resumeTried = false;
    }

    function requestSpeed(kmh) {
        if (!canControl() || !speedSupported) {
            return false;
        }
        lastSpeedCmd = kmh;
        ensureControl();
        enqueueCp(Ftms.encodeSpeed(kmh, cfg.mphMode), true);
        pump();
        return true;
    }

    function requestIncline(pct) {
        if (!canControl() || !inclineSupported) {
            return false;
        }
        lastInclineCmd = pct;
        ensureControl();
        enqueueCp(Ftms.encodeIncline(pct), true);
        pump();
        return true;
    }

    function requestStartResume() {
        if (!canControl()) {
            return false;
        }
        ensureControl();
        enqueueCp([0x07]b, true);
        pump();
        return true;
    }

    function requestPause() {
        if (!canControl()) {
            return false;
        }
        ensureControl();
        enqueueCp([0x08, 0x02]b, true);
        pump();
        return true;
    }

    // A setting was changed during the activity. Control switched on while connected: the
    // Control Point indications were not set up when the link was made, do it now.
    function settingsChanged() {
        if (cfg.controlEnabled && !cpSubscribed && profileLevel >= 2
                && (link == LINK_SETUP || link == LINK_READY)) {
            subscribeCp();
            pump();
        }
    }

    function statusText() {
        if (link == LINK_REGISTERING) { return "Starting BLE"; }
        if (link == LINK_ERROR) { return problem; }
        if (link == LINK_SCANNING) {
            var real = 0;                  // blind probes don't count as found
            for (var i = 0; i < candidates.size(); i++) {
                if (candidates[i][3] > 0) {
                    real += 1;
                }
            }
            if (real == 0) {
                if (problem.equals("BLE busy")) { return problem; }   // pairing just failed for that
                if (Sys.getTimer() - searchSince < 10000) { return "Searching..."; }
                var n = recentSeen().size();
                return (n == 0) ? "No BLE devices" : "No FTMS (" + n + " seen)";
            }
            if (problem.length() > 0) { return problem; }
            return "Found " + real;
        }
        if ((link == LINK_CONNECTING || link == LINK_DISCOVERING) && targetRank == 0) {
            return "Checking " + targetRssi;
        }
        if (link == LINK_CONNECTING) { return "Connecting"; }
        if (link == LINK_DISCOVERING || link == LINK_SETUP) { return "Setting up"; }
        if (link == LINK_RECONNECTING) { return "Reconnecting"; }
        return deviceName.length() > 0 ? deviceName : "Treadmill";
    }

    // Driven from compute(), about once per second.
    function tick() {
        var now = Sys.getTimer();
        if (link == LINK_REGISTERING) {
            if (now - linkSince > 6000) {
                startScan();       // no onProfileRegister callback on some firmware: just try
            }
        } else if (link == LINK_SCANNING) {
            if (now - scanStart > 30000) {
                setScan(false);    // restart the scan now and then: drops devices no longer heard
                startScan();
            } else if (candidates.size() > 0 && now - scanStart > 4000) {
                connectBest();
            }
        } else if (link == LINK_CONNECTING) {
            if (device != null && device.isConnected()) {
                onLinkUp();
            } else if (now - linkSince > 15000) {
                if (targetRank == 0) {
                    exclude(target);       // a blind probe that never connected: move on
                }
                dropAndRescan("Connect timeout");
            }
        } else if (link == LINK_DISCOVERING) {
            discover(now);
        } else if (link == LINK_SETUP || link == LINK_READY) {
            if (device == null || !device.isConnected()) {
                onLinkDown();
            } else {
                pump();
            }
        } else if (link == LINK_RECONNECTING) {
            if (device != null && device.isConnected()) {
                onLinkUp();
            } else if (now - linkSince > 10000) {
                if (targetRank == 0 && !reachedSetup) {
                    exclude(target);       // a blind probe that dropped before showing FTMS
                }
                dropAndRescan("Lost link");
            }
        }
    }

    // ------------------------------------------------------------------ link

    hidden function setLink(l) {
        link = l;
        linkSince = Sys.getTimer();
    }

    hidden function registerProfile(level) {
        profileLevel = level;
        linkSince = Sys.getTimer();        // restart the registration timeout for each attempt
        var chars;
        if (level == 3) {
            chars = [
                {:uuid => featUuid},
                {:uuid => dataUuid, :descriptors => [Ble.cccdUuid()]},
                {:uuid => speedRangeUuid},
                {:uuid => inclRangeUuid},
                {:uuid => cpUuid, :descriptors => [Ble.cccdUuid()]},
                {:uuid => statusUuid, :descriptors => [Ble.cccdUuid()]}
            ];
        } else if (level == 2) {
            chars = [
                {:uuid => dataUuid, :descriptors => [Ble.cccdUuid()]},
                {:uuid => cpUuid, :descriptors => [Ble.cccdUuid()]},
                {:uuid => statusUuid, :descriptors => [Ble.cccdUuid()]}
            ];
        } else {
            chars = [
                {:uuid => dataUuid, :descriptors => [Ble.cccdUuid()]}
            ];
        }
        try {
            doRegister({:uuid => svcUuid, :characteristics => chars});
        } catch (e) {
            profileFailed();
        }
    }

    // Untyped parameter on purpose: keeps the type checker away from the profile dictionary.
    hidden function doRegister(profile) {
        Ble.registerProfile(profile);
    }

    hidden function profileFailed() {
        if (profileLevel > 1) {
            registerProfile(profileLevel - 1);    // try a smaller profile
        } else {
            profileLevel = 0;
            problem = "BLE busy";
            setLink(LINK_ERROR);
        }
    }

    hidden function startScan() {
        if (link == LINK_REGISTERING || reachedSetup) {
            searchSince = Sys.getTimer();
            reachedSetup = false;
            probes = 0;
        }
        candidates = [];
        scanStart = Sys.getTimer();
        device = null;
        setLink(LINK_SCANNING);
        setScan(true);
    }

    hidden function setScan(on) {
        if (on == scanning) {
            return;
        }
        try {
            Ble.setScanState(on ? Ble.SCAN_STATE_SCANNING : Ble.SCAN_STATE_OFF);
            scanning = on;
        } catch (e) {
            problem = "Scan error";
        }
    }

    // FTMS treadmills put 0x1826 in their advertising. Some watch firmware does not report it
    // through getServiceUuids(), so the service data and the raw advertising bytes are checked too.
    hidden function advertisesFtms(r) {
        try {
            var it = r.getServiceUuids();
            if (it != null) {
                for (var u = it.next(); u != null; u = it.next()) {
                    if (u.equals(svcUuid)) {
                        return true;
                    }
                }
            }
            var sd = r.getServiceData(svcUuid);
            if (sd != null && sd.size() > 0) {
                return true;
            }
            return Ftms.rawHasFtms(r.getRawData());
        } catch (e) {
            return false;
        }
    }

    // Name hints for treadmills whose advertising doesn't show FTMS at all. Such a device is
    // only tried when nothing advertises FTMS, and dropped if it turns out to have no FTMS.
    // Matrix commercial consoles advertise their serial number, which starts with "CTM".
    const TREADMILL_HINTS = ["tread", "matrix", "ftms", "jht", "horizon", "technogym", "precor",
        "life fitness", "lifefitness", "woodway", "nordictrack", "proform", "sole ", "kingsmith",
        "walkingpad", "echelon"];

    hidden function looksLikeTreadmill(lname) {
        if (lname.find("ctm") == 0) {
            return true;
        }
        for (var i = 0; i < TREADMILL_HINTS.size(); i++) {
            if (lname.find(TREADMILL_HINTS[i]) != null) {
                return true;
            }
        }
        return false;
    }

    // Is scan result r (the same device) in list?
    hidden function contains(list, r) {
        for (var i = 0; i < list.size(); i++) {
            if (r.isSameDevice(list[i])) {
                return true;
            }
        }
        return false;
    }

    // Adds r to list once, up to max entries.
    hidden function remember(list, r, max) {
        if (r != null && !contains(list, r) && list.size() < max) {
            list.add(r);
        }
    }

    hidden function exclude(r) {
        remember(excluded, r, 12);
    }

    // Garmin watches scan passively, so they never see the scan response, where many consoles
    // (Matrix included) put their name and the FTMS service. After 10 s with nothing better, connect
    // to the strongest devices one by one and keep the first one that has FTMS.
    hidden function mayProbe(r) {
        var rssi = r.getRssi();
        return Sys.getTimer() - searchSince >= 10000 && probes < 6 && rssi >= -80 && rssi >= cfg.rssiMin;
    }

    hidden function noteSeen(r, name) {
        var now = Sys.getTimer();
        var oldest = 0;
        for (var i = 0; i < seen.size(); i++) {
            if (r.isSameDevice(seen[i][0])) {
                seen[i] = [r, r.getRssi(), name, now];
                return;
            }
            if (seen[i][3] < seen[oldest][3]) {
                oldest = i;
            }
        }
        if (seen.size() < 16) {
            seen.add([r, r.getRssi(), name, now]);
        } else {
            seen[oldest] = [r, r.getRssi(), name, now];
        }
    }

    hidden function recentSeen() {
        var now = Sys.getTimer();
        var out = [];
        for (var i = 0; i < seen.size(); i++) {
            if (now - seen[i][3] < 20000) {
                out.add(seen[i]);
            }
        }
        return out;
    }

    // While searching: the two strongest named devices the watch hears, e.g. "MTX-T50 -58  iPhone -71".
    // Tells you what the treadmill is called (for the name filter) or that nothing is in range.
    function diagText() {
        if (link != LINK_SCANNING) {
            return "";
        }
        var list = recentSeen();
        var a = -1;
        var b = -1;
        for (var i = 0; i < list.size(); i++) {
            if (list[i][2].length() == 0) {
                continue;
            }
            if (a < 0 || list[i][1] > list[a][1]) {
                b = a;
                a = i;
            } else if (b < 0 || list[i][1] > list[b][1]) {
                b = i;
            }
        }
        if (a < 0) {
            if (list.size() == 0) {
                return "";
            }
            var r1 = -999;
            var r2 = -999;
            for (var i = 0; i < list.size(); i++) {
                if (list[i][1] > r1) {
                    r2 = r1;
                    r1 = list[i][1];
                } else if (list[i][1] > r2) {
                    r2 = list[i][1];
                }
            }
            return "" + list.size() + " unnamed " + r1 + (r2 > -999 ? " " + r2 : "");
        }
        var s = shortName(list[a][2]) + " " + list[a][1];
        if (b >= 0) {
            s += "  " + shortName(list[b][2]) + " " + list[b][1];
        }
        return s;
    }

    hidden function shortName(n) {
        return n.length() > 10 ? n.substring(0, 10) : n;
    }

    hidden function connectBest() {
        var best = null;
        var bestRssi = -999;
        var bestName = "";
        var bestRank = -1;
        for (var i = 0; i < candidates.size(); i++) {
            var c = candidates[i];
            // advertises FTMS > treadmill-like name > blind probe; then the strongest signal
            if (c[3] > bestRank || (c[3] == bestRank && c[1] > bestRssi)) {
                best = c[0];
                bestRssi = c[1];
                bestName = c[2];
                bestRank = c[3];
            }
        }
        if (best == null) {
            return;
        }
        if (bestRank < 2 && Sys.getTimer() - scanStart < 8000) {
            return;                        // give real FTMS adverts a few seconds first
        }
        if (bestRssi < cfg.rssiMin) {
            problem = "Move closer";
            return;                        // keep scanning
        }
        setScan(false);
        unpairAll();
        try {
            device = Ble.pairDevice(best);
        } catch (e) {
            device = null;
        }
        if (device == null) {
            problem = noFreeConnection() ? "BLE busy" : "Pair failed";
            if (bestRank == 0) {
                exclude(best);             // a blind probe: move on to the next device
            }
            startScan();
            return;
        }
        problem = "";
        deviceName = bestName;
        target = best;
        targetRank = bestRank;
        targetRssi = bestRssi;
        reachedSetup = false;
        if (bestRank == 0) {
            probes++;
        }
        setLink(LINK_CONNECTING);
        if (device.isConnected()) {        // onConnectedStateChanged is not always called
            onLinkUp();
        }
    }

    // Other Connect IQ fields and apps share the watch's few Bluetooth connections.
    hidden function noFreeConnection() {
        try {
            return (Ble has :getAvailableConnectionCount) && Ble.getAvailableConnectionCount() == 0;
        } catch (e) {
            return false;
        }
    }

    hidden function onLinkUp() {
        resetSession();
        setLink(LINK_DISCOVERING);
        discover(Sys.getTimer());
    }

    hidden function onLinkDown() {
        resetSession();
        setLink(LINK_RECONNECTING);       // the system reconnects a paired device by itself
    }

    hidden function dropAndRescan(reason) {
        problem = reason;
        resetSession();
        unpairAll();
        startScan();
    }

    hidden function discover(now) {
        var svc = null;
        try {
            if (device != null) {
                svc = device.getService(svcUuid);
            }
        } catch (e) {
            svc = null;
        }
        // The service object can appear before its characteristics are discovered:
        // wait for Treadmill Data, otherwise every setup step would be skipped.
        var dataChar = null;
        if (svc != null) {
            try {
                dataChar = svc.getCharacteristic(dataUuid);
            } catch (e) {
                dataChar = null;
            }
        }
        if (dataChar != null) {
            reachedSetup = true;
            remember(confirmed, target, 4);   // a later rescan connects straight to it
            buildSetupQueue();
            setLink(LINK_SETUP);
            pump();
        } else if (now - linkSince > 10000) {
            // The FTMS service showed up: a real treadmill that is slow to set up, try it again.
            // Nothing at all: a blind probe is dropped, a name guess gets one more try (a console
            // can be slow the first time), an advertised FTMS treadmill is always tried again.
            if (svc == null && target != null) {
                if (targetRank == 0 || (targetRank == 1 && contains(doubted, target))) {
                    exclude(target);
                } else if (targetRank == 1) {
                    remember(doubted, target, 12);
                }
            }
            dropAndRescan("No FTMS");
        }
    }

    hidden function resetSession() {
        queue = [];
        busy = false;
        busyOp = null;
        cpWaiting = -1;
        hasControl = false;
        controlRequested = false;
        notPermittedRetries = 0;
        resumeTried = false;
    }

    hidden function unpairAll() {
        var list = [];
        try {
            var it = Ble.getPairedDevices();
            for (var d = it.next(); d != null; d = it.next()) {
                list.add(d);
            }
        } catch (e) {
        }
        for (var i = 0; i < list.size(); i++) {
            try {
                Ble.unpairDevice(list[i]);
            } catch (e) {
            }
        }
    }

    hidden function buildSetupQueue() {
        queue = [];
        noIndications = false;
        cpTimeouts = 0;
        setupProblem = "";
        cpSubscribed = false;
        if (profileLevel == 3) {
            queue.add([OP_READ, featUuid, null, 0]);
            queue.add([OP_READ, speedRangeUuid, null, 0]);
            queue.add([OP_READ, inclRangeUuid, null, 0]);
        }
        queue.add([OP_CCCD, dataUuid, [0x01, 0x00]b, 0]);          // notify
        if (profileLevel >= 2) {
            queue.add([OP_CCCD, statusUuid, [0x01, 0x00]b, 0]);    // notify
            if (cfg.controlEnabled) {
                subscribeCp();
            }
        }
    }

    hidden function subscribeCp() {
        cpSubscribed = true;
        noIndications = false;
        cpTimeouts = 0;
        queue.add([OP_CCCD, cpUuid, [0x02, 0x00]b, 0]);            // indicate
    }

    // ------------------------------------------------------------------ GATT queue

    hidden function getChar(uuid) {
        if (device == null) {
            return null;
        }
        try {
            var svc = device.getService(svcUuid);
            if (svc == null) {
                return null;
            }
            return svc.getCharacteristic(uuid);
        } catch (e) {
            return null;
        }
    }

    hidden function ensureControl() {
        if (hasControl || controlRequested) {
            return;
        }
        controlRequested = true;
        var q = [[OP_CP, cpUuid, [0x00]b, 0]];  // goes before any queued command
        q.addAll(queue);
        queue = q;
    }

    // coalesce: replace an already queued command with the same op code (latest value wins)
    hidden function enqueueCp(bytes, coalesce) {
        if (coalesce) {
            for (var i = 0; i < queue.size(); i++) {
                var op = queue[i];
                if (op[0] == OP_CP && op[2][0] == bytes[0]) {
                    op[2] = bytes;
                    return;
                }
            }
        }
        queue.add([OP_CP, cpUuid, bytes, 0]);
    }

    // Put a command at the head of the queue, behind a pending control request if there is one.
    hidden function enqueueCpFirst(bytes) {
        var at = 0;
        if (queue.size() > 0 && queue[0][0] == OP_CP && queue[0][2][0] == Ftms.CP_REQUEST_CONTROL) {
            at = 1;
        }
        var q = queue.slice(0, at);
        q.add([OP_CP, cpUuid, bytes, 0]);
        q.addAll(queue.slice(at, null));
        queue = q;
    }

    hidden function purgeCommands() {
        var q = [];
        for (var i = 0; i < queue.size(); i++) {
            if (queue[i][0] != OP_CP) {
                q.add(queue[i]);
            }
        }
        queue = q;
    }

    hidden function pump() {
        var now = Sys.getTimer();
        if (busy) {
            if (now - busySince < 5000) {
                return;
            }
            busy = false;                  // the stack never answered; move on
            busyOp = null;
        }
        if (cpWaiting >= 0) {
            if (now - cpSince < 4000) {
                return;
            }
            var op = cpWaiting;
            cpWaiting = -1;
            cpTimeouts += 1;
            if (cpTimeouts >= 2) {
                noIndications = true;      // this machine does not send responses
            }
            onCpResult(op, -1);
        }
        while (queue.size() > 0) {
            var next = queue[0];
            queue = queue.slice(1, null);
            var r = startOp(next);
            if (r == 1) {
                return;                    // started, wait for its callback
            }
            if (r == 2) {
                return;                    // put back, try again next tick
            }
        }
        if (link == LINK_SETUP) {
            problem = setupProblem;
            setLink(LINK_READY);
            if (follower != null) {
                follower.onLinkReady();
            }
        }
    }

    // 0 = skipped, 1 = started, 2 = re-queued after an error
    hidden function startOp(op) {
        var ch = getChar(op[1]);
        if (ch == null) {
            return 0;
        }
        try {
            if (op[0] == OP_READ) {
                ch.requestRead();
            } else if (op[0] == OP_CCCD) {
                var d = ch.getDescriptor(Ble.cccdUuid());
                if (d == null) {
                    return 0;
                }
                d.requestWrite(op[2]);
            } else {
                ch.requestWrite(op[2], {:writeType => Ble.WRITE_TYPE_WITH_RESPONSE});
                if (!noIndications) {
                    cpWaiting = op[2][0];
                    cpSince = Sys.getTimer();
                }
            }
        } catch (e) {
            cpWaiting = -1;
            if (requeue(op)) {
                return 2;
            }
            if (op[0] == OP_CP) {
                onCpResult(op[2][0], -2);
            }
            return 0;
        }
        busy = true;
        busyOp = op;
        busySince = Sys.getTimer();
        return 1;
    }

    // Puts op back at the head of the queue for another try; false after the third failure.
    hidden function requeue(op) {
        op[3] = op[3] + 1;
        if (op[3] >= 3) {
            return false;
        }
        var q = [op];
        q.addAll(queue);
        queue = q;
        return true;
    }

    // ------------------------------------------------------------------ control point

    hidden function onCpResult(op, result) {
        if (op == cpWaiting) {
            cpWaiting = -1;
        }
        if (op == Ftms.CP_REQUEST_CONTROL) {
            controlRequested = false;
            if (result == Ftms.RES_SUCCESS || result == -1) {
                hasControl = true;         // no reply at all: try the commands anyway
            } else {
                hasControl = false;
                controlDenied = true;
                problem = (result == -2) ? "Control write failed" : "Control refused";
                purgeCommands();
            }
            return;
        }
        if (op != Ftms.CP_SET_SPEED && op != Ftms.CP_SET_INCLINE) {
            return;
        }
        var isSpeed = (op == Ftms.CP_SET_SPEED);
        var retrying = false;
        if (result == Ftms.RES_SUCCESS) {
            notPermittedRetries = 0;
            problem = "";
        } else if (result == Ftms.RES_NOT_SUPPORTED) {
            if (isSpeed) { speedSupported = false; } else { inclineSupported = false; }
            problem = (isSpeed ? "Speed " : "Incline ") + "not supported";
        } else if (result == Ftms.RES_NOT_PERMITTED && notPermittedRetries < 1) {
            notPermittedRetries += 1;      // control was taken away: ask again, resend once
            hasControl = false;
            controlRequested = false;
            resend(isSpeed);
            retrying = true;
        } else if (result == Ftms.RES_FAILED && !resumeTried && st.beltRunning() && !st.stoppedByUser) {
            // Some machines only accept targets after an FTMS "start". The belt is already
            // moving, so Start/Resume does not change anything physically. Never after a console
            // Stop: the belt still moves while it slows down, and a start would undo the stop.
            resumeTried = true;
            ensureControl();
            enqueueCpFirst([0x07]b);       // before any other queued command (e.g. the incline)
            resend(isSpeed);
            retrying = true;
        } else if (result != -1) {
            problem = (isSpeed ? "Speed " : "Incline ") + Ftms.resultText(result);
        }
        if (follower != null && !retrying) {
            follower.onCommandResult(isSpeed, result);
        }
    }

    hidden function resend(isSpeed) {
        ensureControl();
        if (isSpeed && lastSpeedCmd != null) {
            enqueueCp(Ftms.encodeSpeed(lastSpeedCmd, cfg.mphMode), true);
        } else if (!isSpeed && lastInclineCmd != null) {
            enqueueCp(Ftms.encodeIncline(lastInclineCmd), true);
        }
    }

    hidden function onStatus(v) {
        if (v.size() < 1) {
            return;
        }
        var op = v[0];
        if (op == Ftms.ST_RESET) {
            hasControl = false;
            controlRequested = false;
        } else if (op == Ftms.ST_STOPPED_BY_USER) {
            st.stoppedByUser = true;
        } else if (op == Ftms.ST_SAFETY_KEY) {
            st.safetyKey = true;
            st.stoppedByUser = true;
        } else if (op == Ftms.ST_STARTED_BY_USER) {
            st.stoppedByUser = false;
            st.safetyKey = false;
        } else if (op == Ftms.ST_TARGET_SPEED && v.size() >= 3) {
            var s = Ftms.u16(v, 1) / 100.0;
            if (cfg.mphMode) {
                s = s * Ftms.MPH_TO_KMH;
            }
            if (follower != null) {
                follower.onMachineTarget(true, s);
            }
        } else if (op == Ftms.ST_TARGET_INCLINE && v.size() >= 3) {
            var p = Ftms.s16(v, 1) / 10.0;
            if (follower != null) {
                follower.onMachineTarget(false, p);
            }
        } else if (op == Ftms.ST_CONTROL_LOST) {
            hasControl = false;
            controlRequested = false;
            problem = "Control lost";
        }
    }

    // ------------------------------------------------------------------ BleDelegate

    function onProfileRegister(uuid, status) {
        if (link != LINK_REGISTERING) {
            return;                        // late answer, already moved on
        }
        if (status == Ble.STATUS_SUCCESS) {
            startScan();
        } else {
            profileFailed();
        }
    }

    function onScanStateChange(scanState, status) {
        scanning = (scanState == Ble.SCAN_STATE_SCANNING);
    }

    function onScanResults(scanResults) {
        if (link != LINK_SCANNING) {
            return;
        }
        collect(scanResults);
    }

    // Untyped parameter on purpose (the iterator's items are plain Objects to the type checker).
    hidden function collect(scanResults) {
        var filter = cfg.nameFilter.toLower();
        for (var r = scanResults.next(); r != null; r = scanResults.next()) {
            var name = r.getDeviceName();
            if (name == null) {
                name = "";
            }
            noteSeen(r, name);
            if (contains(excluded, r)) {
                continue;
            }
            var lname = name.toLower();
            var rank = 0;
            if (filter.length() > 0) {
                if (lname.find(filter) == null) {
                    continue;
                }
                rank = 2;                  // the user named it: trust that
            } else if (contains(confirmed, r) || advertisesFtms(r)) {
                rank = 2;
            } else if (looksLikeTreadmill(lname)) {
                rank = 1;
            } else if (!mayProbe(r)) {
                continue;
            }
            addCandidate(r, name, rank);
        }
    }

    // Keeps at most 8 candidates; when full, a better one replaces the worst.
    hidden function addCandidate(r, name, rank) {
        var entry = [r, r.getRssi(), name, rank];
        var worst = -1;
        for (var i = 0; i < candidates.size(); i++) {
            var c = candidates[i];
            if (r.isSameDevice(c[0])) {
                candidates[i] = entry;
                return;
            }
            if (worst < 0 || c[3] < candidates[worst][3] ||
                    (c[3] == candidates[worst][3] && c[1] < candidates[worst][1])) {
                worst = i;
            }
        }
        if (candidates.size() < 8) {
            candidates.add(entry);
        } else if (rank > candidates[worst][3] || (rank == candidates[worst][3] && entry[1] > candidates[worst][1])) {
            candidates[worst] = entry;
        }
    }

    function onConnectedStateChanged(dev, state) {
        if (state == Ble.CONNECTION_STATE_CONNECTED) {
            if (link == LINK_CONNECTING || link == LINK_RECONNECTING) {
                device = dev;
                onLinkUp();
            }
        } else if (link == LINK_DISCOVERING || link == LINK_SETUP || link == LINK_READY) {
            onLinkDown();
        } else if (link == LINK_CONNECTING && dev != null && dev == device && state == 2) {
            // 2 = CONNECTION_STATE_REJECTED (API 5.1, a number here for older watches): the
            // device wants a secure pairing the watch won't give it, so it will never connect.
            if (targetRank < 2) {
                exclude(target);
            }
            dropAndRescan("Rejected");
        } else if (link == LINK_CONNECTING && dev != null && dev == device) {
            // The attempt failed. The stack may still retry by itself, so don't give up at
            // once: let the connect timeout run out within 5 s instead of 15.
            var now = Sys.getTimer();
            if (now - linkSince < 10000) {
                linkSince = now - 10000;
            }
        }
    }

    function onCharacteristicRead(ch, status, value) {
        busy = false;
        busyOp = null;
        if (status == Ble.STATUS_SUCCESS && value != null) {
            var u = ch.getUuid();
            if (u.equals(featUuid)) {
                var f = Ftms.parseFeature(value);
                if (f != null) {
                    targetFeatures = f[1];
                    // Only trust "not supported" if the machine reports any target bits at all.
                    if (targetFeatures != 0) {
                        speedSupported = (targetFeatures & 0x01) != 0;
                        inclineSupported = (targetFeatures & 0x02) != 0;
                    }
                }
            } else if (u.equals(speedRangeUuid)) {
                Ftms.parseSpeedRange(value, st, cfg.mphMode);
            } else if (u.equals(inclRangeUuid)) {
                Ftms.parseInclineRange(value, st);
            }
        }
        pump();
    }

    function onCharacteristicWrite(ch, status) {
        var wasCp = busyOp != null && busyOp[0] == OP_CP;
        var op = wasCp ? busyOp[2][0] : -1;
        busy = false;
        busyOp = null;
        if (wasCp && status != Ble.STATUS_SUCCESS) {
            onCpResult(op, -2);
        } else if (wasCp && noIndications) {
            onCpResult(op, Ftms.RES_SUCCESS);   // best we can know without responses
        }
        pump();
    }

    function onDescriptorWrite(desc, status) {
        var op = busyOp;
        busy = false;
        busyOp = null;
        if (status != Ble.STATUS_SUCCESS && op != null && op[0] == OP_CCCD && !requeue(op)) {
            setupProblem = "Notify failed";    // the machine's data or status won't arrive
            problem = setupProblem;
        }
        pump();
    }

    function onDescriptorRead(desc, status, value) {
        busy = false;
        busyOp = null;
        pump();
    }

    function onCharacteristicChanged(ch, value) {
        if (value == null) {
            return;
        }
        var u = ch.getUuid();
        if (u.equals(dataUuid)) {
            Ftms.parseTreadmillData(value, st, cfg.mphMode);
        } else if (u.equals(cpUuid)) {
            if (value.size() >= 3 && value[0] == Ftms.CP_RESPONSE) {
                cpTimeouts = 0;
                noIndications = false;     // it does answer after all: wait for the answers again
                onCpResult(value[1], value[2]);
                pump();
            }
        } else if (u.equals(statusUuid)) {
            onStatus(value);
        }
    }
}

import QtQuick
import QtQuick.Window

// Screenshot tour of module/Main.qml against a mock qaku_core (run: render.sh --scenes OUTDIR). Each scene sets
// the mock state / opens a tab or dialog, waits for the deferred apply, then saves
// <outDir>/<n>-<name>.png. Covers what harness.qml does not: phases + schedule, settings, team,
// Plan a day (rows, paste, results) and Join several. Logs every non-snapshot call.
Window {
    id: win
    width: 1280; height: 820; visible: true
    property string outDir: Qt.application.arguments[Qt.application.arguments.length - 1]
    property var calls: []
    readonly property string me: "0xabc0000000000000000000000000000000000001"
    readonly property string other: "0xdef0000000000000000000000000000000000002"
    readonly property string third: "0x5150000000000000000000000000000000000003"
    function at(h, m) { var d = new Date(); d.setHours(h, m, 0, 0); return d.getTime(); }
    readonly property double hourAgo: Date.now() - 3600000
    readonly property double inTwoH: Date.now() + 2 * 3600000

    property var state: ({
        status: "Connected · 6 peers", deviceId: me, address: me, myName: "Václav",
        names: { "0xabc0000000000000000000000000000000000001": "Václav", "0xdef0000000000000000000000000000000000002": "Jana", "0x5150000000000000000000000000000000000003": "Petr" },
        owner: me, admins: [me, other], role: "owner", currentId: "s1",
        sessions: [
            { id: "s1", title: "Logos Town Hall", current: true, open: true, opensAt: 0, closesAt: inTwoH, questions: 4, role: "owner", shareUri: "qaku://join?s=" + "a".repeat(64) },
            { id: "s2", title: "Keynote: Local-first by default", current: false, open: true, opensAt: inTwoH, closesAt: inTwoH + 2700000, questions: 0, role: "owner" },
            { id: "s3", title: "Panel: privacy on phones", current: false, open: true, opensAt: inTwoH + 3600000, closesAt: inTwoH + 6300000, questions: 0, role: "admin" },
            { id: "s4", title: "Weekly sync", current: false, open: true, opensAt: 0, closesAt: hourAgo, questions: 12, role: "guest" },
            { id: "s5", title: "Retro (paused)", current: false, open: false, questions: 3, role: "owner" }
        ],
        session: { title: "Logos Town Hall", description: "Ask anything about the roadmap, the network and the apps.", enabled: true, opensAt: 0, closesAt: inTwoH, moderationEnabled: false },
        secret: "a".repeat(64), fingerprint: "ab12cd", contentTopic: "/qaku/1/x/proto", shard: 7,
        invites: { "f00dfeedcafe0001": "admin" },
        questions: [
            { id: "q1", author: other, content: "When does RLN get switched on for the public fleet, and what happens to apps that publish a lot?", ts: Date.now() - 1800000, upvotes: 9, upvoters: [me], answers: [
                { id: "a1", questionId: "q1", author: me, content: "With v0.4. Each app gets a budget per epoch; we batch catch-up so a normal session stays well under it.", ts: Date.now() - 900000, upvotes: 4, upvoters: [] } ], acceptedAnswerId: "a1" },
            { id: "q2", author: third, content: "Can I run the hub on a Raspberry Pi?", ts: Date.now() - 600000, upvotes: 5, upvoters: [], answers: [] },
            { id: "q3", author: me, content: "Is there a way to export all questions after the event?", ts: Date.now() - 120000, upvotes: 1, upvoters: [], answers: [], queued: true },
            { id: "q4", author: other, content: "Spam spam spam", ts: Date.now() - 100000, upvotes: 0, answers: [], moderated: true }
        ],
        polls: [
            { id: "p1", title: "Lunch", question: "Pizza or sushi?", active: true, results: "always", ts: Date.now() - 600000,
              options: [{ id: "o1", title: "Pizza" }, { id: "o2", title: "Sushi" }], tally: { o1: 6, o2: 3 }, votes: 9, myVote: "o1" }
        ],
        overlay: { enabled: false, port: 7337 }, sync: { rxRaw: 120, rxSeen: 118, rxOpened: 118, rxNew: 40, rxDup: 78, txTotal: 12 },
        identity: { mode: "device" }
    })
    function clone() { return JSON.parse(JSON.stringify(state)); }
    function respond(method, args) {
        if (method !== "snapshot" && method !== "shareQr") calls.push(method + " " + JSON.stringify(args));
        if (method === "snapshot") return JSON.stringify(state);
        if (method === "shareQr") {   // a believable-looking 25x25 pattern
            var n = 25, c = []; for (var i = 0; i < n * n; i++) { var x = i % n, y = Math.floor(i / n);
                var fin = function (ox, oy) { var dx = x - ox, dy = y - oy; return dx >= 0 && dx < 7 && dy >= 0 && dy < 7 && (dx === 0 || dx === 6 || dy === 0 || dy === 6 || (dx > 1 && dx < 5 && dy > 1 && dy < 5)); };
                var inF = (x < 8 && y < 8) || (x > 16 && y < 8) || (x < 8 && y > 16);
                c.push(inF ? (fin(0, 0) || fin(18, 0) || fin(0, 18) ? 1 : 0) : ((x * 7 + y * 13 + x * y) % 3 === 0 ? 1 : 0)); }
            return JSON.stringify({ ok: true, n: n, cells: c });
        }
        var s = clone();
        if (method === "setConfig") {
            var p = JSON.parse(args[0]);
            if (p.closesAt && p.opensAt && p.closesAt <= p.opensAt) return JSON.stringify({ error: "closesAt must be after opensAt" });
            for (var k in p) s.session[k] = p[k];
            state = s; return JSON.stringify(s);
        }
        if (method === "createInvite") { s.inviteLink = "qaku://join?s=" + "a".repeat(64) + "&inv=9b1e7c0ffee15600d"; s.invites["9b1e7c0ffee15600d"] = "admin"; state = s; return JSON.stringify(s); }
        if (method === "revokeInvite") { delete s.invites[args[0]]; state = s; return JSON.stringify(s); }
        if (method === "addAdmin") { if (!/^0x[0-9a-fA-F]{40}$/.test(args[0])) return JSON.stringify({ error: "bad address" }); s.admins.push(args[0]); state = s; return JSON.stringify(s); }
        if (method === "removeAdmin") { s.admins = s.admins.filter(function (a) { return a !== args[0]; }); state = s; return JSON.stringify(s); }
        if (method === "createSessions") {
            var plan = JSON.parse(args[0]), rooms = [];
            for (var j = 0; j < plan.rooms.length; j++) {
                var r = plan.rooms[j], id = "n" + j;
                var su = "qaku://join?s=" + (String(j) + "b").repeat(32);
                rooms.push({ id: id, title: r.title, shareUri: su, inviteLink: plan.moderatorLinks ? su + "&inv=77" + j : "" });
                s.sessions.push({ id: id, title: r.title, current: false, open: true, opensAt: r.opensAt || 0, closesAt: r.closesAt || 0, questions: 0, role: "owner" });
            }
            state = s;
            return JSON.stringify({ ok: true, rooms: rooms });
        }
        if (method === "joinLinks") return JSON.stringify({ ok: true, joined: 2, failed: 1 });
        return JSON.stringify(state);
    }
    property var logos: QtObject {
        signal moduleEventReceived(string moduleName, string eventName, string data)
        function onModuleEvent(m, e) {}
        function callModule(m, meth, args) { return win.respond(meth, args); }
        function callModuleAsync(m, meth, args, cb, t) {
            var tm = Qt.createQmlObject('import QtQuick; Timer { interval: 60 }', win);
            tm.triggered.connect(function () { cb(win.respond(meth, args)); tm.destroy(); });
            tm.start();
        }
    }
    Loader { id: loader; anchors.fill: parent; source: Qt.resolvedUrl("../../module/Main.qml") }

    function walk(it, fn) { if (!it) return null; if (fn(it)) return it;
        var ch = it.children || []; for (var i = 0; i < ch.length; i++) { var r = walk(ch[i], fn); if (r) return r; } return null; }
    function shown(it) { for (var x = it; x; x = x.parent) if (x.visible === false) return false; return true; }
    function byText(t, nth) { var n = nth || 0; return walk(loader.item, function (x) { return x.text === t && shown(x) && (n-- === 0); }); }
    function click(t, nth) {
        var x = byText(t, nth); if (!x) { console.log("CLICK-MISS", t); return false; }
        if (x.enabled === false) { console.log("CLICK-DISABLED", t); return false; }
        if (typeof x.clicked === "function" && x.toString().indexOf("Text") < 0) { x.clicked(); return true; }
        var ma = walk(x, function (y) { return y.toString().indexOf("MouseArea") >= 0 && y !== x; });
        if (!ma) ma = walk(x.parent, function (y) { return y.toString().indexOf("MouseArea") >= 0; });
        if (!ma) { console.log("CLICK-NOMA", t); return false; }
        ma.clicked(null); return true;
    }
    function setState(fn) { var s = clone(); fn(s); state = s; loader.item._pushState(clone()); }

    // [name, action] - action runs, then the shot is taken ~700 ms later
    property int step: 0
    property var scenes: [
        ["owner-questions", function (v) { v.paneView = "questions"; }],
        ["owner-share", function (v) { click("Share"); }],
        ["settings", function (v) { click("Settings"); }],
        ["settings-error", function (v) { v.loadSettingsForm(); walk(loader.item, function (x) { return x.placeholderText === "HH:MM" && shown(x); }).text = "25:99"; click("Save"); }],
        ["settings-saved", function (v) {
            v.loadSettingsForm();
            // move the close time to 21:30 today
            var f = []; walk(loader.item, function (x) { if (x.placeholderText === "HH:MM" && shown(x)) f.push(x); return false; });
            f[1].text = "21:30";
            click("Save");
        }],
        ["team", function (v) { click("Team (2)"); click("Make link"); }],
        ["guest-scheduled", function (v) {
            setState(function (s) {
                s.role = "guest"; s.admins = [other]; s.owner = other; s.currentId = "s2";
                s.sessions.forEach(function (x) { x.current = x.id === "s2"; x.role = "guest"; });
                s.session = { title: "Keynote: Local-first by default", description: "Jana Nováková on building apps that work offline first.", enabled: true, opensAt: win.inTwoH, closesAt: win.inTwoH + 2700000 };
                s.questions = []; s.polls = [];
            });
            v.paneView = "questions";
        }],
        ["guest-ended", function (v) { setState(function (s) { s.session.opensAt = 0; s.session.closesAt = win.hourAgo; s.sessions[1].opensAt = 0; s.sessions[1].closesAt = win.hourAgo; s.questions = [{ id: "q9", author: win.third, content: "Will the slides be shared?", ts: Date.now() - 7200000, upvotes: 2, upvoters: [], answers: [] }]; }); }],
        ["plan-rows", function (v) {
            v.openPlan();
            v.setPlanRow(0, "title", "Opening keynote"); v.setPlanRow(0, "desc", "Jana Nováková");
            v.setPlanRow(1, "title", "Scaling local-first apps");
            v.addPlanRow(); v.setPlanRow(2, "title", "Panel: privacy by default"); v.setPlanRow(2, "desc", "Main stage");
        }],
        ["plan-paste", function (v) {
            click("Paste a list");
            walk(loader.item, function (x) { return x.toString().indexOf("TextArea") >= 0 && shown(x); }).text =
                "09:00-09:45 Opening keynote | Jana Nováková\n10:00-10:30 Scaling local-first apps\n10:45-11:30 Panel: privacy by default | Main stage\n12:00 Lunch";
        }],
        ["plan-paste-fixed", function (v) {
            walk(loader.item, function (x) { return x.toString().indexOf("TextArea") >= 0 && shown(x); }).text =
                "09:00-09:45 Opening keynote | Jana Nováková\n10:00-10:30 Scaling local-first apps\n10:45-11:30 Panel: privacy by default | Main stage";
            console.log("PLAN preview", JSON.stringify(v.planPreview));
            click("Create 3 Q&As");
        }],
        ["plan-results", function (v) { console.log("PLAN result", JSON.stringify(v.planResult), "mod links", JSON.stringify(v.planLinksText(true).split("\n").length)); }],
        ["join-several", function (v) {
            click("Done");
            v.joinOpen = true;
            walk(loader.item, function (x) { return x.toString().indexOf("TextArea") >= 0 && shown(x); }).text = "Opening keynote\nqaku://join?s=" + "c".repeat(64) + "\n\nPanel\nqaku://join?s=" + "d".repeat(64) + "\nbroken link";
            click("Join all");
        }]
    ]
    Timer {
        interval: 900; running: true; repeat: true
        property bool shoot: false
        onTriggered: {
            var v = loader.item;
            if (!shoot) {
                if (win.step >= win.scenes.length) {
                    console.log("CALLS", JSON.stringify(win.calls));
                    Qt.quit(); return;
                }
                win.scenes[win.step][1](v);
                shoot = true;
            } else {
                var name = (win.step + 1) + "-" + win.scenes[win.step][0];
                win.contentItem.grabToImage(function (r) { r.saveToFile(win.outDir + "/" + name + ".png"); });
                console.log("SHOT", name, "pane", v.paneView, "phase", v.phase, "toast", JSON.stringify(v.toastText), "settingsError", JSON.stringify(v.settingsError));
                win.step++; shoot = false;
            }
        }
    }
}

import QtQuick
import QtQuick.Controls
import QtQuick.Layouts

import Logos.Theme
import Logos.Controls

// QAKU pure-QML view - a multi-session Q&A app with a sidebar. It NEVER folds or
// merges: all logic is in qaku_core. It renders the core's snapshot() JSON, kept
// current by the core's stateChanged push plus a slow safety poll. EVERY module call
// is asynchronous (see call() below - house rule: no blocking calls in QML); mutations
// re-render from their own result (deferred) and then request a fresh snapshot.
//
// Layout mirrors the original qaku web app: a LEFT SIDEBAR (app header, a
// "+ New Q&A" button, a Join-by-secret affordance, a scrollable list of your
// sessions with a phase badge each, your name, a status line) + a MAIN PANE showing the
// selected session: header with its phase, then tabs Questions | Polls | Share and, for
// owner/admin, Settings (title, schedule, open/close) and Team (moderators, invite links).
// Dialogs: Plan a day (createSessions) and Join several (joinLinks).
//
// Styling: ONE token set (QAKU's dark + gold + teal palette, a fixed type and radius
// scale) and spacing from Logos.Theme; LogosText for text; one button / chip / badge /
// card component each (QkButton, QkChip, QkBadge, QkCard below).
Item {
    id: root
    anchors.fill: parent

    property string stateJson: "{}"
    property var st: ({})

    // Text input: a plain QtQuick TextField styled with QAKU's own tokens (declared further
    // down), because the Logos design systems bundled with different Basecamps differ in which
    // input controls exist. Only LogosText is used from Logos.Controls.
    component AppField: TextField {
        color: root.qkText
        placeholderTextColor: root.qkSubtle
        selectByMouse: true
        font.pixelSize: root.fsMd
        implicitHeight: root.ctlH
        leftPadding: 10
        rightPadding: 10
        verticalAlignment: TextInput.AlignVCenter
        background: Rectangle {
            radius: root.rSm
            color: root.qkBg
            border.color: parent.activeFocus ? root.qkGold : root.qkBorder
            border.width: 1
        }
    }
    // Off-screen helper for the Copy button (base QML has no Clipboard type).
    TextEdit { id: clip; visible: false }

    // ---- the ONE way this view talks to a module: ALWAYS async (house rule: no blocking
    // calls in QML, ever). A synchronous logos.callModule on the QML thread freezes the whole UI
    // for up to the 20 s IPC timeout whenever qaku_core is busy.
    //   - Newer Basecamp bridges expose callModuleAsync(module, method, args, cb, timeoutMs):
    //     cb receives ONE string (what callModule would return, or {"error":...} incl. timeout).
    //   - Older bridges (Basecamp 0.2.0) lack it: fall back to the sync callModule, but run it
    //     DEFERRED via Qt.callLater (never inside the caller's signal handler) and deliver the
    //     result through the same callback, so every caller is uniformly async.
    // cb is always invoked exactly once, with a string.
    readonly property int callTimeoutMs: 20000
    function hasAsyncBridge() {
        return typeof logos !== "undefined" && logos !== null && typeof logos.callModuleAsync === "function";
    }
    function _deliver(cb, raw) {
        if (!cb) return;
        try { cb(raw === undefined || raw === null ? "" : String(raw)); }
        catch (e) { console.warn("qaku view: callback error: " + e); }
    }
    function callModuleVia(module, method, args, cb) {
        var a = args || [];
        if (typeof logos === "undefined" || logos === null) {
            Qt.callLater(function () { root._deliver(cb, '{"error":"no logos bridge"}'); });
            return;
        }
        if (root.hasAsyncBridge()) {
            try {
                logos.callModuleAsync(module, method, a, function (res) { root._deliver(cb, res); }, root.callTimeoutMs);
            } catch (e) {
                var msg = JSON.stringify({ error: "callModuleAsync threw: " + e });
                Qt.callLater(function () { root._deliver(cb, msg); });
            }
            return;
        }
        // Fallback (old bridge): the only remaining synchronous callModule, deferred out of the
        // caller's handler so a delegate can never be destroyed mid-handler by the result.
        Qt.callLater(function () {
            var raw;
            try { raw = (typeof logos.callModule === "function") ? logos.callModule(module, method, a) : '{"error":"no callModule"}'; }
            catch (e) { raw = JSON.stringify({ error: "callModule threw: " + e }); }
            root._deliver(cb, raw);
        });
    }
    function call(method, args, cb) { root.callModuleVia("qaku_core", method, args, cb); }
    // Human-readable error from a failed call's raw payload (for the toast), or "".
    function errorOf(raw) {
        var s = String(raw || "").trim();
        for (var i = 0; i < 2 && s.charAt(0) === '"'; i++) { try { s = String(JSON.parse(s)).trim(); } catch (e) { break; } }
        if (s.charAt(0) !== "{") return "";
        try { var o = JSON.parse(s); return (o && o.error !== undefined) ? String(o.error) : ""; } catch (e2) { return ""; }
    }
    function asState(raw) {
        var s = String(raw || "").trim();
        for (var i = 0; i < 2 && s.charAt(0) === '"'; i++) { try { s = String(JSON.parse(s)).trim(); } catch (e) { return null; } }
        if (s.charAt(0) !== "{") return null;
        var o; try { o = JSON.parse(s); } catch (e) { return null; }
        return (o && o.error === undefined) ? o : null;
    }
    // Multi-instance guard: an empty state from a core that has not finished loading (status
    // still "Starting...", before onContextReady read the data dir) must not blank a populated
    // view. A READY core's empty state is real - e.g. deleteSession removed the last Q&A - and
    // is applied. A failed call / error never reaches here (asState returns null).
    function eventCountOf(o) { return (o && o.eventCount) ? o.eventCount : 0; }
    function sessionCountOf(o) { return (o && o.sessions) ? o.sessions.length : 0; }
    function coreReady(o) { return !!o && typeof o.status === "string" && o.status.length > 0 && o.status !== "Starting..."; }
    function apply(o) {
        if (!o) return;
        if (eventCountOf(o) === 0 && sessionCountOf(o) === 0 && !coreReady(o)
            && (eventCountOf(root.st) > 0 || sessionCountOf(root.st) > 0)) return;
        root.st = o; root.stateJson = JSON.stringify(o);
    }
    // Snapshot fetch: async, never overlapping. A request while one is in flight is coalesced
    // into ONE follow-up fetch after it returns. A watchdog frees the guard if a bridge ever
    // fails to call back (longer than the IPC timeout), so the poll can never wedge.
    property bool _snapInFlight: false
    property bool _snapAgain: false
    property double _snapStartedAt: 0
    function refresh() {
        if (root._snapInFlight && (Date.now() - root._snapStartedAt) < root.callTimeoutMs + 15000) {
            root._snapAgain = true;
            return;
        }
        root._snapInFlight = true; root._snapAgain = false; root._snapStartedAt = Date.now();
        root.call("snapshot", [], function (raw) {
            root._snapInFlight = false;
            // asState() returns null for a failed call / error / timeout -> nothing applied, so a
            // failure never blanks the view; apply() additionally refuses an empty state from a
            // core that isn't ready yet.
            root._pushState(root.asState(raw));
            if (root._snapAgain) { root._snapAgain = false; Qt.callLater(root.refresh); }
        });
    }

    // ---- share QR (qaku_core.shareQr() -> matrix; drawn on a Canvas) ----
    // The host `qr` core is unreachable from pure QML, so the encoder is vendored
    // into qaku_core; here we just paint the returned {n,cells} on a Canvas
    // (Canvas is plain QtQuick - always host-safe, unlike newer design controls).
    property var qrData: null
    property string lastQrSecret: ""
    function buildQr() {
        if (!root.secret) { root.qrData = null; root.lastQrSecret = ""; return; }
        var want = root.secret;
        root.call("shareQr", [], function (raw) {
            if (root.secret !== want) return;       // session switched meanwhile; a newer build runs
            try {
                var res = raw;
                for (var k = 0; k < 2 && typeof res === "string"; k++) res = JSON.parse(res);
                if (res && res.ok && res.n && res.cells && res.cells.length >= res.n * res.n) {
                    root.qrData = { n: res.n, cells: res.cells };
                    root.lastQrSecret = want;
                    try { qrCanvas.requestPaint(); } catch (e2) {}
                    return;
                }
            } catch (e) {}
            root.qrData = null;
        });
    }
    // Rebuild the QR whenever the current session's secret changes — but DEFER it
    // via Qt.callLater (shareQr itself is async via call(); callLater keeps it out of the
    // load / apply path entirely).
    onSecretChanged: if (root.secret !== root.lastQrSecret) Qt.callLater(root.buildQr)
    // ---- mutations: async, de-duplicated, result applied DEFERRED ----
    // `inflight` maps method -> count of calls in flight (reassigned so bindings like a button's
    // `enabled: !root.isBusy("addQuestion")` re-evaluate); `_inflightKeys` drops an identical
    // call (same method + args) while one is still running - a double-click can't double-submit.
    property var inflight: ({})
    property var _inflightKeys: ({})
    function isBusy(m) { return (root.inflight[m] || 0) > 0; }
    function _mark(m, key, delta) {
        var f = Object.assign({}, root.inflight);
        f[m] = Math.max(0, (f[m] || 0) + delta);
        if (f[m] === 0) delete f[m];
        root.inflight = f;
        var k = Object.assign({}, root._inflightKeys);
        if (delta > 0) k[key] = true; else delete k[key];
        root._inflightKeys = k;
    }
    // mutate(m, a, done): done(ok, errText) is called once. NEVER apply the result synchronously:
    // the caller is usually a delegate's onClicked, and reassigning root.st rebuilds the model and
    // destroys that delegate while its handler is on the stack ("Object destroyed while one of its
    // QML signal handlers is in progress" -> Aborted). The result goes through _pushState
    // (Qt.callLater), and a coalesced snapshot is requested after every mutation. Callbacks must
    // not touch delegate-scoped items (they may be gone by then) - only root-level state.
    // Returns false if an identical call was already in flight (dropped).
    function mutate(m, a, done) {
        var args = a || [];
        var key = m + "\u0001" + JSON.stringify(args);
        if (root._inflightKeys[key]) return false;
        root._mark(m, key, +1);
        root.call(m, args, function (raw) {
            root._mark(m, key, -1);
            var res = root.asState(raw);
            if (res) root._pushState(res);
            root.refresh();
            if (done) {
                try { done(!!res, res ? "" : root.errorOf(raw)); }
                catch (e) { console.warn("qaku view: mutate done error: " + e); }
            }
        });
        return true;
    }

    // Baseline: a slow safety poll (async, in-flight-guarded, coalesced) in case a stateChanged
    // push is dropped. The push (onModuleEventReceived below) is what keeps the view current.
    Timer {
        interval: 6000; running: true; repeat: true
        onTriggered: root.refresh()
    }
    Component.onCompleted: {
        if (typeof logos !== "undefined" && logos.onModuleEvent) logos.onModuleEvent("qaku_core", "stateChanged");
        root.refresh();
    }
    // Deferred, crash-safe state apply. _pendingState holds a PARSED state object (asState output),
    // applied on the next event-loop tick -- NEVER synchronously inside a signal handler (a click's
    // mutate, or a received-message push), where reassigning root.st would destroy the delegate whose
    // handler is still on the stack -> "Object destroyed ... handler in progress" -> Aborted.
    property var _pendingState: undefined
    function _applyPending() {
        if (root._pendingState === undefined) return;
        var o = root._pendingState; root._pendingState = undefined;
        root.apply(o);
    }
    // Every state source (push, poll, mutate result) routes through here: it takes an ALREADY-PARSED
    // object, stashes the latest, and coalesces a burst into one deferred apply. (0.1.23 bug: callers
    // stored a parsed object but _applyPending re-ran asState on it -> null -> the view never updated
    // and clicks "did nothing"; a click's object also clobbered a pushed update -> messages vanished.)
    function _pushState(o) { if (!o) return; root._pendingState = o; Qt.callLater(root._applyPending); }
    Connections {
        target: (typeof logos !== "undefined") ? logos : null
        ignoreUnknownSignals: true
        function onModuleEventReceived(module, event, data) {
            // Defer the apply OUT of this signal handler. Applying synchronously here rebuilds
            // the questions model mid-handler, which can destroy a question delegate while one of
            // ITS signal handlers is still running -> "Object destroyed while one of its QML signal
            // handlers is in progress" -> Aborted. A burst of received messages (each a stateChanged)
            // makes it reliable. Qt.callLater coalesces the burst into a single apply of the latest
            // snapshot on the next tick (same pattern as buildQr; see onSecretChanged above).
            if (module !== "qaku_core") return;
            var o = root.asState(data);
            if (o) root._pushState(o);
            else root.refresh();            // payload-less / unparsable push: fetch (coalesced, async)
        }
    }

    // ---- derived state (current session detail lives at the top level) ----
    readonly property var sessions: root.st.sessions ? root.st.sessions : []
    readonly property string currentId: root.st.currentId || ""
    readonly property bool hasSession: root.st.session !== undefined && root.st.session !== null
    readonly property bool sessionOpen: hasSession && root.st.session.enabled !== false
    readonly property string secret: root.st.secret || ""
    readonly property string shareUri: root.st.shareUri || (root.secret ? ("qaku://join?s=" + root.secret) : "")
    readonly property string fingerprint: root.st.fingerprint || ""
    readonly property string myAddress: root.st.address || root.st.deviceId || ""
    readonly property var questions: root.st.questions ? root.st.questions : []
    readonly property var polls: root.st.polls ? root.st.polls : []
    readonly property var admins: root.st.admins ? root.st.admins : []
    readonly property bool isAdmin: {
        if (root.st.role === "owner" || root.st.role === "admin") return true;
        if (!root.st.admins || !root.myAddress) return false;
        for (var i = 0; i < root.st.admins.length; i++) if (root.st.admins[i] === root.myAddress) return true;
        return false;
    }

    // ---- schedule (docs/adr/0002). Every device works the phase out from the signed settings and its
    // own clock - the same rule as qaku::sessionPhase. `now` ticks every 5 s (a plain Timer, no
    // animation): an ended Q&A stops taking questions and upvotes within seconds, not half a minute. ----
    property double now: Date.now()
    Timer { interval: 5000; running: true; repeat: true; onTriggered: root.now = Date.now() }
    function phaseOf(enabled, opensAt, closesAt) {
        if (enabled === false) return "closed";
        if (closesAt && root.now >= closesAt) return "ended";
        if (opensAt && root.now < opensAt) return "scheduled";
        return "open";
    }
    function sameDay(a, b) { return a.getFullYear() === b.getFullYear() && a.getMonth() === b.getMonth() && a.getDate() === b.getDate(); }
    function fmtWhen(ms) {
        if (!ms) return "";
        var d = new Date(ms);
        return root.sameDay(d, new Date(root.now)) ? Qt.formatTime(d, "HH:mm") : Qt.formatDateTime(d, "d MMM HH:mm");
    }
    function phaseLabel(ph, opensAt, closesAt) {
        if (ph === "scheduled") return "Starts " + root.fmtWhen(opensAt);
        if (ph === "ended") return "Ended";
        if (ph === "closed") return "Closed";
        return closesAt ? ("Open until " + root.fmtWhen(closesAt)) : "Open";
    }
    function phaseColor(ph) { return ph === "open" ? root.qkTeal : ph === "scheduled" ? root.qkGold : root.qkMuted; }
    readonly property string phase: root.hasSession
        ? root.phaseOf(root.st.session.enabled !== false, root.st.session.opensAt || 0, root.st.session.closesAt || 0) : "closed"
    // Guests ask only while it is open; owner and admins can always prepare questions.
    readonly property bool canAsk: root.phase === "open" || root.isAdmin
    readonly property string askBlockedText: root.phase === "scheduled" ? ("This Q&A opens at " + root.fmtWhen(root.st.session.opensAt) + ". Come back then.")
        : root.phase === "ended" ? "This Q&A has ended." : "Closed by the organiser."

    // ---- join/fetch state: we hold this Q&A's secret+topic (joined) but its state
    // hasn't arrived yet (no session.create folded in). Show a "fetching" indicator
    // instead of the generic empty state, so a join doesn't look like it did nothing.
    readonly property bool awaitingState: root.secret.length === 64 && !root.hasSession && root.st.currentFresh !== true
    property bool awaitTimedOut: false
    onAwaitingStateChanged: { root.awaitTimedOut = false; if (root.awaitingState) awaitTimer.restart(); else awaitTimer.stop(); }
    Timer { id: awaitTimer; interval: 25000; onTriggered: root.awaitTimedOut = true }

    // ---- design tokens: the ONE set the whole view uses. QAKU's own palette (the mobile app's
    // dark + gold + teal) plus a fixed type / radius scale, so the view looks the same on every
    // Basecamp (their bundled design systems differ in which Theme tokens exist). Spacing comes
    // from Theme.spacing (tiny..xxlarge exist in every version). ----
    readonly property color qkBg: "#141415"
    readonly property color qkSurface: "#1a1a1d"
    readonly property color qkSurface2: "#26262b"
    readonly property color qkBorder: "#303035"
    readonly property color qkGold: "#ffc533"
    readonly property color qkTeal: "#50b986"
    readonly property color qkText: "#ffffff"
    readonly property color qkMuted: "#9f9fab"
    readonly property color qkSubtle: "#6e6e7a"
    readonly property color qkDanger: "#ef5d5d"
    readonly property color qkGoldSoft: Qt.rgba(1, 0.773, 0.2, 0.12)
    readonly property color qkTealSoft: Qt.rgba(0.314, 0.725, 0.525, 0.14)
    readonly property int fsXs: 11
    readonly property int fsSm: 12
    readonly property int fsMd: 14
    readonly property int fsLg: 16
    readonly property int fsXl: 22
    readonly property int rSm: 6
    readonly property int rMd: 10
    readonly property int ctlH: 36

    // ---- building blocks (one button style with variants, one card, one chip, one badge) ----
    component QkText: LogosText { textFormat: Text.PlainText; color: root.qkText; font.pixelSize: root.fsMd }
    component QkLabel: LogosText { textFormat: Text.PlainText; color: root.qkSubtle; font.pixelSize: root.fsXs; font.weight: Font.DemiBold; font.letterSpacing: 0.8 }
    // kind: "primary" (gold) | "secondary" (outlined) | "ghost" (text only) | "danger"
    component QkButton: Rectangle {
        id: btn
        property string text: ""
        property string kind: "secondary"
        property bool compact: false
        property color textColor: kind === "primary" ? root.qkBg : kind === "danger" ? "#ffffff" : kind === "ghost" ? root.qkTeal : root.qkText
        signal clicked()
        implicitHeight: compact ? 28 : root.ctlH
        implicitWidth: btnLbl.implicitWidth + (compact ? 20 : 28)
        radius: root.rSm
        opacity: enabled ? 1 : 0.4
        color: kind === "primary" ? (btnMa.containsMouse ? Qt.lighter(root.qkGold, 1.08) : root.qkGold)
             : kind === "danger" ? (btnMa.containsMouse ? Qt.lighter(root.qkDanger, 1.1) : root.qkDanger)
             : kind === "ghost" ? (btnMa.containsMouse ? root.qkSurface2 : "transparent")
             : (btnMa.containsMouse ? root.qkSurface2 : root.qkSurface)
        border.width: kind === "secondary" ? 1 : 0
        border.color: btnMa.containsMouse ? "#45454c" : root.qkBorder
        LogosText {
            id: btnLbl
            anchors.centerIn: parent
            textFormat: Text.PlainText
            text: btn.text
            color: btn.textColor
            font.pixelSize: btn.compact ? root.fsSm : root.fsMd
            font.weight: Font.DemiBold
        }
        MouseArea { id: btnMa; anchors.fill: parent; hoverEnabled: true; enabled: btn.enabled
            cursorShape: Qt.PointingHandCursor; onClicked: btn.clicked() }
    }
    component QkChip: Rectangle {
        id: chip
        property string text: ""
        property bool selected: false
        signal clicked()
        implicitHeight: 28
        implicitWidth: chipLbl.implicitWidth + 24
        radius: 14
        color: selected ? root.qkGoldSoft : (chipMa.containsMouse ? root.qkSurface2 : "transparent")
        border.width: 1
        border.color: selected ? root.qkGold : root.qkBorder
        LogosText { id: chipLbl; anchors.centerIn: parent; textFormat: Text.PlainText; text: chip.text
            color: chip.selected ? root.qkGold : root.qkMuted; font.pixelSize: root.fsSm; font.weight: Font.Medium }
        MouseArea { id: chipMa; anchors.fill: parent; hoverEnabled: true; cursorShape: Qt.PointingHandCursor; onClicked: chip.clicked() }
    }
    component QkBadge: Rectangle {
        id: badge
        property string text: ""
        property color tone: root.qkMuted
        implicitHeight: 20
        implicitWidth: badgeLbl.implicitWidth + 14
        radius: 10
        color: Qt.rgba(tone.r, tone.g, tone.b, 0.14)
        LogosText { id: badgeLbl; anchors.centerIn: parent; textFormat: Text.PlainText; text: badge.text
            color: badge.tone; font.pixelSize: root.fsXs; font.weight: Font.DemiBold }
    }
    component QkCard: Rectangle {
        id: card
        default property alias content: cardCol.data
        property int pad: Theme.spacing.large
        property int gap: Theme.spacing.medium
        radius: root.rMd
        color: root.qkSurface
        border.width: 1
        border.color: root.qkBorder
        implicitHeight: cardCol.implicitHeight + 2 * pad
        ColumnLayout {
            id: cardCol
            anchors.left: parent.left; anchors.right: parent.right; anchors.top: parent.top
            anchors.margins: card.pad
            spacing: card.gap
        }
    }
    component QkLink: LogosText {
        id: link
        signal clicked()
        textFormat: Text.PlainText
        color: linkMa.containsMouse ? Qt.lighter(root.qkTeal, 1.2) : root.qkTeal
        font.pixelSize: root.fsSm
        font.weight: Font.Medium
        MouseArea { id: linkMa; anchors.fill: parent; hoverEnabled: true; cursorShape: Qt.PointingHandCursor; onClicked: link.clicked() }
    }
    component QkAvatar: Rectangle {
        property string addr: ""
        property int size: 22
        implicitWidth: size; implicitHeight: size; radius: size / 2
        color: Qt.hsla(root.hueFor(addr) / 360, 0.45, 0.32, 1)
        LogosText { anchors.centerIn: parent; textFormat: Text.PlainText
            text: { var n = root.nameOf(parent.addr); return n.length > 0 && n.charAt(0) !== "0" ? n.charAt(0).toUpperCase() : (parent.addr.length > 2 ? parent.addr.charAt(2).toUpperCase() : "?"); }
            color: root.qkText; font.pixelSize: Math.round(parent.size * 0.45); font.weight: Font.Bold }
    }
    component QkArea: ScrollView {
        property alias text: areaTa.text
        property alias placeholderText: areaTa.placeholderText
        implicitHeight: 120
        clip: true
        background: Rectangle { radius: root.rSm; color: root.qkBg; border.width: 1; border.color: areaTa.activeFocus ? root.qkGold : root.qkBorder }
        TextArea {
            id: areaTa
            color: root.qkText
            placeholderTextColor: root.qkSubtle
            font.pixelSize: root.fsMd
            font.family: "monospace"
            wrapMode: TextEdit.Wrap
            selectByMouse: true
            background: null
        }
    }

    function copyText(t, msg) { clip.text = t; clip.selectAll(); clip.copy(); root.toast(msg || "Copied", "ok"); }
    function shortAddr(a) { return (a && a.length > 12) ? (a.substring(0, 6) + "…" + a.substring(a.length - 4)) : (a || ""); }
    // display name (from profile.set fold) if the author set one, else their short address
    function nameOf(a) { var n = root.st.names ? root.st.names[a] : ""; return (n && n.length > 0) ? n : root.shortAddr(a); }
    function hueFor(a) { var h = 0; a = a || ""; for (var i = 2; i < Math.min(a.length, 10); i++) h = (h * 31 + a.charCodeAt(i)) % 360; return h; }
    function timeAgo(ts) {
        if (!ts) return "";
        var mins = Math.floor((Date.now() - ts) / 60000);
        if (mins < 1) return "just now";
        if (mins < 60) return mins + "m";
        var hrs = Math.floor(mins / 60);
        if (hrs < 24) return hrs + "h";
        var days = Math.floor(hrs / 24);
        if (days < 7) return days + "d";
        return Qt.formatDate(new Date(ts), "d MMM");
    }
    function upvotedByMe(x) { var u = (x && x.upvoters) ? x.upvoters : []; return root.myAddress !== "" && u.indexOf(root.myAddress) >= 0; }

    // ---- sort / filter / hidden (OG qaku parity) ----
    property string sortBy: "top"      // top | new | old
    property string filterBy: "all"    // all | unanswered | answered
    property bool showMore: false      // sidebar: identity, overlay, diagnostics
    property bool hiddenOpen: false
    readonly property int onStreamCount: {
        var n = 0, qs = root.st.questions || [];
        for (var i = 0; i < qs.length; i++) if (qs[i].onStream && !qs[i].moderated) n++;
        return n;
    }
    readonly property bool overlayOn: (root.st.overlay && root.st.overlay.enabled) ? true : false
    readonly property string overlayErr: (root.st.overlay && root.st.overlay.error) ? String(root.st.overlay.error) : ""

    function answeredOf(q) { return (q.answers && q.answers.length > 0) || (q.acceptedAnswerId ? true : false); }
    readonly property var visibleQuestions: {
        var qs = root.questions.filter(function (x) { return !x.moderated; });
        if (root.filterBy === "unanswered") qs = qs.filter(function (x) { return !root.answeredOf(x); });
        else if (root.filterBy === "answered") qs = qs.filter(function (x) { return root.answeredOf(x); });
        qs = qs.slice();
        if (root.sortBy === "new") qs.sort(function (a, b) { return b.ts - a.ts; });
        else if (root.sortBy === "old") qs.sort(function (a, b) { return a.ts - b.ts; });
        else qs.sort(function (a, b) { return (b.upvotes || 0) - (a.upvotes || 0) || a.ts - b.ts; });
        return qs;
    }
    readonly property var hiddenQuestions: root.questions.filter(function (x) { return x.moderated; })

    // ---- toast (errors in red, confirmations in teal) ----
    property string toastText: ""
    property string toastKind: "error"
    Timer { id: toastTimer; interval: 3200; onTriggered: root.toastText = "" }
    function toast(t, kind) { root.toastText = t; root.toastKind = kind || "error"; toastTimer.restart(); }
    function act(m, a, err, onOk) {
        root.mutate(m, a, function (ok, detail) {
            if (ok) { if (onOk) onOk(); }
            else root.toast((err || "Action failed - check qaku_core") + (detail ? (" (" + detail + ")") : ""));
        });
    }
    // ---- delete a Q&A (local removal via qaku_core.deleteSession) or a poll (deletePoll, synced),
    // gated by ONE shared confirm overlay; confirmDeleteKind picks which ("session" | "poll") ----
    property string confirmDeleteId: ""
    property string confirmDeleteTitle: ""
    property string confirmDeleteKind: "session"
    function askDelete(id, title) { root.confirmDeleteKind = "session"; root.confirmDeleteId = id || ""; root.confirmDeleteTitle = title || "Untitled Q&A"; }
    function askDeletePoll(id, title) { root.confirmDeleteKind = "poll"; root.confirmDeleteId = id || ""; root.confirmDeleteTitle = title || "Untitled poll"; }
    function doDelete() {
        var id = root.confirmDeleteId; root.confirmDeleteId = "";
        if (id.length === 0) return;
        if (root.confirmDeleteKind === "poll")
            root.act("deletePoll", [id], "Could not delete poll", function () { root.toast("Poll deleted", "ok"); });
        else
            root.act("deleteSession", [id], "Could not delete Q&A", function () { root.toast("Q&A deleted", "ok"); });
    }

    // ---- polls (qaku_core createPoll / setPollActive / deletePoll / votePoll) ----
    property string paneView: "questions"      // main-pane tab: questions | polls | share | settings | team
    readonly property bool canManagePolls: root.isAdmin
    // newest first; the core's order is fold order
    readonly property var sortedPolls: root.polls.slice().sort(function (a, b) { return (b.ts || 0) - (a.ts || 0); })
    function hasVoted(p) { return !!p && p.myVote !== undefined && p.myVote !== null && p.myVote !== ""; }
    // Visibility rule: counts are shown if results are public, you voted, the poll is closed, or
    // you run the session. Otherwise vote buttons only (+ "Results after you vote"). Counts only -
    // the snapshot never says who voted.
    function pollShowsResults(p) { return !!p && (p.results === "always" || root.hasVoted(p) || !p.active || root.canManagePolls); }
    function pollCount(p, oid) { return (p && p.tally && p.tally[oid] !== undefined) ? (Number(p.tally[oid]) || 0) : 0; }
    function pollMax(p) {
        var m = 0, os = (p && p.options) ? p.options : [];
        for (var i = 0; i < os.length; i++) m = Math.max(m, root.pollCount(p, os[i].id));
        return m;
    }
    function pollOptionTitle(p, oid) {
        var os = (p && p.options) ? p.options : [];
        for (var i = 0; i < os.length; i++) if (os[i].id === oid) return os[i].title;
        return "";
    }
    // New-poll form. The options live in a root-level ListModel; pollOptsRev bumps on every edit so
    // the validation binding re-evaluates (ListModel.setProperty does not notify JS bindings).
    property bool pollFormOpen: false
    property bool pollFormActive: true
    property string pollFormResults: "always"   // always | afterVote
    property int pollOptsRev: 0
    ListModel { id: pollOpts; ListElement { label: "" } ListElement { label: "" } }
    function pollOptionTexts() {
        var out = [];
        for (var i = 0; i < pollOpts.count; i++) { var t = String(pollOpts.get(i).label || "").trim(); if (t.length > 0) out.push(t); }
        return out;
    }
    readonly property string pollFormProblem: {
        void root.pollOptsRev;
        if (pollQuestionField.text.trim().length === 0) return "Enter a question";
        var opts = root.pollOptionTexts();
        if (opts.length < 2) return "Add at least 2 options";
        for (var i = 0; i < opts.length; i++)
            if (opts.indexOf(opts[i]) !== i) return "Options must be different (\"" + opts[i] + "\" is repeated)";
        return "";
    }
    function addPollOpt() { pollOpts.append({ label: "" }); root.pollOptsRev++; }
    function setPollOpt(i, t) { if (i >= 0 && i < pollOpts.count) { pollOpts.setProperty(i, "label", t); root.pollOptsRev++; } }
    function removePollOpt(i) { if (i >= 0 && i < pollOpts.count && pollOpts.count > 2) { pollOpts.remove(i); root.pollOptsRev++; } }
    function resetPollForm() {
        pollTitleField.text = ""; pollQuestionField.text = "";
        pollOpts.clear(); pollOpts.append({ label: "" }); pollOpts.append({ label: "" });
        root.pollFormActive = true; root.pollFormResults = "always"; root.pollOptsRev++;
    }
    function submitPoll() {
        if (root.pollFormProblem !== "") { root.toast(root.pollFormProblem); return; }
        var settings = { results: root.pollFormResults };
        var t = pollTitleField.text.trim();
        if (t.length > 0) settings.title = t;
        root.mutate("createPoll",
                    [pollQuestionField.text.trim(), JSON.stringify(root.pollOptionTexts()),
                     root.pollFormActive ? "true" : "false", JSON.stringify(settings)],
                    function (ok, detail) {
                        if (ok) { root.resetPollForm(); root.pollFormOpen = false; root.toast("Poll created", "ok"); }
                        else root.toast("Could not create poll" + (detail ? (" (" + detail + ")") : ""));
                    });
    }

    // ---- local date/time <-> ms (the schedule is stored as ms since 1970; people type local time) ----
    function pad2(n) { return (n < 10 ? "0" : "") + n; }
    function dateStr(ms) { if (!ms) return ""; var d = new Date(ms); return d.getFullYear() + "-" + root.pad2(d.getMonth() + 1) + "-" + root.pad2(d.getDate()); }
    function timeStr(ms) { if (!ms) return ""; var d = new Date(ms); return root.pad2(d.getHours()) + ":" + root.pad2(d.getMinutes()); }
    // -> ms, 0 when both are empty, -1 when not a valid date/time.
    function parseWhen(dateText, timeText) {
        var ds = String(dateText || "").trim(), ts = String(timeText || "").trim();
        if (ds === "" && ts === "") return 0;
        var dm = /^(\d{4})-(\d{1,2})-(\d{1,2})$/.exec(ds);
        var tm = /^(\d{1,2})[:.](\d{2})$/.exec(ts);
        if (!dm || !tm) return -1;
        var h = parseInt(tm[1], 10), mi = parseInt(tm[2], 10);
        if (h > 23 || mi > 59) return -1;
        var d = new Date(parseInt(dm[1], 10), parseInt(dm[2], 10) - 1, parseInt(dm[3], 10), h, mi, 0, 0);
        if (d.getMonth() !== parseInt(dm[2], 10) - 1) return -1;   // 2026-02-31
        return d.getTime();
    }

    // ---- room settings (owner/admin): one setConfig per save; errors stay next to the form ----
    property string settingsError: ""
    function loadSettingsForm() {
        if (!root.hasSession) return;
        var s = root.st.session;
        setTitleField.text = s.title || "";
        setDescField.text = s.description || "";
        opensDate.text = root.dateStr(s.opensAt || 0); opensTime.text = root.timeStr(s.opensAt || 0);
        closesDate.text = root.dateStr(s.closesAt || 0); closesTime.text = root.timeStr(s.closesAt || 0);
        root.settingsError = "";
    }
    onPaneViewChanged: if (root.paneView === "settings") root.loadSettingsForm()
    onCurrentIdChanged: {
        root.inviteShownFor = "";
        if (root.paneView === "settings") Qt.callLater(root.loadSettingsForm);
        if (!root.isAdmin && (root.paneView === "settings" || root.paneView === "team")) root.paneView = "questions";
    }
    function sendConfig(patch, okText) {
        root.settingsError = "";
        root.mutate("setConfig", [JSON.stringify(patch)], function (ok, detail) {
            if (ok) root.toast(okText || "Saved", "ok");
            else root.settingsError = detail || "Could not save";
        });
    }
    function saveSettings() {
        var s = root.st.session || {};
        var patch = {};
        var t = setTitleField.text.trim(), d = setDescField.text.trim();
        if (t.length === 0) { root.settingsError = "A Q&A needs a title"; return; }
        if (t !== (s.title || "")) patch.title = t;
        if (d !== (s.description || "")) patch.description = d;
        var o = root.parseWhen(opensDate.text, opensTime.text), c = root.parseWhen(closesDate.text, closesTime.text);
        if (o < 0) { root.settingsError = "Opens: use a date like 2026-12-04 and a time like 14:30"; return; }
        if (c < 0) { root.settingsError = "Closes: use a date like 2026-12-04 and a time like 15:15"; return; }
        if (o > 0 && c > 0 && c <= o) { root.settingsError = "It has to close after it opens"; return; }
        // the form shows minutes: a time that still reads the same is not a change
        var sameMin = function (a, b) { return Math.floor(a / 60000) === Math.floor(b / 60000); };
        if (!sameMin(o, s.opensAt || 0)) patch.opensAt = o;
        if (!sameMin(c, s.closesAt || 0)) patch.closesAt = c;
        if (Object.keys(patch).length === 0) { root.settingsError = "Nothing changed"; return; }
        root.sendConfig(patch, "Settings saved");
    }
    function openNow() {
        var s = root.st.session || {};
        var patch = { enabled: true, opensAt: 0 };
        if (s.closesAt && s.closesAt <= Date.now()) patch.closesAt = 0;
        root.sendConfig(patch, "The Q&A is open");
    }

    // ---- team: the invite link is shown once, for the Q&A it was made in ----
    property string inviteShownFor: ""
    readonly property var pendingInvites: root.st.invites ? Object.keys(root.st.invites) : []

    // ---- plan a day: rows or a pasted table -> createSessions(planJson) ----
    property bool planOpen: false
    property string planMode: "rows"      // rows | paste
    property bool planModLinks: true
    property bool planModeration: false
    property var planResult: null         // {rooms:[{id,title,shareUri,inviteLink}]}
    property string planError: ""
    property bool planBusy: false
    property int planRev: 0
    ListModel { id: planRows }
    function openPlan() {
        root.planResult = null; root.planError = ""; root.planMode = "rows";
        planDay.text = root.dateStr(Date.now() + 86400000);
        planRows.clear();
        planRows.append({ title: "", desc: "", start: "09:00", end: "09:45" });
        planRows.append({ title: "", desc: "", start: "10:00", end: "10:45" });
        root.planRev++;
        root.planOpen = true;
    }
    function addPlanRow() {
        var last = planRows.count > 0 ? planRows.get(planRows.count - 1) : null;
        var start = "09:00", end = "09:45";
        if (last && /^\d{1,2}[:.]\d{2}$/.test(String(last.end))) {
            var p = String(last.end).split(/[:.]/), m = parseInt(p[0], 10) * 60 + parseInt(p[1], 10) + 15;
            var e = m + 45;
            if (e < 24 * 60) { start = root.pad2(Math.floor(m / 60)) + ":" + root.pad2(m % 60); end = root.pad2(Math.floor(e / 60)) + ":" + root.pad2(e % 60); }
        }
        planRows.append({ title: "", desc: "", start: start, end: end }); root.planRev++;
    }
    function setPlanRow(i, k, v) { if (i >= 0 && i < planRows.count) { planRows.setProperty(i, k, v); root.planRev++; } }
    function removePlanRow(i) { if (i >= 0 && i < planRows.count && planRows.count > 1) { planRows.remove(i); root.planRev++; } }
    // One room per line: "14:00-14:45 Title | optional description". A line without times is a room
    // with no schedule.
    function parsePasted(text) {
        var out = [], lines = String(text || "").split("\n");
        for (var i = 0; i < lines.length; i++) {
            var l = lines[i].trim();
            if (l.length === 0) continue;
            var m = /^(\d{1,2}[:.]\d{2})\s*[-–]\s*(\d{1,2}[:.]\d{2})\s+(.+)$/.exec(l);
            var start = "", end = "", rest = l;
            if (m) { start = m[1]; end = m[2]; rest = m[3]; }
            else if (/^\d{1,2}[:.]\d{2}\b/.test(l)) { out.push({ title: "", bad: true, line: i + 1 }); continue; }
            var bar = rest.indexOf("|");
            out.push({ title: (bar >= 0 ? rest.substring(0, bar) : rest).trim(), desc: bar >= 0 ? rest.substring(bar + 1).trim() : "", start: start, end: end, line: i + 1 });
        }
        return out;
    }
    // -> {rooms:[...]} or {error:"..."}
    function planRooms() {
        void root.planRev;
        var src = [];
        if (root.planMode === "paste") src = root.parsePasted(planPaste.text);
        else for (var i = 0; i < planRows.count; i++) { var r = planRows.get(i); src.push({ title: String(r.title || "").trim(), desc: String(r.desc || "").trim(), start: r.start, end: r.end, line: i + 1 }); }
        var rooms = [];
        for (var j = 0; j < src.length; j++) {
            var x = src[j];
            if (x.bad) return { error: "Line " + x.line + ": write start-end, like 12:00-12:45 Title" };
            if (x.title.length === 0) { if (root.planMode === "rows" && !x.desc) continue; return { error: "Row " + x.line + ": give it a title" }; }
            var o = String(x.start || "").trim() ? root.parseWhen(planDay.text, x.start) : 0;
            var c = String(x.end || "").trim() ? root.parseWhen(planDay.text, x.end) : 0;
            if (o < 0 || c < 0) return { error: (root.parseWhen(planDay.text, "00:00") < 0 ? "The day: use a date like 2026-12-04" : ("Row " + x.line + ": times look like 14:30")) };
            if (o > 0 && c > 0 && c <= o) return { error: "Row " + x.line + ": it has to end after it starts" };
            var room = { title: x.title, description: x.desc };
            if (o > 0) room.opensAt = o;
            if (c > 0) room.closesAt = c;
            rooms.push(room);
        }
        if (rooms.length === 0) return { error: "Add at least one room" };
        return { rooms: rooms };
    }
    readonly property var planPreview: { void root.planRev; void planPaste.text; void planDay.text; void root.planMode; return root.planRooms(); }
    function submitPlan() {
        var p = root.planRooms();
        if (p.error) { root.planError = p.error; return; }
        root.planError = ""; root.planBusy = true;
        // createSessions returns {ok, rooms}, not a snapshot: call() directly, then refresh.
        root.call("createSessions", [JSON.stringify({ rooms: p.rooms, moderatorLinks: root.planModLinks, moderationEnabled: root.planModeration })], function (raw) {
            root.planBusy = false;
            var err = root.errorOf(raw);
            var res = null;
            try { res = JSON.parse(String(raw)); if (typeof res === "string") res = JSON.parse(res); } catch (e) { res = null; }
            if (err || !res || !res.rooms) { root.planError = err || "Could not create the rooms"; return; }
            root.planResult = res;
            root.refresh();
        });
    }
    function planLinksText(moderator) {
        var rs = root.planResult && root.planResult.rooms ? root.planResult.rooms : [], out = [];
        for (var i = 0; i < rs.length; i++) {
            var l = moderator ? rs[i].inviteLink : rs[i].shareUri;
            if (l) out.push(rs[i].title + "\n" + l);
        }
        return out.join("\n\n");
    }

    // ---- join several (a moderator or a hub taking a whole day): joinLinks(text) ----
    property bool joinOpen: false
    property bool joinBusy: false
    property string joinResult: ""
    function submitJoinMany() {
        root.joinBusy = true; root.joinResult = "";
        root.call("joinLinks", [joinMany.text], function (raw) {
            root.joinBusy = false;
            var err = root.errorOf(raw);
            if (err) { root.joinResult = err; return; }
            var r = null; try { r = JSON.parse(String(raw)); if (typeof r === "string") r = JSON.parse(r); } catch (e) {}
            if (!r) { root.joinResult = "No answer from qaku_core"; return; }
            root.refresh();
            if (r.joined > 0 && !r.failed) { root.joinOpen = false; joinMany.text = ""; root.toast("Joined " + r.joined + (r.joined === 1 ? " Q&A" : " Q&As"), "ok"); }
            else root.joinResult = "Joined " + (r.joined || 0) + ", " + (r.failed || 0) + " link(s) didn't work";
        });
    }

    // sidebar UI toggles
    property bool creating: false
    property bool joining: false

    Rectangle { anchors.fill: parent; color: root.qkBg }

    RowLayout {
        anchors.fill: parent
        spacing: 0

        // =================================================================
        // ============================ SIDEBAR ============================
        // =================================================================
        Rectangle {
            Layout.preferredWidth: 288
            Layout.minimumWidth: 288
            Layout.fillHeight: true
            color: root.qkSurface
            Rectangle { anchors.right: parent.right; width: 1; height: parent.height; color: root.qkBorder }

            ColumnLayout {
                anchors.fill: parent
                anchors.margins: Theme.spacing.large
                spacing: Theme.spacing.medium

                // ---- app header ----
                RowLayout {
                    Layout.fillWidth: true
                    spacing: Theme.spacing.medium
                    Image {
                        source: "icon.png"          // bundled sibling of Main.qml in the .lgx
                        sourceSize.width: 36; sourceSize.height: 36
                        Layout.preferredWidth: 36; Layout.preferredHeight: 36
                        fillMode: Image.PreserveAspectFit
                        smooth: true
                    }
                    ColumnLayout {
                        Layout.fillWidth: true
                        spacing: 0
                        QkText { text: "QAKU"; color: root.qkGold; font.pixelSize: root.fsLg; font.weight: Font.Bold; font.letterSpacing: 1.5 }
                        QkText { text: "Local-first Q&A on Logos"; color: root.qkMuted; font.pixelSize: root.fsSm }
                    }
                }

                // ---- actions ----
                QkButton {
                    Layout.fillWidth: true
                    kind: root.creating ? "secondary" : "primary"
                    text: root.creating ? "Cancel" : "+  New Q&A"
                    onClicked: { root.creating = !root.creating; root.joining = false; }
                }
                ColumnLayout {
                    visible: root.creating
                    Layout.fillWidth: true
                    spacing: Theme.spacing.small
                    AppField { id: newTitle; Layout.fillWidth: true; placeholderText: "Title (e.g. Town Hall)" }
                    AppField { id: newDesc; Layout.fillWidth: true; placeholderText: "Short description (optional)" }
                    QkButton {
                        Layout.fillWidth: true
                        kind: "primary"
                        text: "Create"
                        enabled: newTitle.text.trim().length > 0 && !root.isBusy("createSession")
                        onClicked: {
                            root.act("createSession", [newTitle.text.trim(), newDesc.text.trim()], "Could not create the Q&A");
                            newTitle.text = ""; newDesc.text = ""; root.creating = false;
                        }
                    }
                }
                RowLayout {
                    Layout.fillWidth: true
                    spacing: Theme.spacing.small
                    QkButton { Layout.fillWidth: true; text: "Plan a day"; onClicked: { root.creating = false; root.joining = false; root.openPlan(); } }
                    QkButton { Layout.fillWidth: true; text: root.joining ? "Cancel" : "Join"; onClicked: { root.joining = !root.joining; root.creating = false; } }
                }
                ColumnLayout {
                    visible: root.joining
                    Layout.fillWidth: true
                    spacing: Theme.spacing.small
                    AppField { id: joinSecret; Layout.fillWidth: true; placeholderText: "qaku://join link or secret" }
                    QkButton {
                        Layout.fillWidth: true
                        kind: "primary"
                        text: root.isBusy("joinSession") ? "Joining…" : "Join"
                        enabled: joinSecret.text.trim().length >= 64 && !root.isBusy("joinSession")
                        onClicked: root.act("joinSession", [joinSecret.text.trim()],
                                            "Could not join - paste a qaku://join link or the 64-character secret",
                                            function () { joinSecret.text = ""; root.joining = false; })
                    }
                    QkLink { text: "Several links? Paste them all at once"; onClicked: { root.joining = false; root.joinResult = ""; root.joinOpen = true; } }
                }

                // ---- Your Q&As ----
                RowLayout {
                    Layout.fillWidth: true
                    Layout.topMargin: Theme.spacing.small
                    QkLabel { text: "YOUR Q&AS"; Layout.fillWidth: true }
                    QkLabel { text: root.sessions.length > 0 ? String(root.sessions.length) : "" }
                }

                ListView {
                    id: sessionList
                    Layout.fillWidth: true
                    Layout.fillHeight: true
                    clip: true
                    spacing: 2
                    model: root.sessions

                    QkText {
                        anchors.centerIn: parent
                        width: parent.width - 2 * Theme.spacing.small
                        visible: sessionList.count === 0
                        text: "No Q&As yet.\nCreate one, plan a day, or join with a link."
                        horizontalAlignment: Text.AlignHCenter
                        wrapMode: Text.WordWrap
                        color: root.qkSubtle
                        font.pixelSize: root.fsSm
                    }

                    delegate: Rectangle {
                        id: sItem
                        readonly property string ph: root.phaseOf(modelData.open !== false, modelData.opensAt || 0, modelData.closesAt || 0)
                        width: sessionList.width
                        radius: root.rSm
                        implicitHeight: itemCol.implicitHeight + 2 * Theme.spacing.small + 2
                        color: modelData.current ? root.qkSurface2 : (itemMa.containsMouse ? "#202024" : "transparent")

                        Rectangle {   // selection marker
                            visible: !!modelData.current
                            anchors.left: parent.left; anchors.verticalCenter: parent.verticalCenter
                            width: 3; height: parent.height - 12; radius: 2
                            color: root.qkGold
                        }
                        MouseArea {
                            id: itemMa
                            anchors.fill: parent
                            hoverEnabled: true
                            cursorShape: Qt.PointingHandCursor
                            onClicked: root.act("switchSession", [modelData.id], "Could not switch Q&A")
                        }
                        ColumnLayout {
                            id: itemCol
                            anchors.left: parent.left; anchors.right: parent.right
                            anchors.verticalCenter: parent.verticalCenter
                            anchors.leftMargin: Theme.spacing.medium; anchors.rightMargin: Theme.spacing.small
                            spacing: 3
                            RowLayout {
                                Layout.fillWidth: true
                                spacing: Theme.spacing.small
                                QkText {
                                    Layout.fillWidth: true
                                    text: modelData.title || "Untitled Q&A"
                                    elide: Text.ElideRight
                                    color: modelData.current ? root.qkText : "#d6d6dc"
                                    font.weight: modelData.current ? Font.DemiBold : Font.Normal
                                }
                                // Delete this Q&A (local). Only on hover / for the selected one, to keep the list calm.
                                Rectangle {
                                    visible: itemMa.containsMouse || delMa.containsMouse || !!modelData.current
                                    Layout.preferredWidth: 20; Layout.preferredHeight: 20
                                    radius: 10
                                    color: delMa.containsMouse ? Qt.rgba(0.94, 0.36, 0.36, 0.18) : "transparent"
                                    QkText { anchors.centerIn: parent; text: "×"; color: delMa.containsMouse ? root.qkDanger : root.qkSubtle; font.pixelSize: root.fsLg }
                                    MouseArea {
                                        id: delMa; anchors.fill: parent; hoverEnabled: true
                                        cursorShape: Qt.PointingHandCursor
                                        onClicked: root.askDelete(modelData.id, modelData.title)
                                    }
                                }
                            }
                            RowLayout {
                                Layout.fillWidth: true
                                spacing: Theme.spacing.small
                                Rectangle { implicitWidth: 6; implicitHeight: 6; radius: 3; color: root.phaseColor(sItem.ph) }
                                QkText {
                                    text: root.phaseLabel(sItem.ph, modelData.opensAt || 0, modelData.closesAt || 0)
                                    color: root.phaseColor(sItem.ph)
                                    font.pixelSize: root.fsXs
                                }
                                QkText {
                                    Layout.fillWidth: true
                                    text: "·  " + (modelData.questions || 0) + ((modelData.questions || 0) === 1 ? " question" : " questions") + (modelData.role === "owner" ? "  ·  owner" : modelData.role === "admin" ? "  ·  admin" : "")
                                    color: root.qkSubtle
                                    font.pixelSize: root.fsXs
                                    elide: Text.ElideRight
                                }
                            }
                        }
                    }
                }

                Rectangle { Layout.fillWidth: true; height: 1; color: root.qkBorder }

                // ---- you: display name, then (collapsed) identity / overlay / diagnostics ----
                ColumnLayout {
                    Layout.fillWidth: true
                    spacing: Theme.spacing.small
                    QkLabel { text: "YOUR NAME" }
                    RowLayout {
                        Layout.fillWidth: true
                        spacing: Theme.spacing.small
                        AppField {
                            id: nameField
                            Layout.fillWidth: true
                            placeholderText: "Shown next to your questions"
                            text: root.st.myName || ""
                        }
                        QkButton {
                            text: "Save"
                            visible: nameField.text !== (root.st.myName || "")
                            enabled: !root.isBusy("setName")
                            onClicked: root.act("setName", [nameField.text], "Could not set name", function () { root.toast("Name saved", "ok"); })
                        }
                    }
                    QkLink {
                        text: (root.showMore ? "▾  " : "▸  ") + "Identity, stream overlay, sync"
                        color: root.qkMuted
                        onClicked: root.showMore = !root.showMore
                    }

                    ColumnLayout {
                        visible: root.showMore
                        Layout.fillWidth: true
                        spacing: Theme.spacing.small
                        // The signing address IN THIS Q&A. With a Loam identity it is different in every
                        // Q&A (docs/adr/0001); otherwise it is the device key. It's what an owner adds to
                        // make you an admin.
                        QkLabel { text: "YOUR ADDRESS IN THIS Q&A"; Layout.topMargin: Theme.spacing.tiny }
                        RowLayout {
                            Layout.fillWidth: true
                            spacing: Theme.spacing.small
                            QkText {
                                Layout.fillWidth: true
                                text: root.myAddress
                                color: root.qkTeal
                                font.pixelSize: root.fsXs
                                font.family: "monospace"
                                wrapMode: Text.WrapAnywhere
                            }
                            QkButton { compact: true; text: "Copy"; enabled: root.myAddress !== ""; onClicked: root.copyText(root.myAddress, "Address copied") }
                        }
                        QkText {
                            Layout.fillWidth: true
                            readonly property var idn: root.st.identity || ({})
                            text: idn.mode === "loam" ? "A Loam identity for this Q&A only: not linkable to your other Q&As."
                                : idn.mode === "pending" ? "Choosing this Q&A's identity (asking Loam)…"
                                : "This device's key, the same in every Q&A. Set up an identity in Loam for unlinkable ones."
                            color: root.qkMuted
                            font.pixelSize: root.fsXs
                            wrapMode: Text.WordWrap
                        }
                        QkText {
                            Layout.fillWidth: true
                            visible: !!(root.st.identity && root.st.identity.error)
                            text: (root.st.identity && root.st.identity.error ? root.st.identity.error : "") + (root.st.identity && root.st.identity.waiting ? (" - " + root.st.identity.waiting + " waiting") : "")
                            color: root.qkDanger
                            font.pixelSize: root.fsXs
                            wrapMode: Text.WordWrap
                        }

                        // ---- OBS stream overlay: qaku_core serves a transparent page on loopback ----
                        QkLabel { text: "STREAM OVERLAY"; Layout.topMargin: Theme.spacing.small }
                        RowLayout {
                            Layout.fillWidth: true
                            spacing: Theme.spacing.small
                            QkChip {
                                text: root.overlayOn ? "On" : "Off"
                                selected: root.overlayOn
                                onClicked: root.act("setOverlay", [JSON.stringify({ enabled: !root.overlayOn, port: parseInt(ovlPort.text) || 7337 })],
                                                    "Could not toggle the overlay")
                            }
                            AppField {
                                id: ovlPort
                                Layout.preferredWidth: 72
                                implicitHeight: 28
                                text: String((root.st.overlay && root.st.overlay.port) || 7337)
                                inputMethodHints: Qt.ImhDigitsOnly
                            }
                            QkButton {
                                compact: true
                                text: "Save port"
                                visible: ovlPort.text !== String((root.st.overlay && root.st.overlay.port) || 7337)
                                onClicked: root.act("setOverlay", [JSON.stringify({ enabled: root.overlayOn, port: parseInt(ovlPort.text) || 7337 })],
                                                    "Could not set the overlay port")
                            }
                            Item { Layout.fillWidth: true }
                        }
                        RowLayout {
                            Layout.fillWidth: true
                            spacing: Theme.spacing.small
                            visible: root.overlayOn && !root.overlayErr
                            QkText {
                                Layout.fillWidth: true
                                text: (root.st.overlay && root.st.overlay.url) || ""
                                color: root.qkTeal
                                font.pixelSize: root.fsXs
                                font.family: "monospace"
                                wrapMode: Text.WrapAnywhere
                            }
                            QkButton { compact: true; text: "Copy"; onClicked: root.copyText((root.st.overlay && root.st.overlay.url) || "", "Overlay URL copied - paste it into an OBS Browser Source") }
                        }
                        QkText {
                            Layout.fillWidth: true
                            visible: root.overlayErr !== ""
                            text: "Overlay: " + root.overlayErr
                            color: root.qkDanger
                            font.pixelSize: root.fsXs
                            wrapMode: Text.WordWrap
                        }
                        RowLayout {
                            Layout.fillWidth: true
                            spacing: Theme.spacing.small
                            visible: root.overlayOn && !root.overlayErr
                            QkText {
                                Layout.fillWidth: true
                                text: root.onStreamCount === 0 ? "Nothing on stream. Pick questions with + Stream (OBS Browser Source, 420×1080)."
                                      : root.onStreamCount + (root.onStreamCount === 1 ? " question on stream" : " questions on stream")
                                color: root.onStreamCount === 0 ? root.qkMuted : root.qkGold
                                font.pixelSize: root.fsXs
                                wrapMode: Text.WordWrap
                            }
                            QkButton { compact: true; text: "Clear"; visible: root.onStreamCount > 0; onClicked: root.act("clearOnStream", [], "Could not clear the stream selection") }
                        }

                        // ---- transport diagnostics (compare with the phone's Sync card) ----
                        QkLabel { text: "SYNC"; Layout.topMargin: Theme.spacing.small; visible: !!root.st.contentTopic }
                        QkText {
                            visible: !!root.st.contentTopic
                            Layout.fillWidth: true
                            text: {
                                var q = root.st.sync || {};
                                return "topic " + (root.st.contentTopic || "-") + "\nshard " + (root.st.shard !== undefined ? root.st.shard : "-")
                                     + "   fp " + (root.fingerprint || "-")
                                     + "\nrx " + (q.rxRaw || 0) + " seen " + (q.rxSeen || 0) + " open " + (q.rxOpened || 0) + " fail " + (q.rxOpenFail || 0)
                                     + "\nnew " + (q.rxNew || 0) + " dup " + (q.rxDup || 0) + " tx " + (q.txTotal || 0);
                            }
                            color: root.qkMuted
                            font.pixelSize: root.fsXs
                            font.family: "monospace"
                            wrapMode: Text.WrapAnywhere
                        }
                    }
                }

                // ---- status line ----
                RowLayout {
                    Layout.fillWidth: true
                    spacing: Theme.spacing.small
                    readonly property bool ok: String(root.st.status || "").indexOf("Connected") === 0
                    Rectangle { implicitWidth: 7; implicitHeight: 7; radius: 4; color: parent.ok ? root.qkTeal : root.qkGold }
                    QkText {
                        Layout.fillWidth: true
                        text: root.st.status || "Starting…"
                        color: root.qkMuted
                        font.pixelSize: root.fsXs
                        elide: Text.ElideRight
                    }
                }
            }
        }

        // =================================================================
        // ========================== MAIN PANE ============================
        // =================================================================
        Item {
            Layout.fillWidth: true
            Layout.fillHeight: true

            // empty state — hidden while we're fetching a just-joined Q&A's state.
            ColumnLayout {
                anchors.centerIn: parent
                width: Math.min(parent.width - 2 * Theme.spacing.xxlarge, 440)
                visible: !root.hasSession && !root.awaitingState
                spacing: Theme.spacing.medium
                QkText { Layout.alignment: Qt.AlignHCenter; text: "Welcome to QAKU"; font.pixelSize: root.fsXl; font.weight: Font.Bold }
                QkText {
                    Layout.fillWidth: true
                    horizontalAlignment: Text.AlignHCenter
                    text: "Create a Q&A, plan a whole day of them, or join one with a link. Everything syncs peer-to-peer and stays on your devices."
                    color: root.qkMuted
                    wrapMode: Text.WordWrap
                }
                RowLayout {
                    Layout.alignment: Qt.AlignHCenter
                    Layout.topMargin: Theme.spacing.small
                    spacing: Theme.spacing.small
                    QkButton { kind: "primary"; text: "+  New Q&A"; onClicked: { root.creating = true; root.joining = false; } }
                    QkButton { text: "Plan a day"; onClicked: root.openPlan() }
                }
            }

            // fetching state — joined a Q&A, waiting for a peer to share its history.
            ColumnLayout {
                anchors.centerIn: parent
                width: Math.min(parent.width - 2 * Theme.spacing.xxlarge, 460)
                visible: root.awaitingState
                spacing: Theme.spacing.medium
                BusyIndicator {
                    Layout.alignment: Qt.AlignHCenter
                    running: root.awaitingState && !root.awaitTimedOut
                    implicitWidth: 40; implicitHeight: 40
                }
                QkText {
                    Layout.alignment: Qt.AlignHCenter
                    text: root.awaitTimedOut ? "Still waiting for a peer…" : "Fetching this Q&A…"
                    font.pixelSize: root.fsXl; font.weight: Font.Bold
                }
                QkText {
                    Layout.fillWidth: true
                    horizontalAlignment: Text.AlignHCenter
                    text: root.awaitTimedOut
                        ? "Nobody who has this Q&A is online yet. It stays here and syncs as soon as a device that has it (the organiser, a phone or a hub) comes online."
                        : "Joined. Waiting for a device that has this Q&A to send its questions and answers. This takes a few seconds."
                    color: root.qkMuted
                    wrapMode: Text.WordWrap
                }
            }

            ColumnLayout {
                anchors.fill: parent
                anchors.leftMargin: Theme.spacing.xlarge; anchors.rightMargin: Theme.spacing.xlarge
                anchors.topMargin: Theme.spacing.large; anchors.bottomMargin: 0
                spacing: Theme.spacing.medium
                visible: root.hasSession

                // ---- session header ----
                RowLayout {
                    Layout.fillWidth: true
                    spacing: Theme.spacing.medium
                    ColumnLayout {
                        Layout.fillWidth: true
                        spacing: Theme.spacing.tiny
                        RowLayout {
                            spacing: Theme.spacing.medium
                            Layout.fillWidth: true
                            QkText {
                                Layout.maximumWidth: parent.width - phaseBadge.width - Theme.spacing.medium
                                text: root.hasSession ? (root.st.session.title || "Untitled Q&A") : ""
                                font.pixelSize: root.fsXl; font.weight: Font.Bold
                                elide: Text.ElideRight
                            }
                            QkBadge {
                                id: phaseBadge
                                text: root.hasSession ? root.phaseLabel(root.phase, root.st.session.opensAt || 0, root.st.session.closesAt || 0) : ""
                                tone: root.phaseColor(root.phase)
                            }
                            Item { Layout.fillWidth: true }
                        }
                        QkText {
                            Layout.fillWidth: true
                            visible: text.length > 0
                            text: root.hasSession ? (root.st.session.description || "") : ""
                            color: root.qkMuted
                            wrapMode: Text.WordWrap
                            maximumLineCount: 2
                            elide: Text.ElideRight
                        }
                    }
                    QkButton {
                        visible: root.isAdmin && root.phase !== "open"
                        kind: "primary"
                        text: "Open now"
                        onClicked: root.openNow()
                    }
                    QkButton {
                        visible: root.isAdmin && root.phase === "open"
                        text: "Close"
                        onClicked: root.sendConfig({ enabled: false }, "The Q&A is closed")
                    }
                }

                // ---- tabs ----
                Item {
                    Layout.fillWidth: true
                    implicitHeight: 38
                    Rectangle { anchors.bottom: parent.bottom; width: parent.width; height: 1; color: root.qkBorder }
                    Row {
                        anchors.left: parent.left; anchors.bottom: parent.bottom
                        spacing: Theme.spacing.xlarge
                        Repeater {
                            model: {
                                var t = [{ k: "questions", l: "Questions (" + root.questions.filter(function (x) { return !x.moderated; }).length + ")" },
                                         { k: "polls", l: "Polls (" + root.polls.length + ")" },
                                         { k: "share", l: "Share" }];
                                if (root.isAdmin) { t.push({ k: "settings", l: "Settings" }); t.push({ k: "team", l: "Team (" + root.admins.length + ")" }); }
                                return t;
                            }
                            delegate: Item {
                                implicitWidth: tabTxt.implicitWidth
                                implicitHeight: 38
                                QkText {
                                    id: tabTxt
                                    anchors.top: parent.top; anchors.topMargin: 6
                                    text: modelData.l
                                    color: modelData.k === root.paneView ? root.qkText : (tabMa.containsMouse ? "#d6d6dc" : root.qkMuted)
                                    font.weight: modelData.k === root.paneView ? Font.DemiBold : Font.Medium
                                }
                                Rectangle { anchors.bottom: parent.bottom; width: parent.width; height: 2; radius: 1; color: root.qkGold; visible: modelData.k === root.paneView }
                                MouseArea { id: tabMa; anchors.fill: parent; hoverEnabled: true; cursorShape: Qt.PointingHandCursor; onClicked: root.paneView = modelData.k }
                            }
                        }
                    }
                }

                // ================= Questions =================
                // Ask box - or why you can't ask right now.
                RowLayout {
                    visible: root.paneView === "questions" && root.canAsk
                    Layout.fillWidth: true
                    spacing: Theme.spacing.small
                    AppField {
                        id: qField
                        Layout.fillWidth: true
                        implicitHeight: 42
                        placeholderText: root.phase === "open" ? "Ask a question…" : "Prepare a question (only you and other admins can ask now)"
                        onAccepted: if (askBtn.enabled) askBtn.clicked()
                    }
                    QkButton {
                        id: askBtn
                        kind: "primary"
                        text: "Ask"
                        implicitWidth: 88; implicitHeight: 42
                        enabled: qField.text.trim().length > 0 && !root.isBusy("addQuestion")
                        // Clear the field only once the core accepted it (a failure keeps the text),
                        // and only if the user hasn't started typing something else meanwhile.
                        onClicked: {
                            var asked = qField.text.trim();
                            root.act("addQuestion", [asked], "Could not add the question",
                                     function () { if (qField.text.trim() === asked) qField.text = ""; });
                        }
                    }
                }
                Rectangle {
                    visible: root.paneView === "questions" && !root.canAsk
                    Layout.fillWidth: true
                    implicitHeight: 42
                    radius: root.rSm
                    color: root.phase === "scheduled" ? root.qkGoldSoft : root.qkSurface
                    border.width: 1
                    border.color: root.phase === "scheduled" ? Qt.rgba(1, 0.773, 0.2, 0.35) : root.qkBorder
                    QkText {
                        anchors.left: parent.left; anchors.right: parent.right; anchors.verticalCenter: parent.verticalCenter
                        anchors.margins: Theme.spacing.medium
                        text: root.askBlockedText
                        color: root.phase === "scheduled" ? root.qkGold : root.qkMuted
                        elide: Text.ElideRight
                    }
                }

                // sort / filter
                RowLayout {
                    visible: root.paneView === "questions"
                    Layout.fillWidth: true
                    spacing: Theme.spacing.tiny
                    Repeater {
                        model: [{ k: "top", l: "Top" }, { k: "new", l: "Newest" }, { k: "old", l: "Oldest" }]
                        delegate: QkChip { text: modelData.l; selected: modelData.k === root.sortBy; onClicked: root.sortBy = modelData.k }
                    }
                    Item { Layout.fillWidth: true }
                    Repeater {
                        model: [{ k: "all", l: "All" }, { k: "unanswered", l: "Unanswered" }, { k: "answered", l: "Answered" }]
                        delegate: QkChip { text: modelData.l; selected: modelData.k === root.filterBy; onClicked: root.filterBy = modelData.k }
                    }
                }

                ListView {
                    id: qList
                    visible: root.paneView === "questions"
                    Layout.fillWidth: true
                    Layout.fillHeight: true
                    clip: true
                    spacing: Theme.spacing.small
                    model: root.visibleQuestions
                    bottomMargin: Theme.spacing.xlarge

                    QkText {
                        anchors.centerIn: parent
                        visible: qList.count === 0
                        text: root.questions.length === 0 ? (root.canAsk ? "No questions yet. Be the first to ask." : "No questions yet.") : "No questions match this filter"
                        color: root.qkSubtle
                    }

                    // ---- collapsed Hidden section (moderated questions) ----
                    footer: Column {
                        width: qList.width
                        spacing: Theme.spacing.small
                        topPadding: Theme.spacing.medium
                        visible: root.hiddenQuestions.length > 0
                        QkLink {
                            text: (root.hiddenOpen ? "▾" : "▸") + "  Hidden (" + root.hiddenQuestions.length + ")"
                            color: root.qkMuted
                            onClicked: root.hiddenOpen = !root.hiddenOpen
                        }
                        Repeater {
                            model: root.hiddenOpen ? root.hiddenQuestions : []
                            delegate: Rectangle {
                                width: qList.width; radius: root.rMd
                                color: root.qkSurface; border.color: root.qkBorder; border.width: 1; opacity: 0.7
                                implicitHeight: hRow.implicitHeight + 2 * Theme.spacing.medium
                                RowLayout {
                                    id: hRow
                                    anchors.left: parent.left; anchors.right: parent.right; anchors.verticalCenter: parent.verticalCenter
                                    anchors.margins: Theme.spacing.medium
                                    spacing: Theme.spacing.medium
                                    ColumnLayout {
                                        Layout.fillWidth: true
                                        spacing: 2
                                        QkText { Layout.fillWidth: true; text: modelData.content || ""; color: root.qkMuted; wrapMode: Text.WordWrap }
                                        QkText { text: root.nameOf(modelData.author); color: root.qkSubtle; font.pixelSize: root.fsSm }
                                    }
                                    QkLink { visible: root.isAdmin; text: "Unhide"; onClicked: root.act("moderate", [modelData.id, "false"], "Could not unhide") }
                                }
                            }
                        }
                    }

                    delegate: Rectangle {
                        id: qCard
                        property bool answering: false   // inline answer box opens on demand
                        property string acceptedId: modelData.acceptedAnswerId || ""   // for the nested answer delegate
                        readonly property bool mine: root.upvotedByMe(modelData)
                        width: qList.width
                        radius: root.rMd
                        color: root.qkSurface
                        border.color: modelData.onStream ? root.qkGold : root.qkBorder
                        border.width: 1
                        implicitHeight: qcol.implicitHeight + 2 * Theme.spacing.large

                        ColumnLayout {
                            id: qcol
                            anchors.left: parent.left; anchors.right: parent.right
                            anchors.top: parent.top; anchors.margins: Theme.spacing.large
                            spacing: Theme.spacing.medium

                            RowLayout {
                                Layout.fillWidth: true
                                spacing: Theme.spacing.large

                                // upvote: shows whether you've upvoted, and a click toggles it
                                Rectangle {
                                    Layout.alignment: Qt.AlignTop
                                    implicitWidth: 48; implicitHeight: 52
                                    radius: root.rSm
                                    color: qCard.mine ? root.qkGoldSoft : (upMa.containsMouse ? root.qkSurface2 : root.qkBg)
                                    border.width: 1
                                    border.color: qCard.mine ? root.qkGold : root.qkBorder
                                    ColumnLayout {
                                        anchors.centerIn: parent; spacing: 0
                                        QkText { Layout.alignment: Qt.AlignHCenter; text: "▲"; color: qCard.mine ? root.qkGold : root.qkMuted; font.pixelSize: 11 }
                                        QkText { Layout.alignment: Qt.AlignHCenter; text: "" + (modelData.upvotes || 0); color: qCard.mine ? root.qkGold : root.qkText; font.pixelSize: root.fsLg; font.weight: Font.DemiBold }
                                    }
                                    opacity: root.canAsk ? 1 : 0.5
                                    MouseArea { id: upMa; anchors.fill: parent; hoverEnabled: true; enabled: root.canAsk
                                        cursorShape: root.canAsk ? Qt.PointingHandCursor : Qt.ArrowCursor
                                        onClicked: root.act("upvoteQuestion", [modelData.id, qCard.mine ? "false" : "true"], "Could not upvote") }
                                }

                                ColumnLayout {
                                    Layout.fillWidth: true
                                    spacing: Theme.spacing.small
                                    QkText {
                                        Layout.fillWidth: true
                                        text: modelData.content || ""
                                        font.pixelSize: root.fsLg
                                        wrapMode: Text.WordWrap
                                    }
                                    RowLayout {
                                        Layout.fillWidth: true
                                        spacing: Theme.spacing.small
                                        QkAvatar { addr: modelData.author || ""; size: 18 }
                                        QkText { text: root.nameOf(modelData.author); color: root.qkMuted; font.pixelSize: root.fsSm }
                                        QkText { text: "·  " + root.timeAgo(modelData.ts); color: root.qkSubtle; font.pixelSize: root.fsSm }
                                        // Our own question not yet dispatched to the network (see qaku_core m_unpublished).
                                        QkBadge { visible: !!modelData.queued; text: "queued"; tone: root.qkGold }
                                        QkBadge { visible: !!modelData.acceptedAnswerId; text: "answered"; tone: root.qkTeal }
                                        Item { Layout.fillWidth: true }
                                        // Stream overlay pick - only while the overlay is running.
                                        QkChip {
                                            visible: root.overlayOn
                                            implicitHeight: 24
                                            text: modelData.onStream ? "● On stream" : "+ Stream"
                                            selected: !!modelData.onStream
                                            onClicked: root.act("setOnStream", [modelData.id, modelData.onStream ? "false" : "true"], "Could not change the stream selection")
                                        }
                                    }
                                }
                            }

                            // answers: indented under a thin teal rule
                            Repeater {
                                model: modelData.answers ? modelData.answers : []
                                delegate: RowLayout {
                                    id: aRow
                                    readonly property bool acc: qCard.acceptedId === modelData.id   // one accepted answer per Q
                                    readonly property bool mineA: root.upvotedByMe(modelData)
                                    Layout.fillWidth: true
                                    Layout.leftMargin: 48 + Theme.spacing.large
                                    spacing: Theme.spacing.medium
                                    Rectangle { Layout.fillHeight: true; implicitWidth: 2; radius: 1; color: aRow.acc ? root.qkTeal : root.qkBorder }
                                    ColumnLayout {
                                        Layout.fillWidth: true
                                        spacing: Theme.spacing.tiny
                                        QkText {
                                            Layout.fillWidth: true
                                            text: modelData.content || ""
                                            color: aRow.acc ? "#e8fff3" : "#d6d6dc"
                                            wrapMode: Text.WordWrap
                                        }
                                        RowLayout {
                                            spacing: Theme.spacing.small
                                            QkAvatar { addr: modelData.author || ""; size: 16 }
                                            QkText { text: root.nameOf(modelData.author); color: root.qkMuted; font.pixelSize: root.fsXs }
                                            QkBadge { visible: aRow.acc; text: "✓ accepted"; tone: root.qkTeal }
                                            QkText { text: "·  " + root.timeAgo(modelData.ts); color: root.qkSubtle; font.pixelSize: root.fsXs }
                                            QkLink {
                                                text: (aRow.mineA ? "▲ " : "△ ") + (modelData.upvotes || 0)
                                                enabled: root.canAsk
                                                color: aRow.mineA ? root.qkGold : root.qkMuted
                                                font.pixelSize: root.fsXs
                                                onClicked: root.act("upvoteAnswer", [modelData.id, aRow.mineA ? "false" : "true"], "Could not upvote")
                                            }
                                            QkLink {
                                                visible: root.isAdmin
                                                text: aRow.acc ? "Unaccept" : "Accept"
                                                font.pixelSize: root.fsXs
                                                onClicked: root.act("acceptAnswer", [modelData.questionId, modelData.id, aRow.acc ? "false" : "true"], "Could not accept")
                                            }
                                        }
                                    }
                                }
                            }

                            // owner/admin actions
                            RowLayout {
                                visible: root.isAdmin
                                Layout.fillWidth: true
                                Layout.leftMargin: 48 + Theme.spacing.large
                                spacing: Theme.spacing.large
                                QkLink { text: qCard.answering ? "Cancel" : "Answer"; onClicked: qCard.answering = !qCard.answering }
                                QkLink { text: modelData.moderated ? "Show" : "Hide"; color: root.qkMuted; onClicked: root.act("moderate", [modelData.id, modelData.moderated ? "false" : "true"], "Could not moderate") }
                                Item { Layout.fillWidth: true }
                            }
                            RowLayout {
                                visible: root.isAdmin && qCard.answering
                                Layout.fillWidth: true
                                Layout.leftMargin: 48 + Theme.spacing.large
                                spacing: Theme.spacing.small
                                AppField { id: ansField; Layout.fillWidth: true; placeholderText: "Write an answer…" }
                                QkButton {
                                    kind: "primary"
                                    text: "Post"
                                    enabled: ansField.text.trim().length > 0
                                    onClicked: { root.act("postAnswer", [modelData.id, ansField.text.trim()], "Could not post the answer"); ansField.text = ""; qCard.answering = false; }
                                }
                            }
                        }
                    }
                }

                // ================= Polls =================
                // Every call goes through root.act/mutate (async, de-duplicated, result applied
                // deferred) - a card's handler never reassigns its own model synchronously.
                Flickable {
                    id: pollsFlick
                    visible: root.paneView === "polls"
                    Layout.fillWidth: true
                    Layout.fillHeight: true
                    clip: true
                    contentWidth: width
                    contentHeight: pollsCol.implicitHeight
                    boundsBehavior: Flickable.StopAtBounds

                    ColumnLayout {
                        id: pollsCol
                        width: pollsFlick.width
                        spacing: Theme.spacing.small

                        // ---- owner/admin: collapsible "New poll" card ----
                        QkCard {
                            visible: root.canManagePolls
                            Layout.fillWidth: true
                            border.color: root.pollFormOpen ? root.qkGold : root.qkBorder

                            Item {
                                Layout.fillWidth: true
                                implicitHeight: npHead.implicitHeight
                                QkText {
                                    id: npHead
                                    text: (root.pollFormOpen ? "▾  " : "▸  ") + "New poll"
                                    color: root.qkGold
                                    font.weight: Font.DemiBold
                                }
                                MouseArea { anchors.fill: parent; cursorShape: Qt.PointingHandCursor; onClicked: root.pollFormOpen = !root.pollFormOpen }
                            }

                            ColumnLayout {
                                visible: root.pollFormOpen
                                Layout.fillWidth: true
                                spacing: Theme.spacing.small

                                QkLabel { text: "TITLE (OPTIONAL)" }
                                AppField { id: pollTitleField; objectName: "pollTitleField"; Layout.fillWidth: true; placeholderText: "e.g. Feature priority vote" }
                                QkLabel { text: "QUESTION"; Layout.topMargin: Theme.spacing.tiny }
                                AppField { id: pollQuestionField; objectName: "pollQuestionField"; Layout.fillWidth: true; placeholderText: "What do you want to ask?" }
                                QkLabel { text: "OPTIONS (AT LEAST 2)"; Layout.topMargin: Theme.spacing.tiny }
                                Repeater {
                                    model: pollOpts
                                    delegate: RowLayout {
                                        id: optRow
                                        required property int index
                                        required property string label
                                        Layout.fillWidth: true
                                        spacing: Theme.spacing.small
                                        AppField {
                                            Layout.fillWidth: true
                                            placeholderText: "Option " + (optRow.index + 1)
                                            text: optRow.label
                                            onTextEdited: root.setPollOpt(optRow.index, text)
                                        }
                                        // Remove: DEFERRED - removing the row destroys this delegate,
                                        // which must not happen while its own handler is running.
                                        QkButton {
                                            kind: "ghost"
                                            textColor: root.qkMuted
                                            text: "×"
                                            implicitWidth: root.ctlH
                                            enabled: pollOpts.count > 2
                                            onClicked: { var i = optRow.index; Qt.callLater(function () { root.removePollOpt(i); }); }
                                        }
                                    }
                                }
                                QkLink { text: "+ Add option"; onClicked: root.addPollOpt() }

                                RowLayout {
                                    Layout.fillWidth: true
                                    Layout.topMargin: Theme.spacing.small
                                    spacing: Theme.spacing.tiny
                                    QkChip { text: (root.pollFormActive ? "✓ " : "") + "Active now"; selected: root.pollFormActive; onClicked: root.pollFormActive = !root.pollFormActive }
                                    Item { Layout.preferredWidth: Theme.spacing.medium }
                                    QkText { text: "Results"; color: root.qkMuted; font.pixelSize: root.fsSm }
                                    Repeater {
                                        model: [{ k: "always", l: "Always" }, { k: "afterVote", l: "After voting" }]
                                        delegate: QkChip { text: modelData.l; selected: modelData.k === root.pollFormResults; onClicked: root.pollFormResults = modelData.k }
                                    }
                                    Item { Layout.fillWidth: true }
                                }

                                RowLayout {
                                    Layout.fillWidth: true
                                    Layout.topMargin: Theme.spacing.small
                                    spacing: Theme.spacing.small
                                    QkText { Layout.fillWidth: true; text: root.pollFormProblem; color: root.qkGold; font.pixelSize: root.fsSm; wrapMode: Text.WordWrap }
                                    QkButton { text: "Cancel"; onClicked: { root.resetPollForm(); root.pollFormOpen = false; } }
                                    QkButton {
                                        kind: "primary"
                                        text: root.isBusy("createPoll") ? "Creating..." : "Create poll"
                                        enabled: root.pollFormProblem === "" && !root.isBusy("createPoll")
                                        onClicked: root.submitPoll()
                                    }
                                }
                            }
                        }

                        QkText {
                            visible: root.polls.length === 0
                            Layout.fillWidth: true
                            Layout.topMargin: Theme.spacing.xlarge
                            horizontalAlignment: Text.AlignHCenter
                            text: root.canManagePolls ? "No polls yet. Create one above." : "No polls yet."
                            color: root.qkSubtle
                        }

                        // ---- one card per poll ----
                        Repeater {
                            model: root.sortedPolls
                            delegate: QkCard {
                                id: pCard
                                property var poll: modelData
                                readonly property bool showRes: root.pollShowsResults(poll)
                                readonly property int total: poll.votes || 0
                                readonly property int topCount: root.pollMax(poll)
                                readonly property bool voted: root.hasVoted(poll)
                                Layout.fillWidth: true
                                gap: Theme.spacing.small

                                RowLayout {
                                    Layout.fillWidth: true
                                    spacing: Theme.spacing.medium
                                    ColumnLayout {
                                        Layout.fillWidth: true
                                        spacing: 2
                                        QkText { visible: !!pCard.poll.title; Layout.fillWidth: true; text: pCard.poll.title || ""; color: root.qkGold; font.pixelSize: root.fsSm; font.weight: Font.DemiBold; elide: Text.ElideRight }
                                        QkText { Layout.fillWidth: true; text: pCard.poll.question || ""; font.pixelSize: root.fsLg; font.weight: Font.Medium; wrapMode: Text.WordWrap }
                                    }
                                    QkBadge { Layout.alignment: Qt.AlignTop; text: pCard.poll.active ? "● Active" : "Closed"; tone: pCard.poll.active ? root.qkTeal : root.qkMuted }
                                }
                                QkText {
                                    text: pCard.total + (pCard.total === 1 ? " vote" : " votes")
                                          + (pCard.poll.results === "afterVote" ? "  ·  results after voting" : "")
                                          + (pCard.poll.ts ? "  ·  " + root.timeAgo(pCard.poll.ts) : "")
                                    color: root.qkSubtle
                                    font.pixelSize: root.fsSm
                                }

                                Repeater {
                                    model: pCard.poll.options ? pCard.poll.options : []
                                    delegate: RowLayout {
                                        id: oRow
                                        property var opt: modelData
                                        readonly property int n: root.pollCount(pCard.poll, opt.id)
                                        readonly property bool mine: pCard.poll.myVote === opt.id
                                        readonly property bool leads: pCard.showRes && pCard.topCount > 0 && n === pCard.topCount
                                        readonly property real frac: pCard.total > 0 ? n / pCard.total : 0
                                        Layout.fillWidth: true
                                        spacing: Theme.spacing.small

                                        // Closed polls show results only, no vote buttons.
                                        QkButton {
                                            visible: pCard.poll.active
                                            kind: oRow.mine ? "ghost" : "secondary"
                                            text: oRow.mine ? "✓ Voted" : "Vote"
                                            implicitWidth: 88
                                            enabled: pCard.poll.active && root.canAsk && !oRow.mine && !root.isBusy("votePoll")
                                            onClicked: root.act("votePoll", [pCard.poll.id, oRow.opt.id], "Could not vote")
                                        }
                                        // option row with a result bar underneath (width ∝ tally / votes)
                                        Rectangle {
                                            Layout.fillWidth: true
                                            implicitHeight: root.ctlH
                                            radius: root.rSm
                                            color: root.qkBg
                                            border.color: oRow.mine ? root.qkTeal : (oRow.leads ? root.qkGold : root.qkBorder)
                                            border.width: 1
                                            clip: true
                                            Rectangle {
                                                visible: pCard.showRes
                                                anchors.left: parent.left; anchors.top: parent.top; anchors.bottom: parent.bottom
                                                anchors.margins: 1
                                                width: Math.max(0, (parent.width - 2) * oRow.frac)
                                                radius: root.rSm
                                                color: oRow.leads ? root.qkGold : root.qkTeal
                                                opacity: oRow.leads ? 0.28 : 0.2
                                            }
                                            RowLayout {
                                                anchors.fill: parent
                                                anchors.leftMargin: Theme.spacing.medium; anchors.rightMargin: Theme.spacing.medium
                                                spacing: Theme.spacing.small
                                                QkText {
                                                    Layout.fillWidth: true
                                                    text: oRow.opt.title + (oRow.mine ? "   ✓ your vote" : "")
                                                    color: oRow.mine ? root.qkTeal : root.qkText
                                                    font.weight: oRow.leads ? Font.DemiBold : Font.Normal
                                                    elide: Text.ElideRight
                                                }
                                                QkText {
                                                    visible: pCard.showRes
                                                    text: oRow.n + "   " + Math.round(oRow.frac * 100) + "%"
                                                    color: oRow.leads ? root.qkGold : root.qkMuted
                                                    font.weight: Font.Medium
                                                }
                                            }
                                        }
                                    }
                                }

                                QkText { visible: !pCard.showRes; text: "Results after you vote"; color: root.qkMuted; font.pixelSize: root.fsSm; font.italic: true }
                                QkText {
                                    visible: pCard.voted
                                    Layout.fillWidth: true
                                    text: "You voted “" + root.pollOptionTitle(pCard.poll, pCard.poll.myVote) + "”"
                                          + (pCard.poll.active ? " - pick another option to change it" : "")
                                    color: root.qkTeal
                                    font.pixelSize: root.fsSm
                                    wrapMode: Text.WordWrap
                                }
                                RowLayout {
                                    visible: root.canManagePolls
                                    Layout.fillWidth: true
                                    spacing: Theme.spacing.large
                                    QkLink { text: pCard.poll.active ? "Close poll" : "Reopen poll"; onClicked: root.act("setPollActive", [pCard.poll.id, pCard.poll.active ? "false" : "true"], "Could not change the poll") }
                                    QkLink { text: "Delete"; color: root.qkDanger; onClicked: root.askDeletePoll(pCard.poll.id, pCard.poll.title || pCard.poll.question) }
                                    Item { Layout.fillWidth: true }
                                }
                            }
                        }
                        Item { Layout.preferredHeight: Theme.spacing.xlarge }
                    }
                }

                // ================= Share =================
                Flickable {
                    id: shareFlick
                    visible: root.paneView === "share"
                    Layout.fillWidth: true
                    Layout.fillHeight: true
                    clip: true
                    contentWidth: width
                    contentHeight: shareCol.implicitHeight + Theme.spacing.xlarge
                    boundsBehavior: Flickable.StopAtBounds
                    ColumnLayout {
                        id: shareCol
                        width: shareFlick.width
                        spacing: Theme.spacing.medium
                        QkCard {
                            Layout.fillWidth: true
                            QkText { text: "Invite people"; font.pixelSize: root.fsLg; font.weight: Font.DemiBold }
                            QkText {
                                Layout.fillWidth: true
                                text: "Scan the code with the QAKU phone app, or send the link. The link is the key to this Q&A: everything in it is encrypted with it, so share it with the people you want in."
                                color: root.qkMuted
                                wrapMode: Text.WordWrap
                            }
                            RowLayout {
                                Layout.fillWidth: true
                                spacing: Theme.spacing.xlarge
                                // ---- QR of the share URI (qaku://join?s=<secret>) ----
                                Rectangle {
                                    Layout.alignment: Qt.AlignTop
                                    implicitWidth: 184; implicitHeight: 184
                                    radius: root.rMd
                                    color: "#ffffff"
                                    visible: root.qrData !== null
                                    Canvas {
                                        id: qrCanvas
                                        anchors.fill: parent
                                        anchors.margins: 12
                                        onPaint: {
                                            var ctx = getContext("2d"); ctx.reset();
                                            ctx.fillStyle = "#ffffff"; ctx.fillRect(0, 0, width, height);
                                            var d = root.qrData; if (!d || !d.n) return;
                                            var cell = width / d.n; ctx.fillStyle = "#000000";
                                            for (var y = 0; y < d.n; y++)
                                                for (var x = 0; x < d.n; x++)
                                                    if (d.cells[y * d.n + x])
                                                        ctx.fillRect(Math.floor(x * cell), Math.floor(y * cell), Math.ceil(cell), Math.ceil(cell));
                                        }
                                    }
                                }
                                ColumnLayout {
                                    Layout.fillWidth: true
                                    Layout.alignment: Qt.AlignTop
                                    spacing: Theme.spacing.small
                                    QkLabel { text: "LINK" }
                                    RowLayout {
                                        Layout.fillWidth: true
                                        spacing: Theme.spacing.small
                                        AppField { Layout.fillWidth: true; readOnly: true; text: root.shareUri; font.family: "monospace"; font.pixelSize: root.fsSm }
                                        QkButton { kind: "primary"; text: "Copy link"; onClicked: root.copyText(root.shareUri, "Link copied - open or scan it on a phone to join") }
                                    }
                                    QkLabel { text: "SECRET"; Layout.topMargin: Theme.spacing.small }
                                    RowLayout {
                                        Layout.fillWidth: true
                                        spacing: Theme.spacing.small
                                        AppField { Layout.fillWidth: true; readOnly: true; text: root.secret; font.family: "monospace"; font.pixelSize: root.fsSm }
                                        QkButton { text: "Copy"; onClicked: root.copyText(root.secret, "Secret copied") }
                                    }
                                    QkText {
                                        Layout.fillWidth: true
                                        Layout.topMargin: Theme.spacing.small
                                        text: root.fingerprint ? ("Check with the other side: fingerprint " + root.fingerprint) : ""
                                        color: root.qkSubtle
                                        font.pixelSize: root.fsSm
                                    }
                                }
                            }
                        }
                        QkText {
                            visible: root.isAdmin
                            Layout.fillWidth: true
                            text: "Need a co-moderator? Make a one-time moderator link in Team."
                            color: root.qkMuted
                            font.pixelSize: root.fsSm
                        }
                    }
                }

                // ================= Settings (owner/admin) =================
                Flickable {
                    id: settingsFlick
                    visible: root.paneView === "settings" && root.isAdmin
                    Layout.fillWidth: true
                    Layout.fillHeight: true
                    clip: true
                    contentWidth: width
                    contentHeight: settingsCol.implicitHeight + Theme.spacing.xlarge
                    boundsBehavior: Flickable.StopAtBounds
                    ColumnLayout {
                        id: settingsCol
                        width: Math.min(settingsFlick.width, 760)
                        spacing: Theme.spacing.medium

                        // status
                        QkCard {
                            Layout.fillWidth: true
                            RowLayout {
                                Layout.fillWidth: true
                                spacing: Theme.spacing.medium
                                ColumnLayout {
                                    Layout.fillWidth: true
                                    spacing: 2
                                    QkText { text: "Status"; font.pixelSize: root.fsLg; font.weight: Font.DemiBold }
                                    QkText {
                                        Layout.fillWidth: true
                                        text: root.phase === "open" ? "People can ask and vote." : root.phase === "scheduled" ? "Questions open automatically at the start time." : root.phase === "ended" ? "The end time has passed: nobody can ask any more." : "You closed it: nobody can ask until you open it."
                                        color: root.qkMuted
                                        wrapMode: Text.WordWrap
                                    }
                                }
                                QkBadge { text: root.phaseLabel(root.phase, root.hasSession ? (root.st.session.opensAt || 0) : 0, root.hasSession ? (root.st.session.closesAt || 0) : 0); tone: root.phaseColor(root.phase) }
                                QkButton { visible: root.phase !== "open"; kind: "primary"; text: "Open now"; onClicked: root.openNow() }
                                QkButton { visible: root.phase === "open"; text: "Close now"; onClicked: root.sendConfig({ enabled: false }, "The Q&A is closed") }
                            }
                        }

                        // details + schedule: one form, one Save
                        QkCard {
                            Layout.fillWidth: true
                            QkText { text: "Details"; font.pixelSize: root.fsLg; font.weight: Font.DemiBold }
                            QkLabel { text: "TITLE" }
                            AppField { id: setTitleField; Layout.fillWidth: true }
                            QkLabel { text: "DESCRIPTION"; Layout.topMargin: Theme.spacing.tiny }
                            AppField { id: setDescField; Layout.fillWidth: true; placeholderText: "Optional" }

                            QkText { text: "Schedule"; font.pixelSize: root.fsLg; font.weight: Font.DemiBold; Layout.topMargin: Theme.spacing.medium }
                            QkText {
                                Layout.fillWidth: true
                                text: "Questions open and close by themselves at these times, on every device. Leave empty for no limit. Times are local (" + Qt.formatDateTime(new Date(root.now), "t") + ")."
                                color: root.qkMuted
                                wrapMode: Text.WordWrap
                            }
                            GridLayout {
                                Layout.fillWidth: true
                                columns: 5
                                columnSpacing: Theme.spacing.small
                                rowSpacing: Theme.spacing.small
                                QkText { text: "Opens"; color: root.qkMuted; Layout.preferredWidth: 60 }
                                AppField { id: opensDate; Layout.preferredWidth: 132; placeholderText: "YYYY-MM-DD"; font.family: "monospace" }
                                AppField { id: opensTime; Layout.preferredWidth: 84; placeholderText: "HH:MM"; font.family: "monospace" }
                                QkLink { text: "Now"; onClicked: { var n = Date.now(); opensDate.text = root.dateStr(n); opensTime.text = root.timeStr(n); } }
                                QkLink { text: "Clear"; color: root.qkMuted; onClicked: { opensDate.text = ""; opensTime.text = ""; } }
                                QkText { text: "Closes"; color: root.qkMuted; Layout.preferredWidth: 60 }
                                AppField { id: closesDate; Layout.preferredWidth: 132; placeholderText: "YYYY-MM-DD"; font.family: "monospace" }
                                AppField { id: closesTime; Layout.preferredWidth: 84; placeholderText: "HH:MM"; font.family: "monospace" }
                                QkLink {
                                    text: "+1 h"
                                    onClicked: {
                                        var o = root.parseWhen(opensDate.text, opensTime.text);
                                        var base = o > 0 ? o : Date.now();
                                        var c = root.parseWhen(closesDate.text, closesTime.text);
                                        var n = (c > 0 ? c : base) + 3600000;
                                        closesDate.text = root.dateStr(n); closesTime.text = root.timeStr(n);
                                    }
                                }
                                QkLink { text: "Clear"; color: root.qkMuted; onClicked: { closesDate.text = ""; closesTime.text = ""; } }
                            }

                            RowLayout {
                                Layout.fillWidth: true
                                Layout.topMargin: Theme.spacing.small
                                spacing: Theme.spacing.small
                                QkText { Layout.fillWidth: true; text: root.settingsError; color: root.qkDanger; font.pixelSize: root.fsSm; wrapMode: Text.WordWrap }
                                QkButton { kind: "ghost"; text: "Reset"; onClicked: root.loadSettingsForm() }
                                QkButton { kind: "primary"; text: root.isBusy("setConfig") ? "Saving…" : "Save"; enabled: !root.isBusy("setConfig"); onClicked: root.saveSettings() }
                            }
                        }

                        // moderation
                        QkCard {
                            Layout.fillWidth: true
                            RowLayout {
                                Layout.fillWidth: true
                                spacing: Theme.spacing.medium
                                ColumnLayout {
                                    Layout.fillWidth: true
                                    spacing: 2
                                    QkText { text: "Moderation"; font.pixelSize: root.fsLg; font.weight: Font.DemiBold }
                                    QkText { Layout.fillWidth: true; text: "Marks this Q&A as moderated for everyone. Admins can hide any question either way."; color: root.qkMuted; wrapMode: Text.WordWrap }
                                }
                                QkChip {
                                    readonly property bool on: root.hasSession && root.st.session.moderationEnabled === true
                                    text: on ? "On" : "Off"
                                    selected: on
                                    onClicked: root.sendConfig({ moderationEnabled: !on }, on ? "Moderation off" : "Moderation on")
                                }
                            }
                        }
                    }
                }

                // ================= Team (owner/admin) =================
                Flickable {
                    id: teamFlick
                    visible: root.paneView === "team" && root.isAdmin
                    Layout.fillWidth: true
                    Layout.fillHeight: true
                    clip: true
                    contentWidth: width
                    contentHeight: teamCol.implicitHeight + Theme.spacing.xlarge
                    boundsBehavior: Flickable.StopAtBounds
                    ColumnLayout {
                        id: teamCol
                        width: Math.min(teamFlick.width, 760)
                        spacing: Theme.spacing.medium

                        QkCard {
                            Layout.fillWidth: true
                            gap: Theme.spacing.small
                            QkText { text: "Moderators"; font.pixelSize: root.fsLg; font.weight: Font.DemiBold }
                            QkText { Layout.fillWidth: true; text: "They answer, hide questions, run polls and change settings."; color: root.qkMuted; wrapMode: Text.WordWrap; Layout.bottomMargin: Theme.spacing.small }
                            Repeater {
                                model: root.admins.slice().sort(function (a, b) { return (a === root.st.owner ? -1 : 0) - (b === root.st.owner ? -1 : 0); })
                                delegate: Rectangle {
                                    Layout.fillWidth: true
                                    implicitHeight: 48
                                    radius: root.rSm
                                    color: memMa.containsMouse ? root.qkSurface2 : "transparent"
                                    MouseArea { id: memMa; anchors.fill: parent; hoverEnabled: true; acceptedButtons: Qt.NoButton }
                                    RowLayout {
                                        anchors.fill: parent
                                        anchors.leftMargin: Theme.spacing.small; anchors.rightMargin: Theme.spacing.small
                                        spacing: Theme.spacing.medium
                                        QkAvatar { addr: modelData; size: 30 }
                                        ColumnLayout {
                                            Layout.fillWidth: true
                                            spacing: 0
                                            QkText { text: root.nameOf(modelData) + (modelData === root.myAddress ? "  (you)" : ""); font.weight: Font.Medium }
                                            QkText { text: modelData; color: root.qkSubtle; font.pixelSize: root.fsXs; font.family: "monospace"; elide: Text.ElideMiddle; Layout.fillWidth: true }
                                        }
                                        QkBadge { text: modelData === root.st.owner ? "Owner" : "Admin"; tone: modelData === root.st.owner ? root.qkGold : root.qkTeal }
                                        QkButton {
                                            compact: true
                                            kind: "ghost"
                                            textColor: root.qkDanger
                                            text: "Remove"
                                            visible: modelData !== root.st.owner
                                            onClicked: root.act("removeAdmin", [modelData], "Could not remove the admin", function () { root.toast("Removed", "ok"); })
                                        }
                                    }
                                }
                            }
                        }

                        QkCard {
                            Layout.fillWidth: true
                            QkText { text: "Add a moderator"; font.pixelSize: root.fsLg; font.weight: Font.DemiBold }
                            QkText {
                                Layout.fillWidth: true
                                text: "Easiest: a one-time link. Whoever opens it first becomes a moderator, nothing to copy back. The link is shown once."
                                color: root.qkMuted
                                wrapMode: Text.WordWrap
                            }
                            RowLayout {
                                Layout.fillWidth: true
                                spacing: Theme.spacing.small
                                AppField {
                                    Layout.fillWidth: true
                                    readOnly: true
                                    font.family: "monospace"; font.pixelSize: root.fsSm
                                    placeholderText: "qaku://join?…&inv=… (made on click)"
                                    text: root.inviteShownFor === root.currentId ? (root.st.inviteLink || "") : ""
                                }
                                QkButton {
                                    kind: "primary"
                                    text: root.isBusy("createInvite") ? "Making…" : "Make link"
                                    enabled: !root.isBusy("createInvite")
                                    onClicked: root.act("createInvite", [], "Could not make an invite", function () { root.inviteShownFor = root.currentId; })
                                }
                                QkButton {
                                    text: "Copy"
                                    enabled: root.inviteShownFor === root.currentId && (root.st.inviteLink || "").length > 0
                                    onClicked: root.copyText(root.st.inviteLink, "Moderator link copied - send it privately")
                                }
                            }
                            Repeater {
                                model: root.pendingInvites
                                delegate: RowLayout {
                                    Layout.fillWidth: true
                                    spacing: Theme.spacing.small
                                    QkBadge { text: "unused"; tone: root.qkGold }
                                    QkText { Layout.fillWidth: true; text: "Link " + root.shortAddr(modelData); color: root.qkMuted; font.family: "monospace"; font.pixelSize: root.fsSm }
                                    QkButton { compact: true; kind: "ghost"; textColor: root.qkDanger; text: "Revoke"; onClicked: root.act("revokeInvite", [modelData], "Could not revoke the link", function () { root.toast("Link revoked", "ok"); }) }
                                }
                            }

                            QkText { text: "Or by address"; font.weight: Font.Medium; Layout.topMargin: Theme.spacing.medium }
                            QkText {
                                Layout.fillWidth: true
                                text: "Their address in THIS Q&A (they find it under Identity in their sidebar)."
                                color: root.qkMuted
                                font.pixelSize: root.fsSm
                                wrapMode: Text.WordWrap
                            }
                            RowLayout {
                                Layout.fillWidth: true
                                spacing: Theme.spacing.small
                                AppField { id: addAdminField; Layout.fillWidth: true; placeholderText: "0x…"; font.family: "monospace" }
                                QkButton {
                                    text: "Add"
                                    enabled: /^0x[0-9a-fA-F]{40}$/.test(addAdminField.text.trim()) && !root.isBusy("addAdmin")
                                    onClicked: root.act("addAdmin", [addAdminField.text.trim(), ""], "Could not add the admin",
                                                        function () { addAdminField.text = ""; root.toast("Moderator added", "ok"); })
                                }
                            }
                        }
                    }
                }
            }

            // ---- toast (overlay, bottom of the main pane) ----
            Rectangle {
                visible: root.toastText.length > 0
                anchors.horizontalCenter: parent.horizontalCenter
                anchors.bottom: parent.bottom
                anchors.bottomMargin: Theme.spacing.xlarge
                width: Math.min(parent.width - 2 * Theme.spacing.xlarge, toastLbl.implicitWidth + 2 * Theme.spacing.large)
                radius: root.rMd
                color: "#232327"
                border.color: root.toastKind === "ok" ? root.qkTeal : root.qkDanger; border.width: 1
                implicitHeight: toastLbl.implicitHeight + 2 * Theme.spacing.medium
                QkText {
                    id: toastLbl
                    anchors.left: parent.left; anchors.right: parent.right
                    anchors.verticalCenter: parent.verticalCenter
                    anchors.margins: Theme.spacing.large
                    text: root.toastText
                    color: root.toastKind === "ok" ? root.qkTeal : root.qkDanger
                    wrapMode: Text.WordWrap
                    horizontalAlignment: Text.AlignHCenter
                }
            }
        }
    }

    // =================================================================
    // ============== Plan a day (dialog, above everything) ============
    // =================================================================
    Rectangle {
        visible: root.planOpen
        anchors.fill: parent
        z: 900
        color: "#b3000000"
        MouseArea { anchors.fill: parent; hoverEnabled: true }
        QkCard {
            id: planCard
            anchors.centerIn: parent
            width: Math.min(parent.width - 2 * Theme.spacing.xxlarge, 820)
            height: Math.min(parent.height - 2 * Theme.spacing.xxlarge, implicitHeight)
            pad: Theme.spacing.xlarge
            color: root.qkSurface

            RowLayout {
                Layout.fillWidth: true
                ColumnLayout {
                    Layout.fillWidth: true
                    spacing: 2
                    QkText { text: root.planResult ? "Your day is ready" : "Plan a day"; font.pixelSize: root.fsXl; font.weight: Font.Bold }
                    QkText {
                        Layout.fillWidth: true
                        text: root.planResult ? "Each Q&A opens and closes by itself. Send each talk's link to its audience; moderator links make a co-host an admin (first to open it)."
                                              : "One Q&A per talk. Each opens and closes by itself at its times, so you can set up the whole day now and forget about it."
                        color: root.qkMuted
                        wrapMode: Text.WordWrap
                    }
                }
            }

            // ---------- the form ----------
            RowLayout {
                visible: !root.planResult
                Layout.fillWidth: true
                spacing: Theme.spacing.small
                QkText { text: "Day"; color: root.qkMuted }
                AppField { id: planDay; Layout.preferredWidth: 132; placeholderText: "YYYY-MM-DD"; font.family: "monospace"; onTextChanged: root.planRev++ }
                QkLink { text: "Today"; onClicked: planDay.text = root.dateStr(Date.now()) }
                QkLink { text: "Tomorrow"; onClicked: planDay.text = root.dateStr(Date.now() + 86400000) }
                Item { Layout.fillWidth: true }
                QkChip { text: "Rows"; selected: root.planMode === "rows"; onClicked: { root.planMode = "rows"; root.planRev++; } }
                QkChip { text: "Paste a list"; selected: root.planMode === "paste"; onClicked: { root.planMode = "paste"; root.planRev++; } }
            }

            // rows
            ColumnLayout {
                visible: !root.planResult && root.planMode === "rows"
                Layout.fillWidth: true
                spacing: Theme.spacing.small
                RowLayout {
                    Layout.fillWidth: true
                    spacing: Theme.spacing.small
                    QkLabel { text: "START"; Layout.preferredWidth: 72 }
                    QkLabel { text: "END"; Layout.preferredWidth: 72 }
                    QkLabel { text: "TITLE"; Layout.fillWidth: true; Layout.preferredWidth: 3 }
                    QkLabel { text: "DESCRIPTION"; Layout.fillWidth: true; Layout.preferredWidth: 2 }
                    Item { Layout.preferredWidth: root.ctlH }
                }
                ListView {
                    id: planList
                    Layout.fillWidth: true
                    Layout.preferredHeight: Math.min(contentHeight, 6 * (root.ctlH + Theme.spacing.small))
                    clip: true
                    spacing: Theme.spacing.small
                    model: planRows
                    delegate: RowLayout {
                        id: prow
                        required property int index
                        required property string title
                        required property string desc
                        required property string start
                        required property string end
                        width: planList.width
                        spacing: Theme.spacing.small
                        AppField { Layout.preferredWidth: 72; text: prow.start; placeholderText: "09:00"; font.family: "monospace"; onTextEdited: root.setPlanRow(prow.index, "start", text) }
                        AppField { Layout.preferredWidth: 72; text: prow.end; placeholderText: "09:45"; font.family: "monospace"; onTextEdited: root.setPlanRow(prow.index, "end", text) }
                        AppField { Layout.fillWidth: true; Layout.preferredWidth: 3; text: prow.title; placeholderText: "Talk title"; onTextEdited: root.setPlanRow(prow.index, "title", text) }
                        AppField { Layout.fillWidth: true; Layout.preferredWidth: 2; text: prow.desc; placeholderText: "Speaker, room…"; onTextEdited: root.setPlanRow(prow.index, "desc", text) }
                        QkButton {
                            kind: "ghost"; textColor: root.qkMuted; text: "×"; implicitWidth: root.ctlH
                            enabled: planRows.count > 1
                            onClicked: { var i = prow.index; Qt.callLater(function () { root.removePlanRow(i); }); }
                        }
                    }
                }
                QkLink { text: "+ Add a talk"; onClicked: root.addPlanRow() }
            }

            // paste
            ColumnLayout {
                visible: !root.planResult && root.planMode === "paste"
                Layout.fillWidth: true
                spacing: Theme.spacing.small
                QkText {
                    Layout.fillWidth: true
                    text: "One talk per line: start-end title, then an optional | description. A line with no times at all gets no schedule."
                    color: root.qkMuted
                    font.pixelSize: root.fsSm
                    wrapMode: Text.WordWrap
                }
                QkArea {
                    id: planPaste
                    Layout.fillWidth: true
                    implicitHeight: 160
                    placeholderText: "09:00-09:45 Opening keynote | Jane Doe\n10:00-10:30 Scaling local-first apps\n10:45-11:30 Panel: privacy by default"
                }
            }

            // summary + options
            RowLayout {
                visible: !root.planResult
                Layout.fillWidth: true
                Layout.topMargin: Theme.spacing.small
                spacing: Theme.spacing.small
                QkChip { text: (root.planModLinks ? "✓ " : "") + "Moderator link for each Q&A"; selected: root.planModLinks; onClicked: root.planModLinks = !root.planModLinks }
                QkChip { text: (root.planModeration ? "✓ " : "") + "Moderated"; selected: root.planModeration; onClicked: root.planModeration = !root.planModeration }
                Item { Layout.fillWidth: true }
                QkText {
                    text: root.planPreview.error ? "" : (root.planPreview.rooms.length + (root.planPreview.rooms.length === 1 ? " Q&A" : " Q&As"))
                    color: root.qkMuted
                }
            }
            RowLayout {
                visible: !root.planResult
                Layout.fillWidth: true
                spacing: Theme.spacing.small
                QkText {
                    Layout.fillWidth: true
                    text: root.planError || (root.planPreview.error && root.planPreview.error !== "Add at least one room" ? root.planPreview.error : "")
                    color: root.planError ? root.qkDanger : root.qkGold
                    font.pixelSize: root.fsSm
                    wrapMode: Text.WordWrap
                }
                QkButton { text: "Cancel"; onClicked: root.planOpen = false }
                QkButton {
                    kind: "primary"
                    text: root.planBusy ? "Creating…" : (root.planPreview.error ? "Create" : ("Create " + root.planPreview.rooms.length + (root.planPreview.rooms.length === 1 ? " Q&A" : " Q&As")))
                    enabled: !root.planBusy && !root.planPreview.error
                    onClicked: root.submitPlan()
                }
            }

            // ---------- the result ----------
            ListView {
                id: planResList
                visible: !!root.planResult
                Layout.fillWidth: true
                Layout.preferredHeight: Math.min(contentHeight, 360)
                clip: true
                spacing: Theme.spacing.small
                model: root.planResult ? root.planResult.rooms : []
                delegate: Rectangle {
                    width: planResList.width
                    radius: root.rSm
                    color: root.qkBg
                    border.width: 1; border.color: root.qkBorder
                    implicitHeight: resRow.implicitHeight + 2 * Theme.spacing.medium
                    readonly property var full: {
                        for (var i = 0; i < root.sessions.length; i++) if (root.sessions[i].id === modelData.id) return root.sessions[i];
                        return null;
                    }
                    RowLayout {
                        id: resRow
                        anchors.left: parent.left; anchors.right: parent.right; anchors.verticalCenter: parent.verticalCenter
                        anchors.margins: Theme.spacing.medium
                        spacing: Theme.spacing.medium
                        ColumnLayout {
                            Layout.fillWidth: true
                            spacing: 2
                            QkText { Layout.fillWidth: true; text: modelData.title; font.weight: Font.Medium; elide: Text.ElideRight }
                            QkText {
                                Layout.fillWidth: true
                                text: parent.parent.parent.full && parent.parent.parent.full.opensAt
                                      ? (root.fmtWhen(parent.parent.parent.full.opensAt) + (parent.parent.parent.full.closesAt ? (" – " + Qt.formatTime(new Date(parent.parent.parent.full.closesAt), "HH:mm")) : ""))
                                      : "No schedule"
                                color: root.qkMuted
                                font.pixelSize: root.fsSm
                            }
                        }
                        QkButton { compact: true; text: "Copy link"; onClicked: root.copyText(modelData.shareUri, "Link for “" + modelData.title + "” copied") }
                        QkButton { compact: true; visible: !!modelData.inviteLink; text: "Moderator link"; onClicked: root.copyText(modelData.inviteLink, "Moderator link for “" + modelData.title + "” copied - send it privately") }
                    }
                }
            }
            RowLayout {
                visible: !!root.planResult
                Layout.fillWidth: true
                spacing: Theme.spacing.small
                QkButton { text: "Copy all links"; onClicked: root.copyText(root.planLinksText(false), "All links copied") }
                QkButton {
                    visible: root.planLinksText(true).length > 0
                    text: "Copy all moderator links"
                    onClicked: root.copyText(root.planLinksText(true), "Moderator links copied - send them privately")
                }
                Item { Layout.fillWidth: true }
                QkButton { kind: "primary"; text: "Done"; onClicked: { root.planOpen = false; root.planResult = null; } }
            }
            QkText {
                visible: !!root.planResult
                Layout.fillWidth: true
                text: "Moderator links are shown only now. To keep the rooms reachable while you're away, leave this Basecamp running, or give all the links to a hub (Join → paste them all)."
                color: root.qkSubtle
                font.pixelSize: root.fsSm
                wrapMode: Text.WordWrap
            }
        }
    }

    // ---- join several (dialog) ----
    Rectangle {
        visible: root.joinOpen
        anchors.fill: parent
        z: 900
        color: "#b3000000"
        MouseArea { anchors.fill: parent; hoverEnabled: true }   // swallow clicks; Cancel closes
        QkCard {
            anchors.centerIn: parent
            width: Math.min(parent.width - 2 * Theme.spacing.xxlarge, 600)
            pad: Theme.spacing.xlarge
            QkText { text: "Join several Q&As"; font.pixelSize: root.fsXl; font.weight: Font.Bold }
            QkText {
                Layout.fillWidth: true
                text: "Paste everything the organiser sent: links (qaku://join?…) or secrets, with or without titles around them. Moderator links work too."
                color: root.qkMuted
                wrapMode: Text.WordWrap
            }
            QkArea { id: joinMany; Layout.fillWidth: true; implicitHeight: 160; placeholderText: "Opening keynote\nqaku://join?s=…\n\nPanel\nqaku://join?s=…" }
            RowLayout {
                Layout.fillWidth: true
                spacing: Theme.spacing.small
                QkText { Layout.fillWidth: true; text: root.joinResult; color: root.qkDanger; font.pixelSize: root.fsSm; wrapMode: Text.WordWrap }
                QkButton { text: "Cancel"; onClicked: root.joinOpen = false }
                QkButton { kind: "primary"; text: root.joinBusy ? "Joining…" : "Join all"; enabled: !root.joinBusy && joinMany.text.trim().length > 0; onClicked: root.submitJoinMany() }
            }
        }
    }

    // ---- delete confirmation (Q&A or poll) ----
    Rectangle {
        visible: root.confirmDeleteId.length > 0
        anchors.fill: parent
        z: 1000
        color: "#b3000000"
        MouseArea { anchors.fill: parent; hoverEnabled: true }   // swallow clicks; Cancel closes
        QkCard {
            anchors.centerIn: parent
            width: Math.min(parent.width - 4 * Theme.spacing.large, 440)
            pad: Theme.spacing.xlarge
            QkText {
                Layout.fillWidth: true
                text: root.confirmDeleteKind === "poll" ? "Delete this poll?" : "Delete this Q&A?"
                font.pixelSize: root.fsLg; font.weight: Font.Bold
            }
            QkText {
                Layout.fillWidth: true
                text: root.confirmDeleteKind === "poll"
                      ? "“" + root.confirmDeleteTitle + "” and its votes will be deleted for everyone in this Q&A. This can't be undone."
                      : "“" + root.confirmDeleteTitle + "” will be removed from this device. Others keep their copy. This can't be undone."
                color: root.qkMuted
                wrapMode: Text.WordWrap
            }
            RowLayout {
                Layout.fillWidth: true
                Layout.topMargin: Theme.spacing.small
                spacing: Theme.spacing.small
                Item { Layout.fillWidth: true }
                QkButton { text: "Cancel"; onClicked: root.confirmDeleteId = "" }
                QkButton { kind: "danger"; text: "Delete"; onClicked: root.doDelete() }
            }
        }
    }
}

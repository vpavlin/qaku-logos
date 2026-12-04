#pragma once
// QakuCoreImpl - the QAKU engine + sync as a Logos CORE module (universal
// authoring). It owns one append-only event log PER SESSION, folds each through
// the shared std-only engine (qaku_engine.hpp), drives all Q&A mutations, and
// syncs every session over the loam_core facade using SDS Reliable Channels. It runs
// BOTH standalone under logoscore (the always-on hub) AND behind the desktop
// `qaku` ui_qml view, which calls these methods and renders snapshot() - ONE
// implementation of the engine/sync, no ui/hub drift.
//
// Multi-session model (mirrors KYM's multi-budget core): a "session" is a Q&A
// (its own secret -> identity -> topic -> log -> role). A device holds several at
// once (m_sessions); it renders/edits the CURRENT one (cur()); ALL of them sync
// in the background. snapshot() returns the session LIST plus the current
// session's full detail + its shareable secret. Privacy = who you share a
// session's secret with.
//
// Rules honored (see the basecamp + multiwriter-sync skills):
//  - public methods return std::string (never int/bool - the dispatcher .dump()s);
//  - read state is delivered as a dispatchable snapshot() ACTION (getters are
//    dropped from the generated dep-caller) PLUS a stateChanged event;
//  - <=4 args per method; structured payloads pass as ONE JSON string;
//  - NO trailing // comments on a declaration line (the glue drops such methods);
//  - ASCII-only (a non-ASCII char stops the interface generator).
#include <string>
#include <vector>
#include <set>
#include <map>
#include <functional>
#include <mutex>
#include <memory>

class QTimer;
#include "overlay_server.h"
#include "logos_module_context.h"
#include "qaku_engine.hpp"
#include "logos_sync/catchup.hpp"
#include "logos_sync/pace.hpp"
#include "qaku_crypto.hpp"
#include "qaku_identity.hpp"
#include "qaku_wire_std.hpp"
#include "qaku_persist_std.hpp"

class QakuCoreImpl : public LogosModuleContext {
public:
    ~QakuCoreImpl() override;

    // --- read surface (dispatchable actions; the UI polls snapshot on a Timer) ---
    std::string snapshot();
    std::string status();
    std::string fingerprint();

    // --- sharing (QR + URI carrying the current session's secret) ---
    std::string shareUri();
    std::string shareQr();

    // --- multi-session lifecycle ---
    std::string createSession(std::string title, std::string description);
    std::string joinSession(std::string secretHex);
    // Several links or codes at once (one per line or separated by spaces): a moderator or a hub
    // joining a whole day. Returns {ok, joined, failed}; the selected session stays selected.
    std::string joinLinks(std::string text);
    // Plan a day: {"rooms":[{"title","description","opensAt","closesAt"}], "moderatorLinks":bool,
    // "moderationEnabled":bool}. Times are ms since 1970 (0 or absent = none). Nothing is created unless
    // every row is valid. Returns {ok, rooms:[{id,title,shareUri,inviteLink}]}; invite links are shown once.
    std::string createSessions(std::string planJson);
    std::string switchSession(std::string id);
    std::string deleteSession(std::string id);
    std::string listSessions();

    // --- current-session config / admins ---
    // Any of {"title","description","enabled","moderationEnabled","opensAt","closesAt"} (docs/adr/0002).
    std::string setConfig(std::string patchJson);
    std::string addAdmin(std::string memberId, std::string name);
    std::string removeAdmin(std::string memberId);
    // Moderator invite tickets (docs/adr/0001). createInvite puts snapshot().inviteLink: a one-time
    // qaku://join?s=...&inv=... link; whoever opens it first becomes an admin. Owner/admin only.
    std::string createInvite();
    std::string revokeInvite(std::string ticket);

    // --- questions (operate on the current session) ---
    std::string addQuestion(std::string content);
    std::string editQuestion(std::string questionId, std::string content);
    std::string deleteQuestion(std::string questionId);
    std::string upvoteQuestion(std::string questionId, std::string up);
    std::string upvoteAnswer(std::string answerId, std::string up);

    // --- answers + moderation (owner/admin) ---
    std::string postAnswer(std::string questionId, std::string content);
    std::string acceptAnswer(std::string questionId, std::string answerId, std::string accepted);
    std::string moderate(std::string questionId, std::string hidden);

    // --- stream overlay selection (LOCAL presentation state, never broadcast) ---
    // on = "true"/"false". Picks which questions the OBS overlay shows.
    std::string setOnStream(std::string questionId, std::string on);
    std::string clearOnStream();

    // --- polls ---
    // optionsJson = ["Yes","No"] or [{"id":"o1","title":"Yes"},...] (ids minted when missing;
    // >= 2 non-empty options). active = "true"/"false". settingsJson = {"title":"...",
    // "results":"always"|"afterVote"} ("" or {} = untitled, results always). Owner/admin only.
    std::string createPoll(std::string question, std::string optionsJson, std::string active, std::string settingsJson);
    std::string setPollActive(std::string pollId, std::string active);
    std::string deletePoll(std::string pollId);
    // One live vote per identity (a later vote replaces ours); ignored while the poll is closed.
    std::string votePoll(std::string pollId, std::string optionId);

    // --- sync / pairing ---
    std::string setSecret(std::string secretHex);
    std::string setDeviceId(std::string deviceId);
    std::string setName(std::string name);

    // --- OBS stream overlay (a loopback HTTP page for a Browser Source) ---
    // patchJson merges {"enabled":bool,"port":int} over the persisted config.
    std::string setOverlay(std::string patchJson);
    std::string ingestSealed(std::string sealedHex);
    std::string resync();

protected:
    void onContextReady() override;

logos_events:
    void stateChanged(const std::string& snapshotJson);
    void statusChanged(const std::string& status);

private:
    // Per-session state. Everything belonging to ONE Q&A lives here; qaku_core
    // holds several at once (m_sessions), renders/edits the "current" one (cur()),
    // and syncs ALL of them in the background.
    struct Session {
        std::string id;
        std::vector<qaku::Event> log;
        std::set<std::string> ids;
        qaku::Identity identity;       // .secret holds the raw 32-byte pairing code
        std::string topic;
        std::string fingerprint;
        std::string dir;               // on-disk dir (m_dataDir + "/" + id); "" = not persisting
        bool haveKey = false;
        bool subscribed = false;
        // The untouched default slot (random secret, never created/joined into). Only a
        // fresh slot may be reused by createSession/joinSession. Persisted in sessions.json.
        bool fresh = false;
        // Question ids the host has put on the stream overlay. Deliberately NOT an
        // event: this is a local presentation choice, and pushing it through the log
        // would broadcast the host's stream direction to every participant.
        std::set<std::string> onStream;
        long long wall = 0, ctr = 0;
        // Identity (docs/adr/0001). idMode: "device" = sign.key (rooms from before identities, or
        // no Loam root); "loam" = loam_core's identity for ("qaku", topic hash), unlinkable across
        // rooms; "" = new room, deciding (waiting for loam_core.hdStatus). Persisted in identity.json
        // once decided, never switched.
        std::string idMode;
        std::string idAddress, idPub;   // the Loam identity (empty until hdIdentity answered)
        std::string idError;            // why our events are waiting (locked / no answer), "" = fine
        // Our events waiting for a Loam signature, in authoring order (persisted in outbox.json).
        std::vector<qaku::Event> outbox;
        std::map<std::string, std::string> claimKeys;   // outbox member.claim id -> ticket key hex
        // When to open a catch-up round, and events asked for / served a moment ago (loam-sync ADR 0021).
        logos_sync::catchup::Pacer pace;
        logos_sync::catchup::Recent asked, served;
        long long paceResetMs = 0;
        bool signing = false;           // one hdIdentity/hdSign in flight for this session
        std::string inviteLink;         // the invite link made last (shown once, never persisted)
    };

    // event builders + per-session helpers
    qaku::HLC nextHlc(Session& s);
    void pushEvent(Session& s, qaku::Event e, bool broadcast);   // by value: signed in place when broadcast
    void commitOwn(Session& s, const qaku::Event& e);            // append + persist + send our signed event
    // identity (docs/adr/0001)
    std::string roomIdOf(const Session& s) const;                // the topic hash = Loam context + invite room id
    std::string addrOf(const Session& s) const;                  // our author address in s ("" while unresolved)
    nlohmann::json foldOf(const Session& s) const;
    void finalizeForAuthor(Session& s, qaku::Event& e, const std::string& addr);
    void pumpIdentity(const std::string& sessionId);
    void pumpAllIdentities();
    void queryHdStatus();
    void saveIdentity(Session& s);
    void loadIdentity(Session& s);
    void saveOutbox(Session& s);
    void loadOutbox(Session& s);
    void onLoop(std::function<void()> fn);
    // Receive-path debounce: mark a session dirty + arm m_flushTimer; flushDirty persists
    // each dirty session once and publishes state once per burst.
    void scheduleFlush(Session& s);
    void flushDirty();
    std::string adminGuard();
    std::string guestPhaseGuard();   // guests: only while the Q&A is open

    void publishState();
    void setStatus(const std::string& s);

    // session registry
    std::string newSessionId();
    Session& newSessionEntry();
    void loadOrCreateSecret();
    Session& cur();
    // on-disk persistence (see qaku_persist_std.hpp). All guard on !m_dataDir.empty().
    void setupDataDir();
    void loadSessions();                 // read sessions.json + each pair.key/log.json (or first-run create)
    void saveSessions();                 // persist the registry (ids, titles, current)
    void savePersistedLog(Session& s);   // rewrite s.dir/log.json
    void loadPersistedLog(Session& s);   // merge s.dir/log.json into s.log (multi-instance safe)
    const Session& cur() const;
    Session* sessionForTopic(const std::string& t);

    // delivery (all calls async / fire-and-forget - a synchronous send on the
    // event-loop thread freezes the module on the IPC timeout).
    void bootstrapDelivery();
    void joinTransport(Session& s);
    void joinAllTransports();
    void ingestPayload(const std::string& contentTopic, const std::string& payloadB64, bool channelPath = true);
    bool openAndPush(Session& s, const std::string& sealed);
    void sealAndSend(Session& s, const qaku::Event& e);
    void sealAndSendJson(Session& s, const nlohmann::json& msg);   // seal+send a control frame (RBSR fp/ids/need) with an ephemeral nonce
    void catchupRound(Session& s);                                  // RBSR: publish a bounded fp so a peer reconciles the exact delta
    void paceReset(Session& s);                                     // rounds are frequent again (joined, connected, selected)
    std::string applyInvite(Session& s);                            // push a member.invite, return its one-time link
    bool deliverySend(const std::string& topic, const std::string& sealedB64);   // true iff dispatched to the channel
    void applySecret(Session& s, const qaku::Bytes& secret, bool persist);

    // --- state ---
    std::map<std::string, Session> m_sessions;   // id -> session
    std::vector<std::string> m_order;            // ids in display order
    std::string m_current;                       // the selected session's id
    std::string m_dataDir;                       // ROOT (~/.qaku-core); each session at <root>/<id>
    bool m_deliveryStarting = false;
    // loam_core receive+status handlers are registered once (not per bootstrap retry).
    bool m_loamWired = false;

    std::string m_deviceId = "qaku-core";   // TRANSPORT sender-id (SDS senderId / SYNC_REQ from)
    // Authorship identity — a persisted secp256k1 key; m_myAddress is the "0x…" address
    // used as hlc.dev on every event we author (parity with mobile), so owner/admin gating
    // lines up across platforms. Distinct from m_deviceId (which is just the transport id).
    qaku::SignId m_signId;
    std::string m_myAddress;
    std::string m_myName;          // display name (pseudonym); authored as profile.set per session
    // loam_core HD root (docs/adr/0001): unknown until hdStatus answers; then exists or not.
    bool m_hdKnown = false, m_hdExists = false, m_hdQuerying = false;
    int m_hdFailures = 0;          // consecutive failed hdStatus calls (3 = treat as "no Loam")
    void loadOrCreateSignKey();
    void emitProfileSet(Session& s);   // author a profile.set (our display name) into a keyed session
    std::string m_snapshot = "{}";
    std::string m_status = "Starting...";
    bool m_nodeReady = false;
    // Event ids we AUTHORED but haven't dispatched to the reliable channel yet ("queued").
    // Durable (<dataDir>/unpublished.json). Cleared when sealAndSend hands the event to the
    // channel while connected — desktop delivery exposes no mesh/ACK signal, so "published"
    // here means "sent to the channel", the best available on this platform. See mobile
    // sessions.ts (unconfirmed) for the store/mesh-confirmed counterpart.
    std::set<std::string> m_unpublished;
    void saveUnpublished();
    void loadUnpublished();

    // diagnostic counters (surfaced in snapshot, per logos-distributed-debugging)
    long m_rxRaw = 0, m_rxSeen = 0, m_rxOpened = 0, m_rxOpenFail = 0, m_rxNew = 0, m_rxDup = 0, m_txTotal = 0;

    // --- OBS overlay ---
    // The server publishes overlayPayload(), a REDUCED projection. It must never
    // be handed m_snapshot: that carries `secret`/`shareUri`, i.e. write access to
    // the Q&A, and the overlay port is unauthenticated by design.
    std::unique_ptr<OverlayServer> m_overlay;
    bool m_overlayEnabled = false;
    unsigned short m_overlayPort = 7337;
    std::string m_overlayError;
    long long m_rev = 0;               // bumped per publishState; the page re-renders only when it moves
    std::string overlayPayload();
    void loadOverlayConfig();
    void loadOnStream(Session& s);
    void saveOnStream(Session& s);
    void saveOverlayConfig();
    void applyOverlayConfig();         // start/stop the listener to match m_overlayEnabled

    std::recursive_mutex m_mtx;
    QTimer* m_hubTimer = nullptr;
    QTimer* m_flushTimer = nullptr;              // single-shot 200 ms receive flush (see scheduleFlush)
    std::set<std::string> m_dirty;               // session ids with received-but-unflushed events
    // Anti-storm throttles (ms since epoch of the last full-log re-serve). The
    // periodic hub resync and on-demand SYNC_REQ both re-broadcast the whole log;
    // without gating they amplified into a shard flood.
    int64_t m_lastPeriodicReserveMs = 0;   // resync() from the view or CLI: 10 s min gap
    int m_tick = 0;                        // 5 s timer ticks
    int64_t m_lastSyncReserveMs = 0;       // SYNC_REQ driven — 3s min gap (still responsive)
};

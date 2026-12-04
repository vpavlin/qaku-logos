// QakuCoreImpl implementation. The engine/crypto/wire are the std-only headers
// (qaku_engine.hpp etc., byte-parity with the JS reference). This file wires the
// multi-session mutation API + the loam_core transport facade (which owns the
// delivery node + SDS Reliable Channels, and future ble_mesh), routing incoming
// messages to the session that owns the topic.
//
// Every delivery call is async / fire-and-forget (a synchronous send on the
// event-loop thread freezes the module on the IPC timeout).
#include "qaku_core_impl.h"
#include "logos_sdk.h"   // umbrella: LogosModules + LogosMap(nlohmann::json) + StdLogosResult
#include "qrcodegen.hpp"  // vendored Nayuki QR encoder (the host qr core is unreachable from a pure-QML view)
#include "logos_sync/catchup.hpp"  // RBSR recursive set-reconciliation catch-up (replaces the whole-log SYNC_REQ flood)
#include <QTimer>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cctype>
#include <algorithm>

using qaku::json;
using qaku::Event;

// Serialize a snapshot/state without ever throwing: a string that is not valid UTF-8
// (e.g. a name cut mid-character by an older build) is replaced with U+FFFD instead of
// making json::dump throw "incomplete UTF-8 string" out of publishState.
static std::string safeDump(const json& j) {
    return j.dump(-1, ' ', false, json::error_handler_t::replace);
}

static long long nowMs() {
    return std::chrono::duration_cast<std::chrono::milliseconds>(
        std::chrono::system_clock::now().time_since_epoch()).count();
}
static std::string hex(const qaku::Bytes& b){ return qaku::toHex(b.data(), b.size()); }
static qaku::Bytes fromHex(const std::string& s){ qaku::Bytes b; for (size_t i=0;i+1<s.size();i+=2) b.push_back((uint8_t)std::stoi(s.substr(i,2), nullptr, 16)); return b; }
// Minimal base64 (the FFI wants base64 at the channelSend boundary).
static const char* kB64T = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
static std::string b64(const qaku::Bytes& in){ std::string o; int val=0,bits=-6; for(uint8_t c:in){val=(val<<8)+c;bits+=8;while(bits>=0){o+=kB64T[(val>>bits)&0x3F];bits-=6;}} if(bits>-6)o+=kB64T[((val<<8)>>(bits+8))&0x3F]; while(o.size()%4)o+='='; return o; }
static std::string b64decode(const std::string& in){ std::vector<int> T(256,-1); for(int i=0;i<64;i++) T[(unsigned char)kB64T[i]]=i; std::string o; int val=0,bits=-8; for(unsigned char c:in){ if(T[c]==-1) break; val=(val<<6)+T[c]; bits+=6; if(bits>=0){ o.push_back(char((val>>bits)&0xFF)); bits-=8; } } return o; }

// A 64-hex string is a valid session secret (32 bytes).
static bool isHex64(const std::string& s){ if (s.size()!=64) return false; for (char c : s) { if (!((c>='0'&&c<='9')||(c>='a'&&c<='f')||(c>='A'&&c<='F'))) return false; } return true; }
// The shareable pairing artifact: qaku://join?s=<64-hex secret> - the secret IS
// the password (it derives BOTH the Waku topic AND the AEAD payload key), so the
// URI carries everything a phone/peer needs to join and decrypt, exactly like the
// original qaku's password-in-URL. Accept a raw 64-hex secret OR this URI.
static const char* kShareScheme = "qaku://join?s=";
// A moderator invite link appends the one-time ticket key: qaku://join?s=<secret>&inv=<key>
// (docs/adr/0001). Returns the secret; the ticket key (if any) goes to *inv.
static std::string parseJoinLink(const std::string& in, std::string* inv) {
    if (inv) inv->clear();
    if (in.rfind("qaku://", 0) != 0) return in;
    auto q = in.find('?');
    std::string query = q == std::string::npos ? std::string() : in.substr(q + 1), secret;
    size_t i = 0;
    while (i <= query.size()) {
        size_t amp = query.find('&', i); if (amp == std::string::npos) amp = query.size();
        std::string kv = query.substr(i, amp - i);
        auto eq = kv.find('=');
        std::string k = kv.substr(0, eq), v = eq == std::string::npos ? std::string() : kv.substr(eq + 1);
        if (k == "s") secret = v; else if (k == "inv" && inv) *inv = v;
        i = amp + 1;
    }
    return secret;
}
static std::string stripShareUri(const std::string& in) { return parseJoinLink(in, nullptr); }
// Loam calls (hdStatus / hdIdentity / hdSign) always carry an explicit deadline.
static const int kLoamCallTimeoutMs = 15000;
static const char* kAppId = "qaku";
static std::string trim(const std::string& s){ size_t a=s.find_first_not_of(" \t\r\n"); if (a==std::string::npos) return ""; size_t b=s.find_last_not_of(" \t\r\n"); return s.substr(a, b-a+1); }
static std::string lower(std::string s){ for (auto& c : s) c = (char)tolower((unsigned char)c); return s; }

// role of this device in a session's fold: "owner" | "admin" | "guest" | "new".
static std::string roleFor(const std::vector<qaku::Event>& log, const std::string& dev, const std::string& roomId) {
    auto adm = qaku::admitEvents(log, roomId);
    if (!adm.isSession) return "new";
    if (adm.owner == dev) return "owner";
    for (auto& a : adm.admins) if (a == dev) return "admin";
    return "guest";
}

QakuCoreImpl::~QakuCoreImpl() {
    m_overlay.reset();
    if (m_hubTimer) { m_hubTimer->stop(); m_hubTimer->deleteLater(); m_hubTimer = nullptr; }
    if (m_flushTimer) { m_flushTimer->stop(); m_flushTimer->deleteLater(); m_flushTimer = nullptr; }
    // Persist any received-but-not-yet-flushed events (the debounce window).
    for (const auto& id : m_dirty) { auto it = m_sessions.find(id); if (it != m_sessions.end()) { try { savePersistedLog(it->second); } catch (...) {} } }
}

// ---- session registry ------------------------------------------------------
QakuCoreImpl::Session& QakuCoreImpl::cur() { return m_sessions[m_current]; }
const QakuCoreImpl::Session& QakuCoreImpl::cur() const {
    auto it = m_sessions.find(m_current);
    static const Session kEmpty{};
    return it == m_sessions.end() ? kEmpty : it->second;
}
QakuCoreImpl::Session* QakuCoreImpl::sessionForTopic(const std::string& t) {
    for (auto& kv : m_sessions) if (kv.second.haveKey && kv.second.topic == t) return &kv.second;
    return nullptr;
}
// Boolean string args from the view / CLI: "false", "0", "no", "off" (any case, trimmed) are false;
// anything else — including "" (the old default) — is true. Matching only the exact "false" made a CLI or a stray space flip a
// close/unvote into its opposite.
static bool argTrue(std::string v) {
    auto b = v.find_first_not_of(" \t\r\n\""), e = v.find_last_not_of(" \t\r\n\"");
    v = (b == std::string::npos) ? std::string() : v.substr(b, e - b + 1);
    for (auto& c : v) c = (char)std::tolower((unsigned char)c);
    return !(v == "false" || v == "0" || v == "no" || v == "off");
}

std::string QakuCoreImpl::newSessionId() {
    qaku::Bytes r(6); RAND_bytes(r.data(), 6); return "s" + qaku::toHex(r.data(), 6);
}
// Create an entry with a fresh random secret and make it the current session.
QakuCoreImpl::Session& QakuCoreImpl::newSessionEntry() {
    std::string id = newSessionId();
    Session& s = m_sessions[id];
    s.id = id;
    s.dir = m_dataDir.empty() ? std::string() : (m_dataDir + "/" + id);
    m_order.push_back(id);
    qaku::Bytes secret(32); RAND_bytes(secret.data(), 32);
    applySecret(s, secret, true);   // writes pair.key
    s.fresh = true;                 // untouched: createSession/joinSession may claim it
    m_current = id;
    saveSessions();
    return s;
}
// On load: seed a single default session (env QAKU_SECRET or a fresh key). This
// is the in-place migration of the old single-session core into the map, and (with
// persistence) the first-run path that puts the default session on disk.
void QakuCoreImpl::loadOrCreateSecret() {
    Session& s = newSessionEntry();
    if (const char* e = std::getenv("QAKU_SECRET")) {
        try { applySecret(s, fromHex(e), true); } catch (...) {}
    }
}

// Load (or first-run generate + persist) this device's secp256k1 signing key. m_myAddress
// becomes the author identity on every event we write. Env QAKU_SIGN_KEY (64-hex) pins it
// for tests/hub. Key stored raw (32B) at <dataDir>/sign.key.
void QakuCoreImpl::loadOrCreateSignKey() {
    qaku::Bytes priv;
    if (const char* e = std::getenv("QAKU_SIGN_KEY")) { qaku::Bytes b = qaku::fromHex(e); if (b.size() == 32) priv = b; }
    if (priv.empty() && !m_dataDir.empty()) {
        std::ifstream f(m_dataDir + "/sign.key", std::ios::binary);
        if (f) { std::string s((std::istreambuf_iterator<char>(f)), std::istreambuf_iterator<char>()); if (s.size() == 32) priv.assign(s.begin(), s.end()); }
    }
    if (priv.size() == 32) m_signId = qaku::identityFromPriv(priv);
    if (!m_signId.valid) {
        m_signId = qaku::generateIdentity();
        if (!m_dataDir.empty() && m_signId.valid) {
            std::ofstream f(m_dataDir + "/sign.key", std::ios::binary | std::ios::trunc);
            if (f) f.write((const char*)m_signId.priv.data(), 32);
        }
    }
    m_myAddress = m_signId.valid ? m_signId.address : m_deviceId;
}

// --- on-disk persistence (mirrors KYM's per-budget layout) ------------------
// Writable data dir: env QAKU_CORE_DATA (hub/tests) else $HOME/.qaku-core. Each
// session lives in <root>/<id> (pair.key + log.json); the registry is
// <root>/sessions.json. Empty m_dataDir = no persistence (all writers guard on it).
void QakuCoreImpl::setupDataDir() {
    std::string dir;
    if (const char* d = std::getenv("QAKU_CORE_DATA")) dir = d;
    else if (const char* h = std::getenv("HOME")) dir = std::string(h) + "/.qaku-core";
    if (dir.empty()) return;
    m_dataDir = qaku::persist::ensureDir(dir) ? dir : std::string();
}

void QakuCoreImpl::savePersistedLog(Session& s) { qaku::persist::writeLog(s.dir, s.log); }

// Merge the on-disk log into s.log. Multi-instance safety: Basecamp can run more
// than one qaku_core instance behind a ui plugin (distinct instance ids) sharing
// the same data dir; merging disk in BEFORE we append means a stale in-memory
// instance can't clobber another instance's events. Dedup by id + HLC sort make
// the merge order-independent. No-op when not persisting.
void QakuCoreImpl::loadPersistedLog(Session& s) {
    if (s.dir.empty()) return;
    std::vector<Event> disk = qaku::persist::readLog(s.dir);
    if (disk.empty()) return;
    s.log = qaku::mergeEvents(s.log, disk);
    s.ids.clear();
    for (auto& e : s.log) {
        s.ids.insert(e.id);
        if (e.hlc.wall > s.wall) { s.wall = e.hlc.wall; s.ctr = e.hlc.ctr; }
    }
}

// Persist the registry: ids in display order + each session's current title
// (re-derived from its fold so it's always accurate) + the current selection.
void QakuCoreImpl::saveSessions() {
    if (m_dataDir.empty()) return;
    qaku::persist::Registry r;
    for (const auto& id : m_order) {
        auto it = m_sessions.find(id); if (it == m_sessions.end()) continue;
        const Session& s = it->second;
        std::string title;
        try {
            json cs = qaku::computeState(s.log);
            if (cs["session"].is_object()) title = qaku::jstr(cs["session"], "title");
        } catch (const std::exception& ex) {
            fprintf(stderr, "QAKU saveSessions: fold of %s failed: %s\n", s.id.c_str(), ex.what());
        }
        r.sessions.push_back({ s.id, title, s.fresh });
    }
    r.current = m_current;
    qaku::persist::writeRegistry(m_dataDir, r);
}

// Load persisted sessions on start. For each registered id: read its pair.key
// (-> applySecret derives identity/topic/fingerprint) + its log.json. A session
// with a missing/corrupt key is skipped (can't derive a topic) - never fatal.
// Restores m_order + m_current. First run (no registry) -> create the default.
void QakuCoreImpl::loadSessions() {
    if (!m_dataDir.empty()) {
        qaku::persist::Registry r = qaku::persist::readRegistry(m_dataDir);
        for (const auto& e : r.sessions) {
            if (e.id.empty() || m_sessions.count(e.id)) continue;
            std::string dir = m_dataDir + "/" + e.id;
            qaku::Bytes secret = qaku::persist::readPairKey(dir);
            if (secret.size() != 32) continue;   // no usable key: skip this session
            Session& s = m_sessions[e.id];
            s.id = e.id;
            s.dir = dir;
            s.fresh = e.fresh;
            m_order.push_back(e.id);
            try {
                applySecret(s, secret, false);        // derive identity/topic (key already on disk)
                loadPersistedLog(s);
                loadOnStream(s);
                loadIdentity(s);                      // no identity.json = a session from before identities: device
                loadOutbox(s);
            } catch (const std::exception& ex) {
                // One unreadable session must not take the others (or the module) down.
                fprintf(stderr, "QAKU loadSessions: skipping %s: %s\n", e.id.c_str(), ex.what());
                m_sessions.erase(e.id);
                m_order.pop_back();
            }
        }
        if (!r.current.empty() && m_sessions.count(r.current)) m_current = r.current;
    }
    if (m_current.empty() || !m_sessions.count(m_current)) m_current = m_order.empty() ? "" : m_order.front();
    // First run (or everything skipped): create + persist a fresh default session.
    if (m_sessions.empty()) loadOrCreateSecret();
    saveSessions();
}

void QakuCoreImpl::applySecret(Session& s, const qaku::Bytes& secret, bool persist) {
    s.identity = qaku::deriveIdentity(secret);   // .secret keeps the raw code so snapshot() can share it
    s.topic = qaku::topicFor(s.identity);
    s.fingerprint = s.identity.fingerprint;
    s.haveKey = true;
    s.subscribed = false;
    if (persist) qaku::persist::writePairKey(s.dir, secret);   // <dir>/pair.key (no-op if dir empty)
    // If delivery is already up, join this session's topic + seed its log. Else
    // the first snapshot()/hub tick bootstraps delivery and subscribes them all.
    if (m_nodeReady) { joinTransport(s); paceReset(s); }   // joining: the caller also opens a round
}

qaku::HLC QakuCoreImpl::nextHlc(Session& s) {
    long long t = nowMs();
    if (t > s.wall) { s.wall = t; s.ctr = 0; } else { s.ctr += 1; }
    return qaku::HLC{ s.wall, s.ctr, addrOf(s) };   // author = our address in s (re-stamped when signed)
}

// ---------------------------------------------------------------------------
// Identities (docs/adr/0001): a Loam identity per room, else the device key
// ---------------------------------------------------------------------------
std::string QakuCoreImpl::roomIdOf(const Session& s) const {
    // "/qaku/1/<32-hex>/proto" -> the hash: same on every device of every member (derived from
    // the secret), known before anything has synced.
    if (!s.haveKey) return "";
    const std::string pre = "/qaku/1/";
    if (s.topic.rfind(pre, 0) != 0) return "";
    auto end = s.topic.find('/', pre.size());
    return s.topic.substr(pre.size(), end == std::string::npos ? std::string::npos : end - pre.size());
}
std::string QakuCoreImpl::addrOf(const Session& s) const {
    if (s.idMode == "loam") return s.idAddress;
    if (s.idMode == "device") return m_myAddress;
    return "";   // deciding
}
json QakuCoreImpl::foldOf(const Session& s) const { return qaku::computeState(s.log, addrOf(s), roomIdOf(s)); }

void QakuCoreImpl::onLoop(std::function<void()> fn) {
    // Async-call callbacks may arrive off the event-loop thread; module work (and further module
    // calls) happens on it. m_hubTimer lives on that thread.
    if (m_hubTimer) QTimer::singleShot(0, m_hubTimer, std::move(fn));
    else QTimer::singleShot(0, std::move(fn));
}

void QakuCoreImpl::saveIdentity(Session& s) {
    if (s.dir.empty() || s.idMode.empty()) return;
    std::ofstream f(s.dir + "/identity.json", std::ios::trunc);
    if (f) f << json({{"mode", s.idMode}, {"address", s.idAddress}, {"pub", s.idPub}}).dump();
}
void QakuCoreImpl::loadIdentity(Session& s) {
    // No identity.json: a session from before identities = the device key; the untouched default
    // slot (fresh) has authored nothing yet, so it is decided when first used.
    s.idMode = s.fresh ? "" : "device";
    if (s.dir.empty()) return;
    std::ifstream f(s.dir + "/identity.json");
    if (!f) return;
    try {
        std::stringstream ss; ss << f.rdbuf();
        json j = json::parse(ss.str());
        std::string m = qaku::jstr(j, "mode");
        if (m == "loam") { s.idMode = "loam"; s.idAddress = qaku::jstr(j, "address"); s.idPub = qaku::jstr(j, "pub"); }
    } catch (const std::exception&) { /* corrupt = device (what it was before identities) */ }
}
void QakuCoreImpl::saveOutbox(Session& s) {
    if (s.dir.empty()) return;
    std::string p = s.dir + "/outbox.json";
    if (s.outbox.empty()) { std::remove(p.c_str()); return; }
    json a = json::array();
    for (const auto& e : s.outbox) a.push_back(qaku::eventToJson(e));
    json keys = json::object();
    for (const auto& kv : s.claimKeys) keys[kv.first] = kv.second;
    std::ofstream f(p, std::ios::trunc);
    if (f) f << json({{"events", a}, {"claimKeys", keys}}).dump();
}
void QakuCoreImpl::loadOutbox(Session& s) {
    s.outbox.clear(); s.claimKeys.clear();
    if (s.dir.empty()) return;
    std::ifstream f(s.dir + "/outbox.json");
    if (!f) return;
    try {
        std::stringstream ss; ss << f.rdbuf();
        json j = json::parse(ss.str());
        if (j.contains("events") && j["events"].is_array()) for (const auto& e : j["events"]) s.outbox.push_back(qaku::eventFromJson(e));
        if (j.contains("claimKeys") && j["claimKeys"].is_object())
            for (auto it = j["claimKeys"].begin(); it != j["claimKeys"].end(); ++it) if (it->is_string()) s.claimKeys[it.key()] = it->get<std::string>();
    } catch (const std::exception&) { s.outbox.clear(); s.claimKeys.clear(); }
}

// Fill in what depends on the author address, right before signing: the legacy `voter` field
// and an invite claim's ticket proof (bound to this room + this member).
void QakuCoreImpl::finalizeForAuthor(Session& s, Event& e, const std::string& addr) {
    if (e.payload.is_object() && e.payload.contains("voter")) e.payload["voter"] = addr;
    if (e.type == qaku::T::MEMBER_CLAIM) {
        auto it = s.claimKeys.find(e.id);
        if (it != s.claimKeys.end()) {
            qaku::InviteClaim c = qaku::signInviteClaim(qaku::fromHex(it->second), roomIdOf(s), addr);
            if (c.ok) e.payload = {{"ticket", c.ticket}, {"ticketPub", c.ticketPub}, {"member", addr}, {"ticketSig", c.ticketSig}};
        }
    }
}

// Ask loam_core whether there is an HD root (async, explicit deadline). The answer decides the
// identity of sessions created/joined meanwhile (idMode "") and re-pumps every outbox.
void QakuCoreImpl::queryHdStatus() {
    if (m_hdQuerying) return;
    m_hdQuerying = true;
    modules().loam_core.hdStatusAsyncResult([this](logos::AsyncResult<std::string> r) {
        onLoop([this, r] {
            std::lock_guard<std::recursive_mutex> lk(m_mtx);
            m_hdQuerying = false;
            json j = r.ok() ? json::parse(r.value, nullptr, false) : json();
            if (r.ok() && j.is_object() && !j.contains("error")) {
                m_hdKnown = true; m_hdFailures = 0;
                m_hdExists = qaku::jbool(j, "exists", false);
            } else if (++m_hdFailures >= 3) {
                // loam_core too old for identities (no hdStatus) or not answering at all: no Loam root.
                m_hdKnown = true; m_hdExists = false;
                fprintf(stderr, "QAKU hdStatus failed %d times (%s): using the device key for new sessions\n",
                        m_hdFailures, r.ok() ? r.value.c_str() : r.error.code.c_str());
            }
            pumpAllIdentities();
            publishState();
        });
    }, kLoamCallTimeoutMs);
}

void QakuCoreImpl::pumpAllIdentities() {
    std::vector<std::string> ids;
    for (auto& kv : m_sessions) ids.push_back(kv.first);
    for (auto& id : ids) pumpIdentity(id);
}

// Move one session's identity forward: decide (new session) -> resolve the Loam address ->
// sign the outbox one event at a time. Every step is an async loam_core call with a deadline;
// failures leave the events queued with the reason in idError (retried on the 15 s tick).
// A Loam-bound session NEVER falls back to the device key (that would link it to the others).
void QakuCoreImpl::pumpIdentity(const std::string& sessionId) {
    auto it = m_sessions.find(sessionId);
    if (it == m_sessions.end()) return;
    Session& s = it->second;
    if (s.idMode.empty()) {
        if (s.outbox.empty()) return;                 // nothing to author yet - decide when needed
        if (!m_hdKnown) { queryHdStatus(); return; }
        s.idMode = m_hdExists ? "loam" : "device";
        saveIdentity(s);
    }
    if (s.idMode == "device") {
        std::vector<Event> out; out.swap(s.outbox);
        for (auto& e : out) {
            finalizeForAuthor(s, e, m_myAddress);
            if (m_signId.valid) qaku::signEvent(m_signId, e);
            commitOwn(s, e);
        }
        s.claimKeys.clear(); saveOutbox(s);
        return;
    }
    // loam
    if (s.signing || (s.outbox.empty() && !s.idAddress.empty())) return;
    const std::string room = roomIdOf(s);
    if (room.empty()) return;
    s.signing = true;
    if (s.idAddress.empty()) {
        modules().loam_core.hdIdentityAsyncResult(kAppId, room, [this, sessionId](logos::AsyncResult<std::string> r) {
            onLoop([this, sessionId, r] {
                std::lock_guard<std::recursive_mutex> lk(m_mtx);
                auto it = m_sessions.find(sessionId); if (it == m_sessions.end()) return;
                Session& s = it->second;
                s.signing = false;
                json j = r.ok() ? json::parse(r.value, nullptr, false) : json();
                std::string a = j.is_object() ? qaku::jstr(j, "address") : std::string();
                if (r.ok() && a.size() == 42 && a.rfind("0x", 0) == 0 && qaku::isLowerHex(a.substr(2), 40)) {
                    s.idAddress = a; s.idPub = qaku::jstr(j, "pubHex"); s.idError.clear();
                    saveIdentity(s);
                    pumpIdentity(sessionId);
                } else {
                    std::string why = !r.ok() ? ("Loam did not answer (" + r.error.code + ")") : (j.is_object() ? qaku::jstr(j, "error") : "bad answer");
                    s.idError = "Waiting for your Loam identity: " + (why.empty() ? std::string("bad answer") : why) + (why == "locked" ? " - unlock it in Loam" : "");
                }
                publishState();
            });
        }, kLoamCallTimeoutMs);
        return;
    }
    Event e = s.outbox.front();
    finalizeForAuthor(s, e, s.idAddress);
    qaku::stampAuthor(e, s.idAddress);
    const std::string digest = qaku::eventDigestHex(e);
    modules().loam_core.hdSignAsyncResult(kAppId, room, digest, [this, sessionId, e](logos::AsyncResult<std::string> r) mutable {
        onLoop([this, sessionId, e, r]() mutable {
            std::lock_guard<std::recursive_mutex> lk(m_mtx);
            auto it = m_sessions.find(sessionId); if (it == m_sessions.end()) return;
            Session& s = it->second;
            s.signing = false;
            json j = r.ok() ? json::parse(r.value, nullptr, false) : json();
            std::string err = !r.ok() ? ("Loam did not answer (" + r.error.code + ")") : (!j.is_object() ? "bad answer" : qaku::jstr(j, "error"));
            if (err.empty()) {
                if (qaku::jstr(j, "address") != s.idAddress) err = "Loam answered with another identity";
                else {
                    e.pub = lower(qaku::jstr(j, "pub")); e.sig = lower(qaku::jstr(j, "sig"));
                    if (!qaku::verifyEvent(e)) err = "Loam's signature did not verify";
                }
            }
            if (!err.empty()) {
                s.idError = "Waiting for your Loam identity: " + err + (err == "locked" ? " - unlock it in Loam" : "");
                publishState();
                return;
            }
            // Signed: it leaves the outbox and becomes an ordinary event of ours.
            if (!s.outbox.empty() && s.outbox.front().id == e.id) s.outbox.erase(s.outbox.begin());
            s.claimKeys.erase(e.id);
            saveOutbox(s);
            s.idError.clear();
            commitOwn(s, e);
            pumpIdentity(sessionId);
        });
    }, kLoamCallTimeoutMs);
}

void QakuCoreImpl::onContextReady() {
    std::lock_guard<std::recursive_mutex> lk(m_mtx);
    setupDataDir();
    // Device id: env QAKU_DEVICE_ID (hub/tests) > persisted device.txt > the
    // default. Persisted so a setDeviceId rename survives restart. Env wins on
    // every launch when set.
    // No env + nothing persisted (or the old shared default) -> mint a unique id and persist it:
    // every install sharing "qaku-core" made peers drop each other's catch-up as self-echo.
    if (const char* d = std::getenv("QAKU_DEVICE_ID")) m_deviceId = d;
    else {
        std::string p = qaku::persist::readDeviceId(m_dataDir);
        if (p.empty() || p == "qaku-core") { p = qaku::persist::newDeviceId(); qaku::persist::writeDeviceId(m_dataDir, p); }
        m_deviceId = p;
    }
    loadOrCreateSignKey();   // our secp256k1 author identity (m_myAddress) — before any fold/authoring
    if (!m_dataDir.empty()) { std::ifstream nf(m_dataDir + "/myname.txt"); if (nf) { std::getline(nf, m_myName); m_myName = qaku::utf8Clip(m_myName, qaku::NAME_MAX_CP); } }   // older builds cut at 40 BYTES: drop a split trailing char
    // Load persisted sessions (registry + each pair.key + log.json), or create a
    // fresh default session on first run. Replaces the old in-memory-only seed.
    loadSessions();
    loadUnpublished();   // restore the "queued" set so a not-yet-published question survives restart
    setStatus("Ready");
    loadOverlayConfig();
    applyOverlayConfig();   // no-op unless the user enabled it; default is OFF
    // Logos 0.3.x rejects calls a module makes while it is still loading ("auth token not
    // recognized"), so module calls start once loading has finished (cf. scala startModules()).
    QTimer::singleShot(1000, [this] { bootstrapDelivery(); });
    // Periodic sync for EVERY client (not just hubs): an RBSR catch-up round so a peer that
    // missed live traffic reconciles the EXACT delta with whoever is online — the recovery path
    // a plain client (Basecamp) never had (it only seeded on connect and re-served on request).
    // A QTimer on the event-loop thread (NEVER a std::thread - the delivery async callbacks only
    // dispatch on this thread). On a hub, also keep retrying connect while the node is down.
    m_hubTimer = new QTimer();
    QObject::connect(m_hubTimer, &QTimer::timeout, [this]{
        std::lock_guard<std::recursive_mutex> lk(m_mtx);
        if (++m_tick % 3 == 0) {   // every 15 s
        // Retry identities that are waiting on Loam (locked root, no answer yet).
        bool waiting = false;
        for (auto& kv : m_sessions) if (!kv.second.outbox.empty() || (kv.second.idMode == "loam" && kv.second.idAddress.empty())) waiting = true;
        if (waiting) { if (!m_hdKnown) queryHdStatus(); pumpAllIdentities(); }
        if (!m_nodeReady && std::getenv("QAKU_HUB")) bootstrapDelivery();
        }
        if (!m_nodeReady) return;
        // Each session decides for itself when it needs a round (loam-sync ADR 0021): under RLN every
        // message comes out of one budget, and a fixed 15 s round per room spent it on silence.
        for (auto& kv : m_sessions) {
            Session& s = kv.second;
            if (s.haveKey && !s.fresh && s.pace.due(nowMs(), s.log.empty())) catchupRound(s);
        }
    });
    m_hubTimer->start(5000);
    // Receive-path debounce (see scheduleFlush). Same thread as the delivery callbacks.
    m_flushTimer = new QTimer();
    m_flushTimer->setSingleShot(true);
    m_flushTimer->setInterval(200);
    QObject::connect(m_flushTimer, &QTimer::timeout, [this]{
        std::lock_guard<std::recursive_mutex> lk(m_mtx);
        flushDirty();
    });
    publishState();
}

std::string QakuCoreImpl::setSecret(std::string secretHex) {
    std::lock_guard<std::recursive_mutex> lk(m_mtx);
    if (m_sessions.empty()) newSessionEntry();
    try { applySecret(cur(), fromHex(secretHex), true); cur().fresh = false; catchupRound(cur()); } catch (const std::exception& e) { return std::string("{\"error\":\"") + e.what() + "\"}"; }
    publishState(); return snapshot();
}
std::string QakuCoreImpl::setDeviceId(std::string deviceId) {
    std::lock_guard<std::recursive_mutex> lk(m_mtx);
    if (!deviceId.empty()) { m_deviceId = deviceId; qaku::persist::writeDeviceId(m_dataDir, deviceId); }
    return snapshot();
}
std::string QakuCoreImpl::fingerprint() { std::lock_guard<std::recursive_mutex> lk(m_mtx); return cur().haveKey ? cur().fingerprint : ""; }
std::string QakuCoreImpl::status() { std::lock_guard<std::recursive_mutex> lk(m_mtx); return m_status; }

// The plain shareable URI for the current session (carries the secret).
std::string QakuCoreImpl::shareUri() {
    std::lock_guard<std::recursive_mutex> lk(m_mtx);
    if (!cur().haveKey) return "";
    return std::string(kShareScheme) + hex(cur().identity.secret);
}
// Encode that URI as a QR matrix for the view's Canvas. MEDIUM ECC survives a
// phone camera at a screen angle. Returns {ok,n,cells,text}; the view paints
// black/white modules from cells[y*n+x] (the host qr core is unreachable, so the
// encoder is vendored into this core - see basecamp-qr-core-unreachable).
std::string QakuCoreImpl::shareQr() {
    std::lock_guard<std::recursive_mutex> lk(m_mtx);
    json out;
    if (!cur().haveKey) { out["ok"] = false; out["error"] = "no session key yet"; return out.dump(); }
    const std::string uri = std::string(kShareScheme) + hex(cur().identity.secret);
    try {
        const qrcodegen::QrCode qr =
            qrcodegen::QrCode::encodeText(uri.c_str(), qrcodegen::QrCode::Ecc::MEDIUM);
        const int n = qr.getSize();
        json cells = json::array();
        for (int y = 0; y < n; ++y)
            for (int x = 0; x < n; ++x) cells.push_back(qr.getModule(x, y));
        out["ok"] = true;
        out["n"] = n;
        out["cells"] = std::move(cells);
        out["text"] = uri;
    } catch (const std::exception& e) {
        out["ok"] = false;
        out["error"] = std::string("qr encode failed: ") + e.what();
    }
    return out.dump();
}

void QakuCoreImpl::setStatus(const std::string& s) { m_status = s; emit statusChanged(s); }

void QakuCoreImpl::pushEvent(Session& s, Event e, bool broadcast) {
    // Our OWN events (broadcast) are signed by the session's identity (docs/adr/0001) so they carry
    // a verifiable secp256k1 author address. Device key: signed now. Loam (or still deciding): the
    // event waits in the session's outbox until loam_core has signed it (async, never blocking).
    // Received events (broadcast=false) keep their original signature.
    if (broadcast) {
        if (s.idMode == "device" && s.outbox.empty()) {
            finalizeForAuthor(s, e, m_myAddress);
            s.claimKeys.erase(e.id);
            if (m_signId.valid) qaku::signEvent(m_signId, e);
            commitOwn(s, e);
        } else {
            s.outbox.push_back(e);
            saveOutbox(s);
            pumpIdentity(s.id);
            publishState();
        }
        return;
    }
    {
        // RECEIVE path (a catch-up round can deliver hundreds of events back to back): no
        // disk read, no re-sort of the whole log, no fold per event. Insert in HLC order and
        // let one debounced flush (~200 ms) persist + publishState for the whole burst.
        if (e.id.empty() || s.ids.count(e.id)) return;
        s.ids.insert(e.id);
        auto pos = std::upper_bound(s.log.begin(), s.log.end(), e,
            [](const Event& x, const Event& y) { return qaku::compareHlc(x.hlc, y.hlc) < 0; });
        s.log.insert(pos, e);
        s.pace.changed(nowMs());
        if (e.hlc.wall > s.wall) { s.wall = e.hlc.wall; s.ctr = e.hlc.ctr; }
        scheduleFlush(s);
        return;
    }
}

// Append + persist + send one of OUR events, already signed.
void QakuCoreImpl::commitOwn(Session& s, const Event& e) {
    // Merge any on-disk events written by a concurrent instance BEFORE appending
    // (see loadPersistedLog) so this write can't clobber theirs. No-op if not
    // persisting or nothing new on disk.
    loadPersistedLog(s);
    if (s.ids.count(e.id)) return;
    s.ids.insert(e.id);
    s.log = qaku::mergeEvents(s.log, { e });
    s.pace.changed(nowMs());
    if (e.hlc.wall > s.wall) { s.wall = e.hlc.wall; s.ctr = e.hlc.ctr; }
    savePersistedLog(s);   // rewrite <dir>/log.json (small; off any IPC hot path)
    // Our own new event: mark "queued" (durable) BEFORE sending; sealAndSend clears it
    // once dispatched to the channel. If not connected yet it stays queued and the
    // node-up reseed / periodic resync re-sends (and clears) it.
    m_unpublished.insert(e.id); saveUnpublished();
    sealAndSend(s, e);
    publishState();
}

// Debounced receive flush. A burst of received events marks sessions dirty and arms ONE
// single-shot timer; when it fires (200 ms after the first event of the burst - a
// throttle, so a steady stream can't postpone it forever) each dirty session is merged
// with disk once (multi-instance safety, see loadPersistedLog), written once, and the
// view gets one publishState. Before the timer exists (onContextReady not run) flush now.
void QakuCoreImpl::scheduleFlush(Session& s) {
    m_dirty.insert(s.id);
    if (!m_flushTimer) { flushDirty(); return; }
    if (!m_flushTimer->isActive()) m_flushTimer->start();
}
void QakuCoreImpl::flushDirty() {
    if (m_dirty.empty()) return;
    std::set<std::string> dirty; dirty.swap(m_dirty);
    for (const auto& id : dirty) {
        auto it = m_sessions.find(id); if (it == m_sessions.end()) continue;   // deleted meanwhile
        try { loadPersistedLog(it->second); savePersistedLog(it->second); }
        catch (const std::exception& ex) { fprintf(stderr, "QAKU flush %s failed: %s\n", id.c_str(), ex.what()); }
    }
    publishState();
}

// ---------------------------------------------------------------------------
// OBS overlay
// ---------------------------------------------------------------------------

// The host's stream selection, per session, in <sessionDir>/onstream.json. Local
// only - see the note on Session::onStream for why this is not an event.
void QakuCoreImpl::loadOnStream(Session& s) {
    s.onStream.clear();
    if (s.dir.empty()) return;
    std::ifstream f(s.dir + "/onstream.json");
    if (!f) return;
    try {
        std::stringstream ss; ss << f.rdbuf();
        json a = json::parse(ss.str());
        if (a.is_array()) for (const auto& v : a) if (v.is_string()) s.onStream.insert(v.get<std::string>());
    } catch (const std::exception&) { /* corrupt = empty selection, never fatal */ }
}

void QakuCoreImpl::saveOnStream(Session& s) {
    if (s.dir.empty()) return;
    std::ofstream f(s.dir + "/onstream.json");
    if (!f) return;
    json a = json::array();
    for (const auto& id : s.onStream) a.push_back(id);
    f << a.dump();
}

std::string QakuCoreImpl::setOnStream(std::string questionId, std::string on) {
    std::lock_guard<std::recursive_mutex> lk(m_mtx);
    if (questionId.empty()) return std::string("{\"error\":\"questionId required\"}");
    Session& s = cur();
    if (argTrue(on)) s.onStream.insert(questionId); else s.onStream.erase(questionId);
    saveOnStream(s);
    publishState();
    return snapshot();
}

std::string QakuCoreImpl::clearOnStream() {
    std::lock_guard<std::recursive_mutex> lk(m_mtx);
    Session& s = cur();
    s.onStream.clear();
    saveOnStream(s);
    publishState();
    return snapshot();
}

// The overlay's view of the world. This is deliberately a SEPARATE projection
// from publishState(): the snapshot carries `secret` and `shareUri` (the pairing
// code - anyone holding it can write to the Q&A), and the overlay port is
// unauthenticated because an OBS Browser Source cannot send a bearer token.
// Nothing identifying and nothing secret goes over the wire: authors are resolved
// to display names here, so raw signing addresses never leave the module either.
std::string QakuCoreImpl::overlayPayload() {
    std::lock_guard<std::recursive_mutex> lk(m_mtx);
    try {
    json st = qaku::computeState(cur().log);

    // nlohmann's value(key, default) falls back only when the key is MISSING; a key
    // present but null throws type_error.302. The engine emits real nulls
    // (acceptedAnswerId is json(nullptr) whenever nothing is accepted - i.e. most
    // questions, and session/description are absent until set), so every read here
    // goes through these instead. Reading them directly crashed the module.
    auto jstr = [](const json& o, const char* k) -> std::string {
        auto it = o.find(k);
        if (it == o.end() || !it->is_string()) return std::string();
        return it->get<std::string>();
    };
    auto jnum = [](const json& o, const char* k) -> long long {
        auto it = o.find(k);
        if (it == o.end() || !it->is_number()) return 0;
        return it->get<long long>();
    };
    auto jbool = [](const json& o, const char* k, bool dflt) -> bool {
        auto it = o.find(k);
        if (it == o.end() || !it->is_boolean()) return dflt;
        return it->get<bool>();
    };

    const json& names = st["names"];
    auto nameOf = [&](const std::string& addr) -> std::string {
        if (addr.empty()) return "anon";
        if (names.is_object()) { auto it = names.find(addr); if (it != names.end() && it->is_string()) return it->get<std::string>(); }
        if (addr.size() > 10) return addr.substr(0, 6) + "\xe2\x80\xa6" + addr.substr(addr.size() - 4);
        return addr;
    };

    json out;
    out["rev"] = m_rev;
    if (st["session"].is_object()) {
        const json& sess = st["session"];
        std::string t = jstr(sess, "title");
        out["title"] = t.empty() ? std::string("QAKU") : t;
        out["description"] = jstr(sess, "description");
        out["open"] = jbool(sess, "enabled", true);
    } else {
        out["title"] = "QAKU"; out["description"] = ""; out["open"] = true;
    }

    // Already sorted upvotes desc / ts asc / id by the engine - render order is
    // the fold's order, so the overlay agrees with the desktop view by construction.
    json qs = json::array();
    if (st["questions"].is_array()) {
        for (const auto& q : st["questions"]) {
            // Hidden questions stay hidden. The existing Hide button is therefore
            // also the overlay's kill switch - there is no second moderation path.
            if (jbool(q, "moderated", false)) continue;
            // The host picks what goes on the stream; nothing appears by itself.
            if (!cur().onStream.count(jstr(q, "id"))) continue;
            json answers = json::array();
            if (q["answers"].is_array())
                for (const auto& a : q["answers"])
                    answers.push_back({ {"content", jstr(a, "content")},
                                        {"author", nameOf(jstr(a, "author"))},
                                        {"accepted", jbool(a, "accepted", false)} });
            qs.push_back({
                {"id", jstr(q, "id")},
                {"content", jstr(q, "content")},
                {"author", nameOf(jstr(q, "author"))},
                {"ts", jnum(q, "ts")},
                {"upvotes", jnum(q, "upvotes")},
                {"answered", !answers.empty() || !jstr(q, "acceptedAnswerId").empty()},
                {"answers", answers}
            });
        }
    }
    out["questions"] = qs;
    out["questionCount"] = (json::number_integer_t)qs.size();
    return safeDump(out);
    } catch (const std::exception& e) {
        // The overlay is a read-only convenience. It must never be able to take the
        // module down with it - an uncaught throw here is a crash of qaku_core, and
        // with it the whole Q&A session, for the sake of a stream graphic.
        json err;
        err["rev"] = m_rev;
        err["title"] = "QAKU";
        err["questions"] = json::array();
        err["questionCount"] = 0;
        err["error"] = e.what();
        return err.dump();
    }
}

void QakuCoreImpl::loadOverlayConfig() {
    if (m_dataDir.empty()) return;
    std::ifstream f(m_dataDir + "/overlay.json");
    if (!f) return;
    try {
        std::stringstream ss; ss << f.rdbuf();
        json c = json::parse(ss.str());
        m_overlayEnabled = qaku::jbool(c, "enabled", false);
        int p = qaku::jget<int>(c, "port", 7337);
        if (p > 0 && p < 65536) m_overlayPort = (unsigned short)p;
    } catch (const std::exception&) { /* corrupt config = defaults, never a failed start */ }
}

void QakuCoreImpl::saveOverlayConfig() {
    if (m_dataDir.empty()) return;
    std::ofstream f(m_dataDir + "/overlay.json");
    if (!f) return;
    f << json({{"enabled", m_overlayEnabled}, {"port", (int)m_overlayPort}}).dump();
}

void QakuCoreImpl::applyOverlayConfig() {
    m_overlayError.clear();
    if (!m_overlayEnabled) { m_overlay.reset(); return; }
    if (!m_overlay) m_overlay = std::unique_ptr<OverlayServer>(new OverlayServer([this] { return overlayPayload(); }));
    if (m_overlay->running() && m_overlay->port() == m_overlayPort) return;
    // A bind failure is REPORTED, not worked around. Basecamp can run more than
    // one qaku_core against the same data dir, so the port can genuinely be taken;
    // silently falling back to an ephemeral port would break the URL already
    // pasted into OBS and look like the overlay had simply stopped working.
    if (!m_overlay->start(m_overlayPort)) {
        m_overlayError = m_overlay->lastError().empty() ? std::string("could not bind port") : m_overlay->lastError();
    }
}

std::string QakuCoreImpl::setOverlay(std::string patchJson) {
    std::lock_guard<std::recursive_mutex> lk(m_mtx);
    try {
        json p = json::parse(patchJson);
        if (!p.is_object()) return std::string("{\"error\":\"overlay patch must be an object\"}");
        if (p.contains("enabled")) m_overlayEnabled = p["enabled"].is_string() ? (p["enabled"] == "true") : qaku::jbool(p, "enabled", false);
        if (p.contains("port")) {
            int v = p["port"].is_string() ? std::atoi(p["port"].get<std::string>().c_str()) : qaku::jget<int>(p, "port", 0);
            if (v <= 0 || v >= 65536) return std::string("{\"error\":\"port must be 1-65535\"}");
            m_overlayPort = (unsigned short)v;
        }
    } catch (const std::exception& e) { return std::string("{\"error\":\"") + e.what() + "\"}"; }
    saveOverlayConfig();
    applyOverlayConfig();
    publishState();
    return snapshot();
}

void QakuCoreImpl::publishState() {
    // Never let one malformed event break the session: the fold is tolerant (jstr/jbool),
    // and anything that still throws keeps the LAST GOOD snapshot instead of unwinding
    // into the IPC call / Qt slot (which took the module down).
    try {
    // Current session detail (the main pane renders these top-level fields). Folded as
    // this device's identity so each poll carries myVote (our live optionId, or null).
    json s = foldOf(cur());   // as our address in this session (docs/adr/0001): myVote + invites
    // Tag each question with its local send state so the view can show a "queued" badge on
    // our own not-yet-published questions (evId = the source event id; see qaku_engine).
    if (s.contains("questions") && s["questions"].is_array())
        for (auto& q : s["questions"]) {
            q["queued"] = m_unpublished.count(qaku::jstr(q, "evId")) > 0;
            // Whether this question is currently on the OBS overlay.
            q["onStream"] = cur().onStream.count(qaku::jstr(q, "id")) > 0;
        }
    s["status"] = m_status;
    s["fingerprint"] = cur().haveKey ? cur().fingerprint : "";
    // The raw session secret as hex: THIS is the pairing code, meant to be shared
    // so a phone/peer can join the same derived topic (joinSession / session.start).
    s["secret"] = cur().haveKey ? hex(cur().identity.secret) : "";
    // The full shareable URI (secret-in-URL, like the original qaku's password-in-URL).
    s["shareUri"] = cur().haveKey ? (std::string(kShareScheme) + hex(cur().identity.secret)) : "";
    // The copyable IDENTITY is our signing address IN THIS SESSION (for admin lists): its Loam
    // identity, or the device key ("" while a new session's identity is being resolved).
    s["deviceId"] = addrOf(cur());
    s["address"] = addrOf(cur());
    s["identity"] = { {"mode", cur().idMode.empty() ? std::string("pending") : cur().idMode}, {"address", addrOf(cur())},
                      {"waiting", (json::number_integer_t)cur().outbox.size()}, {"error", cur().idError},
                      {"deviceAddress", m_myAddress} };
    s["inviteLink"] = cur().inviteLink;
    s["myName"] = m_myName;
    s["currentId"] = m_current;
    s["currentFresh"] = cur().fresh;   // the untouched default slot: nothing to fetch
    s["role"] = roleFor(cur().log, addrOf(cur()), roomIdOf(cur()));
    // Transport diagnostics: the content topic we publish/subscribe on, and the
    // autoshard the fleet routes it to. Mobile shows the SAME two for its session;
    // if the shard differs the two nodes are on different pubsub topics and can
    // never meet even though both say "Connected".
    s["contentTopic"] = cur().haveKey ? cur().topic : "";
    s["shard"] = cur().haveKey ? qaku::shardFor(cur().topic) : -1;
    // The session LIST (the sidebar renders this). Skip an unused default slot
    // (a keyed session with no session.create yet).
    json sessions = json::array();
    for (const auto& id : m_order) {
        auto it = m_sessions.find(id); if (it == m_sessions.end()) continue;
        const Session& e = it->second;
        if (e.log.empty() && e.outbox.empty()) continue;
        json cs;
        try { cs = qaku::computeState(e.log); } catch (const std::exception&) { cs = json::object(); }   // one bad session must not hide the list
        std::string title;
        bool open = true;
        long long opensAt = 0, closesAt = 0;
        if (cs.is_object() && cs.contains("session") && cs["session"].is_object()) {
            const json& ses = cs["session"];
            title = qaku::jstr(ses, "title");
            open = qaku::jbool(ses, "enabled", true);
            opensAt = std::max(0LL, qaku::jtime(ses, "opensAt")); closesAt = std::max(0LL, qaku::jtime(ses, "closesAt"));
        }
        sessions.push_back({
            {"id", e.id},
            {"title", title.empty() ? std::string("Untitled Q&A") : title},
            {"fingerprint", e.fingerprint},
            {"role", roleFor(e.log, addrOf(e), roomIdOf(e))},
            {"questions", qaku::jget<json::number_integer_t>(cs, "questionCount", 0)},
            {"open", open},
            {"opensAt", opensAt},
            {"closesAt", closesAt},
            {"shareUri", e.haveKey ? (std::string(kShareScheme) + hex(e.identity.secret)) : std::string()},
            {"unread", 0},
            {"current", e.id == m_current}
        });
    }
    s["sessions"] = sessions;
    ++m_rev;
    // What the sidebar renders. `url` is what the user pastes into OBS.
    s["overlay"] = { {"enabled", m_overlayEnabled}, {"port", (int)m_overlayPort},
                     {"url", std::string("http://127.0.0.1:") + std::to_string((int)m_overlayPort) + "/"},
                     {"error", m_overlayError} };
    s["sync"] = { {"rxRaw", m_rxRaw}, {"rxSeen", m_rxSeen}, {"rxOpened", m_rxOpened},
                  {"rxOpenFail", m_rxOpenFail}, {"rxNew", m_rxNew}, {"rxDup", m_rxDup}, {"txTotal", m_txTotal} };
    m_snapshot = safeDump(s);
    } catch (const std::exception& ex) {
        fprintf(stderr, "QAKU publishState failed (keeping last snapshot): %s\n", ex.what());
        return;
    }
    emit stateChanged(m_snapshot);
}

std::string QakuCoreImpl::snapshot() {
    std::lock_guard<std::recursive_mutex> lk(m_mtx);
    // Lazily start delivery on the first read after the view attaches.
    try {
        bool anyKey = false; for (auto& kv : m_sessions) if (kv.second.haveKey) { anyKey = true; break; }
        if (anyKey && !m_nodeReady) bootstrapDelivery();
    } catch (const std::exception& ex) { fprintf(stderr, "QAKU snapshot: bootstrap failed: %s\n", ex.what()); }
    publishState();   // never throws (keeps the last good snapshot)
    return m_snapshot;
}
std::string QakuCoreImpl::resync() {
    std::lock_guard<std::recursive_mutex> lk(m_mtx);
    // "Sync now" for the selected session: one round, then frequent ones for a while.
    if (m_nodeReady && nowMs() - m_lastPeriodicReserveMs >= 10000) {
        m_lastPeriodicReserveMs = nowMs();
        if (cur().haveKey) { catchupRound(cur()); paceReset(cur()); }
    }
    publishState(); return m_snapshot;
}

// --- admission helper: is this device owner/admin in the CURRENT session? ---
std::string QakuCoreImpl::adminGuard() {
    json s = foldOf(cur());
    if (!qaku::jbool(s, "isSession", false)) return "";
    const std::string me = addrOf(cur());
    for (auto& a : s["admins"]) if (!me.empty() && a == me) return "";
    return "{\"error\":\"not an owner/admin\"}";
}

static Event mkEvent(const char* type, const qaku::HLC& hlc, json payload) {
    Event e; e.v = 1; e.type = type; e.hlc = hlc; e.dev = hlc.dev; e.payload = std::move(payload);
    qaku::Bytes r(16); RAND_bytes(r.data(), 16);
    r[6] = (r[6] & 0x0f) | 0x40; r[8] = (r[8] & 0x3f) | 0x80;
    std::string h = qaku::toHex(r.data(), 16);
    e.id = h.substr(0,8)+"-"+h.substr(8,4)+"-"+h.substr(12,4)+"-"+h.substr(16,4)+"-"+h.substr(20);
    return e;
}

// --- multi-session lifecycle ---
std::string QakuCoreImpl::createSession(std::string title, std::string description) {
    std::lock_guard<std::recursive_mutex> lk(m_mtx);
    // Reuse the current slot ONLY if it is the untouched default (fresh: minted with a random
    // secret, never joined/created). A joined-but-not-yet-synced room also has a key and an
    // empty log - reusing that wrote our session.create into someone else's Q&A. Otherwise
    // mint a NEW session with a fresh secret and switch to it.
    if (m_sessions.empty() || !cur().haveKey || !cur().fresh || !cur().log.empty() || !cur().outbox.empty() || !cur().idMode.empty()) newSessionEntry();
    cur().fresh = false;
    if (title.empty()) title = "Untitled Q&A";
    Event e = mkEvent(qaku::T::SESSION_CREATE, nextHlc(cur()), {{"sessionId", cur().fingerprint}, {"title", title}, {"description", description}});
    pushEvent(cur(), e, true);
    emitProfileSet(cur());   // announce our display name on this session's topic
    saveSessions();   // capture the session title in the registry
    return snapshot();
}
std::string QakuCoreImpl::createSessions(std::string planJson) {
    std::lock_guard<std::recursive_mutex> lk(m_mtx);
    const json plan = json::parse(planJson, nullptr, false);
    if (!plan.is_object() || !plan.contains("rooms") || !plan["rooms"].is_array() || plan["rooms"].empty())
        return "{\"error\":\"the plan has no rooms\"}";
    const json& rooms = plan["rooms"];
    if (rooms.size() > 100) return "{\"error\":\"at most 100 rooms at once\"}";
    for (size_t i = 0; i < rooms.size(); i++) {
        const json& r = rooms[i];
        const std::string where = "row " + std::to_string(i + 1) + ": ";
        if (trim(qaku::jstr(r, "title")).empty()) return safeDump({{"error", where + "no title"}});
        for (const char* k : {"opensAt", "closesAt"})
            if (r.contains(k) && qaku::jtime(r, k) < 0) return safeDump({{"error", where + "bad time"}});
        const long long o = qaku::jtime(r, "opensAt"), c = qaku::jtime(r, "closesAt");
        if (o > 0 && c > 0 && c <= o) return safeDump({{"error", where + "it has to close after it opens"}});
    }
    const std::string before = m_current;
    const bool wasFresh = !m_sessions.empty() && cur().fresh;
    json out = json::array();
    for (const auto& r : rooms) {
        Session& s = newSessionEntry();
        s.fresh = false;
        const std::string title = trim(qaku::jstr(r, "title"));
        json p = {{"sessionId", s.fingerprint}, {"title", title}, {"description", trim(qaku::jstr(r, "description"))}};
        for (const char* k : {"opensAt", "closesAt"}) if (qaku::jtime(r, k) > 0) p[k] = qaku::jtime(r, k);
        if (qaku::jbool(plan, "moderationEnabled", false)) p["moderationEnabled"] = true;
        pushEvent(s, mkEvent(qaku::T::SESSION_CREATE, nextHlc(s), p), true);
        emitProfileSet(s);
        const std::string link = qaku::jbool(plan, "moderatorLinks", false) ? applyInvite(s) : std::string();
        out.push_back({{"id", s.id}, {"title", title}, {"shareUri", std::string(kShareScheme) + hex(s.identity.secret)}, {"inviteLink", link}});
    }
    // Stay where the user was, unless that was the empty default slot.
    m_current = (!before.empty() && !wasFresh) ? before : qaku::jstr(out[0], "id");
    saveSessions();
    publishState();
    return safeDump({{"ok", true}, {"rooms", out}});
}
// Author our display name (if set) into a keyed session, so peers render a pseudonym
// instead of the raw address. Self-scoped (names our OWN address) → safe for anyone.
void QakuCoreImpl::emitProfileSet(Session& s) {
    if (m_myName.empty() || !s.haveKey) return;
    pushEvent(s, mkEvent(qaku::T::PROFILE_SET, nextHlc(s), {{"name", m_myName}}), true);
}
std::string QakuCoreImpl::setName(std::string name) {
    std::lock_guard<std::recursive_mutex> lk(m_mtx);
    name = qaku::utf8Clip(name, qaku::NAME_MAX_CP);   // code points, never a byte cut mid-character
    m_myName = name;
    if (!m_dataDir.empty()) { std::ofstream f(m_dataDir + "/myname.txt", std::ios::trunc); if (f) f << m_myName; }
    for (auto& kv : m_sessions) emitProfileSet(kv.second);   // re-announce on every joined Q&A
    return snapshot();
}
std::string QakuCoreImpl::joinSession(std::string secretHex) {
    std::lock_guard<std::recursive_mutex> lk(m_mtx);
    // Accept a raw 64-hex secret OR a qaku://join?s=<hex> URI (from a scanned QR).
    std::string inv;
    std::string code = lower(trim(parseJoinLink(trim(secretHex), &inv)));
    inv = lower(trim(inv));
    if (!isHex64(code)) return "{\"error\":\"secret must be 64 hex characters\"}";
    if (!inv.empty() && !isHex64(inv)) return "{\"error\":\"this invite link is damaged (bad inv=)\"}";
    if (!inv.empty() && !qaku::identityFromPriv(qaku::fromHex(inv)).valid) return "{\"error\":\"this invite link is damaged (bad ticket key)\"}";
    // Redeem a moderator invite (docs/adr/0001) as OUR identity in the joined session: the claim is
    // queued like any of our events and its ticket proof is made once the author is known.
    auto claim = [this, &inv](Session& s) {
        if (inv.empty()) return;
        Event c = mkEvent(qaku::T::MEMBER_CLAIM, nextHlc(s), json::object());
        s.claimKeys[c.id] = inv;
        pushEvent(s, c, true);
    };
    qaku::Bytes s = fromHex(code);
    std::string topic;
    try { topic = qaku::topicFor(qaku::deriveIdentity(s)); } catch (...) { return "{\"error\":\"invalid secret\"}"; }
    // Already hold this session? Switch instead of duplicating.
    for (auto& kv : m_sessions) if (kv.second.haveKey && kv.second.topic == topic) { m_current = kv.first; claim(kv.second); saveSessions(); return snapshot(); }
    // Reuse the current slot only if it is the untouched default (see createSession) - never
    // a joined/created one, whose pair.key this would overwrite. Else a fresh entry.
    Session* target = (!m_sessions.empty() && cur().fresh && cur().log.empty() && cur().outbox.empty() && cur().idMode.empty()) ? &cur() : &newSessionEntry();
    applySecret(*target, s, true);   // writes the joined session's pair.key
    target->fresh = false;
    m_current = target->id;
    catchupRound(*target);
    emitProfileSet(*target);   // announce our display name on the joined topic
    claim(*target);
    saveSessions();
    return snapshot();
}
std::string QakuCoreImpl::joinLinks(std::string text) {
    std::lock_guard<std::recursive_mutex> lk(m_mtx);
    const std::string before = m_current;
    const bool wasFresh = !m_sessions.empty() && cur().fresh;
    int joined = 0, failed = 0;
    std::string first;
    std::stringstream ss(text);
    for (std::string w; ss >> w && joined + failed < 200;) {
        if (w.find(kShareScheme) == std::string::npos && !isHex64(w)) continue;   // a title next to the link
        const json r = json::parse(joinSession(w), nullptr, false);
        if (r.is_object() && r.contains("error")) { failed++; continue; }
        if (!joined++) first = m_current;
    }
    if (!joined && !failed) return "{\"error\":\"no Qaku link in there\"}";
    if (joined) { m_current = wasFresh || before.empty() ? first : before; saveSessions(); publishState(); }
    return safeDump({{"ok", joined > 0}, {"joined", joined}, {"failed", failed}});
}
std::string QakuCoreImpl::switchSession(std::string id) {
    std::lock_guard<std::recursive_mutex> lk(m_mtx);
    if (!m_sessions.count(id)) return "{\"error\":\"no such session\"}";
    m_current = id;
    if (m_nodeReady && nowMs() - cur().paceResetMs > 60000) paceReset(cur());   // someone is looking at it
    saveSessions(); return snapshot();
}
std::string QakuCoreImpl::deleteSession(std::string id) {
    std::lock_guard<std::recursive_mutex> lk(m_mtx);
    auto it = m_sessions.find(id);
    if (it == m_sessions.end()) return "{\"error\":\"no such session\"}";
    std::string dir = it->second.dir;
    m_sessions.erase(it);
    m_order.erase(std::remove(m_order.begin(), m_order.end(), id), m_order.end());
    if (m_order.empty()) { newSessionEntry(); }   // keep at least one slot
    else if (m_current == id) m_current = m_order.front();
    qaku::persist::removeSessionDir(dir);          // wipe its on-disk log + key
    saveSessions();
    return snapshot();
}
std::string QakuCoreImpl::listSessions() { std::lock_guard<std::recursive_mutex> lk(m_mtx); publishState(); return m_snapshot; }

// --- session config ---
std::string QakuCoreImpl::setConfig(std::string patchJson) {
    std::lock_guard<std::recursive_mutex> lk(m_mtx);
    std::string g = adminGuard(); if (!g.empty()) return g;
    json p; try { p = json::parse(patchJson); } catch (...) { return "{\"error\":\"bad patch json\"}"; }
    if (!p.is_object() || p.empty()) return "{\"error\":\"nothing to change\"}";
    for (auto it = p.begin(); it != p.end(); ++it) {
        const std::string& k = it.key();
        const bool ok = (k == "title" || k == "description") ? it->is_string()
                      : (k == "enabled" || k == "moderationEnabled") ? it->is_boolean()
                      : (k == "opensAt" || k == "closesAt") ? qaku::jtime(p, k.c_str()) >= 0 : false;
        if (!ok) return safeDump({{"error", "bad setting: " + k}});
    }
    if (p.contains("title") && trim(qaku::jstr(p, "title")).empty()) return "{\"error\":\"a Q&A needs a title\"}";
    {
        // A schedule that would never be open is a mistake, whichever half of it changes.
        const json now = foldOf(cur());
        const json ses = now.contains("session") ? now["session"] : json();
        const long long o = p.contains("opensAt") ? qaku::jtime(p, "opensAt") : std::max(0LL, qaku::jtime(ses, "opensAt"));
        const long long c = p.contains("closesAt") ? qaku::jtime(p, "closesAt") : std::max(0LL, qaku::jtime(ses, "closesAt"));
        if (o > 0 && c > 0 && c <= o) return "{\"error\":\"it has to close after it opens\"}";
    }
    pushEvent(cur(), mkEvent(qaku::T::SESSION_CONFIG, nextHlc(cur()), p), true);
    saveSessions();   // a config patch may rename the session; refresh the registry title
    return snapshot();
}
std::string QakuCoreImpl::addAdmin(std::string memberId, std::string name) {
    std::lock_guard<std::recursive_mutex> lk(m_mtx); std::string g = adminGuard(); if (!g.empty()) return g;
    memberId = lower(trim(memberId));
    if (memberId.size() != 42 || memberId.compare(0, 2, "0x") != 0 || memberId.find_first_not_of("0123456789abcdef", 2) != std::string::npos)
        return "{\"error\":\"an admin is an address: 0x and 40 letters or digits\"}";
    pushEvent(cur(), mkEvent(qaku::T::ADMIN_ADD, nextHlc(cur()), {{"memberId", memberId}, {"name", name}}), true); return snapshot();
}
std::string QakuCoreImpl::removeAdmin(std::string memberId) {
    std::lock_guard<std::recursive_mutex> lk(m_mtx); std::string g = adminGuard(); if (!g.empty()) return g;
    pushEvent(cur(), mkEvent(qaku::T::ADMIN_REMOVE, nextHlc(cur()), {{"memberId", memberId}}), true); return snapshot();
}
// A one-time moderator invite (docs/adr/0001): a fresh ticket key goes into the link (returned as
// snapshot().inviteLink), its address
// into a member.invite. Whoever opens the link first becomes an admin (the fold checks the claim).
std::string QakuCoreImpl::createInvite() {
    std::lock_guard<std::recursive_mutex> lk(m_mtx); std::string g = adminGuard(); if (!g.empty()) return g;
    if (!cur().haveKey) return "{\"error\":\"no session key\"}";
    const std::string link = applyInvite(cur());
    if (link.empty()) return "{\"error\":\"could not make a ticket key\"}";
    cur().inviteLink = link;
    return snapshot();   // the link is in snapshot().inviteLink (shown once, never persisted)
}
std::string QakuCoreImpl::applyInvite(Session& s) {
    qaku::SignId t = qaku::generateIdentity();
    if (!t.valid) return "";
    pushEvent(s, mkEvent(qaku::T::MEMBER_INVITE, nextHlc(s), {{"ticket", t.address}, {"role", "admin"}}), true);
    return std::string(kShareScheme) + hex(s.identity.secret) + "&inv=" + hex(t.priv);
}
std::string QakuCoreImpl::revokeInvite(std::string ticket) {
    std::lock_guard<std::recursive_mutex> lk(m_mtx); std::string g = adminGuard(); if (!g.empty()) return g;
    ticket = lower(trim(ticket));
    if (ticket.empty()) return "{\"error\":\"ticket required\"}";
    pushEvent(cur(), mkEvent(qaku::T::MEMBER_INVITE, nextHlc(cur()), {{"ticket", ticket}, {"role", "revoke"}}), true);
    return snapshot();
}

// --- questions ---
// Guests can't ask, edit, upvote or vote before it opens, after it ends or while it's switched off;
// owner and admins can. "" = allowed. Every device's fold also drops such events (gateByPhase), so
// this only spares the guest a message nobody will count.
std::string QakuCoreImpl::guestPhaseGuard() {
    const json f = foldOf(cur());
    const std::string phase = f.contains("session") && f["session"].is_object() ? qaku::sessionPhase(f["session"], nowMs()) : "open";
    if (phase == "open" || adminGuard().empty()) return std::string();
    return phase == "scheduled" ? "{\"error\":\"this Q&A hasn't opened yet\"}" : "{\"error\":\"this Q&A is closed\"}";
}
std::string QakuCoreImpl::addQuestion(std::string content) {
    std::lock_guard<std::recursive_mutex> lk(m_mtx);
    if (trim(content).empty()) return "{\"error\":\"the question is empty\"}";
    { const std::string g = guestPhaseGuard(); if (!g.empty()) return g; }
    qaku::Bytes r(6); RAND_bytes(r.data(), 6);
    pushEvent(cur(), mkEvent(qaku::T::QUESTION_ADD, nextHlc(cur()), {{"questionId", qaku::toHex(r.data(),6)}, {"content", content}}), true); return snapshot();
}
std::string QakuCoreImpl::editQuestion(std::string questionId, std::string content) {
    std::lock_guard<std::recursive_mutex> lk(m_mtx);
    { const std::string g = guestPhaseGuard(); if (!g.empty()) return g; }
    pushEvent(cur(), mkEvent(qaku::T::QUESTION_EDIT, nextHlc(cur()), {{"questionId", questionId}, {"content", content}}), true); return snapshot();
}
std::string QakuCoreImpl::deleteQuestion(std::string questionId) {
    std::lock_guard<std::recursive_mutex> lk(m_mtx);
    { const std::string g = guestPhaseGuard(); if (!g.empty()) return g; }
    pushEvent(cur(), mkEvent(qaku::T::QUESTION_DELETE, nextHlc(cur()), {{"questionId", questionId}}), true); return snapshot();
}
std::string QakuCoreImpl::upvoteQuestion(std::string questionId, std::string up) {
    std::lock_guard<std::recursive_mutex> lk(m_mtx);
    { const std::string g = guestPhaseGuard(); if (!g.empty()) return g; }
    pushEvent(cur(), mkEvent(qaku::T::UPVOTE, nextHlc(cur()), {{"targetType","question"},{"targetId", questionId},{"up", argTrue(up)},{"voter", m_myAddress}}), true); return snapshot();
}
std::string QakuCoreImpl::upvoteAnswer(std::string answerId, std::string up) {
    std::lock_guard<std::recursive_mutex> lk(m_mtx);
    { const std::string g = guestPhaseGuard(); if (!g.empty()) return g; }
    pushEvent(cur(), mkEvent(qaku::T::UPVOTE, nextHlc(cur()), {{"targetType","answer"},{"targetId", answerId},{"up", argTrue(up)},{"voter", m_myAddress}}), true); return snapshot();
}

// --- answers + moderation ---
std::string QakuCoreImpl::postAnswer(std::string questionId, std::string content) {
    std::lock_guard<std::recursive_mutex> lk(m_mtx); std::string g = adminGuard(); if (!g.empty()) return g;
    qaku::Bytes r(6); RAND_bytes(r.data(), 6);
    pushEvent(cur(), mkEvent(qaku::T::ANSWER_POST, nextHlc(cur()), {{"answerId", qaku::toHex(r.data(),6)}, {"questionId", questionId}, {"content", content}}), true); return snapshot();
}
std::string QakuCoreImpl::acceptAnswer(std::string questionId, std::string answerId, std::string accepted) {
    std::lock_guard<std::recursive_mutex> lk(m_mtx); std::string g = adminGuard(); if (!g.empty()) return g;
    pushEvent(cur(), mkEvent(qaku::T::ANSWER_ACCEPT, nextHlc(cur()), {{"questionId", questionId}, {"answerId", answerId}, {"accepted", argTrue(accepted)}}), true); return snapshot();
}
std::string QakuCoreImpl::moderate(std::string questionId, std::string hidden) {
    std::lock_guard<std::recursive_mutex> lk(m_mtx); std::string g = adminGuard(); if (!g.empty()) return g;
    pushEvent(cur(), mkEvent(qaku::T::MODERATE, nextHlc(cur()), {{"questionId", questionId}, {"hidden", argTrue(hidden)}}), true); return snapshot();
}

// --- polls ---
// Options are normalized to [{id,title}] before signing: the fold drops an id-less option,
// so a bare ["Yes","No"] from the view would otherwise create a poll nobody can vote on.
// title and results are always written as plain strings (never null) so the signed payload
// round-trips byte-identically on every peer.
std::string QakuCoreImpl::createPoll(std::string question, std::string optionsJson, std::string active, std::string settingsJson) {
    std::lock_guard<std::recursive_mutex> lk(m_mtx); std::string g = adminGuard(); if (!g.empty()) return g;
    if (question.empty()) return "{\"error\":\"poll question required\"}";
    json in; try { in = json::parse(optionsJson); } catch (...) { return "{\"error\":\"bad options json\"}"; }
    if (!in.is_array()) return "{\"error\":\"options must be an array\"}";
    json opts = json::array(); std::set<std::string> seen;
    for (const auto& o : in) {
        std::string title = o.is_string() ? o.get<std::string>() : qaku::jstr(o, "title");
        std::string id = o.is_object() ? qaku::jstr(o, "id") : std::string();
        if (title.empty()) continue;
        if (id.empty() || seen.count(id)) { qaku::Bytes r(4); RAND_bytes(r.data(), 4); id = qaku::toHex(r.data(), 4); }
        seen.insert(id);
        opts.push_back({{"id", id}, {"title", title}});
    }
    if (opts.size() < 2) return "{\"error\":\"a poll needs at least 2 options\"}";
    json settings = json::object();
    if (!settingsJson.empty()) { try { settings = json::parse(settingsJson); } catch (...) { return "{\"error\":\"bad settings json\"}"; } }
    const std::string results = qaku::pollResults(settings);   // "always" unless "afterVote"
    qaku::Bytes r(6); RAND_bytes(r.data(), 6);
    pushEvent(cur(), mkEvent(qaku::T::POLL_CREATE, nextHlc(cur()), {{"pollId", qaku::toHex(r.data(),6)}, {"title", qaku::jstr(settings, "title")},
        {"question", question}, {"options", opts}, {"active", argTrue(active)}, {"results", results}}), true); return snapshot();
}
std::string QakuCoreImpl::setPollActive(std::string pollId, std::string active) {
    std::lock_guard<std::recursive_mutex> lk(m_mtx); std::string g = adminGuard(); if (!g.empty()) return g;
    pushEvent(cur(), mkEvent(qaku::T::POLL_SET_ACTIVE, nextHlc(cur()), {{"pollId", pollId}, {"active", argTrue(active)}}), true); return snapshot();
}
std::string QakuCoreImpl::deletePoll(std::string pollId) {
    std::lock_guard<std::recursive_mutex> lk(m_mtx); std::string g = adminGuard(); if (!g.empty()) return g;
    pushEvent(cur(), mkEvent(qaku::T::POLL_DELETE, nextHlc(cur()), {{"pollId", pollId}}), true); return snapshot();
}
std::string QakuCoreImpl::votePoll(std::string pollId, std::string optionId) {
    std::lock_guard<std::recursive_mutex> lk(m_mtx);
    { const std::string g = guestPhaseGuard(); if (!g.empty()) return g; }
    pushEvent(cur(), mkEvent(qaku::T::POLL_VOTE, nextHlc(cur()), {{"pollId", pollId}, {"optionId", optionId}, {"voter", m_myAddress}}), true); return snapshot();
}

// --- sync / transport ---
std::string QakuCoreImpl::ingestSealed(std::string sealedHex) {
    std::lock_guard<std::recursive_mutex> lk(m_mtx);
    if (!cur().haveKey) return "{\"error\":\"no session key\"}";
    try { qaku::Bytes s = fromHex(sealedHex); openAndPush(cur(), std::string(s.begin(), s.end())); }
    catch (const std::exception& e) { return std::string("{\"error\":\"") + e.what() + "\"}"; }
    return snapshot();
}

void QakuCoreImpl::bootstrapDelivery() {
    bool anyKey = false; for (auto& kv : m_sessions) if (kv.second.haveKey) { anyKey = true; break; }
    if (!anyKey || m_nodeReady || m_deliveryStarting) return;
    m_deliveryStarting = true;
    // Receive + readiness via the loam_core FACADE. loam_core owns the delivery node +
    // bearer(s), dedups across them, and hands us the payload as base64 of the ONCE-decoded
    // sealed bytes — i.e. loam_core's delivery_bearer already peeled delivery's outer wire
    // layer AND re-encoded, so payloadB64 here is byte-identical to what qaku's OLD toWire()
    // produced on the channel path (base64 of the sealed bytes). We therefore feed payloadB64
    // STRAIGHT into ingestPayload, which keeps doing its own double/single peel (mobile may
    // single- or double-encode). The two old receive paths (raw relay + SDS channel) collapse
    // into this one; loam_core is the authoritative channel path (channelPath=true).
    // (The delivery payload-shape variance — string / byte-array / {_bytes} — is now
    // loam_core's concern, not ours.)
    if (!m_loamWired) {
        m_loamWired = true;
        modules().loam_core.onReceived(
            [this](const std::string& topic, const std::string&, const std::string& payloadB64, int64_t) {
                if (!payloadB64.empty()) ingestPayload(topic, payloadB64, /*channelPath=*/true);
            });
        // Readiness: loam_core.start() returns early (async node bringup), so we learn the
        // node is actually up via statusChanged("Connected"). That's where we mark ready,
        // join every session's topic, and seed — replacing the old createNode→start success
        // callback.
        modules().loam_core.onStatusChanged([this](const std::string& s) {
            if (s != "Connected" || m_nodeReady) return;
            std::lock_guard<std::recursive_mutex> lk(m_mtx);
            try {
                m_nodeReady = true;
                joinAllTransports();
                setStatus("Connected");
                // The room on screen asks right away; the others within 15 s, spread out. Our own
                // events written while offline go out now, instead of waiting for a peer to ask.
                if (cur().haveKey && !cur().fresh) catchupRound(cur());
                for (auto& kv : m_sessions) {
                    paceReset(kv.second);
                    if (m_unpublished.empty()) continue;
                    const std::vector<Event> log = kv.second.log;
                    for (const auto& e : log) if (m_unpublished.count(e.id)) sealAndSend(kv.second, e);
                }
                publishState();
            } catch (const std::exception& ex) {
                fprintf(stderr, "QAKUDBG ready EXCEPTION: %s\n", ex.what());
            } catch (...) { fprintf(stderr, "QAKUDBG ready EXCEPTION (unknown)\n"); }
        });
    }
    setStatus("Connecting...");
    // loam_core (0.8.1 and later) knows the fleet's current entry nodes. Don't pin them here: the
    // logos.test node keys were rotated on 2026-11-27 and every pinned copy went stale.
    LogosMap cfg = { {"mode", "Core"}, {"preset", "logos.test"}, {"relay", true} };
    if (const char* ov = std::getenv("QAKU_DELIVERY_CFG")) {
        auto j = json::parse(ov, nullptr, false);
        if (j.is_object()) for (auto it = j.begin(); it != j.end(); ++it) cfg[it.key()] = it.value();
    }
    // loam-only flag, stripped before the rest goes to the delivery node: hubMode makes loam_core delay createNode by 1500ms so our onReceived handler IPC lands
    // before the node comes up (the headless "register handlers first" gap) — replacing qaku's
    // old QAKU_HUB QTimer::singleShot(1500) here.
    cfg["hubMode"] = (std::getenv("QAKU_HUB") != nullptr);
    std::string cfgStr = cfg.dump();
    fprintf(stderr, "QAKU bootstrapDelivery cfg=%s\n", cfgStr.c_str());
    // Route the node through the loam_core FACADE. One start() owns createNode+start (and the
    // hubMode delay); node READINESS arrives via the onStatusChanged("Connected") handler
    // wired above, not from these callbacks. setSenderId first so channelCreate uses our SDS
    // id. Both are fire-and-forget: loam_core methods return a status string ("" ok / error).
    modules().loam_core.setSenderIdAsync(m_deviceId, [](std::string) {});
    modules().loam_core.startAsync(cfgStr, [](std::string err) {
        if (!err.empty()) fprintf(stderr, "QAKUDBG loam_core.start returned: %s\n", err.c_str());
    });
}

void QakuCoreImpl::joinAllTransports() {
    for (auto& kv : m_sessions) if (kv.second.haveKey) joinTransport(kv.second);
}
void QakuCoreImpl::joinTransport(Session& s) {
    if (!s.haveKey || !m_nodeReady || s.subscribed) return;
    // loam_core.join() subscribes the content topic (+ creates the SDS channel with our
    // senderId when useChannels) — all peers join the one topic/channel. channelId ==
    // contentTopic == the session's derived topic.
    modules().loam_core.joinAsync(s.topic, [](std::string){});
    s.subscribed = true;
}

void QakuCoreImpl::sealAndSend(Session& s, const Event& e) {
    if (!s.haveKey || !m_nodeReady) return;   // not connected → our own event stays "queued"
    std::string plain = qaku::encodeEvent(e);
    qaku::Bytes sealed = qaku::seal(s.identity, e.id, qaku::Bytes(plain.begin(), plain.end()), s.topic);
    bool dispatched = deliverySend(s.topic, b64(sealed));
    // Handed to the reliable channel while connected → clear "queued" (only affects our own
    // authored events; received/reseeded ids aren't in the set). All synchronous on the Qt
    // thread — no cross-thread callback needed.
    if (dispatched && m_unpublished.erase(e.id)) saveUnpublished();
    m_txTotal++;
}

// Seal+send an RBSR control frame (fp/ids/need). Unlike an event it carries no immutable id, so it
// uses a RANDOM ephemeral nonce — a control frame must never be collapsed/deduped by the store.
// Received frames open fine: open() reads the nonce off the wire.
void QakuCoreImpl::sealAndSendJson(Session& s, const nlohmann::json& msg) {
    if (!s.haveKey || !m_nodeReady) return;
    std::string plain = msg.dump();
    qaku::Bytes r(16); RAND_bytes(r.data(), 16);
    std::string ephId = qaku::toHex(r.data(), 16);
    qaku::Bytes sealed = qaku::seal(s.identity, ephId, qaku::Bytes(plain.begin(), plain.end()), s.topic);
    deliverySend(s.topic, b64(sealed));
    m_txTotal++;
}

// One RBSR catch-up round: publish a bounded "fp" over the session's id-set. The peer's
// respond() splits/reconciles and serves ONLY the exact events either side lacks — never the whole
// log. Runs on connect and when the session's Pacer says so, for EVERY client, so dropped messages are
// recovered instead of lost. This is what replaces the whole-log SYNC_REQ flood (the 19KB frames).
void QakuCoreImpl::catchupRound(Session& s) {
    if (s.haveKey && m_nodeReady) sealAndSendJson(s, logos_sync::catchup::buildInitial(s.log, m_deviceId));
}
void QakuCoreImpl::paceReset(Session& s) { s.paceResetMs = nowMs(); s.pace.reset(s.paceResetMs); }

bool QakuCoreImpl::deliverySend(const std::string& topic, const std::string& sealedB64) {
    if (!m_nodeReady) return false;
    // loam_core.sendSealed fans our sealed payload (base64 TEXT of the sealed bytes) to every
    // bearer and owns the double-b64 wire framing + the array/string payload-representation
    // probe internally (delivery_bearer). The SINGLE-base64 seam is preserved end-to-end:
    // loam_core decodes once to the sealed bytes and its delivery_bearer re-encodes + lets
    // delivery add the outer layer, so a peer still does the same 1–2 peels the phone expects.
    // Fire-and-forget (async): a sync send would block the event-loop thread on a stalling
    // lightpush and freeze the module (the "core stuck" bug).
    modules().loam_core.sendSealedAsync(topic, sealedB64, [](std::string){});
    return true;
}

// Persist / restore the "queued" (unpublished) id set. Global (event ids are UUIDs, unique
// across sessions). Best-effort: a missing/corrupt file yields an empty set.
void QakuCoreImpl::saveUnpublished() {
    if (m_dataDir.empty()) return;
    json a = json::array(); for (const auto& id : m_unpublished) a.push_back(id);
    std::ofstream f(m_dataDir + "/unpublished.json", std::ios::trunc); if (f) f << a.dump();
}
void QakuCoreImpl::loadUnpublished() {
    if (m_dataDir.empty()) return;
    std::ifstream f(m_dataDir + "/unpublished.json"); if (!f) return;
    try { json a = json::parse(std::string((std::istreambuf_iterator<char>(f)), std::istreambuf_iterator<char>()));
          if (a.is_array()) { m_unpublished.clear(); for (auto& x : a) if (x.is_string()) m_unpublished.insert(x.get<std::string>()); }
    } catch (...) { /* ignore */ }
}

// AEAD-open one sealed byte-string with a session's key, then dispatch on the
// envelope type: an EVENT folds into the log; a SYNC_REQ (a peer that just joined
// asking for state) makes us re-serve our whole log so they catch up. Returns true
// iff the bytes decrypted with this session's key (so ingestPayload stops probing).
bool QakuCoreImpl::openAndPush(Session& s, const std::string& sealed) {
    std::string plain;
    try {
        qaku::Bytes bs(sealed.begin(), sealed.end());
        qaku::Bytes pt = qaku::open(s.identity, bs, s.topic);
        plain = std::string(pt.begin(), pt.end());
    } catch (const std::exception&) { return false; }
    m_rxOpened++;
    try {
        json o = json::parse(plain);
        // A peer wrote this frame: typed reads only (a wrong-typed field drops the frame, never throws).
        const std::string type = qaku::jstr(o, "type");
        // RBSR catch-up control frame (fp/ids/need): reconcile the id-set and serve/pull the EXACT
        // delta. respond() is a pure state-machine step; its replies + served events go back over the
        // channel and converge in a few rounds. This is the recovery path that a plain client lacked.
        const std::string t = qaku::jstr(o, "t");
        if (qaku::jget<int>(o, "v", 0) == 2 && (t == "fp" || t == "ids" || t == "need")) {
            if (!qaku::catchupWellFormed(o)) return true;   // malformed: respond() would throw / assert-abort
            auto stp = logos_sync::catchup::respond(s.log, o, m_deviceId);
            const long long now = nowMs();
            if (logos_sync::catchup::isRoot(o) && qaku::jstr(o, "from") != m_deviceId) {
                if (stp.replies.empty() && stp.serve.empty()) s.pace.heardSame(); else s.pace.heardDifferent(o, now);
            }
            // Several holders may answer one round: ask for, and serve, each event once.
            for (auto& reply : stp.replies) {
                if (qaku::jstr(reply, "t") == "need") {
                    json ids = json::array();
                    for (auto& x : reply["ids"]) if (s.asked.fresh(x.get<std::string>(), now)) ids.push_back(x);
                    if (ids.empty()) continue;
                    reply["ids"] = ids;
                }
                sealAndSendJson(s, reply);
            }
            for (auto& ev : stp.serve) if (s.served.fresh(ev.id, now)) sealAndSend(s, ev);
            return true;
        }
        if (type == "SYNC_REQ") {
            // A request flagged `rbsr` comes from a peer that also runs the fp/ids/need catch-up above,
            // which already sends it exactly what it lacks; re-serving the whole log too is pure flood.
            if (o.contains("rbsr")) return true;
            // Re-serve the whole log (idempotent — peers dedup by id). Ignore our own
            // request echoed back. Debounced to 3s so a reconnecting peer spamming
            // SYNC_REQ can't restack full re-serves into a flood, while still being
            // responsive for a genuine join.
            if (qaku::jstr(o, "from") != m_deviceId && nowMs() - m_lastSyncReserveMs >= 3000) {
                m_lastSyncReserveMs = nowMs();
                for (auto& e : s.log) sealAndSend(s, e);
            }
            return true;
        }
        if (type == "EVENT" && o.contains("event")) {
            if (!o["event"].is_object()) return true;
            Event e;
            try { e = qaku::eventFromJson(o["event"]); } catch (const std::exception&) { return true; }   // wrong-typed id/hlc: drop
            if (s.ids.count(e.id)) { m_rxDup++; return true; }
            m_rxNew++;
            pushEvent(s, e, false);
        }
    } catch (const std::exception&) { /* opened but not a valid envelope — still ours */ }
    return true;
}

void QakuCoreImpl::ingestPayload(const std::string& contentTopic, const std::string& payloadB64, bool channelPath) {
    std::lock_guard<std::recursive_mutex> lk(m_mtx);
    m_rxRaw++;
    // Route by content topic to the session that owns it (each Q&A = one topic).
    Session* sp = sessionForTopic(contentTopic);
    if (!sp) return;   // a message on a topic we don't hold (stray shard traffic)
    // Only the channel path counts toward rxSeen/rxOpenFail — the raw relay path
    // carries SDS-framed duplicates that never open (benign, not a real failure).
    if (channelPath) m_rxSeen++;
    // The wire payload is base64 text; a peer may single- OR double-encode. Try
    // the double-peel first (our + the phone's convention), then a single peel.
    std::string once = b64decode(payloadB64);
    if (openAndPush(*sp, b64decode(once))) { if (channelPath) fprintf(stderr, "QAKURX ingest OK double topic=%s\n", contentTopic.c_str()); return; }
    if (openAndPush(*sp, once))            { if (channelPath) fprintf(stderr, "QAKURX ingest OK single topic=%s\n", contentTopic.c_str()); return; }
    if (channelPath) {   // silent on the relay path (SDS-frame noise)
        fprintf(stderr, "QAKURX ingest OPENFAIL topic=%s plen=%zu (double+single both failed)\n", contentTopic.c_str(), payloadB64.size());
        m_rxOpenFail++;
    }
}

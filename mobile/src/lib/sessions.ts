// QAKU multi-session manager: ONE embedded node, N Q&As. Each joined Q&A ("room") has
// its own shared secret → seal/open key + derived content topic + event log; they all
// ride the shared loam-transport (multi-topic). This is qaku's analogue of KYM's
// multi-budget: a registry of joined rooms, per-room fold, and authoring that SIGNS with
// the room's identity (verifiable author) and SEALS with the room's household key.
// Identities (docs/adr/0001): a new room is bound to the Loam identity for (qaku, topic hash)
// when Loam holds a root — unlinkable across rooms — else to this device's key. The binding
// is stored with the room and never changes (a role in the room depends on it).
import * as transport from "./loam-transport";
import { deriveIdentity, topicFor, seal, open, newSecret, randToken as randSealToken, Identity as SealId } from "./crypto";
import { encodeEvent } from "./wire";
import { buildInitial, respond, isRoot } from "./catchup";
import { Pacer, Recent } from "./pace";
import { utf8Bytes, utf8Decode } from "./utf8";
import { getDeviceId } from "./device";
import { getIdentity, Identity, shortAddr } from "./identity";
import * as Crypto from "expo-crypto";
// @ts-ignore - shared reference implementation (metro resolves the relative .mjs)
import { computeState, sessionPhase } from "../../../packages/engine/src/engine.mjs";
// @ts-ignore
import { Clock, ev } from "../../../packages/contract/src/index.mjs";
// @ts-ignore
import { signEvent, stampAuthor, eventDigestHex, attachSignature, verifyEvent, identityFromPriv, signInviteClaim } from "../../../packages/contract/src/identity.mjs";
import * as SecureStore from "expo-secure-store";
import * as FileSystem from "expo-file-system";

// Durable local log store (the fix for "reload → empty Q&A": content must survive locally,
// not depend on re-pulling from a peer that may not exist). One JSON file per room.
const logPath = (h: string) => (FileSystem.documentDirectory || "") + "qaku-log-" + h + ".json";
const unconfirmedPath = () => (FileSystem.documentDirectory || "") + "qaku-unconfirmed.json";
async function loadLogFile(h: string): Promise<any[]> {
  try { const p = logPath(h); const info = await FileSystem.getInfoAsync(p); if (!info.exists) return []; const s = await FileSystem.readAsStringAsync(p); const a = JSON.parse(s); return Array.isArray(a) ? a : []; } catch { return []; }
}
async function saveLogFile(h: string, log: any[]) {
  try { await FileSystem.writeAsStringAsync(logPath(h), JSON.stringify(log)); } catch { /* best-effort */ }
}

const HEXC = "0123456789abcdef";
const hex = (b: Uint8Array) => { let s = ""; for (const x of b) s += HEXC[x >> 4] + HEXC[x & 15]; return s; };
const fromHex = (s: string) => { const a = new Uint8Array(s.length / 2); for (let i = 0; i < a.length; i++) a[i] = parseInt(s.substr(i * 2, 2), 16); return a; };
const rid = () => Math.random().toString(16).slice(2, 14);
const REG_KEY = "qaku-rooms-v1";

// idMode: "loam" = signed by Loam's identity for (qaku, topicHash); "device" (or missing, for
// rooms from before identities) = this device's key. idAddress/idPub: the Loam identity.
export type RoomMeta = { topicHash: string; secretHex: string; title: string; idMode?: "loam" | "device"; idAddress?: string; idPub?: string };
type Room = { meta: RoomMeta; sealId: SealId; topic: string; log: any[]; ids: Set<string>; clock: any; addr: string; deleted?: boolean;
  pace: Pacer; asked: Recent; served: Recent };   // when to open a catch-up round (loam-sync ADR 0021)

// The shareable pairing artifact — same secret-in-URL model as OG qaku. A moderator invite
// appends the one-time ticket key: qaku://join?s=<secret>&inv=<ticket key> (docs/adr/0001).
export const shareUriFor = (secretHex: string) => "qaku://join?s=" + secretHex;
export function parseJoinLink(input: string): { secret: string; inv: string } {
  const s = (input || "").trim();
  if (!s.startsWith("qaku://")) return { secret: s, inv: "" };
  const q = s.slice(s.indexOf("?") + 1);
  let secret = "", inv = "";
  for (const kv of q.split("&")) {
    const i = kv.indexOf("=");
    const k = i >= 0 ? kv.slice(0, i) : kv, v = i >= 0 ? kv.slice(i + 1).trim() : "";
    if (k === "s") secret = v; else if (k === "inv") inv = v;
  }
  return { secret, inv };
}
export function extractSecret(input: string): string { return parseJoinLink(input).secret; }

const LOAM_ADDR = /^0x[0-9a-f]{40}$/;
const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms));

// A control frame (catch-up round, ids, need, legacy SYNC_REQ) that is history: through Loam the store
// pull arrives on the live path, so it is told by its meta — source "history", or a network timestamp
// older than 90 s (the network's, not the sender's: a sender can't make an old frame look new). Events
// from history still fold; only control frames are skipped. No meta (an older Loam) = treat as live.
const STALE_CTRL_MS = 90_000;
// Catch-up rounds under RLN: one message per room per round, from one quota shared by every app on the
// phone. History already comes from the store pull on connect (a query, free), so rounds only need to
// find what a live peer has that the store doesn't: start at 60 s (not 15 s) and double to 10 min idle.
const QAKU_PACE = { minMs: 60_000, activeMs: 60_000, emptyMs: 120_000, maxMs: 600_000 };
function isStale(meta?: { tsMs: number; source: string }): boolean {
  if (!meta) return false;
  if (meta.source === "history") return true;
  return meta.tsMs > 0 && Date.now() - meta.tsMs > STALE_CTRL_MS;
}

export class Sessions {
  private rooms = new Map<string, Room>();   // topic -> Room
  private byHash = new Map<string, Room>();   // topicHash -> Room
  private identity: Identity | null = null;
  private deviceId = "";
  private saveTimers = new Map<string, any>();
  private lastSeed = new Map<string, number>();
  private seedTimer: any = null;
  loaded = false;   // local state (registry + logs) is in memory — UI can render now
  started = false;  // the node is up — safe to join/publish/sync
  syncing = false;  // a catch-up round is active / events still flowing — show a spinner
  private syncSettle: any = null;
  private seenTs = new Map<string, number>();   // topicHash -> latest question ts the user has seen
  private starred = new Set<string>();          // Q&As kept alive by the foreground service
  // Event ids we AUTHORED that aren't network-confirmed yet ("queued"). Durable, so a
  // question created during a mesh gap survives reload and keeps being retried until the
  // store echoes it back (proof it's actually on the network → "published"). See retryUnpublished.
  private unconfirmed = new Set<string>();
  private startTime = 0;
  private connectedAt = 0;
  onNewQuestion: ((topicHash: string, content: string, title: string) => void) | null = null;
  notifyAttempts = 0;   // diagnostic: how many times we've asked to fire a question notification
  myAddress = "";   // this DEVICE's key (rooms without Loam); a room's author address is addressIn(h)
  myName = "";
  identityError = "";   // last failure to sign with a room's Loam identity (shown in the room)
  inviteLinks: Record<string, string> = {};   // topicHash -> the invite link made last (shown once)
  nodeMode: "Core" | "Edge" = "Edge";   // Edge is the default (start() reads the saved choice; only an explicit "Core" opts in)
  useSharedNode = true;    // route through the device-wide Loam node if installed (default on; "0" = user opted out)
  listeners = new Set<() => void>();

  // Flag "syncing" for a few seconds; extended while events keep arriving, so the UI can
  // show "Syncing…" and clear it once a channel goes quiet.
  private markSyncing(ms = 3500) {
    if (!this.syncing) { this.syncing = true; this.emit(); }
    clearTimeout(this.syncSettle);
    this.syncSettle = setTimeout(() => { this.syncing = false; this.emit(); }, ms);
  }

  // Persist a room's log a short moment after it changes (batch bursts of ingests).
  private scheduleSave(room: Room) {
    const h = room.meta.topicHash;
    clearTimeout(this.saveTimers.get(h));
    if (room.deleted) return;
    this.saveTimers.set(h, setTimeout(() => { if (!room.deleted) saveLogFile(h, room.log); }, 400));
  }

  subscribe(fn: () => void) { this.listeners.add(fn); return () => this.listeners.delete(fn); }
  private emit() { for (const fn of this.listeners) fn(); }

  // --- registry persistence (secrets live here; the secret IS the access) ---
  private async loadRegistry(): Promise<RoomMeta[]> {
    try { const raw = await SecureStore.getItemAsync(REG_KEY); return raw ? JSON.parse(raw) : []; } catch { return []; }
  }
  private async saveRegistry() {
    const metas = [...this.byHash.values()].map((r) => r.meta);
    try { await SecureStore.setItemAsync(REG_KEY, JSON.stringify(metas)); } catch { /* */ }
  }

  private makeRoom(meta: RoomMeta): Room {
    const sealId = deriveIdentity(fromHex(meta.secretHex));
    const topic = topicFor(sealId);
    const addr = meta.idMode === "loam" && meta.idAddress ? meta.idAddress : this.myAddress;
    return { meta: { ...meta, topicHash: topic.split("/")[3] || meta.topicHash }, sealId, topic, log: [], ids: new Set(), clock: new Clock(addr), addr, pace: new Pacer(QAKU_PACE), asked: new Recent(), served: new Recent() };
  }

  // Bind a NEW room to an identity (docs/adr/0001), once. Loam holds a root → the Loam identity
  // for (qaku, topicHash), different in every room. No Loam / no root → this device's key.
  // Loam holds a root but can't hand out the identity (locked, not answering) → throw: falling
  // back to the device key would link this room to the others.
  private async bindIdentity(room: Room) {
    if (room.meta.idMode) return;
    const fallback = (e: string) => /no shared Loam node|update/i.test(e);   // own node / Loam too old: no identities
    let st: any = await transport.loamIdentityStatus().catch((e: any) => ({ error: String(e?.message || e) }));
    if (st && st.error && !fallback(String(st.error))) {   // transient (not connected yet / no answer): one retry
      await sleep(2000);
      st = await transport.loamIdentityStatus().catch((e: any) => ({ error: String(e?.message || e) }));
    }
    if (st && st.exists === true) {
      const id: any = await transport.loamIdentity(room.meta.topicHash).catch((e: any) => ({ error: String(e?.message || e) }));
      if (!id || id.error || !LOAM_ADDR.test(String(id.address))) throw new Error("Loam couldn't give an identity for this Q&A: " + ((id && id.error) || "bad answer") + ". Unlock Loam and try again.");
      room.meta = { ...room.meta, idMode: "loam", idAddress: id.address, idPub: id.pubHex };
    } else if (st && st.exists === false || (st && st.error && fallback(String(st.error)))) {
      room.meta = { ...room.meta, idMode: "device" };
    } else {
      throw new Error("Loam isn't answering (" + ((st && st.error) || "no answer") + "). Try again in a moment.");
    }
    room.addr = room.meta.idMode === "loam" ? room.meta.idAddress! : this.myAddress;
    room.clock.dev = room.addr;
  }

  // Sign an event as the room's identity. Loam-bound rooms: stamp the author, Loam signs the
  // digest (20 s timeout in hdCall), check it, attach. Throws on any failure — never re-signs
  // with the device key (that would link the room).
  private async signAs(room: Room, event: any) {
    if (room.meta.idMode !== "loam") { signEvent(this.identity, event); return; }
    stampAuthor(event, room.addr);
    const r: any = await transport.loamSign(room.meta.topicHash, eventDigestHex(event)).catch((e: any) => ({ error: String(e?.message || e) }));
    if (!r || r.error) throw new Error("Loam couldn't sign for this Q&A: " + ((r && r.error) || "no answer"));
    if (r.address !== room.addr) throw new Error("Loam answered with another identity for this Q&A");
    attachSignature(event, r.pub, r.sig);
    if (!verifyEvent(event)) throw new Error("Loam's signature didn't verify");
  }

  // Bring the node up on every joined room's topic; then pull history + ask peers.
  async start(onStatus?: (s: string) => void) {
    // 1) LOCAL FIRST — identity + every persisted Q&A + its log, from disk. No network
    // wait, so the UI can render the list immediately.
    this.identity = await getIdentity();
    this.myAddress = this.identity.address;
    this.deviceId = await getDeviceId();
    try { this.myName = (await SecureStore.getItemAsync("qaku-myname")) || ""; } catch { /* */ }
    try { const raw = await SecureStore.getItemAsync("qaku-seen"); if (raw) for (const [k, v] of Object.entries(JSON.parse(raw))) this.seenTs.set(k, Number(v)); } catch { /* */ }
    try { const raw = await SecureStore.getItemAsync("qaku-starred"); if (raw) this.starred = new Set(JSON.parse(raw)); } catch { /* */ }
    try { const m = await SecureStore.getItemAsync("qaku-nodemode"); this.nodeMode = m === "Core" ? "Core" : "Edge"; } catch { /* */ }
    transport.setNodeMode(this.nodeMode);   // must be set BEFORE transport.start()
    // Default ON: use Loam when it's installed (falls back to the embedded node otherwise). Opt-in left
    // most users on the internet-only embedded node and off the BLE mesh without knowing it.
    try { this.useSharedNode = (await SecureStore.getItemAsync("qaku-shared-node")) !== "0"; } catch { /* */ }
    // Opt into the device-wide shared node; falls back to an embedded node if the service
    // isn't installed. Must be set BEFORE the first transport call (backend is chosen once).
    (transport as any).preferServiceBackend?.(this.useSharedNode, "qaku");
    try { const p = unconfirmedPath(); const info = await FileSystem.getInfoAsync(p); if (info.exists) { const a = JSON.parse(await FileSystem.readAsStringAsync(p)); if (Array.isArray(a)) this.unconfirmed = new Set(a); } } catch { /* */ }
    this.startTime = Date.now();
    for (const meta of await this.loadRegistry()) {
      const room = this.makeRoom(meta);
      await this.hydrate(room);   // restore the persisted log
      this.rooms.set(room.topic, room); this.byHash.set(room.meta.topicHash, room);
    }
    this.loaded = true;
    this.emit();                  // UI shows the Q&As from disk NOW
    // 2) CONNECT in the background; content is already on screen while the node comes up.
    this.connect(onStatus);
  }

  private async connect(onStatus?: (s: string) => void) {
    try {
      await transport.start({ deviceId: this.deviceId, topics: [...this.rooms.keys()], onStatus, onReceive: (t, c, meta) => this.onCandidates(t, c, false, meta) });
      this.started = true;
      this.connectedAt = Date.now();
      this.emit();
      this.markSyncing(8000);   // initial catch-up window
      await transport.join([...this.rooms.keys()]).catch(() => {}); // catch rooms added during bring-up
      // One round per room now; after that each room's Pacer decides (loam-sync ADR 0021): frequent
      // while something happens or a peer disagrees, down to one per 10 min while idle. Under RLN
      // every message comes out of one budget per phone, and a fixed 30 s round per room spent it.
      this.resync(true);
      if (this.seedTimer) clearInterval(this.seedTimer);
      this.seedTimer = setInterval(() => {
        const now = Date.now();
        for (const room of this.rooms.values()) if (room.pace.due(now, room.log.length === 0)) this.sendCatchup(room);
      }, 5000);
      this.connectRetryMs = 15000;
    } catch (e: any) {
      // Local-first: posts keep working offline, so never give up on the connection — retry in the
      // background (15 s, backing off to 1 min). "Reopen to retry" left every sync path (catch-up,
      // queued re-sends, joining new rooms) dead until the app restarted.
      onStatus?.("offline — retrying…");
      setTimeout(() => { if (!this.started) this.connect(onStatus); }, this.connectRetryMs);
      this.connectRetryMs = Math.min(this.connectRetryMs * 2, 60000);
    }
  }
  private connectRetryMs = 15000;

  private syncRoom(room: Room) {
    this.sendCatchup(room);
    room.pace.reset(Date.now());
    transport.storeSync((t, cands) => this.onCandidates(t, cands, true)).then(() => this.emit()).catch(() => {});
  }

  // Full catch-up round across every room: ask peers to re-serve (SYNC_REQ), push ours,
  // and pull the fleet store once. Rate-limited. Retried a few times after connect and on
  // app foreground — a single SYNC_REQ can race a still-forming mesh, which is how a
  // question posted from Basecamp while the phone was offline got missed on reconnect.
  private lastResync = 0;
  async resync(force = false) {
    if (!this.started) return;
    const now = Date.now();
    if (!force && now - this.lastResync < 4000) return;     // coalesce rapid triggers (force = pull-to-refresh)
    this.lastResync = now;
    this.markSyncing();
    // PULL only (ask peers to re-serve). Pushing our whole log (seed) is handled by the
    // 60s seed timer + replies to incoming SYNC_REQ — keeping resync light so the 30s bg
    // loop and pull-to-refresh don't seal the whole log and jank the UI.
    // Rounds cost RLN quota (one message per room). The keep-alive (every 60 s) and app-foreground call
    // this too, and used to send a round in EVERY room and reset every Pacer to its fastest interval each
    // time: ~9 sends a minute with 9 rooms, the phone's whole quota. Now only a forced resync (connect,
    // pull-to-refresh) resets the Pacers, and the round itself comes from the Pacer (within 7.5–15 s),
    // not from here. The store pull below costs nothing (a query, not a publish).
    if (force) for (const room of this.rooms.values()) room.pace.reset(now);
    this.retryUnpublished();   // re-send anything still queued; storeSync below will confirm it
    try { await transport.storeSync((t, cands) => this.onCandidates(t, cands, true)); this.emit(); } catch { /* */ }
  }

  // Route an inbound payload to the room owning that topic; open with the room key; fold.
  // fromStore: replayed from the fleet store's history. Only events count there; old catch-up control
  // frames (fingerprints, requests) are stale and answering them would re-send events for nothing.
  // Sends per kind in the current RLN window (10 min): every send costs one message of the phone's
  // shared RLN quota (100 per window, all apps together). Shown in the Loam debug panel.
  private sendWin = 0;
  private sends = new Map<string, number>();
  private staleIgnored = 0;
  private countSend(kind: string) {
    const w = Math.floor(Date.now() / 600_000);
    if (w !== this.sendWin) { this.sendWin = w; this.sends.clear(); this.staleIgnored = 0; }
    this.sends.set(kind, (this.sends.get(kind) ?? 0) + 1);
  }
  sendStats(): { total: number; byKind: Record<string, number>; staleIgnored: number } {
    if (Math.floor(Date.now() / 600_000) !== this.sendWin) { this.sendWin = Math.floor(Date.now() / 600_000); this.sends.clear(); this.staleIgnored = 0; }
    let total = 0; for (const n of this.sends.values()) total += n;
    return { total, byKind: Object.fromEntries(this.sends), staleIgnored: this.staleIgnored };
  }

  private onCandidates(topic: string, candidates: Uint8Array[], fromStore = false, meta?: { tsMs: number; source: string }): boolean {
    const room = this.rooms.get(topic);
    if (!room) return false;
    // `candidates` are decode-alternatives of ONE message (single/double-b64/raw); the first
    // that open()s is the real one — process it and stop (the rest are garbage decodings).
    for (const cand of candidates) {
      let plain: Uint8Array;
      try { plain = open(room.sealId, cand, room.topic); } catch { continue; }
      try {
        const envlp = JSON.parse(utf8Decode(plain));
        if (envlp && envlp.type === "EVENT" && envlp.event) {
          // Seeing our own event return from the network confirms it published (clears the
          // "queued" badge). Do this even for a duplicate — ingest() dedups and won't emit.
          if (this.unconfirmed.delete(envlp.event.id)) { this.saveUnconfirmed(); this.emit(); }
          this.ingest(room, envlp.event);
        }
        else if (fromStore || isStale(meta)) { this.staleIgnored++; /* an old control frame (history, or older than 90 s by network time): answering it re-sends for nothing */ }
        else if (envlp && envlp.v === 2 && (envlp.t === "fp" || envlp.t === "ids" || envlp.t === "need")) this.onCatchup(room, envlp);
        // Legacy whole-log request. New peers mark theirs `rbsr` (their fingerprint round covers it) —
        // serving those too would bring back the re-broadcast flood between two new phones.
        else if (envlp && envlp.type === "SYNC_REQ" && !envlp.rbsr) this.serveLog(room, typeof envlp.from === "string" ? envlp.from : "");
      } catch { /* opened but not an envelope */ }
      return true;
    }
    return false;
  }

  // Restore a room's persisted log and advance its clock past every loaded event.
  private async hydrate(room: Room) {
    const log = await loadLogFile(room.meta.topicHash);
    for (const e of log) { if (e && e.id) { room.ids.add(e.id); try { room.clock.receive(e.hlc); } catch { /* */ } } }
    room.log = log;
  }

  private ingest(room: Room, event: any) {
    // Shape gate: the fold + HLC merge assume an id, a type and a {wall,dev} clock. A peer's
    // malformed event must be dropped here, not crash every later render of this room.
    if (!event || typeof event.id !== "string" || typeof event.type !== "string" || !event.hlc
        || typeof event.hlc.wall !== "number" || typeof event.hlc.dev !== "string") return;
    if (room.ids.has(event.id)) return;
    room.log = [...room.log, event];
    room.ids.add(event.id);
    room.pace.changed(Date.now());
    try { room.clock.receive(event.hlc); } catch { /* */ }
    this.scheduleSave(room);   // durable — survives reload without needing a peer
    if (this.syncing) this.markSyncing(2500);   // events flowing — keep "syncing" until quiet
    // Notify for a question in a starred Q&A that arrives AFTER the initial catch-up flood
    // (past ~12s from connect) — skew-proof: uses wall time since connect, not the event's
    // ts (which comes from another device's clock). Suppresses the reconnect backlog.
    if (event.type === "question.add" && event.dev !== room.addr && this.starred.has(room.meta.topicHash)
        && this.connectedAt > 0 && Date.now() - this.connectedAt > 12000) {
      this.notifyAttempts++;
      const st = this.state(room.meta.topicHash);
      // Prefer the folded Q&A title; fall back to a real meta title; never the "Q&A" placeholder.
      const title = (st.session && st.session.title) || (room.meta.title && room.meta.title !== "Q&A" ? room.meta.title : "QAKU");
      this.onNewQuestion?.(room.meta.topicHash, (event.payload && typeof event.payload.content === "string" && event.payload.content) || "New question", title);
    }
    this.emit();
  }

  // --- starred Q&As (kept alive by the foreground service) ---
  isStarred(topicHash: string): boolean { return this.starred.has(topicHash); }
  starredCount(): number { return this.starred.size; }
  starredHashes(): string[] { return [...this.starred]; }
  async toggleStar(topicHash: string) {
    if (this.starred.has(topicHash)) this.starred.delete(topicHash); else this.starred.add(topicHash);
    try { await SecureStore.setItemAsync("qaku-starred", JSON.stringify([...this.starred])); } catch { /* */ }
    this.emit();
  }

  private async publish(room: Room, envObj: any, kind?: string) {
    // Deterministic nonce keyed on the immutable event id (ADR 0011) → re-sealing an event
    // is byte-identical, so the fleet store dedups retransmits. Ephemeral control frames
    // (SYNC_REQ) get a fresh per-send token so a new catch-up request is never collapsed.
    const sealId =
      envObj?.type === "EVENT" && envObj?.event?.id
        ? String(envObj.event.id)
        : `${envObj?.type ?? "ctrl"}|${this.deviceId}|${randSealToken()}`;
    const sealed = seal(room.sealId, sealId, utf8Bytes(JSON.stringify(envObj)), room.topic);
    this.countSend(kind ?? (envObj?.v === 2 && typeof envObj?.t === "string" ? (envObj.t === "fp" && isRoot(envObj) ? "round" : envObj.t) : envObj?.type === "EVENT" ? "event" : String(envObj?.type ?? "ctrl")));
    await transport.publishSealed(room.topic, sealed);
  }
  private sendCatchup(room: Room) {
    this.publish(room, buildInitial(room.log, this.deviceId)).catch(() => {});
  }
  // RBSR step: answer a peer's fp/ids/need with narrower ranges, and send exactly the events it lacks.
  // At most one answer to a peer's round-opening fp per (room, peer) per 10 s: through Loam, store
  // history arrives like live messages, so replayed old rounds can't be told apart. Sub-range fps
  // continue a live exchange and are never throttled (that stalled big catch-ups).
  private lastCatchup = new Map<string, number>();
  private async onCatchup(room: Room, msg: any) {
    if (!msg || msg.from === this.deviceId) return;   // our own message echoed back
    const now = Date.now();
    const root = isRoot(msg);
    if (root) {
      const k = room.meta.topicHash + "|" + String(msg.from);
      if (now - (this.lastCatchup.get(k) || 0) < 10000) return;
      this.lastCatchup.set(k, now);
    }
    let step;
    try { step = respond(room.log, msg, this.deviceId); } catch { return; }
    if (root) { if (step.replies.length || step.serve.length) room.pace.heardDifferent(msg, now); else room.pace.heardSame(); }
    for (const r of step.replies) {
      // Several holders may answer one round: ask for each event once.
      if (r.t === "need") { r.ids = room.asked.fresh(r.ids, now); if (!r.ids.length) continue; }
      this.publish(room, r).catch(() => {});
    }
    const serve = step.serve.filter((e) => room.served.fresh([e.id], now).length);
    for (let i = 0; i < serve.length; i++) {
      this.publish(room, { v: 1, type: "EVENT", event: serve[i] }, "serve").catch(() => {});
      if ((i & 7) === 7) await new Promise((res) => setTimeout(res, 25));   // yield — never freeze the UI
    }
  }
  private serveLog(room: Room, from: string) {
    if (from && from === this.deviceId) return;
    this.seedRoom(room);
  }

  // Push (re-broadcast) a room's whole log so any SUBSCRIBED peer — e.g. a Basecamp that
  // just joined by secret — catches up WITHOUT having to send a SYNC_REQ (qaku_core never
  // does). Rate-limited per room; skips oversized logs to avoid a re-broadcast storm.
  private async seedRoom(room: Room) {
    if (room.log.length === 0 || room.log.length > 500) return;
    const now = Date.now();
    if (now - (this.lastSeed.get(room.meta.topicHash) || 0) < 30000) return;
    this.lastSeed.set(room.meta.topicHash, now);
    const log = room.log.slice();
    for (let i = 0; i < log.length; i++) {
      this.publish(room, { v: 1, type: "EVENT", event: log[i] }, "seed").catch(() => {});
      if ((i & 7) === 7) await new Promise((r) => setTimeout(r, 25)); // yield every 8 events — never freeze the UI
    }
  }

  // Author a signed event into a room: stamp HLC → sign (author=our address) → fold →
  // seal + publish. Returns immediately after local fold; publish is best-effort async.
  private async append(room: Room, type: string, payload: any) {
    if (!this.identity) return;
    const event = (ev as any)[type](room.clock.send(), payload);
    try { await this.signAs(room, event); }
    catch (e: any) { this.identityError = String(e?.message || e); this.emit(); throw e; }
    if (this.identityError) this.identityError = "";
    if (room.deleted) return;
    this.ingest(room, event);
    // Persist our OWN event to disk IMMEDIATELY (not the 400ms debounced save) — otherwise
    // "publish → kill the app → reopen" loses it before the timer fires. Durable before we
    // even attempt the network send.
    await this.flushSave(room);
    if (room.deleted) return;   // deleted while saving: don't queue a send for a room that's gone
    // Mark "queued" (durable) BEFORE the send, then attempt it. trySend clears it once the
    // send lands in a live mesh; a mesh-gap send stays queued and retryUnpublished resends.
    this.unconfirmed.add(event.id); this.saveUnconfirmed();
    await this.trySend(room, event);
  }

  // Write a room's log to disk NOW, cancelling any pending debounced save.
  private async flushSave(room: Room) {
    clearTimeout(this.saveTimers.get(room.meta.topicHash));
    if (room.deleted) return;
    await saveLogFile(room.meta.topicHash, room.log);
  }

  // Publish one event and, on success into a NON-EMPTY mesh, mark it published. mesh===0
  // means it was buffered with no peer to relay to → keep it queued (retry later). mesh<0
  // (not yet measured) is the healthy startup default → treat as sent. The store-echo path
  // in onCandidates is an extra backstop that confirms even if this heuristic was wrong.
  private async trySend(room: Room, event: any, kind = "own") {
    try {
      await this.publish(room, { v: 1, type: "EVENT", event }, kind);
      if (transport.counters.mesh !== 0 && this.unconfirmed.delete(event.id)) { this.saveUnconfirmed(); this.emit(); }
    } catch { /* stays queued — retryUnpublished will resend when the mesh is up */ }
  }

  private async saveUnconfirmed() {
    try { await FileSystem.writeAsStringAsync(unconfirmedPath(), JSON.stringify([...this.unconfirmed])); } catch { /* best-effort */ }
  }
  // Re-publish every still-queued event from the durable log. Cheap when nothing's pending
  // (the common case); the safety net when a send was dropped during a mesh gap.
  private retryUnpublished() {
    if (!this.started || this.unconfirmed.size === 0) return;
    for (const room of this.rooms.values())
      for (const e of room.log)
        if (this.unconfirmed.has(e.id)) this.trySend(room, e, "retry");
  }
  // Published = sent into a live mesh (or echoed back from the store). Not just "in our log".
  isPublished(evId: string): boolean { return !this.unconfirmed.has(evId); }
  pendingCount(): number { return this.unconfirmed.size; }
  unpublishedIn(topicHash: string): number {
    const r = this.byHash.get(topicHash); if (!r) return 0;
    let n = 0; for (const e of r.log) if (this.unconfirmed.has(e.id)) n++; return n;
  }

  // --- public API ---------------------------------------------------------
  async createRoom(title: string): Promise<string> {
    const secret = newSecret();
    const room = this.makeRoom({ topicHash: "", secretHex: hex(secret), title: title || "New Q&A" });
    await this.bindIdentity(room);   // before anything is authored: the creator's identity is the owner
    this.rooms.set(room.topic, room); this.byHash.set(room.meta.topicHash, room);
    await this.saveRegistry();
    if (this.started) await transport.join([room.topic]);
    // Author the session.create (owner = us) + our current name, then sync.
    try { await this.append(room, "sessionCreate", { sessionId: room.meta.topicHash, title: room.meta.title, description: "" }); }
    catch (e) { await this.deleteRoom(room.meta.topicHash); throw e; }   // no owner-less room left behind
    if (this.myName) await this.append(room, "profileSet", { name: this.myName }).catch(() => {});
    this.emit();
    if (this.started) this.syncRoom(room);
    return room.meta.topicHash;
  }

  // In-flight joins by topicHash. joinRoom awaits (hydrate, registry, transport) before the
  // room is registered, so two concurrent calls for the same secret (a double-tap, a QR
  // scanned on consecutive frames) would both pass the "already joined" check and each
  // register a room + author a profile.set. The second caller gets the first one's promise.
  private joining = new Map<string, Promise<string>>();

  async joinRoom(secretInput: string): Promise<string> {
    const link = parseJoinLink(secretInput);
    const sh = link.secret.toLowerCase();
    if (!/^[0-9a-f]{64}$/.test(sh)) throw new Error("Secret must be 64 hex chars or a qaku://join link.");
    const inv = link.inv.toLowerCase();
    if (inv && !/^[0-9a-f]{64}$/.test(inv)) throw new Error("This invite link is damaged (bad inv=).");
    const room = this.makeRoom({ topicHash: "", secretHex: sh, title: "Q&A" });
    const h = room.meta.topicHash;
    let p: Promise<string>;
    if (this.byHash.has(h)) p = Promise.resolve(h); // already joined
    else {
      const inflight = this.joining.get(h);
      p = inflight || this.doJoinRoom(room).finally(() => { this.joining.delete(h); });
      if (!inflight) this.joining.set(h, p);
    }
    const joined = await p;
    if (inv) await this.claimInvite(joined, fromHex(inv));
    return joined;
  }

  // Redeem a moderator invite ticket (docs/adr/0001): prove we hold the ticket key, for OUR
  // address in this room. The fold makes us admin if the ticket is pending (first claim wins).
  private async claimInvite(h: string, ticketPriv: Uint8Array) {
    const room = this.byHash.get(h); if (!room) return;
    let c: { ticket: string; ticketPub: string; ticketSig: string };
    try { c = signInviteClaim(ticketPriv, h, room.addr); } catch { throw new Error("This invite link is damaged (bad ticket key)."); }
    await this.append(room, "memberClaim", { ticket: c.ticket, ticketPub: c.ticketPub, member: room.addr, ticketSig: c.ticketSig });
  }

  // Make a one-time moderator invite (owner/admin): a fresh ticket key goes into the link, its
  // address into a signed member.invite. Returns the link (also kept in inviteLinks to show once).
  async createInvite(h: string): Promise<string> {
    const room = this.byHash.get(h); if (!room) throw new Error("No such Q&A");
    let priv: Uint8Array | null = null;
    for (let i = 0; i < 8 && !priv; i++) { const p = Crypto.getRandomBytes(32); try { identityFromPriv(p); priv = p; } catch { /* invalid scalar */ } }
    if (!priv) throw new Error("could not make a ticket key");
    const t = identityFromPriv(priv);
    await this.append(room, "memberInvite", { ticket: t.address, role: "admin" });
    const link = shareUriFor(room.meta.secretHex) + "&inv=" + hex(priv);
    this.inviteLinks[h] = link; this.emit();
    return link;
  }
  revokeInvite(h: string, ticket: string) { const r = this.byHash.get(h); return r ? this.append(r, "memberInvite", { ticket, role: "revoke" }) : Promise.resolve(); }
  pendingInvites(h: string): string[] { return Object.keys(this.state(h).invites || {}); }

  private async doJoinRoom(room: Room): Promise<string> {
    await this.bindIdentity(room);   // before registering: a failed bind leaves no half-joined room
    await this.hydrate(room);   // restore any prior local log for this room
    this.rooms.set(room.topic, room); this.byHash.set(room.meta.topicHash, room);
    await this.saveRegistry();
    if (this.started) { await transport.join([room.topic]); this.syncRoom(room); }
    if (this.myName) await this.append(room, "profileSet", { name: this.myName }).catch(() => {});
    this.emit();
    return room.meta.topicHash;
  }

  // Delete a Q&A from THIS device: registry entry, log file, star, unread mark and queued sends.
  // Other members keep it; re-joining with its secret/QR brings it back (history re-syncs from them).
  // Frames that still arrive on its topic are ignored (onCandidates finds no room).
  async deleteRoom(topicHash: string) {
    const room = this.byHash.get(topicHash); if (!room) return;
    room.deleted = true;   // in-flight appends/saves check this and stop
    this.rooms.delete(room.topic); this.byHash.delete(topicHash);
    clearTimeout(this.saveTimers.get(topicHash)); this.saveTimers.delete(topicHash);
    for (const e of room.log) this.unconfirmed.delete(e.id);
    this.saveUnconfirmed();
    this.lastSeed.delete(topicHash);
    if (this.starred.delete(topicHash)) { try { await SecureStore.setItemAsync("qaku-starred", JSON.stringify([...this.starred])); } catch { /* */ } }
    if (this.seenTs.delete(topicHash)) { try { await SecureStore.setItemAsync("qaku-seen", JSON.stringify(Object.fromEntries(this.seenTs))); } catch { /* */ } }
    try { await FileSystem.deleteAsync(logPath(topicHash), { idempotent: true }); } catch { /* */ }
    // A save already writing when we deleted can finish afterwards and leave the file behind: sweep again.
    setTimeout(() => { FileSystem.deleteAsync(logPath(topicHash), { idempotent: true }).catch(() => {}); }, 2000);
    await this.saveRegistry(); this.emit();
  }

  // Set our display name: persist locally (so it shows on the home screen + survives
  // reload independent of any room), then publish a signed profile.set to EVERY room.
  async setName(name: string) {
    this.myName = name;
    try { await SecureStore.setItemAsync("qaku-myname", name); } catch { /* */ }
    // One room failing to sign (its Loam identity locked) must not stop the others.
    for (const room of this.rooms.values()) await this.append(room, "profileSet", { name }).catch(() => {});
    this.emit();
  }
  async currentName(topicHash: string): Promise<string> {
    const st = this.state(topicHash); return (st.names && st.names[this.addressIn(topicHash)]) || "";
  }
  // Persist the Core/Edge choice. The node reads mode only at start(), so a change
  // takes effect on the next app launch — the UI tells the user to relaunch.
  async setNodeMode(m: "Core" | "Edge") {
    this.nodeMode = m === "Core" ? "Core" : "Edge";
    try { await SecureStore.setItemAsync("qaku-nodemode", this.nodeMode); } catch { /* */ }
    this.emit();
  }
  // Toggle routing through the device-wide Logos Delivery service. Read at start(), so a
  // change takes effect on the next launch (the UI tells the user to relaunch).
  async setUseSharedNode(b: boolean) {
    this.useSharedNode = b;
    try { await SecureStore.setItemAsync("qaku-shared-node", b ? "1" : "0"); } catch { /* */ }
    this.emit();
  }

  // Guests can ask only while the room is open (ADR 0002); owner and admins can prepare questions.
  ask(h: string, content: string) {
    const r = this.byHash.get(h); if (!r) return Promise.resolve();
    const p = this.phase(h);
    if (p !== "open" && !this.isAdmin(h)) return Promise.reject(new Error(p === "scheduled" ? "This Q&A hasn't opened yet" : "This Q&A is closed"));
    return this.append(r, "questionAdd", { questionId: rid(), content });
  }
  upvote(h: string, targetId: string, up = true) { const r = this.byHash.get(h); return r ? this.append(r, "upvote", { targetId, up }) : Promise.resolve(); }
  postAnswer(h: string, questionId: string, content: string) { const r = this.byHash.get(h); return r ? this.append(r, "answerPost", { answerId: rid(), questionId, content, author: r.addr }) : Promise.resolve(); }
  acceptAnswer(h: string, questionId: string, answerId: string, accepted = true) { const r = this.byHash.get(h); return r ? this.append(r, "answerAccept", { questionId, answerId, accepted }) : Promise.resolve(); }
  moderate(h: string, questionId: string, hidden: boolean) { const r = this.byHash.get(h); return r ? this.append(r, "moderate", { questionId, hidden }) : Promise.resolve(); }
  setOpen(h: string, enabled: boolean) { const r = this.byHash.get(h); return r ? this.append(r, "sessionConfig", { enabled }) : Promise.resolve(); }
  addAdmin(h: string, memberId: string, name = "") { const r = this.byHash.get(h); return r ? this.append(r, "adminAdd", { memberId, name }) : Promise.resolve(); }
  removeAdmin(h: string, memberId: string) { const r = this.byHash.get(h); return r ? this.append(r, "adminRemove", { memberId }) : Promise.resolve(); }
  // --- polls (owner/admin create/open-close/delete; anyone votes). Local-first like the rest:
  // append() folds + persists before the send. Every payload field is a defined value (a
  // signed payload with an undefined field fails verification after the JSON round-trip).
  createPoll(h: string, p: { title?: string; question: string; options: string[]; active: boolean; results: "always" | "afterVote" }) {
    const r = this.byHash.get(h); if (!r) return Promise.resolve();
    const options = p.options.map((t) => t.trim()).filter(Boolean).map((title) => ({ id: rid(), title }));
    return this.append(r, "pollCreate", { pollId: rid(), title: (p.title || "").trim(), question: p.question.trim(), options, active: !!p.active, results: p.results === "afterVote" ? "afterVote" : "always" });
  }
  setPollActive(h: string, pollId: string, active: boolean) { const r = this.byHash.get(h); return r ? this.append(r, "pollSetActive", { pollId, active }) : Promise.resolve(); }
  deletePoll(h: string, pollId: string) { const r = this.byHash.get(h); return r ? this.append(r, "pollDelete", { pollId }) : Promise.resolve(); }
  // One live vote per identity: a later vote replaces ours (engine LWW per author).
  votePoll(h: string, pollId: string, optionId: string) { const r = this.byHash.get(h); return r ? this.append(r, "pollVote", { pollId, optionId, voter: r.addr }) : Promise.resolve(); }
  // Our author address in a room (its Loam identity, or the device key).
  addressIn(h: string): string { return this.byHash.get(h)?.addr || this.myAddress; }
  identityModeIn(h: string): "loam" | "device" { return this.byHash.get(h)?.meta.idMode === "loam" ? "loam" : "device"; }
  isOwner(h: string): boolean { const r = this.byHash.get(h); return !!r && this.state(h).owner === r.addr; }
  ownerOf(h: string): string { return this.state(h).owner || ""; }
  adminsOf(h: string): string[] { return this.state(h).admins || []; }
  sessionOpen(h: string): boolean { return this.phase(h) === "open"; }
  // "open" | "scheduled" | "ended" | "closed", from the signed settings and this phone's clock (ADR 0002).
  phase(h: string, now = Date.now()): string { const st = this.state(h); return st.session ? sessionPhase(st.session, now) : "open"; }
  schedule(h: string): { opensAt: number; closesAt: number } { const s = this.state(h).session || {}; return { opensAt: s.opensAt || 0, closesAt: s.closesAt || 0 }; }
  // Owner/admin: any of title, description, enabled, moderationEnabled, opensAt, closesAt (0 clears a time).
  configure(h: string, patch: { title?: string; description?: string; enabled?: boolean; moderationEnabled?: boolean; opensAt?: number; closesAt?: number }) {
    const r = this.byHash.get(h); return r ? this.append(r, "sessionConfig", patch) : Promise.resolve();
  }

  // Memoized fold: the log is append-only, so its length is a reliable "changed" key.
  // Without this, computeState ran on every render (3s tick + every emit) for a big log,
  // which is the ongoing sluggishness.
  // Folded as this device's identity so each poll carries myVote (our live option or null).
  // roomId = the topic hash: invite claims are bound to it (docs/adr/0001).
  private stateCache = new Map<string, { n: number; me: string; st: any }>();
  state(topicHash: string): any {
    const r = this.byHash.get(topicHash); if (!r) return { questions: [], polls: [], names: {}, invites: {} };
    const c = this.stateCache.get(topicHash);
    if (c && c.n === r.log.length && c.me === r.addr) return c.st;
    let st: any;
    // Never let one bad event take the screen down: keep the last good fold (or an empty one).
    try { st = computeState(r.log, { me: r.addr, roomId: topicHash }); } catch (e) { console.warn("qaku: fold failed", e); return c ? c.st : { questions: [], polls: [], names: {}, invites: {} }; }
    this.stateCache.set(topicHash, { n: r.log.length, me: r.addr, st });
    return st;
  }
  secretHex(topicHash: string): string { return this.byHash.get(topicHash)?.meta.secretHex || ""; }
  isAdmin(topicHash: string): boolean { const st = this.state(topicHash); return !!(st.admins && st.admins.indexOf(this.addressIn(topicHash)) >= 0); }
  displayName(topicHash: string, addr: string): string { const st = this.state(topicHash); return (st.names && st.names[addr]) || shortAddr(addr); }
  // Cheap title (no fold) for the room header fallback — avoids computeState in render.
  metaTitle(topicHash: string): string { return this.byHash.get(topicHash)?.meta.title || ""; }

  // Mark every current question in a room as seen (clears its unread badge). Persisted.
  async markSeen(topicHash: string) {
    const r = this.byHash.get(topicHash); if (!r) return;
    const st = this.state(topicHash);
    let maxTs = this.seenTs.get(topicHash) || 0;
    for (const q of (st.questions || [])) if (q.ts > maxTs) maxTs = q.ts;
    this.seenTs.set(topicHash, maxTs);
    try { await SecureStore.setItemAsync("qaku-seen", JSON.stringify(Object.fromEntries(this.seenTs))); } catch { /* */ }
    this.emit();
  }

  // Room list for the home screen: title + question count + open/closed.
  list(): { topicHash: string; title: string; questions: number; owned: boolean; admin: boolean; unread: number }[] {
    return [...this.byHash.values()].map((r) => {
      const st = this.state(r.meta.topicHash);
      const qs = st.questions || [];
      const seen = this.seenTs.get(r.meta.topicHash) || 0;
      return { topicHash: r.meta.topicHash, title: (st.session && st.session.title) || r.meta.title, questions: qs.length, owned: st.owner === r.addr, admin: st.owner !== r.addr && (st.admins || []).indexOf(r.addr) >= 0, unread: qs.filter((q: any) => q.ts > seen).length };
    });
  }
}

// Process-wide singleton — shared by the React tree AND the background-actions task, so
// the node + logs persist across foreground/background as one instance.
export const sessions = new Sessions();

// Shared JS<->C++ rule vectors (review 2026-09-30). Each case is a raw event log (the
// same bytes a peer could put on the wire) plus the projection both engines must fold
// it to. gen-rules-vectors.mjs writes these + the JS projection to vectors/rules.json;
// rules.test.mjs checks the JS engine against it, qaku_core/test/engine_harness.cpp
// checks the C++ engine against the SAME file (the parity guard).

// Raw event (no signature: participant events are always admitted, gated ones are
// legacy-admitted in the default permissive mode, and the C++ fold has no sig gate).
export function E(id, type, wall, dev, payload) {
  return { v: 1, id, type, hlc: { wall, ctr: 0, dev }, dev, payload };
}

// A case may carry `me` (the viewer's address): both engines fold it with that viewer so
// each poll's myVote is compared too.
// The part of the fold both engines emit identically (JS adds `verified`, C++ doesn't).
export function project(st) {
  const s = st.session;
  return {
    session: s ? { id: s.id, title: s.title, description: s.description, enabled: s.enabled, moderationEnabled: s.moderationEnabled, opensAt: s.opensAt || 0, closesAt: s.closesAt || 0 } : null,
    owner: st.owner || "",
    admins: [...st.admins].sort(),
    invites: st.invites,
    names: st.names,
    questions: st.questions.map((q) => ({
      id: q.id, content: q.content, author: q.author, moderated: q.moderated,
      acceptedAnswerId: q.acceptedAnswerId, upvotes: q.upvotes, upvoters: q.upvoters,
      answers: q.answers.map((a) => ({ id: a.id, content: a.content, author: a.author, accepted: a.accepted, upvoters: a.upvoters })),
    })),
    polls: st.polls.map((p) => ({ id: p.id, title: p.title, question: p.question, options: p.options, active: p.active, results: p.results, tally: p.tally, votes: p.votes, myVote: p.myVote })),
    eventCount: st.eventCount,
  };
}

const create = (wall = 1) => E("e-create", "session.create", wall, "S", { sessionId: "sess", title: "Town Hall", description: "" });

export const cases = [
  {
    name: "upvote/poll voter is the author, payload.voter ignored",
    events: [
      create(),
      E("e-q1", "question.add", 10, "A", { questionId: "q1", content: "hello" }),
      E("e-u1", "upvote", 20, "B", { targetType: "question", targetId: "q1", up: true, voter: "X1" }),
      E("e-u2", "upvote", 21, "B", { targetType: "question", targetId: "q1", up: true, voter: "X2" }),
      E("e-u3", "upvote", 22, "B", { targetType: "question", targetId: "q1", up: true, voter: "X3" }),
      E("e-u4", "upvote", 23, "C", { targetType: "question", targetId: "q1", up: true, voter: "B" }),
      E("e-u5", "upvote", 24, "C", { targetType: "question", targetId: "q1", up: false }),   // C retracts its OWN vote only
      E("e-p1", "poll.create", 30, "S", { pollId: "p1", question: "Pick", options: [{ id: "o1", title: "A" }, { id: "o2", title: "B" }], active: true }),
      E("e-v1", "poll.vote", 40, "C", { pollId: "p1", optionId: "o1", voter: "Y1" }),
      E("e-v2", "poll.vote", 41, "C", { pollId: "p1", optionId: "o2", voter: "Y2" }),
      E("e-v3", "poll.vote", 42, "D", { pollId: "p1", optionId: "o1", voter: "C" }),
    ],
  },
  {
    name: "first question.add wins; creatorOf is the first writer",
    events: [
      create(),
      E("e-qa", "question.add", 10, "A", { questionId: "q1", content: "original" }),
      E("e-qm", "question.add", 20, "M", { questionId: "q1", content: "hijacked", author: "A" }),
      E("e-em", "question.edit", 30, "M", { questionId: "q1", content: "edited by M" }),   // rejected: M is not the creator
      E("e-dm", "question.delete", 31, "M", { questionId: "q1" }),                          // rejected too
      E("e-ea", "question.edit", 40, "A", { questionId: "q1", content: "edited by A" }),   // accepted: A created q1
      E("e-an1", "answer.post", 50, "S", { answerId: "a1", questionId: "q1", content: "first answer" }),
      E("e-an2", "answer.post", 51, "S", { answerId: "a1", questionId: "q1", content: "dup answer" }),
    ],
  },
  {
    name: "malformed payloads never throw and fold identically",
    events: [
      create(),
      E("e-cfg", "session.config", 5, "S", { title: 42, description: null, enabled: "no", moderationEnabled: true }),
      E("e-p1", "poll.create", 10, "S", { pollId: "p1", question: "bad options", options: "not-an-array", active: "yes" }),
      E("e-p2", "poll.create", 11, "S", { pollId: "p2", question: 7, options: [null, 5, "x", [1], { id: "o1", title: "ok" }, { title: "no id" }], active: true }),
      E("e-v1", "poll.vote", 12, "C", { pollId: "p2", optionId: "o1" }),
      E("e-v2", "poll.vote", 13, "D", { pollId: "p2", optionId: 99 }),
      E("e-v3", "poll.vote", 14, "F", { pollId: "p2", optionId: "constructor" }),
      E("e-q1", "question.add", 20, "A", { questionId: "q1", content: 42 }),
      E("e-q2", "question.add", 21, "B", { questionId: "q2", content: { x: 1 }, author: 7 }),
      E("e-q3", "question.add", 22, "C", "a string payload"),
      E("e-q4", "question.add", 23, "D", { questionId: "q4", content: "fine" }),
      E("e-ed", "question.edit", 24, "D", { questionId: "q4", content: ["not", "a", "string"] }),
      E("e-u1", "upvote", 25, "B", { targetId: "q4", up: "yes" }),
      E("e-u2", "upvote", 26, "C", { targetId: 5, up: true }),
      E("e-mod", "moderate", 27, "S", { questionId: "q1", hidden: 1 }),
      E("e-acc", "answer.accept", 28, "S", { questionId: "q4", answerId: 3, accepted: "true" }),
      E("e-n1", "profile.set", 30, "A", { name: 12345 }),
      E("e-n2", "profile.set", 31, "B", { name: null }),
      E("e-adm", "admin.add", 32, "S", { memberId: { evil: true } }),
    ],
  },
  {
    name: "display names are clipped to 40 code points, never mid-character",
    events: [
      create(),
      // 45 x U+00E9 (2 bytes each): a 40-BYTE cut split the 20th char's sequence.
      E("e-n1", "profile.set", 10, "A", { name: "é".repeat(45) }),
      // 41 emoji (4 bytes / a UTF-16 surrogate pair each): a UTF-16 slice split a pair.
      E("e-n2", "profile.set", 11, "B", { name: "\u{1F600}".repeat(41) }),
      E("e-n3", "profile.set", 12, "C", { name: "x".repeat(39) + "\u{1F600}\u{1F600}" }),
    ],
  },
  {
    name: "a vote on a closed poll is ignored; reopening lets it count (HLC order)",
    me: "B",
    events: [
      create(),
      E("e-p1", "poll.create", 10, "S", { pollId: "p1", question: "Now?", options: [{ id: "o1", title: "Yes" }, { id: "o2", title: "No" }], active: false }),
      E("e-v1", "poll.vote", 20, "A", { pollId: "p1", optionId: "o1" }),        // closed: ignored
      E("e-on", "poll.setActive", 30, "S", { pollId: "p1", active: true }),
      E("e-v2", "poll.vote", 40, "B", { pollId: "p1", optionId: "o2" }),        // open: counts
      E("e-off", "poll.setActive", 50, "S", { pollId: "p1", active: false }),
      E("e-v3", "poll.vote", 60, "B", { pollId: "p1", optionId: "o1" }),        // closed again: B's change ignored
      E("e-v4", "poll.vote", 61, "C", { pollId: "p1", optionId: "o1" }),        // closed: ignored
    ],
  },
  {
    name: "a changed vote replaces the voter's earlier one (LWW per author) + myVote",
    me: "A",
    events: [
      create(),
      E("e-p1", "poll.create", 10, "S", { pollId: "p1", title: "Lunch", question: "Where?", options: [{ id: "o1", title: "Pizza" }, { id: "o2", title: "Sushi" }, { id: "o3", title: "Tacos" }], active: true }),
      E("e-v1", "poll.vote", 20, "A", { pollId: "p1", optionId: "o1" }),
      E("e-v2", "poll.vote", 21, "B", { pollId: "p1", optionId: "o1" }),
      E("e-v3", "poll.vote", 30, "A", { pollId: "p1", optionId: "o3" }),        // A changes its mind
      E("e-p2", "poll.create", 40, "S", { pollId: "p2", question: "Unvoted by me", options: [{ id: "x", title: "X" }], active: true }),
      E("e-v4", "poll.vote", 41, "B", { pollId: "p2", optionId: "x" }),
      E("e-p3", "poll.create", 50, "S", { pollId: "p3", question: "Bad option", options: [{ id: "y", title: "Y" }], active: true }),
      E("e-v5", "poll.vote", 51, "A", { pollId: "p3", optionId: "nope" }),      // unknown option: not counted, myVote null
    ],
  },
  {
    name: "results visibility: default always, afterVote kept, anything else is always",
    events: [
      create(),
      E("e-p1", "poll.create", 10, "S", { pollId: "p1", question: "old poll", options: [{ id: "o1", title: "A" }], active: true }),
      E("e-p2", "poll.create", 11, "S", { pollId: "p2", question: "hidden", options: [{ id: "o1", title: "A" }], active: true, results: "afterVote" }),
      E("e-p3", "poll.create", 12, "S", { pollId: "p3", question: "junk", options: [{ id: "o1", title: "A" }], active: true, results: 7 }),
      E("e-p4", "poll.create", 13, "S", { pollId: "p4", question: "unknown", options: [{ id: "o1", title: "A" }], active: true, results: "never" }),
      E("e-p5", "poll.create", 14, "S", { pollId: "p5", question: "explicit", options: [{ id: "o1", title: "A" }], active: true, results: "always" }),
    ],
  },
  {
    name: "non-object payloads and wrong-typed ids are skipped, never thrown",
    events: [
      create(),
      E("e-x1", "question.add", 10, "A", null),
      E("e-x2", "question.add", 11, "B", ["q-arr", "content"]),
      E("e-x3", "question.add", 12, "C", { questionId: 77, content: "numeric id" }),
      E("e-x4", "question.add", 13, "D", { questionId: "q1", content: "ok" }),
      E("e-x5", "question.edit", 14, "D", 42),
      E("e-x6", "question.delete", 15, "D", { questionId: ["q1"] }),
      E("e-x7", "answer.post", 16, "S", [1, 2, 3]),
      E("e-x8", "answer.post", 17, "S", { answerId: 5, questionId: "q1", content: "numeric answer id" }),
      E("e-x9", "answer.post", 18, "S", { answerId: "a1", questionId: { q: 1 }, content: "object question id" }),
      E("e-xa", "poll.create", 19, "S", { pollId: 9, question: "numeric poll id", options: [{ id: "o", title: "o" }], active: true }),
      E("e-xb", "poll.create", 20, "S", true),
      E("e-xc", "poll.vote", 21, "A", { pollId: null, optionId: "o" }),
      E("e-xd", "upvote", 22, "B", "q1"),
      E("e-xe", "moderate", 23, "S", null),
      E("e-xf", "session.config", 24, "S", "title"),
      E("e-xg", "profile.set", 25, "A", ["name"]),
      E("e-xh", "admin.remove", 26, "S", null),
    ],
  },
  {
    name: "schedule: last write wins per field, 0 clears, only an admin sets it, bad values are ignored",
    events: [
      create(),
      E("e-s1", "session.config", 2, "S", { opensAt: 1800000000000, closesAt: 1800003600000 }),
      E("e-s2", "session.config", 3, "S", { closesAt: 1800007200000 }),
      E("e-s3", "session.config", 4, "A", { opensAt: 5 }),
      E("e-s4", "session.config", 5, "S", { opensAt: "1800000000001", closesAt: null }),
      E("e-s5", "session.config", 6, "S", { opensAt: -1, closesAt: 1.5 }),
      E("e-s6", "session.config", 7, "S", { opensAt: 9007199254740992, closesAt: true }),
    ],
  },
  {
    name: "schedule: cleared again",
    events: [
      create(),
      E("e-s1", "session.config", 2, "S", { opensAt: 1800000000000, closesAt: 1800003600000 }),
      E("e-s2", "session.config", 3, "S", { opensAt: 0 }),
    ],
  },
  {
    name: "schedule: a planned session is created with its settings, bad ones are ignored",
    events: [
      E("e-create", "session.create", 1, "S", { sessionId: "sess", title: "Talk 1", description: "", opensAt: 1800000000000, closesAt: "x", moderationEnabled: true }),
      E("e-s1", "session.config", 2, "S", { closesAt: 1800003600000 }),
    ],
  },
  {
    name: "closed room: a non-admin's question/upvote while closed is dropped; an admin's isn't; reopening accepts again",
    events: [
      create(),
      E("e-q1", "question.add", 10, "A", { questionId: "q1", content: "before close" }),
      E("e-off", "session.config", 20, "S", { enabled: false }),
      E("e-q2", "question.add", 30, "A", { questionId: "q2", content: "after close" }),          // dropped
      E("e-u1", "upvote", 31, "B", { targetType: "question", targetId: "q1", up: true }),       // dropped
      E("e-e1", "question.edit", 32, "A", { questionId: "q1", content: "edited after close" }), // dropped
      E("e-q3", "question.add", 33, "S", { questionId: "q3", content: "admin while closed" }),  // kept: admin
      E("e-on", "session.config", 40, "S", { enabled: true }),
      E("e-u2", "upvote", 50, "C", { targetType: "question", targetId: "q1", up: true }),       // kept: open again
      E("e-q4", "question.add", 51, "B", { questionId: "q4", content: "after reopen" }),        // kept
    ],
  },
  {
    name: "scheduled room: non-admin events count only between opensAt and closesAt (judged at the event's time)",
    events: [
      E("e-create", "session.create", 1, "S", { sessionId: "sess", title: "Talk", description: "", opensAt: 100, closesAt: 200 }),
      E("e-q0", "question.add", 50, "A", { questionId: "q0", content: "too early" }),            // dropped: scheduled
      E("e-p1", "poll.create", 120, "S", { pollId: "p1", question: "Pick", options: [{ id: "o1", title: "A" }, { id: "o2", title: "B" }], active: true }),
      E("e-q1", "question.add", 150, "A", { questionId: "q1", content: "in time" }),             // kept
      E("e-v1", "poll.vote", 160, "B", { pollId: "p1", optionId: "o1" }),                          // kept
      E("e-u1", "upvote", 250, "B", { targetType: "question", targetId: "q1", up: true }),       // dropped: ended
      E("e-v2", "poll.vote", 251, "C", { pollId: "p1", optionId: "o2" }),                          // dropped: ended
      E("e-x", "session.config", 300, "S", { closesAt: 400 }),                                    // extended: open again
      E("e-u2", "upvote", 350, "C", { targetType: "question", targetId: "q1", up: true }),       // kept
      E("e-u3", "upvote", 450, "D", { targetType: "question", targetId: "q1", up: true }),       // dropped: ended again
    ],
  },
];

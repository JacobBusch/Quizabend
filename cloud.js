/* Verbindung zu Supabase: Anmeldung, Datenbank, Bilder und Live-Verbindung zu den Handys. */
(() => {
"use strict";

const cfg = window.QUIZ_CONFIG || {};
const BUCKET = "bilder";
if (!cfg.url || !cfg.key || !window.supabase) { window.QuizCloud = null; return; }

const sb = window.supabase.createClient(cfg.url, cfg.key);
const clone = o => JSON.parse(JSON.stringify(o));

/* ---------- Errors ---------- */
function fail(code, cause) { const e = new Error((cause && cause.message) || code); e.code = code; e.cause = cause; return e; }
function dbError(error, status) {
  const c = error.code || "";
  if (c === "23503") return fail("missing_parent", error);
  if (c === "42501" || status === 401 || status === 403) return fail("not_granted", error);
  if (!status || status >= 500 || status === 408 || status === 429) return fail("unavailable", error);
  return fail("invalid_argument", error);
}
async function run(query) {
  let r;
  try { r = await query; } catch (e) { throw fail("unavailable", e); }
  if (r.error) throw dbError(r.error, r.status);
  return r.data;
}

/* ---------- Database ---------- */
/* "quizzes", "quizzes/<q>/categories", "quizzes/<q>/answers", "inbox/<q>/teams", "live", "ideas", "games", "games/<g>/players" */
function locate(path) {
  const p = path.split("/");
  if (p[0] === "quizzes" && p.length <= 2) return { table: "quizzes", id: p[1] };
  if (p[0] === "quizzes" && (p[2] === "categories" || p[2] === "answers")) return { table: p[2], quiz: p[1], id: p[3] };
  if (p[0] === "inbox" && p[2] === "teams") return { table: "inbox", quiz: p[1], id: p[3] };
  if (p[0] === "ideas" && p.length <= 2) return { table: "ideas", id: p[1] };
  if (p[0] === "games" && p.length <= 2) return { table: "games", id: p[1] };
  if (p[0] === "games" && p[2] === "players") return { table: "game_players", quiz: p[1], id: p[3], parent: "game_id" };
  if (p[0] === "live") return { table: "live", id: p[1] };
  throw fail("invalid_argument");
}
const keyOf = (loc, id) => loc.table + "/" + (loc.quiz || "") + "/" + id;

/* A read that started before one of our own writes finished may still carry the old state.
   For those documents the written state wins. */
let clock = 0;
const written = new Map();
const watchers = new Set();
const META = { fromCache: false, hasPendingWrites: false };

function noteWrite(loc, data) {
  written.set(keyOf(loc, loc.id), { at: ++clock, data });
  watchers.forEach(w => {
    if (w.loc.table !== loc.table || w.loc.quiz !== loc.quiz || (w.loc.id && w.loc.id !== loc.id) || !w.rows) return;
    const rows = new Map(w.rows);
    if (data) rows.set(loc.id, data); else rows.delete(loc.id);
    w.show(rows);
  });
}
function filtered(q, loc) {
  if (loc.quiz) q = q.eq(loc.parent || "quiz_id", loc.quiz);
  if (loc.id) q = q.eq("id", loc.id);
  return q;
}
function watch(loc, onRows, onError) {
  const w = { loc, rows: null, off: false, timer: null, busy: false, again: false };
  w.show = rows => {
    if (w.off) return;
    const same = w.rows && JSON.stringify([...w.rows]) === JSON.stringify([...rows]);
    w.rows = rows; if (!same) onRows(rows);
  };
  w.load = async () => {
    if (w.off) return;
    if (w.busy) { w.again = true; return; }
    w.busy = true; w.again = false;
    const start = ++clock;
    try {
      const list = await run(filtered(sb.from(loc.table).select("id,data"), loc).order("id"));
      const rows = new Map(list.map(r => [r.id, r.data]));
      for (const [k, x] of written) {
        const pre = keyOf(loc, "");
        if (x.at < start || !k.startsWith(pre)) continue;
        const id = k.slice(pre.length);
        if (loc.id && loc.id !== id) continue;
        if (x.data) rows.set(id, x.data); else rows.delete(id);
      }
      w.show(rows);
    } catch (e) {
      if (e.code === "unavailable") { clearTimeout(w.timer); w.timer = setTimeout(w.load, 4000); }
      else if (!w.off && onError) onError(e);
    }
    w.busy = false;
    if (w.again) w.load();
  };
  w.soon = () => { clearTimeout(w.timer); w.timer = setTimeout(w.load, 80); };
  watchers.add(w); w.load(); listen();
  return () => { w.off = true; clearTimeout(w.timer); watchers.delete(w); };
}
/* One channel reports changes in all tables; the affected lists are then read again */
let changes = null;
function listen() {
  if (changes) return;
  changes = sb.channel("aenderungen");
  ["quizzes", "categories", "answers", "live", "inbox", "ideas", "games"].forEach(table =>
    changes.on("postgres_changes", { event: "*", schema: "public", table }, () => watchers.forEach(w => { if (w.loc.table === table) w.soon(); })));
  changes.subscribe(status => { if (status === "SUBSCRIBED") watchers.forEach(w => w.soon()); });
}
/* Safety net for a sleeping device or a lost connection */
const refreshers = new Set();
const refreshAll = () => { if (document.visibilityState !== "visible") return; watchers.forEach(w => w.soon()); refreshers.forEach(f => f()); };
document.addEventListener("visibilitychange", refreshAll);
window.addEventListener("online", refreshAll);
setInterval(() => { if (document.visibilityState === "visible") watchers.forEach(w => { if (w.loc.table === "inbox") w.soon(); }); }, 15000);

const snapDoc = (id, data) => ({ id, exists: !!data, data: () => data, metadata: META });
const db = {
  collection: path => ({
    onSnapshot: (cb, err) => watch(locate(path), rows => cb({ docs: [...rows].map(([id, d]) => snapDoc(id, d)), metadata: META }), err)
  }),
  doc: path => {
    const loc = locate(path);
    return {
      onSnapshot: (cb, err) => watch(loc, rows => cb(snapDoc(loc.id, rows.get(loc.id))), err),
      set: async data => {
        const d = clone(data), row = { id: loc.id, data: d };
        if (loc.quiz) row[loc.parent || "quiz_id"] = loc.quiz;
        await run(sb.from(loc.table).upsert(row));
        noteWrite(loc, d);
      },
      delete: async () => { await run(filtered(sb.from(loc.table).delete(), loc)); noteWrite(loc, null); }
    };
  }
};

/* ---------- Images ---------- */
const EXT = { "image/jpeg": ".jpg", "image/png": ".png", "image/webp": ".webp", "image/gif": ".gif" };
function storageError(error) {
  const st = Number(error.statusCode || error.status) || 0, msg = String(error.message || "");
  if (st === 413 || /maximum allowed size/i.test(msg)) return fail("too_large", error);
  if (st === 415 || /mime type/i.test(msg)) return fail("unsupported_type", error);
  if (st === 401 || st === 403 || /row-level security/i.test(msg)) return fail("not_granted", error);
  if (st === 429) return fail("rate_limited", error);
  return fail("store_unavailable", error);
}
const images = {
  url: id => cfg.url.replace(/\/$/, "") + "/storage/v1/object/public/" + BUCKET + "/" + encodeURIComponent(id),
  upload: async (blob, id) => {
    const name = id || uuid() + (EXT[blob.type] || "");
    const { error } = await sb.storage.from(BUCKET).upload(name, blob, { contentType: blob.type || "application/octet-stream", cacheControl: "31536000", upsert: !!id });
    if (error) throw storageError(error);
    return { id: name };
  },
  /* a second file with the same content; returns its id */
  copy: async id => {
    const ext = /\.[a-z0-9]+$/i.exec(id), name = uuid() + (ext ? ext[0] : "");
    const { error } = await sb.storage.from(BUCKET).copy(id, name);
    if (error) throw storageError(error);
    return name;
  },
  delete: async id => { const { error } = await sb.storage.from(BUCKET).remove([id]); if (error) throw storageError(error); }
};
function uuid() {
  if (crypto.randomUUID) return crypto.randomUUID();
  return [...crypto.getRandomValues(new Uint8Array(16))].map(b => b.toString(16).padStart(2, "0")).join("");
}

/* ---------- Host account ---------- */
let recovering = false, leaving = false;
sb.auth.onAuthStateChange(ev => {
  if (ev === "PASSWORD_RECOVERY") recovering = true;
  if (ev === "SIGNED_OUT" && !leaving) setTimeout(() => location.reload(), 0);
});
const authError = e => fail(e.code || (e.status ? "auth" : "unavailable"), e);
const account = {
  /* "host", "none" (not signed in) or "recovery" (came from a password mail) */
  state: async () => {
    const { data } = await sb.auth.getSession();
    if (!data.session) return "none";
    if (recovering) return "recovery";
    return (await run(sb.rpc("is_host"))) ? "host" : "none";
  },
  signIn: async (email, password) => {
    const { error } = await sb.auth.signInWithPassword({ email, password });
    if (error) throw authError(error);
    if (!(await run(sb.rpc("claim_host")))) { leaving = true; await sb.auth.signOut({ scope: "local" }); leaving = false; throw fail("not_host"); }
  },
  /* true: signed in right away, false: the address has to be confirmed first */
  signUp: async (email, password) => {
    const { data, error } = await sb.auth.signUp({ email, password, options: { emailRedirectTo: location.origin + location.pathname } });
    if (error) throw authError(error);
    if (!data.session) return false;
    await account.signIn(email, password); return true;
  },
  forgot: async email => { const { error } = await sb.auth.resetPasswordForEmail(email, { redirectTo: location.origin + location.pathname }); if (error) throw authError(error); },
  newPassword: async password => { const { error } = await sb.auth.updateUser({ password }); if (error) throw authError(error); recovering = false; },
  signOut: () => sb.auth.signOut({ scope: "local" })
};

/* ---------- Phones ---------- */
/* Who is connected to a quiz. Also passes on the hint that there is something new to show. */
function joinRoom(quizId, onPeers, onNews) {
  const ch = sb.channel("quiz:" + quizId);
  let meta = null, ready = false;
  const send = () => { if (ready && meta) ch.track(meta).catch(() => {}); };
  ch.on("presence", { event: "sync" }, () => onPeers(Object.values(ch.presenceState()).flat()));
  ch.on("broadcast", { event: "neu" }, () => { if (onNews) onNews(); });
  ch.subscribe(status => { ready = status === "SUBSCRIBED"; if (ready) { send(); if (onNews) onNews(); } });
  return {
    track: m => { const same = JSON.stringify(m) === JSON.stringify(meta); meta = m; if (!same) send(); },
    news: () => { if (ready) ch.send({ type: "broadcast", event: "neu", payload: {} }).catch(() => {}); },
    leave: () => { sb.removeChannel(ch); }
  };
}
/* Direct line between the presentation and the host's phone. The channel name is the secret from the QR code.
   role "h" is the presentation, "l" the phone. onLink tells whether the other side is there. */
function remoteLine(secret, role, onMessage, onLink) {
  const ch = sb.channel("leitung:" + secret), event = role === "h" ? "befehl" : "stand";
  let ready = false;
  ch.on("presence", { event: "sync" }, () => onLink(Object.values(ch.presenceState()).flat().some(p => p.r === (role === "h" ? "l" : "h"))));
  ch.on("broadcast", { event }, m => onMessage((m && m.payload) || {}));
  ch.subscribe(status => {
    ready = status === "SUBSCRIBED";
    if (ready) { ch.track({ r: role }).catch(() => {}); onMessage(null); } else onLink(false);
  });
  return {
    send: payload => { if (!ready) return false; ch.send({ type: "broadcast", event: role === "h" ? "stand" : "befehl", payload }).catch(() => {}); return true; },
    leave: () => { sb.removeChannel(ch); }
  };
}
/* What the phones may see: questions that were already shown, solutions only after the host has resolved them */
const watchLive = (quizId, cb) => poll(() => sb.rpc("get_live", { p_quiz: quizId }), cb);
function poll(ask, cb) {
  let last, off = false, busy = false, again = false;
  const load = async () => {
    if (off) return;
    if (busy) { again = true; return; }
    busy = true; again = false;
    try {
      const d = await run(ask()), s = JSON.stringify(d);
      if (!off && s !== last) { last = s; cb(d); }
    } catch (e) { /* the next round tries again */ }
    busy = false; if (again) load();
  };
  const timer = setInterval(() => { if (document.visibilityState === "visible") load(); }, 8000);
  refreshers.add(load); load();
  return { refresh: load, stop: () => { off = true; clearInterval(timer); refreshers.delete(load); } };
}
/* true: stored, false: the round or the team no longer exists */
const submit = (quizId, device, team, round, answers) =>
  run(sb.rpc("submit_answers", { p_quiz: quizId, p_device: device, p_team: team, p_round: round, p_answers: answers }));

/* { id } of the new team, or { error: "taken" | "full" | "closed" } */
const join = (quizId, device, name) => run(sb.rpc("join_quiz", { p_quiz: quizId, p_device: device, p_name: name }));

/* ---------- Games ---------- */
const games = {
  /* { kind, rule, phase, next, me, w, v, players: [{ id, n, s, v }] } or null */
  watch: (game, device, cb) => poll(() => sb.rpc("get_game", { p_game: game, p_device: device }), cb),
  /* { id } or { error: "taken" | "full" | "closed" } */
  join: (game, device, name) => run(sb.rpc("join_game", { p_game: game, p_device: device, p_name: name })),
  /* { s, v } or null when the game is not running or the player is gone. player: only for the host, otherwise null */
  enter: (game, device, player, changes) => run(sb.rpc("enter_game", { p_game: game, p_device: device, p_player: player, p_changes: changes })),
  /* one move, see wizard_move, phase10_move, skyjo_move, elfer_move, doko_move, slf_move and nimmt_move in schema.sql. Returns the state like watch, with error if the move was refused */
  wizard: (game, device, player, move) => run(sb.rpc("wizard_move", { p_game: game, p_device: device, p_player: player, p_move: move })),
  phase10: (game, device, player, move) => run(sb.rpc("phase10_move", { p_game: game, p_device: device, p_player: player, p_move: move })),
  skyjo: (game, device, player, move) => run(sb.rpc("skyjo_move", { p_game: game, p_device: device, p_player: player, p_move: move })),
  elfer: (game, device, player, move) => run(sb.rpc("elfer_move", { p_game: game, p_device: device, p_player: player, p_move: move })),
  doko: (game, device, player, move) => run(sb.rpc("doko_move", { p_game: game, p_device: device, p_player: player, p_move: move })),
  slf: (game, device, player, move) => run(sb.rpc("slf_move", { p_game: game, p_device: device, p_player: player, p_move: move })),
  nimmt: (game, device, player, move) => run(sb.rpc("nimmt_move", { p_game: game, p_device: device, p_player: player, p_move: move }))
};

window.QuizCloud = { db, images, account, joinRoom, watchLive, submit, join, remoteLine, games };
})();

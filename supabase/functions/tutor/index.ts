// Supabase Edge Function `tutor`: the "Ask Rastie" chat (the AI course tutor) on the course sites
// (assets/tutor.html on geog215.org, geog370.org and geog491.org; one function
// for all three, with each course's name in its rules, prompt.ts). Answers with Claude, from passages of the site's own
// pages (table tutor_chunks, loaded by scripts/build-tutor-index.py).
//
//   { action: "status", course }
//     -> { available, enabled, instructor }
//        available: this person can use the tutor now (signed in, on the
//        roster and agreed to the privacy policy, and the tutor is on for the
//        course; instructors can always use it, to test it).
//   { action: "ask", course, message, page, conversation }
//     -> { reply, conversation, used_today, daily_limit, flags }
//     or { error, reason }  reason: not_signed_in, not_enrolled, off, limit,
//                           empty, busy, failed
//
// Who may ask, and the daily limit, are checked by the database: the function
// calls tutor_start(), tutor_search() and tutor_history() (supabase/setup.sql
// section 16) with the caller's own sign-in. Only saving the tutor's reply
// (tutor_save_reply) uses the project's secret key, so a browser can't write
// fake replies.
//
// Secrets (Edge Functions > Secrets in the Supabase dashboard):
//   ANTHROPIC_API_KEY   the Claude Console key for the tutor (required)
//   TUTOR_MODEL         optional; default claude-haiku-5-5
//   TUTOR_LOOKUP        optional; "off" stops all outside-documentation
//                       lookups (web search/fetch, prompt.ts COURSES.lookup)
// Supabase provides SUPABASE_URL and SUPABASE_SECRET_KEYS itself.
//
// Deploy with "Verify JWT" off (the function checks sign-in itself, through
// the database): `supabase functions deploy tutor --no-verify-jwt`.

import Anthropic from "npm:@anthropic-ai/sdk@1.23.0";
import { COURSES, systemPrompt } from "./prompt.ts";

const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

function json(data: unknown, status = 200): Response {
  return new Response(JSON.stringify(data), { status, headers: { ...CORS, "Content-Type": "application/json" } });
}

const SUPABASE_URL = Deno.env.get("SUPABASE_URL") ?? "";
const MODEL = (Deno.env.get("TUTOR_MODEL") ?? "").trim() || "claude-haiku-5-5";
const MAX_MESSAGE = 4000;

// The project's secret key, for tutor_save_reply and reading courses. New-style
// keys (sb_secret_...) go in the apikey header only; the legacy service_role
// key also goes in Authorization.
function secretHeaders(): Record<string, string> {
  try {
    const keys = JSON.parse(Deno.env.get("SUPABASE_SECRET_KEYS") ?? "{}");
    const key = keys["default"] ?? Object.values(keys)[0];
    if (typeof key === "string" && key) return { apikey: key };
  } catch (_) { /* fall through */ }
  const legacy = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? "";
  return { apikey: legacy, Authorization: `Bearer ${legacy}` };
}

type RpcError = Error & { status: number };

async function rest(path: string, init: RequestInit, headers: Record<string, string>) {
  const res = await fetch(`${SUPABASE_URL}/rest/v1/${path}`, {
    ...init,
    headers: { ...headers, "Content-Type": "application/json" },
  });
  const text = await res.text();
  let data: unknown = null;
  try { data = text ? JSON.parse(text) : null; } catch (_) { data = text; }
  if (!res.ok) {
    const msg = (data && typeof data === "object" && "message" in data)
      ? String((data as { message: unknown }).message) : text;
    const err = new Error(msg || `${path} failed (${res.status})`) as RpcError;
    err.status = res.status === 401 || res.status === 403 ? 403 : 400;
    throw err;
  }
  return data;
}

// Calls a database function as the person who called this one.
function rpcAsCaller(req: Request, fn: string, args: Record<string, unknown>) {
  return rest(`rpc/${fn}`, { method: "POST", body: JSON.stringify(args) }, {
    apikey: req.headers.get("apikey") ?? Deno.env.get("SUPABASE_ANON_KEY") ?? "",
    Authorization: req.headers.get("Authorization") ?? "",
  });
}

function rpcAsServer(fn: string, args: Record<string, unknown>) {
  return rest(`rpc/${fn}`, { method: "POST", body: JSON.stringify(args) }, secretHeaders());
}

const clean = (v: unknown, n: number) => String(v ?? "").trim().slice(0, n);

// ---- Safety net ---------------------------------------------------------------
// Flags a message for the admin page even if the model doesn't. The model
// still writes the reply; this only makes sure the conversation is flagged.
const SAFETY_WORDS = new RegExp(
  [
    "suicid", "kill (my ?self|me)", "end (it all|my life)", "want to die", "don'?t want to (live|be here)",
    "self[- ]?harm", "hurt(ing)? myself", "cut(ting)? myself", "overdos", "no reason to live",
    "hopeless", "abus(e|ed|ing)", "assault", "rape", "stalk", "unsafe at home",
    "can'?t afford (food|to eat|rent)", "homeless", "nowhere to (live|sleep)", "panic attack",
  ].join("|"),
  "i",
);

// ---- Building the request -----------------------------------------------------
type Chunk = { kind: string; page: string; page_title: string; section: string; url: string; body: string };
type Turn = { role: "student" | "tutor"; content: string };

function materialBlock(chunks: Chunk[]): string {
  if (!chunks.length) return "<course_material>\n(No passages matched this question.)\n</course_material>";
  const parts = chunks.map((c, i) => {
    const title = [c.page_title, c.section].filter(Boolean).join(" > ") || c.page;
    return `<passage n="${i + 1}" kind="${c.kind}" title="${title.replace(/"/g, "'")}" url="${c.url}">\n${c.body}\n</passage>`;
  });
  return `<course_material>\n${parts.join("\n")}\n</course_material>`;
}

function buildMessages(history: Turn[], material: string, page: string): Anthropic.MessageParam[] {
  // history ends with the student's new message (tutor_start saved it).
  const msgs: Anthropic.MessageParam[] = [];
  for (const t of history) {
    const role = t.role === "student" ? "user" : "assistant";
    if (!msgs.length && role === "assistant") continue; // must start with the student
    msgs.push({ role, content: t.content });
  }
  const last = msgs[msgs.length - 1];
  const question = typeof last?.content === "string" ? last.content : "";
  msgs[msgs.length - 1] = {
    role: "user",
    content: [
      { type: "text", text: `${material}\n\nThe student is on this page: ${page || "(unknown)"}` },
      { type: "text", text: `<student_message>\n${question}\n</student_message>` },
    ],
  };
  return msgs;
}

// Outside-documentation lookups (prompt.ts, COURSES[course].lookup): Claude's
// web search and web fetch tools, run by Anthropic and limited to those sites.
function lookupTools(course: string): Anthropic.ToolUnion[] {
  const sites = COURSES[course]?.lookup ?? [];
  if (!sites.length || (Deno.env.get("TUTOR_LOOKUP") ?? "").trim().toLowerCase() === "off") return [];
  return [
    { type: "web_search_20260318", name: "web_search", allowed_domains: sites, max_uses: 2 },
    { type: "web_fetch_20260318", name: "web_fetch", allowed_domains: sites, max_uses: 2, max_content_tokens: 8000 },
  ];
}

// The reply is the text after the last tool result (text before it is the
// model thinking aloud, e.g. "Let me check the tmap docs"). Search answers come
// as several text blocks split at citations, so they're joined without breaks.
function replyText(blocks: Anthropic.ContentBlock[]): string {
  let start = 0;
  blocks.forEach((b, i) => { if (b.type.endsWith("_tool_result")) start = i + 1; });
  return blocks.slice(start)
    .filter((b): b is Anthropic.TextBlock => b.type === "text")
    .map((b) => b.text).join("").trim();
}

const FLAG_LINE = /\n?\s*FLAGS:\s*([a-z ,]*)\s*$/i;

function splitFlags(text: string): { reply: string; flags: string[] } {
  const m = text.match(FLAG_LINE);
  if (!m) return { reply: text.trim(), flags: [] };
  const flags = m[1].split(/[ ,]+/).map((f) => f.toLowerCase())
    .filter((f) => ["safety", "referred", "declined"].includes(f));
  return { reply: text.slice(0, m.index).trim(), flags };
}

const FALLBACK = "Sorry, I can't answer that one right now. Please ask Dr. Parr (daveparr@unc.edu) " +
  "or a TA; their emails and office hours are on the [Office Hours](/office-hours.html) page.";

// ---- Actions ------------------------------------------------------------------
async function status(req: Request, course: string) {
  const approved = await rpcAsCaller(req, "is_current_user_approved", { p_course: course }).catch(() => false);
  if (approved !== true) return { available: false, enabled: false, instructor: false };
  const instructor = await rpcAsCaller(req, "is_instructor", { p_course: course }).catch(() => false) === true;
  const rows = await rest(
    `courses?select=tutor_enabled&course=eq.${encodeURIComponent(course)}`, { method: "GET" }, secretHeaders(),
  ).catch(() => []) as { tutor_enabled: boolean }[];
  const enabled = rows?.[0]?.tutor_enabled === true;
  return { available: enabled || instructor, enabled, instructor };
}

async function ask(req: Request, body: Record<string, unknown>) {
  const course = clean(body.course, 40);
  const message = clean(body.message, MAX_MESSAGE);
  const page = clean(body.page, 300);
  const conversation = /^[0-9a-f-]{36}$/i.test(String(body.conversation ?? "")) ? String(body.conversation) : null;

  const started = (await rpcAsCaller(req, "tutor_start", {
    p_course: course, p_message: message, p_page: page, p_conversation: conversation,
  }) as Record<string, unknown>[])[0];
  if (!started?.ok) {
    return { error: true, reason: started?.reason ?? "failed",
             used_today: started?.used_today ?? 0, daily_limit: started?.daily_limit ?? 0 };
  }
  const messageId = started.message_id as number;
  const conv = started.conversation_id as string;
  const realCourse = started.course as string;

  const [chunks, history] = await Promise.all([
    rpcAsCaller(req, "tutor_search", { p_course: realCourse, p_query: message, p_page: page, p_limit: 6 }) as Promise<Chunk[]>,
    rpcAsCaller(req, "tutor_history", { p_conversation: conv, p_limit: 12 }) as Promise<Turn[]>,
  ]);

  const flags = new Set<string>();
  if (SAFETY_WORDS.test(message)) flags.add("safety");

  let reply = FALLBACK;
  let inputTokens: number | null = null;
  let outputTokens: number | null = null;
  try {
    const client = new Anthropic(); // reads ANTHROPIC_API_KEY
    const tools = lookupTools(realCourse);
    const messages = buildMessages(history ?? [], materialBlock(chunks ?? []), page);
    const blocks: Anthropic.ContentBlock[] = [];
    let container: string | undefined;
    let response: Anthropic.Message | undefined;
    inputTokens = 0;
    outputTokens = 0;
    // A lookup can pause the turn (stop_reason "pause_turn"); sending the
    // paused reply back, unchanged, lets the server carry on.
    for (let round = 0; round < 3; round++) {
      response = await client.messages.create({
        model: MODEL,
        max_tokens: tools.length ? 3000 : 1500,
        system: systemPrompt(realCourse),
        output_config: { effort: "low" },
        messages,
        ...(tools.length ? { tools } : {}),
        ...(container ? { container } : {}),
      });
      inputTokens += response.usage.input_tokens;
      outputTokens += response.usage.output_tokens;
      const searches = response.usage.server_tool_use?.web_search_requests ?? 0;
      if (searches) console.log(`tutor: ${searches} web search(es) for ${realCourse}`);
      if (response.container?.id) container = response.container.id;
      blocks.push(...response.content);
      if (response.stop_reason !== "pause_turn") break;
      messages.push({ role: "assistant", content: response.content });
    }
    if (!response || response.stop_reason === "refusal" || response.stop_reason === "pause_turn") {
      flags.add("error");
    } else {
      const split = splitFlags(replyText(blocks));
      split.flags.forEach((f) => flags.add(f));
      if (split.reply) reply = split.reply;
      else flags.add("error");
    }
  } catch (e) {
    flags.add("error");
    if (e instanceof Anthropic.RateLimitError || e instanceof Anthropic.InternalServerError) {
      reply = "Rastie is busy right now. Please try again in a minute.";
    } else if (e instanceof Anthropic.APIError) {
      console.error(`Claude API error ${e.status}: ${e.message}`);
    } else {
      console.error("Tutor error:", e);
    }
  }

  // A safety flag always comes with the crisis lines, even if the model left them out.
  if (flags.has("safety") && !/966-3658/.test(reply)) {
    reply += "\n\nIf you're struggling, you don't have to handle it alone. You can call CAPS any time at " +
      "919-966-3658, or call or text 988. In an emergency, call 911.";
  }

  await rpcAsServer("tutor_save_reply", {
    p_message_id: messageId, p_content: reply, p_flags: [...flags],
    p_model: MODEL, p_input_tokens: inputTokens, p_output_tokens: outputTokens,
  }).catch((e) => console.error("tutor_save_reply failed:", e));

  return {
    reply, conversation: conv, flags: [...flags].filter((f) => f !== "error"),
    used_today: started.used_today, daily_limit: started.daily_limit,
  };
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  if (req.method !== "POST") return json({ error: "Use POST." }, 405);
  let body: Record<string, unknown>;
  try { body = await req.json(); } catch (_) { return json({ error: "Send JSON." }, 400); }
  try {
    if (body.action === "status") return json(await status(req, clean(body.course, 40)));
    if (body.action === "ask") return json(await ask(req, body));
    return json({ error: "Unknown action." }, 400);
  } catch (e) {
    const err = e as RpcError;
    // A refused database call means the caller isn't signed in (or not to this course).
    if (err.status === 403) return json({ error: true, reason: "not_signed_in" });
    console.error(err);
    return json({ error: true, reason: "failed", message: String(err.message ?? err) }, err.status ?? 500);
  }
});

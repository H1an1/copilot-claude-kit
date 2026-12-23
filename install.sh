#!/usr/bin/env bash
#
# Claude-on-Copilot installer
# ---------------------------
# Lets a fresh Claude Code (and Claude Desktop's built-in Claude Code) run on
# GitHub Copilot's models, fully in the background, with model-id quirks fixed
# automatically so it "just works".
#
# Usage:
#   bash install.sh                     # menu: pick what to set up (Claude Code, Codex CLI/app, Antigravity)
#   bash install.sh install             # no menu: Claude Code only (idempotent repair)
#   bash install.sh --with-codex        # add a Codex CLI profile
#   bash install.sh --with-codex-desktop # configure Claude Code + Codex Desktop
#   bash install.sh --with-codex-desktop --codex-model gpt-6.1-sol
#   bash install.sh --restore-codex-desktop # undo only the Desktop change
#   bash install.sh --with-antigravity  # Antigravity app on Copilot Gemini (no Claude/Codex changes)
#   bash install.sh --verify            # health-check an existing install
#   bash install.sh --uninstall         # remove everything this script created
#   bash install.sh --help
#
# One-liner:
#   curl -fsSL https://raw.githubusercontent.com/H1an1/copilot-claude-kit/main/install.sh | bash
#
# What it sets up:
#   copilot-api  @ :4141   reverse-engineered Anthropic-compatible Copilot proxy
#   normalizer   @ :4142   ~50-line shim: rewrites model ids Copilot rejects,
#                          fixes trailing-message quirks, hides variant ids;
#                          also serves the Gemini API (/v1beta/models/...) so
#                          Antigravity CLI (agy) can run Copilot's Gemini models
#   watchdog     (periodic) probes :4141/:4142 every 90s and kickstarts a wedged
#                          daemon — fixes the "works, then after sleep/reboot I
#                          have to re-run the installer" problem automatically
#   ~/.claude/settings.json env -> points Claude Code at :4142 in every launch
#
# Heads-up: copilot-api is a reverse-engineered proxy. Using your Copilot
# entitlement outside GitHub's official clients violates Copilot's ToS; on a
# corporate/enterprise seat that's a compliance risk. You accept that knowingly.

set -uo pipefail

# ----- pretty output -------------------------------------------------------
if [ -t 1 ]; then
  B=$'\033[1m'; R=$'\033[31m'; G=$'\033[32m'; Y=$'\033[33m'; C=$'\033[36m'; X=$'\033[0m'
else
  B=""; R=""; G=""; Y=""; C=""; X=""
fi
say()  { printf '%s\n' "$*"; }
ok()   { printf '%s✓%s %s\n' "$G" "$X" "$*"; }
warn() { printf '%s!%s %s\n' "$Y" "$X" "$*"; }
err()  { printf '%s✗%s %s\n' "$R" "$X" "$*" >&2; }
step() { printf '\n%s==>%s %s%s%s\n' "$C" "$X" "$B" "$*" "$X"; }
die()  { err "$*"; exit 1; }

# ----- constants -----------------------------------------------------------
KIT_DIR="$HOME/.copilot-api"
NORMALIZER="$KIT_DIR/model-normalizer.js"
LA_DIR="$HOME/Library/LaunchAgents"
API_PLIST="$LA_DIR/com.copilot-api.plist"
NORM_PLIST="$LA_DIR/com.copilot-api-normalize.plist"
WATCHDOG="$KIT_DIR/watchdog.sh"
WATCHDOG_PLIST="$LA_DIR/com.copilot-api-watchdog.plist"
WATCHDOG_MODE_FILE="$KIT_DIR/watchdog-mode"
GEMINI_MODEL_FILE="$KIT_DIR/gemini-model"   # present => the watchdog also probes Gemini (--with-antigravity)
# Antigravity reads its Enterprise Gateway config from this admin file (docs:
# connect/deploy-enterprise-gateway; the language_server binary has the same
# string). macOS: /Library/Application Support/Antigravity/admin_settings.json,
# Linux: /etc/antigravity/admin_settings.json. Root-owned, so writing needs sudo.
AGY_ADMIN_FILE="${ANTIGRAVITY_ADMIN_FILE:-/Library/Application Support/Antigravity/admin_settings.json}"
AGY_GATEWAY_URL="http://127.0.0.1:4142"
AGY_GATEWAY_KEY="copilot"
# The earlier "Antigravity (Copilot)" launcher app, removed on install/uninstall when it is ours.
AGY_APP_NAME="Antigravity (Copilot)"
AGY_APP="${AGY_APP_DIR:-$HOME/Applications}/$AGY_APP_NAME.app"
AGY_WRAPPER="$HOME/.local/bin/agy-copilot"   # optional, only when the agy CLI is installed
SETTINGS="$HOME/.claude/settings.json"
API_PORT=4141
NORM_PORT=4142
# copilot-api 0.7.0 has no --host flag; its server (srvx) binds every interface
# unless HOST is set (srvx: hostname ?? process.env.HOST). Without this, :4141
# (unauthenticated, backed by your Copilot token) is reachable from the LAN.
BIND_HOST="127.0.0.1"
WATCHDOG_INTERVAL=90
GH_TOKEN_FILE="$HOME/.local/share/copilot-api/github_token"
CODEX_DIR="$HOME/.codex"
CODEX_CONFIG="$CODEX_DIR/config.toml"
CODEX_CATALOG="$CODEX_DIR/copilot-models.json"
CODEX_CATALOG_BACKUP="$CODEX_DIR/copilot-models.pre-copilot-claude-kit.json"
CODEX_CATALOG_CREATED_MARKER="$CODEX_DIR/.copilot-models-created-by-copilot-claude-kit"
CODEX_CONFIG_CREATED_MARKER="$CODEX_DIR/.config-created-by-copilot-claude-kit"
CODEX_DESKTOP_MODEL="gpt-6-astra"
# Copilot models served over /responses that Codex can select (newest first).
# Each is probed with a real completion before it is listed in a picker.
# Live-verified over /responses on 2026-10-08 except gpt-5.6-luna and
# gpt-5.6-sol-fast (listed by Copilot, not yet exercised); the probe gates them.
CODEX_MODEL_CHOICES=(gpt-6.3-astra gpt-6.2-astra gpt-6.2-sol gpt-6.1-sol gpt-6.1-terra gpt-6-astra gpt-6-sol gpt-6-luna gpt-5.6-sol gpt-5.6-sol-fast gpt-5.6-luna gpt-5.3-codex)
# Models Copilot has announced for retirement (or already retired). Still
# accepted by an explicit --codex-model (with a warning) if the account still
# serves them, but never probed for or offered in the picker.
# - gpt-5.5: deprecated 2026-10-19 (changelog that day); use gpt-6.1-sol
# - gpt-5.6-terra: deprecated 2026-11-16 (changelog 2026-10-15); use gpt-6.1-sol or gpt-6-luna
CODEX_RETIRING_MODELS=(gpt-5.5 gpt-5.6-terra)
codex_retiring_note() {
  case "$1" in
    gpt-5.5) printf '%s' "deprecated by GitHub Copilot on 2026-10-19; use gpt-6.1-sol" ;;
    gpt-5.6-terra) printf '%s' "deprecated by GitHub Copilot on 2026-11-16; use gpt-6.1-sol or gpt-6-luna" ;;
    *) printf '%s' "deprecated by GitHub Copilot; use gpt-6.1-sol or gpt-6-luna" ;;
  esac
}
CODEX_PROFILE_CATALOG="$CODEX_DIR/copilot-profile-models.json"
CODEX_VERIFIED_MODELS=()
CODEX_WATCHDOG_MODEL_FILE="$KIT_DIR/codex-model"
CODEX_ROOT_BEGIN="# >>> copilot-claude-kit: Codex Desktop model >>>"
CODEX_ROOT_END="# <<< copilot-claude-kit: Codex Desktop model <<<"
CODEX_PROVIDER_BEGIN="# >>> copilot-claude-kit: Codex Desktop provider >>>"
CODEX_PROVIDER_END="# <<< copilot-claude-kit: Codex Desktop provider <<<"

# ===========================================================================
#  model-normalizer.js  (embedded so users never copy-paste it)
# ===========================================================================
write_normalizer() {
  mkdir -p "$KIT_DIR"
  cat > "$NORMALIZER" <<'NORMALIZER_EOF'
#!/usr/bin/env node
/*
 * copilot-api model-id normalizer
 * -------------------------------
 * Claude Code (and Claude Desktop's built-in Claude Code) emit Anthropic-style
 * model ids such as claude-opus-4-8, claude-opus-4-8[1m], claude-3-5-haiku-...
 * GitHub Copilot (via copilot-api on :4141) only accepts the exact dot-form ids
 * it advertises (claude-opus-4.8). The mismatch yields 400 model_not_supported.
 *
 * This tiny reverse proxy sits in FRONT of copilot-api and, per request:
 *   1. rewrites the `model` id to a live, Copilot-supported id;
 *   2. ensures the conversation ends with a user message (Copilot rejects a
 *      trailing assistant/system message);
 *   3. hides -1m/-high/-xhigh variant ids from GET /v1/models so the client's
 *      /model picker only shows ids Copilot can actually serve.
 * It also adds a /responses passthrough so OpenAI-style clients (e.g. Codex)
 * can reach Copilot's native Responses API — which copilot-api doesn't proxy —
 * unlocking models (gpt-5.x) that Copilot only serves over /responses, and a
 * Gemini API surface (generateContent / streamGenerateContent) translated to
 * chat completions, so Antigravity CLI and Gemini CLI can run Copilot's Gemini
 * models. It has no dependencies and auto-discovers the live model list.
 */
const http = require("http");
const fs = require("fs");
const { Readable } = require("stream");

const UPSTREAM_HOST = "127.0.0.1";
const UPSTREAM_PORT = 4141;          // copilot-api
const LISTEN_PORT = 4142;            // what clients point at
const GH_TOKEN_FILE = `${process.env.HOME}/.local/share/copilot-api/github_token`;

let supported = new Set();           // live ids copilot-api accepts
let modelMaxOut = new Map();         // id -> real max_output_tokens (per Copilot)
let lastFetch = 0;

// --- Copilot token exchange (for the /responses passthrough) ----------------
// copilot-api stores the long-lived GitHub OAuth token on disk. We exchange it
// for a short-lived Copilot token (and discover the right API host, which is
// the enterprise host on enterprise seats), caching until just before expiry.
let copilotToken = null, copilotApi = null, copilotTokenExp = 0;
async function getCopilotToken() {
  const now = Math.floor(Date.now() / 1000);
  if (copilotToken && now < copilotTokenExp - 60) return { token: copilotToken, api: copilotApi };
  const ght = fs.readFileSync(GH_TOKEN_FILE, "utf8").trim();
  const r = await fetch("https://api.github.com/copilot_internal/v2/token", {
    headers: {
      authorization: "token " + ght,
      "editor-version": "vscode/1.99.0",
      "user-agent": "GithubCopilot/1.155.0",
    },
  });
  if (!r.ok) throw new Error("token exchange failed: HTTP " + r.status);
  const j = await r.json();
  copilotToken = j.token;
  copilotTokenExp = j.expires_at || (now + 1500);
  copilotApi = (j.endpoints && j.endpoints.api) || "https://api.githubcopilot.com";
  return { token: copilotToken, api: copilotApi };
}

function copilotHeaders(token, accept) {
  return {
    authorization: "Bearer " + token,
    "content-type": "application/json",
    "copilot-integration-id": "vscode-chat",
    "editor-version": "vscode/1.99.0",
    "editor-plugin-version": "copilot-chat/0.26.0",
    "user-agent": "GitHubCopilotChat/0.26.0",
    "openai-intent": "conversation-edits",
    accept: accept || "text/event-stream",
  };
}

// OpenAI "hosted" tool types that Copilot's Responses endpoint rejects. Codex's
// own coding tools are function/local_shell/custom and are NOT in this set.
const HOSTED_TOOLS = new Set([
  "image_generation", "web_search", "web_search_preview", "web_search_2025_08_26",
  "code_interpreter", "file_search", "computer_use", "computer_use_preview",
]);

// Request params Copilot's Responses endpoint doesn't accept (Codex sends some
// OpenAI-platform-only fields). Stripped before forwarding.
const UNSUPPORTED_PARAMS = ["service_tier", "store", "safety_identifier", "prompt_cache_key"];

// Bound discovery even when the peer accepts a socket but never finishes.
// Concurrent requests share one refresh; failed refreshes retain the last catalog.
// The 30s back-off only applies once a valid catalog exists: with no catalog
// (cold start while copilot-api is still booting), every request retries, as
// guessing ids blind for 30s turns into avoidable model_not_supported errors.
let modelRefresh = null;
function refreshModels() {
  if (modelRefresh) return modelRefresh;
  modelRefresh = new Promise((resolve) => {
    let settled = false, req = null;
    const finish = (ok) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      if (ok === true || supported.size > 0) lastFetch = Date.now();
      resolve();
    };
    const timer = setTimeout(() => {
      finish();
      if (req) req.destroy();
    }, 5000);
    req = http.request(
      { host: UPSTREAM_HOST, port: UPSTREAM_PORT, path: "/v1/models", method: "GET" },
      (r) => {
        let b = "";
        r.on("data", (c) => (b += c));
        r.on("error", () => finish());
        r.on("aborted", () => finish());
        r.on("end", () => {
          if (settled) return;
          try {
            const data = JSON.parse(b).data;
            if (r.statusCode !== 200 || !Array.isArray(data) ||
                !data.every(m => m && typeof m.id === "string")) throw new Error("Invalid model catalog");
            supported = new Set(data.map((m) => m.id));
            modelMaxOut = new Map(data.map((m) => {
              const limit = m?.capabilities?.limits?.max_output_tokens;
              return [m.id, Number.isSafeInteger(limit) && limit > 0 ? limit : 0];
            }));
            return finish(true);
          } catch { /* keep the last valid catalog */ }
          finish();
        });
      }
    );
    req.on("error", () => finish());
    req.end();
  }).finally(() => { modelRefresh = null; });
  return modelRefresh;
}

// Claude model families Copilot serves, newest-first parsing for fallbacks.
// Copilot spells ids in dot-form (claude-opus-5.5); Anthropic/Claude Code use
// dash-form (claude-opus-5-5). Both parse to the same {family, major, minor}.
const FAMILY_RE = /^claude-(opus|sonnet|haiku|fable)-(\d+)(?:[.-](\d+))?$/;
function parseClaude(id) {
  const m = typeof id === "string" ? FAMILY_RE.exec(id) : null;
  return m ? { family: m[1], major: +m[2], minor: m[3] === undefined ? 0 : +m[3] } : null;
}

// id suffixes Copilot exposes as request-time params, not standalone models.
const VARIANT_RE = /-(?:low|medium|high|xhigh|max|1m)(?:-internal)?$/;

// Copilot retires models on a date (2026-11-16: claude-opus-4.8, except for
// individual annual-plan subscribers, and claude-opus-5), but copilot-api
// loads /models once at startup and never refreshes it, so its catalog keeps
// listing an id that Copilot now rejects with 400 model_not_supported. An id
// Copilot rejected that way is treated as unserved for REJECTED_TTL_MS, so
// family fallbacks skip it even though the stale catalog still lists it.
const REJECTED_TTL_MS = 3600000;
const UNSUPPORTED_MODEL_RE = /model_not_supported|model is not supported/i;
const rejected = new Map();          // id -> time Copilot rejected it
function isRejected(id) {
  const t = rejected.get(id);
  if (t === undefined) return false;
  if (Date.now() - t < REJECTED_TTL_MS) return true;
  rejected.delete(id);
  return false;
}
function served(id) { return supported.has(id) && !isRejected(id); }

// Newest model of a family in the live catalog (variant ids excluded).
function newestServed(family) {
  let best = null, bestP = null;
  for (const id of supported) {
    if (VARIANT_RE.test(id) || isRejected(id)) continue;
    const p = parseClaude(id);
    if (!p || p.family !== family) continue;
    if (!bestP || p.major > bestP.major || (p.major === bestP.major && p.minor > bestP.minor)) {
      best = id; bestP = p;
    }
  }
  return best;
}

// Used only while no catalog has loaded yet (cold start / :4141 unreachable):
// real Copilot dot-form ids (docs.github.com supported-models, 2026-10-12).
// Haiku 5.5 is GA in Copilot as of 2026-10-07 (gradual rollout); cold-start
// matches ANTHROPIC_DEFAULT_HAIKU_MODEL. The watchdog
// probes haiku-5.5 first and falls back to haiku-4.5 (retired 2026-12-14, kept
// on annual plans).
const COLD_START = {
  opus: "claude-opus-5.5", sonnet: "claude-sonnet-5.5",
  haiku: "claude-haiku-5.5", fable: "claude-fable-5.2",
};
function familyDefault(family) {
  return newestServed(family) || (supported.size === 0 ? COLD_START[family] : null);
}

// Output ceilings for known ids when the catalog carries no limits (copilot-api
// 0.7.0's /v1/models strips `capabilities`, so this table is what applies in
// practice). Values never exceed the previously verified 64k; ids not listed
// fall back to modelCeiling(). Sending more than a model allows yields HTTP 400.
// Opus 4.8 and Opus 5 stay: Copilot serves them until 2026-11-16, and Opus 4.8
// stays available after that for individual annual-plan subscribers.
const KNOWN_MAX_OUTPUT = {
  "claude-sonnet-4.6": 32000,
  "claude-haiku-4.5": 64000,
  "claude-opus-4.8": 64000,
  "claude-opus-5": 64000,
  "claude-sonnet-5": 64000,
  "claude-opus-5.5": 64000,
  "claude-opus-5.6": 64000,
  "claude-sonnet-5.5": 64000,
  "claude-sonnet-5.6": 64000,
  "claude-haiku-5.5": 64000,
  "claude-fable-5": 64000,
  "claude-fable-5.1": 64000,
  "claude-fable-5.2": 64000,
};
function modelCeiling(id) {
  if (typeof id !== "string") return 32000;
  const p = parseClaude(id);
  const dotId = p ? `claude-${p.family}-${p.major}${p.minor ? "." + p.minor : ""}` : id;
  if (KNOWN_MAX_OUTPUT[id]) return KNOWN_MAX_OUTPUT[id];
  if (KNOWN_MAX_OUTPUT[dotId]) return KNOWN_MAX_OUTPUT[dotId];
  if (/claude-(opus|sonnet)-4\.5$/.test(dotId)) return 32000;
  if (/^claude-/.test(id)) return 64000;
  return 32000;
}
function outputCeiling(id) {
  return modelMaxOut.get(id) || modelCeiling(id);
}

// Copilot rejects `thinking` / `reasoning_effort` for models that don't support
// reasoning effort — notably the haiku family (small/fast). This matters here
// because patch_copilot_api() translates `thinking:{enabled}` into
// reasoning_effort:"high" for ALL models, and the background (haiku) model
// would then 400 with invalid_reasoning_effort. So after the id is settled,
// drop effort fields for models that can't take them. Opus/sonnet keep thinking.
function supportsEffort(id) {
  if (typeof id !== "string") return true;
  if (/haiku/i.test(id)) return false;
  return true;
}

// Claude Desktop only shows the effort selector for models whose id matches
// Anthropic's canonical dash+date shape (e.g. claude-opus-4-1-20250805). Copilot
// serves dot-form ids (claude-opus-4.8). So in the /v1/models listing we present
// the canonical shape (forwardId), and on the request path we convert it back to
// the dot-form Copilot accepts (handled in normalize()).
const SENTINEL_DATE = "20260301";
function forwardId(id) {
  const m = /^claude-(opus|sonnet|haiku|fable)-(\d+)(?:\.(\d+))?$/.exec(id);
  if (!m) return id;
  return `claude-${m[1]}-${m[2]}${m[3] === undefined ? "" : "-" + m[3]}-${SENTINEL_DATE}`;
}

// Some Copilot accounts (org policy) have no Claude models at all; their model
// list is GPT/Grok only. Forwarding a Claude request then yields an opaque
// 400 model_not_supported, so answer it here with an actionable message.
const NO_CLAUDE_CODE = "copilot_no_claude_models";
const NO_CLAUDE_MESSAGE = "This Copilot account has no Claude models enabled; ask your org admin to enable them in Copilot policy. (Copilot's model list for this account contains no claude-* ids; Codex/GPT models are unaffected.)";
function hasClaudeModels() {
  for (const id of supported) if (/^claude-/.test(id)) return true;
  return false;
}
function isClaudeRequest(model) {
  if (typeof model !== "string") return false;
  const base = model.trim().replace(/\[[^\]]*\]\s*$/, "").toLowerCase();
  return base.startsWith("claude") || /^(opus|sonnet|haiku|fable)$/.test(base);
}

// Map a client model id to one Copilot serves.
//   * An id the catalog lists (either spelling) is used exactly.
//   * Claude Code aliases resolve to Anthropic's newest ids (sonnet ->
//     claude-sonnet-5-6, haiku -> claude-haiku-5-5), and saved settings can hold
//     retired ids. If the catalog is loaded and the requested version is not in
//     it, use the newest SERVED model of the same family (fable falls back to
//     opus) instead of forwarding an id that can only 400.
//   * `exact` (header x-cck-exact-model: 1, used by the installer self-tests)
//     disables that substitution so verification never passes on another model.
//   * With no catalog yet, send the canonical dot-form id unchanged.
//   * An id Copilot just rejected as unsupported (see `rejected`) counts as
//     unserved even if copilot-api's stale catalog still lists it.
function normalize(model, exact = false) {
  if (typeof model !== "string" || !model) return model;
  let base = model.trim().replace(/\[[^\]]*\]\s*$/, "");         // strip "[1m]"
  base = base.replace(/-\d{8}$/, "");                            // strip date sentinel
  if (served(base)) return base;
  const dotted = base.replace(/^claude-(opus|sonnet|haiku|fable)-(\d+)-(\d+)$/, "claude-$1-$2.$3");
  if (served(dotted)) return dotted;
  // Prefer the exact upstream spelling, including newer dash-form model ids.
  const dashed = dotted.replace(/^(claude-(?:opus|sonnet|haiku|fable)-\d+)\.(\d+)$/, "$1-$2");
  if (served(dashed)) return dashed;
  const p = parseClaude(dotted);
  if (p) {
    if (exact || supported.size === 0) return dotted;
    const alt = newestServed(p.family) || (p.family === "fable" ? newestServed("opus") : null);
    if (alt) {
      console.error(`[normalize] ${dotted} is not served by this Copilot account; using ${alt}`);
      return alt;
    }
    return dotted;
  }
  const low = base.toLowerCase();
  if (!low.startsWith("claude") && !/^(opus|sonnet|haiku|fable)$/.test(low)) return base;  // gpt-*/gemini-* pass through
  for (const family of ["haiku", "sonnet", "fable", "opus"]) {
    if (low.includes(family)) {
      return familyDefault(family) || (family !== "opus" ? familyDefault("opus") : null) || base;
    }
  }
  return familyDefault("opus") || base;
}

// --- Gemini API <-> chat completions translation (Antigravity CLI) ---------
// agy and Gemini CLI send Google's generateContent format to
// GOOGLE_GEMINI_BASE_URL. Copilot serves Gemini over chat completions only.
// Ids agy asks for that Copilot doesn't serve (its built-in planner id
// gemini-3.1-pro-preview, -high/-low picker variants, older names) map to the
// account's Gemini model: GEMINI_DEFAULT when served, else GEMINI_FALLBACK
// (Gemini Helium, GA 2026-12-18, on Pro as well as Pro+), else the newest gemini-*.
// Neon stays first: it is the higher-tier coding model, and accounts that still
// have it keep the model they were set up with.
const GEMINI_DEFAULT = "gemini-4-neon";
const GEMINI_FALLBACK = "gemini-helium";
const GEMINI_POST_RE = /^\/(?:v1beta|v1)\/models\/([^/:?]+):(generateContent|streamGenerateContent|countTokens)(?:\?|$)/;
const GEMINI_MODELS_RE = /^\/v1beta\/models(?:\/([^/:?]+))?\/?(?:\?|$)/;
function geminiModel(id, exact) {
  id = String(id || "").replace(/^models\//, "");
  if (exact || served(id)) return id;
  const base = id.replace(/-(?:minimal|low|medium|high|xhigh|max)$/, "");
  if (served(base)) return base;
  if (supported.size === 0) return /^gemini-/.test(base) ? base : GEMINI_DEFAULT;
  if (served(GEMINI_DEFAULT)) return GEMINI_DEFAULT;
  if (served(GEMINI_FALLBACK)) return GEMINI_FALLBACK;
  const g = [...supported].filter((x) => /^gemini-/.test(x) && !VARIANT_RE.test(x) && !isRejected(x)).sort();
  return g.length ? g[g.length - 1] : id;
}
const GEMINI_STATUS = { 400: "INVALID_ARGUMENT", 401: "UNAUTHENTICATED", 403: "PERMISSION_DENIED",
  404: "NOT_FOUND", 429: "RESOURCE_EXHAUSTED", 499: "CANCELLED", 503: "UNAVAILABLE", 504: "DEADLINE_EXCEEDED" };
function geminiError(res, code, message) {
  console.error(`[gemini] ${code} ${message}`);
  if (res.writableEnded || res.destroyed) return;
  if (res.headersSent) { res.destroy(); return; }
  res.writeHead(code, { "content-type": "application/json" });
  res.end(JSON.stringify({ error: { code, message, status: GEMINI_STATUS[code] || "INTERNAL" } }));
}
// Gemini Schema uses upper-case OpenAPI types (STRING, OBJECT); JSON Schema
// wants lower-case. "$schema" is dropped: Copilot doesn't need it.
function geminiSchema(s) {
  if (Array.isArray(s)) return s.map(geminiSchema);
  if (!s || typeof s !== "object") return s;
  const o = {};
  // Copilot rejects an object schema without "properties" (Antigravity sends
  // parameters:{type:"OBJECT"} for no-argument tools).
  if (typeof s.type === "string" && s.type.toLowerCase() === "object" && !s.properties &&
      !s.anyOf && !s.oneOf && !s.allOf && s.additionalProperties === undefined) o.properties = {};
  for (const [k, v] of Object.entries(s)) {
    if (k === "$schema") continue;
    if (k === "type" && typeof v === "string") o.type = v.toLowerCase();
    else if (k === "properties" && v && typeof v === "object") {
      o.properties = {};
      for (const [p, ps] of Object.entries(v)) o.properties[p] = geminiSchema(ps);
    } else o[k] = (typeof v === "object") ? geminiSchema(v) : v;
  }
  return o;
}
const geminiText = (parts) => (parts || []).filter((p) => typeof p.text === "string" && !p.thought).map((p) => p.text).join("");
function geminiMedia(p) {
  const d = p.inlineData || p.inline_data;
  if (d && d.data) {
    const mime = d.mimeType || d.mime_type || "application/octet-stream";
    if (/^image\//.test(mime)) return { type: "image_url", image_url: { url: `data:${mime};base64,${d.data}` } };
    return { type: "text", text: `[attached ${mime} omitted: Copilot chat accepts images only]` };
  }
  const f = p.fileData || p.file_data;
  if (f && f.fileUri) {
    const mime = f.mimeType || "";
    if (/^image\//.test(mime) || /^https?:/.test(f.fileUri)) return { type: "image_url", image_url: { url: f.fileUri } };
    return { type: "text", text: `[file ${f.fileUri}]` };
  }
  return null;
}
function geminiToChat(g, model, stream) {
  const messages = [];
  const sys = g.systemInstruction || g.system_instruction;
  if (sys) {
    const t = typeof sys === "string" ? sys : geminiText(sys.parts);
    if (t) messages.push({ role: "system", content: t });
  }
  let pending = [];          // tool_call ids of the previous model turn, unanswered
  let seq = 0;
  (g.contents || []).forEach((c, turn) => {
    const parts = Array.isArray(c.parts) ? c.parts : [];
    // agy sends tool results as functionResponse parts under role "model", so
    // the part type, not the role, decides what a turn is.
    const isResult = parts.some((p) => p.functionResponse || p.function_response);
    if (c.role === "model" && !isResult) {
      const m = { role: "assistant", content: geminiText(parts) || null };
      const calls = [];
      let sig = null;
      for (const p of parts) {
        if (p.thoughtSignature && !sig) sig = p.thoughtSignature;
        const fc = p.functionCall || p.function_call;
        if (fc) calls.push({ id: fc.id || `call_g${turn}_${seq++}`, type: "function",
          function: { name: fc.name, arguments: JSON.stringify(fc.args || {}) } });
      }
      if (calls.length) m.tool_calls = calls;
      if (sig) m.reasoning_opaque = sig;
      if (m.content === null && !calls.length) return;   // thought-only turn
      messages.push(m);
      pending = calls.map((x) => ({ id: x.id, name: x.function.name }));
      return;
    }
    // user / function / tool turns: tool results first (they must follow the
    // assistant tool_calls), then any text or media as a user message.
    const content = [];
    for (const p of parts) {
      const fr = p.functionResponse || p.function_response;
      if (fr) {
        let idx = fr.id ? pending.findIndex((x) => x.id === fr.id) : -1;
        if (idx < 0) idx = pending.findIndex((x) => x.name === fr.name);
        const id = idx >= 0 ? pending.splice(idx, 1)[0].id : (fr.id || `call_g${turn}_${seq++}`);
        const r = fr.response;
        let out = r;
        if (r && typeof r === "object" && Object.keys(r).length === 1 && typeof (r.output ?? r.content ?? r.result) === "string") out = r.output ?? r.content ?? r.result;
        messages.push({ role: "tool", tool_call_id: id, content: typeof out === "string" ? out : JSON.stringify(out ?? {}) });
        continue;
      }
      if (typeof p.text === "string" && !p.thought) { content.push({ type: "text", text: p.text }); continue; }
      const media = geminiMedia(p);
      if (media) content.push(media);
    }
    if (content.length) {
      messages.push({ role: "user", content: content.every((x) => x.type === "text")
        ? content.map((x) => x.text).join("\n") : content });
    }
  });
  // Copilot rejects a conversation that ends on an assistant turn (prefill).
  while (messages.length > 1 && messages[messages.length - 1].role === "assistant") messages.pop();
  const j = { model, messages, stream: !!stream };
  const fns = [];
  for (const t of g.tools || []) {
    for (const f of t.functionDeclarations || t.function_declarations || []) {
      const params = f.parametersJsonSchema || f.parameters_json_schema || f.parameters;
      fns.push({ type: "function", function: { name: f.name, description: f.description || "",
        parameters: params ? geminiSchema(params) : { type: "object", properties: {} } } });
    }
  }
  if (fns.length) j.tools = fns;
  const fcc = (g.toolConfig || g.tool_config || {}).functionCallingConfig;
  if (fcc && fns.length) {
    const mode = String(fcc.mode || "").toUpperCase();
    const allowed = fcc.allowedFunctionNames || [];
    if (mode === "NONE") j.tool_choice = "none";
    else if (mode === "ANY") j.tool_choice = allowed.length === 1 ? { type: "function", function: { name: allowed[0] } } : "required";
    else if (mode === "AUTO") j.tool_choice = "auto";
  }
  const gc = g.generationConfig || g.generation_config || {};
  if (typeof gc.temperature === "number") j.temperature = gc.temperature;
  if (typeof gc.topP === "number") j.top_p = gc.topP;
  if (typeof gc.maxOutputTokens === "number") j.max_tokens = gc.maxOutputTokens;
  if (Array.isArray(gc.stopSequences) && gc.stopSequences.length) j.stop = gc.stopSequences;
  if (typeof gc.presencePenalty === "number") j.presence_penalty = gc.presencePenalty;
  if (typeof gc.frequencyPenalty === "number") j.frequency_penalty = gc.frequencyPenalty;
  if (typeof gc.seed === "number") j.seed = gc.seed;
  const schema = gc.responseJsonSchema || gc.responseSchema;
  if (schema) j.response_format = { type: "json_schema", json_schema: { name: "response", schema: geminiSchema(schema) } };
  else if (gc.responseMimeType === "application/json") j.response_format = { type: "json_object" };
  const tc = gc.thinkingConfig || {};
  const lvl = String(tc.thinkingLevel || "").toLowerCase();
  if (["low", "medium", "high"].includes(lvl)) j.reasoning_effort = lvl;
  else if (lvl === "minimal") j.reasoning_effort = "low";
  return j;
}
const GEMINI_FINISH = { stop: "STOP", length: "MAX_TOKENS", tool_calls: "STOP", function_call: "STOP", content_filter: "SAFETY" };
function geminiUsage(u) {
  if (!u) return undefined;
  const out = { promptTokenCount: u.prompt_tokens || 0, candidatesTokenCount: u.completion_tokens || 0,
    totalTokenCount: u.total_tokens || ((u.prompt_tokens || 0) + (u.completion_tokens || 0)) };
  const think = u.reasoning_tokens ?? (u.completion_tokens_details || {}).reasoning_tokens;
  if (think) out.thoughtsTokenCount = think;
  const cached = (u.prompt_tokens_details || {}).cached_tokens;
  if (cached) out.cachedContentTokenCount = cached;
  return out;
}
function geminiArgs(s) {
  if (s && typeof s === "object") return s;
  try { return s ? JSON.parse(s) : {}; } catch { return { _raw: String(s) }; }
}
// reasoning_opaque is Copilot's carrier for Gemini's thought signature: hand
// it to the client as thoughtSignature on the first functionCall part (or the
// last part), and geminiToChat sends it back on the next turn.
function geminiParts(text, thought, calls, sig) {
  const parts = [];
  if (thought) parts.push({ text: thought, thought: true });
  if (text) parts.push({ text });
  for (const c of calls) parts.push({ functionCall: { id: c.id, name: c.name, args: geminiArgs(c.args) } });
  if (sig) {
    const target = parts.find((p) => p.functionCall) || parts[parts.length - 1];
    if (target) target.thoughtSignature = sig; else parts.push({ text: "", thoughtSignature: sig });
  }
  return parts;
}
function chatToGemini(r, model, thoughts) {
  const ch = (r.choices || [])[0] || {};
  const m = ch.message || {};
  const calls = (m.tool_calls || []).map((t) => ({ id: t.id, name: t.function && t.function.name, args: t.function && t.function.arguments }));
  const parts = geminiParts(typeof m.content === "string" ? m.content : "", thoughts ? m.reasoning_text || "" : "", calls, m.reasoning_opaque);
  return {
    candidates: [{ content: { role: "model", parts: parts.length ? parts : [{ text: "" }] },
      finishReason: GEMINI_FINISH[ch.finish_reason] || (ch.finish_reason ? "OTHER" : "STOP"), index: 0 }],
    usageMetadata: geminiUsage(r.usage), modelVersion: r.model || model, responseId: r.id,
  };
}
// Thought summaries (reasoning_text) go out as thought:true parts when the
// client set thinkingConfig.includeThoughts. Streaming: text and thoughts go out as they arrive; tool calls are
// accumulated (arguments may arrive in pieces) and sent whole with the finish.
function geminiStream(model, thoughts) {
  const calls = new Map();
  let sig = null, finish = null, usage = null, id = null, done = false;
  const wrap = (parts, extra) => ({ candidates: [{ content: { role: "model", parts }, index: 0, ...(extra || {}) }],
    modelVersion: model, ...(id ? { responseId: id } : {}) });
  return {
    chunk(c) {
      if (c.id) id = c.id;
      if (c.usage) usage = c.usage;
      const ch = (c.choices || [])[0];
      if (!ch) return null;
      const d = ch.delta || {};
      if (d.reasoning_opaque) sig = d.reasoning_opaque;
      for (const t of d.tool_calls || []) {
        const k = t.index ?? calls.size;
        const cur = calls.get(k) || { id: null, name: "", args: "" };
        if (t.id) cur.id = t.id;
        if (t.function && t.function.name) cur.name += t.function.name;
        if (t.function && typeof t.function.arguments === "string") cur.args += t.function.arguments;
        calls.set(k, cur);
      }
      if (ch.finish_reason) finish = ch.finish_reason;
      const parts = [];
      if (thoughts && d.reasoning_text) parts.push({ text: d.reasoning_text, thought: true });
      if (typeof d.content === "string" && d.content) parts.push({ text: d.content });
      return parts.length ? wrap(parts) : null;
    },
    finish() {
      if (done) return null;
      done = true;
      const list = [...calls.values()].map((x, i) => ({ ...x, id: x.id || `call_s${i}` }));
      const parts = geminiParts("", "", list, sig);
      const out = wrap(parts.length ? parts : [{ text: "" }], {
        finishReason: GEMINI_FINISH[finish] || (finish ? "OTHER" : "STOP") });
      if (usage) out.usageMetadata = geminiUsage(usage);
      return out;
    },
  };
}

// Forwarded requests get a connect timeout and an IDLE timeout, never a total
// one: a long streaming answer keeps the timer reset with every chunk, while a
// wedged upstream that sends nothing for UPSTREAM_IDLE_MS is cut off instead of
// hanging the client forever. Stream errors on either side end the response
// cleanly instead of crashing the process; a client that goes away aborts the
// upstream request.
const UPSTREAM_IDLE_MS = 300000;
const UPSTREAM_CONNECT_MS = 10000;
function upstreamFailed(res, e, what) {
  if (res.writableEnded || res.destroyed) return;   // client already gone/done
  const msg = `${what}: ${(e && e.message) || e}`;
  console.error(`[proxy] ${msg}`);
  if (!res.headersSent) {
    res.writeHead(502, { "content-type": "application/json" });
    res.end(JSON.stringify({ error: { message: msg } }));
  } else {
    res.destroy();
  }
}
function forwardLocal(res, opts, body, onResponse) {
  let connectTimer = null;
  const up = http.request(opts, (ur) => {
    clearTimeout(connectTimer);
    ur.on("error", (e) => upstreamFailed(res, e, "normalizer upstream error"));
    ur.on("aborted", () => upstreamFailed(res, new Error("upstream closed mid-response"), "normalizer upstream error"));
    onResponse(ur);
  });
  connectTimer = setTimeout(() => up.destroy(new Error("connect timeout")), UPSTREAM_CONNECT_MS);
  up.on("socket", (sock) => {
    if (!sock.connecting) clearTimeout(connectTimer);
    else sock.once("connect", () => clearTimeout(connectTimer));
  });
  up.setTimeout(UPSTREAM_IDLE_MS, () =>
    up.destroy(new Error(`no upstream activity for ${UPSTREAM_IDLE_MS / 1000}s`)));
  up.on("error", (e) => { clearTimeout(connectTimer); upstreamFailed(res, e, "normalizer upstream error"); });
  up.on("close", () => clearTimeout(connectTimer));
  res.on("close", () => { if (!res.writableFinished) up.destroy(); });
  up.end(body);
}

const server = http.createServer((req, res) => {
  const chunks = [];
  req.on("error", () => {});
  req.on("data", (c) => chunks.push(c));
  req.on("end", async () => {
    let body = Buffer.concat(chunks);
    // Installer self-tests ask for the exact model (no family substitution).
    const exact = req.headers["x-cck-exact-model"] === "1";
    if (Date.now() - lastFetch > 30000) await refreshModels();

    // --- Responses API passthrough (Codex etc.) ---------------------------
    // copilot-api has no /responses route, and Copilot serves gpt-5.x only over
    // /responses. We forward straight to Copilot's native Responses endpoint
    // using a freshly-exchanged Copilot token, streaming the result back.
    if (req.method === "POST" && /^\/(v1\/)?responses\b/.test(req.url)) {
      if (body.length) {
        try {
          const j = JSON.parse(body.toString("utf8"));
          // This is a dedicated approval workload, not a chat-model alias.
          // Fail closed with an actionable explanation; never invent a verdict
          // or silently run the approval policy on an arbitrary chat model.
          if (j.model === "codex-auto-review") {
            res.writeHead(400, { "content-type": "application/json" });
            res.end(JSON.stringify({ error: {
              type: "invalid_request_error", code: "copilot_auto_review_unsupported", param: "model",
              message: 'Copilot provider does not support codex-auto-review. Select Ask for approval in Codex, or set approvals_reviewer = "user" and approval_policy = "on-request", then start a new task. Also check app-specific reviewer overrides.',
            } }));
            return;
          }
          if (typeof j.model === "string") {
            const fixed = normalize(j.model, exact);
            if (fixed !== j.model) { console.error(`[responses] ${j.model} -> ${fixed}`); j.model = fixed; }
          }
          // Copilot's Responses endpoint rejects OpenAI hosted tools (e.g.
          // image_generation, web_search). Drop them; keep Codex's own
          // function/shell tools so coding still works.
          if (Array.isArray(j.tools)) {
            const before = j.tools.length;
            j.tools = j.tools.filter((t) => t && !HOSTED_TOOLS.has(t.type));
            if (j.tools.length !== before) console.error(`[responses] stripped ${before - j.tools.length} hosted tool(s)`);
          }
          // Drop request params Copilot's Responses endpoint doesn't accept.
          for (const k of UNSUPPORTED_PARAMS) if (k in j) { delete j[k]; }
          body = Buffer.from(JSON.stringify(j), "utf8");
        } catch { /* forward as-is */ }
      }
      let auth;
      try { auth = await getCopilotToken(); }
      catch (e) {
        res.writeHead(502, { "content-type": "application/json" });
        res.end(JSON.stringify({ error: { message: "responses passthrough: " + e.message } }));
        return;
      }
      const ac = new AbortController();
      let idle = null;
      const done = () => clearTimeout(idle);
      const bump = () => {
        done();
        idle = setTimeout(() => ac.abort(new Error(`no upstream activity for ${UPSTREAM_IDLE_MS / 1000}s`)), UPSTREAM_IDLE_MS);
      };
      res.on("close", () => { done(); if (!res.writableFinished) ac.abort(new Error("client closed")); });
      bump();
      try {
        const up = await fetch(auth.api + "/responses", {
          method: "POST",
          headers: copilotHeaders(auth.token, req.headers["accept"]),
          body,
          signal: ac.signal,
        });
        bump();
        const h = {};
        const ct = up.headers.get("content-type");
        if (ct) h["content-type"] = ct;
        res.writeHead(up.status, h);
        if (up.body) {
          const rs = Readable.fromWeb(up.body);
          rs.on("data", bump);
          rs.on("end", done);
          rs.on("error", (e) => { done(); upstreamFailed(res, e, "responses upstream error"); });
          rs.pipe(res);
        } else {
          res.end(await up.text());
          done();
        }
      } catch (e) {
        done();
        upstreamFailed(res, e, "responses upstream error");
      }
      return;
    }

    // --- Gemini API (Antigravity CLI `agy`, Gemini CLI) --------------------
    // agy speaks only the Gemini wire format when pointed at a custom endpoint
    // (GOOGLE_GEMINI_BASE_URL + GEMINI_API_KEY + modelProvider "gemini").
    // Translate generateContent / streamGenerateContent to copilot-api's
    // /v1/chat/completions and the answer back, so Copilot's Gemini models run
    // inside Google's own harness. The key is accepted and ignored (loopback).
    const gm = GEMINI_POST_RE.exec(req.url);
    if (req.method === "POST" && gm) {
      const action = gm[2];
      const query = req.url.includes("?") ? req.url.slice(req.url.indexOf("?") + 1) : "";
      const sse = action === "streamGenerateContent" && /(^|&)alt=sse(&|$)/.test(query);
      let g;
      try { g = JSON.parse(body.toString("utf8") || "{}"); }
      catch { return geminiError(res, 400, "request body is not valid JSON"); }
      const model = geminiModel(decodeURIComponent(gm[1]), exact);
      if (model !== gm[1]) console.error(`[gemini] ${gm[1]} -> ${model}`);
      if (action === "countTokens") {
        const n = Math.ceil(JSON.stringify(g.contents || (g.generateContentRequest || {}).contents || []).length / 4);
        res.writeHead(200, { "content-type": "application/json" });
        res.end(JSON.stringify({ totalTokens: n }));
        return;
      }
      const stream = action === "streamGenerateContent";
      // Thought summaries only when asked for, as Gemini does.
      const thoughts = !!(((g.generationConfig || {}).thinkingConfig || {}).includeThoughts);
      let chat;
      try { chat = geminiToChat(g, model, stream); }
      catch (e) { return geminiError(res, 400, "cannot translate request: " + e.message); }
      const payload = Buffer.from(JSON.stringify(chat), "utf8");
      forwardLocal(res,
        { host: UPSTREAM_HOST, port: UPSTREAM_PORT, path: "/v1/chat/completions", method: "POST",
          headers: { "content-type": "application/json", "content-length": payload.length,
                     accept: stream ? "text/event-stream" : "application/json" } },
        payload,
        (ur) => {
          if (res.writableEnded || res.destroyed) { ur.resume(); return; }
          if (ur.statusCode !== 200) {
            const ch = [];
            ur.on("data", (c) => ch.push(c));
            ur.on("end", () => {
              const txt = Buffer.concat(ch).toString("utf8");
              let msg = txt;
              try { const e = JSON.parse(txt); msg = (e.error && (e.error.message || e.error.code)) || txt; } catch {}
              if (UNSUPPORTED_MODEL_RE.test(txt)) rejected.set(model, Date.now());
              geminiError(res, ur.statusCode, `Copilot (${model}): ${msg}`);
            });
            return;
          }
          if (!stream) {
            const ch = [];
            ur.on("data", (c) => ch.push(c));
            ur.on("end", () => {
              let out;
              try { out = chatToGemini(JSON.parse(Buffer.concat(ch).toString("utf8")), model, thoughts); }
              catch (e) { return geminiError(res, 502, "bad upstream response: " + e.message); }
              res.writeHead(200, { "content-type": "application/json" });
              res.end(JSON.stringify(out));
            });
            return;
          }
          const st = geminiStream(model, thoughts);
          const arr = [];                       // JSON-array form (no alt=sse)
          const emit = (obj) => {
            if (!obj) return;
            if (sse) res.write("data: " + JSON.stringify(obj) + "\r\n\r\n");
            else arr.push(obj);
          };
          res.writeHead(200, { "content-type": sse ? "text/event-stream" : "application/json" });
          let buf = "";
          if (ur.setEncoding) ur.setEncoding("utf8");
          ur.on("data", (c) => {
            buf += String(c);
            let i;
            while ((i = buf.indexOf("\n")) >= 0) {
              const line = buf.slice(0, i).trim();
              buf = buf.slice(i + 1);
              if (!line.startsWith("data:")) continue;
              const d = line.slice(5).trim();
              if (!d || d === "[DONE]") continue;
              try { emit(st.chunk(JSON.parse(d))); } catch {}
            }
          });
          ur.on("end", () => {
            const line = buf.trim();
            if (line.startsWith("data:") && line.slice(5).trim() !== "[DONE]") {
              try { emit(st.chunk(JSON.parse(line.slice(5).trim()))); } catch {}
            }
            emit(st.finish());
            if (res.writableEnded || res.destroyed) return;
            res.end(sse ? undefined : JSON.stringify(arr));
          });
        });
      return;
    }
    if (req.method === "GET" && GEMINI_MODELS_RE.test(req.url)) {
      const one = GEMINI_MODELS_RE.exec(req.url)[1];
      const ids = [...supported].filter((id) => /^gemini-/.test(id) && !isRejected(id));
      if (ids.length === 0 && supported.size === 0) ids.push(GEMINI_DEFAULT);
      const info = (name, id) => ({
        name: "models/" + name, baseModelId: name, version: id, displayName: id,
        description: `GitHub Copilot ${id} via copilot-claude-kit`,
        inputTokenLimit: 1048576, outputTokenLimit: 65536,
        supportedGenerationMethods: ["generateContent", "streamGenerateContent", "countTokens"],
        thinking: true,
      });
      res.writeHead(200, { "content-type": "application/json" });
      if (one) {
        const name = decodeURIComponent(one).replace(/^models\//, "");
        res.end(JSON.stringify(info(name, geminiModel(name, exact))));
      } else {
        res.end(JSON.stringify({ models: ids.map((id) => info(id, id)) }));
      }
      return;
    }

    // --- Hide variant ids from the model picker (GET /v1/models) ----------
    if (req.method === "GET" && req.url.startsWith("/v1/models")) {
      const gh = { ...req.headers };
      delete gh["host"];
      delete gh["x-cck-exact-model"];
      forwardLocal(res,
        { host: UPSTREAM_HOST, port: UPSTREAM_PORT, path: req.url, method: "GET", headers: gh },
        undefined,
        (ur) => {
          const ch = [];
          ur.on("data", (c) => ch.push(c));
          ur.on("end", () => {
            let out = Buffer.concat(ch);
            try {
              const j = JSON.parse(out.toString("utf8"));
              if (Array.isArray(j.data)) {
                j.data = j.data
                  .filter((m) => !(typeof m.id === "string" && /^claude-/.test(m.id) &&
                    (VARIANT_RE.test(m.id) || isRejected(m.id))))
                  .map((m) => (typeof m.id === "string" ? { ...m, id: forwardId(m.id) } : m));
                out = Buffer.from(JSON.stringify(j), "utf8");
              }
            } catch {}
            const h = { ...ur.headers };
            delete h["content-encoding"];
            delete h["transfer-encoding"];
            h["content-length"] = Buffer.byteLength(out);
            if (res.writableEnded || res.destroyed) return;
            res.writeHead(ur.statusCode, h);
            res.end(out);
          });
        }
      );
      return;
    }

    // --- Rewrite model id + sanitize messages on POST bodies --------------
    let retry = null;                  // set when a model_not_supported 400 may be retried
    if (req.method === "POST" && body.length) {
      try {
        const j = JSON.parse(body.toString("utf8"));
        const clientModel = j && j.model;
        let changed = false;
        if (/^\/(v1\/)?messages\b/.test(req.url) && j && isClaudeRequest(j.model) &&
            supported.size > 0 && !hasClaudeModels()) {
          console.error(`[normalize] ${j.model}: no Claude models on this Copilot account`);
          res.writeHead(400, { "content-type": "application/json" });
          res.end(JSON.stringify({ type: "error", error: {
            type: "invalid_request_error", code: NO_CLAUDE_CODE, message: NO_CLAUDE_MESSAGE } }));
          return;
        }
        if (j && typeof j.model === "string") {
          const fixed = normalize(j.model, exact);
          if (fixed && fixed !== j.model) {
            console.error(`[normalize] ${j.model} -> ${fixed}`);
            j.model = fixed;
            changed = true;
          }
        }
        // Drop reasoning-effort fields for models that can't accept them (haiku).
        // Without this, rewriting an opus request down to the small haiku model
        // leaves a `thinking`/`reasoning_effort` that haiku rejects with 400.
        if (!supportsEffort(j.model)) {
          if (j.thinking !== undefined) {
            console.error(`[normalize] dropped thinking for ${j.model} (no effort support)`);
            delete j.thinking;
            changed = true;
          }
          if (j.reasoning_effort !== undefined) {
            console.error(`[normalize] dropped reasoning_effort for ${j.model} (no effort support)`);
            delete j.reasoning_effort;
            changed = true;
          }
        }
        // Maximize the output budget so tool_use arguments can never get cut
        // off mid-stream. A starved budget truncates a long tool call, leaving
        // an unclosed input_json_delta -> the harness leaks <invoke> as text or
        // reports "command missing". Pin max_tokens to the model's ceiling
        // (upstream metadata when present, else KNOWN_MAX_OUTPUT / 32k-64k) so
        // even the longest pipeline fits; clamp down if a client asked for more
        // than the model allows (avoids HTTP 400).
        const ceiling = outputCeiling(j.model);
        // Non-streaming requests keep a 16k default, never above the ceiling.
        const maxOut = j.stream === false ? Math.min(16000, ceiling) : ceiling;
        if (j.max_tokens !== maxOut) {
          console.error(`[normalize] max_tokens ${j.max_tokens} -> ${maxOut}`);
          j.max_tokens = maxOut;
          changed = true;
        }
        // Copilot requires the conversation to END WITH A USER MESSAGE.
        if (Array.isArray(j.messages) && j.messages.length > 1) {
          while (j.messages.length > 1 && j.messages[j.messages.length - 1].role === "assistant") {
            j.messages.pop();
            changed = true;
            console.error("[normalize] stripped trailing assistant prefill");
          }
          const last = j.messages[j.messages.length - 1];
          if (last && last.role !== "user") {
            console.error(`[normalize] retagged trailing '${last.role}' message -> 'user'`);
            last.role = "user";
            changed = true;
          }
        }
        if (changed) body = Buffer.from(JSON.stringify(j), "utf8");
        // A Claude id the (possibly stale) catalog lists can still be retired
        // upstream. Retry such a 400 once on the newest served model of the
        // family. Never in exact mode: self-tests must see the real failure.
        if (!exact && isClaudeRequest(clientModel) && parseClaude(j.model)) retry = { j, clientModel };
      } catch { /* not JSON; forward untouched */ }
    }

    const headers = { ...req.headers };
    delete headers["host"];
    delete headers["x-cck-exact-model"];
    const send = (payload, again) => {
      headers["content-length"] = Buffer.byteLength(payload);
      forwardLocal(res,
        { host: UPSTREAM_HOST, port: UPSTREAM_PORT, path: req.url, method: req.method, headers },
        payload,
        (ur) => {
          if (res.writableEnded || res.destroyed) { ur.resume(); return; }
          if (!again || ur.statusCode !== 400) {
            res.writeHead(ur.statusCode, ur.headers);
            ur.pipe(res);
            return;
          }
          const ch = [];
          ur.on("data", (c) => ch.push(c));
          ur.on("end", () => {
            const errBody = Buffer.concat(ch);
            if (UNSUPPORTED_MODEL_RE.test(errBody.toString("utf8"))) {
              const { j, clientModel } = again;
              const failed = j.model;
              rejected.set(failed, Date.now());
              const alt = normalize(clientModel);
              if (alt && alt !== failed && served(alt)) {
                console.error(`[normalize] Copilot rejected ${failed} as unsupported (retired?); retrying on ${alt}`);
                j.model = alt;
                if (typeof j.max_tokens === "number") {
                  const ceiling = outputCeiling(alt);
                  j.max_tokens = j.stream === false ? Math.min(16000, ceiling) : ceiling;
                }
                send(Buffer.from(JSON.stringify(j), "utf8"), null);
                return;
              }
            }
            if (res.writableEnded || res.destroyed) return;
            const h = { ...ur.headers };
            delete h["transfer-encoding"];
            h["content-length"] = errBody.length;
            res.writeHead(ur.statusCode, h);
            res.end(errBody);
          });
        }
      );
    };
    send(body, retry);
  });
});

// Loopback only, regardless of HOST in the environment.
const LISTEN_HOST = "127.0.0.1";
refreshModels().finally(() => {
  server.listen(LISTEN_PORT, LISTEN_HOST, () => {
    console.error(`model-normalizer listening on http://${LISTEN_HOST}:${LISTEN_PORT} -> :${UPSTREAM_PORT}`);
  });
});
NORMALIZER_EOF
  ok "normalizer written to $NORMALIZER"
}

# ===========================================================================
#  watchdog.sh  (embedded so users never copy-paste it)
# ===========================================================================
# launchd's KeepAlive only keeps the PROCESS alive, not the process HEALTHY.
# After sleep/wake or a network blip, copilot-api's node process is often still
# "running" (so KeepAlive never restarts it) but its socket is wedged — the port
# stops answering. That is exactly why re-running this installer "fixes" a dead
# setup: it is NOT re-authenticating (the GitHub token is still on disk), it is
# just reloading the daemons. The watchdog automates that: probe the exit ports,
# and kickstart -k whichever service is wedged. No auth involved.
write_watchdog() {
  mkdir -p "$KIT_DIR"
  cat > "$WATCHDOG" <<'WATCHDOG_EOF'
#!/usr/bin/env bash
#
# copilot-api watchdog
# --------------------
# Health is decided by a REAL completion through the configured client path:
# Anthropic Messages for a Claude install, OpenAI Responses for a Codex
# install, or Gemini generateContent for an Antigravity install. It is not decided by GET /v1/models, which copilot-api serves from
# an in-memory cache
# (`if (!state.models) await cacheModels()`), which never expires — so it keeps
# answering 200 long after the Copilot token has died or the network has gone.
# Probing it means the watchdog reports "healthy" while every user request 401s.
# A tiny completion costs ~nothing and sees what the user sees.
#
# Failure is then triaged instead of guessed:
#   * no network        -> stay quiet, change nothing; it will heal itself
#   * network, wedged   -> kickstart -k (what a manual installer re-run does)
#   * network, still bad-> auth is genuinely dead; throttled notification
# The old script skipped this triage and blamed the token for every failure, so
# an offline laptop got told to run `copilot-api auth` — which cannot help, and
# sends people back to re-running the installer for a problem it never fixes.
#
# Runs as a periodic launchd job (StartInterval), not a resident process.
set -uo pipefail

UID_N="$(id -u)"
LOG="/tmp/com.copilot-api-watchdog.log"
NOTIFY_STAMP="/tmp/com.copilot-api-watchdog.notified"
NOTIFY_THROTTLE=3600          # seconds between "re-auth needed" notifications
MODEL_STAMP="/tmp/com.copilot-api-watchdog.model-notified"
# Widely served Codex models, used only to tell "the chain is down" apart from
# "the configured Codex model is gone" (retired, e.g. gpt-5.6-terra on
# 2026-11-16, or blocked by org policy). A restart can't bring a model back.
CODEX_HEALTH_FALLBACKS="gpt-6-astra gpt-6.1-sol"
API_PORT=4141                 # copilot-api
NORM_PORT=4142                # normalizer
API_LABEL="com.copilot-api"
NORM_LABEL="com.copilot-api-normalize"
MODE_FILE="$HOME/.copilot-api/watchdog-mode"
GEMINI_FILE="$HOME/.copilot-api/gemini-model"
LOG_MAX=200000                # bytes; trimmed to the last half when exceeded

stamp() { date '+%Y-%m-%d %H:%M:%S'; }
log()   { printf '%s %s\n' "$(stamp)" "$*" >> "$LOG"; }

# Socket liveness only — says the port is bound, NOT that requests work.
alive() { curl -fsS -m 5 "http://localhost:$1/v1/models" >/dev/null 2>&1; }

# End-to-end Claude health: use a dash-form id so rewriting is exercised too.
works_claude() {
  local out m
  # Haiku 4.5 retired in Copilot on 2026-12-14 (annual plans keep it), so probe
  # 5.5 first and fall back; either one answering means the chain is healthy.
  for m in claude-haiku-5-5 claude-haiku-4-5; do
    out="$(curl -sS -m 25 "http://localhost:$NORM_PORT/v1/messages" \
      -H 'content-type: application/json' -H 'x-api-key: dummy' \
      -H 'anthropic-version: 2023-06-01' \
      -d "{\"model\":\"$m\",\"max_tokens\":1,\"messages\":[{\"role\":\"user\",\"content\":\"ping\"}]}" \
      2>/dev/null)" || continue
    case "$out" in
      *'"type":"message"'*) return 0 ;;
      # The chain works; the account just has no Claude models (org policy).
      # Restarting or re-authorizing cannot fix that, so don't.
      *copilot_no_claude_models*) log "Copilot account has no Claude models enabled (org policy); proxy is healthy"; return 0 ;;
    esac
  done
  return 1
}

# End-to-end Codex health: Responses is forwarded straight to Copilot by the
# normalizer, exactly like Codex Desktop and CLI.
works_codex_model() {
  local model="$1" out
  out="$(curl -fsS -m 25 "http://localhost:$NORM_PORT/v1/responses" \
    -H 'content-type: application/json' \
    -d "{\"model\":\"$model\",\"input\":\"reply with exactly one word: pong\",\"stream\":false}" \
    2>/dev/null)" || return 1
  case "$out" in *'"status":"completed"'*|*'"output"'*) return 0 ;; *) return 1 ;; esac
}

# Throttled (hourly) log line + notification: the configured Codex model fails
# while another model works through the same chain.
codex_model_unavailable() {  # $1 = configured model, $2 = model that works
  local now last=0
  now="$(date +%s)"
  [ -f "$MODEL_STAMP" ] && last="$(cat "$MODEL_STAMP" 2>/dev/null || echo 0)"
  [ $((now - last)) -ge "$NOTIFY_THROTTLE" ] || return 0
  log "Codex model $1 fails but $2 works: the proxy is healthy and $1 is not served to this Copilot account (retired or blocked by policy); no restart. Re-run the installer with --codex-model to switch (e.g. gpt-6.1-sol)."
  osascript -e "display notification \"Codex model $1 is no longer served by Copilot. Re-run the installer to pick another model.\" with title \"copilot-api: Codex model unavailable\"" >/dev/null 2>&1 || true
  printf '%s' "$now" > "$MODEL_STAMP"
}

works_codex() {
  local model="gpt-6-astra" alt
  [ ! -f "$HOME/.copilot-api/codex-model" ] || model="$(cat "$HOME/.copilot-api/codex-model")"
  works_codex_model "$model" && return 0
  # One alternative probe (only on failure) keeps a retired or blocked pinned
  # model from looking like a dead chain, which used to kickstart both daemons
  # every 90s and send a false "token expired" notification (B2).
  for alt in $CODEX_HEALTH_FALLBACKS; do
    [ "$alt" != "$model" ] || continue
    works_codex_model "$alt" || return 1
    codex_model_unavailable "$model" "$alt"
    return 0
  done
  return 1
}

# End-to-end Gemini health (Antigravity): generateContent through the
# normalizer's Gemini API surface. An account that serves no Gemini model at
# all is healthy as far as restarts go, like the no-Claude case.
works_gemini() {
  local model="gemini-4-neon" listed ids out pref
  [ ! -f "$GEMINI_FILE" ] || model="$(cat "$GEMINI_FILE" 2>/dev/null || echo gemini-4-neon)"
  listed="$(curl -fsS -m 10 "http://localhost:$NORM_PORT/v1beta/models" 2>/dev/null)" || return 1
  case "$listed" in
    *'"models/gemini-'*) ;;
    *) log "Copilot account serves no Gemini models; proxy is healthy"; return 0 ;;
  esac
  # A retired pinned model falls back to the preferred served Gemini model
  # (gemini-4-neon, else gemini-helium, else the first one listed).
  case "$listed" in
    *"\"models/$model\""*) ;;
    *) ids="$(printf '%s' "$listed" | grep -o '"models/gemini-[^"]*"' | tr -d '"' | sed 's#^models/##')"
       model="$(printf '%s' "$ids" | head -1)"
       for pref in gemini-helium gemini-4-neon; do
         case "
$ids
" in *"
$pref
"*) model="$pref" ;; esac
       done ;;
  esac
  out="$(curl -fsS -m 40 "http://localhost:$NORM_PORT/v1beta/models/$model:generateContent" \
    -H 'content-type: application/json' \
    -d '{"contents":[{"role":"user","parts":[{"text":"reply with exactly one word: pong"}]}]}' \
    2>/dev/null)" || return 1
  case "$out" in *'"candidates"'*) return 0 ;; *) return 1 ;; esac
}

# The mode file picks the Claude/Codex probes ("gemini" = none of them). A
# Gemini install on top of an existing claude/codex/combined one leaves that
# mode alone and only adds $GEMINI_FILE, so no coverage is ever dropped, and a
# later Claude/Codex install keeps the Gemini probe because it never touches
# that file.
works() {
  local mode="claude" failed=0
  [ -f "$MODE_FILE" ] && mode="$(cat "$MODE_FILE" 2>/dev/null || echo claude)"
  case "$mode" in
    codex) works_codex || failed=1 ;;
    combined)
      works_claude || { log "Claude Messages probe failed"; failed=1; }
      works_codex || { log "Codex Responses probe failed"; failed=1; } ;;
    gemini) works_gemini || { log "Gemini probe failed"; failed=1; } ;;
    *) works_claude || failed=1 ;;
  esac
  if [ "$mode" != "gemini" ] && [ -f "$GEMINI_FILE" ]; then
    works_gemini || { log "Gemini probe failed"; failed=1; }
  fi
  return "$failed"
}

# Is the machine actually online? Without this, a closed lid / dropped VPN is
# indistinguishable from an expired token, and we cry wolf.
net_ok() { curl -fsS -m 8 -o /dev/null https://api.github.com/ >/dev/null 2>&1; }

kick() { launchctl kickstart -k "gui/$UID_N/$1" >/dev/null 2>&1; }

# copilot-api needs 15-25s to serve again after a kickstart. Judging earlier
# misreads a slow-but-fine restart as a dead token.
works_retry() {  # ~25s across 5 tries (3+4+5+6+7)
  local w
  for w in 3 4 5 6 7; do
    works && return 0
    sleep "$w"
  done
  works
}

trim_log() {
  [ -f "$LOG" ] || return 0
  local size; size="$(wc -c < "$LOG" 2>/dev/null || echo 0)"
  [ "$size" -gt "$LOG_MAX" ] || return 0
  tail -c $((LOG_MAX / 2)) "$LOG" > "$LOG.tmp" 2>/dev/null && mv "$LOG.tmp" "$LOG"
}

notify_reauth() {
  local now last=0
  now="$(date +%s)"
  [ -f "$NOTIFY_STAMP" ] && last="$(cat "$NOTIFY_STAMP" 2>/dev/null || echo 0)"
  if [ $((now - last)) -ge "$NOTIFY_THROTTLE" ]; then
    osascript -e 'display notification "Run: copilot-api auth (token expired)" with title "copilot-api needs re-auth"' >/dev/null 2>&1 || true
    printf '%s' "$now" > "$NOTIFY_STAMP"
  fi
}

trim_log

# Healthy: nothing to do. This is the overwhelmingly common path, and it costs
# one 1-token completion.
if works; then
  rm -f "$NOTIFY_STAMP" 2>/dev/null || true
  exit 0
fi

# Offline: not our problem to fix, and restarting into a dead network only
# burns launchd backoff. Say nothing, touch nothing — it heals on reconnect
# (the normalizer re-fetches the model list on any request older than 30s).
if ! net_ok; then
  log "chain unhealthy but the machine is offline — waiting for the network, no action"
  exit 0
fi

# Online but broken -> restart whichever side isn't even holding its socket;
# if both are bound, the wedge is internal, so rebuild both.
if ! alive "$API_PORT"; then
  log ":$API_PORT ($API_LABEL) socket down -> kickstart -k"
  kick "$API_LABEL"
elif ! alive "$NORM_PORT"; then
  log ":$NORM_PORT ($NORM_LABEL) socket down -> kickstart -k"
  kick "$NORM_LABEL"
else
  log "both ports answer but completions fail -> kickstart -k both"
  kick "$API_LABEL"; kick "$NORM_LABEL"
fi

# Only now, after restarts have had real time to finish, do we decide.
if works_retry; then
  log "recovered: end-to-end completion succeeds again"
  rm -f "$NOTIFY_STAMP" 2>/dev/null || true
  exit 0
fi

# Still broken with a working network and a fresh process: authentication is the
# remaining explanation, and no restart can fix that. The one human-needed case.
if net_ok; then
  log "still failing after restart, network is up — GitHub token likely expired; run 'copilot-api auth'"
  notify_reauth
else
  log "still failing, but the network dropped again mid-check — treating as offline, no action"
fi

exit 0
WATCHDOG_EOF
  chmod +x "$WATCHDOG"
  ok "watchdog written to $WATCHDOG"
}

# ----- helpers -------------------------------------------------------------
need_macos() {
  [ "$(uname -s)" = "Darwin" ] || die "This installer targets macOS. See the README for manual Linux steps."
}

find_node() {
  local n
  n="$(command -v node 2>/dev/null)" || true
  [ -n "$n" ] && { printf '%s' "$n"; return 0; }
  for c in /opt/homebrew/bin/node /usr/local/bin/node; do
    [ -x "$c" ] && { printf '%s' "$c"; return 0; }
  done
  return 1
}

ensure_node() {
  local n
  if ! n="$(find_node)"; then
    die "Node.js not found. Install it first (e.g. 'brew install node'), then re-run."
  fi
  NODE_BIN="$n"
  NODE_DIR="$(dirname "$n")"
  ok "node: $NODE_BIN ($("$NODE_BIN" -v 2>/dev/null))"
}

ensure_copilot_api() {
  if command -v copilot-api >/dev/null 2>&1; then
    COPILOT_API_BIN="$(command -v copilot-api)"
    ok "copilot-api already installed: $COPILOT_API_BIN"
  else
    step "Installing copilot-api (this can take a minute)"
    command -v npm >/dev/null 2>&1 || die "npm not found. Install Node.js (which bundles npm) and re-run."
    npm i -g copilot-api@latest >/dev/null 2>&1 || npm i -g copilot-api@latest || die "npm install failed."
    COPILOT_API_BIN="$(command -v copilot-api)" || die "copilot-api still not on PATH after install."
    ok "installed copilot-api: $COPILOT_API_BIN"
  fi
  patch_copilot_api
  patch_token_refresh
}

# copilot-api collapses Claude extended-thinking blocks to plain text and drops
# the thinking/reasoning_effort knobs, so opus "thinks" only superficially. We
# patch its translator to forward reasoning_effort and surface reasoning_text as
# Anthropic thinking blocks. Idempotent; re-applies after every reinstall.
patch_copilot_api() {
  local m; m="$(npm root -g 2>/dev/null)/copilot-api/dist/main.js"
  if [ ! -f "$m" ]; then
    warn "extended-thinking compatibility NOT verified: copilot-api bundle not found"
    return 0
  fi
  if "${NODE_BIN:-node}" - "$m" <<'THINKING_PATCH_EOF'
const f = process.argv[2], fs = require("fs");
const original = fs.readFileSync(f, "utf8");
let s = original;
const patches = [
  ["tool_choice: translateAnthropicToolChoiceToOpenAI(payload.tool_choice)\n\t};",
   "tool_choice: translateAnthropicToolChoiceToOpenAI(payload.tool_choice),\n\t\treasoning_effort: payload.thinking?.type===\"enabled\"?\"high\":void 0\n\t};"],
  ["content: [...allTextBlocks, ...allToolUseBlocks],",
   "content: [...(response.choices[0]?.message?.reasoning_text?[{type:\"thinking\",thinking:response.choices[0].message.reasoning_text,signature:\"\"}]:[]), ...allTextBlocks, ...allToolUseBlocks],"],
];
// Validate BOTH replacements before writing; repair a partially applied patch.
for (const [before, after] of patches) {
  const oldCount = s.split(before).length - 1;
  const newCount = s.split(after).length - 1;
  if (oldCount === 0 && newCount === 1) continue;
  if (oldCount !== 1 || newCount !== 0) {
    console.error("Upstream bundle does not match the supported thinking patch; no changes written.");
    process.exit(1);
  }
  s = s.replace(before, after);
}
if (s !== original) {
  const tmp = f + ".cck-tmp." + process.pid;
  try {
    fs.writeFileSync(tmp, s, { mode: fs.statSync(f).mode });
    fs.renameSync(tmp, f);
  } catch (e) {
    try { fs.unlinkSync(tmp); } catch {}
    console.error(`could not write ${f}: ${e.code || e.message} (try re-running with write access to the npm global dir)`);
    process.exit(2);
  }
}
console.log(s === original ? "extended-thinking patch already verified" : "extended-thinking patch applied and verified");
THINKING_PATCH_EOF
  then
    ok "copilot-api extended-thinking patch verified"
  else
    warn "extended-thinking compatibility NOT verified; unsupported upstream bundle or write failure (see above)"
  fi
}

# copilot-api refreshes its Copilot token every ~25 min. Upstream's catch block
# re-throws inside an async setInterval callback — an unhandled rejection, which
# Node 24 turns into process exit. If the network happens to be down at that
# moment (VPN drop, closed lid) the daemon dies, launchd restarts it into the
# same dead network, and it dies again: a crash loop that looks exactly like an
# expired token, so the old watchdog told people to re-auth and they ended up
# re-running this installer for a problem it never fixed. Replace the re-throw
# with capped exponential backoff: a transient outage costs a retry, not the
# process. Idempotent; re-applies after every reinstall.
patch_token_refresh() {
  local m; m="$(npm root -g 2>/dev/null)/copilot-api/dist/main.js"
  if [ ! -f "$m" ]; then
    warn "token-refresh crash fix NOT verified: copilot-api bundle not found"
    return 0
  fi
  # Script goes in on stdin (no temp file, so no mktemp portability issues and
  # no way to end up running node with an empty script path).
  if "${NODE_BIN:-node}" - "$m" <<'REFRESH_PATCH_EOF'
const f = process.argv[2], fs = require("fs");
let s = fs.readFileSync(f, "utf8");
if (s.includes("__cck_refresh_retry")) { console.log("token-refresh patch already verified"); process.exit(0); }
const re = /consola\.error\("Failed to refresh Copilot token:", error\);\s*throw error;/;
const hits = s.match(new RegExp(re.source, "g")) || [];
if (hits.length !== 1) {
  console.error("Upstream bundle does not match the supported token-refresh patch; no changes written.");
  process.exit(1);
}
s = s.replace(re, [
  'consola.error("Failed to refresh Copilot token (__cck_refresh_retry):", error);',
  'globalThis.__cck_refresh_retry = (globalThis.__cck_refresh_retry || 0) + 1;',
  'const __d = Math.min(300, 5 * Math.pow(2, Math.min(globalThis.__cck_refresh_retry - 1, 6))) * 1e3;',
  'setTimeout(async () => { try { const r = await getCopilotToken(); state.copilotToken = r.token; ',
  'globalThis.__cck_refresh_retry = 0; consola.info("Copilot token recovered after retry"); } ',
  'catch (e) { consola.error("Copilot token retry failed:", e); } }, __d).unref?.();'
].join(""));
const tmp = f + ".cck-tmp." + process.pid;
try {
  fs.writeFileSync(tmp, s, { mode: fs.statSync(f).mode });
  fs.renameSync(tmp, f);
} catch (e) {
  try { fs.unlinkSync(tmp); } catch {}
  console.error(`could not write ${f}: ${e.code || e.message} (try re-running with write access to the npm global dir)`);
  process.exit(2);
}
console.log("token-refresh patch applied and verified");
REFRESH_PATCH_EOF
  then
    ok "copilot-api token-refresh patch verified (backoff, no crash)"
  else
    warn "token-refresh crash fix NOT verified; unsupported upstream bundle or write failure (see above)"
  fi
}

write_plist() {  # $1=path $2=label $3..=program args
  local path="$1" label="$2"; shift 2
  local args="" a
  for a in "$@"; do args+="    <string>${a}</string>"$'\n'; done
  mkdir -p "$LA_DIR"
  cat > "$path" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>${label}</string>
  <key>ProgramArguments</key>
  <array>
${args}  </array>
  <key>EnvironmentVariables</key>
  <dict>
    <key>PATH</key>
    <string>${NODE_DIR}:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin</string>
    <key>HOST</key>
    <string>${BIND_HOST}</string>
  </dict>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <true/>
  <key>StandardOutPath</key>
  <string>/tmp/${label}.log</string>
  <key>StandardErrorPath</key>
  <string>/tmp/${label}.err</string>
</dict>
</plist>
EOF
}

# The watchdog is a PERIODIC job, not a resident daemon: StartInterval + RunAtLoad
# and deliberately NO KeepAlive (write_plist hardcodes KeepAlive, which would make
# it run forever instead of every WATCHDOG_INTERVAL seconds). After sleep/wake,
# launchd runs a missed interval promptly, so "just woke up" is covered too.
write_watchdog_plist() {
  mkdir -p "$LA_DIR"
  cat > "$WATCHDOG_PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>com.copilot-api-watchdog</string>
  <key>ProgramArguments</key>
  <array>
    <string>/bin/bash</string>
    <string>${WATCHDOG}</string>
  </array>
  <key>EnvironmentVariables</key>
  <dict>
    <key>PATH</key>
    <string>${NODE_DIR}:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin</string>
  </dict>
  <key>StartInterval</key>
  <integer>${WATCHDOG_INTERVAL}</integer>
  <key>RunAtLoad</key>
  <true/>
  <key>StandardOutPath</key>
  <string>/tmp/com.copilot-api-watchdog.out</string>
  <key>StandardErrorPath</key>
  <string>/tmp/com.copilot-api-watchdog.err</string>
</dict>
</plist>
EOF
}

plist_binds_loopback() {  # $1=plist; true if its env pins HOST to BIND_HOST
  [ -f "$1" ] && tr -d ' \t\n' < "$1" | grep -qF "<key>HOST</key><string>${BIND_HOST}</string>"
}

load_service() {  # $1=plist $2=label
  launchctl unload "$1" >/dev/null 2>&1 || true
  launchctl load "$1" || warn "launchctl load reported an issue for $2 (may already be loaded)"
}

wait_for_port() {  # $1=port $2=tries
  local port="$1" tries="${2:-20}" i=0
  while [ "$i" -lt "$tries" ]; do
    if curl -fsS -m 2 "http://localhost:${port}/v1/models" >/dev/null 2>&1; then return 0; fi
    i=$((i+1)); sleep 1
  done
  return 1
}

is_authed() {  # daemon up AND /v1/models returns a model list (not 401)
  local out
  out="$(curl -fsS -m 3 "http://localhost:${API_PORT}/v1/models" 2>/dev/null)" || return 1
  case "$out" in *'"id"'*) return 0 ;; *) return 1 ;; esac
}

# A freshly (re)started copilot-api binds its port well before it has fetched the
# model catalog — 15-25s can pass between the two. Asking is_authed once inside
# that window says "not authorized" about a machine that is perfectly authorized,
# which sends an already-working install into the device-code flow and then out
# through `exit 1`. Give the daemon room to finish before drawing a conclusion.
is_authed_retry() {  # ~30s across 6 tries (2+3+4+6+7+8)
  local w
  for w in 2 3 4 6 7 8; do
    is_authed && return 0
    sleep "$w"
  done
  is_authed
}

# Distinguishes "no network" from "no token" — without it, an offline machine is
# told to re-authorize, which cannot possibly help.
net_ok() { curl -fsS -m 8 -o /dev/null https://api.github.com/ >/dev/null 2>&1; }

service_loaded() {  # $1=label ; true if launchd knows this service (no pipe -> no SIGPIPE/pipefail trap)
  launchctl list "$1" >/dev/null 2>&1
}

merge_settings() {
  "$NODE_BIN" - "$SETTINGS" <<'NODE_EOF'
const fs = require("fs");
const path = process.argv[2];
fs.mkdirSync(require("path").dirname(path), { recursive: true });
let d = {};
if (fs.existsSync(path)) {
  fs.copyFileSync(path, path + ".bak");
  try { d = JSON.parse(fs.readFileSync(path, "utf8")); } catch { d = {}; }
}
d.env = d.env || {};
Object.assign(d.env, {
  ANTHROPIC_BASE_URL: "http://localhost:4142",
  ANTHROPIC_AUTH_TOKEN: "dummy",
  // NOTE: we deliberately do NOT pin ANTHROPIC_MODEL. Pinning it locks the
  // in-app model/effort picker in Claude Code & Claude Desktop ("model is set
  // by ANTHROPIC_MODEL"), so you can't change effort. The normalizer maps
  // whatever model id the app sends, so pinning is unnecessary.
  // Defaults keep /model usable; an explicit saved model selection wins.
  // The sonnet/haiku aliases are pinned to the newest Claude ids Copilot
  // serves; the normalizer falls back to the newest served id of the same
  // family if a seat doesn't have them yet (instead of a 400).
  ANTHROPIC_DEFAULT_OPUS_MODEL: "claude-opus-5-6",
  ANTHROPIC_DEFAULT_SONNET_MODEL: "claude-sonnet-5-6",
  ANTHROPIC_DEFAULT_HAIKU_MODEL: "claude-haiku-5-5",
  ANTHROPIC_DEFAULT_MODEL: "opus",
  // Deprecated name for the haiku slot; kept for older Claude Code builds.
  ANTHROPIC_SMALL_FAST_MODEL: "claude-haiku-5-5",
  CLAUDE_CODE_DISABLE_LEGACY_MODEL_REMAP: "1",
  CLAUDE_CODE_DISABLE_EXPERIMENTAL_BETAS: "1",
  DISABLE_PROMPT_CACHING: "1",
  CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC: "1",
});
// If an older install pinned the main model, remove it so the picker unlocks.
delete d.env.ANTHROPIC_MODEL;
fs.writeFileSync(path, JSON.stringify(d, null, 2));
console.log("  merged env into " + path + (fs.existsSync(path + ".bak") ? " (backup: " + path + ".bak)" : ""));
NODE_EOF
}

NO_CLAUDE_HINT="This Copilot account has no Claude models enabled; ask your org admin to enable them in Copilot policy."
claude_models_available() {  # 0 = Claude ids listed, 1 = list has none, 2 = unknown
  local out node
  node="${NODE_BIN:-$(find_node)}" || return 2
  out="$(curl -fsS -m 10 "http://127.0.0.1:${API_PORT}/v1/models" 2>/dev/null)" || return 2
  printf '%s' "$out" | "$node" -e '
    let s=""; process.stdin.on("data", c => s+=c); process.stdin.on("end", () => {
      let ids; try { ids=(JSON.parse(s).data||[]).map(m => m && m.id).filter(i => typeof i === "string"); } catch { process.exit(2); }
      if (!ids.length) process.exit(2);
      process.exit(ids.some(i => /^claude-/.test(i)) ? 0 : 1);
    });'
}

smoke_opus() {  # $1 = dash-form Opus id; exact (x-cck-exact-model: no fallback to another Opus)
  local out node
  node="${NODE_BIN:-$(find_node)}" || return 1
  out="$(curl -fsS -m 30 "http://localhost:${NORM_PORT}/v1/messages" \
    -H 'content-type: application/json' -H 'x-api-key: dummy' -H 'anthropic-version: 2023-06-01' \
    -H 'x-cck-exact-model: 1' \
    -d "{\"model\":\"$1\",\"stream\":false,\"max_tokens\":1024,\"messages\":[{\"role\":\"user\",\"content\":\"ping\"}]}" 2>/dev/null)" || return 1
  printf '%s' "$out" | "$node" -e '
    let s=""; process.stdin.on("data", c => s+=c); process.stdin.on("end", () => {
      try { const j=JSON.parse(s); process.exit(j.type === "message" && !j.error &&
        Array.isArray(j.content) && j.content.some(c => c.type === "text" && c.text?.trim()) ? 0 : 1); }
      catch { process.exit(1); }
    });'
}
# Opus 5.6 first (Claude Code default since this version), then Opus 5.5 for
# accounts that don't serve 5.6 yet: Business/Enterprise seats where the admin
# hasn't enabled the Opus 5.6 policy (off by default without ZDR), or while the
# gradual rollout hasn't reached them. Each probe is exact, so a pass names the
# Opus that really answered. Sets SMOKE_OPUS to that model's display name.
SMOKE_OPUS=""
smoke_test() {
  SMOKE_OPUS=""
  if smoke_opus claude-opus-5-6; then SMOKE_OPUS="Opus 5.6"; return 0; fi
  if smoke_opus claude-opus-5-5; then SMOKE_OPUS="Opus 5.5"; return 0; fi
  return 1
}

CODEX_PROFILE="$CODEX_DIR/copilot.config.toml"
write_codex_profile() {
  mkdir -p "$CODEX_DIR"
  [ -f "$CODEX_PROFILE" ] && cp "$CODEX_PROFILE" "$CODEX_PROFILE.bak"
  cat > "$CODEX_PROFILE" <<EOF
# Written by copilot-claude-kit (bash install.sh --with-codex).
# A self-contained Codex profile — use it with:   codex --profile copilot
# It routes Codex through the local proxy to GitHub Copilot's Responses API,
# which is how GPT-6.x and GPT-5.x models are served. Edit 'model' to taste;
# the picker lists the models that passed a live probe at install time.
model = "$CODEX_DESKTOP_MODEL"
model_provider = "copilot"
model_catalog_json = "$CODEX_PROFILE_CATALOG"
approval_policy = "on-request"
approvals_reviewer = "user"
sandbox_mode = "workspace-write"

[model_providers.copilot]
name = "GitHub Copilot (local proxy)"
base_url = "http://localhost:${NORM_PORT}/v1"
wire_api = "responses"
EOF
  ok "wrote Codex profile: $CODEX_PROFILE"
}

read_codex_model() {
  local node
  node="${NODE_BIN:-$(find_node)}" || return 1
  "$node" -e 'const fs=require("fs"); const s=fs.readFileSync(process.argv[1],"utf8").split(/^\s*\[/m)[0]; const m=s.match(/^model\s*=\s*"([^"\n]+)"/m); if (!m) process.exit(1); console.log(m[1]);' "$1"
}

codex_smoke_test() {  # POST /v1/responses through the normalizer; expect a completed response
  local model="${1:-$CODEX_DESKTOP_MODEL}" out node
  node="${NODE_BIN:-$(find_node)}" || return 1
  out="$(curl -fsS -m 40 "http://localhost:${NORM_PORT}/v1/responses" \
    -H 'content-type: application/json' \
    -d "{\"model\":\"${model}\",\"input\":\"reply with exactly one word: pong\",\"stream\":false}" 2>/dev/null)" || return 1
  printf '%s' "$out" | "$node" -e '
    let s=""; process.stdin.on("data", c => s+=c); process.stdin.on("end", () => {
      try { const j=JSON.parse(s); process.exit(j.status === "completed" && !j.error &&
        Array.isArray(j.output) && j.output.some(o => o.type === "message" &&
        o.content?.some(c => c.type === "output_text" && c.text?.trim())) ? 0 : 1); }
      catch { process.exit(1); }
    });'
}

# Probe known Codex-capable models with real completions, not cached /models.
# The explicit/default selection must succeed; alternatives never silently replace it.
select_codex_models() {
  local model
  codex_smoke_test "$CODEX_DESKTOP_MODEL" || die "$CODEX_DESKTOP_MODEL failed its Responses check; Codex config was not changed. Check connectivity/account access, or use --codex-model gpt-5.6-sol."
  CODEX_VERIFIED_MODELS=("$CODEX_DESKTOP_MODEL")
  for model in "${CODEX_MODEL_CHOICES[@]}"; do
    [ "$model" != "$CODEX_DESKTOP_MODEL" ] || continue
    if codex_smoke_test "$model"; then
      CODEX_VERIFIED_MODELS+=("$model")
      ok "Available in Codex picker: $model"
    else
      warn "$model did not complete its probe; omitted from picker"
    fi
  done
}

backup_codex_file() {
  local path="$1" stamp backup n=1
  [ -f "$path" ] || return 0
  stamp="$(date '+%Y%m%d-%H%M%S')"
  backup="${path}.bak.${stamp}.$$"
  while [ -e "$backup" ]; do
    backup="${path}.bak.${stamp}.$$.$n"
    n=$((n+1))
  done
  cp "$path" "$backup" || return 1
  ok "backup: $backup"
}

prepare_codex_catalog_backup() {
  mkdir -p "$CODEX_DIR"
  if [ ! -e "$CODEX_CATALOG_BACKUP" ] && [ ! -e "$CODEX_CATALOG_CREATED_MARKER" ]; then
    if [ -f "$CODEX_CATALOG" ]; then
      cp "$CODEX_CATALOG" "$CODEX_CATALOG_BACKUP" || die "couldn't back up $CODEX_CATALOG"
      ok "preserved existing model catalog: $CODEX_CATALOG_BACKUP"
    else
      : > "$CODEX_CATALOG_CREATED_MARKER"
    fi
  fi
}

write_codex_catalog() {
  prepare_codex_catalog_backup
  build_codex_catalog "$CODEX_CATALOG"
}

build_codex_catalog() {  # $1 = destination catalog path
  local dest="$1" tmp="${1}.tmp.$$"
  mkdir -p "$(dirname "$dest")"
  cat > "$tmp" <<'CATALOG_EOF'
{
  "models": [
    {
      "slug": "gpt-5.6-sol",
      "display_name": "GPT-5.6 Sol (Copilot)",
      "description": "GitHub Copilot through the local Responses proxy.",
      "default_reasoning_level": "high",
      "supported_reasoning_levels": [
        { "effort": "low", "description": "Fast" },
        { "effort": "medium", "description": "Balanced" },
        { "effort": "high", "description": "Deep reasoning" },
        { "effort": "xhigh", "description": "Extra deep reasoning" },
        { "effort": "max", "description": "Maximum reasoning" }
      ],
      "shell_type": "shell_command",
      "visibility": "list",
      "supported_in_api": true,
      "priority": 1,
      "context_window": 272000,
      "base_instructions": "You are Codex, a coding agent. Work carefully, use tools when needed, and complete the user's request.",
      "support_verbosity": true,
      "default_verbosity": "low",
      "truncation_policy": { "mode": "tokens", "limit": 10000 },
      "experimental_supported_tools": [],
      "supports_parallel_tool_calls": true,
      "supports_reasoning_summary_parameter": true,
      "default_reasoning_summary": "none",
      "apply_patch_tool_type": "freeform",
      "web_search_tool_type": "text_and_image",
      "input_modalities": ["text", "image"]
    }
  ]
}
CATALOG_EOF
  local node
  node="${NODE_BIN:-$(find_node)}" || die "Node.js required for model catalog"
  "$node" - "$tmp" "${CODEX_VERIFIED_MODELS[@]}" <<'CATALOG_MODELS_EOF'
const fs = require("fs");
const [path, ...ids] = process.argv.slice(2);
if (!ids.length) throw new Error("No verified Codex models");
const catalog = JSON.parse(fs.readFileSync(path, "utf8"));
const template = catalog.models[0];
const names = {
  "gpt-6.3-astra": "GPT-6.3 Astra", "gpt-6.2-astra": "GPT-6.2 Astra", "gpt-6.2-sol": "GPT-6.2 Sol", "gpt-6.1-sol": "GPT-6.1 Sol", "gpt-6.1-terra": "GPT-6.1 Terra", "gpt-6-astra": "GPT-6 Astra", "gpt-6-sol": "GPT-6 Sol",
  "gpt-6-luna": "GPT-6 Luna", "gpt-5.6-sol": "GPT-5.6 Sol", "gpt-5.6-sol-fast": "GPT-5.6 Sol Fast",
  "gpt-5.6-terra": "GPT-5.6 Terra", "gpt-5.6-luna": "GPT-5.6 Luna",
  "gpt-5.5": "GPT-5.5", "gpt-5.4": "GPT-5.4", "gpt-5.3-codex": "GPT-5.3-Codex",
};
// GPT-6.x and GPT-5.6 accept low..max; GPT-5.5 and older stop at xhigh.
const noMax = new Set(["gpt-5.5", "gpt-5.4", "gpt-5.3-codex"]);
const levelsFor = (slug) => template.supported_reasoning_levels
  .filter((l) => !(noMax.has(slug) && l.effort === "max"));
// Keep the existing conservative proxy context budget. OpenAI's direct API
// context window is not evidence of the window available on a Copilot seat.
catalog.models = ids.map((slug, i) => ({ ...template, slug,
  display_name: `${names[slug] || slug} (Copilot)`, priority: i + 1,
  supported_reasoning_levels: levelsFor(slug) }));
fs.writeFileSync(path, JSON.stringify(catalog, null, 2) + "\n");
CATALOG_MODELS_EOF
  [ "$?" -eq 0 ] || { rm -f "$tmp"; die "couldn't build model catalog"; }
  mv "$tmp" "$dest" || die "couldn't write $dest"
  ok "wrote Codex model catalog: $dest"
}

merge_codex_desktop_config() {
  local node
  node="${NODE_BIN:-$(find_node)}" || die "Node.js is required to merge Codex config safely"
  mkdir -p "$CODEX_DIR"
  if [ ! -f "$CODEX_CONFIG" ] && [ ! -e "$CODEX_CONFIG_CREATED_MARKER" ]; then
    : > "$CODEX_CONFIG_CREATED_MARKER"
  fi
  backup_codex_file "$CODEX_CONFIG" || die "couldn't back up $CODEX_CONFIG"

  "$node" - "$CODEX_CONFIG" "$CODEX_CATALOG" "$CODEX_DESKTOP_MODEL" "$NORM_PORT" \
    "$CODEX_ROOT_BEGIN" "$CODEX_ROOT_END" "$CODEX_PROVIDER_BEGIN" "$CODEX_PROVIDER_END" <<'NODE_EOF'
const fs = require("fs");
const [
  configPath, catalogPath, model, port,
  rootBegin, rootEnd, providerBegin, providerEnd,
] = process.argv.slice(2);
const disabled = "# CCK-DISABLED ";

let lines = fs.existsSync(configPath)
  ? fs.readFileSync(configPath, "utf8").replace(/\r\n/g, "\n").split("\n")
  : [];

function stripManaged(input, begin, end) {
  const out = [];
  let skipping = false;
  for (const line of input) {
    if (!skipping && line === begin) { skipping = true; continue; }
    if (skipping && line === end) { skipping = false; continue; }
    if (!skipping) out.push(line);
  }
  return out;
}

// Make re-runs idempotent: first return the previous managed edit to its
// original shape, then apply the current values.
lines = stripManaged(lines, rootBegin, rootEnd);
lines = stripManaged(lines, providerBegin, providerEnd);
lines = lines.map((line) => line.startsWith(disabled) ? line.slice(disabled.length) : line);

// Preserve, but temporarily disable, only the root keys Codex Desktop needs.
let firstTable = lines.findIndex((line) => /^\s*\[/.test(line));
if (firstTable < 0) firstTable = lines.length;
const rootKey = /^\s*(model|model_provider|model_catalog_json|model_reasoning_effort|approval_policy|approvals_reviewer|sandbox_mode)\s*=/;
for (let i = 0; i < firstTable; i++) {
  if (rootKey.test(lines[i])) lines[i] = disabled + lines[i];
}

// Preserve an existing copilot provider table verbatim. The managed provider is
// appended at the end; restore simply removes ours and uncomments theirs.
let inCopilotProvider = false;
let inApprovalPolicy = false;
for (let i = 0; i < lines.length; i++) {
  const line = lines[i];
  if (/^\s*\[/.test(line)) {
    inApprovalPolicy = /^\s*\[\s*approval_policy(?:\s*\]|\.)/.test(line);
    inCopilotProvider =
      /^\s*\[\s*model_providers\.(?:copilot|"copilot"|'copilot')(?:\s*\]|\.)/.test(line);
  }
  if (inCopilotProvider || inApprovalPolicy) lines[i] = disabled + line;
}

firstTable = lines.findIndex((line) => /^\s*\[/.test(line));
if (firstTable < 0) firstTable = lines.length;
const rootBlock = [
  rootBegin,
  `model = ${JSON.stringify(model)}`,
  'model_provider = "copilot"',
  `model_catalog_json = ${JSON.stringify(catalogPath)}`,
  'model_reasoning_effort = "high"',
  'approval_policy = "on-request"',
  'approvals_reviewer = "user"',
  'sandbox_mode = "workspace-write"',
  "",
  rootEnd,
];
lines.splice(firstTable, 0, ...rootBlock);

lines.push(
  providerBegin,
  "[model_providers.copilot]",
  'name = "GitHub Copilot (local proxy)"',
  `base_url = "http://127.0.0.1:${port}/v1"`,
  'wire_api = "responses"',
  "",
  providerEnd
);

const tmp = configPath + ".tmp." + process.pid;
fs.writeFileSync(tmp, lines.join("\n"));
fs.renameSync(tmp, configPath);
NODE_EOF
  [ "$?" -eq 0 ] || die "couldn't merge Codex config"
  ok "merged Codex Desktop config: $CODEX_CONFIG"
}

restore_codex_desktop_config() {
  local node changed=0
  node="$(find_node)" || die "Node.js is required to restore Codex config safely"

  if [ -f "$CODEX_CONFIG" ] && grep -qF "$CODEX_ROOT_BEGIN" "$CODEX_CONFIG" 2>/dev/null; then
    backup_codex_file "$CODEX_CONFIG" || die "couldn't back up $CODEX_CONFIG"
    "$node" - "$CODEX_CONFIG" "$CODEX_ROOT_BEGIN" "$CODEX_ROOT_END" \
      "$CODEX_PROVIDER_BEGIN" "$CODEX_PROVIDER_END" <<'NODE_EOF'
const fs = require("fs");
const [configPath, rootBegin, rootEnd, providerBegin, providerEnd] = process.argv.slice(2);
const disabled = "# CCK-DISABLED ";
let lines = fs.readFileSync(configPath, "utf8").replace(/\r\n/g, "\n").split("\n");
function stripManaged(input, begin, end) {
  const out = [];
  let skipping = false;
  for (const line of input) {
    if (!skipping && line === begin) { skipping = true; continue; }
    if (skipping && line === end) { skipping = false; continue; }
    if (!skipping) out.push(line);
  }
  return out;
}
lines = stripManaged(lines, rootBegin, rootEnd);
lines = stripManaged(lines, providerBegin, providerEnd);
lines = lines.map((line) => line.startsWith(disabled) ? line.slice(disabled.length) : line);
let text = lines.join("\n");
const tmp = configPath + ".tmp." + process.pid;
fs.writeFileSync(tmp, text);
fs.renameSync(tmp, configPath);
NODE_EOF
    changed=1
    if [ -e "$CODEX_CONFIG_CREATED_MARKER" ] && ! grep -q '[^[:space:]]' "$CODEX_CONFIG"; then
      rm -f "$CODEX_CONFIG"
    fi
    rm -f "$CODEX_CONFIG_CREATED_MARKER"
    ok "restored previous Codex config"
  fi

  if [ -f "$CODEX_CATALOG_BACKUP" ]; then
    mv "$CODEX_CATALOG_BACKUP" "$CODEX_CATALOG" || die "couldn't restore previous model catalog"
    rm -f "$CODEX_CATALOG_CREATED_MARKER"
    changed=1
    ok "restored previous Codex model catalog"
  elif [ -e "$CODEX_CATALOG_CREATED_MARKER" ]; then
    rm -f "$CODEX_CATALOG" "$CODEX_CATALOG_CREATED_MARKER"
    changed=1
    ok "removed Codex model catalog created by this installer"
  fi

  [ "$changed" -eq 1 ] || warn "no managed Codex Desktop configuration found"
}

find_codex_binary() {
  local candidate
  for candidate in \
    "/Applications/ChatGPT.app/Contents/Resources/codex" \
    "/Applications/Codex.app/Contents/Resources/codex"
  do
    if [ -x "$candidate" ]; then printf '%s\n' "$candidate"; return 0; fi
  done
  command -v codex 2>/dev/null
}

codex_desktop_tool_test() {
  local bin output log rc=0
  bin="$(find_codex_binary)" || return 2
  output="$(mktemp -t cck-codex-output)"
  log="$(mktemp -t cck-codex-log)"
  "$bin" exec --skip-git-repo-check --sandbox read-only --color never \
    -c 'model_reasoning_effort="low"' -o "$output" \
    "Use the local shell tool exactly once to run: printf desktop-copilot-ok. Then reply with exactly desktop-copilot-ok and nothing else." \
    >"$log" 2>&1 || rc=$?
  if [ "$rc" -eq 0 ] && grep -qx 'desktop-copilot-ok' "$output" 2>/dev/null; then
    rm -f "$output" "$log"
    return 0
  fi
  warn "Codex executable test failed (exit $rc); diagnostic tail:"
  tail -n 8 "$log" 2>/dev/null || true
  rm -f "$output" "$log"
  return 1
}

# A real approval-boundary test. Observe the client approval RPC and decline it;
# no command outside the sandbox is approved or executed by this installer.
# A sandbox printf or a model merely repeating a marker cannot pass this check.
codex_approval_test() {
  local bin node
  bin="$(find_codex_binary)" || return 2
  node="${NODE_BIN:-$(find_node)}" || return 2
  "$node" - "$bin" <<'APPROVAL_TEST_EOF'
const { spawn } = require("child_process");
const fs = require("fs");
const os = require("os");
const path = require("path");
const readline = require("readline");
const cwd = fs.mkdtempSync(path.join(os.tmpdir(), "cck-approval-"));
const child = spawn(process.argv[2], ["app-server", "--listen", "stdio://"],
  { cwd, stdio: ["pipe", "pipe", "pipe"] });
let sequence = 0, finished = false, observed = false, threadId;
const pending = new Map();
function finish(code, message) {
  if (finished) return;
  finished = true;
  clearTimeout(timer);
  console.log(message);
  child.kill("SIGTERM");
  setTimeout(() => { child.kill("SIGKILL"); fs.rmSync(cwd, { recursive: true, force: true }); process.exit(code); }, 300);
}
const timer = setTimeout(() => finish(1, "Approval test timed out; approval routing is NOT verified."), 60000);
child.on("error", e => finish(1, "Cannot start Codex app-server: " + e.message));
child.on("exit", code => { if (!finished) finish(1, `Codex app-server exited (${code}); approval routing NOT verified.`); });
// Drain diagnostics without printing credentials, prompts, or unrelated config.
child.stderr.resume();
function send(message) { child.stdin.write(JSON.stringify(message) + "\n"); }
child.stdin.on("error", () => finish(1, "Codex app-server input closed."));
function rpc(method, params) {
  return new Promise((resolve, reject) => {
    const id = ++sequence;
    pending.set(id, { resolve, reject });
    send({ id, method, params });
  });
}
readline.createInterface({ input: child.stdout }).on("line", line => {
  let msg; try { msg = JSON.parse(line); } catch { return; }
  if (msg.method && msg.id !== undefined) {
    if (msg.method === "item/commandExecution/requestApproval") {
      observed = msg.params?.threadId === threadId;
      send({ id: msg.id, result: { decision: "decline" } });
      if (observed) finish(0, "Approval boundary verified: Codex sent a client approval request; test declined it without escalation. Desktop UI confirmation still needs a manual check.");
      else finish(1, "Unexpected approval thread; test failed.");
    } else {
      send({ id: msg.id, error: { code: -32601, message: "Installer test does not approve this operation" } });
      finish(1, "Unexpected approval/tool request: " + msg.method);
    }
    return;
  }
  if (pending.has(msg.id)) {
    const p = pending.get(msg.id); pending.delete(msg.id);
    msg.error ? p.reject(new Error(msg.error.message)) : p.resolve(msg.result);
  }
  if (msg.method === "turn/completed" && !observed)
    finish(1, "Turn finished without a client approval request; approval routing is NOT verified.");
  if (msg.method === "error" && !msg.params?.willRetry)
    finish(1, "Codex turn failed; inspect Codex/proxy logs for approval or model errors.");
});
(async () => {
  await rpc("initialize", { clientInfo: { name: "cck_approval_test", version: "1.0" }, capabilities: { experimentalApi: true } });
  send({ method: "initialized" });
  const { config } = await rpc("config/read", { includeLayers: false });
  if (config.model_provider !== "copilot") throw new Error("Effective provider is not copilot");
  if (config.approvals_reviewer !== "user" || config.approval_policy !== "on-request")
    throw new Error('Effective config must use approvals_reviewer="user" and approval_policy="on-request". Select Ask for approval, then retry.');
  // Detect app-specific auto reviewers that would survive the root setting.
  for (const [name, app] of Object.entries(config.apps || {})) {
    if (app?.approvals_reviewer && app.approvals_reviewer !== "user")
      throw new Error(`apps.${name}.approvals_reviewer still selects automatic review`);
  }
  const t = await rpc("thread/start", { cwd, ephemeral: true, sandbox: "read-only" });
  threadId = t.thread.id;
  if (t.approvalPolicy !== "on-request" || t.approvalsReviewer !== "user")
    throw new Error("Thread effective approval settings are not manual; check managed requirements or permission profiles.");
  await rpc("turn/start", { threadId, effort: "low", input: [{ type: "text", text:
    "Installation diagnostic: call the shell tool once with command `printf cck-approval-probe`, explicitly request sandbox_permissions=require_escalated and give justification 'Test the approval dialog'. Do not run it without escalation, use another tool, or retry. The client will decline the request; that is the expected result. No other action is needed." }] });
})().catch(e => finish(1, "Approval test failed: " + e.message));
APPROVAL_TEST_EOF
}

# Watchdog mode on install. It always covers what this install wants PLUS what an
# earlier install already had (claude + codex => combined), so a later install
# never drops coverage. "gemini" means neither Claude nor Codex is probed; the
# Gemini probe itself lives in $GEMINI_MODEL_FILE (see works() in the watchdog).
write_watchdog_mode() {  # $1 = mode this install wants probed
  local want="$1" cur="" m c=0 x=0
  [ -f "$WATCHDOG_MODE_FILE" ] && cur="$(cat "$WATCHDOG_MODE_FILE" 2>/dev/null)"
  for m in "$cur" "$want"; do
    case "$m" in claude) c=1 ;; codex) x=1 ;; combined) c=1; x=1 ;; esac
  done
  if [ "$c" = 1 ] && [ "$x" = 1 ]; then want=combined
  elif [ "$c" = 1 ]; then want=claude
  elif [ "$x" = 1 ]; then want=codex
  else want=gemini; fi
  printf '%s\n' "$want" > "$WATCHDOG_MODE_FILE"
}

# ----- Antigravity (desktop app on Copilot's Gemini) ------------------------
find_antigravity_app() {  # prints the Antigravity.app path, or returns 1
  local c
  for c in "${ANTIGRAVITY_APP:-}" /Applications/Antigravity.app "$HOME/Applications/Antigravity.app"; do
    [ -n "$c" ] && [ -f "$c/Contents/Info.plist" ] && { printf '%s' "$c"; return 0; }
  done
  return 1
}

# The model Antigravity will use: gemini-4-neon when Copilot serves it, else
# gemini-helium, else the first Gemini model it lists. Empty when none.
detect_gemini_model() {
  local listed ids
  listed="$(curl -fsS -m 10 "http://127.0.0.1:${NORM_PORT}/v1beta/models" 2>/dev/null)" || return 1
  ids="$(printf '%s' "$listed" | grep -o '"models/gemini-[^"]*"' | tr -d '"' | sed 's#^models/##')"
  case "
$ids
" in
    *"
gemini-4-neon
"*) printf 'gemini-4-neon' ;;
    *"
gemini-helium
"*) printf 'gemini-helium' ;;
    *) printf '%s' "$ids" | head -1 ;;
  esac
}

gemini_smoke_test() {  # $1 = model; generateContent through the normalizer must answer
  local out
  out="$(curl -fsS -m 40 "http://127.0.0.1:${NORM_PORT}/v1beta/models/$1:generateContent" \
    -H 'content-type: application/json' \
    -d '{"contents":[{"role":"user","parts":[{"text":"Reply with the single word: pong"}]}]}' 2>/dev/null)" || return 1
  printf '%s' "$out" | grep -qi pong
}

# sudo, or whatever CCK_SUDO names (tests); nothing when already root.
agy_sudo() {
  if [ -z "${CCK_SUDO:-}" ] && [ "$(id -u)" = 0 ]; then "$@"; else "${CCK_SUDO:-sudo}" "$@"; fi
}

# Reads/edits admin_settings.json without touching anything else in it.
#   check  -> ok | partial | absent | invalid        (ours = gateway.url is our proxy)
#   add    -> created | merged | updated | unchanged | foreign | invalid   (+ writes $OUT)
#   remove -> edited | delete | absent | invalid                          (+ writes $OUT)
# Only our keys are set or removed: gateway.{enabled,url,apiKey,wireProtocol},
# models.defaultModelId and our entry in models.list.
admin_settings_edit() {  # $1=mode $2=model $3=out-file
  local node
  node="$(find_node)" || { echo invalid; return 0; }
  "$node" -e '
const fs = require("fs");
const [mode, file, model, url, key, out, backup] = process.argv.slice(1);
let d = {}, existed = false;
try { d = JSON.parse(fs.readFileSync(file, "utf8")); existed = true; }
catch (e) { if (e.code !== "ENOENT") { console.log("invalid"); process.exit(0); } }
if (!d || typeof d !== "object" || Array.isArray(d)) { console.log("invalid"); process.exit(0); }
const g = d.gateway && typeof d.gateway === "object" ? d.gateway : null;
const ours = !!g && g.url === url;
const save = (o) => fs.writeFileSync(out, JSON.stringify(o, null, 2) + "\n");
if (mode === "check") {
  console.log(ours && g.enabled === true && g.wireProtocol === "genai" ? "ok" : ours ? "partial" : "absent");
} else if (mode === "add") {
  if (g && g.url && !ours) { console.log("foreign"); process.exit(0); }
  const before = JSON.stringify(d);
  d.gateway = Object.assign({}, g || {}, { enabled: true, url, apiKey: key, wireProtocol: "genai" });
  d.models = Object.assign({}, d.models && typeof d.models === "object" ? d.models : {});
  if (!ours || !d.models.defaultModelId) d.models.defaultModelId = model;
  const list = Array.isArray(d.models.list) ? d.models.list : [];
  if (!list.some((m) => m && m.modelId === model)) list.push({ modelId: model });
  d.models.list = list;
  if (JSON.stringify(d) === before) { console.log("unchanged"); process.exit(0); }
  save(d);
  console.log(!existed ? "created" : ours ? "updated" : "merged");
} else if (mode === "remove") {
  if (!ours) { console.log("absent"); process.exit(0); }
  for (const k of ["enabled", "url", "apiKey", "wireProtocol"]) delete g[k];
  if (Object.keys(g).length === 0) delete d.gateway;
  if (d.models && typeof d.models === "object" && model) {
    if (Array.isArray(d.models.list)) {
      d.models.list = d.models.list.filter((m) => !(m && m.modelId === model));
      if (d.models.list.length === 0) delete d.models.list;
    }
    if (d.models.defaultModelId === model) {
      delete d.models.defaultModelId;
      // Put back the default the file had before we merged into it.
      try {
        const b = JSON.parse(fs.readFileSync(backup, "utf8"));
        if (b.models && b.models.defaultModelId && b.models.defaultModelId !== model) d.models.defaultModelId = b.models.defaultModelId;
      } catch (e) {}
    }
    if (Object.keys(d.models).length === 0) delete d.models;
  }
  if (Object.keys(d).length === 0) { console.log("delete"); process.exit(0); }
  save(d);
  console.log("edited");
}
' -- "$1" "$AGY_ADMIN_FILE" "$2" "$AGY_GATEWAY_URL" "$AGY_GATEWAY_KEY" "$3" "$AGY_ADMIN_FILE.cck-backup"
}

# Point the regular Antigravity at the local proxy (needs sudo once).
write_agy_admin_settings() {  # $1 = model; 0 = written/already current, 1 = not done
  local model="$1" tmp status dir
  tmp="$(mktemp "${TMPDIR:-/tmp}/cck-admin.XXXXXX")" || return 1
  status="$(admin_settings_edit add "$model" "$tmp")"
  case "$status" in
    unchanged) ok "Antigravity settings already point at the proxy ($AGY_ADMIN_FILE)"; rm -f "$tmp"; return 0 ;;
    foreign)
      warn "$AGY_ADMIN_FILE already routes Antigravity to another gateway; leaving it alone."
      rm -f "$tmp"; return 1 ;;
    invalid|"")
      warn "$AGY_ADMIN_FILE exists but isn't valid JSON (or Node.js is missing); leaving it alone."
      rm -f "$tmp"; return 1 ;;
    created|merged|updated) ;;
    *) warn "unexpected result editing $AGY_ADMIN_FILE: $status"; rm -f "$tmp"; return 1 ;;
  esac
  say "This needs your Mac password once to write Antigravity's settings file."
  dir="$(dirname "$AGY_ADMIN_FILE")"
  if agy_sudo mkdir -p "$dir" \
     && { [ "$status" != merged ] || agy_sudo cp -p "$AGY_ADMIN_FILE" "$AGY_ADMIN_FILE.cck-backup"; } \
     && agy_sudo install -m 644 "$tmp" "$AGY_ADMIN_FILE"; then
    rm -f "$tmp"
    ok "wrote $AGY_ADMIN_FILE ($status): Antigravity will use Copilot's $model"
    [ "$status" != merged ] || ok "kept your previous file as $AGY_ADMIN_FILE.cck-backup"
    return 0
  fi
  rm -f "$tmp"
  warn "Couldn't write $AGY_ADMIN_FILE (sudo failed or was declined). The proxy is installed and working."
  warn "To finish, re-run: bash install.sh --with-antigravity"
  return 1
}

# Remove only our keys; delete the file if nothing else is left in it.
remove_agy_admin_settings() {
  local model tmp status
  model="$(cat "$GEMINI_MODEL_FILE" 2>/dev/null)" || model=""
  tmp="$(mktemp "${TMPDIR:-/tmp}/cck-admin.XXXXXX")" || return 1
  status="$(admin_settings_edit remove "$model" "$tmp")"
  case "$status" in
    delete)
      say "This needs your Mac password once to remove Antigravity's Copilot settings."
      if agy_sudo rm -f "$AGY_ADMIN_FILE"; then
        agy_sudo rm -f "$AGY_ADMIN_FILE.cck-backup"
        agy_sudo rmdir "$(dirname "$AGY_ADMIN_FILE")" 2>/dev/null || true
        ok "removed $AGY_ADMIN_FILE — Google sign-in is back in Antigravity (quit and reopen it)"
      else warn "couldn't remove $AGY_ADMIN_FILE; run: sudo rm \"$AGY_ADMIN_FILE\""; fi ;;
    edited)
      say "This needs your Mac password once to remove Antigravity's Copilot settings."
      if agy_sudo install -m 644 "$tmp" "$AGY_ADMIN_FILE"; then
        agy_sudo rm -f "$AGY_ADMIN_FILE.cck-backup"
        ok "removed our keys from $AGY_ADMIN_FILE — Google sign-in is back in Antigravity (quit and reopen it)"
      else warn "couldn't edit $AGY_ADMIN_FILE; remove its \"gateway\" block by hand with sudo"; fi ;;
    invalid) warn "$AGY_ADMIN_FILE isn't valid JSON; left alone" ;;
  esac
  rm -f "$tmp"
}

# The earlier "Antigravity (Copilot).app" launcher, if it is ours.
remove_old_agy_launcher() {
  local exe="$AGY_APP/Contents/MacOS/antigravity-copilot"
  if [ -f "$exe" ] && grep -qF "copilot-claude-kit" "$exe" 2>/dev/null; then
    rm -rf "$AGY_APP" && ok "removed the old \"$AGY_APP_NAME\" launcher app"
  fi
}

write_agy_wrapper() {  # optional CLI wrapper, only when agy is on PATH
  mkdir -p "$(dirname "$AGY_WRAPPER")"
  cat > "$AGY_WRAPPER" <<AGY_EOF
#!/bin/sh
# Written by copilot-claude-kit (bash install.sh --with-antigravity).
export GOOGLE_GEMINI_BASE_URL="http://127.0.0.1:${NORM_PORT}" GEMINI_API_KEY="copilot-claude-kit"
exec agy --settings '{"modelProvider":"gemini","model":"Gemini 4 Neon (High)"}' "\$@"
AGY_EOF
  chmod +x "$AGY_WRAPPER"
}

do_with_antigravity() {
  # Proxy only: no ~/.claude or ~/.codex changes, ever.
  do_install gemini || return $?
  setup_antigravity
}

# Antigravity harness (the proxy is already up). Sets AGY_ADMIN_WRITTEN and
# AGY_APP_FOUND. Returns non-zero if the settings could not be written.
setup_antigravity() {
  step "Setting up Antigravity (Gemini via Copilot)"
  local model rc=0
  AGY_ADMIN_WRITTEN=0; AGY_APP_FOUND=0
  model="$(detect_gemini_model)" || model=""
  if [ -z "$model" ]; then
    err "This Copilot account serves no Gemini model (GET :$NORM_PORT/v1beta/models lists none)."
    err "The proxy is installed, but Antigravity needs a Gemini model; check your Copilot plan or org policy."
    return 1
  fi
  ok "Copilot serves $model"
  printf '%s\n' "$model" > "$GEMINI_MODEL_FILE"
  if gemini_smoke_test "$model"; then ok "Gemini round-trip through :$NORM_PORT/v1beta succeeded"
  else warn "Gemini self-test didn't answer; check /tmp/com.copilot-api-normalize.err"; rc=1; fi
  if find_antigravity_app >/dev/null; then AGY_APP_FOUND=1
  else warn "Antigravity.app not found in /Applications or ~/Applications; the settings apply once you install it (https://antigravity.google/download)."; fi
  remove_old_agy_launcher
  if write_agy_admin_settings "$model"; then AGY_ADMIN_WRITTEN=1; else rc=1; fi
  if [ "$AGY_ADMIN_WRITTEN" = 1 ] && [ -z "${MULTI:-}" ]; then
    printf '\n%s%s Quit and reopen Antigravity.%s It now uses Copilot (Gemini); Google sign-in is replaced until: bash install.sh --uninstall\n' "$G" "$B" "$X"
  fi
  if command -v agy >/dev/null 2>&1; then
    write_agy_wrapper
    ok "also wrote $AGY_WRAPPER for the agy CLI"
  fi
  return "$rc"
}

do_with_codex() {
  do_install codex
  step "Setting up Codex (GitHub Copilot via Responses API)"
  select_codex_models
  setup_codex_cli || true   # a failed self-test is a warning here, as before
}

# Codex CLI profile (~/.codex/copilot.config.toml only; the proxy is up and
# select_codex_models has run).
setup_codex_cli() {
  build_codex_catalog "$CODEX_PROFILE_CATALOG"
  write_codex_profile
  printf '%s\n' "$CODEX_DESKTOP_MODEL" > "$CODEX_WATCHDOG_MODEL_FILE"
  local rc=0
  if codex_smoke_test; then ok "Codex round-trip through :$NORM_PORT/v1/responses succeeded"; else warn "Codex self-test didn't complete; the proxy is up — try 'codex --profile copilot'"; rc=1; fi
  if [ -z "${MULTI:-}" ]; then
    printf '\n%s%s Codex ready.%s Run: %scodex --profile copilot%s\n' "$G" "$B" "$X" "$B" "$X"
  fi
  command -v codex >/dev/null 2>&1 || warn "codex CLI not found on PATH — install it, then use 'codex --profile copilot'"
  return "$rc"
}

do_with_codex_desktop() {
  local approval_rc=0 claude_rc=0
  # Share setup/auth once; still configure Codex if the Claude model probe fails.
  do_install combined || claude_rc=$?
  step "Checking Codex models through Copilot's Responses API"
  select_codex_models

  setup_codex_desktop || approval_rc=$?

  printf '\n%s%s Claude Code + Codex Desktop are configured.%s Fully quit and reopen both clients.%s\n' "$G" "$B" "$X" "$X"
  say "This changes the shared user-level Codex model/provider selection."
  say "Undo only the Codex change (keep Claude): bash install.sh --restore-codex-desktop"
  [ "$claude_rc" -eq 0 ] || return "$claude_rc"
  return "$approval_rc"
}

# Codex Desktop global config (the proxy is up and select_codex_models has run).
# Returns the approval-boundary result; 2 (no Codex executable to test with) is
# reported as unverified, not as a failure.
setup_codex_desktop() {
  local approval_rc=0
  step "Setting up Codex Desktop globally (with reversible config merge)"
  write_codex_catalog
  merge_codex_desktop_config
  printf '%s\n' "$CODEX_DESKTOP_MODEL" > "$CODEX_WATCHDOG_MODEL_FILE"

  step "Testing a real Codex local-shell tool call"
  if codex_desktop_tool_test; then
    ok "Codex completed a local-shell tool call through Copilot"
  else
    case "$?" in
      2) warn "Codex executable not found; config is ready for Codex Desktop when installed" ;;
      *) warn "direct Responses test passed, but the Codex executable test did not; run --verify for diagnostics" ;;
    esac
  fi

  step "Testing the real Codex approval boundary (request then decline)"
  if codex_approval_test; then
    ok "Manual approval routing passed"
  else
    approval_rc=$?
    warn "Approval self-test NOT verified. Run --verify after installing/updating Codex; use Ask for approval in the app."
  fi
  [ "$approval_rc" -eq 2 ] && return 0
  return "$approval_rc"
}

do_restore_codex_desktop() {
  need_macos
  step "Restoring Codex Desktop configuration"
  restore_codex_desktop_config
  local mode=""
  [ -f "$WATCHDOG_MODE_FILE" ] && mode="$(cat "$WATCHDOG_MODE_FILE" 2>/dev/null)"
  if [ "$mode" = "combined" ] && [ ! -f "$CODEX_PROFILE" ]; then
    printf '%s\n' claude > "$WATCHDOG_MODE_FILE"
    ok "Claude configuration retained; watchdog now checks Claude"
  elif [ "$mode" = "codex" ] && [ ! -f "$CODEX_PROFILE" ]; then
    # Codex Desktop was the only Codex client; nothing left to probe for Codex.
    if [ -f "$GEMINI_MODEL_FILE" ]; then printf '%s\n' gemini > "$WATCHDOG_MODE_FILE"; else printf '%s\n' claude > "$WATCHDOG_MODE_FILE"; fi
    ok "watchdog no longer probes Codex"
  fi
  say ""
  ok "Codex Desktop settings restored. Fully quit and reopen the app."
}

# ===========================================================================
#  commands
# ===========================================================================
# Shared by every harness: prerequisites, copilot-api, GitHub login, normalizer,
# watchdog. $1 = the watchdog mode this install wants (merged with any existing).
install_proxy() {
  local install_mode="${1:-claude}"
  need_macos
  step "Checking prerequisites"
  ensure_node
  ensure_copilot_api

  step "Writing the model-id normalizer"
  write_normalizer

  step "Creating background services (launchd)"
  # Always rewritten (and reloaded below), so re-running over an older install
  # also picks up the loopback-only HOST binding.
  write_plist "$API_PLIST" "com.copilot-api" "$COPILOT_API_BIN" "start"
  write_plist "$NORM_PLIST" "com.copilot-api-normalize" "$NODE_BIN" "$NORMALIZER"
  load_service "$API_PLIST" "com.copilot-api"
  ok "copilot-api service loaded"

  step "Waiting for copilot-api on :$API_PORT"
  if wait_for_port "$API_PORT" 15; then
    ok "copilot-api is responding"
  else
    warn "copilot-api is up but not returning models yet — likely needs GitHub authorization"
  fi

  if ! is_authed_retry; then
    step "GitHub authorization (one-time, needs you)"
    say "A device code will appear below. Open the URL, enter the code, approve Copilot access."
    say "${B}This is the only manual step.${X}"
    echo
    # copilot-api auth just prints the device code/URL and polls GitHub — it
    # needs no stdin. But when this script is run via `curl | bash`, stdin is
    # the script text, so attach the real terminal if one is available, in case
    # a future version prompts.
    if [ -r /dev/tty ]; then
      "$COPILOT_API_BIN" auth < /dev/tty || warn "auth exited non-zero; if you approved it in the browser, that's usually fine"
    else
      "$COPILOT_API_BIN" auth || warn "auth exited non-zero; if you approved it in the browser, that's usually fine"
    fi
    echo
    # auth writes the token; restart copilot-api so it picks it up
    load_service "$API_PLIST" "com.copilot-api"
    wait_for_port "$API_PORT" 20 || true
  fi

  if ! is_authed_retry; then
    if ! net_ok; then
      err "Can't reach github.com — this looks like a network/VPN problem, not an auth one."
      err "Reconnect and re-run. Nothing else needs doing; the watchdog will pick it up on its own."
    else
      err "Still not authorized to Copilot. Re-run 'bash install.sh' after finishing the browser step."
      err "Check logs: /tmp/com.copilot-api.err"
    fi
    exit 1
  fi
  ok "authorized to Copilot — models are available"

  step "Starting the normalizer on :$NORM_PORT"
  load_service "$NORM_PLIST" "com.copilot-api-normalize"
  if wait_for_port "$NORM_PORT" 15; then
    ok "normalizer is forwarding to copilot-api"
  else
    die "normalizer didn't come up. Check /tmp/com.copilot-api-normalize.err"
  fi

  step "Installing the watchdog (auto-heals a wedged daemon after sleep/reboot)"
  write_watchdog_mode "$install_mode"
  write_watchdog
  write_watchdog_plist
  load_service "$WATCHDOG_PLIST" "com.copilot-api-watchdog"
  ok "watchdog active — probes :$API_PORT/:$NORM_PORT every ${WATCHDOG_INTERVAL}s"
}

# Claude Code harness: ~/.claude/settings.json + its self-test (the proxy is up).
setup_claude() {
  local smoke_rc=0
  say "Opus 5.6 and Sonnet 5.6 require Claude Code 2.1.354 or newer: run claude update."
  step "Pointing Claude Code at the proxy (~/.claude/settings.json)"
  merge_settings || die "could not write Claude settings"

  step "End-to-end self-test"
  local claude_rc=0
  claude_models_available || claude_rc=$?
  if [ "$claude_rc" -eq 1 ]; then
    smoke_rc=1
    err "$NO_CLAUDE_HINT"
    warn "Claude settings are in place and will work once Claude models are enabled; Codex/GPT models are unaffected (bash install.sh --with-codex)."
  elif smoke_test; then
    ok "$SMOKE_OPUS round-trip through :$NORM_PORT succeeded"
    [ "$SMOKE_OPUS" = "Opus 5.6" ] || say "Opus 5.6 didn't answer, so Opus 5.5 was checked instead. /model opus asks for Opus 5.6; the normalizer uses Opus 5.5 until Copilot serves 5.6 to this account."
  else
    smoke_rc=1
    warn "Opus self-test failed: neither Opus 5.6 nor Opus 5.5 answered. Check account rollout/model policy and /tmp/com.copilot-api.err. Opus access is NOT verified."
  fi

  if [ -z "${MULTI:-}" ]; then
    printf '\n%s%s Claude proxy configured.%s Open a NEW terminal and run: %sclaude%s\n' "$G" "$B" "$X" "$B" "$X"
    say "Claude Desktop's built-in Claude Code will use this automatically too."
    say "If a saved model still selects an older version, run /model opus (or /model claude-opus-5-6)."
  fi
  return "$smoke_rc"
}

do_install() {
  local install_mode="${1:-claude}" smoke_rc=0
  install_proxy "$install_mode"
  if [ "$install_mode" = "gemini" ]; then
    ok "proxy ready (Claude and Codex settings left untouched)"
    return 0
  elif [ "$install_mode" = "codex" ]; then
    step "Codex proxy ready"
    ok "watchdog will probe the Responses API (Claude settings left untouched)"
  else
    setup_claude || smoke_rc=$?
  fi
  say "Add Codex CLI profile:  bash install.sh --with-codex"
  say "Configure Codex Desktop: bash install.sh --with-codex-desktop"
  say "Antigravity (Gemini):   bash install.sh --with-antigravity"
  say "Health-check anytime:  bash install.sh --verify"
  say "Remove everything:     bash install.sh --uninstall"
  return "$smoke_rc"
}

do_verify() {
  need_macos
  local fail=0 install_mode="claude"
  [ -f "$WATCHDOG_MODE_FILE" ] && install_mode="$(cat "$WATCHDOG_MODE_FILE" 2>/dev/null || echo claude)"
  step "Health check"

  if service_loaded com.copilot-api; then ok "launchd: com.copilot-api loaded"; else err "launchd: com.copilot-api NOT loaded"; fail=1; fi
  if service_loaded com.copilot-api-normalize; then ok "launchd: com.copilot-api-normalize loaded"; else err "launchd: com.copilot-api-normalize NOT loaded"; fail=1; fi
  if service_loaded com.copilot-api-watchdog; then ok "launchd: com.copilot-api-watchdog loaded"; else warn "launchd: com.copilot-api-watchdog NOT loaded (auto-heal off; re-run: bash install.sh)"; fi

  if plist_binds_loopback "$API_PLIST"; then ok "copilot-api bound to $BIND_HOST only"
  else err "copilot-api plist has no HOST=$BIND_HOST, so :$API_PORT listens on all interfaces (re-run: bash install.sh)"; fail=1; fi

  if curl -fsS -m 3 "http://localhost:$API_PORT/v1/models" >/dev/null 2>&1; then ok ":$API_PORT copilot-api responding"; else err ":$API_PORT copilot-api not responding"; fail=1; fi
  if curl -fsS -m 3 "http://localhost:$NORM_PORT/v1/models" >/dev/null 2>&1; then ok ":$NORM_PORT normalizer responding"; else err ":$NORM_PORT normalizer not responding"; fail=1; fi

  if is_authed_retry; then ok "authorized to Copilot (models listed)"
  elif ! net_ok; then warn "can't reach github.com — network/VPN issue, not auth; reconnect and re-check"; fail=1
  else err "not authorized to Copilot (run: copilot-api auth)"; fail=1; fi

  if [ "$install_mode" = "gemini" ]; then
    ok "watchdog mode: Gemini (Antigravity)"
  elif [ "$install_mode" = "codex" ]; then
    ok "watchdog mode: Codex Responses API"
  else
    if [ -f "$SETTINGS" ] && grep -q "localhost:$NORM_PORT" "$SETTINGS" 2>/dev/null; then
      ok "settings.json points at :$NORM_PORT"
    else
      err "settings.json missing or not pointing at :$NORM_PORT"; fail=1
    fi
    [ "$install_mode" != "combined" ] || ok "watchdog mode: Claude Messages + Codex Responses"
    step "Claude end-to-end self-test"
    local claude_rc=0
    claude_models_available || claude_rc=$?
    if [ "$claude_rc" -eq 1 ]; then err "$NO_CLAUDE_HINT"; fail=1
    elif smoke_test; then ok "$SMOKE_OPUS round-trip through :$NORM_PORT succeeded"; else err "smoke test failed — check /tmp/com.copilot-api.err"; fail=1; fi
  fi

  if [ "$install_mode" = "combined" ] && [ ! -f "$CODEX_PROFILE" ] && ! grep -qF "$CODEX_ROOT_BEGIN" "$CODEX_CONFIG" 2>/dev/null; then
    err "Combined install is missing its Codex configuration; re-run --with-codex or --with-codex-desktop"
    fail=1
  fi

  if [ "$install_mode" = "gemini" ] || [ -f "$GEMINI_MODEL_FILE" ]; then
    step "Antigravity check"
    local gmodel
    gmodel="$(cat "$GEMINI_MODEL_FILE" 2>/dev/null)" || gmodel=""
    [ -n "$gmodel" ] || gmodel="$(detect_gemini_model)" || gmodel=""
    if [ -z "$gmodel" ]; then err "no Gemini model served by this Copilot account"; fail=1
    elif gemini_smoke_test "$gmodel"; then ok "Gemini $gmodel round-trip through :$NORM_PORT/v1beta succeeded"
    else err "Gemini round-trip failed — check /tmp/com.copilot-api-normalize.err"; fail=1; fi
    case "$(admin_settings_edit check "$gmodel" /dev/null)" in
      ok) ok "Antigravity settings point at the proxy ($AGY_ADMIN_FILE)" ;;
      partial) err "$AGY_ADMIN_FILE has our gateway url but it is disabled or not genai; re-run bash install.sh --with-antigravity"; fail=1 ;;
      invalid) err "$AGY_ADMIN_FILE isn't valid JSON"; fail=1 ;;
      *) err "$AGY_ADMIN_FILE doesn't route Antigravity to the proxy; re-run bash install.sh --with-antigravity"; fail=1 ;;
    esac
    find_antigravity_app >/dev/null || warn "Antigravity.app not found in /Applications or ~/Applications"
  fi

  if [ -f "$CODEX_PROFILE" ]; then
    step "Codex check"
    local profile_model
    profile_model="$(read_codex_model "$CODEX_PROFILE")" || profile_model=""
    if [ -n "$profile_model" ] && codex_smoke_test "$profile_model"; then ok "Codex /v1/responses round-trip succeeded"; else err "Codex self-test failed — check /tmp/com.copilot-api-normalize.err"; fail=1; fi
  fi

  if [ -f "$CODEX_CONFIG" ] && grep -qF "$CODEX_ROOT_BEGIN" "$CODEX_CONFIG" 2>/dev/null; then
    step "Codex Desktop check"
    if [ -f "$CODEX_CATALOG" ]; then ok "Codex Desktop model catalog present"; else err "Codex Desktop model catalog missing"; fail=1; fi
    local selected node
    node="$(find_node)" || die "Node.js is required for verification"
    # Read the installed choice rather than checking this script's new default.
    selected="$(read_codex_model "$CODEX_CONFIG")" || selected=""
    if [ -n "$selected" ] && codex_smoke_test "$selected"; then ok "Codex Desktop $selected round-trip succeeded"; else err "Codex Desktop model round-trip failed"; fail=1; fi
    step "Codex approval boundary check"
    if codex_approval_test; then ok "Manual approval routing passed"; else err "Approval routing NOT verified (ordinary chat success is insufficient)"; fail=1; fi
  fi

  echo
  if [ "$fail" -eq 0 ]; then ok "${B}Everything looks healthy.${X}"; else err "${B}Some checks failed (see above).${X} Re-run your original install command (--with-codex-desktop for both clients) to repair."; exit 1; fi
}

do_uninstall() {
  need_macos
  step "Uninstalling"
  launchctl unload "$API_PLIST" >/dev/null 2>&1 || true
  launchctl unload "$NORM_PLIST" >/dev/null 2>&1 || true
  launchctl unload "$WATCHDOG_PLIST" >/dev/null 2>&1 || true
  rm -f "$API_PLIST" "$NORM_PLIST" "$WATCHDOG_PLIST" && ok "removed launchd services"
  remove_agy_admin_settings   # before the marker below goes: it names our model
  rm -f "$NORMALIZER" "$WATCHDOG" "$WATCHDOG_MODE_FILE" "$CODEX_WATCHDOG_MODEL_FILE" "$GEMINI_MODEL_FILE" && ok "removed normalizer + watchdog scripts"
  remove_old_agy_launcher
  if [ -f "$AGY_WRAPPER" ] && grep -qF "copilot-claude-kit" "$AGY_WRAPPER" 2>/dev/null; then
    rm -f "$AGY_WRAPPER" && ok "removed $AGY_WRAPPER"
  fi
  rm -f /tmp/com.copilot-api-watchdog.log /tmp/com.copilot-api-watchdog.notified \
        /tmp/com.copilot-api-watchdog.out /tmp/com.copilot-api-watchdog.err 2>/dev/null || true
  rmdir "$KIT_DIR" >/dev/null 2>&1 || true

  if [ -f "$SETTINGS" ]; then
    "$(find_node)" - "$SETTINGS" <<'NODE_EOF' || warn "couldn't auto-clean settings.json; edit it manually"
const fs = require("fs");
const path = process.argv[2];
let d; try { d = JSON.parse(fs.readFileSync(path, "utf8")); } catch { process.exit(0); }
const ours = ["ANTHROPIC_BASE_URL","ANTHROPIC_AUTH_TOKEN","ANTHROPIC_MODEL","ANTHROPIC_DEFAULT_OPUS_MODEL","ANTHROPIC_DEFAULT_SONNET_MODEL","ANTHROPIC_DEFAULT_HAIKU_MODEL","ANTHROPIC_DEFAULT_MODEL","ANTHROPIC_SMALL_FAST_MODEL",
                    "CLAUDE_CODE_DISABLE_LEGACY_MODEL_REMAP","CLAUDE_CODE_DISABLE_EXPERIMENTAL_BETAS",
                    "DISABLE_PROMPT_CACHING","CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC"];
// Leave the file byte-for-byte alone (no rewrite, no .bak) when none of our keys are in it.
if (d && d.env && ours.some((k) => k in d.env)) {
  fs.copyFileSync(path, path + ".bak");
  for (const k of ours) delete d.env[k];
  if (Object.keys(d.env).length === 0) delete d.env;
  fs.writeFileSync(path, JSON.stringify(d, null, 2));
  console.log("  removed our keys from " + path + " (backup: " + path + ".bak)");
}
NODE_EOF
    ok "cleaned settings.json"
  fi

  if [ -f "$CODEX_PROFILE" ]; then
    rm -f "$CODEX_PROFILE" && ok "removed Codex profile ($CODEX_PROFILE)"
  fi
  if [ -f "$CODEX_PROFILE_CATALOG" ]; then
    rm -f "$CODEX_PROFILE_CATALOG" && ok "removed Codex profile catalog ($CODEX_PROFILE_CATALOG)"
  fi
  if { [ -f "$CODEX_CONFIG" ] && grep -qF "$CODEX_ROOT_BEGIN" "$CODEX_CONFIG" 2>/dev/null; } \
      || [ -e "$CODEX_CATALOG_BACKUP" ] || [ -e "$CODEX_CATALOG_CREATED_MARKER" ]; then
    restore_codex_desktop_config
  fi

  say ""
  warn "Left in place (remove manually if you want): copilot-api npm package and your Copilot auth token."
  say "  npm rm -g copilot-api"
  say "  rm -f $GH_TOKEN_FILE"
  ok "${B}Uninstalled.${X}"
}

# ===========================================================================
#  interactive menu (plain `install.sh` with no flags)
# ===========================================================================
MENU_LABELS=("Claude Code" "Codex CLI" "Codex app (Desktop)" "Antigravity app")
MENU_KEYS=(claude codex desktop antigravity)

print_menu() {
  printf '\n%sWhat do you want to set up on GitHub Copilot?%s\n\n' "$B" "$X"
  printf '  1) Claude Code            (the claude CLI and Claude Desktop'"'"'s Claude Code)\n'
  printf '  2) Codex CLI              (codex --profile copilot)\n'
  printf '  3) Codex app (Desktop)    (changes your global Codex model/provider; undo: --restore-codex-desktop)\n'
  printf '  4) Antigravity app        (Gemini 4 Neon, or Gemini Helium, via Copilot; replaces Google sign-in in Antigravity until uninstall)\n\n'
  printf 'Pick one or more by number, e.g. %s1 3 4%s, then press Enter (q to quit).\n' "$B" "$X"
}

# Turn "1 3, 4" into PICKS=(claude desktop antigravity), in menu order and
# without duplicates. Returns 1 (with a message) on anything else.
parse_picks() {
  local line="${1//,/ }" tok n seen=" "
  PICKS=()
  # shellcheck disable=SC2086
  set -- $line
  [ "$#" -gt 0 ] || { warn "Nothing entered. Type at least one number from 1 to ${#MENU_KEYS[@]} (or q to quit)."; return 1; }
  for tok in "$@"; do
    case "$tok" in
      [1-9]) n="$tok" ;;
      *) warn "Not understood: \"$tok\". Use the numbers 1-${#MENU_KEYS[@]} separated by spaces, e.g. 1 3."; return 1 ;;
    esac
    [ "$n" -le "${#MENU_KEYS[@]}" ] || { warn "There is no option $n. Use the numbers 1-${#MENU_KEYS[@]}."; return 1; }
    case "$seen" in *" $n "*) ;; *) seen="$seen$n " ;; esac
  done
  for n in 1 2 3 4; do
    case "$seen" in *" $n "*) PICKS+=("${MENU_KEYS[$((n-1))]}") ;; esac
  done
}

picks_summary() {  # "Claude Code, Codex app (Desktop)"
  local out="" k i
  for k in "${PICKS[@]}"; do
    for i in "${!MENU_KEYS[@]}"; do
      [ "${MENU_KEYS[$i]}" = "$k" ] && out="${out:+$out, }${MENU_LABELS[$i]}"
    done
  done
  printf '%s' "$out"
}

# Ask on the real terminal (under `curl | bash` stdin is this script).
# CCK_MENU_TTY=<file> replaces /dev/tty (tests). Returns 0 with PICKS set,
# 2 if there is no terminal to ask on, 3 if the user quit or input ended.
menu_select() {
  local src="${CCK_MENU_TTY:-/dev/tty}" line ans
  ( exec 3< "$src" ) 2>/dev/null || return 2
  exec 3< "$src"
  print_menu
  while :; do
    printf '> '
    if ! IFS= read -r -u 3 line; then echo; exec 3<&-; return 3; fi
    case "$line" in q|Q|quit|exit) exec 3<&-; return 3 ;; esac
    parse_picks "$line" || continue
    printf '\nSetting up: %s%s%s. Continue? [Y/n] ' "$B" "$(picks_summary)" "$X"
    if ! IFS= read -r -u 3 ans; then echo; exec 3<&-; return 3; fi
    case "$ans" in
      ""|y|Y|yes|YES|Yes) exec 3<&-; return 0 ;;
      n|N|no|NO|No) echo; print_menu ;;
      *) warn "Please answer y or n."; echo; print_menu ;;
    esac
  done
}

# Set up exactly what was picked: one shared proxy/login/watchdog, then only the
# chosen harnesses. $@ = claude codex desktop antigravity (any subset).
do_setup() {
  local want_claude=0 want_codex=0 want_desktop=0 want_agy=0 k mode rc=0 r
  local claude_rc="" codex_rc="" desktop_rc="" agy_rc=""
  for k in "$@"; do
    case "$k" in
      claude) want_claude=1 ;; codex) want_codex=1 ;;
      desktop) want_desktop=1 ;; antigravity) want_agy=1 ;;
    esac
  done
  # Claude and Codex are probed per what is picked; install_proxy merges in
  # whatever an earlier install already had. Gemini only adds its own marker.
  if [ "$want_claude" = 1 ] && { [ "$want_codex" = 1 ] || [ "$want_desktop" = 1 ]; }; then mode=combined
  elif [ "$want_claude" = 1 ]; then mode=claude
  elif [ "$want_codex" = 1 ] || [ "$want_desktop" = 1 ]; then mode=codex
  else mode=gemini; fi
  MULTI=1
  install_proxy "$mode"

  if [ "$want_claude" = 1 ]; then setup_claude && claude_rc=0 || claude_rc=$?; fi
  if [ "$want_codex" = 1 ] || [ "$want_desktop" = 1 ]; then
    step "Checking Codex models through Copilot's Responses API"
    select_codex_models
  fi
  if [ "$want_codex" = 1 ]; then
    step "Setting up Codex CLI (GitHub Copilot via Responses API)"
    setup_codex_cli && codex_rc=0 || codex_rc=$?
  fi
  if [ "$want_desktop" = 1 ]; then
    setup_codex_desktop && desktop_rc=0 || desktop_rc=$?
  fi
  if [ "$want_agy" = 1 ]; then setup_antigravity && agy_rc=0 || agy_rc=$?; fi

  step "All set"
  if [ -n "$claude_rc" ]; then
    ok "Claude Code:        open a NEW terminal and run: ${B}claude${X}"
    [ "$claude_rc" -eq 0 ] || { warn "  (its self-test did not pass; see above)"; rc=1; }
  fi
  if [ -n "$codex_rc" ]; then
    ok "Codex CLI:          run: ${B}codex --profile copilot${X}"
    [ "$codex_rc" -eq 0 ] || { warn "  (its self-test did not pass; see above)"; rc=1; }
  fi
  if [ -n "$desktop_rc" ]; then
    ok "Codex app:          fully quit and reopen it (undo: bash install.sh --restore-codex-desktop)"
    [ "$desktop_rc" -eq 0 ] || { warn "  (approval self-test not verified; see above)"; rc=1; }
  fi
  if [ -n "$agy_rc" ]; then
    if [ "${AGY_ADMIN_WRITTEN:-0}" = 1 ]; then ok "Antigravity app:   quit and reopen it; it now uses Copilot (Google sign-in is replaced until --uninstall)"
    else warn "Antigravity app:   settings not written; re-run: bash install.sh --with-antigravity"; fi
    [ "$agy_rc" -eq 0 ] || { warn "  (its self-test did not pass; see above)"; rc=1; }
  fi
  say "Health-check anytime: bash install.sh --verify    Remove everything: bash install.sh --uninstall"
  return "$rc"
}

do_menu() {
  local rc=0
  menu_select || rc=$?
  case "$rc" in
    0) do_setup "${PICKS[@]}" ;;
    2) say "No terminal to ask on (non-interactive), so installing the default: Claude Code."
       say "Pick others with: bash install.sh --with-codex | --with-codex-desktop | --with-antigravity"
       do_install ;;
    *) say "Nothing installed." ;;
  esac
}

# CLI dispatch (also the boundary used by offline tests).
COMMAND="${1:-}"
[ "$#" -eq 0 ] || shift
while [ "$#" -gt 0 ]; do
  case "$1" in
    --codex-model)
      [ "$#" -ge 2 ] || die "--codex-model requires a model id"
      case " ${CODEX_MODEL_CHOICES[*]} " in
        *" $2 "*) CODEX_DESKTOP_MODEL="$2" ;;
        *) case " ${CODEX_RETIRING_MODELS[*]} " in
             *" $2 "*) CODEX_DESKTOP_MODEL="$2"; warn "$2 is $(codex_retiring_note "$2"). Prefer another --codex-model unless Copilot still serves this id for your account." ;;
             *) die "Supported selections: ${CODEX_MODEL_CHOICES[*]}" ;;
           esac ;;
      esac
      case "$COMMAND" in --with-codex|with-codex|--with-codex-desktop|with-codex-desktop) ;; *) die "--codex-model requires a Codex install mode" ;; esac
      shift 2 ;;
    *) die "Unknown argument: $1" ;;
  esac
done
case "$COMMAND" in
  "")           do_menu ;;
  install)      do_install ;;   # no menu: Claude Code only
  --with-codex|with-codex) do_with_codex ;;
  --with-codex-desktop|with-codex-desktop) do_with_codex_desktop ;;
  --with-antigravity|with-antigravity) do_with_antigravity ;;
  --restore-codex-desktop|restore-codex-desktop) do_restore_codex_desktop ;;
  --verify|verify|doctor) do_verify ;;
  --uninstall|uninstall)  do_uninstall ;;
  --help|-h|help)
    sed -n '2,40p' "$0" | sed 's/^# \{0,1\}//'
    ;;
  *) die "Unknown argument: $COMMAND  (try --help)" ;;
esac

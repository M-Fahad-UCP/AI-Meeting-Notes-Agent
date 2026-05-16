# AI Meeting Notes Generator — How It Works

A deep technical walkthrough of how this n8n workflow turns a raw meeting transcript into board-quality structured minutes and an HTML email.

This README explains the **internals**: the data flow, the AI prompt engineering, what each node does, and where to extend or modify behavior.

> For first-time setup (creating accounts, getting API keys, importing the workflow), see the inline comments in `workflow.json` and the troubleshooting matrix below.

---

## The pipeline at a glance

A single HTTP POST containing a transcript goes through 10 nodes and exits as either a JSON response, a Gmail message, or both.

```
[1] Receive Transcript      Webhook accepts POST /meeting-notes
              │              body: { transcript, email?, subject? }
              ▼
[2] Validate Input          Code node — type/length checks + email regex
              │              outputs: { valid, transcript, recipient, subject }
              ▼
[3] Is Valid?               IF — branches on $json.valid
        ┌─────┴─────┐
   valid│           │invalid
        ▼           ▼
[4] Generate AI Notes      [11] Return Validation Error
    HTTP → Groq                400 JSON {success:false, code, message}
    Llama 3.3 70B
    JSON-mode
        │
        ▼
[5] Parse AI Output        Code — normalizes schema, clamps enums,
        │                   sorts action items by priority
        ▼
[6] Should Email?          IF — recipient present AND success
        ┌─────┴─────┐
    yes │           │ no
        ▼           │
[7] Format Email           │  Code — builds styled HTML body
        │                  │
        ▼                  │
[8] Send Email             │  Gmail OAuth2 — HTML message
        │                  │
        └─────┬────────────┘
              ▼
[10] Return Meeting Notes   Respond to Webhook — 200 JSON
                              { success, data, stats, email_sent, email_to }
```

Both branches converge on node [10]. The response body uses cross-node expressions (`$('Parse AI Output').first().json`) to assemble the final payload regardless of which path executed.

---

## Step-by-step: what happens to the data

### [1] Receive Transcript (Webhook)

| Property | Value |
|---|---|
| Method | POST |
| Path | `/webhook/meeting-notes` |
| Response mode | "Respond to Webhook" (deferred — we control when to reply) |

The webhook node simply parses incoming JSON. No transformation. Anything in the POST body lands on `$input.first().json.body`.

---

### [2] Validate Input (Code node)

**Why this exists:** We need to fail fast on garbage input before spending a Groq API call.

What it does:

```javascript
const body = $input.first().json.body || $input.first().json;
const transcript = body.transcript;
const recipient  = (body.email || body.to || '').toString().trim();
const subject    = (body.subject || '').toString().trim();

if (!transcript)                  → 400 MISSING_TRANSCRIPT
if (transcript.length < 20)       → 400 TRANSCRIPT_TOO_SHORT
if (transcript.length > 50000)    → 400 TRANSCRIPT_TOO_LONG
if (!emailRegex.test(recipient))  → silently drop recipient (don't fail the whole call)
```

It outputs:
```json
{
  "valid": true,
  "transcript": "...",
  "length": 837,
  "recipient": "fa7793876@gmail.com",
  "subject": ""
}
```

The 20-char minimum keeps obvious garbage out. The 50k-char ceiling is a token-cost guardrail (Llama 3.3 70B context is much bigger, but we don't need to spend it).

**Why silently drop a bad email?** Because the email step is *optional*. We don't want a malformed email field to kill an otherwise-valid request.

---

### [3] Is Valid? (IF node)

A single boolean check: `$json.valid === true`.

- True branch → goes to the AI step
- False branch → goes straight to `Return Validation Error` (node 11), which formats a 400 response

---

### [4] Generate AI Notes (HTTP Request to Groq)

This is the heart of the workflow. It POSTs to `https://api.groq.com/openai/v1/chat/completions` with three key configurations:

| Setting | Value | Why |
|---|---|---|
| `model` | `llama-3.3-70b-versatile` | Largest open Llama on Groq, best instruction-following |
| `temperature` | `0.15` | Low — we want stable, deterministic minutes, not creativity |
| `max_tokens` | `3000` | Enough headroom for rich multi-section output |
| `response_format` | `{ "type": "json_object" }` | Forces Groq to emit valid JSON — eliminates parse errors |
| `timeout` | `60000` ms | Llama 70B on Groq is fast, but allow headroom |
| `neverError` | `true` | Don't bubble up HTTP errors — let `Parse AI Output` handle them |

The body interpolates the transcript safely via `{{ JSON.stringify($json.transcript) }}`, which escapes quotes, newlines, and other characters that would otherwise break the JSON payload.

### Prompt engineering — the system message

The system prompt is designed for **structure + accuracy + no hallucination**. Key passages:

> "You are a senior executive assistant who writes professional, board-quality meeting minutes."

This anchors the persona — better than "AI assistant," which produces casual output.

> "Never invent facts. If something is unclear or missing, use an empty string or empty array."

Hallucination prevention. Without this line, Llama will invent attendees and decisions.

> "Convert relative dates (e.g. 'Friday', 'next week') to clear phrasing but do not fabricate calendar dates."

Stops it from pretending it knows the actual date.

> "Prioritize action items as 'high', 'medium', or 'low' based on stated urgency or impact. Default to 'medium' when unclear."

Forces a triage decision, with a sensible default. Crucial for downstream UI (the email's color-coded pills).

The schema is then dictated **exactly** with placeholder JSON. Because we also pass `response_format: json_object`, Groq enforces this at the API level.

---

### [5] Parse AI Output (Code node)

The model returns JSON, but we still don't trust it. This node hardens the response:

1. **Error short-circuit** — if Groq returned `{error: ...}`, surface it as `AI_API_ERROR`.
2. **Empty completion guard** — `!response.choices[0]` → `AI_INVALID_RESPONSE`.
3. **Strip fences just in case** — even with `json_object` mode, paranoia is cheap:
   ```javascript
   cleaned = cleaned.replace(/^```json\s*/i, '').replace(/^```\s*/i, '').replace(/```\s*$/i, '');
   ```
4. **Try/catch the JSON.parse** — yields `AI_PARSE_ERROR` with `raw` for debugging.
5. **Schema normalization** — every field passes through helpers:
   ```javascript
   const asString = v => typeof v === 'string' ? v : '';
   const asArray  = v => Array.isArray(v) ? v : [];
   const normalizePriority = p =>
     ['high','medium','low'].includes(String(p).toLowerCase())
       ? String(p).toLowerCase()
       : 'medium';
   ```
   No nulls, no nested undefineds escape this node.
6. **Sort action items by priority**:
   ```javascript
   const priorityOrder = { high: 0, medium: 1, low: 2 };
   normalized.action_items.sort((a,b) => priorityOrder[a.priority] - priorityOrder[b.priority]);
   ```
   So the email and JSON response always show urgent items first.
7. **Compute stats** — counts that the email's stat bar consumes:
   ```javascript
   stats: {
     attendee_count, topic_count, decision_count,
     action_item_count, high_priority
   }
   ```

Output shape:
```json
{
  "success": true,
  "data": { /* normalized schema */ },
  "stats": { /* counts */ },
  "generated_at": "ISO-8601"
}
```

---

### [6] Should Email? (IF node)

Two conditions, both must be true:
1. `$json.success === true` — don't email an AI failure
2. `$('Validate Input').first().json.recipient` is non-empty — only email if recipient provided

If either is false, jump straight to `Return Meeting Notes` and skip the Gmail step.

---

### [7] Format Email (Code node)

This is the biggest node by line count. It builds a fully styled HTML email with inline CSS (email clients strip `<style>` blocks, so everything must be inline).

Key techniques:

**HTML escaping** — every piece of model output goes through:
```javascript
const esc = s => String(s||'')
  .replace(/&/g,'&amp;').replace(/</g,'&lt;').replace(/>/g,'&gt;')
  .replace(/"/g,'&quot;').replace(/'/g,'&#39;');
```
Without this, a transcript containing `<script>` would land in the email as live HTML.

**Priority pills** — a color lookup map:
```javascript
const priorityStyle = {
  high:   { bg:'#fee2e2', fg:'#991b1b', label:'High'   },
  medium: { bg:'#fef3c7', fg:'#92400e', label:'Medium' },
  low:    { bg:'#d1fae5', fg:'#065f46', label:'Low'    }
};
```
The same `chip()` helper renders attendees, speakers, and owners as styled pills.

**Conditional sections** — Risks, Open Questions, Next Steps, and Next Meeting are only rendered if non-empty. Avoids "Risks: None" noise.

**Stat bar** — a 5-column flex container above the sections, sourced from `parsed.stats`.

**Subject line fallback chain:**
1. User-supplied `subject` from the request body
2. AI-extracted `meeting_title` + date
3. Generic "Meeting Notes — [today]"

Output:
```json
{
  "recipient": "fa7793876@gmail.com",
  "subject": "Meeting Minutes - Q1 Sync - Friday",
  "html": "<!DOCTYPE html>...",
  "parsed": { /* pass-through of upstream data */ }
}
```

---

### [8] Send Email (Gmail OAuth2)

Pure plumbing — the heavy lifting was in node 7.

```json
{
  "sendTo":    "={{ $json.recipient }}",
  "subject":   "={{ $json.subject }}",
  "emailType": "html",
  "message":   "={{ $json.html }}"
}
```

The Gmail node uses OAuth2 — the account that authenticated the credential is the **sender** address. The recipient is dynamic per request.

---

### [10] Return Meeting Notes (Respond to Webhook)

Closes the loop. The response body uses **cross-node expressions** to assemble its payload from upstream nodes, regardless of whether the email path executed:

```javascript
{
  success:      $('Parse AI Output').first().json.success,
  data:         $('Parse AI Output').first().json.data,
  stats:        $('Parse AI Output').first().json.stats,
  generated_at: $('Parse AI Output').first().json.generated_at,
  email_sent:   !!($('Validate Input').first().json.recipient && success),
  email_to:     $('Validate Input').first().json.recipient || null
}
```

Returns HTTP 200 with `Content-Type: application/json`.

---

### [11] Return Validation Error

The only path that returns HTTP 400.

```json
{
  "success": false,
  "message": "Transcript is missing",
  "code": "MISSING_TRANSCRIPT"
}
```

---

## The output schema (what callers actually get)

```typescript
type Response = {
  success: boolean;
  data: {
    meeting_title:     string;          // 'Team Meeting' if not derivable
    meeting_date:      string;          // empty if not stated; not fabricated
    attendees:         string[];
    executive_summary: string;          // 3-5 polished sentences
    key_topics: Array<{
      topic:    string;
      details:  string;
      speakers: string[];
    }>;
    decisions: Array<{
      decision:  string;
      rationale: string;
      owner:     string;
    }>;
    action_items: Array<{               // sorted high → medium → low
      task:     string;
      owner:    string;
      deadline: string;
      priority: 'high' | 'medium' | 'low';
    }>;
    risks_and_blockers: string[];
    open_questions:     string[];
    next_steps:         string;
    next_meeting:       string;
  };
  stats: {
    attendee_count:    number;
    topic_count:       number;
    decision_count:    number;
    action_item_count: number;
    high_priority:     number;
  };
  generated_at: string;                  // ISO-8601
  email_sent:   boolean;
  email_to:     string | null;
};
```

---

## Error handling — what fails where

| Failure | Caught by | Surfaced as |
|---|---|---|
| Missing transcript | Validate Input (2) | 400 `MISSING_TRANSCRIPT` |
| Transcript < 20 chars | Validate Input (2) | 400 `TRANSCRIPT_TOO_SHORT` |
| Transcript > 50000 chars | Validate Input (2) | 400 `TRANSCRIPT_TOO_LONG` |
| Bad email format | Validate Input (2) | Silently dropped; JSON-only flow |
| Groq HTTP error | HTTP Request (4) `neverError:true` → Parse AI Output (5) | 200, `success:false`, `AI_API_ERROR` |
| Groq empty completion | Parse AI Output (5) | 200, `AI_INVALID_RESPONSE` |
| Groq non-JSON output | Parse AI Output (5) | 200, `AI_PARSE_ERROR` with `raw` for debugging |
| Groq timeout (60s) | HTTP Request (4) | Same as HTTP error path |
| Gmail send failure | Gmail node | Execution halts; error visible in n8n Executions tab |

The HTTP node's `neverError: true` is deliberate — without it, a 429 or 500 from Groq would tank the execution before we could surface a clean error JSON to the caller.

---

## Where the PowerShell test script fits in

`test-webhook.ps1` is the calling convention reference.

### Invocation
```powershell
cd C:\Users\fahad\OneDrive\Desktop\N8n
.\test-webhook.ps1 -Email "fa7793876@gmail.com"
```

### What the script does
1. Builds the POST body in PowerShell hashtable form, then `ConvertTo-Json`.
2. Calls `Invoke-RestMethod` with a 120s timeout.
3. On success:
   - Saves the raw response to `output/meeting-notes_<timestamp>.json`
   - Builds a parallel `.txt` file with the same data as plain-text minutes
   - Pretty-prints to console with ANSI colors: red for HIGH-priority action items, yellow for MEDIUM, green for LOW
4. On failure:
   - Surfaces the HTTP status and response body
   - Suggests likely causes (test URL vs prod URL, missing credential, etc.)

### Parameters

| Parameter | Purpose |
|---|---|
| `-WebhookUrl` | Override the endpoint (e.g. swap test URL for production) |
| `-Transcript` | Inline transcript string |
| `-TranscriptFile` | Path to a .txt file containing the transcript |
| `-Email` | Triggers the Gmail branch |
| `-Subject` | Override the auto-generated subject line |
| `-OutDir` | Where to save the JSON + TXT artifacts (default: `.\output`) |

---

## Customization points

This is where to edit if you want to change behavior.

| To change... | Edit... |
|---|---|
| Min/max transcript length | `Validate Input` node, the two `length` checks |
| AI model or provider | `Generate AI Notes` node — URL, model field, and credential |
| Temperature / token budget | `Generate AI Notes` node JSON body |
| The qualification rubric (sections, fields) | `Generate AI Notes` system prompt |
| Defaulting / clamping logic | `Parse AI Output` node, the `asString` / `asArray` helpers |
| Action-item sort order | `Parse AI Output` — `priorityOrder` map |
| Email visual style | `Format Email` node, inline CSS within the HTML template literal |
| Subject line strategy | `Format Email` node, the `subject = customSubject || ...` line |
| What HTTP code validation errors return | `Return Validation Error` — `responseCode` in `options` |
| Response shape | `Return Meeting Notes` — the `responseBody` expression |

---

## Why each design choice

**Why a separate `Validate Input` Code node instead of inline IF conditions?**
Because validation logic compounds (email format + transcript length + size limits + multiple error codes). Keeping it in one Code node means a single place to extend.

**Why `Respond to Webhook` mode instead of "Last Node"?**
Because there are two terminal nodes (success and validation error) returning different status codes. The "Last Node" mode can't distinguish.

**Why send the transcript as `{{ JSON.stringify($json.transcript) }}`?**
Because the JSON body in the HTTP node is itself a JSON document. Raw interpolation of a transcript containing `"` or `\n` would corrupt the payload. `JSON.stringify` produces a properly-escaped JSON string literal.

**Why `neverError: true` on the HTTP node?**
Because a 429 (rate limit) or 500 (Groq outage) would otherwise halt the workflow with a generic n8n error. With `neverError`, the Groq error body lands in the next node's `$json.error`, and `Parse AI Output` formats it into a clean caller-facing response.

**Why two IF nodes (`Is Valid?` and `Should Email?`)?**
They guard different concerns at different stages. `Is Valid?` is input gating (don't spend money on garbage). `Should Email?` is output routing (don't error if no recipient was supplied).

**Why merge both `Should Email?` branches into the same `Return Meeting Notes`?**
A Respond to Webhook node can be the target of multiple inbound connections. Whichever path fires triggers the response. The cross-node expressions (`$('Parse AI Output').first()`) work in both cases because Parse AI Output always ran upstream.

**Why escape model output before rendering as HTML?**
Because a transcript can literally contain `<script>alert(1)</script>`. The model will faithfully echo it. Without `esc()`, the email body would inject script in any email client that renders it as live HTML.

**Why a stats bar in the email?**
Because executives skim. The five numbers at the top tell them whether the meeting produced anything, before they decide to read the body.

**Why sort action items by priority server-side?**
Because the email and JSON both consume the same ordered array. If sorting happened in the email node only, JSON consumers would get a different order. Single source of truth in `Parse AI Output`.

---

## What the email actually looks like

```
┌──────────────────────────────────────────────────────┐
│ ░░ MEETING MINUTES ░░  (blue gradient banner)        │
│ Q1 Engineering Sync                                  │
│ Friday, May 16, 2026                                 │
├──────────────────────────────────────────────────────┤
│ ┌──────┬──────┬──────────┬────────────┬───────────┐ │
│ │  4   │  3   │    2     │     5      │     2     │ │
│ │ Att. │ Top. │ Decisions│ Actions    │ High-Pri  │ │
│ └──────┴──────┴──────────┴────────────┴───────────┘ │
│                                                      │
│ ATTENDEES                                            │
│ [John] [Sarah] [Mike] [Priya]                        │
│                                                      │
│ EXECUTIVE SUMMARY                                    │
│ The team aligned on the UI redesign timeline...      │
│                                                      │
│ KEY DISCUSSION TOPICS                                │
│ ┌── 1. UI redesign ─────────────────────────────┐   │
│ │ Final designs needed by Friday for demo.       │   │
│ │ [John]                                         │   │
│ └────────────────────────────────────────────────┘   │
│ ┌── 2. Database migration ──────────────────────┐   │
│ │ ...                                            │   │
│ │ [Sarah]                                        │   │
│ └────────────────────────────────────────────────┘   │
│                                                      │
│ DECISIONS                                            │
│ 1. Migration runs on staging Friday                 │
│    Rationale: Weekend buffer for rollback           │
│    [Owner: Sarah]                                   │
│                                                      │
│ ACTION ITEMS (sorted by priority)                    │
│ ┌─┬──────────────────────┬──────┬────────┬───────┐  │
│ │#│ Task                 │Owner │Deadline│Prio   │  │
│ ├─┼──────────────────────┼──────┼────────┼───────┤  │
│ │1│ Complete UI redesign │ John │Friday  │[HIGH] │  │
│ │2│ DB migration script  │Sarah │Wed     │[MED]  │  │
│ │3│ Release notes        │Priya │Thu     │[MED]  │  │
│ │4│ Send demo schedule   │ John │EOD     │[LOW]  │  │
│ └─┴──────────────────────┴──────┴────────┴───────┘  │
│                                                      │
│ RISKS & BLOCKERS                                     │
│ ! Payment provider rate limits                       │
│                                                      │
│ NEXT MEETING                                         │
│ Monday 2 PM                                          │
└──────────────────────────────────────────────────────┘
```

Priority pills are color-coded: red (high), amber (medium), green (low).

---

## Quick reference — calling conventions

### Minimal request (JSON only, no email)
```http
POST /webhook/meeting-notes
Content-Type: application/json

{ "transcript": "..." }
```

### Full request (JSON + email)
```http
POST /webhook/meeting-notes
Content-Type: application/json

{
  "transcript": "...",
  "email": "fa7793876@gmail.com",
  "subject": "Q1 Engineering Sync — Notes"
}
```

### From PowerShell
```powershell
.\test-webhook.ps1                                              # default sample
.\test-webhook.ps1 -Email "fa7793876@gmail.com"                 # adds email step
.\test-webhook.ps1 -TranscriptFile .\my-meeting.txt -Email "fa7793876@gmail.com"
.\test-webhook.ps1 -WebhookUrl "https://.../webhook/meeting-notes" -Email "fa7793876@gmail.com"
```

---

## Files in this folder

```
N8n/
├── workflow.json         ← The importable workflow described above
├── test-webhook.ps1      ← PowerShell reference client
├── README.md             ← (this file)
└── output/               ← Auto-created on first run
    ├── meeting-notes_<timestamp>.json   ← raw response
    └── meeting-notes_<timestamp>.txt    ← human-readable minutes
```

`workflow.json` is self-contained — it carries the full node graph, the AI prompt, the email template, and all the JS code. There is no external code dependency.

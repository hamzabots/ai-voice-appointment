# n8n Workflow — node by node

One workflow, one webhook, a Switch that fans out by tool name. Tested on n8n 1.x.

## Node order (this ordering is load-bearing)

```
[1  Webhook  POST /webhook/vapi-server]
        │
[2  Code: Normalize + Auth]
        │
[3  Switch: function_name]
   ├─0 get_properties     → [A1 HTTP GET properties]  → [A2 Code: Format]
   ├─1 check_availability → [B1 HTTP GET time_slots]  → [B2 Code: Format]
   ├─2 book_viewing       → [C1 HTTP POST rpc/book_slot] → [C2 Code: Format]
   └─x fallback           → [F1 Code: Unknown tool]
        │  (all four converge)
[4  Respond to Webhook]        ← Vapi gets its answer HERE
        │
[5  HTTP POST call_logs]       ← logging happens AFTER, off the critical path
        │
[6  IF: booking succeeded?]
        ├─true → [7 HTTP POST Google Calendar event]
        │              │
        │        [8 Check Booking (NoOp)]
        └─false → ─────┘
```

**Why respond before logging and emailing.** Vapi abandons a tool call that
takes too long and the agent apologises to a live caller. An SMTP handshake is
1–3 seconds; a call_logs insert is another round trip. Putting them after the
Respond node moves them off the caller's clock entirely. n8n continues executing
the workflow after Respond to Webhook fires — this is the single highest-value
structural change versus the naive layout.

**Why the log node isn't between Format and Respond.** If it were, `$json` at
the Respond node would be Supabase's insert acknowledgement, not your `results`
payload, and Vapi would receive garbage. This is the most common way this
workflow breaks. Keep logging downstream, and reference formatter output by node
name, never by `$json`.

---

## Credentials

Create one n8n **Header Auth** credential named `Supabase Service`:

| Field | Value |
|---|---|
| Name | `Authorization` |
| Value | `Bearer <service_role key>` |

Then on every HTTP Request node set Authentication → Generic → Header Auth →
`Supabase Service`, and add one header parameter manually:

| Header | Value |
|---|---|
| `apikey` | your **anon** key |

Supabase wants both. `apikey` identifies the project; `Authorization` carries the
privilege. Writes need `service_role`; the anon key alone returns 401.

Store the project URL as an n8n environment variable or paste it inline. Below,
`SUPABASE_URL` means `https://YOUR-PROJECT.supabase.co`.

---

## [1] Webhook

| Setting | Value |
|---|---|
| HTTP Method | POST |
| Path | `vapi-server` |
| Respond | **Using 'Respond to Webhook' Node** |
| Raw body | off |

Production URL: `http://localhost:5678/webhook/vapi-server`
(Note: the **test** URL has `/webhook-test/` in it. Vapi must point at the
production path, and the workflow must be **Active**. Half of all "Vapi gets
nothing" reports are this.)

## [2] Code — Normalize + Auth

Mode: **Run Once for All Items**.

```javascript
const item = $input.first().json;

// Vapi's shape has moved between versions; accept all of them.
const body  = item.body ?? item;
const msg   = body.message ?? body;
const calls = msg.toolCallList ?? msg.toolCalls ?? [];
const tc    = calls[0] ?? {};
const fn    = tc.function ?? {};

let args = fn.arguments ?? {};
if (typeof args === 'string') {
  try { args = JSON.parse(args); } catch (e) { args = {}; }
}

// Shared-secret gate. The ngrok URL is public.
const headers = $('Webhook').first().json.headers ?? {};
const secret  = headers['x-vapi-secret'] ?? headers['X-Vapi-Secret'];
const authed  = secret === $env.VAPI_SHARED_SECRET;

return [{
  json: {
    authed,
    started_at:    Date.now(),
    tool_call_id:  tc.id ?? null,
    function_name: authed ? (fn.name ?? 'unknown') : 'unauthorized',
    args,
    vapi_call_id:  msg.call?.id ?? null,
    caller_phone:  msg.call?.customer?.number ?? null,
  }
}];
```

Set `VAPI_SHARED_SECRET` in your n8n environment to the same string you put in
Vapi's custom header. If you're running n8n via docker-compose, add it under
`environment:` and restart. An unauthenticated request falls through to the
fallback branch and gets a generic refusal — it never touches the database.

## [3] Switch

Mode: **Rules**. Value to match: `{{ $json.function_name }}`.

| Output | Operation | Value |
|---|---|---|
| 0 | equals | `get_properties` |
| 1 | equals | `check_availability` |
| 2 | equals | `book_viewing` |
| Fallback | — | send to extra output → F1 |

---

## Branch A — get_properties

### [A1] HTTP Request

| | |
|---|---|
| Method | GET |
| URL | `SUPABASE_URL/rest/v1/properties?is_active=eq.true&select=id,name,address,property_type,bedrooms,price_range,description&order=id` |
| Options → Response | Never Error → **on** |

### [A2] Code — Format properties

```javascript
const meta = $('Normalize').first().json;
const rows = $input.all().map(i => i.json).flat().filter(r => r && r.id);

if (rows.length === 0) {
  return [{ json: {
    outcome: 'error',
    results: [{ toolCallId: meta.tool_call_id,
      result: "I'm not able to pull up our listings at the moment. Can I take your number and have an agent call you back?" }]
  }}];
}

const lines = rows.map(p =>
  `${p.name}, reference ${p.id}. A ${p.bedrooms} bedroom ${p.property_type} at ${p.address}. Asking ${p.price_range}. ${p.description}`
).join(' ');

return [{ json: {
  outcome: 'success',
  results: [{ toolCallId: meta.tool_call_id,
    result: `We have ${rows.length} properties available for viewing. ${lines} Summarise these for the caller in your own words and ask which one they would like to see.` }]
}}];
```

Note the trailing instruction. Without it the model reads the whole block aloud,
reference IDs and all, and the caller hears forty seconds of estate-agent copy.

---

## Branch B — check_availability

### [B1] HTTP Request

| | |
|---|---|
| Method | GET |
| URL | `SUPABASE_URL/rest/v1/time_slots?property_id=eq.{{ $json.args.property_id }}&slot_date=eq.{{ $json.args.preferred_date }}&is_booked=eq.false&select=slot_date,slot_time,duration_minutes&order=slot_time` |
| Options → Response | Never Error → **on** |

A malformed date makes PostgREST return 400 with a JSON error body rather than
rows; B2 detects that instead of the node throwing.

### [B2] Code — Format availability

```javascript
const meta = $('Normalize').first().json;
const args = meta.args ?? {};
const id   = meta.tool_call_id;

const reply = (outcome, text) => [{ json: {
  outcome, results: [{ toolCallId: id, result: text }]
}}];

if (!args.property_id || !/^\d{4}-\d{2}-\d{2}$/.test(args.preferred_date ?? '')) {
  return reply('bad_arguments',
    'I need both the property and a specific date. Ask the caller which day suits them.');
}

const today = new Date().toISOString().slice(0, 10);
if (args.preferred_date < today) {
  return reply('date_in_past',
    `${args.preferred_date} has already passed. Confirm which upcoming date the caller meant.`);
}

const rows = $input.all().map(i => i.json).flat().filter(r => r && r.slot_time);

if (rows.length === 0) {
  return reply('no_slots',
    `There is nothing open on ${args.preferred_date} for that property. Offer the caller the following day or another property.`);
}

const spoken = t => {
  const [h, m] = t.split(':').map(Number);
  const suffix = h < 12 ? 'in the morning' : h < 17 ? 'in the afternoon' : 'in the evening';
  const h12 = h % 12 === 0 ? 12 : h % 12;
  return m === 0 ? `${h12} ${suffix}` : `${h12} ${String(m).padStart(2,'0')} ${suffix}`;
};

const times = rows.map(r => `${r.slot_time.slice(0,5)} (say it as "${spoken(r.slot_time)}")`).join(', ');

return reply('success',
  `Open viewing times on ${args.preferred_date}: ${times}. Each viewing runs ${rows[0].duration_minutes} minutes. Offer these to the caller conversationally. When they choose, pass the time back to book_viewing in 24-hour HH:MM form.`);
```

Handing the model both the machine form and the spoken form is deliberate — it
stops the agent saying "fourteen hundred hours" to a caller while still getting
`14:00` back into `book_viewing`.

---

## Branch C — book_viewing

One HTTP call. All the atomicity lives in `book_slot()` in `schema.sql`.

### [C1] HTTP Request

| | |
|---|---|
| Method | POST |
| URL | `SUPABASE_URL/rest/v1/rpc/book_slot` |
| Send Body | on, JSON |
| Header | `Content-Type: application/json` |
| Options → Response | Never Error → **on** |
| Options → Timeout | 8000 ms |

Body (Expression mode):

```
={{ JSON.stringify({
  p_property_id:  $json.args.property_id  ?? null,
  p_slot_date:    $json.args.slot_date    ?? null,
  p_slot_time:    $json.args.slot_time    ?? null,
  p_caller_name:  $json.args.caller_name  ?? null,
  p_caller_email: $json.args.caller_email ?? null,
  p_notes:        $json.args.notes        ?? null,
  p_caller_phone: $json.caller_phone,
  p_vapi_call_id: $json.vapi_call_id
}) }}
```

### [C2] Code — Format booking

```javascript
const meta = $('Normalize').first().json;
const r    = $input.first().json ?? {};
const id   = meta.tool_call_id;

const reply = (outcome, text, extra = {}) => [{ json: {
  outcome, results: [{ toolCallId: id, result: text }], ...extra
}}];

// PostgREST error, network failure, or a nulled RETURNS JSONB
if (!r || typeof r.ok === 'undefined') {
  return reply('error',
    'The booking system did not respond. Apologise, take the caller\u2019s number, and say an agent will call back to confirm.');
}

if (r.ok !== true) {
  const messages = {
    property_not_found: 'That property reference is not one of ours. Call get_properties and confirm which property the caller means.',
    slot_taken:         'That time was booked by someone else moments ago. Apologise briefly and offer the other times still open that day.',
    slot_not_found:     'That time is not one of our viewing slots. Re-check availability for that date and offer a valid time.',
    date_in_past:       'That date has already passed. Confirm the correct upcoming date with the caller.'
  };
  return reply(r.outcome,
    messages[r.outcome] ?? 'The booking could not be completed. Apologise and offer to have an agent call back.');
}

return reply('success',
  `Booking confirmed. Read this back to the caller: ${r.property_name} at ${r.address}, on ${r.slot_date} at ${r.slot_time}, with ${r.agent_name}. ${r.caller_email ? 'A confirmation email is on its way.' : 'No email was taken, so confirm the details verbally.'} Then ask if there is anything else.`,
  { booking: r });
```

---

## [F1] Code — fallback

```javascript
const meta = $('Normalize').first().json;
const denied = meta.authed === false;
return [{ json: {
  outcome: denied ? 'unauthorized' : 'unknown_tool',
  error_message: denied ? 'bad or missing X-Vapi-Secret' : `unrecognised tool: ${meta.function_name}`,
  results: [{ toolCallId: meta.tool_call_id,
    result: "I can't help with that one. I can look up our properties, check viewing times, or book you in." }]
}}];
```

## [4] Respond to Webhook

| | |
|---|---|
| Respond With | JSON |
| Response Body | `={{ JSON.stringify({ results: $json.results }) }}` |
| Response Code | 200 |

Always 200. A 4xx or 5xx makes Vapi treat the tool as failed and play the
`request-failed` message, discarding the perfectly good explanation you just
wrote in `result`.

## [5] HTTP Request — call_logs

| | |
|---|---|
| Method | POST |
| URL | `SUPABASE_URL/rest/v1/call_logs` |
| Headers | `Content-Type: application/json`, `Prefer: return=minimal` |
| Options → Response | Never Error → **on** |

Body (Expression mode):

```
={{ JSON.stringify({
  vapi_call_id:   $('Normalize').first().json.vapi_call_id,
  caller_phone:   $('Normalize').first().json.caller_phone,
  tool_called:    $('Normalize').first().json.function_name,
  tool_arguments: $('Normalize').first().json.args,
  tool_response:  $json.results,
  outcome:        $json.outcome,
  error_message:  $json.error_message ?? null,
  latency_ms:     Date.now() - $('Normalize').first().json.started_at
}) }}
```

`JSON.stringify` over the whole object is the point. Building the body field by
field in n8n's JSON editor coerces `tool_arguments` to a quoted string, and it
lands in the JSONB column as `"{\"property_id\":...}"` — queryable only with
string functions. Ask me how I know.

`Never Error` on this node matters: a logging failure must never take down a
live call. The caller already got their answer three nodes ago.

## [6] IF — Is Booking?

Checks whether the Respond to Webhook output was a successful booking.

Condition (Expression mode):
```
={{ $('Respond to Webhook').first().json.results[0].result.includes('Booking confirmed') }}
```

References the Respond to Webhook node by name because `$json` at this point
is the Supabase call_logs insert acknowledgement (empty), not the formatter
output.

## [7] HTTP Request — Create Calendar Event

Uses `n8n-nodes-base.httpRequest` with predefined Google Calendar OAuth2
credential — **not** the built-in Google Calendar node, which crashes the
entire workflow at load time if the credential has any issue.

| | |
|---|---|
| Method | POST |
| URL | `https://www.googleapis.com/calendar/v3/calendars/primary/events` |
| Authentication | Predefined Credential Type → Google Calendar (OAuth2) |
| Send Body | on, JSON |
| Options → Response | Never Error → **on** |

Body (Expression mode):
```
={{ JSON.stringify({
  summary: "Property Viewing: " + $('Respond to Webhook').first().json.results[0].result.split("Read this back to the caller: ")[1].split(",")[0],
  location: $('Respond to Webhook').first().json.results[0].result.split("at ")[1].split(",")[0],
  description: "Booked via Voice AI Agent. " + $('Respond to Webhook').first().json.results[0].result.split("Read this back to the caller: ")[1],
  start: { dateTime: $('Respond to Webhook').first().json.results[0].result.match(/on (\d{4}-\d{2}-\d{2}) at (\d{2}:\d{2})/)?.[1] + "T" + $('Respond to Webhook').first().json.results[0].result.match(/on (\d{4}-\d{2}-\d{2}) at (\d{2}:\d{2})/)?.[2] + ":00", timeZone: "Asia/Kolkata" },
  end: { dateTime: $('Respond to Webhook').first().json.results[0].result.match(/on (\d{4}-\d{2}-\d{2}) at (\d{2}:\d{2})/)?.[1] + "T" + (parseInt($('Respond to Webhook').first().json.results[0].result.match(/at (\d{2}):/)?.[1]) + "").padStart(2,"0") + ":30:00", timeZone: "Asia/Kolkata" },
  reminders: { useDefault: false, overrides: [{ method: "popup", minutes: 60 }] }
}) }}
```

## [8] NoOp — Check Booking

Both the true and false branches from the IF node converge here. This is a
no-operation node that simply terminates the workflow cleanly.

---

## Failure modes and what to check

| Symptom | Cause |
|---|---|
| Vapi gets nothing | Workflow inactive, or Vapi points at `/webhook-test/` |
| Agent says "something went wrong" | `toolCallId` didn't echo, or response wasn't `{results:[...]}` |
| Every request hits the fallback | `VAPI_SHARED_SECRET` not set in n8n's environment |
| 401 from Supabase | anon key in `Authorization`; needs `service_role` |
| Empty array from Supabase | PostgREST filters are `eq.value`, not `= value` |
| `tool_arguments` is a string in the DB | Body wasn't built with a single `JSON.stringify` |
| Booking succeeds, slot stays free | You're still on the 3-call REST path. Use the RPC. |
| Agent books yesterday | Date injection missing from the Vapi system prompt |
| Long pause then an apology | Email or logging is upstream of Respond to Webhook |

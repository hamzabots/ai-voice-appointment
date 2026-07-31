# Voice AI Booking Agent — Real Estate Viewings

An inbound voice agent that answers the phone, describes available properties,
checks a live calendar, and books viewing appointments into Postgres.

Vapi handles the conversation. n8n is the backbone — routing, validation, error
handling, logging. Supabase Postgres holds the state and owns the concurrency
guarantees.

```
Caller → Vapi → tunnel → n8n → Supabase
                          ↓
                    call_logs + Google Calendar event
```

Full data flow and the reasoning behind the structure: [docs/architecture.md](docs/architecture.md)

---

## What this demonstrates

Anyone can wire up a Vapi agent that talks. The parts that decide whether real
customers have a bad day are further back:

- **Bookings are atomic.** Slot claim and booking insert happen inside one
  Postgres function. `test/curl-tests.sh` fires five simultaneous requests at
  one slot and asserts exactly one wins.
- **The response beats the side effects.** Vapi gets its answer before logging
  and email run, so nothing the caller doesn't care about sits on their clock.
- **Every failure has a scripted recovery.** Slot taken, property unknown, date
  in the past, garbled arguments, unknown tool, bad auth — each returns a
  sentence that tells the agent what to say next, never a 500.
- **Every tool call is logged**, success or failure, with arguments, response,
  outcome code and latency.
- **Bookings land in Google Calendar.** Successful bookings create a calendar
  event with property name, location, time, and agent details.
- **The webhook is authenticated.** An ngrok URL is public; without a shared
  secret anyone who finds it can write to your bookings table.

---

## Setup

### 1. Database — 10 min

Supabase → SQL Editor → paste `schema.sql` → Run.

Verify: `properties` = 3 rows, `time_slots` = 63 rows (3 × 7 days × 3 slots).

Copy your project URL, `anon` key and `service_role` key from Settings → API.

### 2. n8n — 1–2 hrs

Follow [docs/workflow-guide.md](docs/workflow-guide.md) node by node.

n8n workflow JSON exports break across versions, so the workflow is documented
rather than dumped. Every code node is copy-paste ready.

Set `VAPI_SHARED_SECRET` in n8n's environment before you start — the auth gate
rejects everything without it, which looks like a broken workflow.

### 3. Test before touching Vapi — 15 min

```bash
export VAPI_SHARED_SECRET='your-secret'
./test/curl-tests.sh
```

14 assertions including the concurrency test. Get them all green first.
Debugging a race condition through a phone call is not a good time.

### 4. Vapi — 1 hr

```bash
ngrok http 5678
```

Then follow [docs/vapi-setup.md](docs/vapi-setup.md): system prompt (**including
the date injection**), three tool definitions, server URL, custom header.

Re-run the test suite against the ngrok URL before dialling in:

```bash
URL=https://YOUR-ID.ngrok-free.app/webhook/vapi-server ./test/curl-tests.sh
```

### 5. Google Calendar — 15 min

Create a Google Calendar OAuth2 credential in n8n (Settings → Credentials →
Google Calendar OAuth2 API). The workflow creates a calendar event on every
successful booking with property details, time, and location.

---

## Where this diverges from a naive build

| Naive | Here | Because |
|---|---|---|
| GET slot → POST booking → PATCH slot | One `book_slot()` RPC | The 3-call version is a TOCTOU race. It double-books. |
| Log, email, then respond | Respond, then log and email | Dead air on a live call; Vapi times the tool out |
| `book_viewing(slot_id: uuid)` | `(property_id, date, time)` | LLMs corrupt UUIDs; TTS reads them aloud |
| Prompt with no date | Date injected via Liquid | "Next Tuesday" resolves to a training-cutoff date otherwise |
| Open webhook | Shared-secret header | The tunnel URL is public |
| Currency glyphs in the DB | Spoken-form strings | TTS says "rupee one point two see arr" |
| Response body from `$json` | Referenced by node name | `$json` after the log node is Supabase's ack, not your payload |

---

## Demo script — 4 min

**0:00 Setup.** "Inbound voice agent for property viewings. Vapi for the
conversation, n8n as the backbone, Postgres for state. The interesting part
isn't that it talks — it's what happens when two people want the same slot."

**0:20 n8n canvas.** Webhook → normalize → switch → three branches. Point at
Respond to Webhook and note that logging and email are downstream of it, and
why.

**0:50 Database.** `properties`, `time_slots` seeded, `bookings` empty. Open
`book_slot()` and read the `UPDATE ... WHERE is_booked = false` line out loud.
That's the whole concurrency story in one clause.

**1:20 The test suite.** Run `./test/curl-tests.sh`. All green. Let the race
test land: five simultaneous bookings, one winner.

**2:00 Live call.** "What do you have available?" → "Tell me about the
Whitefield place, can I see it tomorrow?" → pick 2 PM → give a name → confirmed.

**3:20 Results.** Refresh `bookings` — the row, with the Vapi call ID. Refresh
`time_slots` — 2 PM now booked. Refresh `call_logs` — every tool call from that
conversation with latencies.

**3:50 Close.** "Failure paths return a sentence the agent can say, never an
error. Every call is logged whether it books or not. Known limits are in the
README."

If something breaks on camera, don't re-record. Open the n8n execution log, find
the node, say what's wrong. That is the actual job.

---

## Files

```
├── README.md
├── schema.sql                  tables, indexes, book_slot(), seed data
├── docs/
│   ├── architecture.md         data flow, design decisions, known limits
│   ├── vapi-setup.md           system prompt, tool JSON, payload reference
│   └── workflow-guide.md       n8n node by node
└── test/
    └── curl-tests.sh           14 assertions incl. concurrency
```

Stack: Vapi · n8n (self-hosted) · Supabase Postgres · Google Calendar · ngrok. All free tier.

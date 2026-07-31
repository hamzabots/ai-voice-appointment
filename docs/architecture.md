# Architecture

## Data flow

```
Caller (PSTN or Vapi web widget)
   │
   ▼
┌──────────────────────────────────────────────┐
│ VAPI ASSISTANT                               │
│  transcriber → LLM → TTS                     │
│  system prompt carries today's IST date      │
│  tools: get_properties                       │
│         check_availability                   │
│         book_viewing                         │
└───────────────┬──────────────────────────────┘
                │ POST, one server URL for all tools
                │ header: X-Vapi-Secret
                ▼
┌──────────────────────────────────────────────┐
│ NGROK / CLOUDFLARE TUNNEL → localhost:5678   │
└───────────────┬──────────────────────────────┘
                ▼
┌──────────────────────────────────────────────┐
│ N8N — single workflow                        │
│                                              │
│  Webhook                                     │
│    → Normalize + auth gate                   │
│    → Switch on function name                 │
│        ├ get_properties     GET  properties  │
│        ├ check_availability GET  time_slots  │
│        ├ book_viewing       POST rpc/book_slot│
│        └ fallback                            │
│    → RESPOND TO WEBHOOK  ◄── caller unblocked│
│    → write call_logs        (off hot path)   │
│    → create Google Calendar (off hot path)   │
└───────────────┬──────────────────────────────┘
                ▼
┌──────────────────────────────────────────────┐
│ SUPABASE POSTGRES                            │
│  properties · time_slots · bookings          │
│  call_logs                                   │
│  book_slot()  ← claim + insert, one txn      │
└──────────────────────────────────────────────┘
```

## Three decisions worth defending in an interview

### Booking is one transaction, not three HTTP calls

The intuitive implementation is: GET the slot, check `is_booked = false`, POST
the booking, PATCH the slot. Every step succeeds in testing. It is also a
textbook time-of-check-to-time-of-use race — two callers can both pass the GET
before either writes, and you have double-booked a viewing. Load is irrelevant;
the window is the network round trip, and two people calling about the same
listing on the same evening is the *normal* case for a hot property, not an
edge case.

`book_slot()` collapses it into `UPDATE ... WHERE is_booked = false`, which
takes a row lock. Concurrent losers get zero rows and a clean `slot_taken`.
`test/curl-tests.sh` fires five simultaneous bookings at one slot and asserts
exactly one winner.

The transaction also gives free rollback: if the booking insert violates a
constraint, the slot claim unwinds with it. The REST version leaves the slot
marked booked with no booking behind it — a slot nobody can ever have.

A partial unique index on `bookings(slot_id) WHERE status = 'confirmed'` backs
this up at the schema level, so even a future code path that bypasses the RPC
can't create a second live booking.

### The response goes out before the side effects

`Respond to Webhook` sits immediately after the formatter nodes. Logging and
email run downstream of it. A caller is on an open phone line; every hundred
milliseconds of SMTP handshake is dead air they interpret as a dropped call.
Vapi will eventually abandon the tool call and make the agent apologise for
something that in fact succeeded.

This also means a logging outage cannot take down bookings. `call_logs` writes
run with n8n's *Never Error* option set — observability is not allowed to
become a dependency.

### Nothing opaque crosses the LLM boundary

`book_viewing` takes `property_id` + `slot_date` + `slot_time`, not a slot UUID.
An LLM asked to carry a 36-character hex string across three conversational
turns will corrupt it, and a TTS engine handed a list containing UUIDs will
sometimes read one to a human being. The `UNIQUE (property_id, slot_date,
slot_time)` constraint makes the human-readable tuple just as precise a key.

## Observability

`call_logs` gets a row per tool call regardless of outcome, with the raw
arguments, the response, the outcome code, and end-to-end latency in
milliseconds.

```sql
-- what actually happens on calls
select outcome, count(*), round(avg(latency_ms)) as avg_ms
from call_logs group by 1 order by 2 desc;

-- reconstruct any single call
select created_at, tool_called, outcome, tool_arguments
from call_logs where vapi_call_id = 'xxx' order by created_at;

-- funnel: how many callers who checked availability actually booked
select count(*) filter (where tool_called = 'check_availability') as checked,
       count(*) filter (where tool_called = 'book_viewing' and outcome = 'success') as booked
from call_logs;
```

## Known limits

| Limit | Consequence | Fix if this were production |
|---|---|---|
| Free ngrok URL rotates on restart | Vapi server URL goes stale | Cloudflare Tunnel, or deploy n8n |
| No cancel / reschedule tool | Agent deflects to the office | Fourth tool + `cancel_booking()` RPC |
| Slots pre-seeded, not synced | Diverges from the agent's real diary | Google Calendar two-way sync (one-way create done) |
| Email captured by voice | Transcription errors on addresses | SMS to the number already in the payload |
| No slot hold during the call | Slot can vanish mid-conversation | Soft reservation with a 3-minute TTL |
| Single n8n instance on localhost | No redundancy | Any managed host |
| Times are naive local (IST) | Breaks for multi-city listings | Store the property's IANA timezone |

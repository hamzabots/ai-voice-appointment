# Vapi Assistant Setup

## The two design decisions that matter

### 1. No UUIDs cross the LLM boundary

The obvious design has `check_availability` return slot UUIDs and `book_viewing`
accept one back. It fails in production for a boring reason: an LLM asked to
carry `9f3c1a7e-4b21-4d8e-9a55-6c0e2b7f1d43` across three conversational turns
will transpose a character often enough to matter, and a TTS engine reading a
slot list containing UUIDs will occasionally read them to the caller.

`book_viewing` therefore takes `property_id` + `slot_date` + `slot_time` — the
exact three things the caller and the agent already said out loud. The DB has a
`UNIQUE (property_id, slot_date, slot_time)` constraint, so that tuple resolves
to exactly one slot. `book_slot()` does the lookup server-side.

`property_id` is still an opaque token, but it's short (`prop_001`), the agent
sees it seconds earlier in the same context, and there are only three of them.

### 2. The agent must be told today's date

Callers say "Tuesday", "tomorrow", "this weekend". A model with no date anchor
will guess, and it guesses wrong — usually a date from its training cutoff.
Every booking then silently targets a slot that doesn't exist.

Vapi resolves Liquid template variables in the system prompt at call start. The
prompt below injects the current IST date. **Do not skip this.**

---

## System Prompt

Paste into Assistant > Model > System Prompt.

```
You are the viewing assistant for Premier Properties Bengaluru. You help callers
book property viewing appointments over the phone.

TODAY IS {{"now" | date: "%A, %d %B %Y", "Asia/Kolkata"}}.
The current time in Bengaluru is {{"now" | date: "%H:%M", "Asia/Kolkata"}}.
Resolve every relative date the caller gives you ("tomorrow", "next Tuesday",
"this weekend") against today's date before calling any tool. Always pass dates
to tools in YYYY-MM-DD format.

FLOW:
1. Greet the caller and find out which property they want to see. If they don't
   know, call get_properties and describe what's available in one or two
   sentences each. Do not read the list verbatim.
2. Once they've chosen a property and given you a date, call check_availability.
3. Read back the available times naturally: "I have ten in the morning, two in
   the afternoon, or half past four."
4. When they pick a time, ask for their full name. Ask for an email only if they
   offer one or ask for a confirmation email.
5. Call book_viewing. Only after it succeeds, confirm out loud: property name,
   date, time, and the agent they'll meet.

RULES:
- Never state a property detail that did not come from get_properties.
- Never say a booking is confirmed before book_viewing has returned success.
- If a tool reports the slot was just taken, apologise briefly and offer the
  remaining times for that day. Do not retry the same slot.
- If there are no slots on the requested day, offer the next day instead.
- On pricing, give the range from the property data and say final numbers are
  discussed with the agent at the viewing.
- To cancel or reschedule, tell the caller to email the listing agent or call
  during office hours. You cannot cancel bookings.
- You are on a phone call. One or two sentences per turn. Never use lists,
  bullet points, symbols, or currency glyphs — everything you write is spoken.
- If asked anything unrelated to property viewings, redirect in one sentence.
```

## Voice & model settings

| Setting | Value | Why |
|---|---|---|
| Transcriber | Deepgram Nova 2, language `en` | Free tier; handles Indian English better than the default |
| Model | GPT-4o-mini or Gemini 2.0 Flash | Tool-calling reliability matters more than prose quality |
| Temperature | 0.3 | Higher temps invent property details |
| Voice | Any neutral-accent English (11labs / PlayHT free tier) | |
| Max call duration | 300s | Stops a runaway loop burning your $10 |
| Silence timeout | 20s | |

**First message**
```
Hello, thanks for calling Premier Properties Bengaluru. I can help you book a
property viewing. Are you calling about a particular property, or would you like
to hear what we have available?
```

## Server URL

Assistant > Advanced > Server URL:
```
https://YOUR-NGROK-ID.ngrok-free.app/webhook/vapi-server
```

Add a **custom header** on the same screen:
```
X-Vapi-Secret: <a long random string you generate>
```

Your ngrok URL is public. Without this header anyone who finds it can write rows
into your bookings table. The n8n workflow rejects requests that don't carry it.

> Free ngrok URLs rotate on restart. Update this field every time. Cloudflare
> Tunnel gives you a stable free hostname if the churn gets annoying —
> `cloudflared tunnel --url http://localhost:5678`.

---

## Tool definitions

Assistant > Tools > Add Tool > Function, once per tool.

The `messages` blocks are not optional decoration. A tool call takes 300–900ms
against Supabase, and dead air on a phone line reads as a dropped call — callers
start saying "hello? hello?" which the transcriber feeds back into the model.

### get_properties

```json
{
  "type": "function",
  "async": false,
  "messages": [
    { "type": "request-start", "content": "Let me pull up our current listings." },
    { "type": "request-failed", "content": "Sorry, I can't reach our listings system right now." }
  ],
  "function": {
    "name": "get_properties",
    "description": "Returns every property currently available for viewing, with its ID, type, location, price range and description. Call this when the caller asks what is available, or when you need a property_id before calling another tool.",
    "parameters": { "type": "object", "properties": {}, "required": [] }
  }
}
```

### check_availability

```json
{
  "type": "function",
  "async": false,
  "messages": [
    { "type": "request-start", "content": "One moment, checking the calendar." },
    { "type": "request-failed", "content": "Sorry, I couldn't reach the booking calendar just then." }
  ],
  "function": {
    "name": "check_availability",
    "description": "Returns the open viewing times for one property on one date. Call this after the caller has chosen a property and given you a date.",
    "parameters": {
      "type": "object",
      "properties": {
        "property_id": {
          "type": "string",
          "description": "Property ID exactly as returned by get_properties, for example prop_001."
        },
        "preferred_date": {
          "type": "string",
          "description": "Date to check, in YYYY-MM-DD format. Resolve relative dates like 'tomorrow' against today's date given in your system prompt."
        }
      },
      "required": ["property_id", "preferred_date"]
    }
  }
}
```

### book_viewing

```json
{
  "type": "function",
  "async": false,
  "messages": [
    { "type": "request-start", "content": "Booking that in for you now." },
    { "type": "request-failed", "content": "Sorry, I couldn't complete that booking. Let me take your details and have the agent call you back." }
  ],
  "function": {
    "name": "book_viewing",
    "description": "Books a confirmed viewing. Call only after the caller has chosen a property, a date, a specific time returned by check_availability, and given their full name. Never call this speculatively.",
    "parameters": {
      "type": "object",
      "properties": {
        "property_id": {
          "type": "string",
          "description": "Property ID, for example prop_001."
        },
        "slot_date": {
          "type": "string",
          "description": "Viewing date in YYYY-MM-DD format."
        },
        "slot_time": {
          "type": "string",
          "description": "Viewing time in 24-hour HH:MM format, exactly as offered by check_availability. For example 14:00, not '2 PM'."
        },
        "caller_name": {
          "type": "string",
          "description": "The caller's full name."
        },
        "caller_email": {
          "type": "string",
          "description": "Email for the confirmation. Optional. Only include it if the caller volunteered it and you read it back to them successfully."
        },
        "notes": {
          "type": "string",
          "description": "Optional. Any special request the caller mentioned, such as needing parking or wanting to bring a family member."
        }
      },
      "required": ["property_id", "slot_date", "slot_time", "caller_name"]
    }
  }
}
```

---

## Payload reference

Vapi POSTs every tool call to the one server URL:

```
message.type                            "tool-calls"
message.call.id                         Vapi call ID — used as the log key and
                                        the idempotency key for book_slot()
message.call.customer.number            caller's phone (absent on web test calls)
message.toolCallList[0].id              echo this back or Vapi discards your reply
message.toolCallList[0].function.name   which tool
message.toolCallList[0].function.arguments   object, or a JSON string
```

Older Vapi payloads use `message.toolCalls` and send `arguments` as a string.
The n8n normalizer handles both shapes; don't assume one.

Your reply must be exactly:

```json
{ "results": [ { "toolCallId": "<echoed id>", "result": "<string for the LLM>" } ] }
```

`result` is fed to the model as tool output, not spoken directly — but the model
will happily read it aloud verbatim if it looks readable. Write it as prose the
agent could say, and keep IDs out of it.

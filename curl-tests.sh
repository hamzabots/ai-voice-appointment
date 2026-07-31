#!/usr/bin/env bash
# Exercises the n8n webhook the way Vapi does. Run before touching Vapi.
#
#   ./curl-tests.sh                 # against localhost
#   URL=https://x.ngrok-free.app/webhook/vapi-server ./curl-tests.sh
#
# Requires: curl, jq

set -uo pipefail

URL="${URL:-http://localhost:5678/webhook/vapi-server}"
SECRET="${VAPI_SHARED_SECRET:-changeme}"
TODAY=$(date +%F)
TOMORROW=$(date -d '+1 day' +%F 2>/dev/null || date -v+1d +%F)
YESTERDAY=$(date -d '-1 day' +%F 2>/dev/null || date -v-1d +%F)

pass=0; fail=0

call() {  # call <tool> <args-json> [call-id] [secret]
  curl -s -X POST "$URL" \
    -H 'Content-Type: application/json' \
    -H "X-Vapi-Secret: ${4:-$SECRET}" \
    -d "$(cat <<JSON
{"message":{"type":"tool-calls",
 "call":{"id":"${3:-test-$RANDOM}","customer":{"number":"+919876543210"}},
 "toolCallList":[{"id":"tc_$RANDOM","type":"function",
   "function":{"name":"$1","arguments":$2}}]}}
JSON
)"
}

check() {  # check <name> <response> <substring-that-must-appear>
  if printf '%s' "$2" | jq -e '.results[0].result' >/dev/null 2>&1 \
     && printf '%s' "$2" | jq -r '.results[0].result' | grep -qi -- "$3"; then
    echo "  PASS  $1"; pass=$((pass+1))
  else
    echo "  FAIL  $1"
    echo "        expected to contain: $3"
    echo "        got: $(printf '%s' "$2" | head -c 300)"
    fail=$((fail+1))
  fi
}

echo "Target: $URL"
echo
echo "--- happy path ---"

R=$(call get_properties '{}')
check "get_properties returns listings" "$R" "prop_001"

R=$(call check_availability "{\"property_id\":\"prop_001\",\"preferred_date\":\"$TOMORROW\"}")
check "check_availability returns slots" "$R" "10:00"

R=$(call book_viewing "{\"property_id\":\"prop_001\",\"slot_date\":\"$TOMORROW\",\"slot_time\":\"10:00\",\"caller_name\":\"Ananya Rao\",\"caller_email\":\"ananya@example.com\"}" "happy-001")
check "book_viewing confirms" "$R" "confirmed"

echo
echo "--- idempotency: Vapi retried the same tool call ---"

R=$(call book_viewing "{\"property_id\":\"prop_001\",\"slot_date\":\"$TOMORROW\",\"slot_time\":\"10:00\",\"caller_name\":\"Ananya Rao\"}" "happy-001")
check "same call_id replay still succeeds" "$R" "confirmed"

echo
echo "--- error paths ---"

R=$(call book_viewing "{\"property_id\":\"prop_001\",\"slot_date\":\"$TOMORROW\",\"slot_time\":\"10:00\",\"caller_name\":\"Someone Else\"}" "other-002")
check "double-book is rejected" "$R" "booked by someone else"

R=$(call check_availability "{\"property_id\":\"prop_999\",\"preferred_date\":\"$TOMORROW\"}")
check "unknown property, no slots" "$R" "nothing open"

R=$(call book_viewing "{\"property_id\":\"prop_999\",\"slot_date\":\"$TOMORROW\",\"slot_time\":\"10:00\",\"caller_name\":\"Test\"}")
check "unknown property on booking" "$R" "not one of ours"

R=$(call book_viewing "{\"property_id\":\"prop_002\",\"slot_date\":\"$TOMORROW\",\"slot_time\":\"03:15\",\"caller_name\":\"Test\"}")
check "nonexistent time rejected" "$R" "not one of our viewing slots"

R=$(call check_availability "{\"property_id\":\"prop_001\",\"preferred_date\":\"$YESTERDAY\"}")
check "past date rejected" "$R" "already passed"

R=$(call check_availability '{"property_id":"prop_001","preferred_date":"next tuesday"}')
check "unparseable date rejected" "$R" "specific date"

R=$(call check_availability '{"property_id":"prop_001"}')
check "missing argument handled" "$R" "specific date"

R=$(call fly_me_to_the_moon '{}')
check "unknown tool handled" "$R" "can't help with that"

R=$(call get_properties '{}' "auth-001" "wrong-secret")
check "bad shared secret rejected" "$R" "can't help with that"

echo
echo "--- race: 5 simultaneous bookings on one slot ---"
echo "    exactly one should win"

SLOT_TIME="14:00"
for i in 1 2 3 4 5; do
  call book_viewing "{\"property_id\":\"prop_003\",\"slot_date\":\"$TOMORROW\",\"slot_time\":\"$SLOT_TIME\",\"caller_name\":\"Racer $i\"}" "race-$i" \
    > "/tmp/race_$i.json" &
done
wait
WINS=$(grep -li "confirmed" /tmp/race_*.json | wc -l | tr -d ' ')
if [ "$WINS" = "1" ]; then
  echo "  PASS  exactly 1 winner of 5"; pass=$((pass+1))
else
  echo "  FAIL  $WINS winners of 5 — the claim is not atomic"; fail=$((fail+1))
fi
rm -f /tmp/race_*.json

echo
echo "=============================="
echo " $pass passed, $fail failed"
echo "=============================="
echo
echo "Now verify in Supabase:"
echo "  select count(*) from bookings;                  -- 2 (Ananya + one racer)"
echo "  select count(*) from time_slots where is_booked; -- 2"
echo "  select outcome, count(*) from call_logs group by 1;"
echo
echo "Reset between runs:"
echo "  delete from bookings; delete from call_logs;"
echo "  update time_slots set is_booked = false;"

[ "$fail" -eq 0 ]

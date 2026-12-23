#!/usr/bin/env bash
# ABOUTME: End-to-end acceptance tests for all-day events and boolean arguments (#58), run against the installed Pontemac.app.
# ABOUTME: Drives pontemac-server through the MCP Inspector CLI; writes only to the "iMCP Tests" calendar and deletes what it creates.

set -euo pipefail

SERVER="${IMCP_SERVER:-/Applications/Pontemac.app/Contents/MacOS/pontemac-server}"
CALENDAR="iMCP Tests"
TITLE="iMCP e2e all-day $$"
DAY1="2027-03-01"
DAY2="2027-03-02"
DAY3="2027-03-03"

# Calls one tool and prints the tool's JSON payload. Exits nonzero when the tool reports an error.
call() {
    local tool="$1"
    shift
    local args=()
    for kv in "$@"; do args+=(--tool-arg "$kv"); done
    local raw
    raw=$(npx -y @modelcontextprotocol/inspector --cli "$SERVER" \
        --method tools/call --tool-name "$tool" ${args[@]+"${args[@]}"} 2>/dev/null) || true
    payload <<<"$raw"
}

# Prints the text of a tool result on stdin. Exits nonzero on a tool error or when there is no result at all.
payload() {
    local raw
    raw=$(cat)
    if ! jq -e '.content[0].text' >/dev/null 2>&1 <<<"$raw"; then
        echo "no tool result: $raw" >&2
        return 1
    fi
    if [ "$(jq -r '.isError // false' <<<"$raw")" = "true" ]; then
        jq -r '.content[0].text' <<<"$raw" >&2
        return 1
    fi
    jq -r '.content[0].text' <<<"$raw"
}

# Calls one tool with raw JSON arguments, bypassing the Inspector, which rejects values that break the schema.
call_raw() {
    local request
    request=$(jq -cn --arg tool "$1" --argjson args "$2" \
        '{jsonrpc: "2.0", id: 2, method: "tools/call", params: {name: $tool, arguments: $args}}')
    {
        echo '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{},"clientInfo":{"name":"inspector-cli","version":"1.0"}}}'
        sleep 1
        echo '{"jsonrpc":"2.0","method":"notifications/initialized"}'
        echo "$request"
        sleep 3
    } | "$SERVER" 2>/dev/null | jq -c 'select(.id == 2) | .result' | payload
}

# Prints a local time on day $1 as ISO 8601 with its UTC offset, which the date parser requires.
at() { date -j -f '%Y-%m-%d %H:%M:%S' "$1 $2" +%Y-%m-%dT%H:%M:%S%z | sed -E 's/(..)$/:\1/'; }

# Prints an ISO 8601 timestamp, ending in Z or an offset such as -05:00, as Unix seconds.
epoch() { date -j -f '%Y-%m-%dT%H:%M:%S%z' "$(sed -E 's/Z$/+0000/; s/:([0-9]{2})$/\1/' <<<"$1")" +%s; }

# Prints an ISO 8601 UTC timestamp as a local calendar day.
local_day() { date -j -r "$(date -j -u -f '%Y-%m-%dT%H:%M:%SZ' "$1" +%s)" +%Y-%m-%d; }

# Assertion helpers take a JSON payload on stdin so --self-test can feed them doctored input.
assert_all_day() { jq -e --argjson want "$1" '.isAllDay == $want' >/dev/null; }
assert_no_warnings() { jq -e '(.warnings // []) | length == 0' >/dev/null; }
assert_listed() { jq -e --arg id "$1" 'any(.[]; .identifier == $id)' >/dev/null; }
assert_days() {
    local json
    json=$(cat)
    [ "$(local_day "$(jq -r .start <<<"$json")")" = "$1" ] && [ "$(local_day "$(jq -r .end <<<"$json")")" = "$2" ]
}
# Compares start and end with two ISO 8601 times that carry a UTC offset.
assert_times() {
    local json
    json=$(cat)
    [ "$(epoch "$(jq -r .start <<<"$json")")" = "$(epoch "$1")" ] && [ "$(epoch "$(jq -r .end <<<"$json")")" = "$(epoch "$2")" ]
}

# Each test runs in its own subshell: ID is the one event it created, deleted when the subshell exits.
ID=""
cleanup() {
    local status=$?
    if [ -n "$ID" ] && ! call events_delete "identifier=$ID" "span=futureEvents" >/dev/null 2>&1; then
        echo "LEFTOVER event $ID in \"$CALENDAR\""
        status=1
    fi
    exit "$status"
}
fail() { echo "FAIL $1: $2 (events of this run are titled \"$TITLE ...\")"; exit 1; }

# Creates an event from 09:00 on day $2 to 10:00 on day $3 and sets ID and OUT. $1 is the test name.
create() {
    local name="$1" first="$2" last="$3"
    shift 3
    OUT=$(call events_create "title=$TITLE $name" "calendar=$CALENDAR" "start=$(at "$first" 09:00:00)" "end=$(at "$last" 10:00:00)" "$@" 2>&1) \
        || fail "$name" "events_create rejected: $OUT"
    ID=$(jq -r .identifier <<<"$OUT")
}

check_all_day_create() {
    local name="$1" last="$2" got
    create "$name" "$DAY1" "$last" "isAllDay=true"
    assert_all_day true <<<"$OUT" || fail "$name" "create response isAllDay != true"
    assert_no_warnings <<<"$OUT" || fail "$name" "create response has warnings"
    got=$(call events_get "identifier=$ID")
    assert_all_day true <<<"$got" || fail "$name" "get isAllDay != true"
    assert_days "$DAY1" "$last" <<<"$got" || fail "$name" "wrong first or last day: $got"
}

test_one_day() { check_all_day_create one_day "$DAY1"; }
test_multi_day() { check_all_day_create multi_day "$DAY3"; }

test_unreadable_flag() {
    local out args
    args=$(jq -cn --arg title "$TITLE unreadable_flag" --arg calendar "$CALENDAR" --arg start "$(at "$DAY1" 09:00:00)" \
        --arg end "$(at "$DAY1" 10:00:00)" '{$title, $calendar, $start, $end, isAllDay: "maybe"}')
    if out=$(call_raw events_create "$args" 2>&1); then
        ID=$(jq -r .identifier <<<"$out")
        fail unreadable_flag "events_create accepted isAllDay=maybe"
    fi
    grep -q "isAllDay" <<<"$out" || fail unreadable_flag "error does not name isAllDay: $out"
}

# Plain days are the form the tool descriptions recommend.
test_plain_days() {
    OUT=$(call events_create "title=$TITLE plain_days" "calendar=$CALENDAR" "start=$DAY1" "end=$DAY3" "isAllDay=true" 2>&1) \
        || fail plain_days "events_create rejected: $OUT"
    ID=$(jq -r .identifier <<<"$OUT")
    assert_all_day true <<<"$OUT" || fail plain_days "isAllDay != true"
    assert_days "$DAY1" "$DAY3" <<<"$OUT" || fail plain_days "wrong first or last day: $OUT"
}

# Runs events_update on ID and sets OUT. $1 is the test name.
update() {
    local name="$1"
    shift
    OUT=$(call events_update "identifier=$ID" "$@" 2>&1) || fail "$name" "events_update $* rejected: $OUT"
}

test_update() {
    local nine ten
    nine=$(at "$DAY1" 09:00:00)
    ten=$(at "$DAY1" 10:00:00)
    create update "$DAY1" "$DAY1"
    assert_all_day false <<<"$OUT" || fail update "event created without isAllDay is all-day"
    update update "isAllDay=true"
    assert_all_day true <<<"$OUT" || fail update "timed to all-day: flag"
    assert_days "$DAY1" "$DAY1" <<<"$OUT" || fail update "timed to all-day: days: $OUT"
    update update "location=Here"
    assert_all_day true <<<"$OUT" || fail update "leaving isAllDay out changed the flag"
    assert_days "$DAY1" "$DAY1" <<<"$OUT" || fail update "leaving isAllDay out changed the days: $OUT"
    ! call events_update "identifier=$ID" "isAllDay=false" >/dev/null 2>&1 || fail update "all-day to timed accepted without dates"
    update update "isAllDay=false" "start=$nine" "end=$ten"
    OUT=$(call events_get "identifier=$ID")
    assert_all_day false <<<"$OUT" || fail update "all-day to timed: flag"
    assert_times "$nine" "$ten" <<<"$OUT" || fail update "all-day to timed: times: $OUT"
}

# An evening event that ends at midnight converts to one day, not two.
test_midnight_end() {
    OUT=$(call events_create "title=$TITLE midnight_end" "calendar=$CALENDAR" "start=$(at "$DAY1" 20:00:00)" "end=$(at "$DAY2" 00:00:00)" 2>&1) \
        || fail midnight_end "events_create rejected: $OUT"
    ID=$(jq -r .identifier <<<"$OUT")
    update midnight_end "isAllDay=true"
    assert_days "$DAY1" "$DAY1" <<<"$OUT" || fail midnight_end "wrong days: $OUT"
}

# A rejected update must leave nothing behind for the next update to save.
test_rejected_update() {
    local args
    create rejected_update "$DAY1" "$DAY1"
    args=$(jq -cn --arg identifier "$ID" '{$identifier, title: "SHOULD NOT SAVE", isAllDay: "maybe"}')
    ! call_raw events_update "$args" >/dev/null 2>&1 || fail rejected_update "events_update accepted isAllDay=maybe"
    update rejected_update "location=Here"
    jq -e --arg t "$TITLE rejected_update" '.title == $t' >/dev/null <<<"$OUT" || fail rejected_update "title from the rejected update was saved"
}

# Pontemac cannot create repeating events, so Calendar's own scripting does (macOS asks once to allow it).
test_repeating() {
    local range=("calendars=[\"$CALENDAR\"]" "start=2027-06-01T00:00:00Z" "end=2027-07-01T00:00:00Z") name="$TITLE repeating" mine
    osascript - "$CALENDAR" "$name" >/dev/null <<'OSA' || fail repeating "Calendar scripting could not create the event"
on run {calendarName, eventName}
    set d to current date
    set day of d to 1
    set year of d to 2027
    set month of d to June
    set day of d to 7
    set time of d to 9 * hours
    tell application "Calendar" to tell calendar calendarName
        make new event with properties {summary:eventName, start date:d, end date:d + 1 * hours, recurrence:"FREQ=WEEKLY;COUNT=3"}
    end tell
end run
OSA
    for _ in 1 2 3 4 5; do
        OUT=$(call events_fetch "${range[@]}") || fail repeating "fetch failed"
        ID=$(jq -r --arg t "$name" 'first(.[] | select(.title == $t) | .identifier) // ""' <<<"$OUT")
        [ -z "$ID" ] || break
        sleep 1
    done
    [ -n "$ID" ] || fail repeating "the repeating event never appeared"
    ! call events_update "identifier=$ID" "isAllDay=true" >/dev/null 2>&1 || fail repeating "accepted all-day for one occurrence"
    update repeating "isAllDay=true" "span=futureEvents"
    OUT=$(call events_fetch "${range[@]}") || fail repeating "fetch after update failed"
    mine=$(jq -c --arg t "$name" '[.[] | select(.title == $t)] | sort_by(.start)' <<<"$OUT")
    [ "$(jq length <<<"$mine")" = 3 ] || fail repeating "expected 3 occurrences: $mine"
    local i=0 day
    for day in 2027-06-07 2027-06-14 2027-06-21; do
        jq ".[$i]" <<<"$mine" | assert_all_day true || fail repeating "$day is not all-day"
        jq ".[$i]" <<<"$mine" | assert_days "$day" "$day" || fail repeating "$day has the wrong days: $mine"
        i=$((i + 1))
    done
}

# includeAllDay=false was ignored for the same reason isAllDay was.
test_fetch_filter() {
    local range=("calendars=[\"$CALENDAR\"]" "start=$(at "$DAY1" 00:00:00)" "end=$(at "$DAY3" 23:59:59)")
    create fetch_filter "$DAY1" "$DAY1" "isAllDay=true"
    OUT=$(call events_fetch "${range[@]}") || fail fetch_filter "default fetch failed"
    assert_listed "$ID" <<<"$OUT" || fail fetch_filter "all-day event missing from the default fetch"
    OUT=$(call events_fetch "${range[@]}" "includeAllDay=false") || fail fetch_filter "filtered fetch failed"
    ! assert_listed "$ID" <<<"$OUT" || fail fetch_filter "includeAllDay=false still lists it"
}

# Proves each assertion can pass on a positive and fail on a negative, without touching Calendar.
self_test() {
    local ok=0 day='{"start":"2027-03-01T17:00:00Z","end":"2027-03-03T17:00:00Z"}'
    export TZ=America/New_York
    assert_all_day true <<<'{"isAllDay":true}' || ok=1
    ! assert_all_day true <<<'{"isAllDay":false}' || ok=1
    ! assert_all_day false <<<'{"title":"x"}' || ok=1
    assert_no_warnings <<<'{"isAllDay":true}' || ok=1
    ! assert_no_warnings <<<'{"warnings":["x"]}' || ok=1
    assert_listed A <<<'[{"identifier":"A"}]' || ok=1
    ! assert_listed A <<<'[{"identifier":"B"}]' || ok=1
    assert_days 2027-03-01 2027-03-03 <<<"$day" || ok=1
    ! assert_days 2027-03-01 2027-03-02 <<<"$day" || ok=1
    ! assert_days 2027-02-28 2027-03-03 <<<"$day" || ok=1
    assert_times 2027-03-01T12:00:00-05:00 2027-03-03T12:00:00-05:00 <<<"$day" || ok=1
    ! assert_times 2027-03-01T12:00:00-05:00 2027-03-03T12:00:01-05:00 <<<"$day" || ok=1
    [ "$(at 2027-03-01 09:00:00)" = "2027-03-01T09:00:00-05:00" ] || ok=1
    [ "$(payload <<<'{"content":[{"text":"[]"}]}')" = "[]" ] || ok=1
    ! payload <<<'{"content":[{"text":"no"}],"isError":true}' 2>/dev/null || ok=1
    ! payload <<<'{"error":{"code":"usage"}}' 2>/dev/null || ok=1
    ! payload <<<'' 2>/dev/null || ok=1
    [ "$ok" = 0 ] && echo "PASS self_test" || { echo "FAIL self_test"; exit 1; }
}

if [ "${1:-}" = "--self-test" ]; then
    self_test
    exit 0
fi

if ! call calendars_list | jq -e --arg c "$CALENDAR" 'any(.[]; .title == $c and .isEditable)' >/dev/null; then
    echo "SETUP missing editable calendar \"$CALENDAR\"; create it before running (events_create would fall back to the default calendar)" >&2
    exit 2
fi

# The tests share nothing, so they run at the same time.
TESTS=("$@")
[ ${#TESTS[@]} -eq 0 ] && TESTS=(one_day multi_day plain_days unreadable_flag update \
    midnight_end rejected_update repeating fetch_filter)
PIDS=()
for t in "${TESTS[@]}"; do
    (trap cleanup EXIT; "test_$t"; echo "PASS $t") &
    PIDS+=($!)
done
STATUS=0
for pid in "${PIDS[@]}"; do wait "$pid" || STATUS=1; done
exit $STATUS

#!/usr/bin/env bash
# ABOUTME: End-to-end acceptance tests for ReminderKit-backed reminder tools, run against the installed Pontemac.app.
# ABOUTME: Drives pontemac-server through the MCP Inspector CLI; writes only to the "iMCP Tests" lists and deletes what it creates.

set -euo pipefail

SERVER="${IMCP_SERVER:-/Applications/Pontemac.app/Contents/MacOS/pontemac-server}"
PACKAGE="$(cd "$(dirname "$0")/.." && pwd)/Packages/ReminderKitBridge"
LIST="iMCP Tests"
LIST_OTHER="iMCP Tests Other"
FAILURES=0
CREATED=()
SECTIONS_TOUCHED=0
# Tag and section names carry a per-run suffix so ones left in the account by earlier runs cannot satisfy an assertion.
RUN="${IMCP_E2E_RUN:-$(date +%s)$$}"
TAG_ERRANDS="errands$RUN"
TAG_HOME="Home$RUN"
TAG_URGENT="urgent$RUN"
SEC_PRODUCE="Produce$RUN"
SEC_DAIRY="Dairy$RUN"
SEC_AISLE="Aisle$RUN"

# Calls one tool and prints the tool's JSON payload. Exits nonzero when the tool reports an error.
# A protocol error, such as an unknown tool, leaves stdout empty and puts the reason on stderr; that is an error too.
call() {
    local tool="$1"
    shift
    local args=()
    for kv in "$@"; do args+=(--tool-arg "$kv"); done
    local raw
    raw=$(npx -y @modelcontextprotocol/inspector --cli "$SERVER" \
        --method tools/call --tool-name "$tool" "${args[@]}" 2>"$ERRFILE") || true
    if [ -z "$raw" ]; then
        cat "$ERRFILE" >&2
        return 1
    fi
    if [ "$(jq -r '.isError // false' <<<"$raw")" = "true" ]; then
        jq -r '.content[0].text' <<<"$raw" >&2
        return 1
    fi
    jq -r '.content[0].text' <<<"$raw"
}

pass() { echo "PASS $1"; }
fail() {
    echo "FAIL $1: $2"
    FAILURES=$((FAILURES + 1))
}

# Assertion helpers take a JSON payload on stdin so --self-test can feed them doctored input.
assert_flagged() { jq -e --argjson want "$1" '.flagged == $want' >/dev/null; }
assert_no_warnings() { jq -e '(.warnings // []) | length == 0' >/dev/null; }
assert_summary_flagged() { jq -e --arg id "$1" --argjson want "$2" 'any(.[]; .identifier == $id and .flagged == $want)' >/dev/null; }
assert_tags() { jq -e --argjson want "$1" '.tags == $want' >/dev/null; }
assert_tag_count() { jq -e --argjson n "$1" '(.tags | length) == $n' >/dev/null; }
assert_warning_contains() { jq -e --arg w "$1" 'any((.warnings // [])[]; contains($w))' >/dev/null; }
assert_tag_listed() { jq -e --arg t "$1" 'index($t) != null' >/dev/null; }
assert_summary_tags() { jq -e --arg id "$1" --argjson want "$2" 'any(.[]; .identifier == $id and .tags == $want)' >/dev/null; }
assert_identifier() { jq -e '(.identifier | type) == "string" and (.identifier | length) > 0' >/dev/null; }
assert_same_identifier() { jq -e --arg id "$1" '.identifier == $id' >/dev/null; }
assert_section_listed() { jq -e --arg n "$1" 'any(.[]; .name == $n)' >/dev/null; }
assert_section_absent() { jq -e --arg n "$1" 'all(.[]; .name != $n)' >/dev/null; }
assert_section_count() { jq -e --arg n "$1" --argjson c "$2" '[.[] | select(.name == $n)] | length == $c' >/dev/null; }
assert_section() { jq -e --arg n "$1" '.section == $n' >/dev/null; }
assert_no_section() { jq -e 'type == "object" and (has("section") | not)' >/dev/null; }
assert_list() { jq -e --arg l "$1" '.list == $l' >/dev/null; }
assert_title() { jq -e --arg t "$1" '.title == $t' >/dev/null; }
assert_no_title() { jq -e --arg t "$1" 'all(.[]; .title != $t)' >/dev/null; }
# Error text from a failed tool call is plain text, not JSON.
assert_text_contains() { grep -qF -- "$1"; }

cleanup() {
    local run_tags="[\"$TAG_ERRANDS\",\"$TAG_HOME\",\"$TAG_URGENT\"]"
    for id in "${CREATED[@]:-}"; do
        [ -n "$id" ] || continue
        # Strip this run's tags first so a deleted reminder does not leave labels behind in the sidebar.
        call reminders_update "identifier=$id" "removeTags=$run_tags" >/dev/null 2>&1 || true
        call reminders_delete "identifier=$id" >/dev/null 2>&1 || true
    done
    [ "$SECTIONS_TOUCHED" = 1 ] && cleanup_sections
    rm -f "$ERRFILE"
}

# No MCP tool deletes a section, so rkprobe removes this run's sections directly, then the script checks none remain.
cleanup_sections() {
    swift run --package-path "$PACKAGE" rkprobe section-cleanup "$RUN" "$LIST" "$LIST_OTHER" >/dev/null 2>&1 \
        || echo "WARN section cleanup: rkprobe section-cleanup failed"
    local list left
    for list in "$LIST" "$LIST_OTHER"; do
        left=$(call reminders_sections "list=$list" 2>/dev/null) || continue
        left=$(jq -r --arg r "$RUN" '[.[].name | select(endswith($r))] | join(", ")' <<<"$left")
        [ -z "$left" ] || echo "WARN section cleanup left in \"$list\": $left"
    done
}

require_list() {
    if ! call reminders_lists | jq -e --arg l "$1" 'any(.[]; .title == $l)' >/dev/null; then
        echo "SETUP missing reminder list \"$1\"; create it before running (reminders_create would fall back to the default list)" >&2
        exit 2
    fi
}

require_test_list() {
    require_list "$LIST"
    case " ${TESTS[*]} " in *" section_move_list "*) require_list "$LIST_OTHER" ;; esac
}

create_flagged() {
    local out
    call reminders_create "title=iMCP e2e flag $$" "list=$LIST" "flagged=true"
}

# AC4: create with flagged true returns flagged true and no warnings; a fresh get agrees.
test_flag_create() {
    local out id
    out=$(create_flagged 2>&1) || { fail flag_create "reminders_create rejected: $out"; return; }
    id=$(jq -r '.identifier' <<<"$out")
    CREATED+=("$id")
    assert_flagged true <<<"$out" || { fail flag_create "create response flagged != true"; return; }
    assert_no_warnings <<<"$out" || { fail flag_create "create response has warnings"; return; }
    call reminders_get "identifier=$id" | assert_flagged true || { fail flag_create "get flagged != true"; return; }
    pass flag_create
}

# AC5: update flagged false, then get returns flagged false.
test_flag_update() {
    local out id
    out=$(create_flagged 2>&1) || { fail flag_update "reminders_create rejected: $out"; return; }
    id=$(jq -r '.identifier' <<<"$out")
    CREATED+=("$id")
    call reminders_update "identifier=$id" "flagged=false" >/dev/null 2>&1 || { fail flag_update "reminders_update rejected"; return; }
    call reminders_get "identifier=$id" | assert_flagged false || { fail flag_update "get flagged != false"; return; }
    pass flag_update
}

# AC6: the flagged reminder's summary in reminders_fetch carries flagged true.
test_fetch_flagged_field() {
    local out id
    out=$(create_flagged 2>&1) || { fail fetch_flagged_field "reminders_create rejected: $out"; return; }
    id=$(jq -r '.identifier' <<<"$out")
    CREATED+=("$id")
    call reminders_fetch "lists=[\"$LIST\"]" | assert_summary_flagged "$id" true \
        || { fail fetch_flagged_field "summary for $id lacks flagged true"; return; }
    pass fetch_flagged_field
}

# Creates a reminder in the test list tagged errands and Home and prints the create payload.
# Callers run it in $(...), a subshell, so each caller adds the identifier to CREATED itself.
create_tagged() {
    call reminders_create "title=iMCP e2e tags $$" "list=$LIST" "tags=[\"$TAG_ERRANDS\",\"$TAG_HOME\"]"
}

# #37 AC1: create with tags returns them sorted; a fresh get agrees.
test_tag_create() {
    local out id want="[\"$TAG_HOME\",\"$TAG_ERRANDS\"]"
    out=$(create_tagged 2>&1) || { fail tag_create "reminders_create rejected: $out"; return; }
    id=$(jq -r '.identifier' <<<"$out")
    CREATED+=("$id")
    assert_tags "$want" <<<"$out" || { fail tag_create "create response tags != $want"; return; }
    call reminders_get "identifier=$id" | assert_tags "$want" || { fail tag_create "get tags != $want"; return; }
    pass tag_create
}

# #37 AC2: addTags adds one tag and keeps the others.
test_tag_add() {
    local out id want="[\"$TAG_HOME\",\"$TAG_ERRANDS\",\"$TAG_URGENT\"]"
    out=$(create_tagged 2>&1) || { fail tag_add "reminders_create rejected: $out"; return; }
    id=$(jq -r '.identifier' <<<"$out")
    CREATED+=("$id")
    call reminders_update "identifier=$id" "addTags=[\"$TAG_URGENT\"]" >/dev/null 2>&1 || { fail tag_add "reminders_update rejected"; return; }
    call reminders_get "identifier=$id" | assert_tags "$want" || { fail tag_add "get tags != $want"; return; }
    pass tag_add
}

# #37 AC3: removeTags removes one tag and keeps the others.
test_tag_remove() {
    local out id want="[\"$TAG_HOME\",\"$TAG_URGENT\"]"
    out=$(create_tagged 2>&1) || { fail tag_remove "reminders_create rejected: $out"; return; }
    id=$(jq -r '.identifier' <<<"$out")
    CREATED+=("$id")
    call reminders_update "identifier=$id" "addTags=[\"$TAG_URGENT\"]" >/dev/null 2>&1 || { fail tag_remove "reminders_update addTags rejected"; return; }
    call reminders_update "identifier=$id" "removeTags=[\"$TAG_ERRANDS\"]" >/dev/null 2>&1 || { fail tag_remove "reminders_update removeTags rejected"; return; }
    call reminders_get "identifier=$id" | assert_tags "$want" || { fail tag_remove "get tags != $want"; return; }
    pass tag_remove
}

# #37 AC4: a leading # and a case-only variant collapse to one stored tag.
test_tag_dedupe() {
    local out id upper="Errands$RUN"
    out=$(call reminders_create "title=iMCP e2e tag dedupe $$" "list=$LIST" "tags=[\"#$TAG_ERRANDS\",\"$upper\"]" 2>&1) \
        || { fail tag_dedupe "reminders_create rejected: $out"; return; }
    id=$(jq -r '.identifier' <<<"$out")
    CREATED+=("$id")
    call reminders_get "identifier=$id" | assert_tag_count 1 || { fail tag_dedupe "get returned other than one tag"; return; }
    pass tag_dedupe
}

# #37 AC5: removing a tag the reminder lacks succeeds, leaves tags alone, and warns.
test_tag_remove_missing() {
    local out id upd want="[\"$TAG_HOME\",\"$TAG_ERRANDS\"]"
    out=$(create_tagged 2>&1) || { fail tag_remove_missing "reminders_create rejected: $out"; return; }
    id=$(jq -r '.identifier' <<<"$out")
    CREATED+=("$id")
    upd=$(call reminders_update "identifier=$id" 'removeTags=["missing"]' 2>&1) || { fail tag_remove_missing "reminders_update rejected: $upd"; return; }
    assert_warning_contains "tag 'missing' not on reminder" <<<"$upd" || { fail tag_remove_missing "warnings lack \"tag 'missing' not on reminder\""; return; }
    call reminders_get "identifier=$id" | assert_tags "$want" || { fail tag_remove_missing "get tags != $want"; return; }
    pass tag_remove_missing
}

# #37 AC6: reminders_tags lists tags added by create and by update.
test_tags_list() {
    local out id tags
    out=$(create_tagged 2>&1) || { fail tags_list "reminders_create rejected: $out"; return; }
    id=$(jq -r '.identifier' <<<"$out")
    CREATED+=("$id")
    call reminders_update "identifier=$id" "addTags=[\"$TAG_URGENT\"]" >/dev/null 2>&1 || { fail tags_list "reminders_update rejected"; return; }
    tags=$(call reminders_tags 2>&1) || { fail tags_list "reminders_tags rejected: $tags"; return; }
    assert_tag_listed "$TAG_ERRANDS" <<<"$tags" || { fail tags_list "reminders_tags lacks $TAG_ERRANDS"; return; }
    assert_tag_listed "$TAG_URGENT" <<<"$tags" || { fail tags_list "reminders_tags lacks $TAG_URGENT"; return; }
    pass tags_list
}

# #37 AC7: the tagged reminder's summary in reminders_fetch carries its tags.
test_fetch_tags_field() {
    local out id want="[\"$TAG_HOME\",\"$TAG_ERRANDS\"]"
    out=$(create_tagged 2>&1) || { fail fetch_tags_field "reminders_create rejected: $out"; return; }
    id=$(jq -r '.identifier' <<<"$out")
    CREATED+=("$id")
    call reminders_fetch "lists=[\"$LIST\"]" | assert_summary_tags "$id" "$want" \
        || { fail fetch_tags_field "summary for $id lacks tags $want"; return; }
    pass fetch_tags_field
}

# Creates (or finds) a section and prints its payload.
section_create() {
    call reminders_section_create "list=$1" "name=$2"
}

# Creates a reminder in the test list, optionally in a section, and prints the create payload.
# Callers run it in $(...), a subshell, so each caller adds the identifier to CREATED itself.
create_in_section() {
    local title="$1" section="${2:-}"
    if [ -n "$section" ]; then
        call reminders_create "title=$title" "list=$LIST" "section=$section"
    else
        call reminders_create "title=$title" "list=$LIST"
    fi
}

# #39 AC1: creating a section returns an identifier and reminders_sections then lists it.
# Runs first in the default order: it asserts the section is absent before creating it.
test_section_create() {
    local before out
    before=$(call reminders_sections "list=$LIST" 2>&1) || { fail section_create "reminders_sections rejected: $before"; return; }
    assert_section_absent "$SEC_PRODUCE" <<<"$before" || { fail section_create "$SEC_PRODUCE exists before create; run section_create first"; return; }
    out=$(section_create "$LIST" "$SEC_PRODUCE" 2>&1) || { fail section_create "reminders_section_create rejected: $out"; return; }
    assert_identifier <<<"$out" || { fail section_create "create response lacks identifier"; return; }
    call reminders_sections "list=$LIST" | assert_section_listed "$SEC_PRODUCE" \
        || { fail section_create "reminders_sections lacks $SEC_PRODUCE"; return; }
    pass section_create
}

# #39 AC2: creating the same section again returns the existing identifier and no duplicate.
test_section_create_idempotent() {
    local first second id
    first=$(section_create "$LIST" "$SEC_PRODUCE" 2>&1) || { fail section_create_idempotent "first create rejected: $first"; return; }
    id=$(jq -r '.identifier' <<<"$first")
    second=$(section_create "$LIST" "$SEC_PRODUCE" 2>&1) || { fail section_create_idempotent "second create rejected: $second"; return; }
    assert_same_identifier "$id" <<<"$second" || { fail section_create_idempotent "second create returned a different identifier"; return; }
    call reminders_sections "list=$LIST" | assert_section_count "$SEC_PRODUCE" 1 \
        || { fail section_create_idempotent "reminders_sections lists other than one $SEC_PRODUCE"; return; }
    pass section_create_idempotent
}

# #39 AC3: a case-insensitive section name on create files the reminder there; a fresh get agrees.
test_section_assign_create() {
    local out id lower
    lower=$(tr '[:upper:]' '[:lower:]' <<<"$SEC_PRODUCE")
    out=$(section_create "$LIST" "$SEC_PRODUCE" 2>&1) || { fail section_assign_create "reminders_section_create rejected: $out"; return; }
    out=$(create_in_section "iMCP e2e section $RUN" "$lower" 2>&1) || { fail section_assign_create "reminders_create rejected: $out"; return; }
    id=$(jq -r '.identifier' <<<"$out")
    CREATED+=("$id")
    assert_section "$SEC_PRODUCE" <<<"$out" || { fail section_assign_create "create response section != $SEC_PRODUCE"; return; }
    call reminders_get "identifier=$id" | assert_section "$SEC_PRODUCE" || { fail section_assign_create "get section != $SEC_PRODUCE"; return; }
    pass section_assign_create
}

# #39 AC4: filing one reminder in a section leaves another reminder's section in the same list alone.
test_section_merge() {
    local out a b
    out=$(section_create "$LIST" "$SEC_DAIRY" 2>&1) || { fail section_merge "create $SEC_DAIRY rejected: $out"; return; }
    out=$(section_create "$LIST" "$SEC_PRODUCE" 2>&1) || { fail section_merge "create $SEC_PRODUCE rejected: $out"; return; }
    out=$(create_in_section "iMCP e2e section A $RUN" "$SEC_DAIRY" 2>&1) || { fail section_merge "create A rejected: $out"; return; }
    a=$(jq -r '.identifier' <<<"$out")
    CREATED+=("$a")
    out=$(create_in_section "iMCP e2e section B $RUN" "$SEC_PRODUCE" 2>&1) || { fail section_merge "create B rejected: $out"; return; }
    b=$(jq -r '.identifier' <<<"$out")
    CREATED+=("$b")
    call reminders_get "identifier=$a" | assert_section "$SEC_DAIRY" || { fail section_merge "A no longer in $SEC_DAIRY after B was filed"; return; }
    pass section_merge
}

# #39 AC5: an unknown section is an error naming the available sections; create saves nothing, update changes nothing.
test_section_unknown() {
    local out err id title="iMCP e2e section nope $RUN" found
    out=$(section_create "$LIST" "$SEC_PRODUCE" 2>&1) || { fail section_unknown "reminders_section_create rejected: $out"; return; }
    if err=$(create_in_section "$title" "Nope" 2>&1); then
        CREATED+=("$(jq -r '.identifier' <<<"$err")")
        fail section_unknown "reminders_create accepted section Nope"
        return
    fi
    found=$(call reminders_fetch "lists=[\"$LIST\"]" "query=$title")
    for id in $(jq -r --arg t "$title" '.[] | select(.title == $t) | .identifier' <<<"$found"); do CREATED+=("$id"); done
    assert_text_contains "Nope" <<<"$err" || { fail section_unknown "create error does not name Nope: $err"; return; }
    assert_text_contains "$SEC_PRODUCE" <<<"$err" || { fail section_unknown "create error does not list $SEC_PRODUCE: $err"; return; }
    assert_no_title "$title" <<<"$found" || { fail section_unknown "reminders_create saved a reminder despite the error"; return; }

    out=$(create_in_section "$title kept" 2>&1) || { fail section_unknown "plain reminders_create rejected: $out"; return; }
    id=$(jq -r '.identifier' <<<"$out")
    CREATED+=("$id")
    if err=$(call reminders_update "identifier=$id" "title=$title renamed" "section=Nope" 2>&1); then
        fail section_unknown "reminders_update accepted section Nope"
        return
    fi
    assert_text_contains "$SEC_PRODUCE" <<<"$err" || { fail section_unknown "update error does not list $SEC_PRODUCE: $err"; return; }
    call reminders_get "identifier=$id" | assert_title "$title kept" || { fail section_unknown "reminders_update changed the title despite the error"; return; }
    pass section_unknown
}

# #39 AC6: changing list and section together resolves the section in the new list.
# The section exists only in the other list, so resolving it against the old list fails.
test_section_move_list() {
    local out id
    out=$(section_create "$LIST_OTHER" "$SEC_AISLE" 2>&1) || { fail section_move_list "reminders_section_create rejected: $out"; return; }
    out=$(create_in_section "iMCP e2e section move $RUN" 2>&1) || { fail section_move_list "reminders_create rejected: $out"; return; }
    id=$(jq -r '.identifier' <<<"$out")
    CREATED+=("$id")
    out=$(call reminders_update "identifier=$id" "list=$LIST_OTHER" "section=$SEC_AISLE" 2>&1) \
        || { fail section_move_list "reminders_update rejected: $out"; return; }
    out=$(call reminders_get "identifier=$id")
    assert_list "$LIST_OTHER" <<<"$out" || { fail section_move_list "get list != $LIST_OTHER"; return; }
    assert_section "$SEC_AISLE" <<<"$out" || { fail section_move_list "get section != $SEC_AISLE"; return; }
    pass section_move_list
}

# #39 AC7: section null takes the reminder out of its section; get then has no section field.
test_section_remove() {
    local out id
    out=$(section_create "$LIST" "$SEC_PRODUCE" 2>&1) || { fail section_remove "reminders_section_create rejected: $out"; return; }
    out=$(create_in_section "iMCP e2e section remove $RUN" "$SEC_PRODUCE" 2>&1) || { fail section_remove "reminders_create rejected: $out"; return; }
    id=$(jq -r '.identifier' <<<"$out")
    CREATED+=("$id")
    call reminders_get "identifier=$id" | assert_section "$SEC_PRODUCE" || { fail section_remove "setup: reminder not in $SEC_PRODUCE"; return; }
    out=$(call reminders_update "identifier=$id" "section=null" 2>&1) || { fail section_remove "reminders_update rejected: $out"; return; }
    call reminders_get "identifier=$id" | assert_no_section || { fail section_remove "get still has a section"; return; }
    pass section_remove
}

# Proves each assertion can pass on a positive and fail on a negative, without touching Reminders.
self_test() {
    local ok=0
    assert_flagged true <<<'{"flagged":true}' || ok=1
    ! assert_flagged true <<<'{"title":"x"}' || ok=1
    assert_no_warnings <<<'{"flagged":true}' || ok=1
    ! assert_no_warnings <<<'{"warnings":["ReminderKit unavailable"]}' || ok=1
    assert_summary_flagged A true <<<'[{"identifier":"A","flagged":true}]' || ok=1
    ! assert_summary_flagged A true <<<'[{"identifier":"A"}]' || ok=1
    assert_tags '["Home","errands"]' <<<'{"tags":["Home","errands"]}' || ok=1
    ! assert_tags '["Home","errands"]' <<<'{"tags":["errands","Home"]}' || ok=1
    ! assert_tags '["Home","errands"]' <<<'{"title":"x"}' || ok=1
    assert_tag_count 1 <<<'{"tags":["errands"]}' || ok=1
    ! assert_tag_count 1 <<<'{"tags":["errands","Errands"]}' || ok=1
    ! assert_tag_count 1 <<<'{"title":"x"}' || ok=1
    assert_warning_contains "tag 'missing' not on reminder" <<<'{"warnings":["tag '"'"'missing'"'"' not on reminder"]}' || ok=1
    ! assert_warning_contains "tag 'missing' not on reminder" <<<'{"tags":[]}' || ok=1
    assert_tag_listed errands1 <<<'["Home1","errands1"]' || ok=1
    ! assert_tag_listed errands1 <<<'["Home1","errands"]' || ok=1
    assert_summary_tags A '["Home"]' <<<'[{"identifier":"A","tags":["Home"]}]' || ok=1
    ! assert_summary_tags A '["Home"]' <<<'[{"identifier":"A"},{"identifier":"B","tags":["Home"]}]' || ok=1
    assert_identifier <<<'{"identifier":"S1","name":"Produce"}' || ok=1
    ! assert_identifier <<<'{"identifier":"","name":"Produce"}' || ok=1
    ! assert_identifier <<<'{"name":"Produce"}' || ok=1
    assert_same_identifier S1 <<<'{"identifier":"S1"}' || ok=1
    ! assert_same_identifier S1 <<<'{"identifier":"S2"}' || ok=1
    assert_section_listed Produce1 <<<'[{"identifier":"S1","name":"Produce1"}]' || ok=1
    ! assert_section_listed Produce1 <<<'[{"identifier":"S1","name":"produce1"}]' || ok=1
    assert_section_absent Produce1 <<<'[]' || ok=1
    ! assert_section_absent Produce1 <<<'[{"identifier":"S1","name":"Produce1"}]' || ok=1
    assert_section_count Produce1 1 <<<'[{"name":"Produce1"},{"name":"Dairy1"}]' || ok=1
    ! assert_section_count Produce1 1 <<<'[{"name":"Produce1"},{"name":"Produce1"}]' || ok=1
    ! assert_section_count Produce1 1 <<<'[]' || ok=1
    assert_section Produce1 <<<'{"section":"Produce1"}' || ok=1
    ! assert_section Produce1 <<<'{"section":"produce1"}' || ok=1
    ! assert_section Produce1 <<<'{"title":"x"}' || ok=1
    assert_no_section <<<'{"title":"x"}' || ok=1
    ! assert_no_section <<<'{"title":"x","section":"Produce1"}' || ok=1
    ! assert_no_section <<<'{"title":"x","section":null}' || ok=1
    ! assert_no_section <<<'' || ok=1
    assert_list "iMCP Tests Other" <<<'{"list":"iMCP Tests Other"}' || ok=1
    ! assert_list "iMCP Tests Other" <<<'{"list":"iMCP Tests"}' || ok=1
    assert_title kept <<<'{"title":"kept"}' || ok=1
    ! assert_title kept <<<'{"title":"kept renamed"}' || ok=1
    assert_no_title gone <<<'[{"title":"other"}]' || ok=1
    ! assert_no_title gone <<<'[{"title":"other"},{"title":"gone"}]' || ok=1
    assert_text_contains Produce1 <<<"Error: Section 'Nope' not found. Available: Produce1, Dairy1" || ok=1
    ! assert_text_contains Produce1 <<<"Error: Reminder not found" || ok=1
    [ "$ok" = 0 ] && echo "PASS self_test" || { echo "FAIL self_test"; exit 1; }
}

if [ "${1:-}" = "--self-test" ]; then
    self_test
    exit 0
fi

ERRFILE=$(mktemp)
trap cleanup EXIT
TESTS=("$@")
[ ${#TESTS[@]} -eq 0 ] && TESTS=(flag_create flag_update fetch_flagged_field \
    tag_create tag_add tag_remove tag_dedupe tag_remove_missing tags_list fetch_tags_field \
    section_create section_create_idempotent section_assign_create section_merge section_unknown section_move_list section_remove)
case " ${TESTS[*]} " in *" section_"*) SECTIONS_TOUCHED=1 ;; esac
require_test_list
for t in "${TESTS[@]}"; do "test_$t"; done
[ "$FAILURES" -eq 0 ]

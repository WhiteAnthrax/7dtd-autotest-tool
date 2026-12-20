#!/usr/bin/env bash
# Judges the paged destination list recorded by 05p-run-paging-scenario.sh.
#
# The interesting failures here are not "no second page" but the quiet ones: an entry that
# appears on both pages, or one that appears on neither because an off-by-one skipped it. So
# the pages are compared as sets against the total, not just counted.
#
# Usage: 06p-verify-paging.sh <profile>
set -euo pipefail

BIN_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(dirname "$BIN_DIR")"
# shellcheck source=lib/common.sh
source "$ROOT_DIR/lib/common.sh"

trace_errors

[ $# -eq 1 ] || die "usage: $0 <profile>"
PROFILE="$1"
load_profile "$PROFILE"
require_cmd jq

OUTPUT_DIR="$ROOT_DIR/output/$PROFILE"
RESULT_FILE="$OUTPUT_DIR/paging-result.json"
VERDICT_FILE="$OUTPUT_DIR/paging-verify.json"
rm -f "$VERDICT_FILE"
[ -f "$RESULT_FILE" ] || die "no $RESULT_FILE - run 05p-run-paging-scenario.sh first"

# An entry names a place as "884 E 566 S". The numbers carry no sign, so a swapped letter points
# at the other side of the map and still looks fine; north and south were swapped that way up
# to 0.8.2. The numbers are matched to the traders this scenario put down,
# whose signed positions are known, and the letters must then be the game's: E for x >= 0 and
# N for z >= 0. Entries left by earlier stages match no trader here and are only counted.
# Only the letters of the languages the gate ends on are known; with any other, nothing matches
# and the check fails rather than passing unseen.
jq '
  def near($a; $b): (($a - $b) | fabs) <= 1.01;
  def coordinate_check($traders):
    . as $text
    | (capture("(?<x>[0-9]+) ?(?<ew>[EW東西东동서])[ ,、，]*(?<z>[0-9]+) ?(?<ns>[NS北南북남])") // null) as $c
    | if $c == null then {text: $text, matched: false}
      else [$traders[] | select(near(.x | fabs; $c.x | tonumber) and near(.z | fabs; $c.z | tonumber))] as $here
        | if ($here | length) == 0 then {text: $text, matched: false}
          else {text: $text, matched: true, x: $c.x,
                right: ($here | any(
                    ((.x >= 0) == ($c.ew | test("[E東东동]")))
                    and ((.z >= 0) == ($c.ns | test("[N北북]")))))}
          end
      end;
  (.trader_positions // []) as $traders
| [(.destination_texts // [])[] | coordinate_check($traders)] as $coordinates
| (.pages | length) as $page_count
| ([.pages[] | length] | add) as $listed
| ([.pages[][]] | unique | length) as $distinct
| .per_page as $per_page
| {
    mode,
    per_page,
    page_count: $page_count,
    page_sizes: [.pages[] | length],
    total_listed: $listed,
    labels,

    # The dialog works on the respawn screen too, so this has to be asked.
    player_alive: (.player_alive == true),

    # There was more than one page. Without this everything below is vacuously true.
    paged_at_all: ($page_count >= 2),

    # Every page but the last is full, and the last is neither empty nor overfull.
    full_pages_are_full: ([.pages[:-1][] | length] | all(. == $per_page)),
    last_page_in_range: ((.pages[-1] | length) > 0 and (.pages[-1] | length) <= .per_page),

    # Nothing shown twice, which is what an off-by-one in the slice would produce.
    no_duplicates_across_pages: ($listed == $distinct),

    # The controls match where you are: the first page offers next only, the last offers
    # previous only, anything between offers both.
    controls_match_position: ([.page_controls | to_entries[]
        | .key as $i
        | (.value.has_next == ($i < ($page_count - 1)))
          and (.value.has_previous == ($i > 0))] | all),

    # Going back one page from the last shows the page before it, in the same order.
    back_matches_previous_page: (.back_one_page == .pages[-2]),

    # Readable text rather than a key that never resolved.
    paging_labels_localized: ((.labels.next | length) > 0
                              and (.labels.previous | length) > 0
                              and (.labels.next | startswith("vtt_") | not)
                              and (.labels.previous | startswith("vtt_") | not)),

    # At least one entry from each of the two places, and no wrong letter on any of them.
    coordinates: $coordinates,
    coordinate_letters_right: (([$coordinates[] | select(.matched) | .x] | unique | length) >= 2
                               and ([$coordinates[] | select(.matched) | .right] | all)),
    screenshots: (.screenshots | length),
    screenshot_dir
  }
| .ok = (.player_alive and .paged_at_all and .full_pages_are_full and .last_page_in_range
         and .no_duplicates_across_pages and .controls_match_position
         and .back_matches_previous_page and .paging_labels_localized
         and .coordinate_letters_right)' \
    "$RESULT_FILE" > "$VERDICT_FILE"

jq -r '
    "paging verdict (" + .mode + "):",
    "  pages:    \(.page_sizes | map(tostring) | join(" + ")) = \(.total_listed) destinations over \(.page_count) pages (\(.per_page) per page)",
    "  labels:   next=\"\(.labels.next)\" previous=\"\(.labels.previous)\"",
    (.coordinates[] | "  place:    \(.text) -> \(if .matched then (if .right then "right" else "WRONG LETTER" end) else "not one of ours" end)")' "$VERDICT_FILE"

if [ "$(jq -r '.ok' "$VERDICT_FILE")" != "true" ]; then
    jq -r 'to_entries[] | select(.value == false) | "  FAILED: \(.key)"' "$VERDICT_FILE"
    die "paging verification failed (see $VERDICT_FILE)"
fi

log "paging verification passed"

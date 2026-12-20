#!/usr/bin/env bash
# Walks the mod's settings and its save-file handling, restarting the world between phases.
#
# Every other scenario runs on the shipped settings (or those plus a travel cost) and inside
# one world session. What that leaves unproven on a new game version:
#
#   - access modes other than personal, and whose visits each one shows
#   - confirmation "always" and "off", and answering "No"
#   - the travel transition switched off, and its sound when on
#   - the default cost item (gas), and a price that depends on distance
#   - visit records surviving a restart
#   - records written by older builds: the legacy TXT, and JSON keys from before 0.4.16
#   - a destination that is not ready in time: refused, player unmoved, nothing charged
#   - in hostload mode, records from before the player's account id was known, which is what
#     0.8.2 and older wrote throughout the first session of every new world
#   - in connect mode, the server's settings winning over the client's file
#
# The mod reads its settings and records when the world loads, so each phase is a restart.
# Records are edited only while nothing is running.
#
#   first     shipped settings; record two traders
#   shared    shared  + always   + no transition + free
#   party     party   + off      + transition    + gas, minimum 3
#   personal  personal + whenCost                + gas, by distance only
#
# A party with a second member needs a second client, which this setup does not have; the
# party phase only shows that a player outside the party stays hidden.
#
# In connect mode only the server's config file is changed. The client keeps the shipped one,
# so each phase also shows that the server's settings are the ones in force.
#
# Usage: run-settings-check.sh --profile <name> --package <zip> [--mode connect|hostload]
#                              [--persistent-save] [--keep-save] [--import-save <dir>]
#
#   --import-save <dir>  connect only: instead of the phases above, load a copy of this save
#                        (made by an older game version in the same world) and check that its
#                        visits are still listed and can be travelled to.
#
# Writes output/<profile>/settings-<mode>-result.json and screenshots/settings/.
set -euo pipefail

BIN_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(dirname "$BIN_DIR")"
# shellcheck source=lib/common.sh
source "$ROOT_DIR/lib/common.sh"
# shellcheck source=lib/ssh-omen.sh
source "$ROOT_DIR/lib/ssh-omen.sh"
# shellcheck source=lib/testpilot-queue.sh
source "$ROOT_DIR/lib/testpilot-queue.sh"
# shellcheck source=lib/docker-server.sh
source "$ROOT_DIR/lib/docker-server.sh"
# shellcheck source=lib/server-console.sh
source "$ROOT_DIR/lib/server-console.sh"
# shellcheck source=lib/world-console.sh
source "$ROOT_DIR/lib/world-console.sh"
# shellcheck source=lib/client-control.sh
source "$ROOT_DIR/lib/client-control.sh"
trace_errors

usage() { sed -n '/^# Usage/,/^# Writes/p' "$0" | sed 's/^# \{0,1\}//'; }

PROFILE="" MODE="connect" PACKAGE="" FRESH_SAVE=1 KEEP_SAVE=0 IMPORT_SAVE=""
while [ $# -gt 0 ]; do
    case "$1" in
        --profile) PROFILE="${2:-}"; shift 2 ;;
        --mode) MODE="${2:-}"; shift 2 ;;
        --package) PACKAGE="${2:-}"; shift 2 ;;
        --persistent-save) FRESH_SAVE=0; shift ;;
        --keep-save) KEEP_SAVE=1; shift ;;
        --import-save) IMPORT_SAVE="${2:-}"; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) usage; die "unknown argument: $1" ;;
    esac
done
[ -n "$PROFILE" ] || { usage; die "--profile is required"; }
[ -f "$PACKAGE" ] || { usage; die "--package must name a release ZIP (got '${PACKAGE}')"; }
case "$MODE" in connect|hostload) ;; *) die "--mode must be connect or hostload" ;; esac
[ "$MODE" = "connect" ] || { FRESH_SAVE=0; KEEP_SAVE=0; }
if [ -n "$IMPORT_SAVE" ]; then
    # Only ever into a throwaway save: its contents are replaced.
    if [ "$MODE" != "connect" ] || [ "$FRESH_SAVE" != "1" ]; then
        die "--import-save needs connect mode and a throwaway save"
    fi
    [ -f "$IMPORT_SAVE/VisitedTraderTeleportData.json" ] || die "no visit records in $IMPORT_SAVE"
    IMPORT_SAVE="$(cd "$IMPORT_SAVE" && pwd)"
fi

VTT_RELEASE_PACKAGE="$(cd "$(dirname "$PACKAGE")" && pwd)/$(basename "$PACKAGE")"
export VTT_RELEASE_PACKAGE TESTPILOT_MODE="$MODE" TESTPILOT_FRESH_SAVE="$FRESH_SAVE" TESTPILOT_KEEP_SAVE="$KEEP_SAVE"
# The checks below read names out of the list, so the language is fixed.
export CLIENT_LANGUAGE=english

load_profile "$PROFILE"
require_cmd jq grep awk cmp
require_var OMEN_SCRATCH_DIR CLIENT_MODS_DIR VTT_CLIENT_MOD_DIRNAME
hold_profile_lock "$PROFILE"
[ "$MODE" = "hostload" ] || hold_dedicated_server_lock

OUTPUT_DIR="$ROOT_DIR/output/$PROFILE"
RESULT_FILE="$OUTPUT_DIR/settings-${MODE}-result.json"
SHOT_DIR="$OUTPUT_DIR/screenshots/settings-${MODE}"
REMOTE_SHOT_DIR="${OMEN_SCRATCH_DIR}\\screenshots"
WORK_DIR="$(mktemp -d)"
mkdir -p "$OUTPUT_DIR"
rm -f "$RESULT_FILE"; rm -rf "$SHOT_DIR"; mkdir -p "$SHOT_DIR"

cleanup() {
    local exit_code=$?
    log "running teardown (exit code so far: $exit_code)..."
    "$BIN_DIR/07-teardown.sh" "$PROFILE" || true
    rm -rf "$WORK_DIR"
    exit "$exit_code"
}
trap cleanup EXIT

DATA_NAME="VisitedTraderTeleportData.json"
BACKUP_NAME="VisitedTraderTeleportData.before-0.4.16.json"
LEGACY_NAME="VisitedTraderTeleportVisited.txt"
GAS_ITEM="ammoGasCan"

# --- checks ---------------------------------------------------------------------------
CHECKS="[]"
RELAUNCHES=0
# check <name> <true|false> <detail>: recorded rather than fatal, so one failure does not
# hide what the later phases would have said.
check() {
    CHECKS="$(jq -c --arg n "$1" --argjson ok "$2" --arg d "$3" '. + [{name: $n, ok: $ok, detail: $d}]' <<<"$CHECKS")"
    if [ "$2" = "true" ]; then log "  ok:     $1 ($3)"; else log "  FAILED: $1 ($3)"; fi
}
check_eq() { if [ "$2" = "$3" ]; then check "$1" true "$2"; else check "$1" false "got '$2', expected '$3'"; fi; }

# --- dialog ---------------------------------------------------------------------------
tp_dialog() {
    local result
    result="$(submit_and_check "testpilot dialog $*")"
    [ "$(vtt_result_field "$result" ok)" = "true" ] \
        || die "testpilot dialog $* failed: $(jq -r '.output' <<<"$result")"
}
dialog_dump() {
    local result
    result="$(submit_and_check "testpilot dialog dump" 2>/dev/null || true)"
    jq -r '.output? // ""' <<<"$result" 2>/dev/null | grep -oP '^TESTPILOT_DIALOG_DUMP \K.*' | tail -1 || true
}
statement_of() { jq -r '.statement // ""' <<<"${1:-null}" 2>/dev/null || true; }
has_entry() { jq -e --arg id "$2" 'any(.entries[]; .id == $id)' <<<"${1:-null}" >/dev/null 2>&1; }
shot() {
    submit_and_check "testpilot screenshot ${REMOTE_SHOT_DIR}\\$1" >/dev/null
    if ! { wait_for_omen_file "${REMOTE_SHOT_DIR}\\$1.jpg" 30 && copy_from_omen "${REMOTE_SHOT_DIR}\\$1.jpg" "$SHOT_DIR/$1.jpg"; }; then
        log "warn: screenshot $1 was not collected"
    fi
}
DESTINATIONS='[.entries[] | select(.id != null and (.id | startswith("vtt_destination_"))
              and .id != "vtt_destination_page_next" and .id != "vtt_destination_page_previous")]'
# open_list <trader id>: opens the destination list, leaves it on the first page, and sets
# LIST_TEXT (every page's destination texts) and LIST_STATUS (the whole first page).
open_list() {
    local dump
    tp_dialog open "$1"
    tp_dialog select vtt_open
    dump="$(dialog_dump)"
    LIST_STATUS="$dump"
    LIST_TEXT="$(jq -r "$DESTINATIONS | .[].text" <<<"$dump")"
    for _ in 1 2 3 4; do
        has_entry "$dump" vtt_destination_page_next || break
        tp_dialog select vtt_destination_page_next
        dump="$(dialog_dump)"
        LIST_TEXT+=$'\n'"$(jq -r "$DESTINATIONS | .[].text" <<<"$dump")"
    done
}
# pick <trader id> <text>: reopens the list and selects the destination whose text has <text>.
pick() {
    local dump id
    submit_and_check "testpilot dialog close" >/dev/null 2>&1 || true
    tp_dialog open "$1"
    tp_dialog select vtt_open
    for _ in 1 2 3 4 5; do
        dump="$(dialog_dump)"
        id="$(jq -r --arg t "$2" "$DESTINATIONS | map(select(.text | test(\$t; \"i\"))) | first | .id // empty" <<<"$dump")"
        if [ -n "$id" ]; then tp_dialog select "$id"; return 0; fi
        has_entry "$dump" vtt_destination_page_next || break
        tp_dialog select vtt_destination_page_next
    done
    die "no destination matching '$2' in the list: $dump"
}
listed() { if grep -qi "$1" <<<"$LIST_TEXT"; then echo true; else echo false; fi; }
not_listed() { if grep -qi "$1" <<<"$LIST_TEXT"; then echo false; else echo true; fi; }

# --- world ----------------------------------------------------------------------------
marker() { local n; n="$(world_log_grep_count "VisitedTraderTeleport\] $1")"; printf '%s' "${n:-0}"; }
client_marker() { local n; n="$(client_log_grep_count "VisitedTraderTeleport\] $1")"; printf '%s' "${n:-0}"; }
# wait_marker <text> <count before> <seconds>
wait_marker() {
    local waited=0
    while [ "$waited" -lt "$3" ]; do
        [ "$(marker "$1")" -gt "$2" ] && return 0
        sleep 3; waited=$((waited + 3))
    done
    return 1
}
read_player() {
    local line
    line="$(world_le | grep -P '\[type=EntityPlayer(Local)?, name=' | head -1 || true)"
    [ -n "$line" ] || die "could not find the player in 'le'"
    read -r PX PY PZ <<<"$(grep -oP 'pos=\(\K[^)]+' <<<"$line" | tr -d ',')"
    PLAYER_DEAD="$(grep -oP 'dead=\K[A-Za-z]+' <<<"$line" | tr '[:upper:]' '[:lower:]')"
}
spawn_here() { read_player; world_spawn_entity "$1" "spawnentityat $1 ${PX} ${PY} ${PZ}" || die "could not spawn $1"; }
item_count() {
    local out
    out="$(submit_and_check "testpilot inventory count ${GAS_ITEM}" | jq -r '.output')"
    grep -oP 'TESTPILOT_INVENTORY \K\{.*' <<<"$out" | tail -1 | jq -r '.total'
}

# --- files ----------------------------------------------------------------------------
if [ "$MODE" = "hostload" ]; then
    APPDATA_DIR="$(run_on_omen_cmd "\$env:APPDATA" | tr -d '\r' | tail -1)"
    SAVE_DIR="${APPDATA_DIR}\\7DaysToDie\\Saves\\${HOSTLOAD_WORLD:-Navezgane}\\${HOSTLOAD_GAME_NAME:-VttAutotestHost}"
fi
locate_save() {
    [ "$MODE" = "connect" ] || return 0
    SAVE_DIR="$(dirname "$(find "$SERVER_SAVES_DIR" -path "*/$(effective_game_save_name "$OUTPUT_DIR")/${DATA_NAME}" | head -1)")"
    [ -f "$SAVE_DIR/$DATA_NAME" ] || die "no $DATA_NAME in this run's save"
}
# fetch_save <name> <local path>: false when the save has no such file.
fetch_save() {
    if [ "$MODE" = "connect" ]; then [ -f "$SAVE_DIR/$1" ] && cat "$SAVE_DIR/$1" > "$2"
    else copy_from_omen "${SAVE_DIR}\\$1" "$2" 2>/dev/null; fi
}
put_save() {
    if [ "$MODE" = "connect" ]; then cat "$2" > "$SAVE_DIR/$1"; else copy_to_omen "$2" "${SAVE_DIR}\\$1"; fi
}
# write_config <access> <confirmation> <transition enabled> <cost enabled> <perMeter> <minimum>
write_config() {
    local file="$WORK_DIR/VisitedTraderTeleport.xml"
    cat > "$file" <<XML
<?xml version="1.0" encoding="UTF-8" ?>
<VisitedTraderTeleport>
  <AccessMode value="$1" />
  <TravelCost enabled="$4" item="${GAS_ITEM}" perMeter="$5" minimum="$6" />
  <TravelTransition enabled="$3" durationSeconds="5" sound="suv_startup" soundRepeatSeconds="2" />
  <Confirmation mode="$2" />
</VisitedTraderTeleport>
XML
    if [ "$MODE" = "connect" ]; then
        cat "$file" > "${SERVER_MODS_DIR}/VisitedTraderTeleport/Config/VisitedTraderTeleport.xml"
    else
        copy_to_omen "$file" "${CLIENT_MODS_DIR}\\${VTT_CLIENT_MOD_DIRNAME}\\Config\\VisitedTraderTeleport.xml"
    fi
}

# --- session --------------------------------------------------------------------------
launch() {
    if ! "$BIN_DIR/04-launch-client.sh" "$PROFILE"; then
        # Seen once on V3.5: the client stopped logging while still starting up, before it
        # had tried to connect. One retry, and it is counted in the result, not hidden.
        log "warn: the client did not come up for phase '$PHASE'; trying once more"
        RELAUNCHES=$((RELAUNCHES + 1))
        # Where it stopped, before the next launch rotates the log away. GamePref lines are
        # dropped because the game writes account tokens there.
        run_on_omen_cmd "\$p = Join-Path \$env:USERPROFILE 'AppData\\LocalLow\\The Fun Pimps\\7 Days To Die\\Player.log'; Get-Content \$p -Tail 40 | Where-Object { \$_ -notmatch 'GamePref|[Tt]oken' }" \
            > "$OUTPUT_DIR/client-stalled-${RELAUNCHES}.log" 2>/dev/null || true
        stop_client
        sleep 10
        "$BIN_DIR/04-launch-client.sh" "$PROFILE" || die "the client did not come up for phase '$PHASE', twice"
    fi
    for cmd in "killall" "settime day"; do submit_and_check "$cmd" >/dev/null 2>&1 || true; done
    run_on_omen_cmd "New-Item -ItemType Directory -Force -Path '${REMOTE_SHOT_DIR}' | Out-Null"
}
# Both logs start afresh with the process, so a whole-file count is this phase's count.
# Taken before the world stops: a stop in progress logs noise of its own.
end_phase() {
    submit_and_check "testpilot dialog close" >/dev/null 2>&1 || true
    read_player
    check_eq "$PHASE: player alive at the end" "$PLAYER_DEAD" false
    check_eq "$PHASE: exceptions in the client log" "$(client_log_grep_count ' EXC |Exception:')" 0
    if [ "$MODE" = "connect" ]; then
        check_eq "$PHASE: exceptions in the server log" "$(world_log_grep_count ' EXC \|Exception:')" 0
    fi
    check_eq "$PHASE: failed teleports" "$(marker 'Teleport failed')" 0
    [ "$MODE" = "connect" ] || submit_and_check "saveworld" >/dev/null 2>&1 || true
    sleep 3
}
stop_world() {
    stop_client
    if [ "$MODE" = "connect" ]; then docker_server_stop; fi
    sleep 3
}
start_world() {
    if [ "$MODE" = "connect" ]; then docker_server_restart; docker_server_wait_started 480; fi
    HOSTLOAD_KEEP_SAVE=1 launch
}

finish() {
    CLIENT_VERSION="$(run_on_omen_script "$ROOT_DIR/lib/windows/Get-ClientVersion.ps1" -TimeoutSeconds 60 | tr -d '\r' | sed -n 's/^COMPATIBILITY //p' | head -1)"
    jq -n --arg profile "$PROFILE" --arg mode "$MODE" --arg package "$(basename "$PACKAGE")" \
        --arg sha256 "$(sha256sum "$PACKAGE" | cut -d' ' -f1)" --arg version "$CLIENT_VERSION" --argjson checks "$CHECKS" --argjson relaunches "$RELAUNCHES" \
        '{profile: $profile, mode: $mode, package: $package, sha256: $sha256, client_version: $version, relaunches: $relaunches,
          ok: (($checks | length) > 0 and all($checks[]; .ok)), checks: $checks}' > "$RESULT_FILE"
    echo "SETTINGS_CHECK_RESULT $(jq -c '{profile, mode, client_version, relaunches, ok, checks: (.checks | length), failed: [.checks[] | select(.ok | not) | .name]}' "$RESULT_FILE")"
    [ "$(jq -r '.ok' "$RESULT_FILE")" = "true" ]
}

# === first: shipped settings =========================================================
PHASE=first
[ "$MODE" = "hostload" ] || "$BIN_DIR/01-start-server.sh" "$PROFILE"
"$BIN_DIR/02-build-mods.sh" "$PROFILE"
"$BIN_DIR/03-deploy-mods.sh" "$PROFILE"

if [ -n "$IMPORT_SAVE" ]; then
    PHASE=import
    FRESH_NAME="$(effective_game_save_name "$OUTPUT_DIR")"
    [[ "$FRESH_NAME" == *Fresh[0-9]* ]] || die "'$FRESH_NAME' is not a throwaway save"
    SAVE_DIR="$(find "$SERVER_SAVES_DIR" -mindepth 2 -maxdepth 2 -type d -name "$FRESH_NAME" | head -1)"
    [ -n "$SAVE_DIR" ] || die "the server has not created the throwaway save yet"
    [ "$(basename "$(dirname "$SAVE_DIR")")" = "$(basename "$(dirname "$IMPORT_SAVE")")" ] \
        || die "the save belongs to another world"
    docker_server_stop
    find "$SAVE_DIR" -mindepth 1 -delete
    cp -R "$IMPORT_SAVE/." "$SAVE_DIR/"
    VISITS="$(jq '[.VisitsByPlayer[] | length] | add' "$SAVE_DIR/$DATA_NAME")"
    log "imported a save holding ${VISITS} visits"
    start_world
    log "=== $PHASE ==="
    REKT="$(spawn_here npcTraderRekt)"
    open_list "$REKT"
    shot "import-list"
    check_eq "import: every visit of the old save is listed" "$(grep -c . <<<"$LIST_TEXT" || true)" "$VISITS"
    BEFORE="$(marker 'Teleported')"
    pick "$REKT" '(km|[0-9]{3} m)'
    wait_marker 'Teleported' "$BEFORE" 90 || true
    sleep 12
    check_eq "import: travelling to a distant one works" "$(( $(marker 'Teleported') - BEFORE ))" 1
    end_phase
    finish
    exit
fi

launch
log "=== $PHASE ==="
BOB="$(spawn_here npcTraderBob)"
JEN="$(spawn_here npcTraderJen)"
read_player
ORIGIN_X="$PX" ORIGIN_Y="$PY" ORIGIN_Z="$PZ"
for id in "$BOB" "$JEN"; do tp_dialog open "$id"; tp_dialog close; done
open_list "$JEN"
check "first: the other trader is listed" "$(listed 'Bob')" "$(tr '\n' ';' <<<"$LIST_TEXT")"
check "first: the trader being talked to is not" "$(not_listed 'Jen')" "$(tr '\n' ';' <<<"$LIST_TEXT")"
check "first: access mode shown" "$(jq 'tostring | test("personal"; "i")' <<<"$LIST_STATUS")" personal
end_phase
locate_save
stop_world

# --- records a player could have brought along ---
fetch_save "$DATA_NAME" "$WORK_DIR/recorded.json" || die "no visit records after the first phase"
check_eq "first: visits written to the save" "$(jq '[.VisitsByPlayer[] | length] | add' "$WORK_DIR/recorded.json")" 2
check "first: visits are stored under the player's account" \
    "$(jq '[.VisitsByPlayer | keys[] | test("^(belongs|entity):")] | any | not' "$WORK_DIR/recorded.json")" \
    "$(jq -r '[.VisitsByPlayer | keys[] | split("_")[0]] | join(", ")' "$WORK_DIR/recorded.json")"
if [ -n "${NORMALIZE_AT:-}" ]; then
    read -r AREA_X AREA_Z <<<"${NORMALIZE_AT/,/ }"
elif [ "$MODE" = "hostload" ]; then
    AREA_X=190 AREA_Z=-144     # Navezgane's trader_jen
else
    WORLD_NAME="$(basename "$(dirname "$SAVE_DIR")")"
    read -r AREA_X AREA_Z <<<"$(grep -oP 'name="trader_[a-z]+" position="\K[^"]+' \
        "$(dirname "$SERVER_SAVES_DIR")/GeneratedWorlds/${WORLD_NAME}/prefabs.xml" | head -1 | awk -F, '{ print $1, $3 }')"
fi
[ -n "${AREA_Z:-}" ] || die "could not find a trader area to place the old-style records in"
log "old-style records go into the trader area at (${AREA_X}, ${AREA_Z})"
jq --argjson ax "$AREA_X" --argjson az "$AREA_Z" \
   --argjson ox "$ORIGIN_X" --argjson oy "$ORIGIN_Y" --argjson oz "$ORIGIN_Z" '
    def record($key; $name; $x; $y; $z):
        {Key: $key, DisplayName: $name, PositionX: $x, PositionY: $y, PositionZ: $z,
         ForwardX: 0, ForwardY: 0, ForwardZ: 0, AreaX: ($x | floor), AreaZ: ($z | floor), Biome: "pine_forest"};
    (.VisitsByPlayer | keys[0]) as $me
    | ("tradermerged:\($ax):\($az)") as $old1
    | ("tradermerged:\($ax + 20):\($az + 20)") as $old2
    | .Traders[$old1] = record($old1; "npcTraderMergedRecord"; $ax + 20; $oy; $az + 20)
    | .Traders[$old2] = record($old2; "npcTraderMergedRecord"; $ax + 21; $oy; $az + 21)
    | .Traders["traderother:1:1"] = record("traderother:1:1"; "npcTraderOtherPlayer"; $ox; $oy; $oz)
    | .VisitsByPlayer[$me] += [$old1, $old2]
    | .VisitsByPlayer["EOS_00000000000000000000000000000000"] = ["traderother:1:1"]
    ' "$WORK_DIR/recorded.json" > "$WORK_DIR/seeded.json"
if [ "$MODE" = "hostload" ]; then
    # What an older build left behind: the first session's visits under the entity id.
    jq '.Traders["traderoldvisit:2:2"] = (.Traders["traderother:1:1"]
            | .Key = "traderoldvisit:2:2" | .DisplayName = "npcTraderOldVisit")
        | .VisitsByPlayer["belongs:171"] = (((.VisitsByPlayer["belongs:171"] // []) + ["traderoldvisit:2:2"]) | unique)
        ' "$WORK_DIR/seeded.json" > "$WORK_DIR/seeded2.json"
    mv "$WORK_DIR/seeded2.json" "$WORK_DIR/seeded.json"
fi
put_save "$DATA_NAME" "$WORK_DIR/seeded.json"
LEGACY_X="$(awk -v x="$ORIGIN_X" 'BEGIN { printf "%d", (x > 0) ? x - 500 : x + 500 }')"
LEGACY_Z="$(awk -v z="$ORIGIN_Z" 'BEGIN { printf "%d", z }')"
printf '%s\n' "traderlegacy:${LEGACY_X}:${LEGACY_Z}|npcTraderLegacyRecord|${LEGACY_X}|${ORIGIN_Y}|${LEGACY_Z}|0|0|1|${LEGACY_X}|${LEGACY_Z}" \
    > "$WORK_DIR/legacy.txt"
put_save "$LEGACY_NAME" "$WORK_DIR/legacy.txt"

# === shared / always / no transition =================================================
PHASE=shared
write_config shared always false false 0.1 0
start_world
log "=== $PHASE ==="
REKT="$(spawn_here npcTraderRekt)"
open_list "$REKT"
shot "shared-list"
TEXT="$(tr '\n' ';' <<<"$LIST_TEXT")"
check "shared: access mode shown" "$(jq 'tostring | test("shared"; "i")' <<<"$LIST_STATUS")" shared
check "shared: own visits survived the restart" "$([ "$(listed 'Bob')$(listed 'Jen')" = truetrue ] && echo true || echo false)" "$TEXT"
check "shared: another player's visit is listed" "$(listed 'Other Player')" "$TEXT"
check "shared: the legacy TXT entry is listed" "$(listed 'Legacy Record')" "$TEXT"
check_eq "shared: two old records of one trader became one" "$(grep -ci 'Merged Record' <<<"$LIST_TEXT" || true)" 1
check_eq "shared: legacy TXT loaded" "$(marker 'Loaded legacy TXT destinations: 1 entries')" 1
check_eq "shared: old records normalized" "$(marker 'Normalized visited trader data')" 1
if fetch_save "$BACKUP_NAME" "$WORK_DIR/backup.json" && cmp -s "$WORK_DIR/backup.json" "$WORK_DIR/seeded.json"; then
    check "shared: the records were backed up before being rewritten" true "identical to what was there"
else
    check "shared: the records were backed up before being rewritten" false "missing or different"
fi
fetch_save "$DATA_NAME" "$WORK_DIR/normalized.json" || die "the records are gone"
check_eq "shared: the rewritten record has a current-style key" \
    "$(jq '[.Traders | keys[] | select(startswith("tradermerged:"))] | (length == 1 and (.[0] | split(":") | length == 5))' "$WORK_DIR/normalized.json")" true

BEFORE="$(marker 'Teleported')"
pick "$REKT" 'Bob'
DUMP="$(dialog_dump)"
shot "shared-confirm"
check_eq "shared: a free trip asks first" "$(statement_of "$DUMP")" vtt_confirm
check "shared: and shows no price" "$(has_entry "$DUMP" vtt_confirm_costline && echo false || echo true)" "no cost line"
tp_dialog select vtt_confirm_no
check_eq "shared: No returns to the list" "$(statement_of "$(dialog_dump)")" vtt_destinations
sleep 8
check_eq "shared: No does not travel" "$(( $(marker 'Teleported') - BEFORE ))" 0
pick "$REKT" 'Bob'
tp_dialog select vtt_confirm_yes
wait_marker 'Teleported' "$BEFORE" 90 || true
check_eq "shared: Yes travels once" "$(( $(marker 'Teleported') - BEFORE ))" 1
sleep 12
check_eq "shared: no travel sound with the transition off" "$(client_marker 'Playing travel sound')" 0
end_phase
stop_world

# === party / off / gas with a minimum ================================================
PHASE=party
# The rate is tiny on purpose, so that every trip here costs exactly the minimum.
write_config party off true true 0.0001 3
start_world
log "=== $PHASE ==="
REKT="$(spawn_here npcTraderRekt)"
open_list "$REKT"
TEXT="$(tr '\n' ';' <<<"$LIST_TEXT")"
check "party: access mode shown" "$(jq 'tostring | test("party"; "i")' <<<"$LIST_STATUS")" party
check "party: own visits listed" "$(listed 'Bob')" "$TEXT"
check "party: a player outside the party is hidden" "$(not_listed 'Other Player')" "$TEXT"
if [ "$MODE" = "hostload" ]; then
    check "party: a visit stored under the entity id is listed" "$(listed 'Old Visit')" "$TEXT"
fi
check_eq "party: records are not normalized twice" "$(marker 'Normalized visited trader data')" 0
submit_and_check "testpilot inventory give ${GAS_ITEM} 20" >/dev/null
GAS_BEFORE="$(item_count)"

BEFORE="$(marker 'Teleported')"
# Any place in the world loads within seconds, so "not ready in time" has to be arranged: the
# process that owns the world is told to report every area as still loading.
NOT_READY="$(marker 'Destination was not ready')"
read_player; FROM_X="$PX" FROM_Z="$PZ"
HELD="$(world_console "testpilot chunks hold" "" 15)"
grep -q '"action":"chunks.hold","ok":true' <<<"$HELD" || die "could not hold back chunk loading: $HELD"
pick "$REKT" 'Merged Record'
wait_marker 'Destination was not ready' "$NOT_READY" 45 || true
world_console "testpilot chunks release" "" 15 >/dev/null
sleep 5
read_player
check_eq "party: a destination not ready in time is refused" "$(( $(marker 'Destination was not ready') - NOT_READY ))" 1
check_eq "party: and nobody is moved" "$(( $(marker 'Teleported') - BEFORE ))" 0
check "party: the player is still where they were" \
    "$(awk -v a="$FROM_X" -v b="$PX" -v c="$FROM_Z" -v d="$PZ" 'BEGIN { print ((a-b)^2 + (c-d)^2 < 25) ? "true" : "false" }')" "(${PX}, ${PZ})"
check_eq "party: and nothing is charged" "$(item_count)" "$GAS_BEFORE"
sleep 12

pick "$REKT" 'Bob'
DUMP="$(dialog_dump)"
check "party: confirmation off goes straight to travel" "$([ "$(statement_of "$DUMP")" = vtt_confirm ] && echo false || echo true)" "statement '$(statement_of "$DUMP")'"
shot "party-transition"
wait_marker 'Teleported' "$BEFORE" 90 || true
sleep 10
check_eq "party: the trip happened" "$(( $(marker 'Teleported') - BEFORE ))" 1
GAS_AFTER="$(item_count)"
read_player
check "party: gas was charged at the minimum" "$([ $((GAS_BEFORE - GAS_AFTER)) -eq 3 ] && echo true || echo false)" "${GAS_BEFORE} -> ${GAS_AFTER}"
check "party: the travel sound played" "$([ "$(client_marker 'Playing travel sound')" -ge 1 ] && echo true || echo false)" "client log"
end_phase
stop_world

# === personal / whenCost / gas by distance ===========================================
PHASE=personal
write_config personal whenCost true true 0.1 0
start_world
log "=== $PHASE ==="
REKT="$(spawn_here npcTraderRekt)"
open_list "$REKT"
TEXT="$(tr '\n' ';' <<<"$LIST_TEXT")"
check "personal: access mode shown" "$(jq 'tostring | test("personal"; "i")' <<<"$LIST_STATUS")" personal
check "personal: own visits listed" "$(listed 'Bob')" "$TEXT"
check "personal: another player's visit is hidden" "$(not_listed 'Other Player')" "$TEXT"
check "personal: the legacy TXT entry is listed" "$(listed 'Legacy Record')" "$TEXT"
read_player
EXPECTED="$(awk -v x="$PX" -v y="$PY" -v z="$PZ" -v lx="$LEGACY_X" -v ly="$ORIGIN_Y" -v lz="$LEGACY_Z" \
    'BEGIN { d = 0.1 * sqrt((x-lx)^2 + (y-ly)^2 + (z-lz)^2); c = int(d); if (c < d) c++; print c }')"
BEFORE="$(marker 'Teleported')"
pick "$REKT" 'Legacy Record'
DUMP="$(dialog_dump)"
shot "personal-confirm"
COST_LINE="$(jq -r 'first(.entries[]? | select(.id == "vtt_confirm_costline") | .text) // ""' <<<"${DUMP:-null}")"
QUOTED="$(grep -oE "[0-9]+" <<<"$COST_LINE" | tail -1 || true)"
check "personal: the price follows the distance" \
    "$(awk -v q="${QUOTED:--9}" -v e="$EXPECTED" 'BEGIN { d = q - e; print (d >= -1 && d <= 1) ? "true" : "false" }')" "'${COST_LINE}', expected about ${EXPECTED}"
tp_dialog select vtt_confirm_no
sleep 5
check_eq "personal: No does not travel" "$(( $(marker 'Teleported') - BEFORE ))" 0
end_phase

finish

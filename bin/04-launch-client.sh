#!/usr/bin/env bash
# Launches the client under SdtdTestPilot (connect mode) via Scheduled Tasks and waits
# for the command queue to become ready.
# Usage: 04-launch-client.sh <profile>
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

# Surface `set -e` failures instead of exiting silently (see lib/common.sh).
trace_errors

[ $# -eq 1 ] || die "usage: $0 <profile>"
PROFILE="$1"
load_profile "$PROFILE"

for var in CLIENT_GAME_PATH CLIENT_EXE_NAME OMEN_TASK_NAME OMEN_USER_ID OMEN_QUEUE_DIR SERVER_IP SERVER_PORT; do
    require_var "$var"
done
READY_TIMEOUT_SECONDS="${READY_TIMEOUT_SECONDS:-300}"

# Discord's ModEvents.MainMenuOpening handler returns StopHandlersAndVanilla - suppressing
# the vanilla main menu, and with it the MainMenuOpened event MainMenuTrigger waits on -
# unless Discord is disabled. See lib/windows/Set-DiscordDisabledPref.ps1 for the full
# mechanism, for why no launch argument can do this instead, and for why both the v3.x
# and the v2.6 storage formats have to be written. The backup lives in OMEN_SCRATCH_DIR
# rather than being passed back through argv, both because the v2.6 format is a JSON blob
# and to match how the client-side mod backup is handled in 03-deploy-mods.sh.
require_var OMEN_SCRATCH_DIR
DISCORD_PREF_BACKUP="${OMEN_SCRATCH_DIR}\\discord-pref-backup.json"
log "disabling Discord integration for this run..."
run_on_omen_script "$ROOT_DIR/lib/windows/Set-DiscordDisabledPref.ps1" \
    -Mode Apply -ExpectedUser "\"${OMEN_USER_ID}\"" -BackupPath "\"${DISCORD_PREF_BACKUP}\""

log "resetting command queue..."
testpilot_reset_queue

EXE_PATH="${CLIENT_GAME_PATH}\\${CLIENT_EXE_NAME}"
# TESTPILOT_MODE picks the topology.
#
#   connect  - join the Docker dedicated server. The world lives in the server process.
#   hostload - the client hosts the world itself, with no server involved. Worth running
#              because travel takes a different branch for a local player than for a remote
#              one, and each branch has its own GatherCompanions call site - so a
#              dedicated-server run leaves the single-player path untested.
#
# In hostload mode nothing should start the Docker server: it would bind the same port the
# hosting client wants.
TESTPILOT_MODE="${TESTPILOT_MODE:-connect}"
case "$TESTPILOT_MODE" in
    connect)
        ARGS="-SkipNewsScreen=true -testpilot.mode=connect -testpilot.ip=${SERVER_IP} -testpilot.port=${SERVER_PORT} -testpilot.queue=${OMEN_QUEUE_DIR} -testpilot.readytimeout=${READY_TIMEOUT_SECONDS}"
        ;;
    hostload)
        # Navezgane ships with the game, so hosting it needs no world generation. The save
        # name is this tool's own, never a world someone plays on.
        HOSTLOAD_WORLD="${HOSTLOAD_WORLD:-Navezgane}"
        HOSTLOAD_GAME_NAME="${HOSTLOAD_GAME_NAME:-VttAutotestHost}"
        ARGS="-SkipNewsScreen=true -testpilot.mode=hostload -testpilot.world=${HOSTLOAD_WORLD} -testpilot.gamename=${HOSTLOAD_GAME_NAME} -testpilot.queue=${OMEN_QUEUE_DIR} -testpilot.readytimeout=${READY_TIMEOUT_SECONDS}"

        # Start from a save with no history. In connect mode 03-deploy-mods.sh resets the
        # server's visit history for exactly this reason; hostload skips that stage, so
        # without this the hosted save accumulates destinations across runs - and a scenario
        # that picks one then travels to a trader recorded by a *previous* run, hundreds of
        # metres away, which aborts as "destination was not ready".
        #
        # Only ever this tool's own save name, never a world anyone plays on. It is also what
        # keeps a player killed by an earlier run from poisoning the next one, the way
        # --fresh-save does for the dedicated server.
        HOSTLOAD_SAVE_DIR="\$env:APPDATA\\7DaysToDie\\Saves\\${HOSTLOAD_WORLD}\\${HOSTLOAD_GAME_NAME}"
        #
        # HOSTLOAD_KEEP_SAVE=1 is for a relaunch within one run (run-settings-check.sh), where
        # what the first session recorded is exactly what is being tested.
        if [ "${HOSTLOAD_KEEP_SAVE:-0}" = "1" ]; then
            log "keeping the hosted save '${HOSTLOAD_GAME_NAME}' from earlier in this run"
        else
            log "clearing the hosted save '${HOSTLOAD_GAME_NAME}' so the run starts from nothing"
            run_on_omen_cmd "if (Test-Path \"${HOSTLOAD_SAVE_DIR}\") { Remove-Item \"${HOSTLOAD_SAVE_DIR}\" -Recurse -Force }"
        fi

        log "hosting ${HOSTLOAD_WORLD} locally as save '${HOSTLOAD_GAME_NAME}' (no dedicated server)"
        ;;
    *)
        die "unknown TESTPILOT_MODE '$TESTPILOT_MODE' (expected connect or hostload)"
        ;;
esac

# CLIENT_LANGUAGE picks the game's UI language for this launch. It is the game's own
# `-language=<name>` launch argument (Localization.RequestedLanguage reads it through
# GameUtils.GetLaunchArgument), not a testpilot one, and the name is the column name from
# Localization.csv: english, german, japanese, schinese, ... Leave it empty to let the
# client use whatever language it is configured with.
#
# The language cannot be changed without restarting the client, which is why the sweep in
# 08-language-sweep.sh relaunches rather than switching in place.
CLIENT_LANGUAGE="${CLIENT_LANGUAGE:-}"
if [ -n "$CLIENT_LANGUAGE" ]; then
    ARGS="$ARGS -language=${CLIENT_LANGUAGE}"
    log "launching with UI language '${CLIENT_LANGUAGE}'"
fi

log "launching client via scheduled task '$OMEN_TASK_NAME'..."
run_on_omen_script "$ROOT_DIR/lib/windows/Start-TestPilotClient.ps1" \
    -ExePath "\"${EXE_PATH}\"" \
    -Arguments "\"${ARGS}\"" \
    -WorkingDirectory "\"${CLIENT_GAME_PATH}\"" \
    -TaskName "\"${OMEN_TASK_NAME}\"" \
    -UserId "\"${OMEN_USER_ID}\""

# Check client vs server compatibility *before* settling in for the READY wait. The Docker
# server runs startserver-with-update.sh, so it quietly picks up new 7DTD releases while
# the client stays pinned to whatever was installed - and a mismatched client shows a
# version dialog and never connects, which from here is indistinguishable from any other
# hang. Catching it now turns a silent READY_TIMEOUT_SECONDS-long wait into an immediate,
# actionable error. Only a confirmed mismatch is fatal: if either version can't be read,
# say so and carry on rather than blocking a run that might be perfectly fine.
# Only the version check is server-specific. The READY wait below is not - a hosting client
# still has to finish loading its world before the queue answers - so this skips the check
# and nothing else. (Returning early here instead was tried, and it skipped the READY wait
# too: the scenario then ran against a client that had not loaded a world yet and reported
# that it could not find the player.)
if [ "$TESTPILOT_MODE" = "hostload" ]; then
    log "hostload: no server to compare versions against, skipping the compatibility check"
else
    SERVER_COMPAT="$(docker_server_compat_version)"
    CLIENT_COMPAT="$(run_on_omen_script "$ROOT_DIR/lib/windows/Get-ClientVersion.ps1" -TimeoutSeconds 60 \
        | tr -d '\r' | sed -n 's/^COMPATIBILITY //p' | head -1)"
    if [ -z "$SERVER_COMPAT" ] || [ -z "$CLIENT_COMPAT" ]; then
        log "warn: could not determine both versions (server='${SERVER_COMPAT:-?}' client='${CLIENT_COMPAT:-?}'), skipping the compatibility check"
    elif [ "$SERVER_COMPAT" != "$CLIENT_COMPAT" ]; then
        die "game version mismatch: server is V${SERVER_COMPAT}, client is V${CLIENT_COMPAT}. The client cannot join and would just hang at the version dialog. Update the client install at ${CLIENT_GAME_PATH} to V${SERVER_COMPAT} (or pin the server - see docs/runbook.md)."
    else
        log "version check ok: server and client are both V${SERVER_COMPAT}"
    fi
fi

# In a subshell because the wait dies on a timeout, and the log has to be kept first: the next
# launch rotates it away, and it is the only record of how far the client got. GamePref and token
# lines are dropped because the game writes account tokens there.
if ! ( testpilot_wait_ready "$READY_TIMEOUT_SECONDS" ); then
    STALLED_LOG="$ROOT_DIR/output/$PROFILE/client-stalled-$(date -u +%Y%m%dT%H%M%SZ).log"
    mkdir -p "$(dirname "$STALLED_LOG")"
    run_on_omen_cmd "\$p = Join-Path \$env:USERPROFILE 'AppData\\LocalLow\\The Fun Pimps\\7 Days To Die\\Player.log'; Get-Content \$p | Where-Object { \$_ -notmatch 'GamePref|[Tt]oken' }" \
        > "$STALLED_LOG" 2>/dev/null || true
    die "the client did not become ready; its log is kept in $STALLED_LOG"
fi
log "client is connected and the command queue is ready"

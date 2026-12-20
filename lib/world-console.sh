#!/usr/bin/env bash
# Runs a console command wherever the world actually lives, which is not the same place in
# every topology:
#
#   connect  - the client joins a dedicated server. The world, and every entity in it, lives
#              in the server process; the client only has a replica. Commands go through
#              lib/server-console.sh.
#   hostload - the client hosts the world itself. There is no second process, so commands go
#              through the client's own command queue.
#
# Scenarios that touch entities have to use this rather than picking a helper directly. The
# cost of getting it wrong is not an error but a plausible wrong answer: a marker written to
# a client-side replica is invisible to the server code that reads it, and an entity spawned
# on the client does not exist server-side at all. Both happened - see docs/lessons-learned.md.
#
# TESTPILOT_MODE selects the topology and defaults to connect, matching 04-launch-client.sh.
# Source after lib/common.sh, lib/testpilot-queue.sh and lib/server-console.sh.

# world_console <command> [expect_substring] [timeout_seconds]: runs the command where the
# world is and prints its console output as plain text.
#
# expect_substring is only meaningful in connect mode, where the reply arrives asynchronously
# on the server's log stream and there is nothing to block on. The client queue already waits
# for its own result file, so the argument is accepted and ignored there.
world_console() {
    local command="$1"
    local expect="${2:-}"
    local timeout="${3:-20}"

    case "${TESTPILOT_MODE:-connect}" in
        hostload)
            submit_and_check "$command" | jq -r '.output'
            ;;
        connect)
            server_console_checked "$command" "$expect" "$timeout" | grep -v "Executing command" || true
            ;;
        *)
            die "unknown TESTPILOT_MODE '${TESTPILOT_MODE}' (expected connect or hostload)"
            ;;
    esac
}

# world_le: the entity list, from whichever side owns it.
world_le() {
    world_console "le" "Total of"
}

# world_player_id <le output>: the local player's entity id.
#
# The type differs by topology - EntityPlayerLocal when the client hosts, EntityPlayer for a
# remote player as the server sees them - so match both rather than the one that happened to
# be in front of us.
world_player_id() {
    printf '%s' "$1" | grep -oP '\[type=EntityPlayer(?:Local)?, name=[^,]*, id=\K[0-9]+' | head -1 || true
}

# world_player_alive: prints true or false for the player, from the side that owns the world.
#
# Dialogs can still be driven, and costs charged, while the game shows its respawn screen, so a
# scenario that only looks at those passes with a dead player. One did, on V3.3: every
# screenshot of the paging and cost stages was the respawn screen, and both were reported ok.
world_player_alive() {
    local line dead health
    line="$(world_le | grep -P '\[type=EntityPlayer(Local)?, name=' | head -1 || true)"
    dead="$(printf '%s' "$line" | grep -oP 'dead=\K[A-Za-z]+' | tr '[:upper:]' '[:lower:]' || true)"
    health="$(printf '%s' "$line" | grep -oP 'health=\K-?[0-9]+' || true)"
    if [ "$dead" = "false" ] && [ "${health:-0}" -gt 0 ]; then
        printf 'true'
    else
        printf 'false'
    fi
}

# world_stop_enemy_spawns: no new enemies from here on, and prints what the world says about it.
#
# The scenarios stand still in the open for minutes at a time, and zombies killed the player
# halfway through a V3.3 gate. EnemySpawnMode in sdtdserver.xml does not do this: the server
# read the pref as False and still started the world with the game stat True, and zombies came.
# The stat belongs to the save, so this is only done on a throwaway one.
world_stop_enemy_spawns() {
    local stat
    [ "${TESTPILOT_FRESH_SAVE:-0}" = "1" ] || return 0
    for stat in EnemySpawnMode IsSpawnEnemies; do
        world_console "setgamestat ${stat} false" "set to" 10 >/dev/null || true
        world_console "getgamestat ${stat}" "GameStat.${stat}" 10 | grep -oE "GameStat\.${stat} = [A-Za-z]+" | tail -1 || true
    done
}

# world_enemy_count: how many zombies the world holds right now.
world_enemy_count() {
    world_le | grep -cP 'name=zombie[A-Za-z0-9]*, id=' || true
}

# world_log_grep_count <pattern>: how many lines matching <pattern> the game logged.
#
# Which log that is follows the topology, and getting it wrong is quiet rather than loud: a
# hostload run counted zero "Gathered" lines because it was reading the *dedicated server's*
# log while the game was running entirely inside the client.
#
#   connect  - the server's own output_log__*.txt, on this machine.
#   hostload - the client is the game, and Unity writes its log to
#              %USERPROFILE%\AppData\LocalLow\The Fun Pimps\7 Days To Die\Player.log
#              (not the game folder, and not the older AppData\Roaming location that still
#              has stale files in it).
# client_log_grep_count <pattern>: how many lines matching <pattern> the *client* logged,
# whichever topology this is.
#
# Not everything the mod does is server-side even when there is a server. Charging a remote
# player happens on their client ("Consumed local travel cost for ..."), as does the warning
# when it removed the wrong number of items - so counting those in the server's log finds
# nothing and says the code never ran.
client_log_grep_count() {
    local pattern="$1"
    run_on_omen_cmd "\$p = Join-Path \$env:USERPROFILE 'AppData\\LocalLow\\The Fun Pimps\\7 Days To Die\\Player.log'; if (Test-Path \$p) { (Select-String -Path \$p -Pattern '${pattern}' -AllMatches | Measure-Object).Count } else { 0 }" \
        | tr -d '\r' | grep -oE '^[0-9]+' | head -1 || printf '0'
}

world_log_grep_count() {
    local pattern="$1"
    case "${TESTPILOT_MODE:-connect}" in
        hostload)
            client_log_grep_count "$pattern"
            ;;
        connect)
            local log
            log="$(docker_server_latest_log)"
            if [ -n "$log" ]; then
                grep -c "$pattern" "$log" || true
            else
                printf '0'
            fi
            ;;
    esac
}

# world_spawn_entity <prefab> <spawn command>: spawns one entity and returns *its* id.
#
# Not "the first id with that name in `le`" - the world already has traders, and picking one
# of those instead of the entity just created is silent: the id is real, the entity exists,
# and only something later fails. A paging run picked up a world trader 120m away and then
# could not open its dialog; the previous scenarios had simply been lucky.
#
# So the ids for that prefab are read before and after, and the difference is the answer.
world_spawn_entity() {
    local prefab="$1" spawn_cmd="$2" before after new_id attempt
    before="$(world_le | grep -oP "name=${prefab}, id=\K[0-9]+" | sort -u || true)"
    for attempt in 1 2 3; do
        world_console "$spawn_cmd" "" 10 >/dev/null
        sleep 3
        after="$(world_le | grep -oP "name=${prefab}, id=\K[0-9]+" | sort -u || true)"
        new_id="$(comm -13 <(printf '%s\n' "$before") <(printf '%s\n' "$after") | head -1 || true)"
        if [ -n "$new_id" ]; then
            printf '%s' "$new_id"
            return 0
        fi
        log "attempt ${attempt}: no new ${prefab} appeared in the entity list yet"
    done
    return 1
}

# world_spawn_at_player <prefab>...: spawns one of each prefab at the player's position, where
# the world lives, and prints the new entity ids one per line in the order given.
#
# This replaces `se <player> <prefab>` sent through the client queue. In connect mode that runs
# on the client alone: ConsoleCmdSpawnEntity creates the entity with the client's own
# EntityFactory.nextEntityID and adds it to the client's world, and the server never hears of
# it. The id it gets is one the server will hand to an entity of its own sooner or later, and
# when the server sends that entity the client already has the id - the duplicate spawn is
# dropped, the server's updates for its entity land on the client-only trader, and a removal
# of the server's entity removes the trader. Both were seen in the release gate: a trader that
# vanished between two dialog opens, and one that was no longer recognised as the trader being
# talked to. spawnentityat on the world's own console gives an entity both sides agree on.
world_spawn_at_player() {
    local le player_line pos x y z prefab id
    le="$(world_le)"
    player_line="$(printf '%s' "$le" | grep -P '\[type=EntityPlayer(Local)?, name=' | head -1 || true)"
    pos="$(printf '%s' "$player_line" | grep -oP 'pos=\(\K[^)]+' || true)"
    if [ -z "$pos" ]; then
        log "could not read the player's position from 'le'"
        return 1
    fi
    x="$(printf '%s' "$pos" | cut -d, -f1 | tr -d ' ')"
    y="$(printf '%s' "$pos" | cut -d, -f2 | tr -d ' ')"
    z="$(printf '%s' "$pos" | cut -d, -f3 | tr -d ' ')"
    for prefab in "$@"; do
        if ! id="$(world_spawn_entity "$prefab" "spawnentityat ${prefab} ${x} ${y} ${z}")"; then
            log "${prefab} did not appear in the entity list after spawning at (${x}, ${y}, ${z})"
            return 1
        fi
        printf '%s\n' "$id"
    done
}

# world_log_grep_last <pattern>: the most recent line matching <pattern>, from whichever log
# the game is writing. Counting tells you something happened; this tells you what it decided.
world_log_grep_last() {
    local pattern="$1"
    case "${TESTPILOT_MODE:-connect}" in
        hostload)
            run_on_omen_cmd "\$p = Join-Path \$env:USERPROFILE 'AppData\\\\LocalLow\\\\The Fun Pimps\\\\7 Days To Die\\\\Player.log'; if (Test-Path \$p) { (Select-String -Path \$p -Pattern '${pattern}' | Select-Object -Last 1).Line }" \
                | tr -d '\r' || true
            ;;
        connect)
            local log
            log="$(docker_server_latest_log)"
            if [ -n "$log" ]; then
                grep -oE "$pattern" "$log" | tail -1 || true
            fi
            ;;
    esac
}

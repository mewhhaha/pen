#!/usr/bin/env bash
# The shipping player has no compiler. Optional AOT packages carry a
# precompiled guest and use the same request pipes as a development run.
set -euo pipefail
unset PEN_GUEST_OFFER PEN_GUEST_AOT
dir="$(cd "$(dirname "$0")" && pwd)"
if [[ -f $dir/access.sh && ${1:-} != apply && ${1:-} != check-workers && ${1:-} != packets ]]; then
    source "$dir/access.sh"
    has_window=1
    for option in "$@"; do
        if [[ $option == --headless ]]; then has_window=0; fi
    done
    launch_access_device "$has_window" "$@"
fi
if [[ -z ${PEN_MOVIE_WORK:-} ]]; then
    for ((pos=1; pos<$#; pos++)); do
        if [[ ${!pos} == --record ]]; then
            next=$((pos+1))
            exec bash "$dir/movie.sh" "${!next}" "$0" "$@"
        fi
    done
fi
# Match the live host's worker policy. Headless checks retain synchronous
# execution unless explicitly configured. The supervisor starts no guest
# workers until Goose dispatches a real batch.
if [[ ${1:-} != packets && -z ${PEN_KERNEL_WORKERS:-} && -x $dir/pen-window && -f $dir/kernel.sh &&
      ${PEN_KERNELS:-} != 0 && ${PEN_KERNELS:-} != false ]] &&
   ((BASH_VERSINFO[0]>5 || (BASH_VERSINFO[0]==5 && BASH_VERSINFO[1]>=1))); then
    setting=auto
    for option in "$@"; do
        if [[ $option == --headless ]]; then setting=""; fi
    done
    if [[ -n $setting ]]; then export PEN_KERNEL_WORKERS=auto; fi
fi
if [[ -z ${PEN_KERNEL_DIR:-} && ${PEN_KERNEL_WORKERS:-} =~ ^(auto|[1-9][0-9]{0,8})$ &&
      ${1:-} != apply && ${1:-} != check-workers && ${1:-} != packets ]]; then
    worker="$dir/player-bin"
    if [[ ! -x $worker ]]; then worker="$dir/pen"; fi
    exec bash "$dir/kernel.sh" "$worker" "$0" "$@"
fi
export PEN_REPORT_SYSTEM="linux $HOSTTYPE"
if [[ -r /proc/sys/kernel/osrelease ]]; then PEN_REPORT_SYSTEM+=", $(</proc/sys/kernel/osrelease)"; fi
device="$dir/pen-window"
aot=0
may_compile=0
link=0
net=0
mods=0
window=1
gpu=0
packets=0
if [[ ${1:-} == packets ]]; then
    packets=1
    window=0
    shift
fi
work=''
staged=()
destinations=()
# wtime grants directories. Stage explicit file arguments outside the
# installation so a request for one file never grants its entire parent.
finish_player() {
    local status=$? i
    if ((status == 0)); then
        for i in "${!staged[@]}"; do
            if [[ -f ${staged[i]} && ! -L ${staged[i]} ]]; then
                if [[ ${staged[i]} == *.scene ]] && cmp -s -- "${staged[i]}" "${destinations[i]}"; then continue; fi
                mv -fT -- "${staged[i]}" "${destinations[i]}" || status=1
            fi
        done
    fi
    if [[ -n $work ]]; then rm -rf -- "$work"; fi
    exit "$status"
}
player_work() {
    if [[ -z $work ]]; then
        work="$(mktemp -d /var/tmp/pen-game-XXXXXXXX)"
        trap finish_player EXIT
    fi
}

if [[ -x "$dir/player-bin" ]]; then
    if [[ ${1:-} == --player-bundle || ${1:-} == --player-loose ]]; then
        # The receiver supplies a directory, never executable code or
        # launch flags. Only the local interpreter and devices may run.
        [[ $# == 2 && $2 == /* && -d $2 ]] || exit 2
        game=$2
        if [[ $1 == --player-bundle ]]; then game+=/game; fi
        player=("$dir/player-bin" --allow-files "$2" --allow-env PEN_SMOKE_FRAMES)
        if [[ -n ${PEN_ACCESS_DIR:-} ]]; then
            player+=(--allow-files "$PEN_ACCESS_DIR" --allow-env PEN_ACCESS_DIR)
        fi
        set -- --game "$game" --data "$2/data"
        if [[ ! -x $device || -z ${DISPLAY:-}${WAYLAND_DISPLAY:-}${SDL_VIDEODRIVER:-} ]]; then window=0; fi
    else
        may_compile=1
        player=("$dir/player-bin" --allow-files / --allow-env '*')
        if ((!packets)) && [[ $# -gt 0 && $1 != -* ]]; then game=$1; shift; set -- --game "$game" "$@"; fi
    fi
else
    # Applying an update needs the sibling staging directory and the
    # patch. This path never boots a game or starts a display device.
    if [[ ${1:-} == apply ]]; then
        if [[ $# != 2 || ! -f $2 ]]; then echo "usage: ./play apply PATCH" >&2; exit 2; fi
        patch="$(realpath -e -- "$2")"
        parent="$(dirname "$dir")"
        coproc UPDATE {
            PEN_LAUNCH_PIPE=1 exec "$dir/pen" --output-limit 1099511627776 --allow-files "$parent" --allow-files "$(dirname "$patch")" \
                --allow-env PEN_LAUNCH_PIPE -- apply "$patch"
        }
        pid=$UPDATE_PID
        exec 3<&"${UPDATE[0]}" 4>&"${UPDATE[1]}"
        while IFS= read -r -d '' op <&3 && [[ -n $op ]]; do
            [[ $op == executable ]] || exit 1
            IFS= read -r -d '' _ <&3
            IFS= read -r -d '' _ <&3
            IFS= read -r -d '' file <&3
            if [[ $file == "$parent"/.pen-build-*/?* && -f $file && ! -L $file ]] && chmod 755 -- "$file"; then
                printf '000000000' >&4
            else
                printf '000000001' >&4
            fi
        done
        wait "$pid"
        exit 0
    fi
    if [[ ${1:-} == check-workers ]]; then
        cd "$dir"
        exec ./pen --allow-files . -- check-workers "${2:-.}"
    fi
    cd "$dir"
    player=(./pen --allow-files . --allow-env PEN_AUDIO_BUFFER --allow-env PEN_GPU_TIMES
            --allow-env PEN_STARTUP --allow-env PEN_ASSET_PREFETCH --allow-env PEN_GRAPHICS_TIER --allow-env SteamDeck
            --allow-env PEN_COLOR_FILTER --allow-env PEN_TEXT_SCALE --allow-env PEN_REDUCED_MOTION
            --allow-env PEN_FRAME_TIMES --allow-env PEN_PROFILE_WARMUP --allow-env PEN_PROFILE_FRAMES
            --allow-env PEN_TRACE_OUT --allow-env PEN_SMOKE_FRAMES --allow-env PEN_REPORT_SYSTEM --allow-env PEN_CRASH_TEST --allow-env HOME)
    if [[ -n ${PEN_MOVIE_WORK:-} ]]; then
        player+=(--allow-files "$PEN_MOVIE_WORK" --allow-env PEN_MOVIE_WORK)
    fi
    player+=(--allow-env PEN_KERNELS --allow-env PEN_KERNEL_WORKERS --allow-env SteamAppId)
    if [[ -n ${PEN_ACCESS_DIR:-} ]]; then
        player+=(--allow-files "$PEN_ACCESS_DIR" --allow-env PEN_ACCESS_DIR)
    fi
    if [[ -n ${PEN_KERNEL_DIR:-} ]]; then
        player+=(--allow-files "$PEN_KERNEL_DIR" --allow-env PEN_KERNEL_DIR)
    fi
    if [[ -f $dir/module.sha256 ]]; then aot=1; fi
    if [[ ! -x $device ]]; then window=0; fi
    # Relative paths still belong to the game. Explicit absolute paths
    # can point to release inputs and outputs outside the installation.
    options=("$@")
    for ((i=0; i<${#options[@]}; ++i)); do
        kind=${options[i]}
        case "$kind" in
            --game|--assets|--shots|--data|--scene|--mod|--script-file|--replay|--screenshot|--shot|--overlay-shot|--trace|--record-input)
                ((++i)) ;;
            --out|-o) if ((!packets)); then continue; fi; kind=--out; ((++i)) ;;
            --size|--fps|--frames|--script) ((++i)); continue ;;
            -*) continue ;;
            *) if ((!packets)); then continue; fi; kind=--out ;;
        esac
        path=${options[i]:-}
        if [[ $path != /* ]]; then continue; fi
        path=$(realpath -ms -- "$path")
        options[i]=$path
        if [[ $path == "$dir" ]]; then options[i]=.; continue; fi
        if [[ $path == "$dir/"* ]]; then
            options[i]=./${path#"$dir/"}
            continue
        fi
        if [[ ( $kind == --game || $kind == --mod ) && -f $path ]]; then kind=module; fi
        case "$kind" in
            --game|--assets|--mod|--shots|--data|--out)
                if [[ $path == / ]]; then echo "pen: expected a directory below /" >&2; exit 1; fi
                case "$kind" in --shots|--data|--out) mkdir -p -- "$path" ;; esac
                player+=(--allow-files "$path") ;;
            *)
                player_work
                if [[ ! -d $work/files ]]; then mkdir "$work/files"; player+=(--allow-files "$work/files"); fi
                local_file=$work/files/$i
                if [[ $kind == module ]]; then local_file+=.wasm; fi
                if [[ $kind == --scene ]]; then local_file+=.scene; fi
                options[i]=$local_file
                if [[ $kind == --script-file || $kind == --replay || $kind == module ]]; then
                    cp -- "$path" "$local_file"
                else
                    if [[ $kind == --scene && -f $path ]]; then cp -- "$path" "$local_file"; fi
                    staged+=("$local_file")
                    destinations+=("$path")
                fi ;;
        esac
    done
    set -- "${options[@]}"
    if ((!packets)); then set -- --data data "$@"; fi
fi
for arg in "$@"; do
    case "$arg" in
      --headless) window=0 ;;
      --record|--shot|--screenshot|--script|--script-file) export PEN_HDR=0 ;;
      --aot) aot=1 ;;
      --mod) mods=$((mods+1)) ;;
      --net) net=1 ;;
      --spectate|--broadcast|--devtools-listen) link=1 ;;
      --gpu|--software)
        gpu=1
        device="$dir/pen-window-gpu"
        if [[ $arg == --software ]]; then export PEN_SOFTWARE=1; fi ;;
    esac
done
if ((may_compile || aot)) && [[ -f $dir/aot.sh ]]; then
    source "$dir/aot.sh"
    if ((may_compile && !aot)) && aot_preferred run "$@"; then aot=1; fi
fi
codec=()
if ((!window && gpu)); then
    # The GPU device also services movie audio on this channel.
    if [[ ! -x $device ]]; then
        echo "Headless GPU play requires a desktop GPU build" >&2
        exit 1
    fi
    codec=("$device" --headless)
    export PEN_GPU_PIPE=1
    if [[ ! -x $dir/player-bin ]]; then player+=(--allow-env PEN_GPU_PIPE); fi
elif ((!window)) && [[ -n ${PEN_MOVIE_WORK:-} ]]; then
    if [[ -x $dir/pen-audio ]]; then codec=("$dir/pen-audio")
    elif [[ -x $dir/pen-window ]]; then codec=("$dir/pen-window" --audio)
    fi
    if ((${#codec[@]})); then
        export PEN_AUDIO_PIPE=1
        if [[ ! -x $dir/player-bin ]]; then player+=(--allow-env PEN_AUDIO_PIPE); fi
    fi
fi
mode=()
if ((packets)); then mode+=(packets); fi
if ((window)); then
    if [[ ! -x $device ]]; then
        echo "Build the device with just pen-goose --desktop (and --gpu for WebGPU) first" >&2
        exit 1
    fi
    mode+=(--window)
fi
for arg in "$@"; do
    case "$arg" in --help|-h|--version|-V) "${player[@]}" -- "${mode[@]}" "$arg"; exit ;; esac
done
if ((window)) && [[ -n ${PEN_STEAM_APP_ID:-} && ${PEN_STEAM:-1} == 1 &&
                    ( ! -x $dir/player-bin || -n ${PEN_STEAM:-} || -n ${PEN_STEAM_DEBUG:-} ) ]]; then
    if [[ $("$device" --steam-restart) == restarted ]]; then exit 0; fi
fi
# Snapshot the queue and consent before the game can change either. The
# Goose worker sends approved report bodies one at a time in the background.
start_report_delivery() (
    coproc REPORTS { exec ./pen --allow-files . --allow-files "$1" --allow-files "$2" -- send-reports "$1" "$2"; }
    exec 3<&"${REPORTS[0]}" 4>&"${REPORTS[1]}"
    IFS= read -r -d '' state <&3 && [[ $state == ready ]] || return 0
    {
        printf '000000000'
        while IFS= read -r -d '' kind && IFS= read -r -d '' game &&
              IFS= read -r -d '' endpoint && IFS= read -r -d '' body; do
            case "$kind" in
                crash) type="text/plain; charset=utf-8" ;;
                performance) type=application/json ;;
                *) break ;;
            esac
            if printf '%s' "$body" | curl -q --globoff --disallow-username-in-url --silent --show-error --fail \
                --max-time 30 --proto '=https,http' --header "Content-Type: $type" \
                --header "X-Pen-Report: $kind" --header "X-Pen-Game: $game" \
                --data-binary @- --url "$endpoint" >/dev/null; then
                printf '000000000'
            else
                printf '000000001'
                break
            fi
        done
    } <&3 >&4 &
)

if ((!packets)) && [[ ! -x $dir/player-bin && ${PEN_REPORTS:-} != off ]]; then
    report_game=game
    report_data=data
    for ((pos=1; pos<=$#; pos++)); do
        case "${!pos}" in
            --game) pos=$((pos+1)); report_game=${!pos:-} ;;
            --data) pos=$((pos+1)); report_data=${!pos:-} ;;
            --replay|--spectate) report_game=""; break ;;
        esac
    done
    if [[ -n $report_game && -n $report_data && -f $report_game/reports.json &&
          -f $report_data/reports/consent.json && -d $report_data/reports/queue ]]; then
        start_report_delivery "$report_game" "$report_data" || echo "reports: could not start transport" >&2
    fi
fi
if ((aot || link || net || mods>1)); then
    player_work
fi
if ((link || net)); then
    if [[ ! -f $dir/link.sh ]]; then echo "This player needs a socket device" >&2; exit 1; fi
    source "$dir/link.sh"
    link_prepare "$work"
    if [[ ! -x "$dir/player-bin" ]]; then
        player+=(--allow-files "$work" --allow-env PEN_LINK_PIPE --allow-env PEN_NET_PIPE)
    fi
fi
if ((aot)); then
    if [[ ! -f $dir/aot.sh ]]; then echo "This player needs an --aot package" >&2; exit 1; fi
    aot_prepare "$work"
    if [[ ! -x "$dir/player-bin" ]]; then
        player+=(--allow-files "$PEN_GUEST_AOT" --allow-env PEN_GUEST_AOT)
        mode+=(--aot)
    fi
fi
if ((mods>1)); then
    if [[ ! -x "$dir/player-bin" ]]; then echo "Multiple mods need the development launcher" >&2; exit 1; fi
    source "$dir/mods.sh"
    mods_prepare "$work" "$mods"
fi
player+=(-- "${mode[@]}")
status=0
if ((!window)); then
    if [[ -z $work ]] && ((!${#codec[@]})); then exec "${player[@]}" "$@"; fi
    coproc HEADLESS { exec "${player[@]}" "$@"; }
    pid=$HEADLESS_PID
    exec 3<&"${HEADLESS[0]}" 4>&"${HEADLESS[1]}"
    if ((aot)); then aot_start >&4; fi
    if ((link || net)); then link_start >&4; fi
    if ((mods>1)); then mods_start >&4; fi
    if ((${#codec[@]})); then "${codec[@]}" <&3 >&4; fi
    cat <&3
    wait "$pid" || status=$?
    if ((mods>1)); then mods_stop; fi
    if ((aot)); then aot_stop; fi
    if ((link || net)); then link_stop; fi
    exit "$status"
fi

# The player requests either a guest reply or a device reply at a time.
# Share the response channel without relaying frame data through Bash.
if ((aot || link || net || mods>1)); then
    coproc DEVICE {
        if ((aot)); then aot_start; fi
        if ((link || net)); then link_start; fi
        if ((mods>1)); then mods_start; fi
        device_status=0
        "$device" 5>&- 6>&- 9>&- 7>&- 8>&- || device_status=$?
        if ((mods>1)); then mods_stop; fi
        if ((aot)); then aot_stop; fi
        if ((link || net)); then link_stop; fi
        exit "$device_status"
    }
else
    coproc DEVICE { exec "$device"; }
fi
pid=$DEVICE_PID
exec 3<&"${DEVICE[0]}" 4>&"${DEVICE[1]}"
# When window initialization fails, the device may have closed its guest
# pipes before the player opens them. Reap both sides even in that case.
"${player[@]}" "$@" <&3 >&4 &
session=$!
writer=${DEVICE[1]:-}
if [[ -n $writer ]]; then exec {writer}>&-; fi
exec 3<&- 4>&-
ended=""
wait -n -p ended "$pid" "$session" || status=$?
if [[ ${ended:-} == "$pid" ]]; then
    if ((status != 0)); then kill -TERM "$session" 2>/dev/null || true; fi
    wait "$session" || status=$?
else
    wait "$pid" || status=1
fi
exit "$status"

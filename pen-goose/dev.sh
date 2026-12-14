# Coordinate the compiler and player without sharing either process's
# command streams. Only the Goose watcher writes the revision markers.
set -euo pipefail
dir="$(cd "$(dirname "$0")" && pwd)"
game=.
player=desktop
pipeline=1
args=()
while (($#)); do
    case "$1" in
      --project)
        if (($# < 2)) || [[ -z $2 ]]; then echo "missing --project directory" >&2; exit 2; fi
        game=$2
        shift 2 ;;
      --no-pipeline) pipeline=0; shift ;;
      --web) player=web; shift ;;
      --headless)
        if [[ $player == web ]]; then echo "web runs in a browser" >&2; exit 2; fi
        player=run; shift ;;
      --game|--dev-session|--replay)
        echo "dev uses a live checkout, use --project DIR" >&2; exit 2 ;;
      --help|-h|-V|--version) exec "$dir/pen" "$1" ;;
      --data|--mod|--frames|--size|--script|--script-file|--shot|--screenshot|--shots|--overlay-shot|--fps|--frame-budget|--audio-buffer|--record|--trace|--record-input)
        if (($# < 2)); then echo "missing value for $1" >&2; exit 2; fi
        args+=("$1" "$2")
        shift 2 ;;
      *) args+=("$1"); shift ;;
    esac
done
if [[ $player == web && ( ! -x $dir/pen-socket || ! -f $dir/browser/player.wasm ) ]]; then
    echo "Build the host with just pen-goose --http and the browser player with just pen-goose --web" >&2
    exit 1
fi
work="$(mktemp -d /var/tmp/pen-dev-XXXXXXXX)"
watcher=""
tools=""
recipes=""
playing=""
stop_dev() {
    touch "$work/stop"
    if [[ -n $tools ]]; then
        kill -TERM "$tools" 2>/dev/null || true
        wait "$tools" || true
    fi
    if [[ -n $recipes ]]; then
        kill -TERM "$recipes" 2>/dev/null || true
        wait "$recipes" || true
    fi
    if [[ -n $watcher ]]; then
        kill -TERM "$watcher" 2>/dev/null || true
        wait "$watcher" || true
    fi
    if [[ -n $playing && $player == web ]]; then kill -TERM "$playing" 2>/dev/null || true; fi
    if [[ -n $playing ]]; then wait "$playing" || true; fi
    rm -rf -- "$work"
}
trap stop_dev EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
PEN_DEV_WORK="$work" "$dir/pen" compile --watch --project "$game" &
watcher=$!
if [[ $player != web ]]; then
    PEN_DEV_WORK="$work" "$dir/pen" compile --watch --devtools --project "$game" &
    tools=$!
fi
# A previous build may be present even if the checkout no longer builds.
# Wait until this session has compiled and published the current source.
while :; do
    if [[ -s $work/project && -z $recipes ]]; then
        game="$(<"$work/project")"
        if ((pipeline)) && [[ -f $game/pipeline.json ]]; then
            "$dir/pen" assets --watch --project "$game" >&2 &
            recipes=$!
        fi
    fi
    if [[ -n $tools ]] && ! kill -0 "$tools" 2>/dev/null; then
        wait "$tools" || echo "developer tools compiler stopped" >&2
        tools=""
    fi
    if [[ -s $work/project && -s $work/build && ( -z $tools || -s $work/tools ) ]]; then break; fi
    if ! kill -0 "$watcher" 2>/dev/null; then
        wait "$watcher" || true
        watcher=""
        exit 1
    fi
    sleep 0.05
done
if [[ $player == web ]]; then
    "$dir/pen" --web-host "$game" "$work" "${args[@]}" &
else
    "$dir/pen" "$player" --game "$game" --dev-session "$work" "${args[@]}" &
fi
playing=$!
status=0
ended=""
wait -n -p ended "$watcher" "$playing" || status=$?
if [[ $ended == "$watcher" ]]; then
    watcher=""
    echo "development compiler stopped" >&2
    exit 1
fi
playing=""
exit "$status"

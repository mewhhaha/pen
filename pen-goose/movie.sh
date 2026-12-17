#!/usr/bin/env bash
# The AOT process supplies the actual viewport, frame rate, RGBA and PCM.
# Only this launcher starts the external codec. Never pass it guest paths.
set -euo pipefail
output=$1
shift
case "$output" in
    *.mp4|*.mkv) video=(libx264 -preset medium -crf 18); audio=aac ;;
    *.webm) video=(libvpx-vp9 -crf 30 -b:v 0 -row-mt 1 -deadline good); audio=libopus ;;
    *) echo "--record expects an .mp4, .mkv or .webm path" >&2; exit 2 ;;
esac
command -v ffmpeg >/dev/null || { echo "recording needs ffmpeg" >&2; exit 1; }
mkdir -p -- "$(dirname -- "$output")"
export PEN_MOVIE_WORK
PEN_MOVIE_WORK=$(mktemp -d /var/tmp/pen-movie-XXXXXXXX)
work=$PEN_MOVIE_WORK
trap 'rm -rf -- "$work"' EXIT
mkfifo "$work/rgba"
encode() {
    local size fps
    read -r size fps || return 1
    ffmpeg -y -loglevel error -f rawvideo -pix_fmt rgba -video_size "$size" -framerate "$fps" -i - \
        -vf 'pad=ceil(iw/2)*2:ceil(ih/2)*2' -c:v "${video[@]}" -pix_fmt yuv420p "$work/video.${output##*.}"
}
# Keep the stream open between the host's per-frame writes. Drain on
# failure so a blocked producer can notice the error and exit.
( encode || { touch "$work/failed"; cat >/dev/null; exit 1; } ) <"$work/rgba" &
codec=$!
exec {feed}>"$work/rgba"
status=0
( exec {feed}>&-; exec "$@" ) || status=$?
exec {feed}>&-
wait "$codec" || { if ((status == 0)); then echo "could not encode recording" >&2; status=1; fi; }
if ((status != 0)); then exit "$status"; fi
result="$work/video.${output##*.}"
if [[ -f $work/audio ]]; then
    if [[ -n ${PEN_RECORD_PCM:-} ]]; then cp -- "$work/audio" "$PEN_RECORD_PCM"; fi
    # Both streams have exactly the requested duration before padding.
    # Stopping at the shorter timestamp can discard the last B-frames.
    ffmpeg -y -loglevel error -i "$result" -f f32le -ar 48000 -ac 2 -i "$work/audio" \
        -c:v copy -c:a "$audio" -b:a 192k "$work/mixed.${output##*.}"
    result="$work/mixed.${output##*.}"
fi
mv -fT -- "$result" "$output"
echo "recorded $output" >&2

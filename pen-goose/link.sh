# The game requests one response at a time from the display, guest or link.
# Keep the independent request pipe open until the session ends.
link_prepare() {
    if [[ ! -x "$dir/pen-socket" ]]; then
        echo 'Build the network device with just pen-goose --http first' >&2
        return 1
    fi
    export PEN_LINK_PIPE="$1/link"
    mkfifo "$PEN_LINK_PIPE"
}
link_start() {
    "$dir/pen-socket" --link <"$PEN_LINK_PIPE" 5>&- 6>&- &
    link_pid=$!
    exec 7>"$PEN_LINK_PIPE"
}
link_stop() {
    exec 7>&-
    if [[ -n ${link_pid:-} ]]; then wait "$link_pid" || true; fi
}

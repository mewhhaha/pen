# The game requests one response at a time from the display, guest or link.
# Keep the independent request pipe open until the session ends.
link_prepare() {
    if [[ ! -x "$dir/pen-socket" ]]; then
        echo 'Build the network device with just pen-goose --http first' >&2
        return 1
    fi
    if ((link)); then
        export PEN_LINK_PIPE="$1/link"
        mkfifo "$PEN_LINK_PIPE"
    fi
    if ((net)); then
        export PEN_NET_PIPE="$1/network"
        mkfifo "$PEN_NET_PIPE"
    fi
}
link_start() {
    if ((link)); then
        "$dir/pen-socket" --link <"$PEN_LINK_PIPE" 5>&- 6>&- 9>&- &
        link_pid=$!
        exec 7>"$PEN_LINK_PIPE"
    fi
    if ((net)); then
        "$dir/pen-socket" --link <"$PEN_NET_PIPE" 5>&- 6>&- 9>&- 7>&- &
        net_pid=$!
        exec 8>"$PEN_NET_PIPE"
    fi
}
link_stop() {
    exec 7>&- 8>&-
    if [[ -n ${net_pid:-} ]]; then wait "$net_pid" || true; fi
    if [[ -n ${link_pid:-} ]]; then wait "$link_pid" || true; fi
}

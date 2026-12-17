# Additional mod VMs have independent memory and no file or environment
# grants. Only one VM at a time replies on the shared host input stream.
mod_fds=()
mod_pids=()
mods_prepare() {
    local i
    export PEN_MOD_PIPES="$1/mods"
    mkdir "$PEN_MOD_PIPES"
    for ((i=1; i<$2; i++)); do mkfifo "$PEN_MOD_PIPES/$i"; done
}
mods_start() {
    local pipe fd
    for pipe in "$PEN_MOD_PIPES"/*; do
        # Keep the read side alive between the Goose host's writes.
        exec {fd}<>"$pipe"
        mod_fds+=("$fd")
        (
            for fd in "${mod_fds[@]}"; do exec {fd}>&-; done
            exec 3<&- 4>&- 5>&- 6>&- 7>&- 8>&- 9>&-
            "$dir/pen-bin" --output-limit 1099511627776 -- --mod-worker || printf '\0\0\0\0'
        ) <"$pipe" &
        mod_pids+=("$!")
    done
}
mods_stop() {
    local fd pid
    for fd in "${mod_fds[@]}"; do exec {fd}>&-; done
    for pid in "${mod_pids[@]}"; do wait "$pid" || true; done
}

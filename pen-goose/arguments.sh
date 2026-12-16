# Included in both launchers. Split value options before dispatch so that
# the device and the Goose program see the same arguments. Preserve the
# rest of a tool command verbatim, including options containing '='.
words=()
literal=0
for word in "$@"; do
    if [[ $word == -- ]]; then literal=1; fi
    if ((!literal)) && [[ $word == --*=* ]]; then
        key=${word%%=*}
        case "$key" in
            --against|--assets|--audio-buffer|--bounces|--broadcast|--bundle-id|--cache|--ceiling|--chars|\
            --compare|--cpu|--data|--deadline|--dev-session|--devtools-listen|--dir|--em|--entry|--filter|\
            --fps|--frame-budget|--frames|--game|--golden|--jobs|--label|--listen|--lufs|\
            --mod|--name|--net|--only|--out|--overlay-shot|--package|--plugin|--port|\
            --project|--range|--record|--record-input|--replay|--run|--runs|--runtime|\
            --rust|--samples|--scale|--scene|--schema|--screenshot|--script|--script-file|\
            --seed|--shader|--shot|--shots|--size|--spectate|--squid|--store|--target|\
            --targets|--text|--threshold|--token|--trace|--vat|--vat-shader|--web-features|\
            --weight|--width|--zip)
                words+=("$key" "${word#*=}")
                continue ;;
        esac
    fi
    words+=("$word")
done
set -- "${words[@]}"
unset words word key literal

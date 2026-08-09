# Requires Zsh 5.9 or newer.

zmodload zsh/parameter

ezf() {
    setopt localoptions nomonitor
    local read0=0 print0=0 query='' field=''

    while (( $# )); do
        case $1 in
            -h|--help)
                printf '%s\n' \
                    'usage: COMMAND | ezf [OPTIONS]' \
                    '' \
                    '  -q, --query TEXT   start with TEXT as the filter' \
                    '  -f, --field RANGE  return a zero-based field (1, 1-6, or 1-)' \
                    '  -z, --read0        read NUL-delimited candidates' \
                    '  -Z, --print0       print NUL-delimited selections'
                return
                ;;
            -z|--read0) read0=1 ;;
            -Z|--print0) print0=1 ;;
            -q|--query)
                if (( $# < 2 )); then
                    printf 'ezf: %s: option requires an argument\n' "$1" >&2
                    return 2
                fi
                query=$2
                shift
                ;;
            -f|--field)
                if (( $# < 2 )); then
                    printf 'ezf: %s: option requires an argument\n' "$1" >&2
                    return 2
                fi
                field=$2
                shift
                ;;
            *)
                printf 'ezf: %s: unknown option\n' "$1" >&2
                return 2
                ;;
        esac
        shift
    done

    local candidate_dir=$(mktemp -d /tmp/ezf-candidates.XXXXXXXX)
    local candidates=$candidate_dir/input
    mkfifo "$candidates"
    cat >"$candidates" &
    local writer=$!

    local separator=line
    (( read0 )) && separator=nul
    local output=$(__ezf-call generic "$candidates" "$field" "$query" "$separator")
    kill "$writer" 2>/dev/null || true
    wait "$writer" 2>/dev/null || true
    rm -r -- "$candidate_dir"
    [[ -n $output ]] || return 1

    local -a selections=("${(@0)output[1,-2]}")
    if (( print0 )); then
        printf '%s\0' "${selections[@]}"
    else
        printf '%s\n' "${selections[@]}"
    fi
}

__ezf-call() {
    local exchange=$(mktemp -d /tmp/ezf.XXXXXXXX)
    printf '%s\0' "$@" >"$exchange/request"

    emacsclient -nw -u -e \
        "(ezf-client \"$exchange/request\" \"$exchange/result\")" <&2 >&2
    local exit_status=1
    if [[ -s $exchange/result ]]; then
        cat "$exchange/result"
        exit_status=0
    fi
    rm -r -- "$exchange"
    return $exit_status
}

ezf_widget() {
    emulate -L zsh
    local output
    output=$(__ezf-call "$@") || return
    local -a response=("${(@0)output[1,-2]}")
    (( $#response )) || return 1

    case $response[1] in
        string) printf '%s\n' "$response[2]" ;;
        list) (( $#response > 1 )) && printf '%s\n' "${response[@]:1}" ;;
        action) printf '%s\n' "$response[3]" ;;
    esac
}

__ezf-capture-compadd() {
    local -a matches
    builtin compadd -O matches "$@"
    __ezf_completion_matches+=("${matches[@]}")
}

__ezf-capture-completion() {
    emulate -L zsh
    typeset -ga __ezf_completion_matches=()
    local had_compadd=${+functions[compadd]}
    local saved_compadd=${functions[compadd]-}
    {
        functions[compadd]='__ezf-capture-compadd "$@"'
        _main_complete
    } always {
        if (( had_compadd )); then
            functions[compadd]=$saved_compadd
        else
            unfunction compadd
        fi
    }
}

__ezf-action() {
    emulate -L zsh
    local action=$1 value=$2 start=$3 end=$4 suffix=' '
    local before=${BUFFER[1,start]} after=${BUFFER[end+1,-1]}

    case $action in
        insert)
            local quoted=${(q)value}
            [[ $after == [[:space:]]* ]] && suffix=
            BUFFER="${before}${quoted}${suffix}${after}"
            CURSOR=$((start + ${#quoted} + ${#suffix}))
            ;;
        replace)
            BUFFER=$value
            CURSOR=${#BUFFER}
            ;;
        execute)
            BUFFER=$value
            CURSOR=${#BUFFER}
            zle accept-line
            return
            ;;
        cd)
            builtin cd -- "$value" || return
            BUFFER="${before}${after}"
            CURSOR=$start
            zle reset-prompt
            ;;
    esac
    zle redisplay
}

__ezf-token-context() {
    emulate -L zsh
    local marker=$'\x1e\x1f' decoded_marker marked
    local token prefix suffix raw decoded decodable quote character
    local start end index escaped ansi_candidate trailing_backslashes=0
    local -a tokens
    decoded_marker=$marker

    # A marker inserted immediately after an escaping backslash would change
    # how the first character of RBUFFER is tokenized.  End the marker with a
    # replacement backslash in that case; removing the marker then reconstructs
    # the original token exactly.
    for (( index = ${#LBUFFER}; index > 0; --index )); do
        [[ $LBUFFER[index] == \\ ]] || break
        (( ++trailing_backslashes ))
    done
    if (( trailing_backslashes % 2 && ${#RBUFFER} )); then
        marker=$'\x1e\\'
        decoded_marker=$'\x1e'
    fi
    marked="${LBUFFER}${marker}${RBUFFER}"
    tokens=("${(z)marked}")

    reply=("$CURSOR" "$CURSOR" '')
    for token in "${tokens[@]}"; do
        if [[ $token == *"$marker"* ]]; then
            prefix=${token%%"$marker"*}
            suffix=${token#*"$marker"}
            raw="${prefix}${suffix}"
            start=$((CURSOR - ${#prefix}))
            end=$((start + ${#raw}))

            # Decode the token while the cursor marker is still present.  This
            # preserves the distinction between the completion prefix and the
            # suffix which must be replaced.  Add a missing closing quote only
            # for decoding so partially typed single- and double-quoted words
            # still produce a useful query.
            quote=
            escaped=0
            ansi_candidate=0
            for (( index = 1; index <= ${#token}; ++index )); do
                character=$token[index]
                if (( escaped )); then
                    escaped=0
                    ansi_candidate=0
                elif [[ $quote == single ]]; then
                    [[ $character == "'" ]] && quote=
                elif [[ $quote == ansi ]]; then
                    if [[ $character == "'" ]]; then
                        quote=
                    elif [[ $character == \\ ]]; then
                        escaped=1
                    fi
                elif [[ $quote == double ]]; then
                    if [[ $character == '"' ]]; then
                        quote=
                    elif [[ $character == \\ ]]; then
                        escaped=1
                    fi
                else
                    if [[ $character == \\ ]]; then
                        escaped=1
                        ansi_candidate=0
                    elif [[ $character == "'" ]]; then
                        if (( ansi_candidate )); then
                            quote=ansi
                        else
                            quote=single
                        fi
                        ansi_candidate=0
                    elif [[ $character == '"' ]]; then
                        quote=double
                        ansi_candidate=0
                    elif [[ $character == '$' ]]; then
                        ansi_candidate=1
                    else
                        ansi_candidate=0
                    fi
                fi
            done
            decodable=$token
            case $quote in
                single|ansi) decodable+="'" ;;
                double) decodable+='"' ;;
            esac
            decoded=${(Q)decodable}
            reply=("$start" "$end" "${decoded%%"$decoded_marker"*}")
            return
        fi
    done
}

ezf-dispatch-widget() {
    emulate -L zsh
    local narrow=${1-} history_file=${2-}
    local -a reply
    __ezf-token-context
    local start=$reply[1] end=$reply[2] query=$reply[3]
    [[ $narrow == h ]] && query=$BUFFER

    local -a completions
    if [[ -z $narrow ]]; then
        zle ezf-native-complete
        completions=("${__ezf_completion_matches[@]}")
    fi

    local output=$(__ezf-call dispatch zsh "$PWD" "$BUFFER" "$CURSOR" \
        "$query" "$narrow" "$history_file" "${completions[@]}")
    if [[ -z $output ]]; then
        zle redisplay
        return
    fi
    local -a response=("${(@0)output[1,-2]}")
    __ezf-action "$response[2]" "$response[3]" "$start" "$end"
}

ezf-file-widget() {
    ezf-dispatch-widget f
}

ezf-history-widget() {
    local history_file=$(mktemp /tmp/ezf-history.XXXXXXXX)
    __ezf-write-history "$history_file"
    ezf-dispatch-widget h "$history_file"
    rm "$history_file"
}

__ezf-write-history() {
    local file=$1 marker=$'\x1e' separator=$'\x1f'
    local -a events=(${(Onk)history})
    local -A datetimes
    local line event

    : >"$file"
    (( $#events )) || return
    while IFS= read -r line; do
        event=${${line%%$marker*}//[[:space:]]/}
        line=${line#*$marker}
        datetimes[$event]=${line%%$separator*}
    done < <(fc -l -r -t "$marker%Y-%m-%d %H:%M:%S$separator" \
        "$events[-1]" "$events[1]")

    for event in $events; do
        printf '%s\t%s\0' "$datetimes[$event]" "$history[$event]"
    done >"$file"
}

ezf-cd-widget() {
    ezf-dispatch-widget d
}

if [[ -o interactive ]]; then
    autoload -Uz _main_complete
    zle -C ezf-native-complete complete-word __ezf-capture-completion
    zle -N ezf-file-widget
    zle -N ezf-history-widget
    zle -N ezf-cd-widget
    zle -N ezf-dispatch-widget
fi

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
                query=$2
                shift
                ;;
            -f|--field)
                field=$2
                shift
                ;;
            *)
                printf 'ezf: unknown option: %s\n' "$1" >&2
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
    local selection
    IFS= read -r -d '' selection < <(__ezf-call "$@") || return
    printf '%s\n' "$selection"
}

__ezf-capture-compadd() {
    local -a matches
    builtin compadd -O matches "$@"
    __ezf_completion_matches+=("${matches[@]}")
}

__ezf-capture-completion() {
    typeset -ga __ezf_completion_matches=()
    functions[compadd]='__ezf-capture-compadd "$@"'
    _main_complete || true
    unfunction compadd
    : >"$__ezf_completion_file"
    (( ${#__ezf_completion_matches} )) &&
        printf '%s\0' "${(u)__ezf_completion_matches[@]}" \
            >"$__ezf_completion_file"
}

ezf-dispatch-widget() {
    local query=${LBUFFER##*[[:space:]]}
    local start=$((${#LBUFFER} - ${#query}))
    query=${query#\"}
    query=${query#\'}

    local completion_file=$(mktemp /tmp/ezf-completions.XXXXXXXX)
    typeset -g __ezf_completion_file=$completion_file
    zle ezf-native-complete

    local output=$(__ezf-call dispatch zsh "$PWD" "$BUFFER" "$CURSOR" \
        "$query" "$completion_file")
    rm -f -- "$completion_file"
    [[ -n $output ]] || return
    local -a response=("${(@0)output[1,-2]}")
    (( $#response == 2 )) || return

    case $response[1] in
        insert)
            local suffix=' '
            [[ $RBUFFER == [[:space:]]* ]] && suffix=
            LBUFFER="${LBUFFER[1,start]}${(q)response[2]}${suffix}"
            ;;
        replace)
            BUFFER=$response[2]
            CURSOR=${#BUFFER}
            ;;
        execute)
            BUFFER=$response[2]
            CURSOR=${#BUFFER}
            zle accept-line
            return
            ;;
        cd)
            builtin cd -- "$response[2]" || return
            LBUFFER=${LBUFFER[1,start]}
            zle reset-prompt
            ;;
    esac
    zle redisplay
}

ezf-file-widget() {
    local query=${LBUFFER##*[[:space:]]}
    local start=$((${#LBUFFER} - ${#query}))
    query=${query#\"}
    query=${query#\'}

    local selection
    if IFS= read -r -d '' selection < <(__ezf-call file "$PWD" "$query"); then
        local suffix=' '
        [[ $RBUFFER == [[:space:]]* ]] && suffix=
        LBUFFER="${LBUFFER[1,start]}${(q)selection}${suffix}"
    fi
    zle redisplay
}

ezf-history-widget() {
    local history_file=$(mktemp /tmp/ezf-history.XXXXXXXX)
    __ezf-write-history "$history_file"

    local selection
    if IFS= read -r -d '' selection \
            < <(__ezf-call history "$history_file" "$BUFFER"); then
        BUFFER=$selection
        CURSOR=${#BUFFER}
    fi
    rm -f -- "$history_file"
    zle redisplay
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
    local query=${LBUFFER##*[[:space:]]}
    local start=$((${#LBUFFER} - ${#query}))
    query=${query#\"}
    query=${query#\'}

    local selection
    if IFS= read -r -d '' selection \
            < <(__ezf-call directory "$PWD" "$query"); then
        builtin cd -- "$selection" || return
        LBUFFER=${LBUFFER[1,start]}
        zle reset-prompt
    fi
}

if [[ -o interactive ]]; then
    autoload -Uz _main_complete
    zle -C ezf-native-complete complete-word __ezf-capture-completion
    zle -N ezf-file-widget
    zle -N ezf-history-widget
    zle -N ezf-cd-widget
    zle -N ezf-dispatch-widget
    bindkey -M emacs '^T' ezf-file-widget
    bindkey -M emacs '^R' ezf-history-widget
    bindkey -M emacs '^[c' ezf-cd-widget
    bindkey -M emacs '^[x' ezf-dispatch-widget
    bindkey -M viins '^T' ezf-file-widget
    bindkey -M viins '^R' ezf-history-widget
    bindkey -M viins '^[c' ezf-cd-widget
    bindkey -M viins '^[x' ezf-dispatch-widget
fi

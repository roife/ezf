# shellcheck shell=bash
# Requires Bash 5.0 or newer.

# Select piped candidates with Emacs completion.
ezf() {
    local read0=0 print0=0 query='' field=''
    local candidates candidate_dir writer shell_options
    local -a selections

    while (($#)); do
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

    candidate_dir=$(mktemp -d /tmp/ezf-candidates.XXXXXXXX)
    candidates=$candidate_dir/input
    mkfifo "$candidates"
    shell_options=$-
    set +m
    cat >"$candidates" &
    writer=$!
    [[ $shell_options == *m* ]] && set -m

    local separator=line
    ((read0)) && separator=nul
    readarray -d '' -t selections \
        < <(__ezf_call generic "$candidates" "$field" "$query" "$separator")
    kill "$writer" 2>/dev/null || :
    wait "$writer" 2>/dev/null || :
    rm -r -- "$candidate_dir"
    ((${#selections[@]})) || return 1

    if ((print0)); then
        printf '%s\0' "${selections[@]}"
    else
        printf '%s\n' "${selections[@]}"
    fi
}

__ezf_call() {
    local exchange status=1
    exchange=$(mktemp -d /tmp/ezf.XXXXXXXX)
    printf '%s\0' "$@" >"$exchange/request"

    emacsclient -nw -u -e \
        "(ezf-client \"$exchange/request\" \"$exchange/result\")" <&2 >&2
    if [[ -s $exchange/result ]]; then
        cat "$exchange/result"
        status=0
    fi
    rm -r -- "$exchange"
    return "$status"
}

__ezf_select_one() {
    local -n target=$1
    shift
    IFS= read -r -d '' target < <(__ezf_call "$@")
}

ezf_widget() {
    local selection
    __ezf_select_one selection "$@" || return
    printf '%s\n' "$selection"
}

__ezf_completions() {
    local line=$1 point=$2 query=$3
    local prefix command previous spec function action candidate
    local COMP_LINE=$line COMP_POINT=$point COMP_TYPE=9 COMP_KEY=9
    local COMP_CWORD
    local -a COMP_WORDS COMPREPLY completions

    prefix=${line:0:point}
    read -r -a COMP_WORDS <<<"$prefix"
    [[ $prefix == *[[:space:]] ]] && COMP_WORDS+=("")
    ((${#COMP_WORDS[@]})) || COMP_WORDS=("")
    COMP_CWORD=$((${#COMP_WORDS[@]} - 1))
    command=${COMP_WORDS[0]-}
    previous=${COMP_WORDS[COMP_CWORD-1]-}

    if ((COMP_CWORD == 0)); then
        mapfile -t completions < <(compgen -A command -- "$query")
    else
        spec=$(complete -p -- "$command" 2>/dev/null)
        if [[ -z $spec ]] && declare -F _completion_loader >/dev/null; then
            _completion_loader "$command" >/dev/null 2>&1
            spec=$(complete -p -- "$command" 2>/dev/null)
        fi
        if [[ $spec =~ -F[[:space:]]+([^[:space:]]+) ]]; then
            function=${BASH_REMATCH[1]}
            "$function" "$command" "$query" "$previous" >/dev/null 2>&1
            completions=("${COMPREPLY[@]}")
        elif [[ $spec =~ -A[[:space:]]+([^[:space:]]+) ]]; then
            action=${BASH_REMATCH[1]}
            mapfile -t completions < <(compgen -A "$action" -- "$query")
        else
            mapfile -t completions < <(compgen -f -- "$query")
        fi
    fi

    for candidate in "${completions[@]}"; do
        [[ -n $candidate ]] && printf '%s\0' "$candidate"
    done
}

__ezf_action() {
    local action=$1 value=$2 start=$3 quoted suffix=' '

    case $action in
        insert)
            printf -v quoted '%q' "$value"
            [[ ${READLINE_LINE:READLINE_POINT:1} == [[:space:]] ]] && suffix=
            READLINE_LINE="${READLINE_LINE:0:start}${quoted}${suffix}"\
"${READLINE_LINE:READLINE_POINT}"
            READLINE_POINT=$((start + ${#quoted} + ${#suffix}))
            ;;
        replace)
            READLINE_LINE=$value
            READLINE_POINT=${#READLINE_LINE}
            ;;
        execute)
            READLINE_LINE=
            READLINE_POINT=0
            builtin history -s "$value"
            builtin eval "$value"
            ;;
        cd)
            builtin cd -- "$value" || return
            READLINE_LINE="${READLINE_LINE:0:start}${READLINE_LINE:READLINE_POINT}"
            READLINE_POINT=$start
            ;;
    esac
}

ezf_dispatch_widget() {
    local before query start
    local -a completions response
    before=${READLINE_LINE:0:READLINE_POINT}
    query=${before##*[[:space:]]}
    start=$((READLINE_POINT - ${#query}))
    query=${query#\"}
    query=${query#\'}

    readarray -d '' -t completions \
        < <(__ezf_completions "$READLINE_LINE" "$READLINE_POINT" "$query")

    readarray -d '' -t response \
        < <(__ezf_call dispatch bash "$PWD" "$READLINE_LINE" \
            "$READLINE_POINT" "$query" "${completions[@]}")
    ((${#response[@]})) || return
    __ezf_action "${response[0]}" "${response[1]}" "$start"
}

ezf_file_widget() {
    local before query start selection
    before=${READLINE_LINE:0:READLINE_POINT}
    query=${before##*[[:space:]]}
    start=$((READLINE_POINT - ${#query}))
    query=${query#\"}
    query=${query#\'}

    if __ezf_select_one selection file "$PWD" "$query"; then
        __ezf_action insert "$selection" "$start"
    fi
}

ezf_history_widget() {
    local history_file selection
    history_file=$(mktemp /tmp/ezf-history.XXXXXXXX)
    __ezf_write_history "$history_file"

    if __ezf_select_one selection history "$history_file" "$READLINE_LINE"; then
        __ezf_action replace "$selection" 0
    fi
    rm -f -- "$history_file"
}

__ezf_write_history() {
    local file=$1 marker=$'\x1e' separator=$'\x1f'
    local line payload datetime= command= i
    local -a records=()

    while IFS= read -r line; do
        if [[ $line =~ ^[[:space:]]*[0-9]+[[:space:]*][[:space:]](.*)$ ]]; then
            [[ -n $command ]] && records+=("$datetime"$'\t'"$command")
            payload=${BASH_REMATCH[1]}
            if [[ $payload == "$marker"* ]]; then
                payload=${payload#"$marker"}
                datetime=${payload%%"$separator"*}
                command=${payload#*"$separator"}
            else
                datetime=
                command=${payload:2}
            fi
        else
            command+=$'\n'"$line"
        fi
    done < <(HISTTIMEFORMAT=$marker'%Y-%m-%d %H:%M:%S'$separator
             builtin history)
    [[ -n $command ]] && records+=("$datetime"$'\t'"$command")

    for ((i=${#records[@]} - 1; i >= 0; i--)); do
        printf '%s\0' "${records[i]}"
    done >"$file"
}

ezf_cd_widget() {
    local before query start selection
    before=${READLINE_LINE:0:READLINE_POINT}
    query=${before##*[[:space:]]}
    start=$((READLINE_POINT - ${#query}))
    query=${query#\"}
    query=${query#\'}

    if __ezf_select_one selection directory "$PWD" "$query"; then
        __ezf_action cd "$selection" "$start"
    fi
}

if [[ $- == *i* ]]; then
    bind -x '"\C-t":ezf_file_widget'
    bind -x '"\C-r":ezf_history_widget'
    bind -x '"\ec":ezf_cd_widget'
    bind -x '"\ex":ezf_dispatch_widget'
fi

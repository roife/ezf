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

__ezf_write_completions() {
    local file=$1 line=$2 point=$3 query=$4
    local prefix command previous spec function action candidate
    local COMP_LINE=$line COMP_POINT=$point COMP_TYPE=9 COMP_KEY=9
    local COMP_CWORD
    local -a COMP_WORDS COMPREPLY completions
    local -A seen=()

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

    : >"$file"
    for candidate in "${completions[@]}"; do
        if [[ -n $candidate && -z ${seen[$candidate]+x} ]]; then
            printf '%s\0' "$candidate" >>"$file"
            seen[$candidate]=1
        fi
    done
}

ezf_dispatch_widget() {
    local before query start action value quoted replacement completion_file
    local -a response
    before=${READLINE_LINE:0:READLINE_POINT}
    query=${before##*[[:space:]]}
    start=$((READLINE_POINT - ${#query}))
    query=${query#\"}
    query=${query#\'}

    completion_file=$(mktemp /tmp/ezf-completions.XXXXXXXX)
    __ezf_write_completions \
        "$completion_file" "$READLINE_LINE" "$READLINE_POINT" "$query"

    readarray -d '' -t response \
        < <(__ezf_call dispatch bash "$PWD" "$READLINE_LINE" \
            "$READLINE_POINT" "$query" "$completion_file")
    rm -f -- "$completion_file"
    ((${#response[@]} == 2)) || return
    action=${response[0]}
    value=${response[1]}

    case $action in
        insert)
            printf -v quoted '%q' "$value"
            if [[ ${READLINE_LINE:READLINE_POINT:1} == [[:space:]] ]]; then
                replacement=$quoted
            else
                replacement="$quoted "
            fi
            READLINE_LINE="${READLINE_LINE:0:start}${replacement}${READLINE_LINE:READLINE_POINT}"
            READLINE_POINT=$((start + ${#replacement}))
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

ezf_file_widget() {
    local before query start selection quoted replacement
    before=${READLINE_LINE:0:READLINE_POINT}
    query=${before##*[[:space:]]}
    start=$((READLINE_POINT - ${#query}))
    query=${query#\"}
    query=${query#\'}

    if __ezf_select_one selection file "$PWD" "$query"; then
        printf -v quoted '%q' "$selection"
        if [[ ${READLINE_LINE:READLINE_POINT:1} == [[:space:]] ]]; then
            replacement=$quoted
        else
            replacement="$quoted "
        fi
        READLINE_LINE="${READLINE_LINE:0:start}${replacement}${READLINE_LINE:READLINE_POINT}"
        READLINE_POINT=$((start + ${#replacement}))
    fi
}

ezf_history_widget() {
    local history_file selection
    history_file=$(mktemp /tmp/ezf-history.XXXXXXXX)
    __ezf_write_history "$history_file"

    if __ezf_select_one selection history "$history_file" "$READLINE_LINE"; then
        READLINE_LINE=$selection
        READLINE_POINT=${#READLINE_LINE}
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
        builtin cd -- "$selection" || return
        READLINE_LINE="${READLINE_LINE:0:start}${READLINE_LINE:READLINE_POINT}"
        READLINE_POINT=$start
    fi
}

if [[ $- == *i* ]]; then
    bind -x '"\C-t":ezf_file_widget'
    bind -x '"\C-r":ezf_history_widget'
    bind -x '"\ec":ezf_cd_widget'
    bind -x '"\ex":ezf_dispatch_widget'
fi

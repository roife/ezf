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
                if (($# < 2)); then
                    printf 'ezf: option requires an argument: %s\n' "$1" >&2
                    return 2
                fi
                query=$2
                shift
                ;;
            -f|--field)
                if (($# < 2)); then
                    printf 'ezf: option requires an argument: %s\n' "$1" >&2
                    return 2
                fi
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

ezf_widget() {
    local -a response
    readarray -d '' -t response < <(__ezf_call "$@")
    ((${#response[@]})) || return 1

    case ${response[0]} in
        string) printf '%s\n' "${response[1]}" ;;
        list) ((${#response[@]} > 1)) && printf '%s\n' "${response[@]:1}" ;;
        action) printf '%s\n' "${response[2]}" ;;
    esac
}

# These helpers intentionally use Bash's dynamic local scope.  Their parser
# never evaluates user input; it only records decoded words and raw offsets.
__ezf_start_word() {
    if ((!active)); then
        active=1 start=$i value= prefix=
    fi
}

__ezf_record_word() {
    ((active)) || return
    local index=${#__EZF_WORDS[@]}
    __EZF_WORDS+=("$value")
    __EZF_WORD_RAWS+=("${line:start:i-start}")
    __EZF_WORD_STARTS+=("$start")
    __EZF_WORD_SEGMENTS+=("$segment")
    if ((point >= start && point <= i)); then
        __EZF_CURRENT_WORD=$index
        __EZF_CURRENT_SEGMENT=$segment
        __EZF_TOKEN_QUERY=$prefix
        __EZF_TOKEN_RAW_QUERY=${line:start:point-start}
        __EZF_TOKEN_START=$start
        __EZF_TOKEN_END=$i
    fi
    active=0 value= prefix=
}

__ezf_parse_line() {
    local line=$1 point=$2 length=${#1} i=0 state=normal ch= next=
    local active=0 start=0 value= prefix=
    local segment=0 point_segment=0 operator_length
    local -ga __EZF_WORDS=() __EZF_WORD_STARTS=()
    local -ga __EZF_WORD_RAWS=() __EZF_WORD_SEGMENTS=()
    local -g __EZF_TOKEN_QUERY= __EZF_TOKEN_RAW_QUERY=
    local -g __EZF_TOKEN_START=$point
    local -g __EZF_TOKEN_END=$point __EZF_CURRENT_SEGMENT=0
    local -gi __EZF_CURRENT_WORD=-1

    while ((i < length)); do
        ((active && i == point)) && prefix=$value
        ch=${line:i:1}
        case $state:$ch in
            normal:$'\n')
                __ezf_record_word
                ((i++, segment++))
                ((i <= point)) && point_segment=$segment
                ;;
            normal:[$' \t\r']) __ezf_record_word; ((i++)) ;;
            normal:"'"|normal:\")
                __ezf_start_word
                [[ $ch == "'" ]] && state=single || state=double
                ((i++))
                ;;
            normal:\\)
                __ezf_start_word
                if ((i + 1 < length)); then
                    ((point == i + 1)) && prefix=$value\\
                    next=${line:i+1:1}
                    [[ $next != $'\n' ]] && value+=$next
                    ((i += 2))
                else
                    value+=\\; ((i++))
                fi
                ;;
            normal:\;|normal:\||normal:\&|normal:\(|normal:\))
                __ezf_record_word
                operator_length=1 next=${line:i+1:1}
                [[ $ch$next == '&&' || $ch$next == '||' ||
                   $ch$next == ';;' || $ch$next == '|&' ]] && operator_length=2
                ((i += operator_length, segment++))
                ((i <= point)) && point_segment=$segment
                ;;
            normal:\<|normal:\>)
                __ezf_record_word
                ((i++))
                [[ ${line:i:1} == "$ch" || ${line:i:1} == '&' ||
                   ${line:i:1} == '|' ]] && ((i++))
                ;;
            normal:*) __ezf_start_word; value+=$ch; ((i++)) ;;
            single:"'") state=normal; ((i++)) ;;
            single:*) value+=$ch; ((i++)) ;;
            double:\") state=normal; ((i++)) ;;
            double:\\)
                if ((i + 1 < length)); then
                    ((point == i + 1)) && prefix=$value\\
                    next=${line:i+1:1}
                    case $next in
                        '$'|'`'|\"|\\) value+=$next ;;
                        $'\n') ;;
                        *) value+=\\"$next" ;;
                    esac
                    ((i += 2))
                else
                    value+=\\; ((i++))
                fi
                ;;
            double:*) value+=$ch; ((i++)) ;;
        esac
    done
    ((active && i == point)) && prefix=$value
    __ezf_record_word
    ((__EZF_CURRENT_WORD < 0)) && __EZF_CURRENT_SEGMENT=$point_segment
}

__ezf_file_completions() {
    local query=$1 kind=$2 directory display_prefix base candidate name
    local -a matches

    if [[ $query == */* ]]; then
        display_prefix=${query%/*}/
        base=${query##*/}
        directory=${display_prefix%/}
        [[ -n $directory ]] || directory=/
    else
        display_prefix=
        base=$query
        directory=.
    fi

    shopt -s nullglob
    matches=("$directory"/"$base"*)
    for candidate in "${matches[@]}"; do
        [[ $kind != directory || -d $candidate ]] || continue
        name=${candidate##*/}
        candidate=$display_prefix$name
        [[ -d $directory/$name ]] && candidate+=/
        printf '%s\0' "$candidate"
    done
}

__ezf_word_completions() {
    local wordlist=$1 query=$2 candidate
    local marker="__EZF_WORD_${BASHPID}_${RANDOM}_${RANDOM}__" output

    # compgen normally separates matches with LF, which is ambiguous when one
    # quoted -W candidate itself contains LF.  A per-call suffix recovers the
    # actual candidate boundaries before converting them to the NUL protocol.
    output=$(compgen -W "$wordlist" -S "$marker" -- "$query" || :; printf .)
    output=${output%.}
    while [[ $output == *"$marker"$'\n'* ]]; do
        candidate=${output%%"$marker"$'\n'*}
        printf '%s\0' "$candidate"
        output=${output#*"$marker"$'\n'}
    done
}

__ezf_function_completions() {
    local function=$1 command=$2 query=$3 previous=$4
    local no_space=$5 mode completion_option candidate

    compopt() {
        while (($#)); do
            case $1 in
                -o|+o)
                    mode=$1
                    shift
                    completion_option=$1
                    if [[ $completion_option == nospace ]]; then
                        [[ $mode == -o ]] && no_space=1 || no_space=0
                    fi
                    ;;
            esac
            shift
        done
    }
    "$function" "$command" "$query" "$previous" >/dev/null 2>&1 || :
    printf '%s\0' "$no_space"
    for candidate in "${COMPREPLY[@]}"; do
        [[ -n $candidate ]] && printf '%s\0' "$candidate"
    done
}

__ezf_completions() {
    local line=$1 point=$2 query=$3
    local command previous spec function= action= wordlist= glob= prefix= suffix=
    local candidate option i j source command_position=0
    local current=-1 no_space=0 raw_query=
    local COMP_LINE=$line COMP_POINT=$point COMP_TYPE=9 COMP_KEY=9
    local COMP_CWORD
    local -a COMP_WORDS=() COMPREPLY=() completions=() spec_words=()
    local -a source_indices=()

    __ezf_parse_line "$line" "$point"
    for ((j=0; j<${#__EZF_WORDS[@]}; j++)); do
        [[ ${__EZF_WORD_SEGMENTS[j]} == "$__EZF_CURRENT_SEGMENT" ]] || continue
        ((${__EZF_WORD_STARTS[j]} <= point)) || continue
        source_indices+=("$j")
    done

    # Bash omits leading assignment words from COMP_WORDS and looks up the
    # completion specification using the first real command word.
    while ((command_position < ${#source_indices[@]})); do
        source=${source_indices[command_position]}
        [[ ${__EZF_WORDS[source]} =~ ^[a-zA-Z_][a-zA-Z0-9_]*(\[[^]]*\])?\+?= ]] || break
        ((command_position++))
    done
    if ((command_position < ${#source_indices[@]})); then
        command=${__EZF_WORDS[${source_indices[command_position]}]}
    else
        command=
    fi
    for ((j=command_position; j<${#source_indices[@]}; j++)); do
        source=${source_indices[j]}
        COMP_WORDS+=("${__EZF_WORD_RAWS[source]}")
        if ((source == __EZF_CURRENT_WORD)); then
            current=$((${#COMP_WORDS[@]} - 1))
            COMP_WORDS[current]=$__EZF_TOKEN_RAW_QUERY
            raw_query=$__EZF_TOKEN_RAW_QUERY
        fi
    done
    if ((current < 0)); then
        COMP_WORDS+=("")
        current=$((${#COMP_WORDS[@]} - 1))
    fi
    COMP_CWORD=$current
    previous=${COMP_WORDS[COMP_CWORD-1]-}

    if ((COMP_CWORD == 0)); then
        mapfile -t completions < <(compgen -A command -- "$query")
    else
        spec=$(complete -p -- "$command" 2>/dev/null)
        if [[ -z $spec ]] && declare -F _completion_loader >/dev/null; then
            _completion_loader "$command" >/dev/null 2>&1
            spec=$(complete -p -- "$command" 2>/dev/null)
        fi

        if [[ -n $spec ]]; then
            # `complete -p` emits shell-quoted data.  Reparse that builtin's
            # output into an array, then inspect the options without executing
            # the registered completion command.
            eval "spec_words=($spec)"
            for ((i=1; i<${#spec_words[@]}-1; i++)); do
                option=${spec_words[i]}
                case $option in
                    -F) function=${spec_words[++i]} ;;
                    -A) action=${spec_words[++i]} ;;
                    -W) wordlist=${spec_words[++i]} ;;
                    -G) glob=${spec_words[++i]} ;;
                    -P) prefix=${spec_words[++i]} ;;
                    -S) suffix=${spec_words[++i]} ;;
                    -o)
                        [[ ${spec_words[++i]} == nospace ]] && no_space=1
                        ;;
                esac
            done
        fi

        if [[ -n $function ]]; then
            readarray -d '' -t completions \
                < <(__ezf_function_completions \
                    "$function" "$command" "$raw_query" "$previous" "$no_space")
            no_space=${completions[0]}
            completions=("${completions[@]:1}")
        elif [[ -n $wordlist ]]; then
            readarray -d '' -t completions \
                < <(__ezf_word_completions "$wordlist" "$query")
        elif [[ $action == file || $action == directory ]]; then
            while IFS= read -r -d '' candidate; do
                completions+=("$candidate")
            done < <(__ezf_file_completions "$query" "$action")
        elif [[ -n $action ]]; then
            mapfile -t completions < <(compgen -A "$action" -- "$query")
        elif [[ -n $glob ]]; then
            shopt -s nullglob
            completions=($glob)
        else
            while IFS= read -r -d '' candidate; do
                completions+=("$candidate")
            done < <(__ezf_file_completions "$query" file)
        fi
    fi

    printf '%s\0' "$no_space"
    for candidate in "${completions[@]}"; do
        [[ -n $candidate ]] && printf '%s\0' "$prefix$candidate$suffix"
    done
}

__ezf_action() {
    local action=$1 value=$2 start=$3 end=$4 no_space=$5
    local quoted suffix=' '

    case $action in
        insert|insert-completion)
            printf -v quoted '%q' "$value"
            [[ ${READLINE_LINE:end:1} == [[:space:]] ||
               ${READLINE_LINE:end:1} == [\;\|\&\(\)\<\>] ||
               $value == */ || $no_space == 1 ]] && suffix=
            READLINE_LINE="${READLINE_LINE:0:start}${quoted}${suffix}"\
"${READLINE_LINE:end}"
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
            if [[ -n ${__EZF_CD_PREPARING-} ]]; then
                printf -v quoted '%q' "$value"
                __EZF_CD_COMMAND="builtin cd -- $quoted; : # $__EZF_CD_MARKER"
                __EZF_CD_PREPARED=1
                READLINE_LINE=$__EZF_CD_COMMAND
                READLINE_POINT=${#READLINE_LINE}
            else
                builtin cd -- "$value" || return
                READLINE_LINE="${READLINE_LINE:0:start}${READLINE_LINE:end}"
                READLINE_POINT=$start
            fi
            ;;
    esac
}

ezf_dispatch_widget() {
    local narrow=${1-} history_file=${2-}
    local query start end completion_nospace=0 selected_nospace=0
    local -a completions response
    __ezf_parse_line "$READLINE_LINE" "$READLINE_POINT"
    query=$__EZF_TOKEN_QUERY
    start=$__EZF_TOKEN_START
    end=$__EZF_TOKEN_END
    [[ $narrow == h ]] && query=$READLINE_LINE

    if [[ -z $narrow ]]; then
        readarray -d '' -t completions \
            < <(__ezf_completions "$READLINE_LINE" "$READLINE_POINT" "$query")
        completion_nospace=${completions[0]}
        completions=("${completions[@]:1}")
    fi

    readarray -d '' -t response \
        < <(__ezf_call dispatch bash "$PWD" "$READLINE_LINE" \
            "$READLINE_POINT" "$query" "$narrow" "$history_file" \
            "${completions[@]}")
    ((${#response[@]})) || return
    if [[ $completion_nospace == 1 &&
          ${response[1]} == insert-completion ]]; then
        selected_nospace=1
    fi
    __ezf_action "${response[1]}" "${response[2]}" "$start" "$end" \
        "$selected_nospace"
}

ezf_file_widget() {
    ezf_dispatch_widget f
}

ezf_history_widget() {
    local history_file=$(mktemp /tmp/ezf-history.XXXXXXXX)
    __ezf_write_history "$history_file"
    ezf_dispatch_widget h "$history_file"
    rm "$history_file"
}

__ezf_write_history() {
    local file=$1 marker="__EZF_HISTORY_${BASHPID}_${RANDOM}__"
    local separator=__EZF_HISTORY_COMMAND__
    local line payload event last_event first_event=0 i capture
    local -A dates=()

    # History's display format is only used for optional dates.  Command
    # boundaries come from one exact `fc -ln` lookup per event, so a
    # continuation line can never masquerade as a numbered history header.
    while IFS= read -r line; do
        if [[ $line =~ ^[[:space:]]*([0-9]+)[*]?[[:space:]]+(.*)$ ]]; then
            event=${BASH_REMATCH[1]}
            ((first_event)) || first_event=$event
            payload=${BASH_REMATCH[2]}
            if [[ $payload == "$marker"*"$separator"* ]]; then
                payload=${payload#"$marker"}
                dates[$event]=${payload%%"$separator"*}
            fi
        fi
    done < <(HISTTIMEFORMAT=$marker'%Y-%m-%d %H:%M:%S'$separator
             builtin history)

    IFS= read -r line < <(HISTTIMEFORMAT= builtin history 1)
    if [[ $line =~ ^[[:space:]]*([0-9]+) ]]; then
        last_event=${BASH_REMATCH[1]}
    else
        last_event=0
    fi
    ((first_event > 0)) || first_event=1
    capture=$(mktemp /tmp/ezf-history-event.XXXXXXXX)

    {
        for ((i=last_event; i>=first_event; i--)); do
            if __ezf_history_event "$i" "$last_event" "$capture"; then
                printf '%s\t%s\0' "${dates[$i]-}" "$REPLY"
            fi
        done
    } >|"$file"
    rm -- "$capture"
}

__ezf_history_event() {
    local event=$1 last_event=$2 capture=$3 relative
    local -g REPLY=

    relative=$((last_event - event + 1))
    builtin fc -ln "-$relative" "-$relative" >|"$capture" 2>/dev/null || return
    printf '\0' >>"$capture"
    IFS= read -r -d '' REPLY <"$capture"
    REPLY=${REPLY%$'\n'}
    REPLY=${REPLY#$'\t'}
    REPLY=${REPLY# }
}

ezf_cd_widget() {
    __EZF_CD_SAVED_LINE=$READLINE_LINE
    __EZF_CD_SAVED_POINT=$READLINE_POINT
    __EZF_CD_PREPARED=0
    __EZF_CD_MARKER="__EZF_CD_${BASHPID}_${RANDOM}_${RANDOM}__"
    __EZF_CD_PREPARING=1 ezf_dispatch_widget d || :

    # Alt-C is a Readline macro.  It accepts this generated command so Bash
    # itself draws a fresh prompt, then invokes __ezf_cd_restore_widget in the
    # new Readline cycle.  A cancelled selection executes a harmless no-op.
    if ((!__EZF_CD_PREPARED)); then
        __EZF_CD_COMMAND=": # $__EZF_CD_MARKER"
        READLINE_LINE=$__EZF_CD_COMMAND
        READLINE_POINT=${#READLINE_LINE}
    fi
}

__ezf_cd_restore_widget() {
    local line history_index history_command
    READLINE_LINE=$__EZF_CD_SAVED_LINE
    READLINE_POINT=$__EZF_CD_SAVED_POINT

    # PROMPT_COMMAND may delete or reorder old events before this second
    # Readline phase.  The accepted command has a unique comment marker, so
    # one linear display scan can remove only that exact single-line command.
    while IFS= read -r line; do
        if [[ $line =~ ^[[:space:]]*([0-9]+)[*]?[[:space:]]+(.*)$ ]]; then
            history_index=${BASH_REMATCH[1]}
            history_command=${BASH_REMATCH[2]}
            if [[ $history_command == "$__EZF_CD_COMMAND" ]]; then
                builtin history -d "$history_index"
                break
            fi
        fi
    done < <(HISTTIMEFORMAT= builtin history)

    unset __EZF_CD_SAVED_LINE __EZF_CD_SAVED_POINT __EZF_CD_COMMAND
    unset __EZF_CD_MARKER
    unset __EZF_CD_PREPARED
}

# Requires Fish 4.0 or newer.

function ezf --description 'Select piped candidates with Emacs completion'
    argparse --stop-nonopt \
        h/help \
        z/read0 \
        Z/print0 \
        q/query= \
        f/field= \
        -- $argv
    or return

    if set -q _flag_help
        printf '%s\n' \
            'usage: COMMAND | ezf [OPTIONS]' \
            '' \
            '  -q, --query TEXT   start with TEXT as the filter' \
            '  -f, --field RANGE  return a zero-based field (1, 1-6, or 1-)' \
            '  -z, --read0        read NUL-delimited candidates' \
            '  -Z, --print0       print NUL-delimited selections'
        return
    end

    if set -q argv[1]
        printf 'ezf: %s: unknown option\n' "$argv[1]" >&2
        return 2
    end

    set -l candidate_dir (mktemp -d /tmp/ezf-candidates.XXXXXXXX)
    set -l candidates $candidate_dir/input
    mkfifo $candidates
    sh -c 'exec cat > "$1"' sh $candidates &
    set -l writer $last_pid
    set -q _flag_field; or set _flag_field ''
    set -q _flag_query; or set _flag_query ''
    set -l separator line
    set -q _flag_read0; and set separator nul

    set -l selections (__ezf-call generic "$candidates" "$_flag_field" \
        "$_flag_query" "$separator" | string split0)
    kill $writer 2>/dev/null
    wait $writer 2>/dev/null
    rm -r -- $candidate_dir
    set -q selections[1]; or return 1

    if set -q _flag_print0
        string join0 -- $selections
    else
        printf '%s\n' $selections
    end
end

function __ezf-call
    set -l exchange (mktemp -d /tmp/ezf.XXXXXXXX)
    string join0 -- $argv >$exchange/request

    emacsclient -nw -u -e \
        "(ezf-client \"$exchange/request\" \"$exchange/result\")" <&2 >&2
    set -l exit_status 1
    if test -s $exchange/result
        cat $exchange/result
        set exit_status 0
    end
    rm -r -- $exchange
    return $exit_status
end

function ezf_widget --description 'Run a registered ezf widget'
    set -l response (__ezf-call $argv | string split0)
    set -q response[1]; or return 1

    switch $response[1]
        case string
            printf '%s\n' "$response[2]"
        case list
            set -q response[2]; and printf '%s\n' $response[2..-1]
        case action
            printf '%s\n' "$response[3]"
    end
end

function __ezf-action
    switch $argv[1]
        case insert
            commandline -rt -- (string escape -n -- "$argv[2]")' '
        case replace
            commandline -- "$argv[2]"
        case execute
            commandline -- "$argv[2]"
            commandline -f execute
            return
        case cd
            cd -- "$argv[2]"; or return
            commandline -rt -- ''
    end
    commandline -f repaint
end

function ezf-dispatch-widget --description 'Select from all ezf sources'
    set -l narrow $argv[1]
    set -l history_file $argv[2]
    set -l line (commandline)
    set -l cursor (commandline -C)
    set -l query (commandline --current-token --tokens-expanded | string collect)
    test "$narrow" = h; and set query "$line"
    set -l completions
    test -z "$narrow"; and set completions \
        (complete -C (string sub --length $cursor "$line"))
    set -l response (__ezf-call dispatch fish "$PWD" "$line" \
        $cursor "$query" "$narrow" "$history_file" $completions | string split0)
    if set -q response[1]
        __ezf-action "$response[2]" "$response[3]"
    else
        commandline -f repaint
    end
end

function ezf-file-widget --description 'Paste a selected path onto the command line'
    ezf-dispatch-widget f
end

function ezf-history-widget --description 'Paste a selected history entry onto the command line'
    set -l history_file (mktemp /tmp/ezf-history.XXXXXXXX)
    set -l time_format (printf '%%Y-%%m-%%d %%H:%%M:%%S\t')
    builtin history --show-time="$time_format" --null >$history_file
    ezf-dispatch-widget h $history_file
    rm $history_file
end

function ezf-cd-widget --description 'Change into a selected directory'
    ezf-dispatch-widget d
end

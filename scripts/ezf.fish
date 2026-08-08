function ezf --description 'Select piped candidates with Emacs completion'
    argparse \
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
    set -l selection (__ezf-call $argv | string split0)
    set -q selection[1]; or return 1
    printf '%s\n' "$selection[1]"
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
    set -l line (commandline)
    set -l cursor (commandline -C)
    set -l query (commandline --current-token --tokens-expanded | string collect)
    set -l prefix (string sub --length $cursor "$line")
    set -l completions (complete -C "$prefix")
    set -l response (__ezf-call dispatch fish "$PWD" "$line" \
        $cursor "$query" $completions | string split0)
    set -q response[1]; and __ezf-action "$response[1]" "$response[2]"
end

function ezf-file-widget --description 'Paste a selected path onto the command line'
    set -l query (commandline --current-token --tokens-expanded | string collect)
    set -l selection (__ezf-call file "$PWD" "$query" | string split0)

    if set -q selection[1]
        __ezf-action insert "$selection[1]"
    end
end

function ezf-history-widget --description 'Paste a selected history entry onto the command line'
    set -l history_file (mktemp /tmp/ezf-history.XXXXXXXX)
    set -l time_format (printf '%%Y-%%m-%%d %%H:%%M:%%S\t')
    builtin history --show-time="$time_format" --null >$history_file
    set -l selection (__ezf-call history "$history_file" (commandline) | string split0)
    rm -f -- $history_file

    if set -q selection[1]
        __ezf-action replace "$selection[1]"
    end
end

function ezf-cd-widget --description 'Change into a selected directory'
    set -l query (commandline --current-token --tokens-expanded | string collect)
    set -l selection (__ezf-call directory "$PWD" "$query" | string split0)

    if set -q selection[1]
        __ezf-action cd "$selection[1]"
    end
end

if status is-interactive
    bind \ct ezf-file-widget
    bind -M insert \ct ezf-file-widget
    bind \cr ezf-history-widget
    bind -M insert \cr ezf-history-widget
    bind \ec ezf-cd-widget
    bind -M insert \ec ezf-cd-widget
    bind \ex ezf-dispatch-widget
    bind -M insert \ex ezf-dispatch-widget
end

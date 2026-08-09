# ezf

Ezf uses the completion UI of a running Emacs server as a terminal fuzzy
finder. It supports selecting piped candidates, files, directories, and shell
history from Fish, Bash, or Zsh.

## Requirements

- Emacs 31 or newer, running as a server
- Consult 2.0 or newer
- Vertico 2.0 or newer, with `vertico-mode` enabled
- `fd` for file and directory widgets
- Fish 4.0+, Bash 5.0+, or Zsh 5.9+

## Setup

Make the checkout and its dependencies available to the Emacs server, then
load ezf during startup:

```elisp
(add-to-list 'load-path (expand-file-name "~/code/ezf"))
(require 'ezf)
(vertico-mode 1)
(server-start)
```

Source the frontend for your shell.

Fish (`~/.config/fish/config.fish`):

```fish
source ~/code/ezf/scripts/ezf.fish
```

Bash (`~/.bashrc`):

```bash
source ~/code/ezf/scripts/ezf.bash
```

Zsh (`~/.zshrc`):

```zsh
source ~/code/ezf/scripts/ezf.zsh
```

## Piped selection

```sh
printf '%s\n' alpha beta gamma | ezf
printf '%s\n' '10 alpha' '20 beta' | ezf --field 1
find . -print0 | ezf --read0 --print0
git branch --all | ezf --query main
```

`--field` uses zero-based fields. It accepts one field (`1`), an inclusive
range (`1-6`), or an open range (`1-`). Multiple selections are printed one per
line by default; `--print0` produces NUL-delimited output. Stdin is streamed
through a FIFO so the minibuffer can open while candidates are still arriving.
Regular candidate files at least 1 MiB are also streamed instead of being loaded
before the minibuffer opens. Customize `ezf-async-threshold` to change the
cutoff.

## Custom sources and widgets

`ezf-define-source` registers a function that selects a candidate.
`ezf-define-widget` combines a source with an optional candidate action that
turns the selected display candidate into the value returned to the shell.
Without a custom action, a source may return one string or a list of strings;
`ezf_widget` prints list values one per line. Interactive shell selectors use
dispatcher sources and structured actions. Multiple widgets can reuse one
source with different actions.

```elisp
(ezf-define-source
 "buffer"
 (lambda (query)
   (consult--read (mapcar #'buffer-name (buffer-list))
                  :prompt "Buffer: " :initial query :require-match t)))

(ezf-define-widget
 "buffer-file" "buffer"
 (lambda (candidate _arguments)
   (buffer-file-name (get-buffer candidate))))
```

Every frontend exposes the same command for invoking a registered widget:

```sh
ezf_widget buffer-file emacs
```

Dispatcher sources appear together in the dispatcher palette (`Alt-X` in the
binding examples below). Source builders receive the current shell context and
return a Consult multi-source plist. The `:ezf-action` field controls how the
selected value is applied by the shell.

```elisp
(ezf-define-dispatch-source
 "example"
 (lambda (context)
   `(:name "Example"
     :narrow ?e
     :category command
     :items (("Show directory" . ,(plist-get context :directory)))
     :ezf-action :insert)))
```

The supported actions are `:insert`, which replaces the current shell token;
`:replace`, which replaces the command line; `:execute`, which runs a command;
and `:cd`, which changes directory. Dispatcher responses encode the action and
value as type-tagged NUL-delimited fields.

Inside a Git worktree, the dispatcher also shows local branches, remote refs,
tags, commits, and changed files. Ref candidates include their hash, commit
date, and subject. Commit candidates stream asynchronously from all refs and
insert their short hash; narrow with `< c`. Changed-file candidates preserve
rename information and insert paths relative to the shell's current directory.
The file, ref, changed-file, and commit backends stream concurrently.

The Shell completions source reuses the active shell's own completion state.
Fish descriptions are shown beside their values, Bash programmable-completion
functions run in the current shell, and Zsh candidates are captured from its
active ZLE completion system. Selecting a completion replaces the current
token using the frontend's native quoting rules.

## Shell widgets

Sourcing a frontend defines the widgets but does not bind any keys. The
following examples install the bindings used in this documentation:

| Binding | Action |
| --- | --- |
| `Ctrl-T` | Select a file or directory and insert its shell-escaped path |
| `Ctrl-R` | Search shell history and replace the current command line |
| `Alt-C` | Select a directory and change into it |
| `Alt-X` | Select from all enabled dispatcher sources |

`Ctrl-T`, `Ctrl-R`, and `Alt-C` enter the same dispatcher initially narrowed
to Files, History, and Directories respectively.

Bash (`~/.bashrc`, after sourcing `ezf.bash`):

```bash
bind -x '"\C-t":ezf_file_widget'
bind -x '"\C-r":ezf_history_widget'
bind -x '"\e[99;1~":ezf_cd_widget'
bind -x '"\e[99;2~":__ezf_cd_restore_widget'
bind '"\ec":"\e[99;1~\C-m\e[99;2~"'
bind -x '"\ex":ezf_dispatch_widget'
```

The two `\e[99;…` Bash bindings are private steps used by the `Alt-C` macro to
refresh the prompt while preserving the current command line.

Zsh (`~/.zshrc`, after sourcing `ezf.zsh`):

```zsh
bindkey -M emacs '^T' ezf-file-widget
bindkey -M emacs '^R' ezf-history-widget
bindkey -M emacs '^[c' ezf-cd-widget
bindkey -M emacs '^[x' ezf-dispatch-widget
bindkey -M viins '^T' ezf-file-widget
bindkey -M viins '^R' ezf-history-widget
bindkey -M viins '^[c' ezf-cd-widget
bindkey -M viins '^[x' ezf-dispatch-widget
```

Fish (`~/.config/fish/config.fish`, after sourcing `ezf.fish`):

```fish
bind \ct ezf-file-widget
bind -M insert \ct ezf-file-widget
bind \cr ezf-history-widget
bind -M insert \cr ezf-history-widget
bind \ec ezf-cd-widget
bind -M insert \ec ezf-cd-widget
bind \ex ezf-dispatch-widget
bind -M insert \ex ezf-dispatch-widget
```

These commands replace existing bindings for the selected keys. Omit entries
you do not want, or change the key sequence before adding them to your shell
configuration.

History behavior is aligned across the three frontends: entries are newest
first and multiline commands remain one entry. Each frontend reads the current
shell's in-memory history; native features such as Zsh `SHARE_HISTORY` remain
effective. History is loaded on demand when its source becomes visible.
Recorded timestamps are shown as `YYYY-MM-DD HH:MM:SS` and can be
searched, but are never inserted into the command line. Fish timestamps are
read through `history --show-time`; Zsh timestamps include `EXTENDED_HISTORY`
and `SHARE_HISTORY` records; Bash timestamps are shown when its history contains
them. Exact duplicate commands are collapsed into their newest entry and shown
with a repetition count. Set `ezf-history-order` to `frequency` to rank repeated
commands first, or customize `ezf-history-filter-function` to omit entries.

## Credits

Inspired by Mickey Petersen's
[Fuzzy Finding with Emacs Instead of fzf](https://www.masteringemacs.org/article/fuzzy-finding-emacs-instead-of-fzf).

## Testing

With ezf, Consult, and Vertico on `load-path`:

```sh
emacs -Q --batch -L . -L test \
  -l test/ezf-test.el -f ert-run-tests-batch-and-exit
fish -n scripts/ezf.fish
bash -n scripts/ezf.bash
zsh -n scripts/ezf.zsh
```

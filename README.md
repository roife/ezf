# ezf

Ezf uses the completion UI of a running Emacs server as a terminal fuzzy
finder. It supports selecting piped candidates, files, directories, and shell
history from Fish, Bash, or Zsh.

## Requirements

- Emacs 29.1 or newer, running as a server
- Consult 2.0 or newer
- Vertico 2.0 or newer, with `vertico-mode` enabled
- `fd` for file and directory widgets
- Fish 3.4+, Bash 5.0+, or Zsh 5.9+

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
Interactive shell selectors use dispatcher sources and structured actions.
Multiple widgets can reuse one source with different actions.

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

Dispatcher sources appear together in the `Alt-X` palette. Source builders
receive the current shell context and return a Consult multi-source plist. The
`:ezf-action` field controls how the selected value is applied by the shell.

```elisp
(ezf-define-dispatch-source
 "example"
 (lambda (context)
   `(:name "Example"
     :narrow ?e
     :category command
     :items (("Show project" . ,(plist-get context :directory)))
     :ezf-action :insert)))
```

The supported actions are `:insert`, which replaces the current shell token;
`:replace`, which replaces the command line; `:execute`, which runs a command;
and `:cd`, which changes directory. Dispatcher responses encode the action and
value as two NUL-delimited fields.

The Project tasks source discovers the nearest Makefile, Justfile,
`package.json`, `Cargo.toml`, or Taskfile. Selecting a task replaces the current
command line with the corresponding command. When invoked below the project
root, the command runs in a subshell rooted at the project directory. Task files
are parsed asynchronously when this source first becomes visible.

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

Sourcing a frontend installs these bindings in an interactive shell:

| Binding | Action |
| --- | --- |
| `Ctrl-T` | Select a file or directory and insert its shell-escaped path |
| `Ctrl-R` | Search shell history and replace the current command line |
| `Alt-C` | Select a directory and change into it |
| `Alt-X` | Select from all enabled dispatcher sources |

`Ctrl-T`, `Ctrl-R`, and `Alt-C` enter the same dispatcher initially narrowed
to Files, History, and Directories respectively.

The bindings intentionally replace the shells' existing bindings for those
keys. Edit the final binding block in the frontend if different keys are
preferred.

History behavior is aligned across the three frontends: entries are newest
first and multiline commands remain one entry. Each frontend reads the current
shell's in-memory history; native features such as Zsh `SHARE_HISTORY` remain
effective. History is parsed asynchronously when its source becomes visible.
Recorded timestamps are shown as `YYYY-MM-DD HH:MM:SS` and can be
searched, but are never inserted into the command line. Fish timestamps are
read through `history --show-time`; Zsh timestamps include `EXTENDED_HISTORY`
and `SHARE_HISTORY` records; Bash timestamps are shown when its history contains
them. Exact duplicate commands are collapsed into their newest entry and shown
with a repetition count. Set `ezf-history-order` to `frequency` to rank repeated
commands first, or customize `ezf-history-filter-function` to omit entries.

## Testing

With ezf, Consult, and Vertico on `load-path`:

```sh
emacs -Q --batch -L . -L test \
  -l test/ezf-test.el -f ert-run-tests-batch-and-exit
fish -n scripts/ezf.fish
bash -n scripts/ezf.bash
zsh -n scripts/ezf.zsh
```

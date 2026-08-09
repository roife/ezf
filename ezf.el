;;; ezf.el --- Use Emacs completion from a terminal shell -*- lexical-binding: t; -*-

;; Copyright (C) 2026 roife

;; Author: roife <roifewu@gmail.com>
;; Maintainer: roife <roifewu@gmail.com>
;; Version: 0.1.0
;; Package-Requires: ((emacs "29.1") (consult "2.0") (vertico "2.0"))
;; Keywords: convenience, matching, terminals
;; URL: https://github.com/roife/ezf

;; This file is not part of GNU Emacs.

;; This program is free software: you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;; This program is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.

;; You should have received a copy of the GNU General Public License
;; along with this program.  If not, see <https://www.gnu.org/licenses/>.

;;; Commentary:

;; Ezf exposes Emacs completion to Fish, Bash, and Zsh.  Piped input can be selected
;; with `completing-read-multiple', while Consult-backed shell widgets select
;; files, directories, and shell history.  The shell frontends communicate
;; with an Emacs server through small NUL-delimited request and result files.
;;
;; Load this package in the Emacs server, then source the matching frontend
;; from scripts/.  See README.md for setup and usage examples.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'seq)
(require 'subr-x)
(require 'consult)
(require 'vertico-buffer)

(defgroup ezf nil
  "Use Emacs completion from a terminal shell."
  :group 'convenience)

(defface ezf-history-date-face
  '((t :inherit font-lock-comment-face))
  "Face used for dates in shell history candidates."
  :group 'ezf)

(defcustom ezf-history-order 'recent
  "Order used for deduplicated shell history."
  :type '(choice (const :tag "Most recent first" recent)
                 (const :tag "Most frequent first" frequency))
  :group 'ezf)

(defcustom ezf-history-filter-function #'always
  "Function deciding which shell history entries to keep.
The function receives COMMAND and DATETIME."
  :type 'function
  :group 'ezf)

(defcustom ezf-async-threshold (* 1024 1024)
  "Candidate file size in bytes at which generic selection becomes asynchronous."
  :type 'integer
  :group 'ezf)

(cl-defstruct (ezf--history-entry
               (:constructor ezf--history-entry-create))
  datetime command (count 1))

(cl-defstruct (ezf-action
               (:constructor ezf-action-create (type value)))
  "A shell action returned by a dispatcher source."
  type value)

(defvar ezf-sources (make-hash-table :test #'equal)
  "Source functions registered by `ezf-define-source'.")

(defvar ezf-widgets (make-hash-table :test #'equal)
  "Source and action pairs registered by `ezf-define-widget'.")

(defvar ezf-dispatch-sources nil
  "Dispatcher source builders registered by `ezf-define-dispatch-source'.")

(defun ezf-define-source (name function)
  "Register FUNCTION as candidate source NAME.
FUNCTION receives the widget request arguments and returns a selected
candidate, a list of selected candidates, or nil."
  (puthash name function ezf-sources))

(defun ezf-define-widget (name source &optional action)
  "Register widget NAME using SOURCE and candidate ACTION.
ACTION receives the source selection and the request argument list.  It
must return a string, an `ezf-action', or nil."
  (puthash name (cons source (or action #'ezf--candidate-value)) ezf-widgets))

(defun ezf-define-dispatch-source (name function)
  "Register dispatcher source builder FUNCTION as NAME.
FUNCTION receives a context plist and returns a Consult multi-source
plist.  The context contains :shell, :directory, :line, :cursor, and
:query, plus :completions, :git-root, and :history-file.  The source's
:ezf-action field is an action keyword or a function receiving the
selected candidate and context and returning an `ezf-action'."
  (setf (alist-get name ezf-dispatch-sources nil nil #'equal) function))

(defun ezf--candidate-value (candidate _arguments)
  "Return CANDIDATE unchanged, ignoring ARGUMENTS."
  candidate)

(defun ezf--run-widget (name arguments)
  "Run widget NAME with ARGUMENTS and return its action result."
  (let* ((widget (gethash name ezf-widgets))
         (source (gethash (car widget) ezf-sources)))
    (when-let* ((selection (apply source arguments)))
      (funcall (cdr widget) selection arguments))))

(defun ezf-extract-fields (candidates &optional field separator)
  "Extract FIELD from CANDIDATES and join them with SEPARATOR.
FIELD is a zero-based column such as `1', an inclusive range such as
`1-6', or an open range such as `1-'.  Columns are separated by one or
more horizontal whitespace characters."
  (let ((separator (or separator " ")))
    (if (or (null field) (string-empty-p field))
        (string-join candidates separator)
      (let* ((range (split-string field "-"))
             (begin (string-to-number (car range)))
             (end (cadr range))
             (count (and end (not (string-empty-p end))
                         (1+ (- (string-to-number end) begin)))))
        (mapconcat
         (lambda (candidate)
           (let ((words (split-string candidate "[[:blank:]]+" t)))
             (if end
                 (let ((words (seq-drop words begin)))
                   (string-join (if count (seq-take words count) words) " "))
               (nth begin words))))
         candidates separator)))))

(defun ezf--read (filename)
  "Read FILENAME as UTF-8 with Unix line endings."
  (with-temp-buffer
    (let ((coding-system-for-read 'utf-8-unix))
      (insert-file-contents filename))
    (buffer-string)))

(defun ezf--async-file-source (filename separator)
  "Return a Consult async source reading FILENAME by SEPARATOR."
  (lambda (sink)
    (let (process rest)
      (lambda (action)
        (pcase action
          ('setup
           (funcall sink 'setup)
           (funcall sink [indicator running])
           (setq rest ""
                 process
                 (make-process
                  :name "ezf-candidates"
                  :connection-type 'pipe
                  :command (list "cat" filename)
                  :coding 'utf-8-unix
                  :noquery t
                  :filter
                  (lambda (_process output)
                    (let ((records (split-string (concat rest output)
                                                 separator)))
                      (if (not (cdr records))
                          (setq rest (car records))
                        (let ((tail (last records 2)))
                          (setq rest (cadr tail))
                          (setcdr tail nil)
                          (when-let* ((records (delete "" records)))
                            (funcall sink records))))))
                  :sentinel
                  (lambda (finished _event)
                    (when (eq finished process)
                      (when (not (string-empty-p rest))
                        (funcall sink (list rest)))
                      (funcall sink
                               `[indicator
                                 ,(if (= (process-exit-status finished) 0)
                                      'finished
                                    'failed)]))))))
          ('destroy
           (when process
             (let ((running process))
               (setq process nil)
               (delete-process running)))
           (funcall sink 'destroy))
          (_ (funcall sink action)))))))

(defun ezf--async-read-multiple (filename separator initial-input)
  "Select multiple records from FILENAME asynchronously.
SEPARATOR delimits records and INITIAL-INPUT seeds the minibuffer."
  (let ((table
         (funcall
          (consult--async-pipeline
           (ezf--async-file-source filename separator)
           (consult--async-indicator)
           (consult--async-refresh))
          (consult--async-sink))))
    (consult--with-async table
      (completing-read-multiple
       "Pick a candidate: "
       (lambda (string predicate action)
         (complete-with-action action (funcall table nil) string predicate))
       nil t initial-input))))

(defun ezf--deferred-collection (function category)
  "Return a Consult collection loaded by FUNCTION for CATEGORY on first input."
  (lambda (sink)
    (let (collection)
      (lambda (action)
        (when (and (stringp action) (not collection))
          (let ((items
                 (mapcar
                  (lambda (item)
                    (if (consp item)
                        (let ((candidate (car item)))
                          (when (eq candidate (cdr item))
                            (setq candidate (copy-sequence candidate)))
                          (put-text-property
                           0 (length candidate) 'multi-category
                           (cons category (cdr item)) candidate)
                          candidate)
                      item))
                  (funcall function))))
            (setq collection
                  (funcall (consult--async-static items) sink))))
        (funcall (or collection sink) action)))))

(defun ezf--generic-source (filename _field initial-input input-separator)
  "Select candidates from FILENAME using INITIAL-INPUT and INPUT-SEPARATOR."
  (let ((separator (if (string= input-separator "nul") "\0" "\n")))
    (if (or (not (file-regular-p filename))
            (>= (file-attribute-size (file-attributes filename))
                ezf-async-threshold))
        (ezf--async-read-multiple filename separator initial-input)
      (completing-read-multiple
       "Pick a candidate: "
       (split-string (ezf--read filename) separator t)
       nil t initial-input))))

(defun ezf--generic-action (candidates arguments)
  "Extract fields from CANDIDATES according to widget ARGUMENTS."
  (ezf-extract-fields candidates (cadr arguments) "\0"))

(defun ezf--fd-builder (directories-only)
  "Return an fd command builder.
When DIRECTORIES-ONLY is non-nil, restrict results to directories."
  (let ((consult-fd-args
         (append '("fd" "--full-path" "--color=never" "--hidden"
                   "--follow" "--exclude=.git")
                 (when directories-only '("--type=directory")))))
    (consult--fd-make-builder '("."))))

(defun ezf--fd-dispatch-source (directories-only _context)
  "Return a dispatcher fd source.
When DIRECTORIES-ONLY is non-nil, build a directory source."
  `( :name ,(if directories-only "Directories" "Files")
     :narrow ,(if directories-only ?d ?f)
     :category file
     :hidden ,directories-only
     :async ,(consult--process-collection
              (ezf--fd-builder directories-only)
              :min-input 0
              :transform
              (consult--async-map
               (lambda (candidate)
                 (string-remove-prefix "./" candidate)))
              :highlight t)
     :ezf-action ,(if directories-only :cd :insert)))

(defconst ezf--project-task-files
  '("GNUmakefile" "makefile" "Makefile"
    "justfile" ".justfile" "Justfile"
    "package.json" "Cargo.toml" "Taskfile.yml" "Taskfile.yaml"))

(defun ezf--project-task-root (directory)
  "Return the nearest task project root above DIRECTORY."
  (locate-dominating-file
   directory
   (lambda (parent)
     (seq-some (lambda (file)
                 (file-exists-p (expand-file-name file parent)))
               ezf--project-task-files))))

(defun ezf--matching-names (filename regexp)
  "Return names captured by REGEXP in FILENAME."
  (with-temp-buffer
    (insert-file-contents filename)
    (let (names)
      (while (re-search-forward regexp nil t)
        (push (match-string-no-properties 1) names))
      (nreverse names))))

(defun ezf--command-items (program names)
  "Return completion items invoking PROGRAM with each of NAMES."
  (mapcar (lambda (name)
            (let ((command (concat program " " name)))
              (cons command command)))
          names))

(defun ezf--make-tasks (filename)
  "Return Make tasks parsed from FILENAME."
  (ezf--command-items
   "make"
   (mapcan #'split-string
           (ezf--matching-names
            filename
            "^\\([[:alnum:]_][[:alnum:]_.-]*\\(?:[ \t]+[[:alnum:]_][[:alnum:]_.-]*\\)*\\)[ \t]*:"))))

(defun ezf--just-tasks (filename)
  "Return Just tasks parsed from FILENAME."
  (cl-loop
   for name in (ezf--matching-names
                filename
                "^\\([[:alpha:]_][[:alnum:]_-]*\\)\\(?:[ \t]+[^:=\n]+\\)?:")
   unless (member name '("alias" "export" "set"))
   collect name into names
   finally return (ezf--command-items "just" names)))

(defun ezf--package-tasks (root)
  "Return package script tasks from ROOT."
  (let* ((filename (expand-file-name "package.json" root))
         (runner (cond
                  ((file-exists-p (expand-file-name "pnpm-lock.yaml" root)) "pnpm")
                  ((file-exists-p (expand-file-name "yarn.lock" root)) "yarn")
                  ((file-exists-p (expand-file-name "bun.lock" root)) "bun")
                  (t "npm"))))
    (when (file-exists-p filename)
      (with-temp-buffer
        (insert-file-contents filename)
        (when-let* ((scripts (gethash "scripts" (json-parse-buffer))))
          (let (tasks)
            (maphash
             (lambda (name script)
               (let ((command (format "%s run %s"
                                      runner (shell-quote-argument name))))
                 (push (cons (format "%s  %s" command script) command) tasks)))
             scripts)
            (nreverse tasks)))))))

(defun ezf--taskfile-task-names (filename)
  "Return task names parsed from Taskfile FILENAME."
  (with-temp-buffer
    (insert-file-contents filename)
    (goto-char (point-min))
    (when (re-search-forward "^tasks:[ \t]*$" nil t)
      (forward-line)
      (let (tasks)
        (while (and (not (eobp))
                    (or (looking-at-p "^[ \t]") (looking-at-p "^$")))
          (when (looking-at "^  \\([[:alnum:]_.:-]+\\):")
            (let ((name (match-string-no-properties 1)))
              (push name tasks)))
          (forward-line))
        (nreverse tasks)))))

(defun ezf--project-task-file (root names)
  "Return the first file in NAMES found below ROOT."
  (seq-find (lambda (name)
              (file-exists-p (expand-file-name name root)))
            names))

(defun ezf--project-tasks (root directory)
  "Return task candidates for ROOT, invoked from DIRECTORY."
  (let* ((makefile (ezf--project-task-file
                    root '("GNUmakefile" "makefile" "Makefile")))
         (justfile (ezf--project-task-file
                    root '("justfile" ".justfile" "Justfile")))
         (taskfile (ezf--project-task-file
                    root '("Taskfile.yml" "Taskfile.yaml")))
         (tasks
          (append
           (and makefile (ezf--make-tasks (expand-file-name makefile root)))
           (and justfile (ezf--just-tasks (expand-file-name justfile root)))
           (ezf--package-tasks root)
           (when (file-exists-p (expand-file-name "Cargo.toml" root))
             (ezf--command-items
              "cargo" '("build" "check" "test" "run" "clippy")))
           (and taskfile
                (ezf--command-items
                 "task" (ezf--taskfile-task-names
                         (expand-file-name taskfile root)))))))
    (if (equal root directory)
        tasks
      (mapcar
       (lambda (task)
         (setcdr task
                 (format "(cd %s && %s)"
                         (shell-quote-argument (directory-file-name root))
                         (cdr task)))
         task)
       tasks))))

(defun ezf--project-task-source (context)
  "Return an asynchronous project task source for CONTEXT."
  (let ((directory (plist-get context :directory)))
    (when-let* ((root (ezf--project-task-root directory)))
      `( :name "Project tasks"
         :narrow ?t
         :category command
         :async ,(ezf--deferred-collection
                  (lambda () (ezf--project-tasks root directory))
                  'command)
         :ezf-action :replace))))

(defconst ezf--git-ref-arguments
  '("for-each-ref" "--sort=-committerdate"
    "--format=%(refname:short)%09%(objectname:short)%09%(committerdate:short)%09%(subject)"
    "refs/heads" "refs/remotes" "refs/tags"))

(defconst ezf--git-commit-arguments
  '("log" "--all" "--no-color" "--date=short" "--decorate=short"
    "--pretty=format:%h%x09%ad%x09%D%x09%s"))

(defconst ezf--git-status-arguments
  '("-c" "core.quotePath=false" "status" "--porcelain=v1"
    "--untracked-files=all"))

(defun ezf--git-builder (root arguments)
  "Return a command builder running Git ARGUMENTS in ROOT."
  (lambda (_input)
    (append (list "git" "-C" root "--no-pager") arguments)))

(defun ezf--git-async-source (root arguments transform)
  "Return an asynchronous Git source for ROOT.
ARGUMENTS form the Git command and TRANSFORM converts output records."
  (consult--process-collection
   (ezf--git-builder root arguments)
   :min-input 0
   :transform (consult--async-map transform)))

(defun ezf--git-ref-candidate (record)
  "Turn a Git ref RECORD into a display candidate and ref name."
  (string-match
   "\\`\\([^\t]+\\)\t\\([^\t]+\\)\t\\([^\t]*\\)\t\\(.*\\)\\'"
   record)
  (let ((ref (match-string 1 record))
        (hash (match-string 2 record))
        (date (match-string 3 record))
        (subject (match-string 4 record)))
    (cons (format "%-32s %s  %s  %s" ref hash date subject) ref)))

(defun ezf--git-ref-source (context)
  "Return an asynchronous Git ref source for CONTEXT."
  (when-let* ((root (plist-get context :git-root)))
    `( :name "Git refs"
       :narrow ?r
       :category git-ref
       :async ,(ezf--git-async-source
                root ezf--git-ref-arguments #'ezf--git-ref-candidate)
       :ezf-action :insert)))

(defun ezf--git-commit-candidate (record)
  "Turn a Git log RECORD into a display candidate and hash."
  (string-match
   "\\`\\([^\t]+\\)\t\\([^\t]+\\)\t\\([^\t]*\\)\t\\(.*\\)\\'"
   record)
  (let ((hash (match-string 1 record))
        (date (match-string 2 record))
        (refs (match-string 3 record))
        (subject (match-string 4 record)))
    (cons (format "%-10s %s  %s%s"
                  hash date
                  (if (string-empty-p refs) "" (concat refs "  "))
                  subject)
          hash)))

(defun ezf--git-commit-source (context)
  "Return an asynchronous Git commit source for CONTEXT."
  (when-let* ((root (plist-get context :git-root)))
    `( :name "Git commits"
       :narrow ?c
       :category git-commit
       :hidden t
       :async ,(ezf--git-async-source
                root ezf--git-commit-arguments
                #'ezf--git-commit-candidate)
       :ezf-action :insert)))

(defun ezf--git-read-path (text)
  "Read the first Git porcelain path from TEXT."
  (if (string-prefix-p "\"" text)
      (read-from-string text)
    (let ((end (or (string-search " -> " text) (length text))))
      (cons (substring text 0 end) end))))

(defun ezf--git-status-paths (text)
  "Return the old and current paths encoded in Git porcelain TEXT."
  (pcase-let* ((`(,first . ,end) (ezf--git-read-path text))
               (rest (substring text end)))
    (if (string-prefix-p " -> " rest)
        (cons first (car (ezf--git-read-path (substring rest 4))))
      (cons nil first))))

(defun ezf--git-status-candidate (root directory record)
  "Turn Git status RECORD from ROOT into a candidate relative to DIRECTORY."
  (let* ((status (substring record 0 2))
         (paths (ezf--git-status-paths (substring record 3)))
         (old (car paths))
         (path (cdr paths))
         (display (if old (format "%s ← %s" path old) path)))
    (cons (format "%s  %s" status
                  (string-replace "\n" " ↳ " display))
          (file-relative-name (expand-file-name path root) directory))))

(defun ezf--git-status-source (context)
  "Return an asynchronous Git changed-files source for CONTEXT."
  (let ((directory (plist-get context :directory)))
    (when-let* ((root (plist-get context :git-root)))
      `( :name "Git changed files"
         :narrow ?g
         :category file
         :async ,(ezf--git-async-source
                  root ezf--git-status-arguments
                  (apply-partially #'ezf--git-status-candidate
                                   root directory))
         :ezf-action :insert))))

(defun ezf--shell-completion-items (records)
  "Return shell completion candidates built from RECORDS."
  (delete-dups
   (mapcar
    (lambda (record)
      (if-let* ((tab (string-search "\t" record)))
          (cons (concat (substring record 0 tab) "  "
                        (substring record (1+ tab)))
                (substring record 0 tab))
        record))
    records)))

(defun ezf--shell-completion-source (context)
  "Return native shell completions for CONTEXT."
  (when-let* ((items (ezf--shell-completion-items
                      (plist-get context :completions))))
    `( :name "Shell completions"
       :narrow ?s
       :category command
       :items ,items
       :ezf-action :insert)))

(defun ezf--dispatch-action (candidate source context)
  "Build the shell action for CANDIDATE from SOURCE and CONTEXT."
  (let ((action (plist-get source :ezf-action)))
    (if (keywordp action)
        (ezf-action-create action candidate)
      (funcall action candidate context))))

(defun ezf--dispatch-source (shell directory line cursor query initial-narrow
                                   history-file &rest completions)
  "Select from dispatcher sources for SHELL in DIRECTORY.
LINE is the current command line, CURSOR its cursor position, and QUERY
the initial input.  INITIAL-NARROW selects a source.  HISTORY-FILE holds
shell history and COMPLETIONS contains native shell completions."
  (let* ((default-directory (file-name-as-directory directory))
         (narrow (and (not (string-empty-p initial-narrow))
                      (string-to-char initial-narrow)))
         (context (list :shell shell
                        :directory default-directory
                        :line line
                        :cursor (string-to-number cursor)
                        :query query
                        :completions completions
                        :history-file (and (not (string-empty-p history-file))
                                           history-file)
                        :git-root (locate-dominating-file
                                   default-directory ".git")))
         (sources
          (delq nil
                (mapcar (lambda (entry)
                          (funcall (cdr entry) context))
                        ezf-dispatch-sources))))
    (pcase-let ((`(,candidate . ,source)
                 (consult--multi sources
                                 :prompt "Ezf: "
                                 :initial query
                                 :initial-narrow narrow
                                 :require-match t
                                 :sort nil)))
      (ezf--dispatch-action candidate source context))))

(defun ezf--history-candidate (entry)
  "Return a display candidate for history ENTRY."
  (let* ((datetime (ezf--history-entry-datetime entry))
         (command (ezf--history-entry-command entry))
         (date (and (not (string-empty-p datetime))
                    (concat datetime " ")))
         (count (and (> (ezf--history-entry-count entry) 1)
                     (format " ×%d" (ezf--history-entry-count entry))))
         (candidate
          (concat date (if (string-search "\n" command)
                           (string-replace "\n" " ↳ " command)
                         command)
                  count)))
    (when date
      (put-text-property 0 (length date) 'face
                         'ezf-history-date-face candidate))
    (when count
      (put-text-property (- (length candidate) (length count))
                         (length candidate) 'face
                         'ezf-history-date-face candidate))
    (cons candidate command)))

(defun ezf--history-entries (string)
  "Parse, filter, and deduplicate history records from STRING."
  (let ((start 0)
        (seen (make-hash-table :test #'equal))
        entries end tab)
    (while (setq end (string-search "\0" string start))
      (setq tab (string-search "\t" string start))
      (let ((datetime (substring string start tab))
            (command (substring string (1+ tab) end)))
        (when (funcall ezf-history-filter-function command datetime)
          (if-let* ((entry (gethash command seen)))
              (cl-incf (ezf--history-entry-count entry))
            (let ((entry (ezf--history-entry-create
                          :datetime datetime :command command)))
              (puthash command entry seen)
              (push entry entries)))))
      (setq start (1+ end)))
    (setq entries (nreverse entries))
    (if (eq ezf-history-order 'frequency)
        (seq-sort-by #'ezf--history-entry-count #'> entries)
      entries)))

(defun ezf--history-candidates (string)
  "Build display candidates from history records in STRING."
  (mapcar #'ezf--history-candidate (ezf--history-entries string)))

(defun ezf--history-dispatch-source (context)
  "Return an asynchronous shell history source for CONTEXT."
  (when-let* ((filename (plist-get context :history-file)))
    `( :name "History"
       :narrow ?h
       :category command
       :hidden t
       :async ,(ezf--deferred-collection
                (lambda ()
                  (ezf--history-candidates (ezf--read filename)))
                'command)
       :ezf-action :replace)))

(ezf-define-source "generic" #'ezf--generic-source)
(ezf-define-source "dispatch" #'ezf--dispatch-source)

(ezf-define-widget "generic" "generic" #'ezf--generic-action)
(ezf-define-widget "dispatch" "dispatch")

(ezf-define-dispatch-source
 "file" (apply-partially #'ezf--fd-dispatch-source nil))
(ezf-define-dispatch-source
 "directory" (apply-partially #'ezf--fd-dispatch-source t))
(ezf-define-dispatch-source "project-task" #'ezf--project-task-source)
(ezf-define-dispatch-source "git-ref" #'ezf--git-ref-source)
(ezf-define-dispatch-source "git-commit" #'ezf--git-commit-source)
(ezf-define-dispatch-source "git-status" #'ezf--git-status-source)
(ezf-define-dispatch-source "history" #'ezf--history-dispatch-source)
(ezf-define-dispatch-source
 "shell-completion" #'ezf--shell-completion-source)

(defun ezf--serialize-result (result)
  "Serialize RESULT for a shell frontend."
  (if (ezf-action-p result)
      (concat (substring (symbol-name (ezf-action-type result)) 1) "\0"
              (ezf-action-value result) "\0")
    (concat result "\0")))

(defun ezf--refresh-minibuffer ()
  "Force the active Vertico minibuffer to render in a terminal frame."
  (when-let* ((window (active-minibuffer-window)))
    (with-selected-window window
      (vertico--exhibit)
      (redisplay t))))

;;;###autoload
(defun ezf-client (request-file result-file)
  "Handle shell REQUEST-FILE and write the selection to RESULT-FILE."
  (let ((frame (selected-frame))
        (tab-bar-lines (frame-parameter nil 'tab-bar-lines))
        (vertico-buffer-display-action '(display-buffer-same-window)))
    (set-frame-parameter frame 'tab-bar-lines 0)
    (unwind-protect
        (when-let* ((selection
                     (condition-case nil
                         (minibuffer-with-setup-hook
                           (lambda ()
                               (run-with-idle-timer
                                0.1 nil #'ezf--refresh-minibuffer))
                           (let ((request
                                  (butlast
                                   (split-string
                                    (ezf--read request-file) "\0"))))
                             (ezf--run-widget (car request) (cdr request))))
                       (quit nil))))
          (let ((coding-system-for-write 'utf-8-unix))
            (write-region (ezf--serialize-result selection)
                          nil result-file nil 'silent)))
      (set-frame-parameter frame 'tab-bar-lines tab-bar-lines)
      (run-at-time 0 nil #'delete-frame frame t))))

(provide 'ezf)
;;; ezf.el ends here

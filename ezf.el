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

(defvar ezf-sources (make-hash-table :test #'equal)
  "Source functions registered by `ezf-define-source'.")

(defvar ezf-widgets (make-hash-table :test #'equal)
  "Source and action pairs registered by `ezf-define-widget'.")

(defun ezf-define-source (name function)
  "Register FUNCTION as candidate source NAME.
FUNCTION receives the widget request arguments and returns a selected
candidate, a list of selected candidates, or nil."
  (puthash name function ezf-sources))

(defun ezf-define-widget (name source &optional action)
  "Register widget NAME using SOURCE and candidate ACTION.
ACTION receives the source selection and the request argument list.  It
must return the string sent back to the shell, or nil."
  (puthash name (cons source (or action #'ezf--candidate-value)) ezf-widgets))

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
  (let ((field (and field (not (string-empty-p field))
                    (split-string field "-"))))
    (mapconcat
     (lambda (candidate)
       (let ((words (split-string candidate "[[:blank:]]+" t)))
         (pcase field
           ('nil candidate)
           (`(,column)
            (nth (string-to-number column) words))
           (`(,begin ,end)
            (let* ((begin (string-to-number begin))
                   (words (seq-drop words begin)))
              (string-join
               (if (string-empty-p end)
                   words
                 (seq-take words (1+ (- (string-to-number end) begin))))
               " "))))))
     candidates
     (or separator " "))))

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
           (let ((process-adaptive-read-buffering nil))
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
                          (let ((tail records))
                            (while (cddr tail)
                              (setq tail (cdr tail)))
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
                                      'failed)])))))))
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

(defun ezf--fd-source (directories-only directory initial-input)
  "Select a path below DIRECTORY, filtering from INITIAL-INPUT.
When DIRECTORIES-ONLY is non-nil, offer only directories."
  (let ((default-directory (file-name-as-directory directory))
        (consult-fd-args
         (append '("fd" "--full-path" "--color=never" "--hidden"
                   "--follow" "--exclude=.git")
                 (when directories-only '("--type=directory")))))
    (consult--find (if directories-only "Directory: " "File: ")
                   (consult--fd-make-builder '(".")) initial-input)))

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
    (put-text-property 0 (length candidate) 'consult--candidate
                       command candidate)
    candidate))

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

(defun ezf--history-source (filename initial-input)
  "Select a datetime-prefixed, NUL-delimited history entry from FILENAME.
INITIAL-INPUT seeds the Consult filtering process."
  (consult--read
   (ezf--history-candidates (ezf--read filename))
   :prompt "History: "
   :lookup #'consult--lookup-member
   :initial initial-input
   :require-match t
   :category 'command
   :sort nil))

(defun ezf--history-action (candidate _arguments)
  "Return the command stored in history CANDIDATE."
  (get-text-property 0 'consult--candidate candidate))

(ezf-define-source "generic" #'ezf--generic-source)
(ezf-define-source "file" (apply-partially #'ezf--fd-source nil))
(ezf-define-source "directory" (apply-partially #'ezf--fd-source t))
(ezf-define-source "history" #'ezf--history-source)

(ezf-define-widget "generic" "generic" #'ezf--generic-action)
(ezf-define-widget "file" "file")
(ezf-define-widget "directory" "directory")
(ezf-define-widget "history" "history" #'ezf--history-action)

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
            (write-region (concat selection "\0") nil result-file nil 'silent)))
      (set-frame-parameter frame 'tab-bar-lines tab-bar-lines)
      (run-at-time 0 nil #'delete-frame frame t))))

(provide 'ezf)
;;; ezf.el ends here

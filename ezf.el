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

(cl-defstruct (ezf--history-entry
               (:constructor ezf--history-entry-create))
  datetime command (count 1))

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

(defun ezf (filename &optional field initial-input input-separator output-separator)
  "Select candidates from FILENAME with `completing-read-multiple'.

If FIELD is non-nil, return only that zero-based column or inclusive
column range from each selected line.  FIELD may be `1', `1-6', or
`1-'.  INITIAL-INPUT seeds the minibuffer.  INPUT-SEPARATOR must be
either `line' or `nul'; OUTPUT-SEPARATOR joins multiple selections."
  (when-let* ((candidates
               (completing-read-multiple
                "Pick a candidate: "
                (split-string (ezf--read filename)
                              (if (string= input-separator "nul") "\0" "\n")
                              t)
                nil t initial-input)))
    (ezf-extract-fields candidates field output-separator)))

(defun ezf--fd (directory initial-input &optional directories-only)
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

(defun ezf--history (filename initial-input)
  "Select a datetime-prefixed, NUL-delimited history entry from FILENAME.
INITIAL-INPUT seeds the Consult filtering process."
  (consult--read
   (ezf--history-candidates (ezf--read filename))
   :prompt "History: "
   :lookup #'consult--lookup-candidate
   :initial initial-input
   :require-match t
   :category 'command
   :sort nil))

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
                           (pcase (butlast
                                   (split-string (ezf--read request-file) "\0"))
                             (`("generic" ,file ,field ,query ,separator)
                              (ezf file field query separator "\0"))
                             (`("file" ,directory ,query)
                              (ezf--fd directory query))
                             (`("directory" ,directory ,query)
                              (ezf--fd directory query t))
                             (`("history" ,file ,query)
                              (ezf--history file query))))
                       (quit nil))))
          (let ((coding-system-for-write 'utf-8-unix))
            (write-region (concat selection "\0") nil result-file nil 'silent)))
      (set-frame-parameter frame 'tab-bar-lines tab-bar-lines)
      (run-at-time 0 nil #'delete-frame frame t))))

(provide 'ezf)
;;; ezf.el ends here

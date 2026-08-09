;;; ezf-test.el --- Tests for ezf -*- lexical-binding: t; -*-

;;; Code:

(require 'ert)
(require 'ezf)

(defun ezf-test--async-items (source input)
  "Return items emitted by asynchronous SOURCE for INPUT."
  (let (terminal-state items async)
    (unwind-protect
        (progn
          (setq async
                (funcall
                 (plist-get source :async)
                 (lambda (action)
                   (pcase action
                     (`[indicator ,(and state (or 'finished 'failed))]
                      (setq terminal-state state))
                     ((pred consp) (setq items (append items action)))))))
          (funcall async 'setup)
          (funcall async input)
          (while (not terminal-state)
            (accept-process-output nil 0.1)))
      (when async
        (funcall async 'destroy)))
    (should (eq terminal-state 'finished))
    (mapcar
     (lambda (item)
       (if-let* ((data (get-text-property 0 'multi-category item)))
           (cons item (cdr data))
         item))
     items)))

(ert-deftest ezf-extract-fields-selects-columns-and-ranges ()
  (should (equal (ezf-extract-fields '("zero one" "two three") nil "|")
                 "zero one|two three"))
  (should (equal (ezf-extract-fields '("zero one two" "a b c") "1" "|")
                 "one|b"))
  (should (equal (ezf-extract-fields '("zero  one\ttwo three") "1-2")
                 "one two"))
  (should (equal (ezf-extract-fields '("zero one two three") "2-")
                 "two three")))

(ert-deftest ezf-history-candidates-parse-datetimes-and-multiline-commands ()
  (let ((candidates
         (ezf--history-candidates
          (concat
           "2026-08-09 01:03:52\tfor x in a b; do\n  echo $x\ndone\0"
           "2026-08-08 23:00:00\techo one\0"
           "2026-08-08 22:00:00\tfor x in a b; do\n  echo $x\ndone\0"))))
    (should (= (length candidates) 2))
    (should (equal (mapcar #'cdr candidates)
                   '("for x in a b; do\n  echo $x\ndone" "echo one")))))

(ert-deftest ezf-history-candidates-filter-and-order-by-frequency ()
  (let ((ezf-history-order 'frequency)
        (ezf-history-filter-function
         (lambda (command _datetime) (not (string-prefix-p "skip" command)))))
    (should
     (equal
      (mapcar
       #'cdr
       (ezf--history-candidates
        (concat "3\techo a\0" "2\techo b\0" "1\techo b\0"
                "0\tskip this\0")))
      '("echo b" "echo a")))))

(ert-deftest ezf-history-candidate-hides-metadata-from-selected-command ()
  (let* ((command "for x in a b; do\n  echo $x\ndone")
         (candidate
          (ezf--history-candidate
           (ezf--history-entry-create
            :datetime "2026-08-09 01:03:52"
            :command command
            :count 2))))
    (should (string-match-p
             "\\`[0-9]\\{4\\}-[0-9]\\{2\\}-[0-9]\\{2\\} [0-9:]\\{8\\} for x"
             (car candidate)))
    (should (string-match-p " ↳ " (car candidate)))
    (should (string-suffix-p " ×2" (car candidate)))
    (should (eq (get-text-property 0 'face (car candidate))
                'ezf-history-date-face))
    (should (equal (cdr candidate) command))))

(ert-deftest ezf-source-widget-runs-candidate-action ()
  (unwind-protect
      (progn
        (ezf-define-source
         "test-source" (lambda (prefix) (concat prefix "-candidate")))
        (ezf-define-widget
         "test-widget" "test-source"
         (lambda (candidate arguments)
           (concat candidate ":" (car arguments))))
        (should (equal (ezf--run-widget "test-widget" '("value"))
                       "value-candidate:value")))
    (remhash "test-widget" ezf-widgets)
    (remhash "test-source" ezf-sources)))

(ert-deftest ezf-completing-read-multiple-preserves-literal-commas ()
  (let (must-match-map)
    (cl-letf (((symbol-function 'completing-read)
               (lambda (&rest _arguments)
                 (setq must-match-map crm-local-must-match-map)
                 (concat "Doe, Jane" "\0" "Smith, John"))))
      (should
       (equal (ezf--completing-read-multiple
               '("Doe, Jane" "Smith, John") "")
              '("Doe, Jane" "Smith, John"))))
    (should (eq (lookup-key must-match-map ",")
                #'ezf--crm-insert-separator))
    (with-temp-buffer
      (ezf--crm-insert-separator)
      (should (equal (buffer-string) "\0")))))

(ert-deftest ezf-default-widget-serializes-multiple-values ()
  (unwind-protect
      (progn
        (ezf-define-source
         "test-multiple" (lambda () '("one\nline" "replace" "Doe, Jane")))
        (ezf-define-widget "test-multiple" "test-multiple")
        (should
         (equal (ezf--serialize-result
                (ezf--run-widget "test-multiple" nil))
                "list\0one\nline\0replace\0Doe, Jane\0")))
    (remhash "test-multiple" ezf-widgets)
    (remhash "test-multiple" ezf-sources)))

(ert-deftest ezf-structured-action-serializes-type-and-value ()
  (should (equal (ezf--serialize-result
                  (ezf-action-create :replace "echo one\necho two"))
                 "action\0replace\0echo one\necho two\0"))
  (should (equal (ezf--serialize-result "plain") "string\0plain\0")))

(ert-deftest ezf-git-status-keeps-leading-tilde-relative-to-repository ()
  (let* ((root (file-name-as-directory (make-temp-file "ezf-git-path-" t)))
         (directory (expand-file-name "sub/" root)))
    (unwind-protect
        (progn
          (make-directory directory)
          (should
           (equal (cdr (ezf--git-status-candidate root directory " M ~root"))
                  "../~root")))
      (delete-directory root t))))

(ert-deftest ezf-dispatch-builds-static-and-custom-actions ()
  (dolist (type '(:insert :replace :execute :cd))
    (let ((action
           (ezf--dispatch-action "value" (list :ezf-action type) nil)))
      (should (eq (ezf-action-type action) type))
      (should (equal (ezf-action-value action) "value"))))
  (should
   (equal
    (ezf--dispatch-action
     "value" (list :ezf-action (lambda (candidate _context)
                                  (ezf-action-create
                                   :replace (concat candidate "-custom")))) nil)
    (ezf-action-create :replace "value-custom"))))

(ert-deftest ezf-dispatch-source-receives-shell-context ()
  (let (received options)
    (unwind-protect
        (progn
          (ezf-define-dispatch-source
           "test"
           (lambda (context)
             (setq received context)
             '(:name "Test" :items ("value") :ezf-action :replace)))
          (cl-letf (((symbol-function 'consult--multi)
                     (lambda (_sources &rest args)
                       (setq options args)
                       '("value" :ezf-action :replace))))
            (let ((action
                   (ezf--dispatch-source
                    "fish" "~/" "echo va" "7" "va"
                    "f" "" "value\tdescription")))
              (should (eq (ezf-action-type action) :replace))
              (should (equal (ezf-action-value action) "value"))
              (should (equal (plist-get received :shell) "fish"))
              (should (equal (plist-get received :directory)
                             (file-name-as-directory
                              (expand-file-name "~/"))))
              (should (= (plist-get received :cursor) 7))
              (should (equal (plist-get received :query) "va"))
              (should (equal (plist-get received :completions)
                             '("value\tdescription")))
              (should (eq (plist-get options :initial-narrow) ?f)))))
      (setq ezf-dispatch-sources
            (assoc-delete-all "test" ezf-dispatch-sources)))))

(ert-deftest ezf-shell-completions-preserve-descriptions-and-values ()
  (should
   (equal
    (ezf--shell-completion-items
     '("checkout\tSwitch branches" "cherry-pick" "cherry-pick"))
    '(("checkout  Switch branches" . "checkout") "cherry-pick"))))

(ert-deftest ezf-shell-completion-action-identifies-bash-source ()
  (dolist (spec '(("bash" . :insert-completion) ("zsh" . :insert)))
    (let* ((context (list :shell (car spec) :completions '("alpha")))
           (source (ezf--shell-completion-source context))
           (action (ezf--dispatch-action "alpha" source context)))
      (should (eq (ezf-action-type action) (cdr spec)))
      (should (equal (ezf-action-value action) "alpha")))))

(ert-deftest ezf-git-sources-list-refs-commits-and-changed-files ()
  (let ((root (make-temp-file "ezf-git-" t)))
    (unwind-protect
        (cl-labels
            ((git (&rest arguments)
               (should (= (apply #'call-process "git" nil nil nil
                                 "-C" root arguments)
                          0))))
          (git "init" "-q" "-b" "main")
          (with-temp-file (expand-file-name "tracked.txt" root)
            (insert "initial\n"))
          (git "add" "tracked.txt")
          (git "-c" "user.name=Ezf" "-c" "user.email=ezf@example.com"
               "commit" "-qm" "initial")
          (git "branch" "feature")
          (git "tag" "v1")
          (rename-file (expand-file-name "tracked.txt" root)
                       (expand-file-name "renamed -> file.txt" root))
          (git "add" "-A")
          (with-temp-file (expand-file-name "untracked.txt" root)
            (insert "new\n"))
          (with-temp-file (expand-file-name "line\nbreak.txt" root)
            (insert "new\n"))
          (let* ((context (list :directory (file-name-as-directory root)
                                :git-root (file-name-as-directory root)))
                 (ref-source (ezf--git-ref-source context))
                 (commit-source (ezf--git-commit-source context))
                 (status-source (ezf--git-status-source context))
                 (ref-command (funcall (ezf--git-builder
                                        root ezf--git-ref-arguments) ""))
                 (commit-command (funcall (ezf--git-builder
                                           root ezf--git-commit-arguments) ""))
                 (status-command (funcall (ezf--git-builder
                                           root ezf--git-status-arguments) ""))
                 (refs (mapcar #'ezf--git-ref-candidate
                               (apply #'process-lines ref-command)))
                 (commit
                  (ezf--git-commit-candidate
                   (car (apply #'process-lines commit-command))))
                 (head (car (process-lines
                             "git" "-C" root "rev-parse" "--short" "HEAD")))
                 (files
                  (mapcar (apply-partially #'ezf--git-status-candidate
                                           root (file-name-as-directory root))
                          (apply #'process-lines status-command))))
            (dolist (ref '("main" "feature" "v1"))
              (should (seq-some (lambda (item) (equal (cdr item) ref)) refs)))
            (should (seq-some
                     (lambda (item)
                       (equal (cdr item) "renamed -> file.txt"))
                     files))
            (dolist (file '("untracked.txt" "line\nbreak.txt"))
              (should (seq-some (lambda (item) (equal (cdr item) file)) files)))
            (dolist (source (list ref-source commit-source status-source))
              (should (plist-get source :async)))
            (should (member "--all" commit-command))
            (should (equal (cdr commit) head))
            (should (string-match-p "initial" (car commit)))))
      (delete-directory root t))))

(ert-deftest ezf-history-dispatch-source-replaces-with-raw-command ()
  (let ((file (make-temp-file
               "ezf-history-" nil nil
               (concat "2026-08-09\techo one\0"
                       "2026-08-08\tgit status\0"))))
    (unwind-protect
        (let* ((source (ezf--history-dispatch-source
                        (list :history-file file)))
               (items (ezf-test--async-items source "echo"))
               (item (car items)))
          (should (eq (plist-get source :ezf-action) :replace))
          (should (= (length items) 1))
          (should (equal (cdr item) "echo one")))
      (delete-file file))))

(ert-deftest ezf-async-file-source-streams-nul-delimited-candidates ()
  (let ((file (make-temp-file
               "ezf-candidates-" nil nil "alpha\0two\nlines\0gamma\0")))
    (unwind-protect
        (should
         (equal
          (ezf-test--async-items
           `(:async ,(ezf--async-file-source file "\0")) "")
          '("alpha" "two\nlines" "gamma")))
      (delete-file file))))

(ert-deftest ezf-async-file-source-accepts-option-like-relative-name ()
  (let ((directory (make-temp-file "ezf-option-file-" t)))
    (unwind-protect
        (let ((default-directory (file-name-as-directory directory)))
          (with-temp-file (expand-file-name "-n" directory)
            (insert "alpha\n"))
          (should
           (equal
            (ezf-test--async-items
             `(:async ,(ezf--async-file-source "-n" "\n")) "")
            '("alpha"))))
      (delete-directory directory t))))

(ert-deftest ezf-generic-source-streams-files-at-threshold ()
  (let ((file (make-temp-file "ezf-candidates-" nil nil "abc"))
        (ezf-async-threshold 3)
        arguments)
    (unwind-protect
        (cl-letf (((symbol-function 'ezf--async-read-multiple)
                   (lambda (&rest args)
                     (setq arguments args)
                     '("selected"))))
          (should (equal (ezf--generic-source file nil "query" "nul")
                         '("selected")))
          (should (equal arguments (list file "\0" "query"))))
      (delete-file file))))

(ert-deftest ezf-generic-source-streams-nonregular-input ()
  (let ((fifo (make-temp-file "ezf-fifo-")) arguments)
    (delete-file fifo)
    (should (= (call-process "mkfifo" nil nil nil fifo) 0))
    (unwind-protect
        (cl-letf (((symbol-function 'ezf--async-read-multiple)
                   (lambda (&rest args)
                     (setq arguments args)
                     '("selected"))))
          (should (equal (ezf--generic-source fifo nil "query" "line")
                         '("selected")))
          (should (equal arguments (list fifo "\n" "query"))))
      (delete-file fifo))))

(provide 'ezf-test)
;;; ezf-test.el ends here

;;; ezf-test.el --- Tests for ezf -*- lexical-binding: t; -*-

;;; Code:

(require 'ert)
(require 'ezf)

(ert-deftest ezf-extract-fields-selects-columns-and-ranges ()
  (should (equal (ezf-extract-fields '("zero one two" "a b c") "1" "|")
                 "one|b"))
  (should (equal (ezf-extract-fields '("zero  one\ttwo three") "1-2")
                 "one two"))
  (should (equal (ezf-extract-fields '("zero one two three") "2-")
                 "two three")))

(ert-deftest ezf-history-candidates-parse-datetimes-and-multiline-commands ()
  (let ((candidates
         (ezf--history-candidates
          "2026-08-09 01:03:52\tfor x in a b; do\n  echo $x\ndone\0\techo one\0")))
    (should (= (length candidates) 2))
    (should (equal (mapcar (lambda (candidate)
                             (get-text-property 0 'consult--candidate candidate))
                           candidates)
                   '("for x in a b; do\n  echo $x\ndone" "echo one")))))

(ert-deftest ezf-history-candidate-hides-metadata-from-selected-command ()
  (let* ((command "for x in a b; do\n  echo $x\ndone")
         (candidate (ezf--history-candidate "2026-08-09 01:03:52" command)))
    (should (string-match-p
             "\\`[0-9]\\{4\\}-[0-9]\\{2\\}-[0-9]\\{2\\} [0-9:]\\{8\\} for x"
             candidate))
    (should (string-match-p " ↳ " candidate))
    (should (eq (get-text-property 0 'face candidate)
                'ezf-history-date-face))
    (should (equal (get-text-property 0 'consult--candidate candidate)
                   command))))

(provide 'ezf-test)
;;; ezf-test.el ends here

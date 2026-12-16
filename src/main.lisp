(in-package #:notecards.main)

(defun entry-point ()
  (sb-ext:disable-debugger)
  ;; Image dumping snapshots defparameter defaults and UIOP's build-time TMPDIR (/build).
  ;; Re-run UIOP image restore hooks so uiop:*temporary-directory* honors runtime TMPDIR.
  (uiop:call-image-restore-hook)
  (uiop:setup-temporary-directory)
  (let ((url (uiop:getenv "CARTULARY_URL")))
    (when url (setf notecards.cartulary:*cartulary-url* url)))
  (sb-ext:exit :code
    (handler-case (notecards.cli:run-cli (rest sb-ext:*posix-argv*))
      (sb-sys:interactive-interrupt () (format *error-output* "~&notecards: interrupted~%") 130)
      (error (e) (format *error-output* "~&notecards: ~A~%" e) 1))))

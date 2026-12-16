(in-package #:notecards.serve)

(eval-when (:compile-toplevel :load-toplevel :execute)
  (defparameter *forbidden-ui-patterns*
    '("http://" "https://" "//cdn" "innerHTML" "outerHTML" "document.write" "eval("
      "insertAdjacentHTML" "new Function"))
  (defun read-ui-assets (dir)
    (loop for asset in '("index.html" "app.css" "app.js")
          ;; Match HTML's line-ending normalization before hashing the script.
          for text = (cl-ppcre:regex-replace-all "\\r\\n?" (uiop:read-file-string (merge-pathnames asset dir)
                                                                                 :external-format :utf-8)
                                                  (string #\Newline))
          do (dolist (pattern (append *forbidden-ui-patterns*
                                      (unless (equal asset "index.html") '("</script" "</style"))))
               (when (search pattern text :test #'char-equal) (error "Forbidden UI pattern ~S in ~A" pattern asset)))
          collect text)))

(defmacro define-ui-bundle ()
  (let ((assets (read-ui-assets (merge-pathnames "ui/" (uiop:pathname-directory-pathname
                                                        (or *compile-file-truename* *load-truename*))))))
    (flet ((digest (text)
             (cl-base64:usb8-array-to-base64-string
              (ironclad:digest-sequence :sha256 (notecards.core::utf8 text)))))
      `(progn
         (defparameter *ui-html* (assemble-ui ',assets))
         (defparameter +ui-csp+
           ,(format nil "default-src 'none'; script-src 'self' 'sha256-~A'; style-src 'self' 'sha256-~A'; img-src 'self' data:; connect-src 'self'; base-uri 'none'; frame-ancestors 'none'; form-action 'none'"
                    (digest (third assets)) (digest (second assets))))))))

(defun assemble-ui (assets)
  (destructuring-bind (html css js) assets
    (let* ((style "<!-- STYLE -->") (script "<!-- SCRIPT -->")
           (a (search style html)) (b (search script html)))
      (unless (and a b (< a b)) (error "Missing UI embedding markers"))
      (concatenate 'string (subseq html 0 a) "<style>" css "</style>"
                   (subseq html (+ a (length style)) b) "<script>" js "</script>"
                   (subseq html (+ b (length script)))))))

(define-ui-bundle)

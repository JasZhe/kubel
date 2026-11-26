(require 'package)

(defconst make-packages
  '(transient dash yaml-mode s evil))

(defun make-init ()
  (add-to-list 'load-path default-directory)
  (add-to-list 'package-archives '("melpa" . "https://melpa.org/packages/") t)
  (package-initialize))

(defun make-install-packages ()
  (make-init)
  (package-refresh-contents)
  (package-install 'package-lint)
  (dolist (pkg make-packages)
    (package-install pkg)))

(defun make-ert ()
  (make-init)
  (load-file "/kubel/kubel.el")
  (load-file "/kubel/test/kubel-test.el")
  (load-file "/kubel/test/kubel-namespace-test.el")
  (load-file "/kubel/test/kubel-resource-test.el")
  (load-file "/kubel/test/kubel-plugin-test.el")
  (load-file "/kubel/test/kubel-capabilities-test.el")
  (load-file "/kubel/test/kubel-object-actions-test.el")
  (load-file "/kubel/kubel-evil.el")
  (load-file "/kubel/test/kubel-evil-test.el")
  (ert-run-tests-batch-and-exit))

(defun make-compile ()
  (make-init)
  (setq byte-compile-error-on-warn nil)
  (batch-byte-compile))

(defun make-lint ()
  (make-init)
  (require 'package-lint)
  (setq package-lint-batch-fail-on-warnings t)
  (package-lint-batch-and-exit))

(provide 'make)
;;; make.el ends here

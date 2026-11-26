;;; kubel-object-actions-test.el --- Inspector and ad hoc action tests -*- lexical-binding: t; -*-

;;; Commentary:
;; Mock prompts and execution; no kubectl calls.

;;; Code:
(require 'ert)
(require 'kubel)

(defmacro kubel-object-test--session (&rest body)
  "Run BODY with one selected CRD instance, without network execution."
  (declare (indent 0))
  `(save-window-excursion
     (with-temp-buffer
       (kubel-mode)
       (setq kubel-context "ctx" kubel-namespace "default" kubel-resource "widgets.example.com"
             kubel-all-namespaces t
             tabulated-list-format [("NAMESPACE" 12 t) ("NAME" 20 t)]
             tabulated-list-entries '((("team" . "sample") ["team" "sample"])))
       (tabulated-list-init-header)
       (tabulated-list-print)
       (goto-char (point-min))
       (let ((kubel-kubectl "kubectl") (kubel-capability-checks t)
             (kubel--capability-cache (make-hash-table :test #'equal)))
         (cl-letf (((symbol-function 'kubel--completion-exec)
                    (lambda (&rest _) (ert-fail "Unexpected discovery request")))
                   ((symbol-function 'kubel--exec-async)
                    (lambda (&rest _) (ert-fail "Unexpected command execution"))))
           ,@body)))))

(defun kubel-object-test--seed ()
  "Seed resource discovery including an unfamiliar subresource and verb."
  (let ((entry (kubel--capability-entry 'resources)))
    (setf (kubel--capability-entry-fetched-at entry) (float-time)
          (kubel--capability-entry-data entry)
          '((:resource "widgets.example.com" :name "widgets" :api-version "example.com/v1"
             :kind "Widget" :namespaced t :aliases ("wd" "widgets" "widgets.example.com")
             :verbs ("get" "patch" "frobnicate")))))
  (let ((entry (kubel--capability-entry "example.com/v1")))
    (setf (kubel--capability-entry-fetched-at entry) (float-time)
          (kubel--capability-entry-data entry)
          '(t ((name . "widgets/unfamiliar") (verbs . ("get" "customize")))))))

(ert-deftest kubel-object-snapshot-captures-row-and-execution-settings ()
  (kubel-object-test--session
    (kubel-object-test--seed)
    (let ((scope (kubel--capture-object-scope)))
      (should (equal (plist-get scope :target) "widgets.example.com/sample"))
      (should (equal (plist-get scope :namespace) "team"))
      (should (equal (plist-get scope :path) "/apis/example.com/v1/namespaces/team/widgets/sample"))
      (setq kubel-context "changed" kubel-namespace "different")
      (kubel--call-with-object-scope
       scope (lambda ()
               (should (equal kubel-context "ctx"))
               (should (equal (kubel--effective-namespace) "team"))))
      (should (equal kubel-context "changed"))
      (goto-char (point-max))
      (let ((inhibit-read-only t)) (delete-region (point-min) (point-max)))
      (should-error (kubel--capture-object-scope) :type 'user-error)
      (should-not (plist-get (kubel--capture-object-scope t) :name)))))

(ert-deftest kubel-object-placeholder-expansion-preserves-argv-boundaries ()
  (let ((scope '(:name "a b;$(literal)" :target "widgets/a b;$(literal)"
                :type "widgets" :namespace "team" :context "ctx" :path "/apis/x/v1/widgets/a")))
    (should (equal (kubel--expand-object-arguments
                    '("--object={name}" "{target}" "{namespace}" "{context}" "{path}/custom") scope)
                   '("--object=a b;$(literal)" "widgets/a b;$(literal)" "team" "ctx"
                     "/apis/x/v1/widgets/a/custom")))
    (should-error (kubel--expand-object-arguments '("{name}") nil) :type 'user-error)
    (should (equal (kubel--expand-object-arguments '("{unknown}" "{type}") scope)
                   '("{unknown}" "widgets")))))

(ert-deftest kubel-object-command-explicit-scope-and-separator ()
  (let ((scope '(:kubectl "kubectl" :context "ctx" :namespace "team")))
    (should (equal (kubel--object-command '("get" "widgets/sample") scope)
                   '("kubectl" "--context" "ctx" "-n" "team" "get" "widgets/sample")))
    (should (equal (kubel--object-command '("get" "widgets/sample" "--context=else" "-nother") scope)
                   '("kubectl" "get" "widgets/sample" "--context=else" "-nother")))
    (should (equal (kubel--object-command '("exec" "pods/p" "--" "echo" "-nother") scope)
                   '("kubectl" "--context" "ctx" "-n" "team"
                     "exec" "pods/p" "--" "echo" "-nother")))))

(ert-deftest kubel-object-ad-hoc-command-needs-no-registry-entry ()
  (kubel-object-test--session
    (let ((directory default-directory) preview launched)
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (&rest _)
                   ;; Simulate a refresh/context change while choosing the command.
                   (setq kubel-context "elsewhere" kubel-resource "pods")
                   "Kubectl command"))
                ((symbol-function 'read-from-minibuffer)
                 (lambda (&rest _) "frobnicate {target} --data '{\"name\":\"{name}\"}'"))
                ((symbol-function 'yes-or-no-p)
                 (lambda (prompt) (setq preview prompt) t))
                ((symbol-function 'kubel--ensure-action)
                 (lambda (&rest _) (ert-fail "Ad hoc commands must not require a registry entry")))
                ((symbol-function 'kubel--exec-async)
                 (lambda (_process args readonly _callback command)
                   (should readonly)
                   (should (equal default-directory directory))
                   (should (equal (kubel--effective-namespace) "team"))
                   (should (equal kubel-resource "widgets.example.com"))
                   (setq launched command)
                   (should (equal args (nthcdr 5 command))))))
        (kubel-run-object-command)
        (should (string-match-p "frobnicate" preview))
        (should (equal launched '("kubectl" "--context" "ctx" "-n" "team" "frobnicate"
                                  "widgets.example.com/sample" "--data" "{\"name\":\"sample\"}")))
        (should (equal kubel-context "elsewhere"))))))

(ert-deftest kubel-object-command-cancellation-and-invalid-input-do-not-execute ()
  (kubel-object-test--session
    (let ((scope (kubel--capture-object-scope)))
      (dolist (input '("" "get 'unfinished" "get {path}" "get {target}"))
        (cl-letf (((symbol-function 'read-from-minibuffer) (lambda (&rest _) input))
                  ((symbol-function 'yes-or-no-p) (lambda (&rest _) nil)))
          (condition-case nil (kubel--prompt-object-command scope) (user-error nil))))
      (cl-letf (((symbol-function 'read-from-minibuffer)
                 (lambda (&rest _) (signal 'quit nil))))
        (let (aborted)
          (condition-case nil (kubel--prompt-object-command scope) (quit (setq aborted t)))
          (should aborted))))))

(ert-deftest kubel-object-plugin-selector-gets-captured-object ()
  (kubel-object-test--session
    (let (captured)
      (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) "Kubectl plugin"))
                ((symbol-function 'kubel-run-plugin) (lambda (scope) (setq captured scope))))
        (kubel-run-object-command)
        (should (equal (plist-get captured :name) "sample"))
        (should (equal (plist-get captured :namespace) "team"))))))

(ert-deftest kubel-object-plugin-placeholder-command-and-confirmation ()
  (kubel-object-test--session
    (switch-to-buffer (current-buffer))
    (let ((scope (kubel--capture-object-scope)) command preview)
      (cl-letf (((symbol-function 'read-from-minibuffer)
                 (lambda (&rest _) "destroy {name} 1"))
                ((symbol-function 'yes-or-no-p) (lambda (text) (setq preview text) t))
                ((symbol-function 'kubel--exec-async)
                 (lambda (_name _args _readonly _callback argv) (setq command argv))))
        (kubel--plugin-prompt '("cnpg")
                             "  --context string\n  -n, --namespace string\n" scope)
        (should (string-match-p "sample" preview))
        (should (equal command '("kubectl" "cnpg" "destroy" "sample" "1"
                                 "--context" "ctx" "--namespace" "team")))))))

(ert-deftest kubel-object-inspector-shows-unknown-verbs-and-subresources ()
  (kubel-object-test--session
    (kubel-object-test--seed)
    (let (inspector)
      (unwind-protect
          (progn
            (kubel-inspect-capabilities)
            (setq inspector (current-buffer))
            (should (derived-mode-p 'kubel-capabilities-mode))
            (should buffer-read-only)
            (should (string-match-p "frobnicate" (buffer-string)))
            (should (string-match-p "widgets/unfamiliar: get, customize" (buffer-string)))
            (should (string-match-p "/apis/example.com/v1/namespaces/team/widgets/sample/unfamiliar"
                                    (buffer-string)))
            (should (equal (plist-get (kubel--capture-object-scope) :name) "sample"))
            (should (eq (lookup-key kubel-capabilities-mode-map (kbd "a")) 'kubel-run-object-command))
            (should (eq (lookup-key kubel-capabilities-mode-map (kbd "g")) 'kubel-capabilities-refresh)))
        (when (buffer-live-p inspector) (kill-buffer inspector))))))

(ert-deftest kubel-object-inspector-refreshes-without-polling-or-changing-target ()
  (kubel-object-test--session
    (let ((source (current-buffer)) inspector refreshed)
      (unwind-protect
          (cl-letf (((symbol-function 'kubel--refresh-capabilities)
                     (lambda (&optional force) (setq refreshed force))))
            (kubel-inspect-capabilities)
            (setq inspector (current-buffer))
            (should (string-match-p "metadata is unknown" (buffer-string)))
            (with-current-buffer source
              (kubel-object-test--seed)
              (setq kubel-resource "pods" kubel-context "elsewhere"))
            (run-hook-with-args 'kubel--capability-updated-hook
                                (plist-get kubel--capabilities-scope :key))
            (should (string-match-p "frobnicate" (buffer-string)))
            (should (equal (plist-get kubel--capabilities-scope :name) "sample"))
            (should (equal (plist-get kubel--capabilities-scope :path)
                           "/apis/example.com/v1/namespaces/team/widgets/sample"))
            (kubel-capabilities-refresh)
            (should refreshed))
        (when (buffer-live-p inspector) (kill-buffer inspector))))))

(ert-deftest kubel-object-api-path-never-guesses-namespace ()
  (let ((metadata '(:api-version "v1" :name "pods" :namespaced t)))
    (should-not (kubel--object-api-path metadata nil "p"))
    (should-not (kubel--object-api-path metadata "" "p"))
    (should (equal (kubel--object-api-path '(:api-version "v1" :name "nodes") nil "worker")
                   "/api/v1/nodes/worker"))))

(ert-deftest kubel-object-inspection-works-with-discovery-disabled ()
  (kubel-object-test--session
    (let ((kubel-capability-checks nil) inspector)
      (unwind-protect
          (progn (kubel-inspect-capabilities)
                 (setq inspector (current-buffer))
                 (should (string-match-p "queries are disabled" (buffer-string)))
                 (should (string-match-p "Run ad hoc command/plugin" (buffer-string))))
        (when (buffer-live-p inspector) (kill-buffer inspector))))))

(ert-deftest kubel-object-plugin-discovery-retains-original-object-and-scope ()
  (kubel-object-test--session
    (let (discovered captured)
      (cl-letf (((symbol-function 'kubel--plugin-query)
                 (lambda (command _origin done)
                   (if (member "list" command) (setq discovered done)
                     (should (equal command '("kubectl" "cnpg" "--help")))
                     (should (equal (kubel--effective-namespace) "team"))
                     (funcall done 0 "help" ""))))
                ((symbol-function 'completing-read) (lambda (&rest _) "cnpg"))
                ((symbol-function 'run-at-time)
                 (lambda (_time _repeat fn &rest args) (apply fn args)))
                ((symbol-function 'kubel--plugin-prompt)
                 (lambda (_plugin _help scope)
                   (should (equal kubel-context "ctx"))
                   (setq captured scope))))
        (kubel-run-plugin)
        (setq kubel-context "other" kubel-resource "pods" kubel-kubectl "different-kubectl")
        (funcall discovered 0 "/tmp/kubectl-cnpg\n" "")
        (should (equal (plist-get captured :name) "sample"))
        (should (equal (plist-get captured :target) "widgets.example.com/sample"))
        (should (equal (plist-get captured :namespace) "team"))
        (should (equal kubel-context "other"))))))

(provide 'kubel-object-actions-test)
;;; kubel-object-actions-test.el ends here

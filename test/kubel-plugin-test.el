;;; kubel-plugin-test.el --- Plugin launcher tests -*- lexical-binding: t; -*-

;;; Commentary:
;; Exercise metadata and execution with local mock processes, never kubectl.

;;; Code:
(require 'ert)
(require 'cl-lib)
(require 'kubel)

(defconst kubel-plugin-test--help
  "Usage:\n  kubectl cnpg [command]\n\nCluster administration:\n  destroy     Destroy an instance\n  status      Show status\n\nFlags:\n  -h, --help             Help\n\nGlobal Flags:\n      --context string   Context\n  -n, --namespace string Namespace\n")

(defun kubel-plugin-test--wait (process)
  "Wait for mock PROCESS to exit, including its sentinel."
  (let ((deadline (+ (float-time) 3)))
    (while (and (process-live-p process) (< (float-time) deadline))
      (accept-process-output nil 0.02))
    (accept-process-output nil 0.02)
    (should-not (process-live-p process))))

(defmacro kubel-plugin-test--deftest (name &rest body)
  "Define isolated plugin test NAME with BODY."
  (declare (indent 1))
  `(ert-deftest ,name ()
     (let ((kubel-kubectl "kubectl")
           (kubel-plugin-inherit-context-namespace t))
       ,@body)))

(kubel-plugin-test--deftest kubel-plugin-discovery-paths-warnings-and-nested-names
  (should
   (equal (kubel--plugin-names
           (concat "The following kubectl-compatible plugins are available:\n"
                   "/opt/krew/bin/kubectl-cnpg\n"
                   "/opt/plugin dir/kubectl-foo-bar_baz\n"
                   "  - warning: duplicate\n"
                   "/other/kubectl-cnpg\n"))
          '(("cnpg") ("foo" "bar-baz")))))

(kubel-plugin-test--deftest kubel-plugin-help-and-completion-protocols
  (should (equal (kubel--plugin-help-candidates kubel-plugin-test--help)
                 '("destroy" "status" "--help" "--context" "--namespace")))
  (should (equal (kubel--plugin-completion-candidates
                  "destroy\tDestroy instance\nstatus\tStatus\n:4\n")
                 '("destroy" "status")))
  (dolist (output '("oops\n:1\n" "*.yaml\n:8\n" "dir\n:16\n" "not completion"))
    (should-not (kubel--plugin-completion-candidates output))))

(kubel-plugin-test--deftest kubel-plugin-argv-quotes-empty-and-shell-metacharacters
  (should (equal (mapcar #'car (kubel--plugin-words
                               "destroy 'cluster name' \"\" a\\ b '$(touch /tmp/no)' ;"))
                 '("destroy" "cluster name" "" "a b" "$(touch /tmp/no)" ";")))
  (should-error (kubel--plugin-words "'unfinished") :type 'user-error)
  (should-error (kubel--plugin-words "trailing\\") :type 'user-error)
  (should (equal (mapcar #'car (kubel--plugin-words "'unfinished" t))
                 '("unfinished"))))

(kubel-plugin-test--deftest kubel-plugin-scope-is-supported-explicit-and-after-plugin
  (let ((kubel-kubectl "kubectl")
        (kubel-plugin-inherit-context-namespace t)
        (scope '(:context "ctx" :namespace "matrix")))
    (should (equal (kubel--plugin-command '("cnpg") '("destroy" "matrix-db" "1")
                                          kubel-plugin-test--help scope)
                   '("kubectl" "cnpg" "destroy" "matrix-db" "1"
                     "--context" "ctx" "--namespace" "matrix")))
    (should (equal (kubel--plugin-command '("foo" "bar") '("--" "-n" "literal")
                                          kubel-plugin-test--help scope)
                   '("kubectl" "foo" "bar" "--context" "ctx"
                     "--namespace" "matrix" "--" "-n" "literal")))
    (should-not (kubel--plugin-scope-args "No Kubernetes flags here" scope nil))
    (dolist (args '(("--context=other" "-nelse")
                    ("--context" "other" "-n" "else")
                    ("--context=other" "--namespace=else")
                    ("--context=other" "--all-namespaces")
                    ("--context=other" "-A")))
      (should-not (kubel--plugin-scope-args kubel-plugin-test--help scope args)))
    (let ((kubel-plugin-inherit-context-namespace nil))
      (should-not (kubel--plugin-scope-args kubel-plugin-test--help scope nil)))))

(kubel-plugin-test--deftest kubel-plugin-protocol-completion-is-async-and-cached
  (with-temp-buffer
    (let ((cache (make-hash-table :test #'equal)) callback commands)
      (cl-letf (((symbol-function 'kubel--plugin-query)
                 (lambda (command _origin done)
                   (push command commands) (setq callback done))))
        (should-not (kubel--plugin-completions
                     "destroy mat" '("cnpg") "" nil cache (current-buffer)))
        (should (equal (car commands) '("kubectl" "__complete" "cnpg" "destroy" "mat")))
        (funcall callback 0 "matrix-db\tCluster\n:0\n" "")
        (should (equal (kubel--plugin-completions
                        "destroy mat" '("cnpg") "" nil cache (current-buffer))
                       '("destroy matrix-db")))
        (should (= (length commands) 1))))))

(kubel-plugin-test--deftest kubel-plugin-help-fallback-for-nested-command
  (with-temp-buffer
    (let ((cache (make-hash-table :test #'equal)) callbacks commands)
      (cl-letf (((symbol-function 'kubel--plugin-query)
                 (lambda (command _origin done)
                   (push command commands) (push done callbacks))))
        (kubel--plugin-completions "destroy " '("cnpg") "" nil cache (current-buffer))
        (funcall (pop callbacks) 0 ":0\n" "")
        (should (equal (car commands) '("kubectl" "cnpg" "destroy" "--help")))
        (funcall (pop callbacks) 0 "Flags:\n      --keep-pvc   Keep data\n" "")
        (should (equal (kubel--plugin-completions
                        "destroy " '("cnpg") "" nil cache (current-buffer))
                       '("destroy --keep-pvc")))))))

(kubel-plugin-test--deftest kubel-plugin-help-never-places-help-after-separator
  (with-temp-buffer
    (let ((cache (make-hash-table :test #'equal)) callbacks commands)
      (cl-letf (((symbol-function 'kubel--plugin-query)
                 (lambda (command _origin done)
                   (push command commands) (push done callbacks))))
        (kubel--plugin-completions "exec -- ls " '("foo") "" nil cache (current-buffer))
        (funcall (pop callbacks) 1 "" "no completion")
        (should (equal (car commands) '("kubectl" "foo" "exec" "--help")))))))

(kubel-plugin-test--deftest kubel-plugin-query-timeout-and-output-cleanup
  (with-temp-buffer
    (let* ((kubel-plugin-query-timeout 0.05) (status nil)
          (process (kubel--plugin-query
                    '("sh" "-c" "sleep 2") (current-buffer)
                    (lambda (code _out _err) (setq status code)))))
      (kubel-plugin-test--wait process)
      (should-not (eq status 0))
      (should-not (buffer-live-p (process-buffer process))))))

(kubel-plugin-test--deftest kubel-plugin-preview-cancel-does-not-run
  (save-window-excursion
    (with-temp-buffer
      (let (preview)
        (cl-letf (((symbol-function 'read-from-minibuffer)
                   (lambda (&rest _) "destroy matrix-db 1"))
                  ((symbol-function 'yes-or-no-p)
                   (lambda (prompt) (setq preview prompt) nil))
                  ((symbol-function 'kubel--exec-async)
                   (lambda (&rest _) (ert-fail "Cancelled command ran"))))
          (kubel--plugin-prompt '("cnpg") kubel-plugin-test--help
                                '(:context "ctx" :namespace "matrix"))
          (should (string-match-p "cnpg destroy matrix-db 1" preview))
          (should (string-match-p "--namespace matrix" preview)))))))

(kubel-plugin-test--deftest kubel-plugin-async-run-preserves-argv-stderr-and-directory
  (save-window-excursion
    (with-temp-buffer
      (kubel-mode)
      (setq kubel-context "ctx" kubel-namespace "ns" kubel-selector "app=foo")
      (let* ((origin (current-buffer))
             (directory default-directory)
             (command '("sh" "-c" "printf '%s' \"$1\"; printf warning >&2" "_" "$(no-shell)"))
             (process (kubel--exec-async "kubel-test-plugin" '("fake") t nil command))
             (output (process-buffer process)))
        (unwind-protect
            (progn
              (should (equal (process-command process) command))
              (with-current-buffer origin (should kubel--activity-processes))
              (kubel-plugin-test--wait process)
              (with-current-buffer output
                (should (equal default-directory directory))
                (should (equal (buffer-string) "$(no-shell)warning"))
                (should-not kubel--activity-processes)))
          (when (buffer-live-p output) (kill-buffer output)))))))

(kubel-plugin-test--deftest kubel-plugin-launcher-discovers-without-context-or-selector
  (with-temp-buffer
    (kubel-mode)
    (setq kubel-context "ctx" kubel-namespace "matrix" kubel-selector "app=foo")
    (let (command callback)
      (cl-letf (((symbol-function 'kubel--plugin-query)
                 (lambda (argv _origin done) (setq command argv callback done))))
        (kubel-run-plugin)
        (should (equal command '("kubectl" "plugin" "list")))
        (should callback)
        (should kubel--plugin-prompt-token)))))

(kubel-plugin-test--deftest kubel-plugin-all-namespace-row-scope-and-stale-request
  (save-window-excursion
    (with-temp-buffer
      (kubel-mode)
      (setq kubel-context "ctx" kubel-namespace "default" kubel-all-namespaces t
            tabulated-list-format [("NAMESPACE" 12 t) ("NAME" 20 t)]
            tabulated-list-entries '((("matrix" . "matrix-db-1") ["matrix" "matrix-db-1"])))
      (tabulated-list-init-header)
      (tabulated-list-print)
      (goto-char (point-min))
      (let ((token (list 'test)) query-count)
        (setq kubel--plugin-prompt-token token)
        (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) "cnpg"))
                  ((symbol-function 'kubel--plugin-query)
                   (lambda (&rest _)
                     (setq query-count (1+ (or query-count 0)))
                     (should (equal (kubel--effective-namespace) "matrix")))))
          (kubel--plugin-ready (current-buffer) token '(("cnpg")) "")
          (should (= query-count 1))
          (kubel--plugin-ready (current-buffer) (list 'stale) '(("cnpg")) "")
          (should (= query-count 1)))))))

(kubel-plugin-test--deftest kubel-plugin-full-launcher-flow
  (save-window-excursion
    (with-temp-buffer
      (kubel-mode)
      (setq kubel-context "ctx" kubel-namespace "matrix" kubel-selector "app=ignore")
      (let ((original (symbol-function 'make-process)) commands launched output)
        (cl-letf (((symbol-function 'make-process)
                   (lambda (&rest spec)
                     (let* ((argv (plist-get spec :command))
                            (script
                             (cond
                              ((equal (cdr argv) '("plugin" "list"))
                               "printf '/tmp/kubectl-cnpg\\n'")
                              ((equal (cdr argv) '("cnpg" "--help"))
                               (concat "printf '%s' " (shell-quote-argument kubel-plugin-test--help)))
                              (t (setq launched t)
                                 "printf 'done'; printf ' log' >&2"))))
                       (push argv commands)
                       (let ((process (apply original
                                             (plist-put spec :command (list "sh" "-c" script)))))
                         (when launched (setq output (process-buffer process)))
                         process))))
                  ((symbol-function 'completing-read) (lambda (&rest _) "cnpg"))
                  ((symbol-function 'read-from-minibuffer)
                   (lambda (&rest _) "destroy matrix-db 1"))
                  ((symbol-function 'yes-or-no-p) (lambda (&rest _) t)))
          (unwind-protect
              (progn
                (kubel-run-plugin)
                (let ((deadline (+ (float-time) 3)))
                  (while (and (not launched) (< (float-time) deadline))
                    (accept-process-output nil 0.02)))
                (should launched)
                (when (get-buffer-process output)
                  (kubel-plugin-test--wait (get-buffer-process output)))
                (should (equal (reverse commands)
                               '(("kubectl" "plugin" "list")
                                 ("kubectl" "cnpg" "--help")
                                 ("kubectl" "cnpg" "destroy" "matrix-db" "1"
                                  "--context" "ctx" "--namespace" "matrix"))))
                (with-current-buffer output
                  (should (equal (buffer-string) "done log"))))
            (when (buffer-live-p output) (kill-buffer output))))))))

(kubel-plugin-test--deftest kubel-plugin-deferred-prompts-wait-for-minibuffer
  (with-temp-buffer
    (let ((token (list 'test)) timer-callback prompted)
      (setq kubel--plugin-prompt-token token)
      (cl-letf (((symbol-function 'active-minibuffer-window) (lambda () t))
                ((symbol-function 'run-at-time)
                 (lambda (_delay _repeat fn &rest args)
                   (setq timer-callback (cons fn args))))
                ((symbol-function 'kubel--plugin-prompt)
                 (lambda (&rest _) (setq prompted t))))
        (kubel--plugin-arguments-ready (current-buffer) token '("cnpg") "" nil)
        (should-not prompted)
        (should (eq (car timer-callback) #'kubel--plugin-arguments-ready))
        (setq kubel--plugin-prompt-token nil)
        (apply (car timer-callback) (cdr timer-callback))
        (should-not prompted)))))

(kubel-plugin-test--deftest kubel-plugin-help-scroll-targets-side-window
  (save-window-excursion
    (let ((source (generate-new-buffer " *plugin-input-test*"))
          (help (generate-new-buffer " *plugin-help-test*")))
      (unwind-protect
          (progn
            (switch-to-buffer source)
            (insert "destroy matrix-db 1")
            (with-current-buffer help
              (dotimes (i 200) (insert (format "Help line %d\n" i)))
              (goto-char (point-min)))
            (let* ((origin-window (selected-window))
                   (help-window
                    (display-buffer-in-side-window
                     help '((side . bottom) (window-height . 0.3))))
                   (input-point (point)))
              (setq-local kubel--plugin-help-window help-window)
              (setq-local kubel--plugin-help-buffer help)
              (should (window-parameter help-window 'window-side))
              (let ((start (window-start help-window)))
                (kubel-plugin-scroll-help-up 3)
                (should (> (window-start help-window) start))
                (let ((scrolled (window-start help-window)))
                  (kubel-plugin-scroll-help-down 3)
                  (should (< (window-start help-window) scrolled))))
              (kubel-plugin-scroll-help-up)
              (let ((start (window-start help-window)))
                (kubel-plugin-scroll-help-down)
                (should (< (window-start help-window) start)))
              ;; Reaching an edge must not exit the argument prompt.
              (set-window-start help-window 1)
              (set-window-point help-window 1)
              (kubel-plugin-scroll-help-down)
              (should (eq (selected-window) origin-window))
              (should (eq (current-buffer) source))
              (should (= (point) input-point))
              (should (equal (buffer-string) "destroy matrix-db 1"))
              (set-window-buffer help-window source)
              (should-error (kubel-plugin-scroll-help-up) :type 'user-error)
              (delete-window help-window)
              (should-error (kubel-plugin-scroll-help-up) :type 'user-error)))
        (kill-buffer source)
        (kill-buffer help)))))

(kubel-plugin-test--deftest kubel-plugin-help-scrolling-map-preserves-input-bindings
  (let ((map (make-composed-keymap kubel-plugin-arguments-map minibuffer-local-map)))
    (should (eq (lookup-key map (kbd "C-v")) #'kubel-plugin-scroll-help-up))
    (should (eq (lookup-key map (kbd "M-v")) #'kubel-plugin-scroll-help-down))
    (should (eq (lookup-key map (kbd "TAB")) #'completion-at-point))
    (should (equal (lookup-key map (kbd "<up>"))
                   (lookup-key minibuffer-local-map (kbd "<up>"))))
    (let (scrolled)
      (cl-letf (((symbol-function 'kubel--plugin-scroll-help)
                 (lambda (down lines) (setq scrolled (list down lines)))))
        (call-interactively (lookup-key map (kbd "M-n")))
        (should (equal scrolled '(nil 3)))
        (call-interactively (lookup-key map (kbd "M-p")))
        (should (equal scrolled '(t 3)))))))

(kubel-plugin-test--deftest kubel-plugin-prompt-installs-help-target-locally
  (save-window-excursion
    (with-temp-buffer
      (let ((original-tab (lookup-key minibuffer-local-map (kbd "TAB"))))
        (cl-letf (((symbol-function 'read-from-minibuffer)
                   (lambda (&rest _)
                     (with-temp-buffer
                       (use-local-map minibuffer-local-map)
                       (run-hooks 'minibuffer-setup-hook)
                       (should (window-live-p kubel--plugin-help-window))
                       (should (equal (buffer-name (window-buffer kubel--plugin-help-window))
                                      "*kubel-plugin-help*"))
                       (should (eq minibuffer-scroll-window kubel--plugin-help-window))
                       (should (eq (key-binding (kbd "C-v")) #'kubel-plugin-scroll-help-up)))
                     "status matrix-db"))
                  ((symbol-function 'yes-or-no-p) (lambda (&rest _) nil)))
          (kubel--plugin-prompt '("cnpg") "Help text" nil)
          (should (equal original-tab (lookup-key minibuffer-local-map (kbd "TAB")))))))))

(kubel-plugin-test--deftest kubel-plugin-help-closes-on-prompt-exit
  (dolist (exit '(accept quit error))
    (save-window-excursion
      (with-temp-buffer
        (switch-to-buffer (current-buffer))
        (let (help-window previewed caught)
          (cl-letf (((symbol-function 'read-from-minibuffer)
                     (lambda (&rest _)
                       (setq help-window (get-buffer-window "*kubel-plugin-help*"))
                       (should (window-live-p help-window))
                       (pcase exit
                         ('quit (signal 'quit nil))
                         ('error (error "Prompt failed"))
                         (_ "status matrix-db"))))
                    ((symbol-function 'yes-or-no-p)
                     (lambda (&rest _)
                       (setq previewed t)
                       (should-not (get-buffer-window "*kubel-plugin-help*"))
                       nil)))
            (condition-case err
                (kubel--plugin-prompt '("cnpg") "Plugin help" nil)
              (quit (setq caught 'quit))
              (error (setq caught (error-message-string err))))
            (should (equal caught (pcase exit ('quit 'quit) ('error "Prompt failed"))))
            (should (eq previewed (eq exit 'accept)))
            (should-not (get-buffer-window "*kubel-plugin-help*"))
            (should (buffer-live-p (get-buffer "*kubel-plugin-help*")))))))))

(kubel-plugin-test--deftest kubel-plugin-help-cleanup-preserves-repurposed-window
  (save-window-excursion
    (with-temp-buffer
      (switch-to-buffer (current-buffer))
      (let ((other (generate-new-buffer " *plugin-unrelated*")) help-window)
        (unwind-protect
            (cl-letf (((symbol-function 'read-from-minibuffer)
                       (lambda (&rest _)
                         (setq help-window (get-buffer-window "*kubel-plugin-help*"))
                         (set-window-buffer help-window other)
                         (signal 'quit nil))))
              (condition-case nil
                  (kubel--plugin-prompt '("cnpg") "Plugin help" nil)
                (quit nil))
              (should (window-live-p help-window))
              (should (eq (window-buffer help-window) other)))
          (kill-buffer other))))))

(kubel-plugin-test--deftest kubel-plugin-help-cleanup-allows-already-closed-window
  (save-window-excursion
    (with-temp-buffer
      (switch-to-buffer (current-buffer))
      (cl-letf (((symbol-function 'read-from-minibuffer)
                 (lambda (&rest _)
                   (delete-window (get-buffer-window "*kubel-plugin-help*"))
                   (signal 'quit nil))))
        (let (caught)
          (condition-case nil
              (kubel--plugin-prompt '("cnpg") "Plugin help" nil)
            (quit (setq caught t)))
          (should caught)
          (should-not (get-buffer-window "*kubel-plugin-help*")))))))

(provide 'kubel-plugin-test)
;;; kubel-plugin-test.el ends here

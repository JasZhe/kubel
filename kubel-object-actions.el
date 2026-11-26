;;; kubel-object-actions.el --- Inspect and invoke object capabilities -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Inspect advertised API operations and prepare ad hoc kubectl/plugin commands.
;; Discovery is not a command schema; commands are always previewed explicitly.

;;; Code:
(require 'kubel-capabilities)
(require 'button)
(require 'seq)
(require 'url-util)

(defvar kubel-context)
(defvar kubel-namespace)
(defvar kubel-resource)
(defvar kubel-kubectl)
(defvar kubel--namespace-override)
(declare-function kubel-mode "kubel")
(declare-function kubel--effective-namespace "kubel")
(declare-function kubel--get-resource-under-cursor "kubel")
(declare-function kubel--plugin-words "kubel" (input &optional partial))
(declare-function kubel-run-plugin "kubel" (&optional scope))

(declare-function kubel--completion-cache-key "kubel")
(declare-function kubel--resource-target "kubel" (&optional name type))
(declare-function kubel--exec-async "kubel" (process-name args &optional readonly callback command))

(defvar kubel-object-command-history nil
  "History of ad hoc kubectl command templates, without the executable name.")

(defvar-local kubel--capabilities-scope nil
  "Object and execution configuration captured by this inspector.")

(defun kubel--object-api-path (metadata namespace name)
  "Return METADATA's object endpoint using NAMESPACE and NAME."
  (when (and metadata
             (or (not (plist-get metadata :namespaced))
                 (and namespace (not (string-empty-p namespace)))))
    (let ((version (plist-get metadata :api-version)))
      (concat (if (string-match-p "/" version) "/apis/" "/api/") version
              (when (plist-get metadata :namespaced)
                (concat "/namespaces/" (url-hexify-string namespace)))
              "/" (plist-get metadata :name) "/"
              (if name (url-hexify-string name) "<name>")))))

(defun kubel--capture-object-scope (&optional allow-empty)
  "Capture the object at point and its execution configuration.
ALLOW-EMPTY permits inspecting a type without an object row."
  (let* ((saved (and (derived-mode-p 'kubel-capabilities-mode)
                     kubel--capabilities-scope))
         (name (if saved (plist-get saved :name)
                 (when (and (derived-mode-p 'kubel-mode) (tabulated-list-get-id))
                   (kubel--get-resource-under-cursor)))))
    (unless (or name allow-empty) (user-error "No object at point"))
    (or saved
        (let* ((namespace (kubel--effective-namespace))
               (metadata (kubel--capability-resource))
               (type (or (plist-get metadata :resource) kubel-resource)))
          (list :name name :type type :namespace namespace :context kubel-context
                :target (when name (kubel--resource-target name type))
                :path (kubel--object-api-path metadata namespace name)
                :key (kubel--completion-cache-key) :kubectl kubel-kubectl
                :directory default-directory :environment (copy-sequence process-environment)
                :exec-path (copy-sequence exec-path))))))

(defun kubel--call-with-object-scope (scope function)
  "Call FUNCTION using the captured object and execution settings in SCOPE."
  (let ((kubel-context (plist-get scope :context))
        (kubel-namespace (plist-get scope :namespace))
        (kubel--namespace-override (plist-get scope :namespace))
        (kubel-resource (plist-get scope :type))
        (kubel-kubectl (or (plist-get scope :kubectl) kubel-kubectl))
        (default-directory (or (plist-get scope :directory) default-directory))
        (process-environment (or (plist-get scope :environment) process-environment))
        (exec-path (or (plist-get scope :exec-path) exec-path)))
    (funcall function)))

(defun kubel--expand-object-arguments (args scope)
  "Expand object placeholders in ARGS using captured SCOPE.
Expand after tokenization so each argument remains one argv element."
  (let ((values `(("{target}" . ,(plist-get scope :target))
                  ("{name}" . ,(plist-get scope :name))
                  ("{type}" . ,(plist-get scope :type))
                  ("{namespace}" . ,(plist-get scope :namespace))
                  ("{context}" . ,(plist-get scope :context))
                  ("{path}" . ,(plist-get scope :path)))))
    (mapcar
     (lambda (arg)
       (replace-regexp-in-string
        "{\\(?:target\\|name\\|type\\|namespace\\|context\\|path\\)}"
        (lambda (placeholder)
          (or (cdr (assoc placeholder values))
              (user-error "No value for %s; select an object or refresh discovery" placeholder)))
        arg t t)) args)))

(defun kubel--object-command (args scope)
  "Build kubectl argv for ARGS in SCOPE, respecting explicit scope flags."
  (let* ((separator (member "--" args))
         (options (if separator (butlast args (length separator)) args))
         (context (plist-get scope :context)) (namespace (plist-get scope :namespace)))
    (append
     (list (or (plist-get scope :kubectl) kubel-kubectl))
     (when (and context (not (string-empty-p context))
                (not (seq-some (lambda (arg) (string-match-p "\\`--context\\(?:=\\|\\'\\)" arg))
                               options)))
       (list "--context" context))
     (when (and namespace (not (string-empty-p namespace))
                (not (seq-some
                      (lambda (arg)
                        (string-match-p "\\`\\(?:-n.*\\|--namespace\\(?:=\\|\\'\\)\\|--all-namespaces\\(?:=\\|\\'\\)\\|-A\\'\\)" arg))
                      options)))
       (list "-n" namespace))
     args)))

(defun kubel--prompt-object-command (scope)
  "Read, preview and run an ad hoc kubectl command for captured SCOPE."
  (let* ((input (read-from-minibuffer
                 (format "kubectl for %s ({target}/{name}/{path}): " (plist-get scope :target))
                 "get {target} -o yaml" nil nil 'kubel-object-command-history))
         (args (kubel--expand-object-arguments
                (mapcar #'car (kubel--plugin-words input)) scope)))
    (unless args (user-error "Enter a kubectl command without the kubectl prefix"))
    (let ((command (kubel--object-command args scope)))
      (when (yes-or-no-p (format "Run %s? " (mapconcat #'shell-quote-argument command " ")))
        (kubel--call-with-object-scope
         scope (lambda ()
                 (kubel--exec-async "kubel-object-command" args t nil command)))))))

(defun kubel-run-object-command (&optional scope)
  "Prepare an ad hoc command or plugin invocation for the object at point.
No action registration is needed.  Capture object, namespace and execution
settings before prompting, then preview the full argv before execution.
SCOPE is an optional previously captured object for inspector buttons."
  (interactive)
  (let* ((scope (or scope (kubel--capture-object-scope)))
         (choice (completing-read (format "Action on %s: " (plist-get scope :target))
                                  '("Kubectl command" "Kubectl plugin") nil t)))
    (kubel--call-with-object-scope
     scope (lambda ()
             (if (equal choice "Kubectl plugin")
                 (kubel-run-plugin scope)
               (kubel--prompt-object-command scope))))))

(defun kubel--capability-status (endpoint)
  "Describe the discovery cache state for ENDPOINT."
  (let ((entry (kubel--capability-entry endpoint)))
    (cond ((processp (kubel--capability-entry-process entry)) "loading")
          ((kubel--capability-entry-retry-after entry) "unavailable; retry delayed")
          ((kubel--capability-data endpoint) "cached")
          ((kubel--capability-entry-fetched-at entry) "expired or empty")
          (t "not yet discovered"))))

(defun kubel--render-capabilities ()
  "Render discovery and action support for this inspector's captured scope."
  (let* ((scope kubel--capabilities-scope)
         (metadata (kubel--capability-resource))
         (version (plist-get metadata :api-version))
         (group (and version (kubel--capability-data version)))
         (name (plist-get metadata :name))
         (position (point))
         (inhibit-read-only t))
    (when metadata
      (setq kubel--capabilities-scope
            (plist-put scope :path (kubel--object-api-path metadata kubel-namespace
                                                          (plist-get scope :name)))))
    (erase-buffer)
    (insert (format "Capabilities: %s\nContext: %s   Namespace: %s\n\n"
                    (or (plist-get scope :target) (plist-get scope :type))
                    (or kubel-context "current") (or kubel-namespace "default")))
    (insert "g refreshes discovery; a prepares a command or plugin; q closes this view.\n"
            "These are API capabilities, not your user's permissions.\n\n")
    (insert-text-button "Refresh discovery" 'follow-link t
                        'action (lambda (_) (kubel-capabilities-refresh)))
    (when (plist-get scope :name)
      (insert "   ")
      (insert-text-button "Run ad hoc command/plugin" 'follow-link t
                          'action (lambda (_) (kubel-run-object-command))))
    (insert (format "\n\nResource discovery: %s\n" (kubel--capability-status 'resources)))
    (unless kubel-capability-checks
      (insert "Capability queries are disabled by kubel-capability-checks.\n"))
    (if (not metadata)
        (insert "Resource metadata is unknown; actions remain usable. Refresh to retry.\n")
      (insert (format "Resource: %s\nKind: %s\nAPI version: %s\nScope: %s\nAliases: %s\nVerbs: %s\n"
                      (plist-get metadata :resource) (plist-get metadata :kind) version
                      (if (plist-get metadata :namespaced) "namespaced" "cluster")
                      (string-join (plist-get metadata :aliases) ", ")
                      (string-join (plist-get metadata :verbs) ", ")))
      (insert (format "Object API path: %s\n\nSubresource discovery: %s\n"
                      (or (kubel--object-api-path metadata kubel-namespace (plist-get scope :name))
                          "unknown; set an explicit namespace")
                      (kubel--capability-status version)))
      (if (not group) (insert "Subresources are unknown.\n")
        (let ((subresources
               (cl-remove-if-not
                (lambda (item) (string-prefix-p (concat name "/") (alist-get 'name item)))
                (cdr group))))
          (if (not subresources) (insert "No subresources advertised.\n")
            (dolist (sub subresources)
              (insert (format "  %s: %s\n    %s/%s\n"
                              (alist-get 'name sub) (string-join (alist-get 'verbs sub) ", ")
                              (or (kubel--object-api-path metadata kubel-namespace (plist-get scope :name))
                                  "<object API path; namespace unspecified>")
                              (substring (alist-get 'name sub) (1+ (length name))))))))))
    (insert "\nKnown Kubel actions\n")
    (dolist (action kubel--object-actions)
      (insert (format "  %-15s %s\n" (car action) (kubel--action-state (car action)))))
    (insert "\nDiscovery does not define CLI syntax or request bodies for unfamiliar operations.\n"
            "Use an installed plugin's help, or enter a kubectl command template.\n"
            "Placeholders: {target}, {name}, {type}, {namespace}, {context}, {path}.\n"
            "Examples: get {target} -o yaml; get --raw '{path}/scale'.\n"
            "In plugin arguments: destroy {name} 1 (for CNPG).\n"
            "Every ad hoc invocation shows the full command for confirmation.\n")
    (goto-char (min position (point-max)))))

(defun kubel-capabilities-refresh ()
  "Refresh this inspector's discovery and redraw as requests complete."
  (interactive)
  (kubel--refresh-capabilities t)
  (kubel--render-capabilities))

(defun kubel--capabilities-updated (key)
  "Redraw open inspectors for the updated execution configuration KEY."
  (dolist (buffer (buffer-list))
    (with-current-buffer buffer
      (when (and (derived-mode-p 'kubel-capabilities-mode)
                 (equal key (plist-get kubel--capabilities-scope :key)))
        (kubel--render-capabilities)))))

(defvar kubel-capabilities-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "g") #'kubel-capabilities-refresh)
    (define-key map (kbd "a") #'kubel-run-object-command)
    (define-key map (kbd "n") #'next-line)
    (define-key map (kbd "p") #'previous-line)
    map)
  "Keymap for the capability inspector; inherits scrolling and quit keys.")

(define-derived-mode kubel-capabilities-mode special-mode "Kubel-Capabilities"
  "Read-only API discovery and object action information."
  (setq-local truncate-lines nil))

(defun kubel-inspect-capabilities ()
  "Inspect the type at point, including unfamiliar verbs and subresources.
Show cached data immediately and update the view asynchronously."
  (interactive)
  (let* ((scope (kubel--capture-object-scope t))
         (buffer (get-buffer-create
                  (format "*kubel-capabilities:%s:%s:%s*" (plist-get scope :context)
                          (plist-get scope :namespace) (plist-get scope :type)))))
    (with-current-buffer buffer
      (kubel-capabilities-mode)
      (setq kubel--capabilities-scope scope)
      (setq-local kubel-context (plist-get scope :context))
      (setq-local kubel-namespace (plist-get scope :namespace))
      (setq-local kubel-resource (plist-get scope :type))
      (setq-local kubel-kubectl (plist-get scope :kubectl))
      (setq-local default-directory (plist-get scope :directory))
      (setq-local process-environment (plist-get scope :environment))
      (setq-local exec-path (plist-get scope :exec-path))
      (kubel--render-capabilities)
      (kubel--refresh-capabilities)
      (kubel--render-capabilities))
    (pop-to-buffer buffer)))

(add-hook 'kubel--capability-updated-hook #'kubel--capabilities-updated)

(provide 'kubel-object-actions)
;;; kubel-object-actions.el ends here

;;; kubel-capabilities.el --- Discover object action support -*- lexical-binding: t; -*-

;; Copyright (C) 2026
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; API discovery describes capabilities, not the current user's authorization.
;; Missing, failed, ambiguous or stale discovery must not deny an operation.

;;; Code:
(require 'cl-lib)
(require 'json)
(require 'subr-x)

(defvar kubel-resource)
(defvar kubel-context)
(defvar kubel-kubectl)
(defvar kubel-resource-cache-ttl)
(defvar kubel-resource-cache-retry-delay)
(defvar kubel-resource-request-timeout)
(declare-function kubel--completion-cache-key "kubel")
(declare-function kubel--cache-fresh-p "kubel" (timestamp ttl))
(declare-function kubel--completion-exec "kubel" (command origin label callback))
(declare-function kubel--append-to-process-buffer "kubel" (str))
(declare-function kubel--resource-target "kubel" (&optional name type))
(declare-function kubel--exec-async "kubel" (process-name args &optional readonly callback command))

(defcustom kubel-capability-checks t
  "Use cached discovery to disable unsupported object actions.
This does not check user permissions.  Unknown capabilities remain usable.
Nil disables capability queries and guards, for troubleshooting."
  :type 'boolean
  :group 'kubel)

(cl-defstruct (kubel--capability-entry (:constructor kubel--make-capability-entry))
  data fetched-at retry-after process)

(defvar kubel--capability-updated-hook nil
  "Hook run with an execution configuration key after discovery completes.")

(defvar kubel--capability-cache (make-hash-table :test #'equal)
  "Discovery entries keyed by execution configuration and discovery endpoint.")

(defconst kubel--object-actions
  '((details :command ("get") :verbs ("get"))
    (describe :command ("describe") :verbs ("get"))
    (edit :command ("get") :verbs ("get" "patch"))
    (delete :command ("delete") :verbs ("delete"))
    (scale :command ("scale") :subresource "scale" :verbs ("get" "update"))
    (logs :command ("logs") :subresource "log" :verbs ("get")
          :types ("pods" "deployments.apps" "deployments.extensions"
                  "replicasets.apps" "replicasets.extensions" "statefulsets.apps"
                  "daemonsets.apps" "daemonsets.extensions" "replicationcontrollers"
                  "jobs.batch" "services"))
    (port-forward :command ("port-forward") :subresource "portforward" :verbs ("create")
                  :types ("pods" "deployments.apps" "deployments.extensions"
                          "replicasets.apps" "replicasets.extensions" "statefulsets.apps"
                          "daemonsets.apps" "daemonsets.extensions" "replicationcontrollers"
                          "jobs.batch" "services"))
    (restart :command ("rollout" "restart") :verbs ("get" "patch")
             :types ("deployments.apps" "deployments.extensions" "statefulsets.apps"
                     "daemonsets.apps" "daemonsets.extensions"))
    (history :command ("rollout" "history") :verbs ("get")
             :types ("deployments.apps" "deployments.extensions" "statefulsets.apps"
                     "daemonsets.apps" "daemonsets.extensions")))
  "Object actions, API requirements and kubectl-specific resource support.
TYPE restrictions describe kubectl client behavior, not server authorization.")

(defun kubel--capability-entry (endpoint)
  "Return cached discovery for ENDPOINT in this execution configuration."
  (let ((key (list (kubel--completion-cache-key) endpoint)))
    (or (gethash key kubel--capability-cache)
        (puthash key (kubel--make-capability-entry) kubel--capability-cache))))

(defun kubel--capability-data (endpoint)
  "Return fresh discovery for ENDPOINT, or nil if unknown or expired."
  (let ((entry (kubel--capability-entry endpoint)))
    (when (kubel--cache-fresh-p (kubel--capability-entry-fetched-at entry)
                               kubel-resource-cache-ttl)
      (kubel--capability-entry-data entry))))

(defun kubel--parse-capability-table (output)
  "Parse kubectl api-resources wide OUTPUT using its column headers."
  (let* ((lines (split-string output "\n" t))
         (header (car lines))
         (columns '("NAME" "SHORTNAMES" "APIVERSION" "NAMESPACED" "KIND" "VERBS"))
         (starts (mapcar (lambda (name)
                           (and header (string-match (concat "\\b" name "\\b") header)))
                         columns)))
    (unless (cl-every #'integerp starts)
      (error "Unrecognized api-resources wide header"))
    (mapcar
     (lambda (line)
       (let* ((fields
               (cl-loop for start in starts for end in (append (cdr starts) '(nil))
                        collect (string-trim
                                 (substring line (min start (length line))
                                            (and end (min end (length line)))))))
              (name (nth 0 fields)) (version (nth 2 fields))
              (group (when (string-match "\\`\\(.+\\)/[^/]+\\'" version)
                       (match-string 1 version)))
              (qualified (if group (concat name "." group) name)))
         (unless (and (not (string-empty-p name))
                      (member (nth 3 fields) '("true" "false")))
           (error "Malformed api-resources row"))
         (list :resource qualified :name name :api-version version
               :kind (nth 4 fields) :namespaced (equal (nth 3 fields) "true")
               :aliases (delete-dups (append (list qualified name (downcase (nth 4 fields)))
                                            (split-string (nth 1 fields) "," t)))
               :verbs (split-string (car (split-string (nth 5 fields) "]")) "[][ ,\t]+" t))))
     (cdr lines))))

(defun kubel--parse-capability-group (output)
  "Parse a raw APIResourceList OUTPUT including subresources."
  (let* ((json-object-type 'alist) (json-array-type 'list)
         (json-key-type 'symbol) (data (json-read-from-string output)))
    (unless (and (equal (alist-get 'kind data) "APIResourceList")
                 (assq 'resources data))
      (error "Expected an APIResourceList"))
    ;; An empty resource list is known data, distinct from missing discovery.
    (cons t (alist-get 'resources data))))

(defun kubel--capability-resource (&optional type)
  "Resolve TYPE or this view's resource against fresh discovery.
Ambiguous aliases return nil rather than applying another type's restrictions."
  (let* ((type (downcase (or type kubel-resource)))
         (data (kubel--capability-data 'resources))
         (exact (cl-find type data :key (lambda (item) (plist-get item :resource))
                         :test #'equal))
         (matches (cl-remove-if-not
                   (lambda (item) (member type (plist-get item :aliases))) data)))
    (or exact (when (= (length matches) 1) (car matches)))))

(defun kubel--capability-query (endpoint args parser &optional force callback)
  "Refresh ENDPOINT using ARGS and PARSER; FORCE bypasses freshness/retry delay.
CALLBACK runs after success, in the originating buffer if it still exists."
  (let ((entry (kubel--capability-entry endpoint))
        (origin (current-buffer))
        (key (kubel--completion-cache-key))
        (retry-delay kubel-resource-cache-retry-delay))
    (unless (or (processp (kubel--capability-entry-process entry))
                (and (not force)
                     (or (kubel--cache-fresh-p (kubel--capability-entry-fetched-at entry)
                                               kubel-resource-cache-ttl)
                         (and (kubel--capability-entry-retry-after entry)
                              (< (float-time) (kubel--capability-entry-retry-after entry))))))
      (setf (kubel--capability-entry-process entry)
            (kubel--completion-exec
             (append (list kubel-kubectl)
                     (when (and kubel-context (not (string-empty-p kubel-context)))
                       (list "--context" kubel-context))
                     (list (concat "--request-timeout=" kubel-resource-request-timeout)) args)
             origin "Discovering object actions"
             (lambda (status output errors)
               (setf (kubel--capability-entry-process entry) nil)
               (condition-case err
                   (progn
                     (unless (equal status 0) (error "%s" (string-trim errors)))
                     (let ((data (funcall parser output)))
                       (setf (kubel--capability-entry-data entry) data
                             (kubel--capability-entry-fetched-at entry) (float-time)
                             (kubel--capability-entry-retry-after entry) nil))
                     (when (and callback (buffer-live-p origin))
                       (with-current-buffer origin (funcall callback))))
                 (error
                  (setf (kubel--capability-entry-retry-after entry)
                        (+ (float-time) retry-delay))
                  (kubel--append-to-process-buffer
                   (format "Capability discovery unavailable; unknown actions remain usable: %s"
                           (error-message-string err)))))
               (run-hook-with-args 'kubel--capability-updated-hook key)))))))

(defun kubel--refresh-capability-group (&optional force)
  "Refresh this view's group/version metadata, optionally FORCE."
  (when-let* ((metadata (kubel--capability-resource)))
    (let* ((version (plist-get metadata :api-version))
           (path (concat (if (string-match-p "/" version) "/apis/" "/api/") version)))
      (kubel--capability-query version (list "get" "--raw" path)
                               #'kubel--parse-capability-group force))))

(defun kubel--refresh-capabilities (&optional force)
  "Refresh action discovery asynchronously, optionally FORCE.
Only discovery endpoints are read; no namespace or workload lists are fetched."
  (when kubel-capability-checks
    (if (and (not force) (kubel--capability-data 'resources))
        (kubel--refresh-capability-group)
      (kubel--capability-query
       'resources '("api-resources" "-o" "wide") #'kubel--parse-capability-table
       force (lambda () (kubel--refresh-capability-group force))))))

(defun kubel-refresh-capabilities ()
  "Force asynchronous rediscovery of this view's object actions.
Reopen the action menu after discovery finishes to see its updated state."
  (interactive)
  (kubel--refresh-capabilities t))

(defun kubel--action-state (action &optional type)
  "Return supported, unsupported or unknown for ACTION on TYPE.
Discovery describes server capabilities, never the user's permissions."
  (let* ((spec (cdr (assq action kubel--object-actions)))
         (metadata (and kubel-capability-checks (kubel--capability-resource type)))
         (types (plist-get spec :types))
         (subresource (plist-get spec :subresource))
         (group-data (and metadata
                          (kubel--capability-data (plist-get metadata :api-version))))
         (resource (plist-get metadata :resource))
         (verbs (plist-get spec :verbs)))
    (cond
     ((or (not kubel-capability-checks) (not metadata)) 'unknown)
     ((and types (not (member resource types))) 'unsupported)
     ;; Workload conveniences operate on related pods; the parent's verbs
     ;; cannot describe that operation.  Kubectl checks actual permissions.
     ((and types subresource (not (equal resource "pods"))) 'supported)
     (subresource
      (if (not group-data) 'unknown
        (let* ((name (concat (plist-get metadata :name) "/" subresource))
               (sub (cl-find name (cdr group-data)
                             :key (lambda (item) (alist-get 'name item)) :test #'equal)))
          (if (and sub (cl-every (lambda (verb) (member verb (alist-get 'verbs sub))) verbs))
              'supported 'unsupported))))
     ((cl-every (lambda (verb) (member verb (plist-get metadata :verbs))) verbs) 'supported)
     (t 'unsupported))))

(defun kubel--action-enabled-p (action)
  "Return non-nil unless ACTION is known to be unsupported in this view."
  (not (eq (kubel--action-state action) 'unsupported)))

(defun kubel--ensure-action (action &optional type)
  "Reject a known unsupported ACTION for TYPE, without checking authorization."
  (when (eq (kubel--action-state action type) 'unsupported)
    (user-error "%s does not support %s" (or type kubel-resource) action)))

(defun kubel--run-object-action (action name args &optional readonly callback type)
  "Run registered ACTION on NAME with ARGS, READONLY and CALLBACK.
TYPE defaults to this view's resource; scope is captured by the async runner."
  (kubel--ensure-action action type)
  (let* ((spec (cdr (assq action kubel--object-actions)))
         (target (kubel--resource-target name type)))
    (unless spec (error "Unknown object action: %s" action))
    (kubel--exec-async (format "kubel - %s - %s" action target)
                       (append (plist-get spec :command) (list target) args)
                       readonly callback)))

(provide 'kubel-capabilities)
;;; kubel-capabilities.el ends here

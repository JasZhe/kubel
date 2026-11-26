;;; kubel-capabilities-test.el --- Capability discovery tests -*- lexical-binding: t; -*-

;;; Commentary:
;; Fixture discovery and local shell processes only; never invoke kubectl.

;;; Code:
(require 'ert)
(require 'cl-lib)
(require 'kubel)

(defconst kubel-capabilities-test--table
  (concat
   (format "%-24s %-12s %-24s %-12s %-16s %s\n"
           "NAME" "SHORTNAMES" "APIVERSION" "NAMESPACED" "KIND" "VERBS")
   (mapconcat
    (lambda (row) (apply #'format "%-24s %-12s %-24s %-12s %-16s %s" row))
    '(("deployments" "deploy" "apps/v1" "true" "Deployment" "[get list patch update delete]")
      ("widgets" "wd" "example.com/v1" "true" "Widget" "[get list patch update delete]")
      ("configmaps" "cm" "v1" "true" "ConfigMap" "[get list watch]")
      ("services" "svc" "v1" "true" "Service" "[get list patch delete]")
      ("pods" "po" "v1" "true" "Pod" "[get list patch delete]")
      ("nodes" "no" "v1" "false" "Node" "[get list patch delete]")) "\n") "\n"))

(defconst kubel-capabilities-test--group
  "{\"kind\":\"APIResourceList\",\"groupVersion\":\"example.com/v1\",\"resources\":[{\"name\":\"widgets\",\"verbs\":[\"get\",\"patch\"]},{\"name\":\"widgets/scale\",\"verbs\":[\"get\",\"update\",\"patch\"]}]}")

(defmacro kubel-capabilities-test--session (&rest body)
  "Run BODY in an isolated capability session."
  (declare (indent 0))
  `(with-temp-buffer
     (kubel-mode)
     (setq kubel-context "ctx" kubel-namespace "team" kubel-resource "widgets.example.com")
     (let ((kubel-kubectl "kubectl")
           (kubel-capability-checks t)
           (kubel--capability-cache (make-hash-table :test #'equal))
           (kubel-resource-cache-ttl 300)
           (kubel-resource-cache-retry-delay 30)
           (kubel-use-namespace-list 'off))
       ,@body)))

(defun kubel-capabilities-test--seed (endpoint data &optional age)
  "Cache DATA for ENDPOINT, AGE seconds old."
  (let ((entry (kubel--capability-entry endpoint)))
    (setf (kubel--capability-entry-data entry) data
          (kubel--capability-entry-fetched-at entry) (- (float-time) (or age 0)))))

(defun kubel-capabilities-test--seed-table ()
  "Cache the resource table fixture."
  (kubel-capabilities-test--seed 'resources
                                (kubel--parse-capability-table kubel-capabilities-test--table)))

(ert-deftest kubel-capabilities-aliases-scope-and-verbs ()
  (kubel-capabilities-test--session
    (kubel-capabilities-test--seed-table)
    (dolist (alias '("widgets.example.com" "widgets" "Widget" "wd"))
      (should (equal (plist-get (kubel--capability-resource alias) :resource)
                     "widgets.example.com")))
    (should-not (plist-get (kubel--capability-resource "nodes") :namespaced))
    (should (eq (kubel--action-state 'details "cm") 'supported))
    (should (eq (kubel--action-state 'delete "cm") 'unsupported))
    (should (eq (kubel--action-state 'edit "cm") 'unsupported))
    (should (eq (kubel--action-state 'logs "cm") 'unsupported))
    (should (eq (kubel--action-state 'port-forward "svc") 'supported))
    (should (eq (kubel--action-state 'restart "deploy") 'supported))
    (should (eq (kubel--action-state 'restart "pods") 'unsupported))))

(ert-deftest kubel-capabilities-custom-scale-and-subresource-verbs ()
  (kubel-capabilities-test--session
    (kubel-capabilities-test--seed-table)
    (should (eq (kubel--action-state 'scale) 'unknown))
    (kubel-capabilities-test--seed "example.com/v1"
                                  (kubel--parse-capability-group kubel-capabilities-test--group))
    (should (eq (kubel--action-state 'scale "wd") 'supported))
    (should (eq (kubel--action-state 'logs "wd") 'unsupported))
    (kubel-capabilities-test--seed "example.com/v1"
                                  '(t ((name . "widgets/scale") (verbs . ("get")))))
    (should (eq (kubel--action-state 'scale) 'unsupported))
    (kubel-capabilities-test--seed "example.com/v1" '(t))
    (should (eq (kubel--action-state 'scale) 'unsupported))))

(ert-deftest kubel-capabilities-pod-subresources ()
  (kubel-capabilities-test--session
    (kubel-capabilities-test--seed-table)
    (kubel-capabilities-test--seed "v1"
                                  '(t ((name . "pods/log") (verbs . ("get")))
                                      ((name . "pods/portforward") (verbs . ("create")))))
    (should (eq (kubel--action-state 'logs "pods") 'supported))
    (should (eq (kubel--action-state 'port-forward "pods") 'supported))
    (should (eq (kubel--action-state 'scale "pods") 'unsupported))))

(ert-deftest kubel-capabilities-stale-missing-and-disabled-are-unknown ()
  (kubel-capabilities-test--session
    (should (eq (kubel--action-state 'delete) 'unknown))
    (kubel-capabilities-test--seed-table)
    (kubel-capabilities-test--seed 'resources
                                  (kubel--capability-data 'resources) 301)
    (should (eq (kubel--action-state 'delete "cm") 'unknown))
    (should (kubel--action-enabled-p 'delete))
    (kubel-capabilities-test--seed-table)
    (let ((kubel-capability-checks nil))
      (should (eq (kubel--action-state 'delete "cm") 'unknown))
      (cl-letf (((symbol-function 'kubel--completion-exec)
                 (lambda (&rest _) (ert-fail "Disabled checks must not query"))))
        (kubel--refresh-capabilities)))))

(ert-deftest kubel-capabilities-ambiguous-alias-is-unknown ()
  (kubel-capabilities-test--session
    (kubel-capabilities-test--seed
     'resources '((:resource "widgets.one.io" :aliases ("wd"))
                  (:resource "widgets.two.io" :aliases ("wd"))))
    (should-not (kubel--capability-resource "wd"))
    (should (eq (kubel--action-state 'delete "wd") 'unknown))))

(ert-deftest kubel-capabilities-dispatch-and-guards-preserve-scope ()
  (kubel-capabilities-test--session
    (kubel-capabilities-test--seed-table)
    (kubel-capabilities-test--seed "example.com/v1"
                                  (kubel--parse-capability-group kubel-capabilities-test--group))
    (setq kubel-resource "wd" kubel-all-namespaces t
          kubel--selected-items '(("alpha" . "same") ("beta" . "same")))
    (let ((origin (current-buffer)) commands
          (output (generate-new-buffer " *kubel-capability-output*")))
      (unwind-protect
          (cl-letf (((symbol-function 'kubel--exec-async)
                     (lambda (_name args &rest _)
                       (push (append (kubel--get-context-namespace) args) commands)
                       (set-buffer output)))
                    ((symbol-function 'transient-args) (lambda (_) nil)))
            (kubel-delete-resource)
            (should (equal (reverse commands)
                           '(("--context" "ctx" "-n" "alpha" "delete" "widgets.example.com/same")
                             ("--context" "ctx" "-n" "beta" "delete" "widgets.example.com/same"))))
            (set-buffer origin)
            (setq kubel-resource "configmaps" commands nil)
            (should-error (kubel-delete-resource) :type 'user-error)
            (should-not commands))
        (kill-buffer output)))))

(ert-deftest kubel-capabilities-cache-respects-execution-configuration ()
  (kubel-capabilities-test--session
    (let ((entry (kubel--capability-entry 'resources)))
      (let ((kubel-namespace "other") (kubel-use-namespace-list 'auto))
        (should (eq entry (kubel--capability-entry 'resources))))
      (let ((kubel-context "other"))
        (should-not (eq entry (kubel--capability-entry 'resources)))))))

(ert-deftest kubel-capabilities-discovery-is-asynchronous-cached-and-scoped ()
  (kubel-capabilities-test--session
    (let ((original (symbol-function 'make-process)) commands)
      (cl-letf (((symbol-function 'make-process)
                 (lambda (&rest args)
                   (let ((command (plist-get args :command)))
                     (push command commands)
                     (apply original
                            (plist-put args :command
                                       (list "sh" "-c"
                                             (concat "sleep 0.03; printf %s "
                                                     (shell-quote-argument
                                                      (if (member "api-resources" command)
                                                          kubel-capabilities-test--table
                                                        kubel-capabilities-test--group))))))))))
        (kubel--refresh-capabilities)
        (kubel--refresh-capabilities)
        (should (= (length commands) 1))
        (should (eq (kubel--action-state 'scale) 'unknown))
        (let ((deadline (+ (float-time) 3)))
          (while (and (< (float-time) deadline)
                      (not (eq (kubel--action-state 'scale) 'supported)))
            (accept-process-output nil 0.02)))
        (should (eq (kubel--action-state 'scale) 'supported))
        (should (equal (reverse commands)
                       '(("kubectl" "--context" "ctx" "--request-timeout=30s" "api-resources" "-o" "wide")
                         ("kubectl" "--context" "ctx" "--request-timeout=30s" "get" "--raw" "/apis/example.com/v1"))))
        (kubel--refresh-capabilities)
        (should (= (length commands) 2))))))

(ert-deftest kubel-capabilities-forbidden-discovery-does-not-disable-actions ()
  (kubel-capabilities-test--session
    (let ((original (symbol-function 'make-process)) (requests 0))
      (cl-letf (((symbol-function 'make-process)
                 (lambda (&rest args)
                   (setq requests (1+ requests))
                   (apply original (plist-put args :command
                                              '("sh" "-c" "printf Forbidden >&2; exit 1"))))))
        (kubel--refresh-capabilities)
        (let ((deadline (+ (float-time) 3)))
          (while (and (process-live-p (kubel--capability-entry-process
                                      (kubel--capability-entry 'resources)))
                      (< (float-time) deadline))
            (accept-process-output nil 0.02)))
        (should (kubel--capability-entry-retry-after (kubel--capability-entry 'resources)))
        (should (eq (kubel--action-state 'delete) 'unknown))
        (should (kubel--action-enabled-p 'delete))
        (kubel--refresh-capabilities)
        (should (= requests 1))
        (kubel-refresh-capabilities)
        (should (= requests 2))
        (let ((process (kubel--capability-entry-process (kubel--capability-entry 'resources))))
          (while (process-live-p process) (accept-process-output nil 0.02)))))))

(ert-deftest kubel-capabilities-malformed-discovery-is-rejected ()
  (should-error (kubel--parse-capability-table "not a resource table"))
  (should-error (kubel--parse-capability-group "{}")))

(ert-deftest kubel-capabilities-menus-use-the-same-predicates ()
  (kubel-capabilities-test--session
    (kubel-capabilities-test--seed-table)
    (setq kubel-resource "configmaps")
    (dolist (menu '(kubel-help-popup kubel-evil-help-popup))
      (let* ((suffix (transient-get-suffix menu "p"))
             (predicate (plist-get (cdr suffix) :inapt-if)))
        (should predicate)
        (should (funcall predicate))
        (let ((kubel-resource "services"))
          (should-not (funcall predicate))))))
  (let (requested setup)
    (cl-letf (((symbol-function 'kubel--refresh-capabilities)
               (lambda (&rest _) (setq requested t)))
              ((symbol-function 'transient-setup)
               (lambda (prefix &rest _) (setq setup prefix))))
      (kubel-help-popup)
      (should requested)
      (should (eq setup 'kubel-help-popup)))))

(ert-deftest kubel-capabilities-subresource-failure-is-unknown ()
  (kubel-capabilities-test--session
    (kubel-capabilities-test--seed-table)
    (let ((original (symbol-function 'make-process)) commands)
      (cl-letf (((symbol-function 'make-process)
                 (lambda (&rest args)
                   (push (plist-get args :command) commands)
                   (apply original (plist-put args :command
                                              '("sh" "-c" "printf Forbidden >&2; exit 1"))))))
        (kubel--refresh-capabilities)
        (let ((process (kubel--capability-entry-process
                        (kubel--capability-entry "example.com/v1"))))
          (while (process-live-p process) (accept-process-output nil 0.02)))
        (should (eq (kubel--action-state 'scale) 'unknown))
        (should (kubel--action-enabled-p 'scale))
        (kubel--refresh-capabilities)
        (should (= (length commands) 1))))))

(provide 'kubel-capabilities-test)
;;; kubel-capabilities-test.el ends here

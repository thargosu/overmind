;;; overmind-test.el --- ERT tests for overmind.el -*- lexical-binding: t; -*-

;; Run: make test-elisp  (or: emacs -Q --batch -L . -l tests/overmind-test.el
;;                            -f ert-run-tests-batch-and-exit)
;;
;; agent-shell is not needed: its state variable is defined here and its
;; functions are replaced by recording stubs, which also pins down how
;; overmind relies on agent-shell's internals.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'overmind)

(defvar-local agent-shell--state nil)   ; agent-shell's buffer-local state

;;; Helpers

(defmacro overmind-test--with-shells (specs &rest body)
  "Run BODY with fake agent shells.
SPECS is a list of (VAR NAME DIR STATE) creating a buffer bound to VAR
whose agent-shell status is STATE (a symbol), cwd DIR.  The variable
`fake-states' maps buffers to states and can be changed in BODY."
  (declare (indent 1))
  `(let* ((fake-states (make-hash-table :test 'eq))
          ,@(mapcar (lambda (s)
                      `(,(car s) (let ((b (generate-new-buffer ,(nth 1 s))))
                                   (make-directory ,(nth 2 s) t)
                                   (with-current-buffer b
                                     (setq default-directory ,(nth 2 s)))
                                   (puthash b ',(nth 3 s) fake-states)
                                   b)))
                    specs)
          (all (list ,@(mapcar #'car specs))))
     (unwind-protect
         (cl-letf (((symbol-function 'agent-shell-buffers) (lambda () all))
                   ((symbol-function 'agent-shell-status)
                    (lambda (&rest args)
                      (gethash (plist-get args :shell-buffer) fake-states))))
           ,@body)
       (mapc #'kill-buffer all))))

(defun overmind-test--dir (name)
  (file-name-as-directory (expand-file-name name temporary-file-directory)))

;;; Formatting

(ert-deftest overmind-test-durations ()
  (should (equal (overmind--duration-string 30) "0m"))
  (should (equal (overmind--duration-string 600) "10m"))
  (should (equal (overmind--duration-string 7200) "2h"))
  (should (equal (overmind--duration-string 7500) "2h 5m"))
  (should (equal (overmind--duration-string (+ 86400 3 (* 3 3600))) "1d 3h"))
  (should (equal (overmind--ago (float-time)) "now"))
  (should (equal (overmind--ago (- (float-time) (* 3 86400))) "3d ago"))
  (should-not (overmind--ago nil)))

(ert-deftest overmind-test-token-format ()
  (should (equal (overmind--fmt-tokens 999) "999"))
  (should (equal (overmind--fmt-tokens 605034) "605k"))
  (should (equal (overmind--fmt-tokens 12100000) "12.1M"))
  (should (equal (overmind--fmt-cost 3.444) "$3.44"))
  (should (equal (overmind--fmt-cost 226.6) "$227"))
  (should-not (overmind--fmt-cost nil)))

(ert-deftest overmind-test-sparkline ()
  (should (equal (substring-no-properties (overmind--sparkline '(0 1 8))) "·▂█")))

;;; Usage

(ert-deftest overmind-test-usage-mode-line ()
  (let* ((now (float-time))
         (overmind--usage
          `(:agents
            ((:id "claude" :name "Claude Code" :last_active ,now
              :limits (:windows ((:label "5h" :percent 80.2)
                                 (:label "week" :percent 25)
                                 (:label "Fable week" :percent 10)
                                 (:label "Opus week" :percent 60))))
             (:id "codex" :name "Codex" :last_active ,(- now (* 30 86400))
              :limits (:windows ((:label "5h" :percent 0))))))))
    (let ((s (overmind--usage-mode-line)))
      ;; Old agents and quiet extra windows are left out.
      (should (equal (substring-no-properties s) "Claude 5h 80% · wk 25% · Opus week 60%"))
      (should (eq (get-text-property (string-match "5h" s) 'face s) 'warning)))))

(ert-deftest overmind-test-usage-keeps-limits-between-asks ()
  (let ((old '(:agents ((:id "claude" :limits (:windows ((:label "5h" :percent 9)))))))
        (new (list :agents (list (list :id "claude" :limits nil)))))
    (overmind--usage-keep-limits new old)
    (should (equal (plist-get (car (plist-get new :agents)) :limits)
                   '(:windows ((:label "5h" :percent 9)))))))

;;; Context and notes

(ert-deftest overmind-test-context-cell-note ()
  (let* ((old (- (float-time) 86400))
         (p (list :conversation (list :topic "Parser rewrite" :time old)
                  :resume (list :text "next: edge cases" :time (float-time)))))
    (should (string-match-p "✎ next: edge cases"
                            (overmind--context-cell p nil nil)))
    ;; Once the conversation moves on, its topic is shown again.
    (plist-put (plist-get p :conversation) :time (+ (float-time) 60))
    (should (string-match-p "Parser rewrite" (overmind--context-cell p nil nil)))))

;;; Permissions

(defun overmind-test--tool-call (id title)
  (cons id `((:title . ,title)
             (:permission-request-id . ,(concat "req-" id))
             (:permission-actions
              . (((:kind . "allow_once") (:option-id . "ok") (:option . "Allow"))
                 ((:kind . "reject_once") (:option-id . "no") (:option . "Reject"))
                 ((:kind . "allow_always") (:option-id . "always") (:option . "Always")))))))

(ert-deftest overmind-test-permissions ()
  (let ((shell (generate-new-buffer "shell"))
        sent interrupted)
    (unwind-protect
        (progn
          (with-current-buffer shell
            ;; agent-shell keeps the newest tool call first.
            (setq agent-shell--state
                  `((:client . fake-client)
                    (:tool-calls . (,(overmind-test--tool-call "t2" "git push")
                                    ("t-done" . ((:title . "ls")))
                                    ,(overmind-test--tool-call "t1" "rm build"))))))
          (should (equal (car (overmind--pending-permission shell)) "t1"))
          (should (equal (overmind--question-summary shell) "⚠ rm build"))
          (cl-letf (((symbol-function 'agent-shell--send-permission-response)
                     (lambda (&rest args) (push args sent)))
                    ((symbol-function 'agent-shell-interrupt)
                     (lambda (&rest _) (setq interrupted t))))
            (overmind--respond-permission shell (overmind--pending-permission shell)
                                          "allow_once")
            (should (equal (plist-get (car sent) :option-id) "ok"))
            (should (equal (plist-get (car sent) :request-id) "req-t1"))
            (should (equal (plist-get (car sent) :tool-call-id) "t1"))
            (should (eq (plist-get (car sent) :client) 'fake-client))
            (should-not interrupted)
            (overmind--respond-permission shell (overmind--pending-permission shell)
                                          "reject_once")
            (should (equal (plist-get (car sent) :option-id) "no"))
            (should interrupted)
            (should-error (overmind--respond-permission
                           shell (cons "x" '((:permission-actions . nil))) "allow_once")
                          :type 'user-error)))
      (kill-buffer shell))))

;;; Sending prompts

(ert-deftest overmind-test-deliver-sends-or-queues ()
  (let (log)
    (overmind-test--with-shells ((idle "idle" (overmind-test--dir "om-a") ready)
                                 (busy "busy" (overmind-test--dir "om-b") busy))
      (cl-letf (((symbol-function 'shell-maker-busy)
                 (lambda () (eq (gethash (current-buffer) fake-states) 'busy)))
                ((symbol-function 'agent-shell-insert)
                 (lambda (&rest a) (push (list 'insert (plist-get a :text)
                                               (plist-get a :submit))
                                         log)))
                ((symbol-function 'agent-shell-prompt-queue)
                 (lambda (p) (push (list 'queue p (buffer-name)) log))))
        (should (string-prefix-p "Sent" (overmind--deliver idle "hi")))
        (should (string-prefix-p "Queued" (overmind--deliver busy "later")))
        (should (equal (reverse log) '((insert "hi" t) (queue "later" "busy"))))))))

(ert-deftest overmind-test-project-shells-match-subdirs ()
  (let ((root (overmind-test--dir "om-proj")))
    (overmind-test--with-shells ((a "a" (concat root "sub/") ready)
                                 (b "b" (overmind-test--dir "om-proj-other") ready))
      (should (equal (overmind--project-shells (list :path root :realpath root))
                     (list a))))))

;;; Watching

(ert-deftest overmind-test-watch-notifies-and-jumps ()
  (let ((overmind--watch-states (make-hash-table :test 'eq :weakness 'key))
        (overmind--watch-seen (make-hash-table :test 'eq :weakness 'key))
        (overmind-watch-notify t)
        (overmind--watch-lighter "")
        notes)
    (overmind-test--with-shells ((a "a" (overmind-test--dir "om-wa") busy)
                                 (b "b" (overmind-test--dir "om-wb") busy)
                                 (c "c" (overmind-test--dir "om-wc") busy))
      (cl-letf (((symbol-function 'overmind--shell-time) (lambda (_) (float-time)))
                ((symbol-function 'overmind--question-summary) (lambda (_) "⚠ push"))
                ((symbol-function 'overmind--notify)
                 (lambda (title _body _buf) (push title notes)))
                ((symbol-function 'get-buffer-window) (lambda (&rest _) nil))
                ((symbol-function 'pop-to-buffer) (lambda (b) (set-buffer b))))
        (overmind--watch-tick)          ; first sight: no notification
        (should-not notes)
        (puthash b 'ready fake-states)
        (puthash c 'blocked fake-states)
        (overmind--watch-tick)
        (should (equal (sort notes #'string<) '("om-wb: your move" "om-wc needs you")))
        (should (equal (substring-no-properties overmind--watch-lighter) " ⚠1 ●1 "))
        ;; Jumps: blocked first, then the rest, cycling while repeated.
        (with-temp-buffer
          (let ((last-command nil))
            (overmind-jump)
            (should (eq (current-buffer) c))
            (setq last-command 'overmind-jump)
            (overmind-jump)
            (should (eq (current-buffer) b))
            (overmind-jump)
            (should (eq (current-buffer) c))))))))

;;; Details panel

(ert-deftest overmind-test-details-end-with-room ()
  (let ((buf (overmind--details
              (list :name "demo")
              (list :type 'permission
                    :tool-call (cons "t" '((:title . "git push")
                                           (:raw-input . ((:command . "git push")))))))))
    (with-current-buffer buf
      (should (string-suffix-p "git push\n\n\n" (buffer-string))))))

(provide 'overmind-test)
;;; overmind-test.el ends here

(ert-deftest overmind-test-add-and-remove-root ()
  "+ and - edit roots.txt through the real scanner, in a temporary HOME."
  (let* ((home (make-temp-file "om-home" t))
         (process-environment (cons (concat "HOME=" home) process-environment))
         (work (expand-file-name "work" home))
         (roots (expand-file-name ".config/overmind/roots.txt" home))
         (default-directory "/tmp/")
         messages)
    (unwind-protect
        (cl-letf (((symbol-function 'message)
                   (lambda (fmt &rest args) (push (apply #'format fmt args) messages))))
          (make-directory work)
          (should (eq t (plist-get (overmind--roots) :default)))
          (overmind-add-root work)
          (should (string-match-p "watching ~/work" (car messages)))
          (should (member "~/work" (split-string
                                    (with-temp-buffer
                                      (insert-file-contents roots) (buffer-string))
                                    "\n")))
          (should (eq :json-false (plist-get (overmind--roots) :default)))
          (overmind-remove-root "~/work")
          (should (string-match-p "stopped watching ~/work" (car messages)))
          (should-error (overmind-remove-root "~/work") :type 'user-error)
          (should-error (overmind-add-root (expand-file-name "nope" home))
                        :type 'user-error))
      (delete-directory home t))))

(ert-deftest overmind-test-local-repo-without-remote ()
  "A repo with no remote shows `local' in the ahead/behind column."
  (let* ((git (list :branch "main" :dirty 0 :untracked 0 :ahead 0 :behind 0
                    :stash 0 :remote nil))
         (p (list :name "solo" :realpath "/tmp/solo" :path "/tmp/solo"
                  :status "active" :staleness "fresh" :idle_days 0
                  :attention nil :git git))
         (cell (lambda (p) (aref (cadr (overmind--row p nil)) 4))))
    (should (equal (substring-no-properties (funcall cell p)) "local"))
    (should (get-text-property 0 'help-echo (funcall cell p)))
    (plist-put git :remote "origin")
    (should (equal (substring-no-properties (funcall cell p)) "-"))
    (plist-put git :ahead 2)
    (should (equal (substring-no-properties (funcall cell p)) "↑2"))))

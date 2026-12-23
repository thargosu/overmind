;;; overmind.el --- Supervise git projects and LLM tasks -*- lexical-binding: t; -*-

;; Author: ThArGos
;; URL: https://github.com/thargosu/overmind
;; Version: 0.1.0
;; Package-Requires: ((emacs "27.1"))
;; Keywords: tools, vc, convenience

;; This file is not part of GNU Emacs.

;; This program is free software; you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;; This program is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.

;; You should have received a copy of the GNU General Public License
;; along with this program.  If not, see <https://www.gnu.org/licenses/>.

;;; Commentary:

;; Overmind is a dashboard over all your ongoing projects.  It surveys a set
;; of monitored roots, lists every git repository, and shows at a glance what
;; needs attention: uncommitted work, unpushed commits, how long a project has
;; been idle, and recent LLM (Claude Code) task activity.
;;
;; The goal is to avoid fatigue and project staling: one buffer, sorted so the
;; things rotting with unfinished work rise to the top, with one keystroke to
;; dive into any project or to start/resume an LLM task there.
;;
;; Data comes from the bundled `overmind-scan' script (JSON on stdout), so the
;; same source can back a future web dashboard.
;;
;; Usage:  M-x overmind
;;
;; Keys in the dashboard:
;;   g    refresh            RET      jump to the project's agent-shell
;;   o    open in Dired      l        start/resume an LLM task here
;;   m    magit-status       v        see what the agent waits on, answer it
;;   y    allow permission   !        always allow      r  reply to the agent
;;   TAB  next project waiting on you     T  open the latest transcript
;;   f    toggle a details window following the row at point
;;   c    mark done          x        archive           u  reactivate
;;   t    terminal here      w        only agents waiting on you
;;   S    toggle "attention-only" / "all" view
;;   q    quit

;;; Code:

(require 'tabulated-list)
(require 'json)
(require 'subr-x)
(require 'map)
(require 'seq)
(require 'cl-lib)

;; agent-shell is optional and loaded lazily; these are only called on
;; live shells, which implies it is loaded.
(declare-function agent-shell-insert "agent-shell")
(declare-function agent-shell-interrupt "agent-shell")
(declare-function agent-shell--send-permission-response "agent-shell")
(declare-function agent-shell--make-diff-viewing-function "agent-shell")
(declare-function agent-shell-prompt-queue "agent-shell-prompt-queue")
(declare-function agent-shell-select-config "agent-shell")
(declare-function agent-shell--start "agent-shell")
(declare-function agent-shell--auto-preferred-config "agent-shell")
(declare-function shell-maker-busy "shell-maker")
(declare-function agent-shell-buffers "agent-shell")
(declare-function agent-shell "agent-shell")
(declare-function notifications-notify "notifications")

(defgroup overmind nil
  "Supervise git projects and LLM tasks."
  :group 'tools
  :prefix "overmind-")

(defcustom overmind-scan-program
  (expand-file-name "bin/overmind-scan"
                    (file-name-directory (or load-file-name buffer-file-name "")))
  "Path to the overmind-scan executable."
  :type 'file)

(defcustom overmind-pull-program
  (expand-file-name "bin/overmind-pull"
                    (file-name-directory (or load-file-name buffer-file-name "")))
  "Path to the overmind-pull executable."
  :type 'file)

(defcustom overmind-web-program
  (expand-file-name "bin/overmind-web"
                    (file-name-directory (or load-file-name buffer-file-name "")))
  "Path to the overmind-web executable."
  :type 'file)

(defcustom overmind-web-port 8787
  "Port for `overmind-web-serve'."
  :type 'integer)

(defcustom overmind-web-token nil
  "Optional access token for the web server (passed as --token)."
  :type '(choice (const :tag "None" nil) string))

(defcustom overmind-extra-roots nil
  "Additional roots to scan, passed to overmind-scan as --root arguments."
  :type '(repeat directory))

(defcustom overmind-depth 2
  "Maximum directory depth passed to overmind-scan."
  :type 'integer)

(defcustom overmind-llm-function #'overmind-llm-default
  "Function called to start/resume an LLM task in a project.
Called with one argument, the project plist.  `default-directory' is
already bound to the project path when it runs."
  :type 'function)

(defcustom overmind-live-refresh-interval 3
  "Seconds between checks of live agent-shell state, or nil to disable.
The dashboard is only redrawn when it is visible and something changed."
  :type '(choice (const :tag "Off" nil) number))

(defcustom overmind-usage-limits-interval 120
  "Minimum seconds between two requests for Claude's plan limits.
Token counts come from local logs and refresh with every scan; the plan
limits need a short request to Claude Code (bin/overmind-claude-limits)."
  :type 'integer)

(defcustom overmind-presets
  '(("commit" .
     "Review the uncommitted changes in this repository and commit them, split into logical commits with clear messages. Do not push.")
    ("commit and push" .
     "Review the uncommitted changes in this repository, commit them in logical commits with clear messages, then push the current branch to its upstream. If there is no upstream or the push is rejected, stop and tell me; never force-push.")
    ("push" .
     "Push the current branch to its upstream. If there is no upstream or the push is rejected, stop and tell me; never force-push.")
    ("pull" .
     "Pull the latest changes of the current branch with rebase. If there are conflicts, stop and show them to me instead of resolving them.")
    ("status" .
     "In a few lines, summarize this repository's state: uncommitted changes, unpushed commits, work in progress, and the obvious next step. Do not change anything.")
    ("wrap up" .
     "We are pausing this work. Commit what is in progress (a WIP commit is fine), then tell me in two lines where we stand and what the next step is."))
  "Prompts that \\[overmind-preset] sends to a project's agent, by name.
The agent still asks before running commands, as its permissions say."
  :type '(alist :key-type (string :tag "Name") :value-type (string :tag "Prompt")))

(defcustom overmind-terminal-function
  (cond ((fboundp 'vterm) (lambda () (vterm)))
        ((fboundp 'eat) (lambda () (eat)))
        (t (lambda () (ansi-term (or (bound-and-true-p explicit-shell-file-name)
                                     (getenv "SHELL") "/bin/bash")))))
  "Zero-argument function opening a terminal in `default-directory'."
  :type 'function)

;; Faces ---------------------------------------------------------------------

(defface overmind-fresh '((t :foreground "green3"))
  "Face for freshly-touched projects.")
(defface overmind-warm '((t :foreground "goldenrod"))
  "Face for projects idle a while.")
(defface overmind-stale '((t :foreground "firebrick"))
  "Face for stale projects.")
(defface overmind-dirty '((t :inherit warning))
  "Face for uncommitted/unpushed state.")
(defface overmind-llm '((t :foreground "medium purple"))
  "Face for LLM activity.")
(defface overmind-done '((t :inherit shadow :slant italic))
  "Face for completed/archived projects.")
(defface overmind-waiting '((t :inherit success :weight bold))
  "Face for projects where an LLM agent is waiting for a reply.")
(defface overmind-blocked '((t :inherit error :weight bold))
  "Face for projects where an agent is waiting on a permission prompt.")

(defface overmind-forgotten '((t :inherit overmind-stale :weight bold))
  "Face for unsaved work left untouched for days.")

(defface overmind-note '((t :inherit font-lock-doc-face))
  "Face for your own \"where I left off\" notes.")

(defvar-local overmind--attention-only nil
  "When non-nil, show only projects that need attention.")

(defvar-local overmind--show-archived nil
  "When non-nil, also show completed/archived projects.")

(defvar-local overmind--forgotten-only nil
  "When non-nil, show only projects with forgotten unsaved work.")

(defvar-local overmind--waiting-only nil
  "When non-nil, show only projects where an agent is waiting for a reply.")

(defvar-local overmind--generated nil
  "Unix time the current data was generated.")

(defconst overmind--usage-buffer "*overmind-usage*")

(defvar overmind--usage nil
  "Last `overmind-scan --usage' document (a plist), or nil.")

(defvar overmind--usage-process nil
  "The running usage scan, if any.")

(defvar overmind--usage-limits-time nil
  "When Claude's plan limits were last asked (a float time), or nil.")

;; Data ----------------------------------------------------------------------

(defvar-local overmind--scan-process nil
  "The running asynchronous overmind-scan process, if any.")

(defun overmind--scan-args ()
  "Command-line arguments for overmind-scan."
  (append (list "--depth" (number-to-string overmind-depth))
          (mapcan (lambda (r) (list "--root" (expand-file-name r)))
                  overmind-extra-roots)))

(defun overmind--parse-json ()
  "Parse the JSON document in the current buffer into a plist."
  (goto-char (point-min))
  (if (fboundp 'json-parse-buffer)
      (json-parse-buffer :object-type 'plist :array-type 'list
                         :null-object nil :false-object :json-false)
    (let ((json-object-type 'plist)
          (json-array-type 'list)
          (json-key-type 'keyword))
      (json-read))))

(defun overmind--json-process (name command callback &optional global)
  "Run COMMAND in the background; call CALLBACK with its parsed JSON output.
NAME names the process.  CALLBACK runs in the buffer current now, and
only if it is still live, unless GLOBAL: then it runs regardless.
Returns the process; deleting it cancels the callback silently."
  (let* ((origin (unless global (current-buffer)))
         (out (generate-new-buffer (format " *%s*" name)))
         (err (generate-new-buffer (format " *%s-err*" name)))
         (proc
          (make-process
           :name name :buffer out :stderr err :noquery t
           :connection-type 'pipe
           :command command
           :sentinel
           (lambda (proc _event)
             (unless (process-live-p proc)
               (unwind-protect
                   (cond
                    ;; Cancelled (e.g. by a newer run): drop silently.
                    ((eq (process-status proc) 'signal) nil)
                    ((not (zerop (process-exit-status proc)))
                     (message "%s failed (%s): %s" name
                              (process-exit-status proc)
                              (with-current-buffer err
                                (string-trim (buffer-string)))))
                    ((or global (buffer-live-p origin))
                     (let ((doc (with-current-buffer out (overmind--parse-json))))
                       (if global
                           (funcall callback doc)
                         (with-current-buffer origin
                           (funcall callback doc))))))
                 (kill-buffer out)
                 (when (buffer-live-p err) (kill-buffer err))))))))
    ;; The stderr pipe gets its own process; it must not query on exit either.
    (when-let* ((errproc (get-buffer-process err)))
      (set-process-query-on-exit-flag errproc nil))
    proc))

(defun overmind--scan-async (callback)
  "Run overmind-scan in the background; call CALLBACK with the parsed doc.
CALLBACK runs in the buffer that started the scan, if still live.  A
scan already running for this buffer is cancelled: the newest wins."
  (unless (file-executable-p overmind-scan-program)
    (user-error "overmind-scan not found or not executable: %s"
                overmind-scan-program))
  (when (process-live-p overmind--scan-process)
    (delete-process overmind--scan-process))
  (setq overmind--scan-process
        (overmind--json-process
         "overmind-scan" (cons overmind-scan-program (overmind--scan-args))
         callback)))

(defun overmind--idle-string (days)
  "Human-readable idle time from DAYS (a number or nil)."
  (cond
   ((null days) "never")
   ((< days 1) "today")
   ((< days 2) "1d")
   ((< days 60) (format "%dd" (truncate days)))
   (t (format "%dmo" (truncate (/ days 30.0))))))

(defun overmind--staleness-face (staleness)
  (pcase staleness
    ("fresh" 'overmind-fresh)
    ("warm" 'overmind-warm)
    ("stale" 'overmind-stale)
    (_ 'default)))

(defun overmind--age-string (time)
  "Short age of TIME (a Lisp timestamp or Unix seconds), or nil."
  (when time
    (let ((secs (float-time (time-subtract nil time))))
      (cond ((< secs 60) "now")
            ((< secs 3600) (format "%dm" (/ secs 60)))
            ((< secs 86400) (format "%dh" (/ secs 3600)))
            ((< secs (* 60 86400)) (format "%dd" (/ secs 86400)))
            (t (format "%dmo" (/ secs (* 30 86400))))))))

(defun overmind--ago (time)
  "\"now\" or \"3d ago\" for TIME, or nil."
  (when-let* ((age (overmind--age-string time)))
    (if (equal age "now") age (concat age " ago"))))

(defun overmind--one-line (s)
  "Collapse whitespace in S to a single line, or nil if S is empty."
  (when (and (stringp s) (not (string-empty-p (string-trim s))))
    (replace-regexp-in-string "[ \t\n\r]+" " " (string-trim s))))

(defun overmind--live (p)
  "Live agent-shell info for project P, or nil when no shell is open.
Returns a plist: :shells (lead first), :state of the lead shell
\(`blocked', `ready', `busy' or nil), :title and :time of the lead shell."
  (when-let* ((shells (overmind--project-shells p)))
    (let ((lead (car shells)))
      (list :shells shells
            :state (overmind--shell-state lead)
            :title (overmind--shell-title lead)
            :time (overmind--shell-time lead)))))

(defun overmind--disk-waiting-p (p)
  "Non-nil when P's newest recorded Claude session ended on your turn."
  (eq (plist-get (plist-get p :llm) :waiting) t))

(defun overmind--wants-you-p (p live)
  "Non-nil when an agent in project P is waiting on you.
LIVE is P's `overmind--live' info.  Live shells take precedence over the
on-disk session record."
  (if live
      (memq (plist-get live :state) '(blocked ready))
    (overmind--disk-waiting-p p)))

(defun overmind--agent-cell (p live done)
  "The Agent column for project P with LIVE info; DONE dims it."
  (let* ((state (plist-get live :state))
         (more (1- (length (plist-get live :shells))))
         (label
          (cond (live (concat (pcase state
                                ('blocked "⚠ perm")
                                ('ready "● you")
                                ('busy "◌ busy")
                                (_ "● open"))
                              (if (> more 0) (format " +%d" more) "")))
                ((overmind--disk-waiting-p p) "⏳ resume")
                (t "-"))))
    (propertize label 'face
                (cond ((eq state 'blocked) 'overmind-blocked)
                      ((eq state 'ready) 'overmind-waiting)
                      (live 'overmind-llm)
                      (done 'overmind-done)
                      ((overmind--disk-waiting-p p) 'overmind-warm)
                      (t 'overmind-done)))))

(defun overmind--recorded (p)
  "The most recent recorded conversation for project P, or nil.
The scanner picks whichever is newer of the agent-shell transcript (any
agent) and the Claude Code session store.  Returns a plist with :topic
\(what the conversation is about), :last (your last prompt), :time (Unix
seconds) and :path (the transcript file, when that is the source)."
  (when-let* ((conv (plist-get p :conversation)))
    (list :topic (overmind--one-line (plist-get conv :topic))
          :last (overmind--one-line (plist-get conv :last_prompt))
          :time (plist-get conv :time)
          :path (plist-get conv :path))))

(defun overmind--resume (p)
  "Your \"where I left off\" note for project P: (:text :time), or nil."
  (when-let* ((r (plist-get p :resume))
              (text (overmind--one-line (plist-get r :text))))
    (list :text text :time (plist-get r :time))))

(defun overmind--note-current-p (p live)
  "Non-nil if P's note is newer than its latest conversation activity.
Once the work moves on, the conversation topic is the better cue."
  (when-let* ((note (overmind--resume p)))
    (let ((activity (or (plist-get live :time)
                        (plist-get (overmind--recorded p) :time))))
      (or (null activity)
          (>= (plist-get note :time) (float-time activity))))))

(defun overmind--context-cell (p live done)
  "The Context column for P: age and topic of the latest conversation.
Prefers the live shell's title and activity time, falling back to the
newest recorded conversation.  Your own note wins while it is newer than
the conversation; a pending permission or question wins over all."
  (let* ((rec (overmind--recorded p))
         (q (and (eq (plist-get live :state) 'blocked)
                 (overmind--question-summary (car (plist-get live :shells)))))
         (note (and (not q) (overmind--note-current-p p live)
                    (overmind--resume p)))
         (title (or q
                    (and note (concat "✎ " (plist-get note :text)))
                    (overmind--one-line (plist-get live :title))
                    (plist-get rec :topic)))
         (age (overmind--age-string
               (if note
                   (plist-get note :time)
                 (or (plist-get live :time) (plist-get rec :time))))))
    (if (not title)
        (propertize "-" 'face 'overmind-done)
      (concat (propertize (format "%4s " (or age "")) 'face 'shadow)
              (propertize (truncate-string-to-width title 80 nil nil "…")
                          'face (cond (q 'overmind-blocked)
                                      (done 'overmind-done)
                                      (note 'overmind-note)
                                      (t 'default)))))))

(defun overmind--row (p live)
  "Build a tabulated-list entry (ID . VECTOR) from project plist P.
LIVE is P's `overmind--live' info."
  (let* ((git (plist-get p :git))
         (dirty (plist-get git :dirty))
         (untracked (plist-get git :untracked))
         (ahead (plist-get git :ahead))
         (behind (plist-get git :behind))
         (idle (plist-get p :idle_days))
         (staleness (plist-get p :staleness))
         ;; Agent state has its own column now; keep Status about git.
         (attention (remove "reply" (plist-get p :attention)))
         (forgotten (member "forgotten" attention))
         (dirty-str (if (or (> dirty 0) (> untracked 0))
                        (format "%d+%d?" dirty untracked) "-"))
         (ab (if (plist-get git :remote)
                 (concat (when (> ahead 0) (format "↑%d" ahead))
                         (when (> behind 0) (format "↓%d" behind)))
               (propertize "local"
                           'help-echo "No git remote: this repository exists only on this machine")))
         (status (plist-get p :status))
         (note (plist-get p :note))
         (done (not (string= status "active")))
         (name-face (if done 'overmind-done (overmind--staleness-face staleness)))
         (status-cell
          (cond
           (done (propertize (concat (upcase status)
                                     (if (and note (not (string-empty-p note)))
                                         (concat ": " note) ""))
                             'face 'overmind-done))
           (forgotten
            (propertize (concat "⚑ " (string-join (remove "forgotten" attention) ","))
                        'face 'overmind-forgotten
                        'help-echo (format "Unsaved work untouched for %s"
                                           (overmind--idle-string idle))))
           (attention (propertize (string-join attention ",") 'face 'overmind-dirty))
           (t (propertize "ok" 'face 'overmind-fresh)))))
    (list p
          (vector
           (propertize (plist-get p :name) 'face name-face)
           (overmind--agent-cell p live done)
           (or (plist-get git :branch) "?")
           (propertize dirty-str 'face (if (or done (string= dirty-str "-"))
                                           'overmind-done 'overmind-dirty))
           (propertize (if (string-empty-p ab) "-" ab)
                       'face (if (or done (string-empty-p ab)) 'overmind-done 'overmind-dirty))
           (propertize (overmind--idle-string idle)
                       'face (if done 'overmind-done (overmind--staleness-face staleness)))
           status-cell
           (overmind--context-cell p live done)))))

(defvar-local overmind--projects nil
  "Projects from the last scan (list of plists).")

(defvar-local overmind--live-signature nil
  "Live agent-shell state the dashboard was last drawn with.")

(defun overmind--live-rank (live)
  "Sort rank from LIVE info: shells needing you first, others keep order."
  (pcase (plist-get live :state)
    ('blocked 0)
    ('ready 1)
    (_ 2)))

(defun overmind--sort-key (p live)
  "Sort key for project P with LIVE info; compared by `overmind--key<'.
Agents waiting on you first, then active projects by most recent
conversation (live shell activity counts), then projects without one in
the scanner's order; completed/archived projects sink."
  (let* ((rec-time (plist-get (overmind--recorded p) :time))
         (live-time (and (plist-get live :time)
                         (float-time (plist-get live :time))))
         (time (if (and rec-time live-time) (max rec-time live-time)
                 (or live-time rec-time))))
    (list (overmind--live-rank live)
          (if (string= (plist-get p :status) "active") 0 1)
          (if time 0 1)
          (- (or time 0)))))

(defun overmind--key< (a b)
  "Lexicographic < on lists of numbers A and B."
  (cond ((null a) nil)
        ((< (car a) (car b)) t)
        ((> (car a) (car b)) nil)
        (t (overmind--key< (cdr a) (cdr b)))))

(defun overmind--render ()
  "Redraw the dashboard from the cached scan and live agent-shell state."
  (let* ((rows
          (delq nil
                (mapcar
                 (lambda (p)
                   (let* ((live (overmind--live p))
                          (active (string= (plist-get p :status) "active"))
                          (wants (overmind--wants-you-p p live)))
                     (when (and (or active overmind--show-archived live)
                                (or (not overmind--attention-only)
                                    wants
                                    (remove "reply" (plist-get p :attention)))
                                (or (not overmind--waiting-only) wants)
                                (or (not overmind--forgotten-only)
                                    (member "forgotten" (plist-get p :attention))))
                       (cons (overmind--sort-key p live) (overmind--row p live)))))
                 overmind--projects)))
         ;; `sort' is stable: ties keep the scanner's order.
         (rows (sort rows (lambda (a b) (overmind--key< (car a) (car b))))))
    (setq tabulated-list-entries (mapcar #'cdr rows))
    (setq overmind--live-signature (overmind--live-signature))
    (tabulated-list-print t)
    (overmind--update-summary (length rows) (length overmind--projects))
    (overmind--follow-update t)))

(defun overmind--refresh (&optional then)
  "Re-scan the projects in the background, then redraw the dashboard.
The current data stays on screen meanwhile.  THEN, if non-nil, is called
with no arguments after the redraw."
  (overmind--scan-async
   (lambda (doc)
     (setq overmind--generated (plist-get doc :generated))
     (setq overmind--projects (plist-get doc :projects))
     (overmind--render)
     (when then (funcall then))))
  (overmind--usage-refresh)
  (overmind--update-summary))

;; Live agent-shell state ------------------------------------------------------

(defun overmind--shell-state (buf)
  "Status of agent-shell BUF: `blocked', `ready', `busy', or nil."
  (and (fboundp 'agent-shell-status)
       (ignore-errors (agent-shell-status :shell-buffer buf))))

(defun overmind--shell-title (buf)
  "Session title of agent-shell BUF (the agent's title or first prompt)."
  (ignore-errors
    (alist-get :title
               (alist-get :session (buffer-local-value 'agent-shell--state buf)))))

(defun overmind--shell-time (buf)
  "Time of the latest prompt or agent message in agent-shell BUF."
  (and (fboundp 'agent-shell-last-activity-time)
       (ignore-errors (agent-shell-last-activity-time :shell-buffer buf))))

(defun overmind--live-signature ()
  "Snapshot of everything live that the dashboard displays."
  (cons (format-time-string "%H:%M")   ; ages in the Context column
        (when (fboundp 'agent-shell-buffers)
          (mapcar (lambda (b)
                    (list b (buffer-local-value 'default-directory b)
                          (overmind--shell-state b) (overmind--shell-title b)
                          (overmind--question-summary b)))
                  (agent-shell-buffers)))))

(defvar overmind--timer nil
  "Timer redrawing the dashboard when live agent-shell state changes.")

(defun overmind--tick ()
  "Redraw a visible dashboard whose live agent state has changed."
  (let ((buf (get-buffer "*overmind*")))
    (if (not (buffer-live-p buf))
        (progn (cancel-timer overmind--timer) (setq overmind--timer nil))
      (when (get-buffer-window buf 'visible)
        (with-current-buffer buf
          (unless (equal (overmind--live-signature) overmind--live-signature)
            (overmind--render)))
        (when (and overmind--usage-limits-time
                   (> (- (float-time) overmind--usage-limits-time)
                      overmind-usage-limits-interval))
          (overmind--usage-refresh))))))

(defun overmind--start-timer ()
  "Start the live redraw timer unless it runs already or is disabled."
  (when (and overmind-live-refresh-interval (not overmind--timer))
    (setq overmind--timer (run-with-timer overmind-live-refresh-interval
                                          overmind-live-refresh-interval
                                          #'overmind--tick))))

(defvar-local overmind--summary ""
  "Status summary shown in the mode line (counts, filters, update time).")

(defvar-local overmind--counts '(0 . 0)
  "(SHOWN . TOTAL) project counts of the last redraw.")

(defun overmind--update-summary (&optional shown total)
  "Refresh the mode-line summary; the header line keeps the column titles.
SHOWN and TOTAL default to the counts of the last redraw."
  (if shown
      (setq overmind--counts (cons shown total))
    (setq shown (car overmind--counts) total (cdr overmind--counts)))
  (setq overmind--summary
        (format "%d/%d%s%s%s%s%s · %s%s"
                shown total
                (let ((n (seq-count (lambda (p) (member "forgotten" (plist-get p :attention)))
                                    overmind--projects)))
                  (if (> n 0)
                      (propertize (format " ⚑%d" n) 'face 'overmind-forgotten
                                  'help-echo "Projects with forgotten unsaved work (F shows them)")
                    ""))
                (if overmind--attention-only " [attention]" "")
                (if overmind--forgotten-only " [forgotten]" "")
                (if overmind--waiting-only " [waiting]" "")
                (if overmind--show-archived " [+archived]" "")
                (if overmind--generated
                    (format-time-string "%H:%M:%S" overmind--generated)
                  "?")
                (if (process-live-p overmind--scan-process) " · scanning…" "")))
  (force-mode-line-update))

;; Agent usage ---------------------------------------------------------------

(defun overmind--usage-refresh (&optional force)
  "Re-read agent usage in the background, then redraw what shows it.
Claude's plan limits are asked at most every
`overmind-usage-limits-interval' seconds unless FORCE; in between, the
previous answer is kept."
  (unless (process-live-p overmind--usage-process)
    (let* ((ask (or force
                    (not overmind--usage-limits-time)
                    (> (- (float-time) overmind--usage-limits-time)
                       overmind-usage-limits-interval)))
           (args (append '("--usage") (unless ask '("--no-limits")))))
      (when ask (setq overmind--usage-limits-time (float-time)))
      (setq overmind--usage-process
            (overmind--json-process
             "overmind-usage" (cons overmind-scan-program args)
             (lambda (doc)
               (unless ask
                 (overmind--usage-keep-limits doc overmind--usage))
               (setq overmind--usage doc)
               (overmind--usage-redisplay))
             'global)))))

(defun overmind--usage-keep-limits (doc old)
  "Copy live plan limits from OLD into DOC for agents DOC lacks them for."
  (dolist (a (plist-get doc :agents))
    (unless (plist-get a :limits)
      (when-let* ((prev (seq-find (lambda (o) (equal (plist-get o :id)
                                                     (plist-get a :id)))
                                  (plist-get old :agents))))
        (plist-put a :limits (plist-get prev :limits))))))

(defun overmind--usage-redisplay ()
  "Refresh the dashboard's mode line and the usage buffer, if shown."
  (when-let* ((dash (get-buffer "*overmind*")))
    (with-current-buffer dash (overmind--update-summary)))
  (when-let* ((buf (get-buffer overmind--usage-buffer)))
    (with-current-buffer buf (overmind--usage-insert))))

(defun overmind--duration-string (secs)
  "Short duration of SECS seconds: 8m, 3h 10m, 1d 3h."
  (let ((m (/ (max 0 (round secs)) 60)))
    (cond ((< m 60) (format "%dm" m))
          ((< m 1440) (if (zerop (% m 60)) (format "%dh" (/ m 60))
                        (format "%dh %dm" (/ m 60) (% m 60))))
          (t (let ((h (/ (% m 1440) 60)))
               (if (zerop h) (format "%dd" (/ m 1440))
                 (format "%dd %dh" (/ m 1440) h)))))))

(defun overmind--limit-face (percent)
  "Face for a plan limit at PERCENT used."
  (cond ((null percent) 'shadow)
        ((>= percent 90) 'overmind-blocked)
        ((>= percent 75) 'warning)
        (t nil)))

(defun overmind--short-label (label)
  "Mode-line form of a limit window LABEL."
  (pcase label ("week" "wk") (_ label)))

(defun overmind--usage-mode-line ()
  "Compact plan limits for the mode line, e.g. \"Claude 5h 27% · wk 25%\".
Shows agents used in the last week; besides the 5-hour and weekly
windows, other windows appear only once half used."
  (let ((now (float-time)) parts)
    (dolist (a (plist-get overmind--usage :agents))
      (let ((wins (plist-get (plist-get a :limits) :windows))
            (last (plist-get a :last_active)))
        (when (and wins last (< (- now last) (* 7 86400)))
          (let ((cells
                 (delq nil
                       (mapcar
                        (lambda (w)
                          (let ((pct (plist-get w :percent))
                                (label (plist-get w :label)))
                            (when (and pct (or (member label '("5h" "week"))
                                               (>= pct 50)))
                              (propertize (format "%s %d%%" (overmind--short-label label)
                                                  (round pct))
                                          'face (overmind--limit-face pct)))))
                        wins))))
            (when cells
              (push (concat (car (split-string (plist-get a :name))) " "
                            (mapconcat #'identity cells " · "))
                    parts))))))
    (when parts
      (propertize (mapconcat #'identity (nreverse parts) "  ")
                  'help-echo "Agent plan limits; U for details"))))

(defun overmind--fmt-tokens (n)
  "Compact token count N: 605k, 12.1M."
  (cond ((null n) "-")
        ((>= n 1e9) (format "%.1fG" (/ n 1e9)))
        ((>= n 1e6) (format "%.1fM" (/ n 1e6)))
        ((>= n 1e3) (format "%dk" (round (/ n 1e3))))
        (t (format "%d" n))))

(defun overmind--fmt-cost (c)
  "Dollar amount C, or nil when unknown."
  (when c (if (< c 10) (format "$%.2f" c) (format "$%d" (round c)))))

(defun overmind--bar (fraction width)
  "A WIDTH-cell bar filled to FRACTION (0..1)."
  (let ((n (min width (max 0 (round (* (or fraction 0) width))))))
    (concat (make-string n ?█) (propertize (make-string (- width n) ?░)
                                           'face 'shadow))))

(defun overmind--sparkline (values)
  "One block character per value in VALUES, scaled to the largest."
  (let ((top (apply #'max 1e-9 values))
        (blocks "▁▂▃▄▅▆▇█"))
    (mapconcat (lambda (v)
                 (if (<= v 0) (propertize "·" 'face 'shadow)
                   (string (aref blocks (min 7 (floor (* 8 (/ v (float top)))))))))
               values "")))

(defun overmind--usage-value (row)
  "What ranks usage ROW: its API-equivalent cost, else its tokens."
  (or (plist-get row :cost) (plist-get row :tokens) 0))

(defun overmind--usage-insert-limits (limits now)
  "Insert plan LIMITS bars, NOW being the current time."
  (let ((wins (plist-get limits :windows)))
    (cond
     (wins
      (dolist (w wins)
        (let ((pct (plist-get w :percent))
              (resets (plist-get w :resets_at)))
          (insert (format "  %-12s " (plist-get w :label))
                  (overmind--bar (and pct (/ pct 100.0)) 24)
                  (propertize (format " %3s%%" (if pct (round pct) "?"))
                              'face (overmind--limit-face pct))
                  (if resets
                      (propertize (format "   resets in %s"
                                          (overmind--duration-string (- resets now)))
                                  'face 'shadow)
                    "")
                  "\n")))
      (when (equal (plist-get limits :source) "log")
        (insert (propertize
                 (format "  (from its log, %s old)\n"
                         (overmind--duration-string (- now (plist-get limits :fetched_at))))
                 'face 'shadow))))
     ((plist-get limits :error)
      (insert (propertize (format "  plan limits unavailable: %s\n"
                                  (plist-get limits :error))
                          'face 'shadow))))))

(defun overmind--usage-insert-ranking (title rows key)
  "Insert a TITLE section ranking ROWS by usage, labelled by KEY."
  (when rows
    (insert "\n  " (propertize title 'face 'bold) "\n")
    (let ((top (overmind--usage-value (car rows))))
      (dolist (r rows)
        (let ((v (overmind--usage-value r)))
          (insert (format "    %-26s " (truncate-string-to-width
                                         (or (plist-get r key) "?") 26 nil nil "…"))
                  (overmind--bar (if (> top 0) (/ v (float top)) 0) 16)
                  (format "  %7s  %s\n"
                          (or (overmind--fmt-cost (plist-get r :cost)) "")
                          (propertize (concat (overmind--fmt-tokens (plist-get r :tokens))
                                              " tok")
                                      'face 'shadow))))))))

(defun overmind--usage-insert ()
  "Render `overmind--usage' into the current buffer."
  (let ((inhibit-read-only t)
        (line (line-number-at-pos))
        (now (float-time)))
    (erase-buffer)
    (insert (propertize "Agent usage" 'face 'bold)
            (propertize
             (format "   %s   g refresh · q quit\n"
                     (if overmind--usage
                         (format-time-string "updated %H:%M:%S"
                                             (plist-get overmind--usage :generated))
                       "loading…"))
             'face 'shadow))
    (dolist (a (plist-get overmind--usage :agents))
      (let* ((limits (plist-get a :limits))
             (last (plist-get a :last_active))
             (wins (plist-get a :windows)))
        (insert "\n" (propertize (plist-get a :name) 'face 'overmind-llm)
                (propertize
                 (concat (if (plist-get limits :subscription)
                             (format " · %s" (plist-get limits :subscription))
                           "")
                         (format " · last used %s" (or (overmind--ago last) "never")))
                 'face 'shadow)
                "\n")
        (overmind--usage-insert-limits limits now)
        (cond
         ((plist-get a :note)
          (insert (propertize (format "  %s\n" (plist-get a :note)) 'face 'shadow)))
         ((not (plist-get a :daily))
          (insert (propertize "  no use in the last 30 days\n" 'face 'shadow)))
         (t
          (let ((keys '(:5h :today :7d :30d)))
            (insert (format "  %-12s " "tokens")
                    (mapconcat (lambda (k)
                                 (format "%-8s" (overmind--fmt-tokens
                                                 (plist-get (plist-get wins k) :tokens))))
                               keys " ")
                    (propertize "  (5h · today · 7d · 30d)" 'face 'shadow) "\n")
            (when (plist-get (plist-get wins :30d) :cost)
              (insert (format "  %-12s " "API value")
                      (mapconcat (lambda (k)
                                   (format "%-8s" (or (overmind--fmt-cost
                                                       (plist-get (plist-get wins k) :cost))
                                                      "-")))
                               keys " ")
                      (propertize "  what it would cost at API prices" 'face 'shadow)
                      "\n")))
          (let ((daily (plist-get a :daily)))
            (when daily
              (insert (format "  %-12s " "last 14 days")
                      (overmind--sparkline (mapcar #'overmind--usage-value daily))
                      (propertize (format "  %s → today"
                                          (substring (plist-get (car daily) :date) 5))
                                  'face 'shadow)
                      "\n")))
          (overmind--usage-insert-ranking "By project, last 7 days"
                                          (plist-get a :projects) :name)
          (overmind--usage-insert-ranking "By model, last 7 days"
                                          (plist-get a :models) :model)))))
    (goto-char (point-min))
    (forward-line (1- line))))

(defvar overmind-usage-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "g") #'overmind-usage-refresh)
    map)
  "Keymap for `overmind-usage-mode'.")

(define-derived-mode overmind-usage-mode special-mode "Overmind-Usage"
  "Major mode for the agent usage report."
  (setq-local truncate-lines t))

(defun overmind-usage-refresh ()
  "Re-read agent usage, asking for fresh plan limits."
  (interactive)
  (overmind--usage-refresh t)
  (message "Refreshing agent usage…"))

;;;###autoload
(defun overmind-usage ()
  "Show agent usage: plan limits, tokens and API value, by project and model."
  (interactive)
  (let ((buf (get-buffer-create overmind--usage-buffer)))
    (with-current-buffer buf
      (unless (derived-mode-p 'overmind-usage-mode) (overmind-usage-mode))
      (overmind--usage-insert))
    (pop-to-buffer buf)
    (overmind--usage-refresh)))

;; Current-row accessors -----------------------------------------------------

(defun overmind--current ()
  (or (tabulated-list-get-id) (user-error "No project on this line")))

(defun overmind--dir ()
  (file-name-as-directory (plist-get (overmind--current) :path)))

;; Actions -------------------------------------------------------------------

(defun overmind-dired ()
  "Open the project under point in Dired."
  (interactive)
  (dired (overmind--dir)))

(defun overmind-magit ()
  "Open `magit-status' for the project under point."
  (interactive)
  (if (fboundp 'magit-status)
      (magit-status (overmind--dir))
    (user-error "Magit is not installed")))

(defun overmind-terminal ()
  "Open a terminal in the project under point."
  (interactive)
  (let ((default-directory (overmind--dir)))
    (funcall overmind-terminal-function)))

(defun overmind-llm-default (project)
  "Default LLM launcher.
Use `agent-shell' when available, otherwise open a terminal in the
project so an LLM can be started there.  PROJECT is the project plist."
  (cond
   ((fboundp 'agent-shell) (call-interactively #'agent-shell))
   ((fboundp 'agent-shell-anthropic-start-claude-code)
    (agent-shell-anthropic-start-claude-code))
   (t
    (funcall overmind-terminal-function)
    (message "agent-shell not found; opened a terminal in %s — run your LLM there"
             (plist-get project :path)))))

(defun overmind--project-shells (project)
  "Return live agent-shell buffers running in PROJECT.
Shells waiting on you come first, then the most recently used.
A shell matches when its working directory is the project root or lies
inside it (symlinks resolved on both sides)."
  (when (fboundp 'agent-shell-buffers)
    (let ((root (file-name-as-directory
                 (file-truename (or (plist-get project :realpath)
                                    (plist-get project :path))))))
      (sort (seq-filter
             (lambda (buf)
               (let ((cwd (buffer-local-value 'default-directory buf)))
                 (and cwd
                      (string-prefix-p root (file-name-as-directory
                                             (file-truename cwd))))))
             (agent-shell-buffers))
            ;; Stable: shells needing you first, then most recently used.
            (lambda (a b)
              (< (overmind--live-rank (list :state (overmind--shell-state a)))
                 (overmind--live-rank (list :state (overmind--shell-state b)))))))))

(defun overmind--shell-label (buf)
  "Completion label for agent-shell buffer BUF: name, status, age, title."
  (let ((status (overmind--shell-state buf))
        (age (overmind--age-string (overmind--shell-time buf)))
        (title (overmind--one-line (overmind--shell-title buf))))
    (concat (buffer-name buf)
            (if status (format "  [%s]" status) "")
            (if age (format "  %s" age) "")
            (if title (format "  %s" (truncate-string-to-width title 60 nil nil "…"))
              ""))))

(defun overmind-visit ()
  "Jump to the agent discussion running in the project under point.
With several live shells, pick one (those waiting on you first).  With
none, offer to start a new agent-shell there."
  (interactive)
  (let* ((project (overmind--current))
         (name (plist-get project :name))
         (shells (overmind--project-shells project)))
    (cond
     ((null shells)
      (if (y-or-n-p (format "No agent running in %s.  Start a new agent-shell? "
                            name))
          (let ((default-directory (file-name-as-directory
                                    (plist-get project :path))))
            (if (fboundp 'agent-shell)
                (agent-shell '(4))
              (user-error "agent-shell is not installed")))
        (message "No agent started for %s" name)))
     (t
      (pop-to-buffer-same-window
       (overmind--choose-shell shells (format "Agent shell in %s: " name)))))))

(defun overmind--choose-shell (shells prompt)
  "Return the only buffer of SHELLS, or let the user pick one with PROMPT.
SHELLS are offered in their order (those waiting on you first)."
  (if (null (cdr shells))
      (car shells)
    (let* ((choices (mapcar (lambda (b) (cons (overmind--shell-label b) b))
                            shells))
           (pick (completing-read
                  prompt
                  (lambda (string pred action)
                    (if (eq action 'metadata)
                        '(metadata (display-sort-function . identity))
                      (complete-with-action action (mapcar #'car choices)
                                            string pred)))
                  nil t nil nil (caar choices))))
      (cdr (assoc pick choices)))))

;; Questions: permissions, forms, and agents waiting on your reply -----------

(defun overmind--shell-agent-state (buf)
  "The agent-shell state alist of BUF, or nil."
  (ignore-errors (buffer-local-value 'agent-shell--state buf)))

(defun overmind--pending-permission (buf)
  "Oldest pending permission request in shell BUF, as (ID . TOOL-CALL)."
  (car (last (seq-filter (lambda (entry)
                           (map-elt (cdr entry) :permission-request-id))
                         (map-elt (overmind--shell-agent-state buf) :tool-calls)))))

(defun overmind--pending-form (buf)
  "A form (elicitation) in shell BUF still waiting for an answer, or nil."
  (cdr (seq-find (lambda (entry) (eq (map-elt (cdr entry) :status) 'pending))
                 (map-elt (overmind--shell-agent-state buf) :elicitations))))

(defun overmind--question-summary (buf)
  "One line describing what shell BUF is blocked on, or nil."
  (cond ((overmind--pending-permission buf)
         (let ((tc (cdr (overmind--pending-permission buf))))
           (concat "⚠ " (or (overmind--one-line (map-elt tc :title))
                            (map-elt tc :kind) "permission"))))
        ((overmind--pending-form buf)
         (concat "? " (or (overmind--one-line
                           (map-elt (overmind--pending-form buf) :message))
                          "the agent asks you something")))))

(defun overmind--transcript-file (buf project)
  "Transcript file of shell BUF, else PROJECT's newest one."
  (let ((f (ignore-errors (buffer-local-value 'agent-shell--transcript-file buf))))
    (if (and f (file-readable-p f))
        f
      (plist-get (plist-get project :transcript) :path))))

(defun overmind--last-agent-message (file)
  "The agent's last message in transcript FILE, or nil.
Reads only the end of the file."
  (when (and file (file-readable-p file))
    (with-temp-buffer
      (let* ((size (file-attribute-size (file-attributes file))))
        (insert-file-contents file nil (max 0 (- size 200000)) size)
        (goto-char (point-max))
        (when (re-search-backward "^## Agent (" nil t)
          (forward-line 1)
          (let ((start (point)))
            (string-trim
             (buffer-substring-no-properties
              start (if (re-search-forward "^## \\|^### Tool Call" nil t)
                        (match-beginning 0)
                      (point-max))))))))))

(defun overmind--question (project)
  "The most urgent question from an agent in PROJECT, or nil.
A plist with :type (`permission', `form' or `reply'), :buffer, and
:tool-call (ID . DATA), :form or :file depending on the type."
  (seq-some
   (lambda (buf)
     (pcase (overmind--shell-state buf)
       ('blocked
        (cond ((overmind--pending-permission buf)
               (list :type 'permission :buffer buf
                     :tool-call (overmind--pending-permission buf)))
              ((overmind--pending-form buf)
               (list :type 'form :buffer buf :form (overmind--pending-form buf)))))
       ('ready
        (list :type 'reply :buffer buf
              :file (overmind--transcript-file buf project)))))
   (overmind--project-shells project)))

(defun overmind--format-value (v)
  "Readable text for a tool-call input value V."
  (cond ((stringp v) v)
        ((null v) "")
        (t (string-trim (pp-to-string v)))))

(defun overmind--clip-lines (text n)
  "TEXT limited to its first N lines."
  (let ((lines (split-string text "\n")))
    (if (<= (length lines) n)
        text
      (concat (string-join (seq-take lines n) "\n")
              (format "\n… (%d more lines)" (- (length lines) n))))))

(defconst overmind--details-buffer "*overmind-question*"
  "Buffer showing the question or last exchange of a project.")

(defvar overmind--follow nil
  "Non-nil when the details window follows the row at point.")

(defun overmind--insert-details (project q)
  "Insert, in the current buffer, what PROJECT's agent waits on (Q).
With Q nil, insert where you left off: live shells, topic, your last
prompt and the agent's last message from the transcript."
  (let ((shell (plist-get q :buffer)))
    (insert (propertize (format "%s%s\n\n" (plist-get project :name)
                                (if shell (format "  ·  %s" (buffer-name shell)) ""))
                        'face 'shadow))
    (pcase (plist-get q :type)
      ('permission
       (let ((tc (cdr (plist-get q :tool-call))))
         (insert (propertize "⚠ Permission requested" 'face 'overmind-blocked)
                 (propertize "   y allow · n reject · ! always · d diff · v act\n\n"
                             'face 'shadow))
         (insert (propertize (or (map-elt tc :title) "(untitled tool call)")
                             'face 'bold)
                 (if (map-elt tc :kind) (format "   [%s]" (map-elt tc :kind)) "")
                 "\n\n")
         (map-do (lambda (k v)
                   (insert (propertize (format "%s:" k) 'face 'font-lock-keyword-face)
                           "\n"
                           (overmind--clip-lines (overmind--format-value v) 40)
                           "\n\n"))
                 (map-elt tc :raw-input))
         (when (map-elt tc :diffs)
           (insert (propertize "A diff is attached: press d in the v panel to review it.\n"
                               'face 'shadow)))))
      ('form
       (insert (propertize "? The agent asks you\n\n" 'face 'overmind-blocked)
               (or (map-elt (plist-get q :form) :message) "(form)")
               "\n\n"
               (propertize "Forms are answered in the shell (RET).\n" 'face 'shadow)))
      (_
       (let* ((live (overmind--live project))
              (rec (overmind--recorded project))
              (topic (or (overmind--one-line (plist-get live :title))
                         (plist-get rec :topic)))
              (last (plist-get rec :last))
              (file (if shell
                        (overmind--transcript-file shell project)
                      (plist-get (plist-get project :transcript) :path)))
              (msg (overmind--last-agent-message file))
              (age (overmind--age-string
                    (or (plist-get live :time) (plist-get rec :time)))))
         (insert
          (cond ((eq (plist-get q :type) 'reply)
                 (concat (propertize "● Your move" 'face 'overmind-waiting)
                         (propertize "   r reply · RET go to shell\n" 'face 'shadow)))
                (live (propertize
                       (format "◌ %d shell(s) open: %s\n"
                               (length (plist-get live :shells))
                               (mapconcat (lambda (b) (format "%s" (overmind--shell-state b)))
                                          (plist-get live :shells) ", "))
                       'face 'overmind-llm))
                ((overmind--disk-waiting-p project)
                 (concat (propertize "⏳ No shell open; the last session ended on your turn"
                                     'face 'overmind-warm)
                         (propertize "   RET resume\n" 'face 'shadow)))
                (rec (propertize "No shell open\n" 'face 'shadow))
                (t (propertize "No agent conversation recorded\n" 'face 'shadow))))
         (when-let* ((note (overmind--resume project)))
           (insert "\n" (propertize "Where you left off: " 'face 'bold)
                   (propertize (plist-get note :text) 'face 'overmind-note)
                   (propertize (format "  (✎ %s, N to edit)"
                                       (overmind--ago (plist-get note :time)))
                               'face 'shadow)
                   "\n"))
         (when topic
           (insert "\n" (propertize "Topic: " 'face 'bold) topic
                   (if age (propertize (format "  (%s)" age) 'face 'shadow) "") "\n"))
         (when (and last (not (equal last topic)))
           (insert (propertize "You last said: " 'face 'bold) last "\n"))
         (when msg
           (insert "\n" (propertize "Agent's last message\n" 'face 'bold)
                   (overmind--clip-lines msg 60) "\n")))))))

(defun overmind--details (project q)
  "Fill and return the details buffer for PROJECT and question Q."
  (with-current-buffer (get-buffer-create overmind--details-buffer)
    (let ((inhibit-read-only t))
      (erase-buffer)
      (unless (derived-mode-p 'special-mode) (special-mode))
      (setq-local truncate-lines nil)
      (overmind--insert-details project q)
      ;; Normalize the tail: some breathing room below the last line,
      ;; so the panel doesn't end flush against the prompt.
      (goto-char (point-max))
      (skip-chars-backward "\n")
      (delete-region (point) (point-max))
      (insert "\n\n\n")
      (goto-char (point-min)))
    (current-buffer)))

(defun overmind--display-details (buf)
  "Show details BUF in a bottom side window, without selecting it."
  (let ((win (display-buffer buf '((display-buffer-in-side-window)
                                   (side . bottom)
                                   (window-height . fit-window-to-buffer)))))
    (when win
      (fit-window-to-buffer win (floor (* 0.4 (frame-height))) 6)
      (set-window-point win (with-current-buffer buf (point-min))))
    win))

(defun overmind--show-question (project q)
  "Display what PROJECT's agent waits on (Q) and return the buffer."
  (let ((buf (overmind--details project q)))
    (overmind--display-details buf)
    buf))

(defun overmind--respond-permission (shell tool-call kind)
  "Answer TOOL-CALL (ID . DATA) in SHELL with the option of KIND.
KIND is an ACP option kind such as \"allow_once\".  Rejecting also
interrupts the turn, as agent-shell's own reject button does."
  (let* ((state (overmind--shell-agent-state shell))
         (data (cdr tool-call))
         (action (seq-find (lambda (a) (equal (map-elt a :kind) kind))
                           (map-elt data :permission-actions))))
    (unless action
      (user-error "This request offers no %s option" kind))
    (unless (fboundp 'agent-shell--send-permission-response)
      (user-error "This agent-shell version can't be answered from overmind"))
    (with-current-buffer shell
      (agent-shell--send-permission-response
       :client (map-elt state :client)
       :request-id (map-elt data :permission-request-id)
       :option-id (map-elt action :option-id)
       :state state
       :tool-call-id (car tool-call))
      (when (equal kind "reject_once")
        (agent-shell-interrupt t)))
    (message "%s: %s, %s" (buffer-name shell) (map-elt action :option)
             (or (overmind--one-line (map-elt data :title)) "tool call"))))

(defun overmind--view-diff (shell tool-call)
  "Open agent-shell's diff review for TOOL-CALL in SHELL."
  (let* ((state (overmind--shell-agent-state shell))
         (data (cdr tool-call)))
    (with-current-buffer shell
      (call-interactively
       (agent-shell--make-diff-viewing-function
        :diffs (map-elt data :diffs)
        :actions (map-elt data :permission-actions)
        :client (map-elt state :client)
        :request-id (map-elt data :permission-request-id)
        :state state
        :tool-call-id (car tool-call))))))

(defun overmind-reply (&optional project shell)
  "Type a reply and send it to the agent in PROJECT's SHELL.
Interactively, use the project under point and its first live shell.  A
busy agent gets it after its current turn.  With no shell open, offer to
start one with the text as its first prompt."
  (interactive)
  (let* ((project (or project (overmind--current)))
         (shell (or shell (car (overmind--project-shells project))))
         (text (string-trim
                (read-string (if shell
                                 (format "Reply to %s: " (buffer-name shell))
                               (format "No agent in %s; new task: "
                                       (plist-get project :name)))
                             nil 'overmind--prompt-history))))
    (when (string-empty-p text)
      (user-error "Empty reply"))
    (message "%s" (if shell
                      (overmind--deliver shell text)
                    (overmind--send-new project text (overmind--select-agent))))))

;; Watching agents from anywhere ---------------------------------------------

(defcustom overmind-watch-notify t
  "Non-nil: a desktop notification when an agent starts waiting on you.
Only for shells not shown in any window at that moment."
  :type 'boolean)

(defcustom overmind-watch-auto t
  "Non-nil: opening the dashboard turns on `overmind-watch-mode'."
  :type 'boolean)

(defvar overmind--watch-timer nil)

(defvar overmind--jump-ring nil
  "Shells `overmind-jump' cycles through while it is repeated.")

(defvar overmind--watch-lighter ""
  "Mode-line text of `overmind-watch-mode', recomputed by its timer.")
(put 'overmind--watch-lighter 'risky-local-variable t)

(defvar overmind--watch-states (make-hash-table :test 'eq :weakness 'key)
  "Shell buffer -> its state at the previous tick.")

(defvar overmind--watch-seen (make-hash-table :test 'eq :weakness 'key)
  "Shell buffer -> when it was last shown in a window (float time).")

(defun overmind--shell-project-name (buf)
  "A short project name for shell BUF: its working directory's name."
  (file-name-nondirectory
   (directory-file-name (buffer-local-value 'default-directory buf))))

(defun overmind--shell-unseen-p (buf)
  "Non-nil if ready shell BUF finished its turn after you last saw it."
  (let ((seen (gethash buf overmind--watch-seen))
        (time (overmind--shell-time buf)))
    (or (null seen)
        (and time (> (float-time time) seen)))))

(defun overmind--waiting-shells ()
  "Shells waiting on you, as (BUFFER . KIND), KIND `blocked' or `ready'.
Blocked ones first.  A ready shell counts until you have looked at it
since its turn ended."
  (when (fboundp 'agent-shell-buffers)
    (let (blocked ready)
      (dolist (b (agent-shell-buffers))
        (pcase (overmind--shell-state b)
          ('blocked (push (cons b 'blocked) blocked))
          ('ready (when (overmind--shell-unseen-p b)
                    (push (cons b 'ready) ready)))))
      (append (nreverse blocked) (nreverse ready)))))

(defun overmind--notify (title body buf)
  "Show a desktop notification TITLE / BODY; clicking it opens BUF."
  (condition-case nil
      (progn
        (require 'notifications)
        (notifications-notify
         :app-name "Emacs overmind" :title title :body body
         :actions '("default" "Open")
         :on-action (lambda (_id _key)
                      (when (buffer-live-p buf)
                        (select-frame-set-input-focus (selected-frame))
                        (pop-to-buffer buf)))))
    (error
     (if (executable-find "notify-send")
         (call-process "notify-send" nil 0 nil "-a" "Emacs overmind" title body)
       (message "%s: %s" title body)))))

(defun overmind--watch-notify (buf state)
  "Notify that shell BUF just entered STATE, unless it is on screen."
  (unless (get-buffer-window buf 'visible)
    (let ((name (overmind--shell-project-name buf)))
      (pcase state
        ('blocked
         (overmind--notify (format "%s needs you" name)
                           (or (overmind--question-summary buf)
                               "The agent asks for permission")
                           buf))
        ('ready
         (overmind--notify
          (format "%s: your move" name)
          (or (overmind--first-line
               (overmind--last-agent-message
                (ignore-errors (buffer-local-value 'agent-shell--transcript-file buf))))
              "The agent finished its turn")
          buf))))))

(defun overmind--watch-tick ()
  "Note what is on screen, notify state changes, update the indicator."
  (when (fboundp 'agent-shell-buffers)
    (let ((now (float-time)))
      (dolist (b (agent-shell-buffers))
        (when (get-buffer-window b 'visible)
          (puthash b now overmind--watch-seen))
        (let ((state (overmind--shell-state b))
              (before (gethash b overmind--watch-states 'unknown)))
          (unless (eq state before)
            (puthash b state overmind--watch-states)
            ;; Only real transitions: not shells first met by this tick.
            (when (and overmind-watch-notify (not (eq before 'unknown))
                       (memq state '(blocked ready)))
              (overmind--watch-notify b state)))))))
  (let* ((waiting (overmind--waiting-shells))
         (nblocked (seq-count (lambda (w) (eq (cdr w) 'blocked)) waiting))
         (nready (- (length waiting) nblocked))
         (text (string-join
                (delq nil
                      (list (when (> nblocked 0)
                              (propertize (format "⚠%d" nblocked) 'face 'overmind-blocked))
                            (when (> nready 0)
                              (propertize (format "●%d" nready) 'face 'overmind-waiting))))
                " ")))
    (unless (equal text (substring-no-properties overmind--watch-lighter))
      (setq overmind--watch-lighter
            (if (string-empty-p text) ""
              (propertize (concat " " text " ")
                          'help-echo
                          (concat "Agents waiting on you:\n"
                                  (mapconcat
                                   (lambda (w)
                                     (format "  %s %s" (if (eq (cdr w) 'blocked) "⚠" "●")
                                             (overmind--shell-project-name (car w))))
                                   waiting "\n")
                                  "\nmouse-1: next one   mouse-3: dashboard")
                          'mouse-face 'mode-line-highlight
                          'local-map (let ((map (make-sparse-keymap)))
                                       (define-key map [mode-line mouse-1] #'overmind-jump)
                                       (define-key map [mode-line mouse-3] #'overmind)
                                       map))))
      (force-mode-line-update t))))

(defun overmind-jump ()
  "Go to the next agent shell waiting on you: permission prompts first,
then agents that finished a turn you have not looked at.  Repeat to
cycle through them."
  (interactive)
  ;; Visiting a shell marks it seen, which drops it from the waiting list;
  ;; repeated jumps therefore walk the list as it was at the first one.
  (let* ((ring (if (and (eq last-command 'overmind-jump) overmind--jump-ring)
                   (seq-filter #'buffer-live-p overmind--jump-ring)
                 (mapcar #'car (overmind--waiting-shells))))
         (next (or (cadr (memq (current-buffer) ring)) (car ring))))
    (setq overmind--jump-ring ring)
    (if (not next)
        (message "No agent is waiting on you")
      (pop-to-buffer next)
      (puthash next (float-time) overmind--watch-seen)
      (when-let* ((q (overmind--question-summary next)))
        (message "%s" q))
      (overmind--watch-tick))))

;;;###autoload
(define-minor-mode overmind-watch-mode
  "Show in every mode line how many agents wait on you, and notify.
\"⚠N\": N agents blocked on a permission prompt or question.  \"●N\": N
agents finished a turn you have not looked at yet.  Click it (or run
`overmind-jump') to go to the next one.  With `overmind-watch-notify', a
desktop notification announces each new wait for shells not on screen."
  :global t
  (when overmind--watch-timer
    (cancel-timer overmind--watch-timer)
    (setq overmind--watch-timer nil))
  (setq global-mode-string
        (delq 'overmind--watch-lighter (or global-mode-string (list ""))))
  (when overmind-watch-mode
    (setq global-mode-string (append global-mode-string '(overmind--watch-lighter)))
    (setq overmind--watch-timer
          (run-with-timer 1 (or overmind-live-refresh-interval 3)
                          #'overmind--watch-tick)))
  (setq overmind--watch-lighter "")
  (force-mode-line-update t))

;; Sending work to agents ------------------------------------------------------

(defvar overmind--prompt-history nil
  "Prompts typed for agents from the dashboard.")

(defun overmind--require-agent-shell ()
  (unless (require 'agent-shell nil t)
    (user-error "agent-shell is not installed")))

(defun overmind--select-agent ()
  "The agent config for new shells: the configured default, else ask."
  (overmind--require-agent-shell)
  (or (and (fboundp 'agent-shell--auto-preferred-config)
           (agent-shell--auto-preferred-config))
      (agent-shell-select-config :prompt "Agent for the new shell: ")))

(defun overmind--start-shell (project config)
  "Start a new agent shell with CONFIG in PROJECT, without showing it.
Return its buffer."
  (let ((default-directory (file-name-as-directory (plist-get project :path))))
    (if (fboundp 'agent-shell--start)
        (agent-shell--start :config config :no-focus t :new-session t
                            :cwd default-directory)
      ;; Older agent-shell: go through the command, then find the new buffer.
      (let ((before (agent-shell-buffers)))
        (save-window-excursion (agent-shell '(4)))
        (or (seq-find (lambda (b) (not (memq b before))) (agent-shell-buffers))
            (user-error "Could not start an agent shell"))))))

(defun overmind--deliver (shell prompt)
  "Send PROMPT to SHELL, or queue it there if its agent is busy.
Return a short report of what happened."
  (let ((busy (with-current-buffer shell
                (and (fboundp 'shell-maker-busy) (shell-maker-busy)))))
    (with-current-buffer shell
      (if (and busy (fboundp 'agent-shell-prompt-queue))
          (agent-shell-prompt-queue prompt)
        (agent-shell-insert :text prompt :submit t :no-focus t
                            :shell-buffer shell)))
    (format "%s %s" (if busy "Queued for" "Sent to") (buffer-name shell))))

(defun overmind--send-new (project prompt config)
  "Start a new agent with CONFIG in PROJECT and give it PROMPT.
The prompt is submitted as soon as the agent is ready."
  (let ((shell (overmind--start-shell project config)))
    (agent-shell-insert :text prompt :submit t :no-focus t :shell-buffer shell)
    (format "Started %s with your prompt" (buffer-name shell))))

(defun overmind-task ()
  "Start a new agent in the project under point with a prompt you type.
The shell starts in the background; RET on the row goes to it."
  (interactive)
  (let* ((project (overmind--current))
         (prompt (string-trim
                  (read-string (format "New task in %s: " (plist-get project :name))
                               nil 'overmind--prompt-history))))
    (when (string-empty-p prompt)
      (user-error "Empty prompt"))
    (message "%s" (overmind--send-new project prompt (overmind--select-agent)))))

(defun overmind--read-preset (prompt)
  "Read a preset name with PROMPT; return (NAME . TEXT).
Input that is not a preset name is taken as a prompt of its own."
  (let* ((completion-extra-properties
          (list :annotation-function
                (lambda (name)
                  (when-let* ((text (cdr (assoc name overmind-presets))))
                    (propertize (concat "  " (truncate-string-to-width
                                              text 70 nil nil "…"))
                                'face 'shadow)))))
         (name (string-trim
                (completing-read prompt overmind-presets nil nil nil
                                 'overmind--prompt-history))))
    (when (string-empty-p name)
      (user-error "No preset"))
    (or (assoc name overmind-presets) (cons name name))))

(defun overmind--project-label (project)
  (plist-get project :name))

(defun overmind--batch-targets (preset)
  "Ask which of the shown projects get PRESET; return them.
Projects with uncommitted or unpushed work are proposed."
  (let* ((shown (mapcar #'car tabulated-list-entries))
         (labels (mapcar (lambda (p) (cons (overmind--project-label p) p)) shown))
         (default (seq-filter
                   (lambda (p) (seq-intersection '("uncommitted" "unpushed")
                                                 (plist-get p :attention)))
                   shown))
         (picked (completing-read-multiple
                  (format "Send \"%s\" to (comma-separated): " (car preset))
                  labels nil t
                  (mapconcat #'overmind--project-label default ","))))
    (delq nil (mapcar (lambda (l) (cdr (assoc l labels))) (delete-dups picked)))))

(defun overmind-preset (&optional batch)
  "Send a preset prompt (see `overmind-presets') to the project's agent.
An open shell gets it (queued if busy); with none, a new agent starts.
Typing something that is not a preset name sends it as is.

With prefix BATCH, send it to several projects at once: those with
uncommitted or unpushed work are proposed, edit the list as you like."
  (interactive "P")
  (if batch
      (overmind--preset-batch)
    (let* ((project (overmind--current))
           (name (plist-get project :name))
           (preset (overmind--read-preset (format "Preset for %s: " name)))
           (shells (overmind--project-shells project)))
      (message "%s"
               (if shells
                   (overmind--deliver
                    (overmind--choose-shell shells (format "Send to which shell in %s: " name))
                    (cdr preset))
                 (overmind--send-new project (cdr preset) (overmind--select-agent)))))))

(defun overmind--preset-batch ()
  "Send a preset to several projects; see `overmind-preset'."
  (let* ((preset (overmind--read-preset "Preset for several projects: "))
         (targets (or (overmind--batch-targets preset)
                      (user-error "No project selected")))
         (fresh (seq-remove #'overmind--project-shells targets)))
    (unless (y-or-n-p (format "Send \"%s\" to %d project%s (%d new agent%s)? "
                              (car preset) (length targets)
                              (if (cdr targets) "s" "")
                              (length fresh) (if (= 1 (length fresh)) "" "s")))
      (user-error "Cancelled"))
    (let ((config (and fresh (overmind--select-agent)))
          (sent 0) (queued 0) (started 0))
      (dolist (p targets)
        (let ((shell (car (overmind--project-shells p))))
          (cond
           ((null shell)
            (overmind--send-new p (cdr preset) config)
            (cl-incf started))
           ((string-prefix-p "Queued" (overmind--deliver shell (cdr preset)))
            (cl-incf queued))
           (t (cl-incf sent)))))
      (message "\"%s\": sent to %d, queued in %d busy, started %d new agent%s"
               (car preset) sent queued started (if (= 1 started) "" "s")))))

(defun overmind-view ()
  "Show what the agent in the project under point waits on, and act.
A permission request can be answered with y (allow), n (reject and
interrupt) or ! (always allow), and d reviews its diff.  An agent waiting
for your reply can be answered with r.  RET goes to the agent shell (or
offers to start one).  With nothing pending, show where you left off."
  (interactive)
  (let* ((project (overmind--current))
         (q (overmind--question project))
         (shell (plist-get q :buffer))
         (tc (plist-get q :tool-call))
         (choices
          (append
           (when (eq (plist-get q :type) 'permission)
             (append '((?y "allow") (?n "reject") (?! "always allow"))
                     (when (map-elt (cdr tc) :diffs) '((?d "diff")))))
           (when (overmind--project-shells project) '((?r "reply")))
           '((?\r "go to shell") (?q "quit"))))
         (qbuf (overmind--show-question project q))
         (key (unwind-protect
                  (car (read-multiple-choice
                        (format "%s" (plist-get project :name)) choices))
                (unless overmind--follow
                  (when-let* ((win (get-buffer-window qbuf)))
                    (delete-window win))))))
    (pcase key
      (?y (overmind--respond-permission shell tc "allow_once"))
      (?n (overmind--respond-permission shell tc "reject_once"))
      (?! (overmind--respond-permission shell tc "allow_always"))
      (?d (overmind--view-diff shell tc))
      (?r (overmind-reply project shell))
      (?\r (overmind-visit)))
    (when (derived-mode-p 'overmind-mode)
      (overmind--render))))

(defun overmind--permission-at-point ()
  "(SHELL . TOOL-CALL) of the project under point's pending permission."
  (let* ((project (overmind--current))
         (q (overmind--question project)))
    (unless (eq (plist-get q :type) 'permission)
      (user-error "No permission request pending in %s" (plist-get project :name)))
    (cons (plist-get q :buffer) (plist-get q :tool-call))))

(defun overmind-allow ()
  "Allow, once, the pending permission request of the project under point."
  (interactive)
  (pcase-let ((`(,shell . ,tc) (overmind--permission-at-point)))
    (overmind--respond-permission shell tc "allow_once")
    (overmind--render)))

(defun overmind-allow-always ()
  "Always allow the pending permission request of the project under point."
  (interactive)
  (pcase-let ((`(,shell . ,tc) (overmind--permission-at-point)))
    (overmind--respond-permission shell tc "allow_always")
    (overmind--render)))

(defun overmind-next-question ()
  "Move to the next project where an agent is waiting on you (wraps)."
  (interactive)
  (let ((start (line-number-at-pos))
        found)
    (save-excursion
      (forward-line 1)
      (while (and (not found) (not (eobp)))
        (when-let* ((p (tabulated-list-get-id)))
          (when (memq (plist-get (overmind--live p) :state) '(blocked ready))
            (setq found (point))))
        (forward-line 1))
      (unless found
        (goto-char (point-min))
        (while (and (not found) (< (line-number-at-pos) start))
          (when-let* ((p (tabulated-list-get-id)))
            (when (memq (plist-get (overmind--live p) :state) '(blocked ready))
              (setq found (point))))
          (forward-line 1))))
    (if found
        (goto-char found)
      (message "No agent is waiting on you"))))

(defun overmind-llm ()
  "Start or resume an LLM task in the project under point."
  (interactive)
  (let* ((project (overmind--current))
         (default-directory (file-name-as-directory (plist-get project :path))))
    (funcall overmind-llm-function project)))

;; Transcript ---------------------------------------------------------------

(defun overmind-transcript ()
  "Open the newest agent-shell transcript of the project under point."
  (interactive)
  (let ((path (plist-get (plist-get (overmind--current) :transcript) :path)))
    (if (and path (file-readable-p path))
        (progn (find-file path) (goto-char (point-max)))
      (user-error "No agent-shell transcript in this project"))))

;; Row at point: echo-area hint and follow preview ---------------------------

(defun overmind--first-line (text)
  "First non-blank line of TEXT, without markdown emphasis."
  (when text
    (when-let* ((line (seq-find (lambda (l) (not (string-blank-p l)))
                                (split-string text "\n"))))
      (replace-regexp-in-string "\\*\\*\\|`" "" (string-trim line)))))

(defun overmind--row-hint (project)
  "One line saying what PROJECT's agent waits on, or where you left off."
  (let* ((q (overmind--question project))
         (rec (overmind--recorded project)))
    (pcase (plist-get q :type)
      ('permission
       (concat (propertize (overmind--question-summary (plist-get q :buffer))
                           'face 'overmind-blocked)
               (propertize "  · y allow · ! always · v details/reject" 'face 'shadow)))
      ('form
       (concat (propertize (overmind--question-summary (plist-get q :buffer))
                           'face 'overmind-blocked)
               (propertize "  · RET answer in the shell" 'face 'shadow)))
      ('reply
       (concat (propertize "● " 'face 'overmind-waiting)
               (or (overmind--first-line
                    (overmind--last-agent-message (plist-get q :file)))
                   "your move")
               (propertize "  · r reply · v more" 'face 'shadow)))
      (_
       (let ((live (overmind--live project)))
         (cond
          ((eq (plist-get live :state) 'busy)
           (concat (propertize "◌ working: " 'face 'overmind-llm)
                   (or (overmind--one-line (plist-get live :title)) "")))
          ((overmind--disk-waiting-p project)
           (concat (propertize "⏳ " 'face 'overmind-warm)
                   (or (overmind--first-line
                        (overmind--last-agent-message
                         (plist-get (plist-get project :transcript) :path)))
                       (overmind--one-line
                        (plist-get (plist-get project :llm) :waiting_text))
                       "")))
          ((overmind--resume project)
           (let ((note (overmind--resume project)))
             (concat (propertize (format "✎ %s: " (overmind--ago (plist-get note :time)))
                                 'face 'shadow)
                     (propertize (plist-get note :text) 'face 'overmind-note))))
          ((plist-get rec :last)
           (concat (propertize "you last said: " 'face 'shadow)
                   (plist-get rec :last)))))))))

(defun overmind--eldoc (callback &rest _)
  "Eldoc function: report the hint for the row at point through CALLBACK."
  (when-let* ((p (tabulated-list-get-id)))
    (funcall callback (overmind--row-hint p))))

(defvar-local overmind--follow-row nil
  "Path of the row the follow preview last showed.")

(defun overmind--follow-update (&optional force)
  "Refresh the follow preview if point moved to another row, or FORCE."
  (when (and overmind--follow (derived-mode-p 'overmind-mode))
    (let* ((p (tabulated-list-get-id))
           (path (plist-get p :path)))
      (when (and p (or force (not (equal path overmind--follow-row))))
        (setq overmind--follow-row path)
        (overmind--show-question p (overmind--question p))))))

(defun overmind-toggle-follow ()
  "Toggle a details window that follows the row at point.
It shows the pending question, or where you left off, for the project
on the current line, and updates as you move."
  (interactive)
  (setq overmind--follow (not overmind--follow))
  (if overmind--follow
      (overmind--follow-update t)
    (when-let* ((win (get-buffer-window overmind--details-buffer)))
      (delete-window win)))
  (message "Follow preview %s" (if overmind--follow "on" "off")))

(defun overmind-toggle-attention ()
  "Toggle between attention-only and all-projects views."
  (interactive)
  (setq overmind--attention-only (not overmind--attention-only))
  (overmind--render))

(defun overmind-toggle-archived ()
  "Toggle whether completed/archived projects are shown."
  (interactive)
  (setq overmind--show-archived (not overmind--show-archived))
  (overmind--render))

(defun overmind-toggle-forgotten ()
  "Toggle showing only projects with forgotten unsaved work (⚑)."
  (interactive)
  (setq overmind--forgotten-only (not overmind--forgotten-only))
  (overmind--render))

(defun overmind-toggle-waiting ()
  "Toggle showing only projects where an agent is waiting for a reply."
  (interactive)
  (setq overmind--waiting-only (not overmind--waiting-only))
  (overmind--render))

(defun overmind--set-status (status &optional note)
  "Set STATUS (with optional NOTE) on the project under point via overmind-scan."
  (let* ((p (overmind--current))
         (real (plist-get p :realpath))
         (args (append (list "--mark" real "--status" status)
                       (when (and note (not (string-empty-p note)))
                         (list "--note" note)))))
    (with-temp-buffer
      (unless (eq 0 (apply #'call-process overmind-scan-program nil t nil args))
        (error "overmind-scan --mark failed: %s" (string-trim (buffer-string)))))
    (overmind--refresh)
    (message "%s: %s%s" (plist-get p :name) status
             (if (and note (not (string-empty-p note))) (concat " — " note) ""))))

(defun overmind-resume-note (text)
  "Write where you left off in the project under point (empty clears).
The note shows in Context while it is newer than the conversation, and
in the row hint and the v panel."
  (interactive
   (let ((p (overmind--current)))
     (list (read-string (format "Where you left off in %s (empty clears): "
                                (plist-get p :name))
                        (plist-get (overmind--resume p) :text)))))
  (let* ((p (overmind--current))
         (text (string-trim text)))
    (with-temp-buffer
      (unless (eq 0 (call-process overmind-scan-program nil t nil
                                  "--mark" (plist-get p :realpath)
                                  "--resume" text))
        (error "overmind-scan --resume failed: %s" (string-trim (buffer-string)))))
    ;; The row's plist is the scan's: update it in place, no rescan needed.
    (plist-put p :resume (unless (string-empty-p text)
                           (list :text text :time (float-time))))
    (overmind--render)
    (message (if (string-empty-p text) "Note cleared" "Noted"))))

;;;; Watched folders

(defun overmind--scan-call (&rest args)
  "Run overmind-scan with ARGS and return its trimmed output.
Signal an error with the scanner's message if it fails."
  (with-temp-buffer
    (let ((status (apply #'call-process overmind-scan-program nil t nil args))
          (out (string-trim (buffer-string))))
      (unless (eq 0 status)
        (user-error "%s" (replace-regexp-in-string "\\`overmind-scan: " "" out)))
      out)))

(defun overmind--roots ()
  "The folders overmind scans, as a plist from overmind-scan --list-roots."
  (with-temp-buffer
    (insert (overmind--scan-call "--list-roots"))
    (goto-char (point-min))
    (overmind--parse-json)))

(defun overmind--after-roots-change (msg)
  "Show MSG and rescan the dashboard if it is open."
  (when-let ((buf (get-buffer "*overmind*")))
    (with-current-buffer buf (overmind--refresh)))
  (message "Overmind: %s" msg))

;;;###autoload
(defun overmind-add-root (dir)
  "Watch DIR from now on: overmind lists the git repositories inside it.
DIR is added to ~/.config/overmind/roots.txt.  The first time, the
default folder (~/dev), if it exists, stays watched as well."
  (interactive (list (read-directory-name "Watch folder for git repos: "
                                          nil nil t)))
  (overmind--after-roots-change
   (overmind--scan-call "--add-root" (expand-file-name dir))))

(defun overmind-remove-root (root)
  "Stop watching ROOT, one of the folders in roots.txt.
Its projects disappear from the dashboard; their notes and statuses are
kept, should you watch it again."
  (interactive
   (let* ((doc (overmind--roots))
          (roots (mapcar (lambda (r) (plist-get r :root)) (plist-get doc :roots)))
          (here (and (derived-mode-p 'overmind-mode)
                     (plist-get (tabulated-list-get-id) :path)))
          (default (cl-find-if (lambda (r)
                                 (and here (file-in-directory-p here r)))
                               roots)))
     (when (eq t (plist-get doc :default))
       (user-error "No folder configured yet: %s is scanned by default; add one with +"
                   (string-join roots ", ")))
     (list (completing-read (if default
                                (format "Stop watching (default %s): " default)
                              "Stop watching: ")
                            roots nil t nil nil default))))
  (overmind--after-roots-change (overmind--scan-call "--remove-root" root)))

(defun overmind-mark-done (note)
  "Mark the project under point completed, with an optional NOTE."
  (interactive (list (read-string "Done — note (optional): ")))
  (overmind--set-status "done" note))

(defun overmind-archive (note)
  "Archive the project under point, with an optional NOTE."
  (interactive (list (read-string "Archive — note (optional): ")))
  (overmind--set-status "archived" note))

(defun overmind-reactivate ()
  "Clear completed/archived status on the project under point."
  (interactive)
  (overmind--set-status "active"))

(defun overmind-refresh ()
  "Re-scan and repopulate the dashboard (in the background)."
  (interactive)
  (overmind--refresh (lambda () (message "Overmind refreshed"))))

(defun overmind-legend ()
  "Explain the dashboard columns, value notation, and keys."
  (interactive)
  (with-help-window "*overmind-legend*"
    (princ "Overmind — columns and values\n")
    (princ "==============================\n\n")
    (princ "Project  repo name; colour = staleness\n")
    (princ "           green fresh (<7d)  amber warm (<30d)  red stale (>=30d)\n")
    (princ "Agent    live agent-shell state for this project (updates by itself)\n")
    (princ "           ⚠ perm    an agent is blocked on a permission prompt\n")
    (princ "           ● you     an agent finished its turn: your move\n")
    (princ "           ◌ busy    an agent is working; nothing needed from you\n")
    (princ "           +N        N more shells open in this project\n")
    (princ "           ⏳ resume  no shell open, but the last Claude session\n")
    (princ "                     ended on your turn\n")
    (princ "           -         no shell open, nothing pending\n")
    (princ "         For ⚠ rows, Context shows what the agent asks permission for.\n")
    (princ "         Projects with ⚠ or ● float to the top; the rest are ordered by\n")
    (princ "         most recent conversation, then projects without one.\n")
    (princ "Branch   current git branch ('HEAD' if detached, '?' if no commits)\n")
    (princ "Dirty    M+U?  — M modified/staged files, U untracked; '-' if clean\n")
    (princ "↑↓       commits ahead / behind the upstream branch\n")
    (princ "           local   no git remote: the repo exists only on this machine\n")
    (princ "Idle     time since the last commit OR LLM activity, whichever newer\n")
    (princ "Status   git state that needs you:\n")
    (princ "           uncommitted working-tree changes not committed\n")
    (princ "           unpushed    local commits not pushed upstream\n")
    (princ "           stash       entries in the git stash\n")
    (princ "           stale       no activity for a long time\n")
    (princ "           ⚑ ...       forgotten: uncommitted/unpushed/stashed work\n")
    (princ "                       untouched for 7+ days (F shows only these;\n")
    (princ "                       the mode line counts them)\n")
    (princ "           DONE/ARCHIVED  marked finished (hidden by default)\n")
    (princ "           ok          clean, nothing pending\n")
    (princ "Context  where you left off: age of the last exchange and the\n")
    (princ "         conversation's topic (live shell first, else the newest\n")
    (princ "         agent-shell transcript or Claude session)\n\n")
    (princ "Keys\n----\n")
    (princ "n / p next / previous project\n")
    (princ "g refresh   RET agent discussion (offers a new one if none)   o dired\n")
    (princ "m magit   t terminal   l start/resume LLM\n")
    (princ "Moving onto a row shows, in the echo area, what its agent waits on\n")
    (princ "(or its last message).  f toggles a window that follows point with\n")
    (princ "the full question / last exchange.\n")
    (princ "v show that panel and act on it:\n")
    (princ "    permission: y allow  n reject+interrupt  ! always  d diff\n")
    (princ "    any shell:  r reply      RET go to the shell      q quit\n")
    (princ "y / ! allow / always allow straight from a ⚠ row   r reply from the row\n")
    (princ "TAB next project waiting on you   T open latest transcript\n")
    (princ "s new task: type a prompt, a new agent starts on it in the background\n")
    (princ "a preset (commit, push, wrap up... see overmind-presets) to the\n")
    (princ "  project's agent; a busy agent gets it after its turn.  C-u a sends\n")
    (princ "  it to several projects (those with uncommitted/unpushed work proposed)\n")
    (princ "N note where you left off (shown as ✎ in Context while newer than\n")
    (princ "  the conversation, and in the row hint and v panel)\n")
    (princ "c mark the project completed (optional note): it stops asking for\n")
    (princ "  attention, is hidden, and shows as DONE with A.  x archive likewise.\n")
    (princ "  u makes it active again.\n")
    (princ "S attention-only   w agent waiting on you   F forgotten work\n")
    (princ "A show archived\n")
    (princ "P pull+rebase all (C-u = dry run)   W web server (C-u = export)\n")
    (princ "+ watch another folder of repositories   - stop watching one\n")
    (princ "  (both edit ~/.config/overmind/roots.txt and rescan)\n")
    (princ "\nAnywhere in Emacs (overmind-watch-mode, on once the dashboard opened):\n")
    (princ "  the mode line shows ⚠N agents blocked on you, ●N finished a turn\n")
    (princ "  you have not seen; click it or M-x overmind-jump to go to the next.\n")
    (princ "  A desktop notification announces each one not on screen.\n")
    (princ "U agent usage: plan limits (also in the mode line, amber from 75%,\n")
    (princ "  red from 90%), tokens and API value by project and model\n")))

(defvar overmind--web-process nil
  "Handle to the running overmind-web server, if any.")

(defun overmind--web-root-args ()
  (mapcan (lambda (r) (list "--root" (expand-file-name r))) overmind-extra-roots))

(defun overmind-web-serve ()
  "Start (or restart) the overmind-web server and show its URL.
With a prefix argument, instead export a static HTML file and open it."
  (interactive)
  (if current-prefix-arg
      (let* ((out (read-file-name "Export HTML to: " nil "overmind.html")))
        (with-temp-buffer
          (unless (eq 0 (apply #'call-process overmind-web-program nil t nil
                               "export" "--out" (expand-file-name out)
                               (overmind--web-root-args)))
            (error "overmind-web export failed: %s" (string-trim (buffer-string)))))
        (message "Exported %s" out)
        (when (y-or-n-p "Open exported file in browser? ")
          (browse-url (concat "file://" (expand-file-name out)))))
    (when (process-live-p overmind--web-process)
      (message "overmind-web already running"))
    (unless (process-live-p overmind--web-process)
      (let ((buf (get-buffer-create "*overmind-web*")))
        (setq overmind--web-process
              (apply #'start-process "overmind-web" buf overmind-web-program
                     "serve" "--port" (number-to-string overmind-web-port)
                     (append (when overmind-web-token
                               (list "--token" overmind-web-token))
                             (overmind--web-root-args))))
        (display-buffer buf)
        (message "overmind-web serving on port %d — see *overmind-web* for the phone URL"
                 overmind-web-port)))))

(defun overmind-web-stop ()
  "Stop the running overmind-web server."
  (interactive)
  (if (process-live-p overmind--web-process)
      (progn (kill-process overmind--web-process)
             (message "overmind-web stopped"))
    (message "overmind-web is not running")))

(defun overmind-pull-all (&optional dry-run)
  "Safely fetch and update the default branch of every repo with a remote.
With a prefix argument, DRY-RUN: fetch and report the plan, changing nothing.
Runs asynchronously; the dashboard refreshes when it finishes."
  (interactive "P")
  (let* ((buf (get-buffer-create "*overmind-pull*"))
         (dash (current-buffer))
         (args (append (when overmind--show-archived (list "--all"))
                       (mapcan (lambda (r) (list "--root" (expand-file-name r)))
                               overmind-extra-roots)
                       (when dry-run (list "--dry-run"))))
         (proc (progn
                 (with-current-buffer buf
                   (let ((inhibit-read-only t)) (erase-buffer))
                   (special-mode))
                 (apply #'start-process "overmind-pull" buf
                        overmind-pull-program args))))
    (display-buffer buf)
    (set-process-sentinel
     proc
     (lambda (_p event)
       (when (string-match-p "finished\\|exited" event)
         (when (buffer-live-p dash)
           (with-current-buffer dash (overmind--refresh)))
         (message "overmind-pull %s" (string-trim event)))))
    (message "overmind-pull%s running…" (if dry-run " (dry run)" ""))))

;; Mode ----------------------------------------------------------------------

(defvar overmind-mode-map (make-sparse-keymap)
  "Keymap for `overmind-mode'.")

;; Bindings are set outside the `defvar' so that reloading the file (e.g. after
;; `package-vc-rebuild') updates the existing keymap in place — a `defvar' is a
;; no-op once the variable is bound, so new keys defined inside it would never
;; take effect without a full Emacs restart.
(let ((map overmind-mode-map))
  (define-key map (kbd "g")   #'overmind-refresh)
  (define-key map (kbd "RET") #'overmind-visit)
  (define-key map (kbd "o")   #'overmind-dired)
  (define-key map (kbd "m")   #'overmind-magit)
  (define-key map (kbd "t")   #'overmind-terminal)
  (define-key map (kbd "l")   #'overmind-llm)
  (define-key map (kbd "v")   #'overmind-view)
  (define-key map (kbd "y")   #'overmind-allow)
  (define-key map (kbd "!")   #'overmind-allow-always)
  (define-key map (kbd "r")   #'overmind-reply)
  (define-key map (kbd "s")   #'overmind-task)
  (define-key map (kbd "n")   #'next-line)
  (define-key map (kbd "p")   #'previous-line)
  (define-key map (kbd "a")   #'overmind-preset)
  (define-key map (kbd "N")   #'overmind-resume-note)
  (define-key map (kbd "TAB") #'overmind-next-question)
  (define-key map (kbd "f")   #'overmind-toggle-follow)
  (define-key map (kbd "T")   #'overmind-transcript)
  (define-key map (kbd "S")   #'overmind-toggle-attention)
  (define-key map (kbd "A")   #'overmind-toggle-archived)
  (define-key map (kbd "w")   #'overmind-toggle-waiting)
  (define-key map (kbd "F")   #'overmind-toggle-forgotten)
  (define-key map (kbd "c")   #'overmind-mark-done)
  (define-key map (kbd "x")   #'overmind-archive)
  (define-key map (kbd "u")   #'overmind-reactivate)
  (define-key map (kbd "P")   #'overmind-pull-all)
  (define-key map (kbd "W")   #'overmind-web-serve)
  (define-key map (kbd "U")   #'overmind-usage)
  (define-key map (kbd "+")   #'overmind-add-root)
  (define-key map (kbd "-")   #'overmind-remove-root)
  (define-key map (kbd "?")   #'overmind-legend))

(define-derived-mode overmind-mode tabulated-list-mode "Overmind"
  "Major mode for the Overmind project dashboard."
  (setq tabulated-list-format
        [("Project" 24 t)
         ("Agent" 10 t)
         ("Branch" 16 t)
         ("Dirty" 7 t)
         ("↑↓" 5 t)
         ("Idle" 6 overmind--idle-sort)
         ("Status" 20 t)
         ("Context" 50 nil)])
  (setq-local truncate-lines t)
  (add-hook 'eldoc-documentation-functions #'overmind--eldoc nil t)
  (setq-local eldoc-echo-area-use-multiline-p nil)
  (eldoc-mode 1)
  (add-hook 'post-command-hook #'overmind--follow-update nil t)
  (setq tabulated-list-padding 1)
  (setq tabulated-list-sort-key nil)   ; keep scanner's attention ordering
  ;; Column titles live in the header line (set by `tabulated-list-init-header');
  ;; the live summary + key hints go in the mode line so both are visible.
  (setq-local mode-line-format
              '("%e " mode-line-buffer-identification
                "  " (:eval overmind--summary)
                ;; A "%" in an :eval result is a mode-line %-construct: escape it.
                (:eval (when-let* ((u (overmind--usage-mode-line)))
                         (concat "   " (replace-regexp-in-string "%" "%%" u t t))))
                "   " (:propertize "?:legend RET:agent v:question TAB:next y/!:allow r:reply s:task a:preset"
                                   face shadow)))
  (tabulated-list-init-header))

(defun overmind--idle-sort (a b)
  "Sort predicate on idle days for entries A and B."
  (< (or (plist-get (car a) :idle_days) -1)
     (or (plist-get (car b) :idle_days) -1)))

;;;###autoload
(defun overmind ()
  "Open the Overmind project dashboard."
  (interactive)
  (let ((buf (get-buffer-create "*overmind*")))
    (with-current-buffer buf
      ;; Reuse an existing dashboard: its last data (and filters) show at
      ;; once, and the scan refreshes it in the background.
      (if (derived-mode-p 'overmind-mode)
          (overmind--render)
        (overmind-mode))
      (overmind--refresh))
    (overmind--start-timer)
    (when (and overmind-watch-auto (not overmind-watch-mode))
      (overmind-watch-mode 1))
    (pop-to-buffer-same-window buf)))

(provide 'overmind)

;;; overmind.el ends here

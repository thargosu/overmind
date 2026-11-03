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
;;   g    refresh            RET / o  open project in Dired
;;   m    magit-status       l        start/resume an LLM task here
;;   t    terminal here      v        view last LLM prompt/title
;;   S    toggle "attention-only" / "all" view
;;   q    quit

;;; Code:

(require 'tabulated-list)
(require 'json)
(require 'subr-x)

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

(defvar-local overmind--attention-only nil
  "When non-nil, show only projects that need attention.")

(defvar-local overmind--show-archived nil
  "When non-nil, also show completed/archived projects.")

(defvar-local overmind--waiting-only nil
  "When non-nil, show only projects where an agent is waiting for a reply.")

(defvar-local overmind--generated nil
  "Unix time the current data was generated.")

;; Data ----------------------------------------------------------------------

(defun overmind--scan ()
  "Run overmind-scan and return the parsed JSON document (a plist)."
  (unless (file-executable-p overmind-scan-program)
    (user-error "overmind-scan not found or not executable: %s"
                overmind-scan-program))
  (with-temp-buffer
    (let* ((args (append (list "--depth" (number-to-string overmind-depth))
                         (mapcan (lambda (r) (list "--root" (expand-file-name r)))
                                 overmind-extra-roots)))
           (code (apply #'call-process overmind-scan-program nil t nil args)))
      (unless (eq code 0)
        (error "overmind-scan failed (%s): %s" code (buffer-string)))
      (goto-char (point-min))
      (let ((json-object-type 'plist)
            (json-array-type 'list)
            (json-key-type 'keyword))
        (json-read)))))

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

(defun overmind--row (p)
  "Build a tabulated-list entry (ID . VECTOR) from project plist P."
  (let* ((git (plist-get p :git))
         (llm (plist-get p :llm))
         (dirty (plist-get git :dirty))
         (untracked (plist-get git :untracked))
         (ahead (plist-get git :ahead))
         (behind (plist-get git :behind))
         (idle (plist-get p :idle_days))
         (staleness (plist-get p :staleness))
         (attention (plist-get p :attention))
         (dirty-str (if (or (> dirty 0) (> untracked 0))
                        (format "%d+%d?" dirty untracked) "-"))
         (ab (concat (when (> ahead 0) (format "↑%d" ahead))
                     (when (> behind 0) (format "↓%d" behind))))
         (sessions (plist-get llm :sessions))
         (waiting (eq (plist-get llm :waiting) t))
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
           (attention (propertize (string-join attention ",") 'face 'overmind-dirty))
           (t (propertize "ok" 'face 'overmind-fresh)))))
    (list p
          (vector
           (propertize (plist-get p :name) 'face name-face)
           (or (plist-get git :branch) "?")
           (propertize dirty-str 'face (if (or done (string= dirty-str "-"))
                                           'overmind-done 'overmind-dirty))
           (propertize (if (string-empty-p ab) "-" ab)
                       'face (if (or done (string-empty-p ab)) 'overmind-done 'overmind-dirty))
           (propertize (overmind--idle-string idle)
                       'face (if done 'overmind-done (overmind--staleness-face staleness)))
           (propertize (cond ((and waiting (not done))
                              (concat (number-to-string sessions) "⏳"))
                             ((> sessions 0) (number-to-string sessions))
                             (t "-"))
                       'face (cond ((and waiting (not done)) 'overmind-waiting)
                                   (done 'overmind-done)
                                   ((> sessions 0) 'overmind-llm)
                                   (t 'default)))
           status-cell))))

(defun overmind--refresh ()
  "Repopulate the dashboard from a fresh scan."
  (let* ((doc (overmind--scan))
         (projects (plist-get doc :projects)))
    (setq overmind--generated (plist-get doc :generated))
    (let ((shown (seq-filter
                  (lambda (p)
                    (let ((active (string= (plist-get p :status) "active")))
                      (and (or active overmind--show-archived)
                           (or (not overmind--attention-only)
                               (plist-get p :attention))
                           (or (not overmind--waiting-only)
                               (eq (plist-get (plist-get p :llm) :waiting) t)))))
                  projects)))
      (setq tabulated-list-entries (mapcar #'overmind--row shown))
      (tabulated-list-print t)
      (overmind--update-summary (length shown) (length projects)))))

(defvar-local overmind--summary ""
  "Status summary shown in the mode line (counts, filters, update time).")

(defun overmind--update-summary (shown total)
  "Refresh the mode-line summary; the header line keeps the column titles."
  (setq overmind--summary
        (format "%d/%d%s%s%s · %s"
                shown total
                (if overmind--attention-only " [attention]" "")
                (if overmind--waiting-only " [waiting]" "")
                (if overmind--show-archived " [+archived]" "")
                (if overmind--generated
                    (format-time-string "%H:%M:%S" overmind--generated)
                  "?")))
  (force-mode-line-update))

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

(defun overmind-llm ()
  "Start or resume an LLM task in the project under point."
  (interactive)
  (let* ((project (overmind--current))
         (default-directory (file-name-as-directory (plist-get project :path))))
    (funcall overmind-llm-function project)))

(defun overmind-view-llm ()
  "Show the last LLM title, and either what the agent is waiting on or the
last prompt, for the project under point."
  (interactive)
  (let* ((p (overmind--current))
         (llm (plist-get p :llm))
         (title (plist-get llm :title))
         (prompt (plist-get llm :last_prompt))
         (waiting (eq (plist-get llm :waiting) t))
         (wtext (plist-get llm :waiting_text))
         (n (plist-get llm :sessions)))
    (if (and (zerop (or n 0)) (not prompt))
        (message "No LLM sessions recorded for %s" (plist-get p :name))
      (message "[%s] %s session(s)%s\n%s%s"
               (plist-get p :name) n
               (if waiting "  — agent waiting for your reply" "")
               (if title (format "“%s”\n" title) "")
               (cond
                ((and waiting wtext) (format "agent: %s" wtext))
                (prompt (format "last prompt: %s" prompt))
                (t ""))))))

(defun overmind-toggle-attention ()
  "Toggle between attention-only and all-projects views."
  (interactive)
  (setq overmind--attention-only (not overmind--attention-only))
  (overmind--refresh))

(defun overmind-toggle-archived ()
  "Toggle whether completed/archived projects are shown."
  (interactive)
  (setq overmind--show-archived (not overmind--show-archived))
  (overmind--refresh))

(defun overmind-toggle-waiting ()
  "Toggle showing only projects where an agent is waiting for a reply."
  (interactive)
  (setq overmind--waiting-only (not overmind--waiting-only))
  (overmind--refresh))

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
  "Re-scan and repopulate the dashboard."
  (interactive)
  (overmind--refresh)
  (message "Overmind refreshed"))

(defun overmind-legend ()
  "Explain the dashboard columns, value notation, and keys."
  (interactive)
  (with-help-window "*overmind-legend*"
    (princ "Overmind — columns and values\n")
    (princ "==============================\n\n")
    (princ "Project  repo name; colour = staleness\n")
    (princ "           green fresh (<7d)  amber warm (<30d)  red stale (>=30d)\n")
    (princ "Branch   current git branch ('HEAD' if detached, '?' if no commits)\n")
    (princ "Dirty    M+U?  — M modified/staged files, U untracked; '-' if clean\n")
    (princ "↑↓       commits ahead / behind the upstream branch\n")
    (princ "Idle     time since the last commit OR LLM activity, whichever newer\n")
    (princ "LLM      number of Claude sessions for this repo\n")
    (princ "           N⏳  — an agent finished its turn and is waiting for YOUR reply\n")
    (princ "Status   what needs you, most actionable first:\n")
    (princ "           reply       an agent is waiting for your reply\n")
    (princ "           uncommitted working-tree changes not committed\n")
    (princ "           unpushed    local commits not pushed upstream\n")
    (princ "           stash       entries in the git stash\n")
    (princ "           stale       no activity for a long time\n")
    (princ "           DONE/ARCHIVED  marked finished (hidden by default)\n")
    (princ "           ok          clean, nothing pending\n\n")
    (princ "Keys\n----\n")
    (princ "g refresh   RET/o dired   m magit   t terminal   l start/resume LLM\n")
    (princ "v last LLM msg   c done   x archive   u reactivate\n")
    (princ "S attention-only   w agent-waiting   A show archived\n")
    (princ "P pull+rebase all (C-u = dry run)   W web server (C-u = export)\n")))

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
  (define-key map (kbd "RET") #'overmind-dired)
  (define-key map (kbd "o")   #'overmind-dired)
  (define-key map (kbd "m")   #'overmind-magit)
  (define-key map (kbd "t")   #'overmind-terminal)
  (define-key map (kbd "l")   #'overmind-llm)
  (define-key map (kbd "v")   #'overmind-view-llm)
  (define-key map (kbd "S")   #'overmind-toggle-attention)
  (define-key map (kbd "A")   #'overmind-toggle-archived)
  (define-key map (kbd "w")   #'overmind-toggle-waiting)
  (define-key map (kbd "c")   #'overmind-mark-done)
  (define-key map (kbd "x")   #'overmind-archive)
  (define-key map (kbd "u")   #'overmind-reactivate)
  (define-key map (kbd "P")   #'overmind-pull-all)
  (define-key map (kbd "W")   #'overmind-web-serve)
  (define-key map (kbd "?")   #'overmind-legend))

(define-derived-mode overmind-mode tabulated-list-mode "Overmind"
  "Major mode for the Overmind project dashboard."
  (setq tabulated-list-format
        [("Project" 26 t)
         ("Branch" 18 t)
         ("Dirty" 8 t)
         ("↑↓" 6 t)
         ("Idle" 7 overmind--idle-sort)
         ("LLM" 5 t)
         ("Status" 28 t)])
  (setq tabulated-list-padding 1)
  (setq tabulated-list-sort-key nil)   ; keep scanner's attention ordering
  ;; Column titles live in the header line (set by `tabulated-list-init-header');
  ;; the live summary + key hints go in the mode line so both are visible.
  (setq-local mode-line-format
              '("%e " mode-line-buffer-identification
                "  " (:eval overmind--summary)
                "   " (:propertize "?:legend g:refresh l:LLM P:pull W:web"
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
      (overmind-mode)
      (overmind--refresh))
    (pop-to-buffer-same-window buf)))

(provide 'overmind)

;;; overmind.el ends here

;;; emacs-shot.el --- Screenshot the dashboard over the demo home -*- lexical-binding: t; -*-

;; Run by docs/demo/make-screenshots: emacs -Q -l docs/demo/emacs-shot.el
;; with HOME pointing at the demo home, OVERMIND_SRC at the repository and
;; OVERMIND_SHOT at the PNG to write.  agent-shell is faked (as in the ERT
;; suite) so a few rows show live agents; plan limits are made up.

;;; Code:

(require 'cl-lib)

(defvar overmind-shot-file (getenv "OVERMIND_SHOT"))
(defvar overmind-shot-follow (let ((p (getenv "OVERMIND_SHOT_FOLLOW")))
                               (and p (not (string-empty-p p)) p))
  "When set, the name of a project to put point on with the details window.")

(setq inhibit-startup-screen t
      initial-scratch-message nil
      ring-bell-function #'ignore
      frame-title-format "Overmind")
(menu-bar-mode -1)
(tool-bar-mode -1)
(scroll-bar-mode -1)
(blink-cursor-mode -1)
(load-theme 'modus-vivendi t)

(setq load-prefer-newer t)
(add-to-list 'load-path (getenv "OVERMIND_SRC"))
(require 'overmind)
(setq overmind-watch-notify nil)

;; Fake agent-shell ----------------------------------------------------------

(defvar-local agent-shell--state nil)
(defvar overmind-shot--shells nil "List of (BUFFER STATE TIME).")

(defun overmind-shot--shell (project state title ago &optional tool-calls)
  "A fake shell in PROJECT (under ~/dev) in STATE, AGO seconds since activity."
  (let ((b (generate-new-buffer (format "Claude Agent @ %s" project))))
    (with-current-buffer b
      (setq default-directory (expand-file-name (concat "~/dev/" project "/")))
      (setq agent-shell--state `((:client . fake)
                                 (:session . ((:title . ,title)))
                                 (:tool-calls . ,tool-calls))))
    (push (list b state (time-subtract nil ago)) overmind-shot--shells)))

(defun overmind-shot--permission (title)
  `(("t1" . ((:title . ,title)
             (:permission-request-id . "req-t1")
             (:permission-actions
              . (((:kind . "allow_once") (:option-id . "ok") (:option . "Allow"))
                 ((:kind . "reject_once") (:option-id . "no") (:option . "Reject"))))))))

(overmind-shot--shell "pixel-forge" 'busy "Profile the flood fill" 40)
(overmind-shot--shell "pixel-forge" 'busy "Add an undo history to the canvas" 600)
(overmind-shot--shell "trail-maps" 'blocked "Render elevation profiles for GPX tracks" 120
                      (overmind-shot--permission "git push -u origin tile-cache"))
(overmind-shot--shell "weather-station" 'ready "Read the BME280 sensor over I2C" 300)

(defun agent-shell-buffers () (mapcar #'car overmind-shot--shells))
(defun agent-shell-status (&rest args)
  (nth 1 (assq (plist-get args :shell-buffer) overmind-shot--shells)))
(defun agent-shell-last-activity-time (&rest args)
  (nth 2 (assq (plist-get args :shell-buffer) overmind-shot--shells)))

;; Made-up plan limits instead of asking Claude Code -------------------------

(defun overmind--usage-refresh (&optional _force)
  (setq overmind--usage
        `(:agents ((:id "claude" :name "Claude Code" :last_active ,(float-time)
                    :limits (:windows ((:label "5h" :percent 42)
                                       (:label "week" :percent 23)))))))
  (overmind--usage-redisplay))

;; Shoot ---------------------------------------------------------------------

(defun overmind-shot--take ()
  (with-current-buffer "*overmind*"
    (goto-char (point-min))
    (when overmind-shot-follow
      (search-forward overmind-shot-follow)
      (beginning-of-line)
      (overmind-toggle-follow)))
  (message nil)
  (redisplay t)
  (let ((data (x-export-frames nil 'png)))
    (with-temp-file overmind-shot-file
      (set-buffer-multibyte nil)
      (insert data)))
  (kill-emacs 0))

(defun overmind-shot--wait (tries)
  (if (and (> tries 0)
           (not (buffer-local-value 'overmind--projects (get-buffer "*overmind*"))))
      (run-at-time 0.2 nil #'overmind-shot--wait (1- tries))
    (run-at-time 0.5 nil #'overmind-shot--take)))

(add-hook 'emacs-startup-hook
          (lambda ()
            (overmind)
            (delete-other-windows)
            (overmind-shot--wait 50)))

;;; emacs-shot.el ends here

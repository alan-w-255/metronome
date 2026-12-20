;;; metronome.el --- The missing metronome for GNU Emacs -*- lexical-binding: t; -*-

;; Copyright (C) 2020-2023 Jonathan Gregory

;; Version: 0.2
;; Package-Requires: ((emacs "25.1"))
;; URL: https://git.sr.ht/~jagrg/metronome
;; Author: Jonathan Gregory <jagrg at posteo dot com>

;; This program is free software; you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;; This program is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.

;; You should have received a copy of the GNU General Public License
;; along with this program.  If not, see <http://www.gnu.org/licenses/>.

;;; Commentary:

;; This is a very simple metronome for GNU Emacs. To install it from
;; source, add metronome.el to your load path and require it. Then M-x
;; metronome to play/pause, and C-u M-x metronome to set a new tempo.
;;
;; When SoX is available, timing is driven by an external player
;; process so Emacs stutters and garbage collection do not affect the
;; beat. Without SoX, it falls back to an Emacs timer.

;; (require 'metronome)
;; (global-set-key (kbd "C-c m") 'metronome)

;;; Code:

(require 'timer)

(defgroup metronome nil
  "Metronome utilities."
  :group 'metronome)

(defcustom metronome-click
  (when load-file-name
    (concat (file-name-directory load-file-name) "sounds/low.wav"))
  "The filename of the click sound."
  :type 'file)

(defcustom metronome-accent
  (when load-file-name
    (concat (file-name-directory load-file-name) "sounds/high.wav"))
  "The filename of the accented click sound.
If nil or not readable, `metronome-click' is used for every beat."
  :type '(choice (const :tag "None" nil) file))

(defcustom metronome-beats-per-bar 4
  "Number of beats per bar."
  :type 'integer)

(defcustom metronome-accent-beat 1
  "Beat within each bar to accent, counting from 1.
If nil or outside 1..`metronome-beats-per-bar', no accent is used."
  :type '(choice (const :tag "None" nil) integer))

(defcustom metronome-backend 'auto
  "Timing backend used to drive the metronome.
`auto' uses an external SoX process when `sox' is available and
falls back to an Emacs timer otherwise.  `external' requires SoX.
`timer' always uses an Emacs timer; its timing is affected when
Emacs is busy."
  :type '(choice (const :tag "Automatic" auto)
                 (const :tag "External process (SoX)" external)
                 (const :tag "Emacs timer" timer)))

(defcustom metronome-beat-hook nil
  "Hook run on each beat for visual feedback.
This hook is intended for lightweight visual updates.  Audio
playback is driven by the external process backend and does not
depend on this hook being run on time."
  :type 'hook)

(defcustom metronome-keep-awake-frequency 19000
  "Frequency in Hz of a quiet continuous tone mixed into the loop.
Some audio devices mute or suspend their output when the stream
contains only silence for a while.  A quiet high-frequency tone keeps
the device awake without being audible.  Set to nil to disable."
  :type '(choice (const :tag "Disabled" nil) number))

(defcustom metronome-keep-awake-level 0.01
  "Amplitude of `metronome-keep-awake-frequency' relative to full scale.
The default is about -40 dBFS and is normally inaudible."
  :type 'number)

(defconst metronome--sample-rate 44100
  "Sample rate used for generated click loops.")

(defvar metronome-timer nil
  "Handle of the active metronome timer or player process.")

(defvar metronome-tempo nil
  "The last tempo defined.")

(defvar metronome-paused-p nil
  "Whether the metronome is paused.")

(defvar metronome--beat-timer nil
  "Timer used to run `metronome-beat-hook'.")

(defvar metronome--loop-file nil
  "Temporary WAV loop played by the external metronome process.")

(defvar metronome--beat-index 0
  "Current beat within the bar for the Emacs timer backend.")


;;; Core functions

(defun metronome-play-click (&optional file)
  "Play a click sound.
With optional FILE, play FILE instead of `metronome-click'."
  (play-sound `(sound :file ,(or file metronome-click))))

(defun metronome-duration (bpm)
  "Calculate the duration in seconds between cycles."
  (/ 60 (float bpm)))

(defun metronome--sox-program ()
  "Return the path to the SoX executable, or nil if unavailable."
  (executable-find "sox"))

(defun metronome--use-external-p ()
  "Return non-nil when beats should be driven by an external process."
  (cond
   ((eq metronome-backend 'timer) nil)
   ((eq metronome-backend 'external)
    (unless (metronome--sox-program)
      (user-error "SoX (`sox') is required for the external metronome backend"))
    t)
   (t (and (metronome--sox-program) t))))

(defun metronome--delete-loop-file ()
  "Delete the temporary metronome loop file, if any."
  (when metronome--loop-file
    (ignore-errors (delete-file metronome--loop-file))
    (setq metronome--loop-file nil)))

(defun metronome--run-beat-hook ()
  "Run `metronome-beat-hook'."
  (run-hooks 'metronome-beat-hook))

(defun metronome--beats-per-bar ()
  "Return the normalized number of beats per bar."
  (if (and (integerp metronome-beats-per-bar)
           (> metronome-beats-per-bar 0))
      metronome-beats-per-bar
    1))

(defun metronome--accent-beat-index ()
  "Return the valid accent beat index, or nil if accents are disabled."
  (let ((beats (metronome--beats-per-bar)))
    (and (integerp metronome-accent-beat)
         (<= 1 metronome-accent-beat beats)
         metronome-accent-beat)))

(defun metronome--accent-file ()
  "Return the accent click file if configured and readable, or nil."
  (and metronome-accent
       (file-readable-p metronome-accent)
       (expand-file-name metronome-accent)))

(defun metronome--click-file ()
  "Return the normalized main click file, or signal an error."
  (unless (and metronome-click (file-readable-p metronome-click))
    (user-error "Metronome click sound not found: %s" metronome-click))
  (expand-file-name metronome-click))

(defun metronome--sox-run (sox message args)
  "Run SOX with argument list ARGS.
Signal an error with MESSAGE on failure."
  (unless (eql 0 (apply #'call-process sox nil nil nil args))
    (error "%s" message)))

(defun metronome--make-temp-wav ()
  "Create and return a temporary WAV file name."
  (make-temp-file "metronome-" nil ".wav"))

(defun metronome--keep-awake-p ()
  "Return non-nil when a keep-awake tone should be mixed into the loop."
  (and (numberp metronome-keep-awake-frequency)
       (> metronome-keep-awake-frequency 0)
       (numberp metronome-keep-awake-level)
       (> metronome-keep-awake-level 0)))

(defun metronome--fill-segment (sox click samples file)
  "Use SOX to render CLICK padded to SAMPLES frames into FILE."
  (let ((rate (number-to-string metronome--sample-rate))
        (samples-str (format "%ds" samples)))
    (metronome--sox-run
     sox "SoX failed to generate the metronome click segment"
     (list "-D" click "-r" rate "-c" "2" file
           "rate" rate "pad" "0" samples-str "trim" "0" samples-str))))

(defun metronome--write-tone (sox samples file)
  "Write a continuous keep-awake tone of SAMPLES frames to FILE using SOX."
  (let ((rate (number-to-string metronome--sample-rate))
        (duration (format "%.9f"
                          (/ samples (float metronome--sample-rate)))))
    (metronome--sox-run
     sox "SoX failed to generate keep-awake tone"
     (list "-D" "-n" "-r" rate "-c" "2" "-b" "16" file
           "synth" duration
           "sine" (number-to-string metronome-keep-awake-frequency)
           "vol" (number-to-string metronome-keep-awake-level)))))

(defun metronome--make-loop-file (bpm sox)
  "Create a seamless bar-length WAV loop for BPM using SOX.
Return the name of the generated file."
  (let* ((click (metronome--click-file))
         (beats (metronome--beats-per-bar))
         (accent-beat (metronome--accent-beat-index))
         (accent (and accent-beat (metronome--accent-file)))
         (samples (max 1 (round (* metronome--sample-rate
                                   (/ 60.0 (float bpm))))))
         (total-samples (* beats samples))
         (total-str (format "%ds" total-samples))
         (keep-awake (metronome--keep-awake-p))
         (loop-file (metronome--make-temp-wav))
         (concat-file (if keep-awake
                          (metronome--make-temp-wav)
                        loop-file))
         (low-file (metronome--make-temp-wav))
         (high-file (and accent (metronome--make-temp-wav)))
         (tone-file (and keep-awake (metronome--make-temp-wav)))
         (success nil))
    (unwind-protect
        (progn
          (metronome--fill-segment sox click samples low-file)
          (when high-file
            (metronome--fill-segment sox accent samples high-file))
          (let ((inputs
                 (mapcar (lambda (beat)
                           (if (and high-file (= beat accent-beat))
                               high-file
                             low-file))
                         (number-sequence 1 beats))))
            (metronome--sox-run
             sox "SoX failed to concatenate the metronome loop"
             (append inputs (list concat-file))))
          (when keep-awake
            (metronome--write-tone sox total-samples tone-file)
            (metronome--sox-run
             sox "SoX failed to mix keep-awake tone"
             (list "-D" "-m" concat-file tone-file loop-file
                   "vol" "2" "trim" "0" total-str)))
          (setq success t)
          loop-file)
      (dolist (file (delq nil (list low-file high-file tone-file)))
        (ignore-errors (delete-file file)))
      (unless (equal concat-file loop-file)
        (ignore-errors (delete-file concat-file)))
      (unless success
        (ignore-errors (delete-file loop-file))))))

(defun metronome--start-external (bpm)
  "Start the external SoX player process at BPM."
  (let* ((sox (metronome--sox-program))
         (interval (metronome-duration bpm))
         (loop-file (metronome--make-loop-file bpm sox))
         (process (condition-case err
                      (make-process
                       :name "metronome"
                       :command (list sox "-q" loop-file "-d" "repeat" "-")
                       :buffer nil
                       :noquery t
                       :sentinel #'metronome--process-sentinel)
                    (error
                     (ignore-errors (delete-file loop-file))
                     (signal (car err) (cdr err))))))
    (setq metronome--loop-file loop-file
          metronome-timer process)
    (when metronome-beat-hook
      (setq metronome--beat-timer
            (run-at-time nil interval #'metronome--run-beat-hook)))))

(defun metronome--process-sentinel (process _event)
  "Handle PROCESS exit and reset state if it exited on its own."
  (when (and (eq process metronome-timer)
             (not (process-live-p process)))
    (setq metronome-timer nil)
    (when metronome--beat-timer
      (cancel-timer metronome--beat-timer)
      (setq metronome--beat-timer nil))
    (metronome--delete-loop-file)
    (unless metronome-paused-p
      (setq metronome-paused-p t)
      (message "Metronome player exited unexpectedly"))))

(defun metronome--timer-beat ()
  "Play a beat using the Emacs timer backend."
  (metronome--run-beat-hook)
  (let* ((beats (metronome--beats-per-bar))
         (accent-beat (metronome--accent-beat-index))
         (accent (and accent-beat (metronome--accent-file))))
    (setq metronome--beat-index
          (1+ (% metronome--beat-index beats)))
    (metronome-play-click
     (if (and accent (= metronome--beat-index accent-beat))
         accent
       metronome-click))))

(defun metronome-cancel-timers ()
  "Cancel all metronome timers and stop any external player process."
  (when metronome--beat-timer
    (cancel-timer metronome--beat-timer)
    (setq metronome--beat-timer nil))
  (let ((handle metronome-timer))
    (setq metronome-timer nil)
    (cond
     ((timerp handle)
      (cancel-timer handle))
     ((processp handle)
      (when (process-live-p handle)
        (delete-process handle))))))

(defun metronome--cleanup ()
  "Stop the metronome and remove temporary files."
  (ignore-errors (metronome-cancel-timers))
  (metronome--delete-loop-file))

(defun metronome-stop ()
  "Stop the metronome."
  (metronome-cancel-timers)
  (metronome--delete-loop-file)
  (setq metronome-tempo nil
        metronome-paused-p nil))

(defun metronome-start (bpm)
  "Start metronome at BPM beats per minute.
BPM can be a number or a symbol, in which case prompt for a new
tempo."
  (metronome-stop)
  (let* ((tempo (if (numberp bpm)
                    bpm
                  (string-to-number
                   (read-from-minibuffer "Tempo: "))))
         (tempo (if (> tempo 0) tempo 120))
         (interval (metronome-duration tempo)))
    (if (metronome--use-external-p)
        (metronome--start-external tempo)
      (setq metronome-timer
            (run-at-time nil interval #'metronome--timer-beat)))
    (setq metronome-tempo tempo
          metronome-paused-p nil
          metronome--beat-index 0)))

(defun metronome-pause ()
  "Pause the metronome."
  (when (or metronome-timer metronome--beat-timer)
    (metronome-cancel-timers)
    (metronome--delete-loop-file)
    (setq metronome-paused-p t)))

(defun metronome-resume ()
  "Resume the metronome."
  (let ((last-bpm metronome-tempo))
    (if last-bpm
        (metronome-start last-bpm)
      (metronome-start 'prompt))))


;;;###autoload
(defun metronome-set-tempo ()
  "Set a new tempo."
  (interactive)
  (metronome-start 'prompt))

;;;###autoload
(defun metronome (arg)
  "Start/pause/resume metronome.
With a prefix ARG, prompt for a new tempo."
  (interactive "P")
  (cond
   (arg (metronome-start 'prompt))
   (metronome-paused-p (metronome-resume))
   ((null metronome-tempo) (metronome-start 'prompt))
   (t (metronome-pause))))

(add-hook 'kill-emacs-hook #'metronome--cleanup)

(provide 'metronome)
;;; metronome.el ends here

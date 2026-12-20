[![MELPA](https://melpa.org/packages/metronome-badge.svg)](https://melpa.org/#/metronome)

# metronome.el

The missing metronome for GNU Emacs.


## Installation

This package is available in the MELPA repository and can be installed
from the Emacs package manager. To install it from source, add
`metronome.el` to your load path and require it:

```
(add-to-list 'load-path "/path/to/metronome.el")
(require 'metronome)
(global-set-key (kbd "C-c m") 'metronome)
```


## Accurate timing with SoX

When the `sox` command is available, the metronome generates a
seamless bar-length loop and plays it in a long-running external SoX
process. Timing is therefore independent of Emacs: garbage
collection, redisplay, or other Emacs work no longer shift the beat.
Without SoX, it falls back to an Emacs timer.

To force a backend, customize `metronome-backend`: `'external`
requires SoX, while `'timer` uses the old Emacs timer implementation.
On Debian/Ubuntu, SoX can be installed with `sudo apt install sox`;
on macOS, with `brew install sox`.

Some USB audio codecs mute or suspend their output when the stream
contains only silence. The generated loop therefore includes a very
quiet continuous 19 kHz tone. Customize
`metronome-keep-awake-frequency` (set it to `nil` to disable) and
`metronome-keep-awake-level` to adjust or turn it off.


## Usage

```
M-x metronome RET 120 RET
```

then `M-x metronome` to pause/resume, and `C-u M-x metronome` to set a
new tempo. See the
[wiki](https://gitlab.com/jagrg/metronome/-/wikis/pages) for more
information.


## Accents

Customize `metronome-beats-per-bar` and `metronome-accent-beat` to
play an accented click (default: `sounds/high.wav`, customizable via
`metronome-accent`) on a chosen beat of every bar.  For example, to
accent the first beat of a 4/4 bar:

```lisp
(setq metronome-beats-per-bar 4
      metronome-accent-beat 1)
```

Set `metronome-accent-beat` to `nil` to disable accents.


## Flashing the modeline on every beat

```lisp
(defun metronome-flash-mode-line ()
  (let ((visible-bell nil)
        (ring-bell-function
         (lambda ()
           (invert-face 'mode-line)
           (run-with-timer 0.1 nil #'invert-face 'mode-line))))
    (beep)))

(add-hook 'metronome-beat-hook #'metronome-flash-mode-line)
```

With the external backend, `metronome-beat-hook` is driven by a
best-effort Emacs timer for visual feedback; the audio beats remain
accurate even if the visual update is delayed by Emacs.


## Interacting with the metronome outside Emacs

```bash
#!/usr/bin/env bash

timer=$(emacsclient -e "(or metronome-timer metronome-tempo)");

if [ $# -eq 1 ] || [ "$timer" == nil ]
then
    tempo=$(zenity --entry --title "Metronome" --text "Tempo: ")
    emacsclient -e -a "" "(metronome-start $tempo)"
else
    emacsclient -e "(call-interactively #'metronome)"
fi
```


## A note on accuracy

With the SoX backend, beat timing is handled by the external player
process and the audio device, so it is unaffected by Emacs being busy
or collecting garbage. Visual feedback via `metronome-beat-hook` is
still subject to Emacs' scheduler. Without SoX, the fallback timer is
only as reliable as Emacs itself, so installing SoX is recommended.


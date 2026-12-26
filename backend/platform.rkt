#lang racket/base

;; Data directory resolution, following the family layout:
;;   macOS    ~/Library/Application Support/patchbay
;;   Windows  %APPDATA%/patchbay
;;   Linux    ~/.config/patchbay
;; PATCHBAY_DATA_DIR overrides everything (tests and CI sandboxes).

(require racket/file
         racket/path
         racket/string)

(provide app-data-dir
         ensure-app-data-dir!)

(define (base-dir)
  (case (system-type)
    [(macosx)
     (build-path (find-system-path 'home-dir)
                 "Library" "Application Support")]
    [(windows)
     (find-system-path 'pref-dir)]
    [else
     (find-system-path 'config-dir)]))

(define (env-override)
  (define env (getenv "PATCHBAY_DATA_DIR"))
  (and env (not (string=? env "")) (simple-form-path env)))

(define (app-data-dir)
  (or (env-override)
      (build-path (base-dir) "patchbay")))

(define (ensure-app-data-dir!)
  (define dir (app-data-dir))
  (unless (directory-exists? dir)
    (make-directory* dir))
  dir)

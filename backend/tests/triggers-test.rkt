#lang racket/base

;; String trigger contract (#37): a pattern split across two reads still
;; matches, one-shot triggers fire exactly once, the three actions reach
;; the right place, and the engine does not need a real pty.

(require rackunit
         racket/set
         "../pty/common.rkt"
         "../session.rkt"
         "../triggers.rkt")

(define sent '())
(define fake-pty
  (pty-handle (open-input-bytes #"")          ; reader (unused here)
              (lambda (bs) (set! sent (cons bs sent))) ; writer
              void void 0 void))
(define fake-session
  (session "s1" 'local "fake" fake-pty "" 0 '() 0 (set) #f #f #f #f))

(define mgr (make-manager))
(with-handlers ([exn:fail? void])
  (hash-set! (manager-sessions mgr) "s1" fake-session))
(triggers-install! mgr)
(define hook (session-output-hook))

;; --- send: pattern straddles two reads --------------------------------------

(define sounds 0)
(define opened '())
(parameterize ([sound-player (lambda () (set! sounds (add1 sounds)))]
               [url-opener (lambda (url) (set! opened (cons url opened)))])
  (define t (add-trigger! "s1" "PROMPT> " 'send "go\r\n"))
  (hook fake-session #"hello PRO")
  (check-equal? sent '() "no match yet")
  (hook fake-session #"MPT> ok")
  (check-equal? (reverse sent) (list #"go\r\n") "command sent once the prompt is complete")
  (hook fake-session #"more PROMPT> again")
  (check-equal? (length sent) 1 "one-shot trigger is gone after firing")
  (check-equal? (list-triggers "s1") '() "fired one-shot trigger removed")

  ;; --- sound and open-url ---------------------------------------------------

  (add-trigger! "s1" "ERROR" 'sound "" #:once? #f)
  (hook fake-session #"[ERROR] x [ERROR] y")
  (check-equal? sounds 1 "fires once per read that contains the pattern")
  (hook fake-session #"[ERROR] z")
  (check-equal? sounds 2 "a repeating trigger keeps firing on later reads")

  (define u (add-trigger! "s1" "see http" 'open-url "https://example.invalid/doc"))
  (hook fake-session #"see http")
  (check-equal? opened '("https://example.invalid/doc"))

  ;; --- listing and removal ----------------------------------------------------
  (define listed (list-triggers "s1"))
  ;; the fired one-shot open-url trigger is already removed
  (check-equal? (map (lambda (h) (hash-ref h 'action)) listed) '("sound"))
  (check-true (remove-trigger! (hash-ref (car listed) 'id)))
  (check-false (remove-trigger! "nope"))
  (check-equal? (list-triggers "s1") '()))

;; --- validation ---------------------------------------------------------------

(check-exn exn:fail? (lambda () (add-trigger! "s1" "x" 'reboot)))
(check-exn exn:fail? (lambda () (add-trigger! "s1" "" 'send)))

(displayln "triggers-test: ok")

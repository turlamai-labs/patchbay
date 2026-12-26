#lang racket/base

;; String triggers (#37, gap 1): watch a session's output for a plain
;; string and run an action — send a string, play a sound, open a URL.
;; Typical use: wait for the bootloader prompt, then send a command.
;;
;; Matching runs on the session output hook (see session.rkt), so every
;; consumer — UI stream, TCP share, log — sees the same bytes and the
;; trigger sees the same stream. A short tail per session lets a pattern
;; that straddles two reads still match.

(require racket/bytes
         racket/string
         (prefix-in session: "session.rkt"))

(provide (struct-out trigger)
         add-trigger!
         remove-trigger!
         list-triggers
         trigger->hash
         triggers-install!
         sound-player
         url-opener)

;; id        opaque id
;; session   session id
;; pattern   plain string (not a regexp)
;; action    'send | 'sound | 'open-url
;; payload   string to send / URL to open ('' for sound)
;; once?     fire one time only (default: the "wait for prompt" case)
(struct trigger (id session pattern action payload once? [fired? #:mutable])
  #:transparent)

(define registry (make-hash))          ; id -> trigger
(define by-session (make-hash))        ; session id -> (listof trigger)
(define tails (make-hash))             ; session id -> bytes tail
(define registry-lock (make-semaphore 1))

(define tail-limit 512)

;; The engine does not own a sound player or a browser: the host app
;; installs them. Without a player, 'sound writes a BEL to stderr so a
;; headless run still shows that the trigger fired.
(define sound-player (make-parameter #f))
(define url-opener (make-parameter #f))

(define (new-id!) (format "tr~a~a" (current-milliseconds) (random 100000)))

(define (add-trigger! session-id pattern action [payload ""] #:once? [once? #t])
  (unless (member action '(send sound open-url))
    (error 'trigger "unknown action ~a" action))
  (when (string=? pattern "")
    (error 'trigger "pattern must not be empty"))
  (define t (trigger (new-id!) session-id pattern action payload once? #f))
  (call-with-semaphore
   registry-lock
   (lambda ()
     (hash-set! registry (trigger-id t) t)
     (hash-set! by-session session-id (append (hash-ref by-session session-id '()) (list t)))))
  t)

(define (remove-trigger! id)
  (define t (hash-ref registry id #f))
  (when t
    (call-with-semaphore
     registry-lock
     (lambda ()
       (hash-remove! registry id)
       (hash-update! by-session (trigger-session t)
                     (lambda (xs) (filter (lambda (x) (not (eq? x t))) xs))
                     '()))))
  (and t #t))

(define (list-triggers [session-id #f])
  (define ts
    (if session-id
        (hash-ref by-session session-id '())
        (hash-keys->values registry)))
  (for/list ([t (in-list ts)]) (trigger->hash t)))

(define (trigger->hash t)
  (hasheq 'id (trigger-id t)
          'session (trigger-session t)
          'pattern (trigger-pattern t)
          'action (symbol->string (trigger-action t))
          'payload (trigger-payload t)
          'once (and (trigger-once? t) #t)
          'fired (and (trigger-fired? t) #t)))

(define (hash-keys->values h) (hash-values h))

;; Fire one trigger. 'send writes straight into the pty through the
;; manager's writer, so the bytes reach the child exactly as if typed.
(define (fire! mgr t)
  (case (trigger-action t)
    [(send)
     (session:write-session! mgr (trigger-session t)
                             (string->bytes/utf-8 (trigger-payload t)))]
    [(sound)
     (define player (sound-player))
     (if player (player) (eprintf "\a"))]
    [(open-url)
     (define opener (url-opener))
     (when opener (opener (trigger-payload t)))]))

;; The output hook: keep a tail, test every trigger of that session,
;; drop one-shot triggers after they fire.
(define (run-triggers! mgr s bs)
  (define sid (session:session-id s))
  (define text
    (bytes-append (hash-ref tails sid #"") bs))
  (hash-set! tails sid
             (if (> (bytes-length text) tail-limit)
                 (subbytes text (- (bytes-length text) tail-limit))
                 text))
  (for ([t (in-list (hash-ref by-session sid '()))]
        #:unless (and (trigger-once? t) (trigger-fired? t)))
    (define pat (string->bytes/utf-8 (trigger-pattern t)))
    (when (regexp-match (regexp-quote pat) text)
      (set-trigger-fired?! t #t)
      (with-handlers ([exn:fail? (lambda (e) (eprintf "trigger ~a: ~a\n"
                                                       (trigger-id t) (exn-message e)))])
        (fire! mgr t))
      (when (trigger-once? t) (remove-trigger! (trigger-id t))))))

;; Plug the engine into session output. Call once after the manager
;; exists (main.rkt does it at startup; tests call it with their own
;; manager).
(define (triggers-install! mgr)
  (session:session-output-hook (lambda (s bs) (run-triggers! mgr s bs))))

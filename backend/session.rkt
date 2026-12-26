#lang racket/base

;; Terminal session manager: one pty + one sidecar child per session,
;; with a bounded scrollback ring for re-attach and a broadcast pump that
;; feeds every streaming subscriber. Session state lives in this process
;; only — nothing about a live session persists.

(require json
         racket/file
         racket/format
         racket/match
         racket/path
         racket/random
         racket/runtime-path
         racket/set
         racket/string
         "platform.rkt"
         "pty.rkt")

(define-runtime-path serial-mod "pty/serial.rkt")
(define-runtime-path netstream-mod "netstream.rkt")

;; Scrollback retained for re-attach (bytes).
(define ring-cap (* 512 1024))

(struct session
  (id              ; opaque session id
   kind            ; 'ssh | 'local
   label           ; display label (host or command)
   pty             ; pty-handle
   command         ; full argv list for diagnostics
   started-at      ; seconds
   ;; mutable below — accessed under the manager semaphore
   ring            ; oldest-first list of byte strings
   ring-size
   subscribers     ; set of output ports (one per stream consumer)
   closed?         ; sealed after child exit
   exit-status
   log-file        ; output port when logging/recording is on
   record-start)   ; ms epoch when .cast recording began, #f otherwise
  #:transparent
  #:mutable)

(struct manager (lock sessions)) ; sessions: mutable hash id -> session

(define (make-manager)
  (manager (make-semaphore 1) (make-hash)))

(define (new-id!)
  (bytes->hex-string (crypto-random-bytes 12)))

(define (bytes->hex-string b)
  (apply string-append
         (for/list ([byte (in-bytes b)])
           (~r byte #:base 16 #:min-width 2 #:pad-string "0"))))

(define (lock! mgr) (semaphore-wait (manager-lock mgr)))
(define (unlock! mgr) (semaphore-post (manager-lock mgr)))

;; Observers of session output (string triggers install themselves here).
;; Called with the session and the fresh bytes, outside the manager lock.
(define output-hook (make-parameter void))

;; ---- ring & subscribers (all under mgr lock) -----------------------------

(define (ring-append! s bs)
  (define lst (append (session-ring s) (list bs)))
  (define total (+ (bytes-length bs) (session-ring-size s)))
  (let loop ([lst lst] [size total])
    (cond
      [(and (> size ring-cap) (pair? (cdr lst)))
       (loop (cdr lst) (- size (bytes-length (car lst))))]
      [else
       (set-session-ring! s lst)
       (set-session-ring-size! s size)])))

(define (ring-bytes s)
  (apply bytes-append (session-ring s)))

(define (drop-subscriber! s port)
  (set-session-subscribers! s (set-remove (session-subscribers s) port)))

(define (broadcast! s bs)
  (for ([port (in-set (session-subscribers s))])
    (with-handlers ([exn:fail? (lambda (_) (drop-subscriber! s port))])
      (write-bytes bs port)
      (flush-output port))))

;; ---- session lifecycle ---------------------------------------------------

;; Signal control on a serial session: action 'break | 'dtr | 'rts
;; (dtr/rts toggle, the resulting level comes back as a symbol).
;; Non-serial sessions refuse.
(define (serial-signal! mgr id action)
  (define s (get-session mgr id))
  (unless s (error 'serial/signal "unknown session"))
  (unless (eq? (session-kind s) 'serial)
    (error 'serial/signal "signal control needs a serial session"))
  ((dynamic-require serial-mod 'serial-control!)
   (session-pty s) action))

;; spec: (hash 'kind "ssh"|"local"|"telnet"|"mosh"|"adb"|"tcp"|"serial"
;;             'label string? 'command path-string?
;;             'args (listof string?))
;; "tcp" carries host/port (raw engine stream); "serial" carries device +
;; line params; everything else is a sidecar command.
(define (open-session! mgr spec #:cols [cols 80] #:rows [rows 24])
  (define kind
    (match (hash-ref spec 'kind)
      ["ssh" 'ssh]
      ["telnet" 'telnet]
      ["mosh" 'mosh]
      ["adb" 'adb]
      ["tcp" 'tcp]
      ["tool" 'tool]
      ["serial" 'serial]
      [_ 'local]))
  (define handle
    (case kind
      [(serial)
       ;; Serial is not a sidecar: the device file opens directly with
       ;; one termios configuration (see pty/serial.rkt). No cols/rows.
       ((dynamic-require serial-mod 'serial-open)
        #:device (hash-ref spec 'device)
        #:baud (hash-ref spec 'baud 115200)
        #:databits (hash-ref spec 'databits 8)
        #:parity (hash-ref spec 'parity "none")
        #:stopbits (hash-ref spec 'stopbits 1)
        #:flow (hash-ref spec 'flow "none"))]
      [(tcp)
       ;; Plain TCP stream (OpenOCD console, RTT port, raw net targets):
       ;; the engine connects; no child process.
       ((dynamic-require netstream-mod 'tcp-open-stream)
        #:host (hash-ref spec 'host "127.0.0.1")
        #:port (hash-ref spec 'port 23))]
      [else
       (pty-open* #:command (hash-ref spec 'command)
                  #:args (hash-ref spec 'args)
                  #:cwd (hash-ref spec 'cwd "")
                  #:cols cols
                  #:rows rows)]))
  (define s
    (session (new-id!) kind
             (hash-ref spec 'label)
             handle
             ;; Diagnostics argv: sidecar kinds carry command/args;
             ;; serial/tcp specs carry the device/host instead — keep
             ;; something honest here for both.
             (case kind
               [(serial) (list (hash-ref spec 'device "(serial)"))]
               [(tcp) (list (format "~a:~a"
                                    (hash-ref spec 'host "?")
                                    (hash-ref spec 'port "?")))]
               [else (list* (hash-ref spec 'command "(unknown)")
                            (hash-ref spec 'args '()))])
             (current-seconds)
             '() 0 (set) #f #f #f #f))
  ;; The pump thread reads child output until EOF (child exit or close),
  ;; appends to the scrollback ring and fans out to every subscriber.
  ;; read-bytes-avail! (not read-bytes): it returns as soon as ANY byte
  ;; arrives — read-bytes would block until the full buffer fills, which
  ;; never happens for a shell prompt's few bytes.
  (define pump-buf (make-bytes 65536))
  (thread
   (lambda ()
     (let loop ()
       (define n
         (with-handlers ([exn:fail? (lambda (_) eof)])
           (read-bytes-avail! pump-buf (pty-handle-reader (session-pty s)))))
       (define bs
         (cond [(eof-object? n) eof]
               [(and (number? n) (> n 0)) (subbytes pump-buf 0 n)]
               [else eof]))
       (cond
         [(eof-object? bs)
          (lock! mgr)
          (set-session-closed?! s #t)
          (set-session-exit-status! s
                                    (pty-poll (session-pty s)))
          (for ([port (in-set (session-subscribers s))])
            (with-handlers ([exn:fail? void])
              (close-output-port port)))
          (set-session-subscribers! s (set))
          (unlock! mgr)]
         [else
          (lock! mgr)
          (ring-append! s bs)
          (broadcast! s bs)
          (define lf (session-log-file s))
          (when lf
            (with-handlers ([exn:fail? (lambda (_)
                                         (set-session-log-file! s #f))])
              (cond
                [(session-record-start s)
                 ;; asciinema v2 event: [elapsed-seconds, "o", data]
                 (define elapsed
                   (/ (- (current-inexact-milliseconds)
                         (session-record-start s))
                      1000))
                 (fprintf lf "[~a, \"o\", ~a]\n"
                          (~r elapsed #:precision '(= 6))
                          (jsexpr->string (bytes->string/utf-8 bs #\?)))
                 (flush-output lf)]
                [else
                 (write-bytes bs lf)
                 (flush-output lf)])))
          (unlock! mgr)
          ;; String triggers and other observers run outside the lock.
          ((output-hook) s bs)
          (loop)]))))
  (lock! mgr)
  (hash-set! (manager-sessions mgr) (session-id s) s)
  (unlock! mgr)
  s)

(define (pty-poll pty)
  ((pty-handle-poller pty)))

;; ---- session logging (opt-in per session) ----------------------------------

(define (log-dir)
  (build-path (ensure-app-data-dir!) "session-logs"))

;; Start logging an already-open session: the pump's next chunks append
;; to a fresh file named <label>-<timestamp>.log.
(define (start-logging! mgr id label [recording? #f])
  (define s (get-session mgr id))
  (and s
       (let ([dir (log-dir)])
         (unless (directory-exists? dir)
           (make-directory* dir))
         (define stamp
           (~r (current-seconds) #:base 10 #:min-width 10 #:pad-string "0"))
         (define safe
           (string-replace (string-replace label "/" "_") ".." "_"))
         (define path
           (build-path dir
                       (format "~a-~a~a"
                               safe stamp
                               (if recording? ".cast" ".log"))))
         (define out (open-output-file path #:exists 'truncate))
         ;; asciinema v2 header: the standard terminal-recording format
         ;; (playable with `asciinema play`, embeddable everywhere).
         (when recording?
           (fprintf out "{\"version\": 2, \"width\": 120, \"height\": 30, \"timestamp\": ~a, \"env\": {\"SHELL\": \"\", \"TERM\": \"xterm-256color\"}}\n"
                    (current-seconds))
           (flush-output out))
         (set-session-log-file! s out)
         (set-session-record-start! s (and recording? (current-inexact-milliseconds)))
         path)))

(define (stop-logging! mgr id)
  (define s (get-session mgr id))
  (when (and s (session-log-file s))
    (close-output-port (session-log-file s))
    (set-session-log-file! s #f))
  (and s #t))

;; ---- log archive management (Settings view) ---------------------------------

(define (list-log-files)
  (define dir (log-dir))
  (unless (directory-exists? dir) '())
  (for/list ([f (in-list (directory-list dir))]
             #:when (file-exists? (build-path dir f)))
    (hasheq 'name (path->string f)
            'bytes (file-size (build-path dir f))
            'modified (file-or-directory-modify-seconds
                       (build-path dir f)))))

(define (read-log-file name)
  (unless (regexp-match? #px"^[A-Za-z0-9._-]+$" name)
    (error 'logs "bad log name"))
  (define full (build-path (log-dir) name))
  (unless (file-exists? full) (error 'logs "no such log"))
  (file->bytes full))

(define (delete-log-file! name)
  (unless (regexp-match? #px"^[A-Za-z0-9._-]+$" name)
    (error 'logs "bad log name"))
  (define full (build-path (log-dir) name))
  (when (file-exists? full) (delete-file full))
  #t)

(define (get-session mgr id)
  (hash-ref (manager-sessions mgr) id #f))

(define (write-session! mgr id bs)
  (define s (get-session mgr id))
  (and s (not (session-closed? s))
       (begin ((pty-handle-writer (session-pty s)) bs) #t)))

(define (resize-session! mgr id cols rows)
  (define s (get-session mgr id))
  (and s (not (session-closed? s))
       (begin ((pty-handle-resizer (session-pty s)) cols rows) #t)))

;; Close: kill the child; the pump thread drains EOF and seals state.
(define (close-session! mgr id)
  (define s (get-session mgr id))
  (when s
    (unless (session-closed? s)
      ((pty-handle-closer (session-pty s))))
    (lock! mgr)
    (hash-remove! (manager-sessions mgr) id)
    (unlock! mgr))
  (and s #t))

;; Attach: returns the session plus replay bytes; `port` joins the live
;; subscriber set so the streaming writer can drain it.
(define (attach-session! mgr id port)
  (define s (get-session mgr id))
  (cond
    [s
     (lock! mgr)
     (define replay (ring-bytes s))
     (unless (session-closed? s)
       (set-session-subscribers!
        s (set-add (session-subscribers s) port)))
     (unlock! mgr)
     (values s replay)]
    [else (values #f #"")]))

;; Add one more streaming consumer to a live session and hand back the
;; scrollback replay for it. The caller owns the port. #f when the
;; session is unknown or closed.
(define (subscribe-port! mgr id port)
  (define s (get-session mgr id))
  (and s
       (not (session-closed? s))
       (let ([replay #f])
         (lock! mgr)
         (set-session-subscribers! s (set-add (session-subscribers s) port))
         (set! replay (ring-bytes s))
         (unlock! mgr)
         replay)))

;; Remove a consumer added by subscribe-port!; safe to call twice.
(define (unsubscribe-port! mgr id port)
  (define s (get-session mgr id))
  (when s
    (lock! mgr)
    (drop-subscriber! s port)
    (unlock! mgr)))

(define (list-sessions mgr)
  (for/list ([s (in-hash-values (manager-sessions mgr))])
    (hasheq 'id (session-id s)
            'kind (symbol->string (session-kind s))
            'label (session-label s)
            'startedAt (session-started-at s)
            'closed (session-closed? s)
            'ring-bytes (session-ring-size s)
            ;; Serial-only: the device path, so transfer jobs can refuse
            ;; a ZMODEM-family run while the line is held by a session.
            'device (and (eq? (session-kind s) 'serial)
                         (and (pair? (session-command s))
                              (format "~a" (car (session-command s))))))))

(provide (struct-out session)
         (struct-out manager)
         make-manager
         ;; Serial signal control (BREAK/DTR/RTS): delegates to the
         ;; serial module's handle registry; errors on non-serial
         ;; sessions or hardware-flow-controlled RTS.
         serial-signal!
         start-logging!
         stop-logging!
         list-log-files
         read-log-file
         delete-log-file!
         (rename-out [start-logging! start-recording!])
         open-session!
         get-session
         write-session!
         resize-session!
         close-session!
         attach-session!
         subscribe-port!
         unsubscribe-port!
         (rename-out [output-hook session-output-hook])
         list-sessions)

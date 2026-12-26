#lang racket/base

;; Session sharing (#37, gap 3): expose one live session on a local TCP
;; port so another tool (a script, a second terminal, a test harness)
;; can read the stream and type into it without going through the UI.
;;
;; A bridge owns one listener. Every accepted client is subscribed to the
;; session's output through `subscribe!` (which returns the scrollback
;; replay) and whatever the client sends is handed to `write!`. The
;; bridge knows nothing about sessions, so the tests drive it with plain
;; pipes.

(require racket/tcp)

(provide (struct-out bridge)
         make-tcp-bridge
         bridge-stop!
         get-bridge
         list-bridges)

(struct bridge (id            ; opaque id
                host
                port
                listener
                unsubscribe!  ; (-> output-port? void?)
                clients       ; mutable hash: output port -> input port
                [stopped? #:mutable])
  #:transparent)

(define registry (make-hash))       ; id -> bridge
(define registry-lock (make-semaphore 1))

(define (new-id!)
  (format "sh~a~a" (current-milliseconds) (random 100000)))

;; write!      : (-> bytes? any)
;; subscribe!  : (-> output-port? (or/c bytes? #f))  replay bytes for the new client
;; unsubscribe!: (-> output-port? void?)
(define (make-tcp-bridge write! subscribe! unsubscribe!
                        #:host [host "127.0.0.1"]
                        #:port [port 0])
  (define listener (tcp-listen port 16 #f host))
  (define-values (_addr bound-port _peer _peer-port) (tcp-addresses listener #t))
  (define b (bridge (new-id!) host bound-port listener
                    unsubscribe! (make-hash) #f))
  (define clients (bridge-clients b))
  (define clients-lock (make-semaphore 1))

  (define (drop-client! in out)
    (with-handlers ([exn:fail? void]) (unsubscribe! out))
    (with-handlers ([exn:fail? void]) (close-output-port out))
    (with-handlers ([exn:fail? void]) (close-input-port in))
    (semaphore-wait clients-lock)
    (hash-remove! clients out)
    (semaphore-post clients-lock))

  (define (serve-client! in out)
    (define replay (with-handlers ([exn:fail? (lambda (_) #f)]) (subscribe! out)))
    (when (bytes? replay)
      (with-handlers ([exn:fail? void])
        (write-bytes replay out)
        (flush-output out)))
    (let loop ()
      ;; Block until the client typed something, then drain every byte
      ;; that is already waiting (read-bytes would wait for all 4096).
      (define bs
        (with-handlers ([exn:fail? (lambda (_) eof)])
          (sync in)
          (define acc
            (let drain ([acc '()])
              (if (sync/timeout 0 in)
                  (drain (cons (read-byte in) acc))
                  (reverse acc))))
          (if (and (pair? acc) (eof-object? (car acc)))
              eof
              (list->bytes acc))))
      (cond
        [(eof-object? bs) (void)]
        [(zero? (bytes-length bs)) (loop)]
        [else
         ;; A failed write means the session is gone; drop the client.
         (define ok? (with-handlers ([exn:fail? (lambda (_) #f)]) (write! bs) #t))
         (when ok? (loop))]))
    (drop-client! in out))

  (thread
   (lambda ()
     (let loop ()
       (unless (bridge-stopped? b)
         (with-handlers ([exn:fail? (lambda (_) (void))])
           (define-values (in out) (tcp-accept listener))
           (semaphore-wait clients-lock)
           (hash-set! clients out in)
           (semaphore-post clients-lock)
           (thread (lambda () (serve-client! in out))))
         (loop)))))
  (semaphore-wait registry-lock)
  (hash-set! registry (bridge-id b) b)
  (semaphore-post registry-lock)
  b)

;; Stop a bridge: no new clients, every live client is unsubscribed and
;; its sockets closed. Idempotent.
(define (bridge-stop! b)
  (unless (bridge-stopped? b)
    (set-bridge-stopped?! b #t)
    (with-handlers ([exn:fail? void]) (tcp-close (bridge-listener b)))
    (define live
      (call-with-semaphore
       registry-lock
       (lambda () (hash-keys (bridge-clients b)))))
    (for ([out (in-list live)])
      (define in (hash-ref (bridge-clients b) out #f))
      (with-handlers ([exn:fail? void]) ((bridge-unsubscribe! b) out))
      (with-handlers ([exn:fail? void]) (close-output-port out))
      (when in (with-handlers ([exn:fail? void]) (close-input-port in))))
    (semaphore-wait registry-lock)
    (hash-remove! registry (bridge-id b))
    (semaphore-post registry-lock))
  (void))

(define (get-bridge id) (hash-ref registry id #f))

(define (list-bridges)
  (for/list ([b (in-hash-values registry)])
    (hasheq 'id (bridge-id b)
            'host (bridge-host b)
            'port (bridge-port b)
            'clients (hash-count (bridge-clients b)))))

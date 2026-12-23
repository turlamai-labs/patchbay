#lang racket/base

;; TCP bridge contract (#37): a client sees the replay plus everything
;; the session prints afterwards, what it types reaches the session, and
;; stopping the bridge detaches every client.

(require rackunit
         racket/tcp
         "../share.rkt")

;; Fake session: subscribers are output ports; "output" is written to
;; every subscriber by the test.
(define subscribers '())
(define typed '())
(define (subscribe! out) (set! subscribers (cons out subscribers)) #"replay:")
(define (unsubscribe! out) (set! subscribers (remove out subscribers)))
(define (emit bs) (for ([out (in-list subscribers)]) (write-bytes bs out) (flush-output out)))
(define (wait-for pred)
  (let ([deadline (+ (current-inexact-milliseconds) 2000)])
    (let loop () (when (and (not (pred)) (< (current-inexact-milliseconds) deadline))
                   (sleep 0.01) (loop)))))

(define b (make-tcp-bridge (lambda (bs) (set! typed (cons bs typed)))
                           subscribe! unsubscribe!))
(check-true (exact-positive-integer? (bridge-port b)))

(define (connect)
  (define-values (in out) (tcp-connect "127.0.0.1" (bridge-port b)))
  (file-stream-buffer-mode out 'none)
  (values in out))

(define (read-n in n)
  (define buf (make-bytes n))
  (let loop ([got 0])
    (when (< got n)
      (define k (read-bytes! buf in got n))
      (when (eof-object? k) (error "early eof"))
      (loop (+ got k))))
  (subbytes buf 0 n))

;; replay first, then live output
(define-values (in out) (connect))
(check-equal? (read-n in 7) #"replay:")
(wait-for (lambda () (pair? subscribers)))
(emit #"live")
(check-equal? (read-n in 4) #"live")

;; what the client types reaches the session
(void (write-bytes #"ls\r" out))
(flush-output out)
(wait-for (lambda () (pair? typed)))
(check-equal? (car typed) #"ls\r")

;; a second client also gets replay and live output
(define-values (in2 out2) (connect))
(wait-for (lambda () (>= (length subscribers) 2)))
(check-equal? (read-n in2 7) #"replay:")
(emit #"both")
(check-equal? (read-n in 4) #"both")
(check-equal? (read-n in2 4) #"both")

;; stopping detaches both clients and closes their sockets
(bridge-stop! b)
(bridge-stop! b) ; idempotent
(wait-for (lambda () (null? subscribers)))
(check-equal? subscribers '() "every client unsubscribed")
(check-equal? (read-byte in) eof)
(check-equal? (read-byte in2) eof)
(check-false (get-bridge (bridge-id b)))
(check-exn exn:fail:network?
           (lambda ()
             (define-values (in3 out3) (tcp-connect "127.0.0.1" (bridge-port b)))
             (void in3 out3)))

(displayln "share-test: ok")

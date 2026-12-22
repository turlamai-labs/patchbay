#lang racket/base

;; XMODEM sender contract (#37): frames on the wire, CRC and checksum
;; modes, NAK retry, EOT repeat, and the honest error codes.

(require rackunit
         "../xmodem.rkt")

;; A fake receiver records what the sender writes and answers through a
;; reply queue that `read-byte!` drains. The first byte read is the
;; receiver's mode request ('C = CRC, NAK = checksum).
(define (make-fake-receiver #:mode [mode 'crc]
                            #:nak-first-eot? [nak-first-eot? #t]
                            #:nak-blocks [nak-blocks '()])
  (define replies '())
  (define blocks '())
  (define eots 0)
  (define naqed '())
  (define started? #f)
  (define crc? (eq? mode 'crc))
  (define (write! bs)
    (cond
      [(equal? bs #"\x04")
       (set! eots (add1 eots))
       (set! replies (append replies
                             (list (if (and nak-first-eot? (= eots 1)) #x15 #x06))))]
      [else
       (check-equal? (bytes-ref bs 0) #x01 "frame starts with SOH")
       (check-equal? (bytes-length bs) (if crc? 133 132)
                     "128-byte block plus header and check")
       (define block# (bytes-ref bs 1))
       (check-equal? (bytes-ref bs 2) (bitwise-and (bitwise-not block#) #xFF)
                     "block complement")
       (define data (subbytes bs 3 131))
       (define want (if crc?
                        (let ([c (xmodem-crc16 data)])
                          (bytes (arithmetic-shift c -8) (bitwise-and c #xFF)))
                        (bytes (modulo (for/sum ([b (in-bytes data)]) b) 256))))
       (check-equal? (subbytes bs 131) want "check bytes match the negotiated mode")
       (set! blocks (append blocks (list (cons block# data))))
       (if (and (member block# nak-blocks) (not (member block# naqed)))
           (begin (set! naqed (cons block# naqed))
                  (set! replies (append replies (list #x15))))
           (set! replies (append replies (list #x06))))]))
  (define (read-byte!)
    (if started?
        (if (null? replies) #f (begin0 (car replies) (set! replies (cdr replies))))
        (begin (set! started? #t) (if crc? #x43 #x15))))
  (values write! read-byte! (lambda () blocks) (lambda () eots)))

(define (make-seq seq)
  (lambda ()
    (if (null? seq) #f (let ([b (car seq)]) (set! seq (cdr seq)) b))))

;; --- CRC mode ---------------------------------------------------------------

(define-values (w rb blocks eots) (make-fake-receiver))
(define res (xmodem-send! #"hello world" w rb))
(check-equal? (hash-ref res 'mode) "crc")
(check-equal? (hash-ref res 'blocks) 1)
(check-equal? (hash-ref res 'bytes) 11)
(check-equal? (map car (blocks)) '(1))
(check-equal? (subbytes (cdar (blocks)) 0 11) #"hello world")
(check-equal? (bytes-ref (cdar (blocks)) 11) #x1A "padding")
(check-equal? (eots) 2 "a NAK to the first EOT makes the sender repeat it")

;; --- checksum mode ----------------------------------------------------------

(define-values (w2 rb2 blocks2 _2) (make-fake-receiver #:mode 'checksum))
(check-equal? (hash-ref (xmodem-send! #"abc" w2 rb2) 'mode) "checksum")
(check-equal? (subbytes (cdar (blocks2)) 0 3) #"abc")

;; --- multi-block and block NAK retry ---------------------------------------

(define-values (w3 rb3 blocks3 _3) (make-fake-receiver #:nak-blocks '(2)))
(define res3 (xmodem-send! (make-bytes 300 7) w3 rb3))
(check-equal? (hash-ref res3 'blocks) 3)
(check-equal? (map car (blocks3)) '(1 2 2 3) "block 2 is sent again after a NAK")

;; --- honest errors ----------------------------------------------------------

(check-equal? (exn:fail:xmodem-code
               (with-handlers ([exn:fail:xmodem? values])
                 (xmodem-send! #"x" void (lambda () #f) #:start-timeout-secs 0)))
              'receiver-silent)
(check-equal? (exn:fail:xmodem-code
               (with-handlers ([exn:fail:xmodem? values])
                 (xmodem-send! #"x" void (make-seq (list #x43 #x18 #x18)))))
              'receiver-cancelled)
(check-equal? (exn:fail:xmodem-code
               (with-handlers ([exn:fail:xmodem? values])
                 (xmodem-send! #"x" void (make-seq (list #x43)) #:retries 2)))
              'too-many-retries)

(displayln "xmodem-test: ok")

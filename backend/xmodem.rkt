#lang racket/base

;; XMODEM sender (#37, gap 2): push one file over a serial or Telnet
;; session's byte stream when the board's bootloader only offers XMODEM.
;;
;; The protocol runs over two procedures so the engine, the CLI and the
;; tests share one truth:
;;   write!      (-> bytes? void?)   bytes going to the remote side
;;   read-byte!  (-> (or/c byte? #f)) one byte from the remote side, #f on timeout
;;
;; Wire format (128-byte blocks, standard XMODEM):
;;   receiver starts with NAK (checksum mode) or 'C' (CRC mode)
;;   sender   : SOH | blk | (lognot blk) | 128 data bytes (0x1A padded) | check
;;              check = sum of data bytes mod 256, or CRC-16/XMODEM (hi, lo)
;;   receiver : ACK = next block, NAK = send this block again, CAN CAN = abort
;;   end      : sender EOT, receiver ACK (a NAK to the first EOT is legal;
;;              send EOT once more)
;; Errors carry a symbol in `code`: 'receiver-silent 'receiver-cancelled
;; 'too-many-retries.

(require racket/bytes racket/match)

(provide xmodem-crc16
         xmodem-frame
         xmodem-send!
         (struct-out exn:fail:xmodem))

(define SOH #x01)
(define EOT #x04)
(define ACK #x06)
(define NAK #x15)
(define CAN #x18)
(define CRC-C #x43)
(define PAD #x1A)
(define block-size 128)

;; CRC-16/XMODEM: poly 0x1021, init 0, no reflection, xorout 0.
;; "123456789" -> #x31C3 (catalogue check value).
(define (xmodem-crc16 bs)
  (define crc 0)
  (for ([b (in-bytes bs)])
    (set! crc (bitwise-xor (arithmetic-shift crc 8) b))
    (for ([_ (in-range 8)])
      (set! crc (if (bitwise-bit-set? crc 15)
                    (bitwise-xor (arithmetic-shift crc 1) #x1021)
                    (arithmetic-shift crc 1)))))
  (bitwise-and crc #xFFFF))

;; One frame: header, padded payload and its check value. Pure, so the
;; tests can compare bytes.
(define (xmodem-frame block# payload crc?)
  (define data (if (>= (bytes-length payload) block-size)
                   (subbytes payload 0 block-size)
                   (bytes-append payload (make-bytes (- block-size (bytes-length payload))
                                                     PAD))))
  (define check
    (if crc?
        (let ([c (xmodem-crc16 data)])
          (bytes (arithmetic-shift c -8) (bitwise-and c #xFF)))
        (bytes (modulo (for/sum ([b (in-bytes data)]) b) 256))))
  (bytes-append (bytes SOH block# (bitwise-and (bitwise-not block#) #xFF))
                data
                check))

(struct exn:fail:xmodem exn:fail (code) #:transparent)

(define (fail code message . args)
  (raise (exn:fail:xmodem (apply format message args)
                          (current-continuation-marks)
                          code)))

;; Send `data` as a sequence of blocks. Returns a result hash; raises
;; exn:fail with a symbol code (see the header) when the receiver never
;; answers, cancels, or exhausts the retries.
(define (xmodem-send! data write! read-byte!
                      #:crc? [crc? #t]
                      #:start-timeout-secs [start-timeout-secs 10]
                      #:retries [retries 10])
  (define start-deadline (+ (current-inexact-milliseconds)
                           (* 1000 start-timeout-secs)))
  ;; Wait for the receiver's mode byte. A CRC receiver sends 'C', a
  ;; checksum receiver sends NAK; anything else is ignored until the
  ;; deadline (bootloaders print banners before starting).
  (define (await-start)
    (let loop ()
      (cond
        [(> (current-inexact-milliseconds) start-deadline)
         (fail 'receiver-silent "xmodem: receiver sent no start byte within ~a s"
               start-timeout-secs)]
        [else
         (define b (read-byte!))
         (match b
           [(== CRC-C) #t]
           [(== NAK) #f]
           [(== CAN) (fail 'receiver-cancelled "xmodem: receiver cancelled")]
           [_ (loop)])])))
  (define crc-mode (await-start))
  (unless crc-mode (set! crc? #f))
  (define total (max 1 (ceiling (/ (bytes-length data) block-size))))
  (define sent 0)
  (for ([block# (in-range 1 (add1 total))]
        [i (in-naturals 0)])
    (define payload (subbytes data (* i block-size)
                              (min (bytes-length data) (* (add1 i) block-size))))
    (define frame (xmodem-frame (bitwise-and block# #xFF) payload crc?))
    (let loop ([attempt 0])
      (write! frame)
      (match (read-byte!)
        [(== ACK) (set! sent (add1 sent))]
        [(== NAK)
         (if (< attempt retries) (loop (add1 attempt))
             (fail 'too-many-retries "xmodem: block ~a rejected ~a times" block# retries))]
        [(== CAN)
         (match (read-byte!)
           [(== CAN) (fail 'receiver-cancelled "xmodem: receiver cancelled at block ~a" block#)]
           [_ (loop (add1 attempt))])]
        [_ (if (< attempt retries) (loop (add1 attempt))
               (fail 'too-many-retries "xmodem: no answer for block ~a" block#))])))
  ;; EOT: a checksum receiver may NAK the first one; one repeat is standard.
  (let eot ([attempt 0])
    (write! (bytes EOT))
    (match (read-byte!)
      [(== ACK) (void)]
      [(== NAK) (if (< attempt 1) (eot (add1 attempt))
                    (fail 'too-many-retries "xmodem: EOT not acknowledged"))]
      [_ (fail 'too-many-retries "xmodem: EOT not acknowledged")]))
  (hasheq 'ok #t
          'mode (if crc? "crc" "checksum")
          'blocks total
          'bytes (bytes-length data)))

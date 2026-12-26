#lang racket/base

;; XMODEM send straight to a serial device (#37, gap 2). The CLI, the
;; MCP tool and the app route all call this one function, so they agree
;; on timeouts, error codes and what "sent" means.
;;
;; The device is opened for the duration of the transfer and closed
;; afterwards. It must not be held by a live session at the same time
;; (the session's pump would consume the receiver's answers) — the app
;; route checks that before calling.

(require racket/file
         racket/runtime-path
         "pty/common.rkt"
         "xmodem.rkt")

(define-runtime-path serial-mod "pty/serial.rkt")

(provide xmodem-send-file!)

;; Returns the xmodem result hash (mode, blocks, bytes). Raises
;; exn:fail:xmodem for protocol failures and exn:fail for a device that
;; cannot be opened or a file that cannot be read.
(define (xmodem-send-file! #:device device
                           #:path path
                           #:baud [baud 115200]
                           #:crc? [crc? #t]
                           #:start-timeout-secs [start-timeout-secs 10])
  (define data (file->bytes path))
  (define h ((dynamic-require serial-mod 'serial-open) #:device device #:baud baud))
  (define reader (pty-handle-reader h))
  (with-handlers ([exn:fail? (lambda (e)
                               (with-handlers ([exn:fail? void]) ((pty-handle-closer h)))
                               (raise e))])
    (define result
      (xmodem-send! data
                    (lambda (bs) ((pty-handle-writer h) bs))
                    (lambda ()
                      (and (sync/timeout 1 reader)
                           (read-byte reader)))
                    #:crc? crc?
                    #:start-timeout-secs start-timeout-secs))
    ((pty-handle-closer h))
    result))

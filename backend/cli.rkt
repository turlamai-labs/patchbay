#!/usr/bin/env racket
#lang racket/base

;; Patchbay CLI — the deterministic, agent-facing surface (family
;; idiom: exit codes that never lie, JSON on --json, no implicit
;; network). Subcommands:
;;   hosts                 list host profiles (label, address, tags)
;;   run <host> <command>  one-shot command over the ssh sidecar
;;                         (BatchMode; prints stdout/stderr, exits
;;                         non-zero with the remote exit code on
;;                         failure, 124 on --timeout like timeout(1))
;;   snippets              list snippets
;;   transports            which transports are available
;;   logs                  list session-log files (app opt-in logs)
;;   evidence <logfile>    bounded tail + sha1 of a session log —
;;                         the citable failure dump for agents
;;   summarize [file|-]    handover digest of terminal output (file
;;                         or stdin) through the governed AI path
;;                         (redacted; honest error without a key)
;;   xmodem-send <device> <file>
;;                         XMODEM transfer to a board bootloader; opens
;;                         the serial device for the transfer only
;;                         (--baud N, --checksum for an old receiver)
;;
;; The MCP server (mcp.rkt) reuses the same store so coding agents get
;; the same truths through either surface.

(require racket/file
         racket/format
         racket/list
         racket/match
         racket/port
         racket/string
         json
         "store.rkt"
         "ssh.rkt"
         "session.rkt"
         "ai/ai.rkt"
         "evidence.rkt"
         "runproc.rkt"
         "xmodem.rkt"
         "xmodem-serial.rkt")

(define (host-by-ref reference)
  ;; by label, or user@host style quick match
  (or (findf (lambda (h) (string=? (hash-ref h 'label) reference))
             (list-hosts))
      (findf (lambda (h)
               (string=? (format "~a@~a"
                                 (hash-ref h 'username "")
                                 (hash-ref h 'host))
                         reference))
             (list-hosts))
      (error 'run "no host matching ~a" reference)))

(define (cmd-hosts json?)
  (define hosts (list-hosts))
  (if json?
      (write-json (for/list ([h (in-list hosts)])
                    (hasheq 'label (hash-ref h 'label)
                            'host (hash-ref h 'host)
                            'port (hash-ref h 'port 22)
                            'username (hash-ref h 'username "")
                            'group (hash-ref h 'group-name "")
                            'tags (hash-ref h 'tags '()))))
      (for ([h (in-list hosts)])
        (displayln
         (format "~a\t~a@~a:~a\t[~a]"
                 (hash-ref h 'label)
                 (hash-ref h 'username "")
                 (hash-ref h 'host)
                 (hash-ref h 'port 22)
                 (string-join (hash-ref h 'tags '()) ","))))))

(define (cmd-run reference command timeout-secs)
  (define h (host-by-ref reference))
  (define-values (cmd args)
    (ssh-argv
     (hasheq 'host (hash-ref h 'host)
             'port (hash-ref h 'port 22)
             'username (hash-ref h 'username "")
             'auth-type "agent"
             'identity-file (hash-ref h 'identity-file "")
             'strict-host-key (hash-ref h 'strict-host-key "accept-new")
             'jump (hash-ref h 'jump "")
             'keep-alive 0)))
  (define argv (append (list cmd) args (list command)))
  (define-values (code out err timed-out?)
    (run-command-with-timeout argv timeout-secs))
  (display out)
  (display err (current-error-port))
  (cond
    ;; timeout(1) convention: a timed-out run exits 124, honestly.
    [timed-out? (eprintf "timeout: killed after ~a s\n" timeout-secs) 124]
    [else code]))

(define (cmd-snippets json?)
  (define snippets (list-snippets))
  (if json?
      (write-json (for/list ([s (in-list snippets)])
                    (hasheq 'name (hash-ref s 'name)
                            'command (hash-ref s 'command))))
      (for ([s (in-list snippets)])
        (displayln (format "~a\t~a" (hash-ref s 'name) (hash-ref s 'command))))))

(define (cmd-transports)
  (for ([name (in-list '("ssh" "telnet" "mosh" "serial" "sftp"))])
    (define available
      (case name
        [("serial")
         "yes"]
        [else
         (if (find-executable-path (if (string=? name "sftp") "sftp" name))
             "yes" "no")]))
    (displayln (format "~a\t~a" name available))))

(define (cmd-logs json?)
  (define logs (list-log-files))
  (if json?
      (write-json logs)
      (for ([l (in-list logs)])
        (displayln
         (format "~a\t~a bytes\tmodified ~a"
                 (hash-ref l 'name)
                 (hash-ref l 'bytes)
                 (hash-ref l 'modified))))))

;; <name> is a session-log file name inside the app's session-logs
;; directory (discovered via `logs`); read-log-file validates it, so
;; the agent surface never reads arbitrary paths.
(define (cmd-evidence name json?)
  (define ev (evidence-from-log-bytes "" name (read-log-file name)))
  (if json?
      (write-json ev)
      (begin
        (displayln
         (format "~a  sha1: ~a  bytes: ~a"
                 name (hash-ref ev 'sha1) (hash-ref ev 'bytes)))
        (display (hash-ref ev 'output)))))

(define (cmd-summarize path json?)
  (define text
    (if (or (not path) (string=? path "-"))
        (port->string (current-input-port))
        (file->string path)))
  (unless (has-llm-key?)
    (error 'summarize
           "no AI API key configured — set one in the app's AI settings"))
  (define r (summarize-session text))
  (if json? (write-json r) (displayln (hash-ref r 'text))))

;; XMODEM to a board bootloader. Protocol failures carry a symbol code
;; (receiver-silent / receiver-cancelled / too-many-retries) so an agent
;; can tell "board never answered" from "board refused the file".
(define (cmd-xmodem device file baud crc? json?)
  (define r
    (with-handlers ([exn:fail:xmodem?
                     (lambda (e)
                       (eprintf "xmodem: ~a (~a)\n" (exn-message e) (exn:fail:xmodem-code e))
                       (exit 2))])
      (xmodem-send-file! #:device device #:path file #:baud baud #:crc? crc?)))
  (if json?
      (write-json r)
      (displayln (format "sent ~a bytes in ~a blocks (~a) to ~a"
                         (hash-ref r 'bytes) (hash-ref r 'blocks)
                         (hash-ref r 'mode) device)))
  0)

(define (numeric-flag argv name)
  (let loop ([xs argv])
    (cond
      [(null? xs) #f]
      [(and (string=? (car xs) name) (pair? (cdr xs)) (string->number (cadr xs)))
       (string->number (cadr xs))]
      [else (loop (cdr xs))])))

(module+ main
  (void (store-init!))
  (define json? (member "--json" (vector->list (current-command-line-arguments))))
  (define argv
    (vector->list
     (current-command-line-arguments)))
  (define timeout-arg
    (let loop ([xs argv])
      (cond
        [(null? xs) #f]
        [(and (string=? (car xs) "--timeout")
              (pair? (cdr xs))
              (string->number (cadr xs)))
         (string->number (cadr xs))]
        [else (loop (cdr xs))])))
  ;; Positional filter also swallows the --timeout flag and its value,
  ;; so they never leak into a command string.
  (define positional
    (let loop ([xs argv] [skip? #f] [acc '()])
      (cond
        [(null? xs) (reverse acc)]
        [skip? (loop (cdr xs) #f acc)]
        [(or (string=? (car xs) "--timeout") (string=? (car xs) "--baud"))
         (loop (cdr xs) #t acc)]
        [(string-prefix? (car xs) "--") (loop (cdr xs) #f acc)]
        [else (loop (cdr xs) #f (cons (car xs) acc))])))
  ;; Exit codes that never lie: any subcommand failure prints the
  ;; message to stderr and exits 2 (0 = ok, 1 = usage, 2 = failed,
  ;; 124 = run timed out, remote exit code for `run`).
  (define result
    (with-handlers ([exn:fail?
                     (lambda (e) (eprintf "~a\n" (exn-message e)) 2)])
      (match positional
        [(list "hosts")
         (cmd-hosts (and json? #t))]
        [(list "snippets")
         (cmd-snippets (and json? #t))]
        [(list "transports")
         (cmd-transports)]
        [(list "logs")
         (cmd-logs (and json? #t))]
        [(list "evidence" name)
         (cmd-evidence name (and json? #t))]
        [(list "summarize")
         (cmd-summarize #f (and json? #t))]
        [(list "summarize" path)
         (cmd-summarize path (and json? #t))]
        [(list "run" reference command-parts ...)
         (cmd-run reference (string-join command-parts " ") timeout-arg)]
        [(list "xmodem-send" device file)
         (cmd-xmodem device file
                     (or (numeric-flag argv "--baud") 115200)
                     (not (member "--checksum" argv))
                     (and json? #t))]
        [(list)
         (displayln "usage: patchbay hosts|snippets|transports|logs|evidence <logfile>|summarize [file|-]|run <host> <command...> [--timeout N]|xmodem-send <device> <file> [--baud N] [--checksum] [--json]")
         1]
        [_ (displayln "unknown subcommand") 1])))
  (exit (if (exact-integer? result) result 0)))

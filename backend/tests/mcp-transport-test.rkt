#lang racket/base
(require rackunit json racket/port racket/file racket/runtime-path)
(define-runtime-path server "../mcp.rkt")
(define dir (make-temporary-file "patchbay-mcp-~a" 'directory))
(dynamic-wind
 void
 (lambda ()
   (define env (environment-variables-copy (current-environment-variables)))
   (environment-variables-set! env #"PATCHBAY_DATA_DIR" (path->bytes dir))
   (define requests
     (list (hasheq 'jsonrpc "2.0" 'id 1 'method "tools/list")
           (hasheq 'jsonrpc "2.0" 'id 2 'method "initialize"
                   'params (hasheq 'protocolVersion "2024-11-05" 'capabilities (hasheq)
                                   'clientInfo (hasheq 'name "smoke" 'version "1")))
           (hasheq 'jsonrpc "2.0" 'method "notifications/initialized")
           (hasheq 'jsonrpc "2.0" 'id 3 'method "tools/list")
           (hasheq 'jsonrpc "2.0" 'id 4 'method "tools/call"
                   'params (hasheq 'name "list_hosts" 'arguments (hasheq)))))
   (define input (open-input-string (apply string-append (map (lambda (r) (string-append (jsexpr->string r) "\n")) requests))))
   (define output (open-output-string))
   (define cust (make-custodian))
   (dynamic-wind
    void
    (lambda ()
      (parameterize ([current-custodian cust]
                     [current-namespace (make-base-namespace)]
                     [current-environment-variables env]
                     [current-input-port input] [current-output-port output]
                     [current-error-port (open-output-string)])
        (dynamic-require (list 'submod server 'main) #f)))
    (lambda () (custodian-shutdown-all cust)))
   (define replies (for/list ([line (in-lines (open-input-string (get-output-string output)))]) (string->jsexpr line)))
   (check-equal? (map (lambda (r) (hash-ref r 'id)) replies) '(1 2 3 4))
   (check-equal? (hash-ref (hash-ref (car replies) 'error) 'code) -32000)
   (check-equal? (hash-ref (hash-ref (cadr replies) 'result) 'protocolVersion) "2024-11-05")
   (check-equal? (length (hash-ref (hash-ref (caddr replies) 'result) 'tools)) 6)
   (check-equal? (hash-ref (car (hash-ref (hash-ref (cadddr replies) 'result) 'content)) 'text) "no hosts saved"))
 (lambda () (delete-directory/files dir)))

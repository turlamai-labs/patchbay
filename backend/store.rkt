#lang racket/base

;; Persistent store on SQLite (glaze's capability-scoped wrapper over
;; db-lib): hosts, groups, tags, snippets. The database lives in the app
;; data dir; every mutation updates updated_at. Hosts carry the profile
;; fields the ssh sidecar consumes (see ssh.rkt).

(require glaze/sql
         json
         racket/format
         racket/match
         racket/random
         racket/string
         "platform.rkt")

;; The database opens lazily on first use: module load must stay pure
;; (schema check and raco test load this module; CI has no writable
;; config dir and tests sandbox via PATCHBAY_DATA_DIR).
(define db-box (box #f))

(define (db-path)
  (build-path (ensure-app-data-dir!) "patchbay.db"))

(define (db)
  (or (unbox db-box)
      (let ([opened (open-sqlite-database (db-path))])
        (set-box! db-box opened)
        opened)))

(define (exec! stmt [params '()])
  (sql-execute! (db) stmt params))

(define (select stmt [params '()])
  (sql-select (db) stmt params))

;; Column migrations: v0.1 had a narrow hosts table; add columns as
;; needed. SQLite has no ADD COLUMN IF NOT EXISTS, so failures for
;; duplicate columns are swallowed. No users exist before 0.1, so no
;; data migrations beyond shape.
(define (try-add-column! table col decl)
  (with-handlers ([exn:fail? void])
    (exec! (format "ALTER TABLE ~a ADD COLUMN ~a ~a" table col decl))))

(define (init!)
  (define (ddl! stmt)
    (with-handlers ([exn:fail? void]) (exec! stmt)))
  (void (exec! "CREATE TABLE IF NOT EXISTS hosts (
            id TEXT PRIMARY KEY,
            label TEXT NOT NULL,
            host TEXT NOT NULL,
            port INTEGER NOT NULL DEFAULT 22,
            username TEXT NOT NULL DEFAULT '',
            auth_type TEXT NOT NULL DEFAULT 'agent',
            identity_file TEXT NOT NULL DEFAULT '',
            group_name TEXT NOT NULL DEFAULT '',
            tags TEXT NOT NULL DEFAULT '[]',
            notes TEXT NOT NULL DEFAULT '',
            strict_host_key TEXT NOT NULL DEFAULT 'accept-new',
            sort_order INTEGER NOT NULL DEFAULT 0,
            created_at INTEGER NOT NULL,
            updated_at INTEGER NOT NULL)"))
  (try-add-column! "hosts" "jump" "TEXT NOT NULL DEFAULT ''")
  (try-add-column! "hosts" "startup_snippet" "TEXT NOT NULL DEFAULT ''")
  (try-add-column! "hosts" "keep_alive" "INTEGER NOT NULL DEFAULT 0")
  (try-add-column! "hosts" "font_size" "INTEGER NOT NULL DEFAULT 0")
  (try-add-column! "hosts" "connection_kind" "TEXT NOT NULL DEFAULT 'ssh'")
  ;; Embedded-workspace profile fields (serial line config, local shell).
  ;; parity/stopbits predate the 0.8 UI but were never persisted — the
  ;; add-column calls recover them for existing databases too.
  (try-add-column! "hosts" "data_bits" "INTEGER NOT NULL DEFAULT 8")
  (try-add-column! "hosts" "parity" "TEXT NOT NULL DEFAULT 'none'")
  (try-add-column! "hosts" "stopbits" "INTEGER NOT NULL DEFAULT 1")
  (try-add-column! "hosts" "flow_control" "TEXT NOT NULL DEFAULT 'none'")
  (try-add-column! "hosts" "encoding" "TEXT NOT NULL DEFAULT 'utf-8'")
  (try-add-column! "hosts" "line_ending" "TEXT NOT NULL DEFAULT 'crlf'")
  (try-add-column! "hosts" "shell" "TEXT NOT NULL DEFAULT ''")
  (try-add-column! "hosts" "cwd" "TEXT NOT NULL DEFAULT ''")
  (void (exec! "CREATE TABLE IF NOT EXISTS snippets (
            id TEXT PRIMARY KEY,
            name TEXT NOT NULL,
            command TEXT NOT NULL,
            tags TEXT NOT NULL DEFAULT '[]',
            created_at INTEGER NOT NULL)"))
  (try-add-column! "forwarding_rules" "auto_start" "INTEGER NOT NULL DEFAULT 0")
  (ddl! "CREATE TABLE IF NOT EXISTS forwarding_rules (
            id TEXT PRIMARY KEY,
            name TEXT NOT NULL,
            kind TEXT NOT NULL,
            host_id TEXT NOT NULL DEFAULT '',
            bind_host TEXT NOT NULL DEFAULT '',
            local_port INTEGER NOT NULL,
            remote_host TEXT NOT NULL DEFAULT '',
            remote_port INTEGER NOT NULL DEFAULT 0,
            created_at INTEGER NOT NULL)"))

;; ---- ids -------------------------------------------------------------------

(define (new-id!)
  (bytes->hex-string (crypto-random-bytes 12)))

(define (bytes->hex-string b)
  (apply string-append
         (for/list ([byte (in-bytes b)])
           (~r byte #:base 16 #:min-width 2 #:pad-string "0"))))

;; ---- hosts -----------------------------------------------------------------

(define host-keys
  '(id label host port username auth-type identity-file group-name tags
       notes strict-host-key sort-order created-at updated-at))

;; sql-select returns jsexpr rows; tags come back as a JSON string.
(define (row->host row)
  (hasheq 'id (hash-ref row 'id)
          'label (hash-ref row 'label)
          'host (hash-ref row 'host)
          'port (hash-ref row 'port)
          'username (hash-ref row 'username)
          'auth-type (hash-ref row 'auth_type)
          'identity-file (hash-ref row 'identity_file)
          'group-name (hash-ref row 'group_name)
          'tags (with-handlers ([exn:fail? (lambda (_) '())])
                  (string->jsexpr (hash-ref row 'tags)))
          'notes (hash-ref row 'notes)
          'strict-host-key (hash-ref row 'strict_host_key)
          'sort-order (hash-ref row 'sort_order)
          'jump (hash-ref row 'jump "")
          'startup-snippet (hash-ref row 'startup_snippet "")
          'keep-alive (hash-ref row 'keep_alive 0)
          'font-size (hash-ref row 'font_size 0)
          'connection-kind (hash-ref row 'connection_kind "ssh")
          'data-bits (hash-ref row 'data_bits 8)
          'parity (hash-ref row 'parity "none")
          'stopbits (hash-ref row 'stopbits 1)
          'flow-control (hash-ref row 'flow_control "none")
          'encoding (hash-ref row 'encoding "utf-8")
          'line-ending (hash-ref row 'line_ending "crlf")
          'shell (hash-ref row 'shell "")
          'cwd (hash-ref row 'cwd "")
          'created-at (hash-ref row 'created_at)
          'updated-at (hash-ref row 'updated_at)))

(define (list-hosts)
  (for/list ([row (in-list (select "SELECT * FROM hosts
                                    ORDER BY sort_order, label"))])
    (row->host row)))

(define (get-host id)
  (match (select "SELECT * FROM hosts WHERE id = ?" (list id))
    [(list row) (row->host row)]
    [_ #f]))

(define (insert-host! h)
  (define now (current-seconds))
  (define id (or (hash-ref h 'id #f) (new-id!)))
  (exec! "INSERT INTO hosts (id, label, host, port, username, auth_type,
             identity_file, group_name, tags, notes, strict_host_key,
             sort_order, jump, startup_snippet, keep_alive, font_size,
             connection_kind, data_bits, parity, stopbits, flow_control,
             encoding, line_ending, shell, cwd, created_at, updated_at)
          VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?,
                  ?, ?, ?, ?, ?, ?, ?, ?)"
         (list id
               (hash-ref h 'label)
               (hash-ref h 'host)
               (hash-ref h 'port 22)
               (hash-ref h 'username "")
               (hash-ref h 'auth-type "agent")
               (hash-ref h 'identity-file "")
               (hash-ref h 'group-name "")
               (jsexpr->string (hash-ref h 'tags '()))
               (hash-ref h 'notes "")
               (hash-ref h 'strict-host-key "accept-new")
               (hash-ref h 'sort-order 0)
               (hash-ref h 'jump "")
               (hash-ref h 'startup-snippet "")
               (hash-ref h 'keep-alive 0)
               (hash-ref h 'font-size 0)
               (hash-ref h 'connection-kind "ssh")
               (hash-ref h 'data-bits 8)
               (hash-ref h 'parity "none")
               (hash-ref h 'stopbits 1)
               (hash-ref h 'flow-control "none")
               (hash-ref h 'encoding "utf-8")
               (hash-ref h 'line-ending "crlf")
               (hash-ref h 'shell "")
               (hash-ref h 'cwd "")
               now now))
  (get-host id))

(define (update-host! id h)
  (unless (get-host id) (error 'update-host! "unknown host ~a" id))
  (exec! "UPDATE hosts SET label = ?, host = ?, port = ?, username = ?,
            auth_type = ?, identity_file = ?, group_name = ?, tags = ?,
            notes = ?, strict_host_key = ?, sort_order = ?,
            jump = ?, startup_snippet = ?, keep_alive = ?, font_size = ?,
            connection_kind = ?, data_bits = ?, parity = ?, stopbits = ?,
            flow_control = ?, encoding = ?, line_ending = ?,
            shell = ?, cwd = ?, updated_at = ?
          WHERE id = ?"
         (list (hash-ref h 'label)
               (hash-ref h 'host)
               (hash-ref h 'port 22)
               (hash-ref h 'username "")
               (hash-ref h 'auth-type "agent")
               (hash-ref h 'identity-file "")
               (hash-ref h 'group-name "")
               (jsexpr->string (hash-ref h 'tags '()))
               (hash-ref h 'notes "")
               (hash-ref h 'strict-host-key "accept-new")
               (hash-ref h 'sort-order 0)
               (hash-ref h 'jump "")
               (hash-ref h 'startup-snippet "")
               (hash-ref h 'keep-alive 0)
               (hash-ref h 'font-size 0)
               (hash-ref h 'connection-kind "ssh")
               (hash-ref h 'data-bits 8)
               (hash-ref h 'parity "none")
               (hash-ref h 'stopbits 1)
               (hash-ref h 'flow-control "none")
               (hash-ref h 'encoding "utf-8")
               (hash-ref h 'line-ending "crlf")
               (hash-ref h 'shell "")
               (hash-ref h 'cwd "")
               (current-seconds)
               id))
  (get-host id))

(define (delete-host! id)
  (exec! "DELETE FROM hosts WHERE id = ?" (list id))
  #t)

;; ---- snippets ---------------------------------------------------------------

(define (row->snippet row)
  (hasheq 'id (hash-ref row 'id)
          'name (hash-ref row 'name)
          'command (hash-ref row 'command)
          'tags (with-handlers ([exn:fail? (lambda (_) '())])
                  (string->jsexpr (hash-ref row 'tags)))
          'created-at (hash-ref row 'created_at)))

(define (list-snippets)
  (for/list ([row (in-list (select "SELECT * FROM snippets
                                    ORDER BY created_at"))])
    (row->snippet row)))

(define (insert-snippet! s)
  (define id (new-id!))
  (exec! "INSERT INTO snippets (id, name, command, tags, created_at)
          VALUES (?, ?, ?, ?, ?)"
         (list id
               (hash-ref s 'name)
               (hash-ref s 'command)
               (jsexpr->string (hash-ref s 'tags '()))
               (current-seconds)))
  (define found
    (filter (lambda (x) (string=? (hash-ref x 'id) id)) (list-snippets)))
  (and (pair? found) (car found)))

(define (delete-snippet! id)
  (exec! "DELETE FROM snippets WHERE id = ?" (list id))
  #t)

;; ---- forwarding rules -------------------------------------------------------

(define (row->rule row)
  (hasheq 'id (hash-ref row 'id)
          'name (hash-ref row 'name)
          'kind (hash-ref row 'kind)
          'host-id (hash-ref row 'host_id)
          'bind-host (hash-ref row 'bind_host)
          'local-port (hash-ref row 'local_port)
          'remote-host (hash-ref row 'remote_host)
          'remote-port (hash-ref row 'remote_port)
          'auto-start (not (zero? (hash-ref row 'auto_start 0)))
          'created-at (hash-ref row 'created_at)))

(define (list-rules)
  (for/list ([row (in-list
                   (select "SELECT * FROM forwarding_rules
                            ORDER BY created_at"))])
    (row->rule row)))

(define (get-rule id)
  (match (select "SELECT * FROM forwarding_rules WHERE id = ?" (list id))
    [(list row) (row->rule row)]
    [_ #f]))

(define (insert-rule! r)
  (define id (new-id!))
  (exec! "INSERT INTO forwarding_rules (id, name, kind, host_id, bind_host,
            local_port, remote_host, remote_port, auto_start, created_at)
          VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)"
         (list id
               (hash-ref r 'name)
               (hash-ref r 'kind)
               (hash-ref r 'host-id "")
               (hash-ref r 'bind-host "")
               (hash-ref r 'local-port)
               (hash-ref r 'remote-host "")
               (hash-ref r 'remote-port 0)
               (if (hash-ref r 'auto-start #f) 1 0)
               (current-seconds)))
  (get-rule id))

(define (delete-rule! id)
  (exec! "DELETE FROM forwarding_rules WHERE id = ?" (list id))
  #t)

(provide db-path
         (rename-out [init! store-init!])
         list-rules get-rule insert-rule! delete-rule!
         list-hosts
         get-host
         insert-host!
         update-host!
         delete-host!
         list-snippets
         insert-snippet!
         delete-snippet!)

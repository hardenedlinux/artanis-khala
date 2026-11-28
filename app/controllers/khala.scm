;; UI-facing Khala controller.

(define-artanis-controller khala) ; DO NOT REMOVE THIS LINE!!!

(use-modules (artanis artanis)
             (artanis route)
             (ice-9 optargs)
             (json)
             (rnrs io ports)
             (srfi srfi-1)
             (app models khala)
             (khala config)
             (khala comfy files)
             (khala json)
             (khala png))

(define* (reply-json value #:optional (status 200))
  (response-emit (json-encode value) #:status status
                 #:headers '((content-type . (application/json)))))

(define (obj . fields) (make-json-object fields))

(define (body-json rc)
  (let ((body (rc-body rc)))
    (if body (json-string->scm (utf8->string body))
        (make-json-object '()))))

(define (terminal? status)
  (member (assoc-ref (json-object-fields status) "state")
          '("done" "failed" "cancelled")))

;;; ---------------------------------------------------------------------------
;;; Kept versions and replay
;;;
;;; A reply is reproducible when the same model, messages, options and seed
;;; put the session in the same state. "Keep this version" writes that request
;;; next to the text the user saw; "Replay" runs it again through the same
;;; Guile engine path and reports whether the text came back identical. The
;;; fingerprint names the scope the guarantee is made in: the SonicBoom engine
;;; commit, numerics profile, GPU/driver, tune digest and the model file's
;;; SHA-256 (see (sonicboom serve fingerprint)).

;; Kept versions live in the user's data directory, beside the rest of the
;; per-user state; the directory is created on the first keep.
(define (keep-dir) (string-append (config-ref config 'user_dir) "/keeps"))

(define (engine-module)
  (if (equal? (config-ref config 'engine) "sonicboom")
      '(khala engine llm-sonicboom)
      '(khala engine llm-fake)))

(define (valid-replay-id? s)
  (and (string? s) (<= 3 (string-length s) 80)
       (string-every (lambda (c)
                       (or (char-alphabetic? c) (char-numeric? c)
                           (memv c '(#\- #\_))))
                     s)))

(define (keep-path id) (string-append (keep-dir) "/" id ".json"))

;; The fingerprint id the reply was made in, or "none:local" for an engine
;; with no model file (the fake engine).
(define (fingerprint-id model)
  (catch #t
    (lambda ()
      (let* ((engine (resolve-interface '(khala engine llm-sonicboom)))
             (path ((module-ref engine 'engine-model-path) model))
             (fingerprint (resolve-interface '(sonicboom serve fingerprint))))
        (or (and path
                 (assoc-ref ((module-ref fingerprint 'fingerprint-for-model)
                             model path)
                            "id"))
            "none:local")))
    (lambda _ "none:local")))

(define (keep-record id model messages options text seed greedy fingerprint)
  `(("replay_id" . ,id) ("time" . ,(car (gettimeofday)))
    ("model" . ,model) ("seed" . ,seed) ("greedy" . ,(if greedy #t #f))
    ("fingerprint" . ,fingerprint) ("params" . ,options)
    ("messages" . ,messages) ("text" . ,text)))

(define (keep-load id)
  (and (valid-replay-id? id) (file-exists? (keep-path id))
       (catch #t
         (lambda ()
           (call-with-input-file (keep-path id)
             (lambda (port) (json-string->scm (get-string-all port)))))
         (lambda _ #f))))

(define (record-ref rec key)
  (and (list? rec) (assoc-ref rec key)))

(define config (load-config))

(define (asset-type path)
  (cond ((string-suffix? ".js" path) '(text/javascript))
        ((string-suffix? ".css" path) '(text/css))
        ((string-suffix? ".svg" path) '(image/svg+xml))
        ((string-suffix? ".png" path) '(image/png))
        ((string-suffix? ".woff2" path) '(font/woff2))
        ((string-suffix? ".json" path) '(application/json))
        ((string-suffix? ".html" path) '(text/html (charset . "utf-8")))
        (else '(application/octet-stream))))

(define (serve-file path)
  (response-emit (call-with-input-file path get-bytevector-all)
                 #:headers `((content-type . ,(asset-type path)))))

(define (ui-static-path request-path)
  (let* ((prefix "/khala/")
         (relative (and (string-prefix? prefix request-path)
                        (substring request-path (string-length prefix))))
         (root (canonicalize-path "ui/dist"))
         (candidate (and relative
                         (not (member ".." (string-split relative #\/)))
                         (string-append root "/" relative)))
         (resolved (and candidate
                        (file-exists? candidate)
                        (canonicalize-path candidate)))
         (root-prefix (string-append root "/")))
    (and resolved
         (string-prefix? root-prefix resolved)
         (not (file-is-directory? resolved))
         resolved)))

(define (missing-ui-page rc)
  (let ((accept (or (get-header rc 'accept-language) "en")))
    (cond
     ((string-prefix? "zh" accept)
      "<h1>Khala UI 尚未构建</h1><p>请在 ui/ 运行 <code>npm ci &amp;&amp; npm run build</code>，或执行 tools/build-ui.sh。</p>")
     ((string-prefix? "ja" accept)
      "<h1>Khala UI は未ビルドです</h1><p>ui/ で <code>npm ci &amp;&amp; npm run build</code> を実行するか、tools/build-ui.sh を使用してください。</p>")
     (else
      "<h1>Khala UI is not built</h1><p>Run <code>npm ci &amp;&amp; npm run build</code> in ui/, or run tools/build-ui.sh.</p>"))))

(define (serve-ui rc)
  (let ((index "ui/dist/index.html"))
    (if (file-exists? index)
        (response-emit (call-with-input-file index get-bytevector-all)
                       #:headers '((content-type . (text/html))))
        (response-emit (missing-ui-page rc)
                       #:headers '((content-type . (text/html)))))))

(get "/khala/api/downloads"
     (lambda _ (reply-json (khala-downloads))))
(post "/khala/api/downloads"
      (lambda (rc)
        (let ((catalog (assoc-ref (body-json rc) "catalog")))
          (if catalog
              (reply-json (khala-start-download! config catalog))
              (reply-json (make-json-object
                           (list (cons "error" "catalog is required"))) 400)))))
(post "/khala/api/downloads/:id/cancel"
      (lambda (rc)
        (reply-json (khala-cancel-download! (params rc "id")))))
(get "/khala/api/downloads/:id/events"
     (lambda (rc)
       (let ((id (params rc "id")))
         (response-emit-stream
          (lambda (send)
            (let loop ()
              (let ((status (khala-download-status id)))
                (when status
                  (send (string-append "data: " (json-encode status) "\n\n")))
                (unless (and status (terminal? status))
                  (usleep 500000)
                  (loop)))))
          #:headers '((content-type . (text/event-stream)))))))
(get "/khala/api/catalog"
     (lambda _ (reply-json (khala-catalog config))))
(get "/khala/api/system"
     (lambda _ (reply-json (khala-system config))))
(get "/khala/api/provenance"
     (lambda (rc)
       (let ((path (view-path config (params rc "filename")
                              (or (params rc "subfolder") "")
                              (or (params rc "type") "output"))))
         (if path
             (let ((text (png-read-text
                          (call-with-input-file path get-bytevector-all) "khala")))
               (if text
                   ;; A decoded object is an alist, which json-encode
                   ;; would write as an array: normalize it first.
                   (reply-json (json-normalize (json-string->scm text)))
                   (reply-json (obj (cons "error" "provenance not found")) 404)))
             (reply-json (obj (cons "error" "image not found")) 404)))))
(get "/khala/api/settings"
     (lambda _ (reply-json (khala-settings (load-config)))))
(put "/khala/api/settings"
     (lambda (rc)
       (reply-json (khala-save-settings! (load-config) (body-json rc)))))
(post "/khala/api/enhance"
      (lambda (rc)
        (let* ((body (body-json rc))
               (text (assoc-ref body "text"))
               (model (or (assoc-ref body "model")
                          (config-ref config 'enhance_model)))
               (system (call-with-input-file "conf/prompt-enhance.txt"
                         get-string-all)))
          (catch #t
            (lambda ()
              (let* ((engine (if (equal? (config-ref config 'engine) "sonicboom")
                                 '(khala engine llm-sonicboom)
                                 '(khala engine llm-fake)))
                     (chat (module-ref (resolve-interface engine) 'engine-chat))
                     (result (chat model
                                   (list
                                    `(("role" . "system") ("content" . ,system))
                                    `(("role" . "user") ("content" . ,text)))
                                   (list (cons "format" "json"))))
                     (payload (json-string->scm (assoc-ref result 'text)))
                     (prompt (assoc-ref payload "prompt"))
                     (negative (assoc-ref payload "negative")))
                (if (and (string? prompt) (string? negative))
                    (reply-json (obj (cons "prompt" prompt)
                                     (cons "negative" negative)
                                     (cons "model" model)))
                    (reply-json (obj (cons "error" "invalid enhancement JSON")) 502))))
            (lambda (key . args)
              (reply-json
               (obj (cons "error"
                          (format #f "prompt enhancement failed: ~a ~s" key args)))
               502))))))
(post "/khala/api/replay/keep"
      (lambda (rc)
        (let* ((body (body-json rc))
               (model (assoc-ref body "model"))
               (messages (assoc-ref body "messages"))
               ;; A request body arriving without "options" is an absent
               ;; object; every option then keeps its default.
               (options (let ((o (assoc-ref body "options")))
                          (if (list? o) o '())))
               (text (assoc-ref body "text")))
          (if (not (and (string? model)
                        (or (list? messages) (vector? messages))
                        (string? text)))
              (reply-json (obj (cons "error"
                                     "model, messages and text are required"))
                          400)
              (let* ((temperature (or (assoc-ref options "temperature") 0.0))
                     (greedy (not (and (number? temperature) (> temperature 0))))
                     (seed (or (assoc-ref options "seed") 0))
                     (id (format #f "rp-~16,'0x~16,'0x"
                                 (random (expt 2 64) (random-state-from-platform))
                                 (random (expt 2 64))))
                     (fingerprint (fingerprint-id model)))
                (unless (file-exists? (keep-dir))
                  (unless (zero? (system* "mkdir" "-p" (keep-dir)))
                    (error "cannot create the keep store" (keep-dir))))
                (call-with-output-file (keep-path id)
                  (lambda (port)
                    ;; json-encode writes a plain alist as an array:
                    ;; normalize turns every object into a json-object first.
                    (display (json-encode
                              (json-normalize
                               (keep-record id model messages options text
                                            seed greedy fingerprint)))
                             port)
                    (newline port)))
                (reply-json
                 (make-json-object
                  (list (cons "replay_id" id)
                        (cons "model" model)
                        (cons "seed" seed)
                        (cons "greedy" greedy)
                        (cons "fingerprint" fingerprint)
                        (cons "guarantee" "bit-identical")))))))))
(post "/khala/api/replay/:id"
      (lambda (rc)
        (let ((id (params rc "id")))
          (let ((record (keep-load id)))
            (if (not record)
                (reply-json (obj (cons "error" "replay not found")) 404)
                (catch #t
                  (lambda ()
                    (let* ((model (record-ref record "model"))
                           (stored (record-ref record "text"))
                           (stored-fingerprint (record-ref record "fingerprint"))
                           (options (or (record-ref record "params") '()))
                           (chat (module-ref (resolve-interface (engine-module))
                                             'engine-chat))
                           (result (chat model (record-ref record "messages")
                                         options))
                           (text (assoc-ref result 'text))
                           (seed-entry (assoc 'seed result))
                           (greedy-entry (assoc 'greedy result))
                           (fingerprint (fingerprint-id model))
                           (guarantee
                            (if (equal? fingerprint stored-fingerprint)
                                "bit-identical"
                                "fingerprint-mismatch")))
                      (reply-json
                       (make-json-object
                        (list (cons "replay_id" id)
                              (cons "identical" (equal? text stored))
                              (cons "text" text)
                              (cons "stored_text" stored)
                              (cons "seed"
                                    (if seed-entry
                                        (cdr seed-entry)
                                        (or (record-ref record "seed") 0)))
                              (cons "greedy"
                                    (if greedy-entry
                                        (cdr greedy-entry)
                                        (or (record-ref record "greedy") #f)))
                              (cons "fingerprint" fingerprint)
                              (cons "guarantee" guarantee))))))
                  (lambda (key . args)
                    (reply-json
                     (obj (cons "error"
                                (format #f "replay failed: ~a ~s" key args)))
                     502))))))))
(get "/khala" (lambda (rc) (serve-ui rc)))
(get "/khala/(models|history|chat|settings)"
     (lambda (rc) (serve-ui rc)))
(get "/khala/(assets/[^/]+|favicon.svg|icons.svg)"
     (lambda (rc)
       (let ((path (ui-static-path (rc-path rc))))
         (if path
             (serve-file path)
             (response-emit "Not found" #:status 404)))))

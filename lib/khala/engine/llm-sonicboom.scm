(define-module (khala engine llm-sonicboom)
  #:use-module (ice-9 format)
  #:use-module (ice-9 ftw)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-13)
  #:use-module (khala config)
  #:use-module (khala json)
  #:use-module (khala model-lifecycle)
  #:export (engine-chat engine-model-path))

(define sonic-backend #f)

(define (sonic-proc module name)
  (let ((entry (resolve-interface module)))
    (or (module-ref entry name)
        (error "SonicBoom procedure is unavailable" module name))))

(define (model-directories config)
  (let ((root (config-ref config 'models_root)))
    (if (not (string? root))
        '()
        (delete-duplicates
         (filter (lambda (dir)
                   (and (file-exists? dir) (file-is-directory? dir)))
                 (list (string-append root "/llm")
                       root
                       (string-append root "/SonicBoom-models")
                       (string-append root "/khala/SonicBoom-models")
                       (string-append root "/../SonicBoom-models")
                       (string-append root "/../khala/SonicBoom-models")))
         string=?))))

(define (model-path model)
  (let* ((config (load-config))
         ;; A catalog model "name:tag" is stored as "name-tag.gguf".
         (wanted (string-append (string-map (lambda (c) (if (char=? c #\:) #\- c))
                                            model)
                                ".gguf"))
         (family (car (string-split model #\:)))
         (directories (model-directories config))
         (files (append-map
                 (lambda (dir)
                   (map (lambda (name)
                          (cons name (string-append dir "/" name)))
                        (scandir dir
                                 (lambda (name)
                                   (or (string-suffix? ".gguf" name)
                                       (string-suffix? ".GGUF" name))))))
                 directories)))
    ;; The exact file first; only then any file of the same family, so
    ;; "qwen2.5:1.5b-..." never picks the 0.5b file beside it.
    (let ((match (or (find (lambda (entry) (string=? (car entry) wanted)) files)
                     (find (lambda (entry) (string-prefix? family (car entry)))
                           files))))
      (and match (cdr match)))))

(define (engine-model-path model)
  "The GGUF file engine-chat loads for model, as an absolute-ish path, or #f.

Args:
  model: the catalog model name the request named.
Returns: a path string, or #f when no matching file is installed."
  (model-path model))

(define (option options key default)
  (let* ((name (if (symbol? key) (symbol->string key) key))
         (entry (and (list? options) (assoc name options))))
    (if entry (cdr entry) default)))

(define* (engine-chat model messages options #:key (on-token (lambda (_) #t))
                      (cancelled? (lambda () #f)))
  (catch #t
    (lambda ()
      (let* (;; A JSON request body decodes its message array to a vector;
             ;; SonicBoom's chat template takes a list.
             (messages (if (vector? messages) (vector->list messages) messages))
             (path (engine-model-path model))
             (_ (unless path
                  (error "SonicBoom engine not available: model not found" model)))
             (temperature (or (option options "temperature" 0.0) 0.0))
             (backend-api '(sonicboom serve backend))
             (load-model (sonic-proc backend-api 'load-model))
             (unload-model (sonic-proc backend-api 'unload-model))
             (model-arch (sonic-proc backend-api 'model-arch))
             (model-eos-tokens (sonic-proc backend-api 'model-eos-tokens))
             (render-chat-segments
              (sonic-proc backend-api 'render-chat-segments))
             (tokenize-chat (sonic-proc backend-api 'tokenize-chat))
             (create-session (sonic-proc backend-api 'create-session))
             (free-session (sonic-proc backend-api 'free-session))
             (prefill (sonic-proc backend-api 'prefill))
             (generate (sonic-proc backend-api 'generate))
             (detokenize (sonic-proc backend-api 'detokenize))
             (make-sampler (sonic-proc backend-api 'make-sampler))
             (make-json-schema-constraint
              (sonic-proc backend-api 'make-json-schema-constraint)))
        (unless sonic-backend
          (set! sonic-backend
                ((sonic-proc '(sonicboom serve real-backend)
                             'make-real-backend))))
        ;; The model is resident across requests. Only a different model (or an
        ;; explicit release) unloads it; each request gets a fresh session.
        (call-with-resident-model
         'llm path model
         (lambda ()
           (load-model sonic-backend
                       `((path . ,path) (id . ,model))))
         (lambda (loaded)
           ;; The backend's strict unload releases the handle and device
           ;; memory synchronously; the model must already have no session.
           (unload-model loaded))
         (lambda (loaded report)
           (let ((session (create-session loaded)))
             (dynamic-wind
               (lambda () #t)
               (lambda ()
                 (report 'running #f "模型正在运行")
                 (let* ((segments (render-chat-segments loaded messages))
                        (prompt (tokenize-chat loaded segments))
                        ;; SonicBoom's sampled path currently returns EOS
                        ;; immediately after the first token for qwen35moe.
                        ;; Its greedy path produces the full reply, so keep
                        ;; Studio usable for that architecture until the
                        ;; sampler is fixed. Other models keep sampling.
                        (temperature (if (and (equal? (model-arch loaded)
                                                       "qwen35moe")
                                              (> temperature 0.0))
                                         0.0
                                         temperature))
                        ;; The reply ends at one of the model's own end-of-
                        ;; sequence tokens. SonicBoom unions the GGUF EOS ids
                        ;; with the template's own turn markers, so Khala must
                        ;; not maintain a second list.
                        (eos (model-eos-tokens loaded))
                        (produced 0)
                        (chunks '()) ; reversed: the reply text so far
                        (began (get-internal-real-time))
                        (constraint
                         (and (equal? (option options "format" #f) "json")
                              (make-json-schema-constraint
                               "{\"type\":\"object\"}")))
                        (sampler (make-sampler
                                  #:temperature temperature
                                  #:top-p (or (option options "top_p" 1.0) 1.0)
                                  #:top-k (or (option options "top_k" 0) 0)
                                  #:seed (or (option options "seed" 0) 0)))
                        ;; Detokenize only the window not yet handed to the
                        ;; client. The window boundaries keep a multi-byte
                        ;; character that a later token completes from being
                        ;; split or emitted twice.
                        (text-tokens (make-vector 64 0))
                        (n-tokens 0)
                        (prefix-off 0)
                        (read-off 0))
                   (define (token-add! token)
                     (when (= n-tokens (vector-length text-tokens))
                       (let ((bigger
                              (make-vector (* 2 (vector-length text-tokens))
                                           0)))
                         (vector-move-left! text-tokens 0 n-tokens bigger 0)
                         (set! text-tokens bigger)))
                     (vector-set! text-tokens n-tokens token)
                     (set! n-tokens (1+ n-tokens)))
                   (define (token-range a b)
                     (let lp ((i (1- b)) (acc '()))
                       (if (< i a) acc
                           (lp (1- i) (cons (vector-ref text-tokens i) acc)))))
                   (define (decode-window a b)
                     (detokenize loaded (token-range a b)))
                   (define (emit-text! text)
                     (unless (string-null? text)
                       (set! chunks (cons text chunks))
                       (on-token text)))
                   (define (stream-text!)
                     (let* ((prefix (decode-window prefix-off read-off))
                            (text (decode-window prefix-off n-tokens)))
                       (when (and (> (string-length text)
                                     (string-length prefix))
                                  (not (string-suffix? "\ufffd" text)))
                         (emit-text! (substring text (string-length prefix)))
                         (set! prefix-off read-off)
                         (set! read-off n-tokens))))
                   (define (flush-text!)
                     (let* ((prefix (decode-window prefix-off read-off))
                            (text (decode-window prefix-off n-tokens))
                            (ready (if (string-suffix? "\ufffd" text)
                                       (1- (string-length text))
                                       (string-length text))))
                       (when (> ready (string-length prefix))
                         (emit-text!
                          (substring text (string-length prefix) ready)))))
                   (define (handle-token token)
                     (when (cancelled?) (throw 'khala-cancelled))
                     (set! produced (+ produced 1))
                     (if (memv token eos)
                         (begin
                           (flush-text!)
                           #f)
                         (begin
                           (token-add! token)
                           (stream-text!)
                           #t)))
                   (prefill session prompt constraint)
                   (generate session sampler constraint
                             (or (option options "num_predict" #f) 256)
                             handle-token)
                   (flush-text!)
                   (let* ((elapsed
                           (* (- (get-internal-real-time) began)
                              (/ 1000000000
                                 internal-time-units-per-second)))
                          (seed (or (option options "seed" 0) 0))
                          (greedy (not (> temperature 0))))
                     ;; The whole reply as text too: a non-streaming request
                     ;; has no token callback to collect it from.
                     `((text . ,(string-concatenate (reverse chunks)))
                       (tokens . ,produced) (total_duration . ,elapsed)
                       (load_duration . 0)
                       (prompt_eval_count . ,(length prompt))
                       (prompt_eval_duration . 0)
                       (eval_count . ,produced)
                       (eval_duration . ,elapsed)
                       (seed . ,seed) (greedy . ,greedy)
                       (done . ,(not (cancelled?)))))))
               (lambda ()
                 ;; Sessions are request-scoped. The model stays resident for
                 ;; the next request and is released only by the coordinator.
                 (free-session session))))))))
    (lambda (key . args)
      (if (eq? key 'khala-cancelled)
          `((text . "") (tokens . 0) (seed . 0) (greedy . #f) (done . #f))
          (throw 'artanis-err 503 'llm-sonicboom
                 (format #f "SonicBoom engine not available: ~a ~s"
                         key args))))))

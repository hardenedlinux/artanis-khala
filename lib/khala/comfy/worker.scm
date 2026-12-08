(define-module (khala comfy worker)
  #:use-module (artanis websocket)
  #:use-module (ice-9 threads)
  #:use-module (ice-9 format)
  #:use-module (ice-9 popen)
  #:use-module (ice-9 rdelim)
  #:use-module (rnrs bytevectors)
  #:use-module (rnrs io ports)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-34)
  #:use-module (khala config)
  #:use-module (khala json)
  #:use-module (khala engine)
  #:use-module (khala models)
  #:use-module (khala png)
  #:use-module (khala comfy queue)
  #:use-module (khala comfy history)
  #:use-module (khala comfy lower)
  #:use-module (khala comfy ws)
  #:use-module (khala comfy persistence-api)
  #:export (start-worker! render-image! image-frame image-frame-bytes preview-step?
            workflow-fingerprints))

(define running? #f)
(define last-successful-fingerprints '())
(define last-successful-pngs '())
(define (obj . fields) (make-json-object fields))
(define (broadcast-queue-status!)
  (ws-broadcast!
   (obj (cons "type" "status")
        (cons "data"
              (obj (cons "status"
                         (obj (cons "exec_info"
                                    (obj (cons "queue_remaining"
                                               (+ (length (queue-list))
                                                  (if (queue-current) 1 0))))))))))))
(define (send client type data)
  (when client (ws-send-client! client (obj (cons "type" type) (cons "data" data)))))
(define (node-class node) (assoc-ref (cdr node) "class_type"))
(define (send-executing! client node-id id)
  (send client "executing"
        (obj (cons "node" node-id) (cons "display_node" node-id)
             (cons "prompt_id" id))))
(define (output-nodes prompt)
  (filter (lambda (node) (member (node-class node) '("SaveImage" "PreviewImage"))) prompt))

(define (workflow-fingerprints prompt order)
  (let ((known '()))
    (for-each
     (lambda (id)
       (let* ((node (assoc id prompt))
              (body (cdr node))
              (inputs (assoc-ref body "inputs"))
              (canonical
               (map (lambda (field)
                      (cons (car field)
                            (let* ((value (cdr field))
                                   (link
                                    (cond
                                     ((and (vector? value)
                                           (= (vector-length value) 2)
                                           (string? (vector-ref value 0))
                                           (number? (vector-ref value 1)))
                                      (vector-ref value 0))
                                     ((and (list? value) (= (length value) 2)
                                           (string? (car value))
                                           (number? (cadr value)))
                                      (car value))
                                     (else #f))))
                              (if (and link (assoc link prompt))
                                  (list "khala-link"
                                        (or (assoc-ref known link) "missing"))
                                  value))))
                    inputs))
              (fingerprint (format #f "~s" (list (assoc-ref body "class_type") canonical))))
         (set! known (acons id fingerprint known))))
     order)
    known))

(define (write-png path bytes)
  (let ((port (open-file path "wb")))
    (put-bytevector port bytes)
    (close-port port)))

(define (image-frame-bytes png)
  (let ((frame (make-bytevector (+ 8 (bytevector-length png)) 0)))
    (bytevector-u32-set! frame 0 1 (endianness big))
    (bytevector-u32-set! frame 4 2 (endianness big))
    (bytevector-copy! png 0 frame 8 (bytevector-length png))
    frame))
(define (image-frame png) (bytevector->ws-buffer (image-frame-bytes png)))
(define (with-model-path config params)
  ;; Resolve the model name chosen in the ComfyUI COMBO to an absolute path
  ;; inside its model folder; engines only ever see model_path.
  (let* ((name (assq-ref params 'model))
         (folder (or (assq-ref params 'model_folder) "checkpoints"))
         (path (and name (model-file-path config folder name))))
    (if path (acons 'model_path path params) params)))

;; A small synchronous bridge for Studio storyboards. It runs through the same
;; engine adapter as the queued ComfyUI worker, but intentionally bypasses the
;; queue and WebSocket protocol. This keeps an explicit Storyboard action quick
;; to demo without introducing another inference subsystem.
(define* (render-image! config prompt #:key (width 768) (height 432)
                         (seed 0) (steps 12) (negative "")
                         (references '()))
  (let* ((engine-name (if (equal? (config-ref config 'engine) "sonicboom")
                          'sonicboom 'fake))
         (image-capabilities (engine-image-capabilities engine-name))
         (accepts-references
          (and (assq-ref image-capabilities 'reference_images) #t))
         (configured (or (config-ref config 'studio_image_model)
                         (config-ref config 'studio_model)
                         (config-ref config 'default_model) ""))
         (model (and (string? configured) (not (string-null? configured))
                     configured))
         (params `((positive . ,prompt)
                   (negative . ,negative)
                   (width . ,width)
                   (height . ,height)
                   (seed . ,seed)
                   (steps . ,steps)
                   (cfg . 3.0)
                   (batch_size . 1)))
         (params (if (and model (eq? engine-name 'sonicboom))
                     (acons 'model model params)
                     params))
         (params (if (and accepts-references (pair? references))
                     (acons 'references references params)
                     params)))
    (engine-run-t2i (with-model-path config params) #:engine engine-name)))
(define (preview-step? step) (zero? (modulo step 5)))

(define (sha256-file path)
  (if (and path (file-exists? path) (not (file-is-directory? path)))
      (let* ((port (open-pipe* OPEN_READ "sha256sum" path))
             (line (read-line port)))
        (close-pipe port)
        (and (string? line) (substring line 0 64)))
      "unknown"))

(define (provenance config params)
  (let* ((model (or (assq-ref params 'model) "unknown"))
         (path (string-append (config-ref config 'models_root)
                              "/checkpoints/" model)))
    (obj (cons "khala_version" "unknown")
         (cons "engine" (config-ref config 'engine))
         (cons "model" model)
         (cons "model_fingerprint" (sha256-file path))
         (cons "seed" (or (assq-ref params 'seed) 0))
         (cons "steps" (or (assq-ref params 'steps) 1))
         (cons "cfg" (or (assq-ref params 'cfg) 1.0))
         (cons "sampler" (or (assq-ref params 'sampler_name) 'null))
         (cons "scheduler" (or (assq-ref params 'scheduler) 'null))
         (cons "width" (or (assq-ref params 'width) 512))
         (cons "height" (or (assq-ref params 'height) 512))
         (cons "prompt" (or (assq-ref params 'positive) ""))
         (cons "negative" (or (assq-ref params 'negative) ""))
         (cons "timestamp" (current-time)))))

(define (execute-prompt! config item)
  (let* ((id (assq-ref item 'prompt_id))
         (client (assq-ref item 'client_id))
         (prompt (assq-ref item 'prompt))
         (extra (or (assq-ref item 'extra_data) '()))
         (load-image (find (lambda (node)
                             (equal? "LoadImage" (node-class node)))
                           prompt))
         (json-prompt (json-normalize prompt))
         (json-workflow (json-normalize (or (assoc-ref extra "extra_pnginfo") '()))))
    (let ((preview-png (rgb->png 1 1 #vu8(80 110 150))))
    (call-with-values
        (lambda () (lower-workflow prompt))
      (lambda (params order)
        (let* ((fingerprints (workflow-fingerprints prompt order))
               (cached (filter (lambda (node-id)
                                 (equal? (assoc-ref fingerprints node-id)
                                         (assoc-ref last-successful-fingerprints node-id)))
                               order))
               (all-cached? (and (pair? order) (= (length cached) (length order)))))
        (send client "execution_start" (obj (cons "prompt_id" id) (cons "timestamp" 0)))
        (when (pair? cached)
          (send client "execution_cached"
                (obj (cons "prompt_id" id) (cons "nodes" cached) (cons "timestamp" 0))))
        (when (and params order)
          (let* ((sampler (find (lambda (node) (equal? "KSampler" (node-class node)))
                                prompt))
                 (sampler-id (and sampler (car sampler)))
                 (params (if (assoc-ref extra "fail_at_step")
                             (acons 'fail_at_step (assoc-ref extra "fail_at_step") params)
                             params))
                 (model (assq-ref params 'model))
                 (root (config-ref config 'models_root))
                 (model-path (and model
                                  (let ((checkpoint (string-append root "/checkpoints/" model))
                                        (direct (string-append root "/" model)))
                                    (cond ((file-exists? checkpoint) checkpoint)
                                          ((file-exists? direct) direct)
                                          (else checkpoint)))))
                 (params (if model-path (acons 'model_path model-path params) params))
                 (before (if sampler-id (take-while (lambda (node-id)
                                                     (not (equal? node-id sampler-id))) order)
                             order))
                 (after (if sampler-id (drop-while (lambda (node-id)
                                                    (not (equal? node-id sampler-id))) order)
                            '())))
          (for-each (lambda (node-id)
                      (unless (member node-id cached) (send-executing! client node-id id)))
                    before)
          (when (and sampler-id (not (member sampler-id cached)))
            (send-executing! client sampler-id id))
          (let* ((engine-name (string->symbol (config-ref config 'engine)))
                 (pngs (if all-cached?
                           last-successful-pngs
                           (if load-image
                               (let ((path (contained-path
                                            (config-ref config 'input_dir)
                                            (or (assq-ref params 'load_image) ""))))
                                 (unless path
                                   (error "LoadImage: image is not inside the input directory"
                                          (assq-ref params 'load_image)))
                                 (list (call-with-input-file path get-bytevector-all)))
                               (engine-run-t2i (with-model-path config params)
                                 #:engine engine-name
                                 #:cancelled? queue-interrupted?
                                 #:on-progress
                                 (lambda (step total)
                                   (send client "progress"
                                         (obj (cons "value" step)
                                              (cons "max" total)
                                              (cons "prompt_id" id)))
                                   (when (and client sampler-id
                                              (preview-step? step))
                                     (ws-send-client!
                                      client (image-frame preview-png))))))))
                 (directory (config-ref config 'output_dir)))
            (for-each (lambda (node-id)
                        (unless (member node-id cached) (send-executing! client node-id id)))
                      (if sampler-id (cdr after) '()))
            (when (queue-interrupted?) (throw 'khala-interrupted id))
            (unless (file-exists? directory) (mkdir directory #o755))
            (let ((images
                   (map (lambda (png index)
                            (let* ((filename (format #f "khala_~a_~a.png" id index))
                                 (path (string-append directory "/" filename))
                                 (with-metadata (png-with-metadata png
                                                   (json-encode json-prompt)
                                                   (json-encode json-workflow)))
                                 (complete (png-add-text with-metadata "khala"
                                            (json-encode (provenance config params)))))
                            (write-png path complete)
                            (obj (cons "filename" filename)
                                 (cons "subfolder" "") (cons "type" "output"))))
                        pngs (iota (length pngs)))))
              (for-each
               (lambda (output)
                 (let ((node-id (car output)))
                   (send client "executed"
                         (obj (cons "node" node-id) (cons "display_node" node-id)
                              (cons "output" (obj (cons "images" images)))
                              (cons "prompt_id" id)))))
               (output-nodes prompt))
              (let* ((prompt-field
                      (cons "prompt" (list (assq-ref item 'number) id
                                           json-prompt (json-normalize extra))))
                     (save-nodes
                      (filter (lambda (node)
                                (equal? "SaveImage" (node-class node)))
                              (output-nodes prompt)))
                     (output-fields
                      (map (lambda (output)
                             (cons (car output) (obj (cons "images" images))))
                           save-nodes))
                     (outputs-field (cons "outputs" (make-json-object output-fields)))
                     (status-field (cons "status" (obj (cons "completed" #t))))
                     (record (obj prompt-field outputs-field status-field
                                  (cons "khala" (provenance config params)))))
                (history-add! id record)
                (persistence-call config 'save-history! id record))
              (send client "execution_success"
                    (obj (cons "prompt_id" id) (cons "timestamp" 0)))
              (set! last-successful-fingerprints fingerprints)
              (set! last-successful-pngs pngs)
              (send client "executing"
                    (obj (cons "node" 'null) (cons "prompt_id" id)))))))))))))

(define (handle-prompt-error! item key args)
  (let* ((prompt (assq-ref item 'prompt))
         (sampler (find (lambda (node) (equal? "KSampler" (node-class node))) prompt))
         (id (assq-ref item 'prompt_id)))
    (format (current-error-port) "Khala prompt ~a failed: ~s ~s~%" id key args)
    (display-backtrace (make-stack #t) (current-error-port))
    ;; An engine may report cancellation in its own way (SonicBoom raises a
    ;; &sonicboom-error of kind 'cancelled), so the interrupt flag decides.
    (if (or (eq? key 'khala-interrupted) (queue-interrupted?))
        (ws-broadcast!
         (obj (cons "type" "execution_interrupted")
              (cons "data"
                    (obj (cons "prompt_id" id)
                         (cons "node_id" (if sampler (car sampler) 'null))
                         (cons "node_type" (if sampler "KSampler" 'null))
                         (cons "executed" '()) (cons "timestamp" 0)))))
        (send (assq-ref item 'client_id) "execution_error"
                (obj (cons "prompt_id" id)
                     (cons "node_id" (if sampler (car sampler) 'null))
                     (cons "node_type" (if sampler "KSampler" 'null))
                     (cons "executed" '())
                     (cons "exception_message" (format #f "~s" args))
                     (cons "exception_type" "Error")
                     (cons "traceback" '())
                     (cons "current_inputs" '())
                     (cons "current_outputs" '())
                     (cons "timestamp" 0))))))

(define (run-queued! config item)
  (persistence-call config 'mark-queue-item-done! (assq-ref item 'prompt_id))
  (queue-reset-interrupt!)
  (dynamic-wind
    (lambda () #t)
    (lambda ()
      (catch #t
        (lambda () (execute-prompt! config item))
        (lambda (key . args) (handle-prompt-error! item key args))))
    queue-finish!)
  (broadcast-queue-status!))

(define (start-worker! config)
  (unless running?
    (set! running? #t)
    (call-with-new-thread
     (lambda ()
       (let loop ()
         (guard (ex
                 (#t
                  (format (current-error-port) "Khala worker loop failed: ~s~%" ex)
                  (display-backtrace (make-stack #t) (current-error-port))))
           (let ((item (queue-take!)))
             (if item (run-queued! config item) (usleep 50000))))
         (loop)))))
  #t)

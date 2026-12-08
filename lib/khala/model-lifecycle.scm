;; Serialized local-model residency and progress state.
;;
;; Khala keeps one local model resident until another model is requested.
;; Requests reuse the resident model; switching text/image models releases the
;; old model before loading the new one.

(define-module (khala model-lifecycle)
  #:use-module (ice-9 format)
  #:use-module (ice-9 threads)
  #:export (call-with-resident-model
            release-resident-model!
            model-lifecycle-status))

(define operation-mutex (make-mutex))
(define status-mutex (make-mutex))

;; ((kind . llm) (key . ...) (name . ...) (value . ...) (release . proc))
(define resident-model #f)

(define status
  '((phase . "idle")
    (kind . #f)
    (current_model . #f)
    (target_model . #f)
    (message . "")
    (progress . #f)
    (resident . #f)
    (started_at . 0)
    (updated_at . 0)))

(define (resident-kind resident) (assoc-ref resident 'kind))
(define (resident-key resident) (assoc-ref resident 'key))
(define (resident-name resident) (assoc-ref resident 'name))
(define (resident-value resident) (assoc-ref resident 'value))
(define (resident-release resident) (assoc-ref resident 'release))

(define (make-resident kind key name value release)
  `((kind . ,kind) (key . ,key) (name . ,name)
    (value . ,value) (release . ,release)))

(define (phase-name phase)
  (if (symbol? phase) (symbol->string phase) (or phase "idle")))

(define (default-message phase)
  (case phase
    ((loading) "正在加载模型")
    ((switching) "正在切换模型")
    ((running) "模型正在运行")
    ((ready) "模型已加载，可继续使用")
    ((unloading) "正在释放模型")
    ((idle) "模型未加载")
    ((error) "模型操作失败")
    (else "")))

(define* (publish! phase kind current target message progress started
                    #:key (resident #f))
  (with-mutex status-mutex
    (set! status
          `((phase . ,(phase-name phase))
            (kind . ,(and kind (if (symbol? kind)
                                   (symbol->string kind)
                                   kind)))
            (current_model . ,current)
            (target_model . ,target)
            (message . ,(or message (default-message phase)))
            (progress . ,progress)
            (resident . ,(and resident #t))
            (started_at . ,started)
            (updated_at . ,(current-time))))))

(define (consistent-progress progress)
  (and (number? progress)
       (let ((value (if (<= progress 1)
                        (* progress 100.0)
                        (* progress 1.0))))
         (max 0 (min 100 (inexact->exact (round value)))))))

(define (status-detail prefix key args)
  (format #f "~a：~a ~s" prefix key args))

(define* (call-with-resident-model kind key name load release run)
  "Run RUN against the resident local model, switching models when needed.

KIND distinguishes model classes (for example llm and image) and KEY identifies
one model inside that class. LOAD returns the engine-specific resource.
RELEASE frees that resource and must only run while no request uses it. RUN
receives the resource and a REPORT procedure. Calls are strictly serialized, so
a task can never observe a model while another task switches it.

The model stays resident after RUN returns or raises. RELEASE runs only before
a different model is loaded, or through release-resident-model!."
  (let ((started (current-time)))
    (with-mutex operation-mutex
      (let ((same? (and resident-model
                        (eq? (resident-kind resident-model) kind)
                        (equal? (resident-key resident-model) key))))
        (cond
         (same?
          (publish! 'ready kind (resident-name resident-model) name
                    "模型已加载，可继续使用" #f started #:resident #t))
         (else
          (when resident-model
            (let ((old resident-model))
              (publish! 'switching kind (resident-name old) name
                        "正在切换模型" #f started #:resident #t)
              (catch #t
                (lambda () ((resident-release old) (resident-value old)))
                (lambda (key . args)
                  (publish! 'error kind (resident-name old) name
                            (status-detail "无法释放旧模型" key args)
                            #f started #:resident #t)
                  ;; Keep the old handle marked resident so a later request
                  ;; can retry the release instead of loading a second model.
                  (apply throw key args)))
              (set! resident-model #f)))
          (publish! 'loading kind #f name "正在加载模型" #f started)
          (let ((value
                 (catch #t
                   (lambda () (load))
                   (lambda (key . args)
                     (publish! 'error kind #f name
                               (status-detail "无法加载模型" key args)
                               #f started)
                     (apply throw key args)))))
            (set! resident-model (make-resident kind key name value release))
            (publish! 'ready kind name name "模型已加载" #f started
                      #:resident #t))))
        (catch #t
          (lambda ()
            (let ((result
                   (run (resident-value resident-model)
                        (lambda (phase progress message)
                          (publish! phase kind name name message
                                    (consistent-progress progress) started
                                    #:resident #t)))))
              (publish! 'ready kind name name "模型已加载，可继续使用"
                        #f started #:resident #t)
              result))
          (lambda (key . args)
            ;; A failed request does not evict the model. The next request can
            ;; create a fresh session; a different model releases it normally.
            (publish! 'ready kind name name
                      (if (eq? key 'khala-cancelled)
                          "已取消，模型保持加载"
                          "模型已加载；上次请求失败")
                      #f started #:resident #t)
            (apply throw key args)))))))

(define* (release-resident-model! #:key kind)
  "Release the resident model synchronously, optionally only for KIND.

Returns #t when a model was released and #f when there was nothing to do. Any
error from the engine's release procedure is reported and re-raised; the
resident slot is cleared only after a successful release."
  (with-mutex operation-mutex
    (let ((old resident-model))
      (if (or (not old) (and kind (not (eq? (resident-kind old) kind))))
          #f
          (let ((started (current-time))
                (old-kind (resident-kind old))
                (old-name (resident-name old)))
            (publish! 'unloading old-kind old-name #f
                      "正在释放模型" #f started #:resident #t)
            (catch #t
              (lambda () ((resident-release old) (resident-value old)))
              (lambda (key . args)
                (publish! 'error old-kind old-name #f
                          (status-detail "无法释放模型" key args)
                          #f started #:resident #t)
                (apply throw key args)))
            (set! resident-model #f)
            (publish! 'idle #f #f #f "模型未加载" #f started)
            #t)))))

(define (model-lifecycle-status)
  "Return the current local-model task status as a JSON-ready alist."
  (with-mutex status-mutex
    (list (cons "phase" (assoc-ref status 'phase))
          (cons "kind" (assoc-ref status 'kind))
          (cons "current_model" (assoc-ref status 'current_model))
          (cons "target_model" (assoc-ref status 'target_model))
          (cons "message" (assoc-ref status 'message))
          (cons "progress" (assoc-ref status 'progress))
          (cons "resident" (assoc-ref status 'resident))
          (cons "started_at" (assoc-ref status 'started_at))
          (cons "updated_at" (assoc-ref status 'updated_at)))))

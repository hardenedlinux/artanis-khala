(define-module (khala engine sonicboom)
  #:use-module (rnrs bytevectors)
  #:use-module (khala png)
  #:use-module (khala model-lifecycle)
  #:use-module (ice-9 format)
  #:export (engine-run-t2i engine-image-capabilities))

(define (sb name)
  (module-ref (resolve-interface '(sonicboom image)) name))

;; The current MOSS-Image binding accepts text, dimensions and sampler options
;; only. It has no init image, reference image or reference-list argument.
(define (engine-image-capabilities)
  '((reference_images . #f)
    (reference_mode . "text-only")
    (max_references . 0)))

(define* (engine-run-t2i params #:key (on-progress (lambda args #t))
                         (cancelled? (lambda () #f)))
  ;; Resolve the optional binding only when SonicBoom is selected for a job.
  (let* ((model-path (assq-ref params 'model_path))
         (name (or (assq-ref params 'model)
                   model-path
                   "image-model"))
         (key (or model-path name)))
    ;; The image model is resident across generations and released only when
    ;; text/image residency changes. free-image-model! is idempotent and waits
    ;; for any active generate-images call, but the coordinator never switches
    ;; while a generation is running.
    (call-with-resident-model
     'image key name
     (lambda () ((sb 'load-image-model) model-path))
     (lambda (model) ((sb 'free-image-model!) model))
     (lambda (model report)
       (let ((images
              ((sb 'generate-images) model
               #:prompt (or (assq-ref params 'positive) "")
               #:negative (or (assq-ref params 'negative) "")
               #:width (or (assq-ref params 'width) 512)
               #:height (or (assq-ref params 'height) 512)
               #:steps (or (assq-ref params 'steps) 20)
               #:guidance (or (assq-ref params 'cfg) 3.0)
               #:seed (or (assq-ref params 'seed) 0)
               #:batch (or (assq-ref params 'batch_size) 1)
               #:progress
               (lambda (image step total)
                 (if (cancelled?)
                     #f
                     (begin
                       (when (and (number? step) (number? total)
                                  (> total 0))
                         (report 'running (/ step total)
                                 "正在生成图像"))
                       (on-progress step total)
                       #t))))))
         (map (lambda (image)
                (let ((width (list-ref image 0))
                      (height (list-ref image 1))
                      (rgb (list-ref image 2)))
                  (rgb->png width height rgb)))
              images))))))

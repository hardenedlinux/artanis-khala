;; Residency policy: reuse the loaded model until a different one is needed.

(use-modules (khala model-lifecycle)
             (ice-9 format)
             (srfi srfi-1))

(define events '())
(define (record! event) (set! events (cons event events)))
(define (events-in-order) (reverse events))
(define (count-event predicate)
  (length (filter predicate (events-in-order))))
(define (check name condition)
  (unless condition (error "model lifecycle test failed" name))
  (format #t "ok ~a~%" name))

(define* (run-model kind key #:optional (body #f))
  (call-with-resident-model
   kind key key
   (lambda ()
     (record! `(load ,kind ,key))
     key)
   (lambda (resource)
     (record! `(release ,kind ,resource)))
   (lambda (resource report)
     (report 'running #f "running")
     (if body (body) resource))))

;; First use loads once.
(check 'first-run (equal? (run-model 'llm "a") "a"))
(check 'first-load
       (equal? (events-in-order) '((load llm "a"))))

;; A second request for the same model neither loads nor releases it.
(run-model 'llm "a")
(check 'same-model-reused
       (equal? (events-in-order) '((load llm "a"))))
(check 'status-ready
       (and (equal? (assoc-ref (model-lifecycle-status) "phase") "ready")
            (assoc-ref (model-lifecycle-status) "resident")))

;; A different model releases the old model before loading the new one.
(run-model 'llm "b")
(check 'switch-order
       (equal? (events-in-order)
               '((load llm "a") (release llm "a") (load llm "b"))))
(check 'status-current-b
       (equal? (assoc-ref (model-lifecycle-status) "current_model") "b"))

;; A failed request leaves the model resident for the next request.
(catch 'request-failed
  (lambda ()
    (run-model 'llm "b" (lambda () (throw 'request-failed))))
  (lambda args #t))
(check 'failure-keeps-model
       (equal? (events-in-order)
               '((load llm "a") (release llm "a") (load llm "b"))))
(run-model 'llm "b")
(check 'retry-reuses-model
       (equal? (events-in-order)
               '((load llm "a") (release llm "a") (load llm "b"))))

;; Text and image share the same residency slot.
(run-model 'image "picture")
(check 'text-image-switch
       (equal? (events-in-order)
               '((load llm "a") (release llm "a") (load llm "b")
                 (release llm "b") (load image "picture"))))

;; Explicit release is synchronous and idempotent.
(check 'explicit-release
       (and (release-resident-model!)
            (not (release-resident-model!))))
(check 'idle-after-release
       (and (equal? (assoc-ref (model-lifecycle-status) "phase") "idle")
            (not (assoc-ref (model-lifecycle-status) "resident"))))

(format #t "model lifecycle tests passed~%")

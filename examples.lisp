;;; Copyright (C) 2026 Mark Watson <markw@markwatson.com>
;;; MIT License
;;;
;;; Examples for JAZ.lisp. Requires FIREWORKS_API_KEY. Run with:
;;;
;;;   sbcl --non-interactive --load examples.lisp
;;;
;;; Each INVOKE runs an agent loop: the LLM writes Common Lisp code, JAZ
;;; evaluates it, and the code ends with a top-level (return value).

(require :asdf)   ; provides UIOP
(load (merge-pathnames "JAZ.lisp" (or *load-truename* *default-pathname-defaults*)))

;; Show the code the LLM writes and what the REPL prints for the first example.
(let ((jaz:*verbose* t))
  ;; Python: invoke(ReturnType(int), task="Calculate the factorial of 10")
  (format t "~&factorial of 10: ~S~%~%"
          (jaz:invoke 'integer :task "Calculate the factorial of 10")))

;; Python: invoke(ReturnType(list), task="Double each number in the list",
;;                numbers=[1, 2, 3, 4, 5])
;; Inputs are bound as REPL variables: the LLM's code can use NUMBERS directly.
(format t "doubled: ~S~%"
        (jaz:invoke 'list :task "Double each number in the list"
                          :numbers '(1 2 3 4 5)))

;; several inputs
(format t "sum: ~S~%"
        (jaz:invoke 'integer :task "Add a and b" :a 1234 :b 4321))

;; string result
(format t "capital: ~S~%"
        (jaz:invoke 'string :task "What is the capital of the country?" :country "France"))

;; boolean result
(format t "is prime: ~S~%"
        (jaz:invoke 'boolean :task "Is n a prime number?" :n 1000003))

;; any Lisp type specifier works, plus (list <type>)
(format t "primes: ~S~%"
        (jaz:invoke '(list integer) :task "List the first 8 prime numbers"))

(format t "word lengths: ~S~%"
        (jaz:invoke '(list (cons string integer))
                    :task "Return an alist pairing each word in the text with its length"
                    :text "the quick brown fox"))

;; Demo (not a failure): a task that never succeeds signals JAZ:JAZ-ERROR,
;; which callers can catch with HANDLER-CASE.
(handler-case (jaz:invoke 'integer :max-iterations 2
                          :task "This task is impossible: signal an error explaining why")
  (jaz:jaz-error (e) (format t "OK - caught JAZ-ERROR as intended: ~A~%" e)))

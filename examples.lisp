;;; Copyright (C) 2026 Mark Watson <markw@markwatson.com>
;;; MIT License
;;;
;;; Examples for JAZ.lisp. Requires FIREWORKS_API_KEY. Run with:
;;;
;;;   sbcl --non-interactive --load examples.lisp

(require :asdf)   ; provides UIOP
(load (merge-pathnames "JAZ.lisp" (or *load-truename* *default-pathname-defaults*)))

;; Python: invoke(ReturnType(int), task="Calculate the factorial of 10")
(format t "factorial of 10: ~S~%"
        (jaz:invoke 'integer :task "Calculate the factorial of 10"))

;; several named inputs
(format t "sum: ~S~%"
        (jaz:invoke 'integer :task "Add the two numbers" :a 1234 :b 4321))

;; string result
(format t "capital: ~S~%"
        (jaz:invoke 'string :task "What is the capital of the country?" :country "France"))

;; boolean result
(format t "is prime: ~S~%"
        (jaz:invoke 'boolean :task "Is the number prime?" :number 97))

;; float result
(format t "pi: ~S~%"
        (jaz:invoke 'float :task "Give the value of pi to 5 decimal places"))

;; list of strings
(format t "colors: ~S~%"
        (jaz:invoke '(list string) :task "List the three primary colors of paint"))

;; list of integers
(format t "primes: ~S~%"
        (jaz:invoke '(list integer) :task "List the first 8 prime numbers"))

;; Demo (not a failure): an unsupported return type signals JAZ:JAZ-ERROR,
;; which callers can catch with HANDLER-CASE.
(handler-case (jaz:invoke 'banana :task "anything")
  (jaz:jaz-error (e) (format t "OK - caught JAZ-ERROR as intended: ~A~%" e)))

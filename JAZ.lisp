;;; Copyright (C) 2026 Mark Watson <markw@markwatson.com>
;;; MIT License
;;;
;;; JAZ.lisp -- the simplest possible Common Lisp version of the Python JAZ
;;; agent framework (https://github.com/jaz-lang/jaz, https://jaz-lang.ai).
;;;
;;;   Python:  invoke(ReturnType(int), task="Calculate the factorial of 10")
;;;   Lisp:    (jaz:invoke 'integer :task "Calculate the factorial of 10")
;;;
;;; As in JAZ, the LLM's reply IS code: the LLM writes Common Lisp, JAZ
;;; evaluates it in a REPL where the inputs are bound as variables, shows the
;;; LLM what it printed (or the error), and loops until the code does a
;;; top-level (return value) of the declared type.
;;;
;;; WARNING: INVOKE evaluates LLM-generated code in your Lisp process. There
;;; is no sandbox; use it only with tasks and models you trust.
;;;
;;; Uses Fireworks AI (OpenAI-compatible chat endpoint); the API key is read
;;; from the FIREWORKS_API_KEY environment variable. The Fireworks HTTP and
;;; JSON code is copied (trimmed down) from ../loving-common-lisp/src/litelm;
;;; HTTPS is done with curl to avoid any cl+ssl / OpenSSL version issues.
;;;
;;; Dependencies: uiop (bundled with ASDF) and the curl command.

(defpackage #:jaz
  (:use #:cl)
  (:export #:invoke #:chat #:llm #:jaz-error
           #:*model* #:*verbose* #:*max-iterations* #:*exec-timeout*))

(in-package #:jaz)

(defvar *model* "accounts/fireworks/models/deepseek-v4p1-flash"
  "Fireworks model used by INVOKE.")

(defvar *fireworks-url* "https://api.fireworks.ai/inference/v1/chat/completions")

(define-condition jaz-error (simple-error) ())

(defun jaz-error (fmt &rest args)
  (error 'jaz-error :format-control fmt :format-arguments args))

;;; ------------------------------------------------------------------
;;; Minimal JSON encoder/decoder (from litelm/json.lisp)
;;;   Lisp -> JSON: string, number, t/:false/:null, alist -> object,
;;;                 other list -> array
;;;   JSON -> Lisp: object -> alist with string keys, array -> list,
;;;                 true -> t, false/null -> nil
;;; ------------------------------------------------------------------

(defun %write-json-string (s out)
  (write-char #\" out)
  (loop for ch across s do
    (case ch
      (#\" (write-string "\\\"" out))
      (#\\ (write-string "\\\\" out))
      (#\Newline (write-string "\\n" out))
      (#\Return (write-string "\\r" out))
      (#\Tab (write-string "\\t" out))
      (t (if (< (char-code ch) 32)
             (format out "\\u~4,'0x" (char-code ch))
             (write-char ch out)))))
  (write-char #\" out))

(defun %json-alist-p (x)
  (and (consp x) (every (lambda (e) (and (consp e) (stringp (car e)))) x)))

(defun write-json (x out)
  (cond ((stringp x) (%write-json-string x out))
        ((eq x t) (write-string "true" out))
        ((eq x :false) (write-string "false" out))
        ((eq x :null) (write-string "null" out))
        ((integerp x) (princ x out))
        ((realp x) (format out "~F" (coerce x 'double-float)))
        ((%json-alist-p x)
         (write-char #\{ out)
         (loop for (k . v) in x for first = t then nil do
           (unless first (write-char #\, out))
           (%write-json-string k out)
           (write-char #\: out)
           (write-json v out))
         (write-char #\} out))
        ((listp x)
         (write-char #\[ out)
         (loop for e in x for first = t then nil do
           (unless first (write-char #\, out))
           (write-json e out))
         (write-char #\] out))
        ((symbolp x) (%write-json-string (string-downcase (symbol-name x)) out))
        (t (jaz-error "Cannot JSON-encode ~S" x))))

(defun json-encode (x)
  (with-output-to-string (out) (write-json x out)))

(defun json-decode (string)
  (let ((pos 0) (len (length string)))
    (labels ((peek () (and (< pos len) (char string pos)))
             (advance () (incf pos))
             (skip-ws ()
               (loop while (member (peek) '(#\Space #\Tab #\Newline #\Return))
                     do (advance)))
             (expect (ch)
               (unless (eql (peek) ch)
                 (jaz-error "JSON parse error at ~D: expected ~S" pos ch))
               (advance))
             (parse-hex4 ()
               (prog1 (parse-integer string :start pos :end (+ pos 4) :radix 16)
                 (incf pos 4)))
             (parse-string ()
               (expect #\")
               (with-output-to-string (out)
                 (loop for ch = (peek) do
                   (cond ((null ch) (jaz-error "Unterminated JSON string"))
                         ((char= ch #\") (advance) (return))
                         ((char= ch #\\)
                          (advance)
                          (let ((esc (peek)))
                            (advance)
                            (case esc
                              (#\n (write-char #\Newline out))
                              (#\t (write-char #\Tab out))
                              (#\r (write-char #\Return out))
                              (#\b (write-char #\Backspace out))
                              (#\f (write-char #\Page out))
                              (#\u (let ((code (parse-hex4)))
                                     ;; UTF-16 surrogate pair (e.g. emoji)
                                     (when (and (<= #xD800 code #xDBFF)
                                                (<= (+ pos 6) len)
                                                (char= (char string pos) #\\)
                                                (char= (char string (1+ pos)) #\u))
                                       (incf pos 2)
                                       (setf code (+ #x10000 (ash (- code #xD800) 10)
                                                     (- (parse-hex4) #xDC00))))
                                     (write-char (code-char code) out)))
                              (t (write-char esc out)))))
                         (t (write-char ch out) (advance))))))
             (parse-number ()
               (let ((start pos) (is-float nil))
                 (when (eql (peek) #\-) (advance))
                 (loop while (and (peek) (digit-char-p (peek))) do (advance))
                 (when (eql (peek) #\.)
                   (setf is-float t) (advance)
                   (loop while (and (peek) (digit-char-p (peek))) do (advance)))
                 (when (member (peek) '(#\e #\E))
                   (setf is-float t) (advance)
                   (when (member (peek) '(#\+ #\-)) (advance))
                   (loop while (and (peek) (digit-char-p (peek))) do (advance)))
                 (let ((token (subseq string start pos)))
                   (if is-float
                       (let ((*read-default-float-format* 'double-float)
                             (*read-eval* nil))
                         (read-from-string token))
                       (parse-integer token)))))
             (parse-seq (open close item)
               (expect open) (skip-ws)
               (if (eql (peek) close)
                   (progn (advance) nil)
                   (loop collect (funcall item) into items
                         do (skip-ws)
                            (cond ((eql (peek) #\,) (advance) (skip-ws))
                                  ((eql (peek) close) (advance) (return items))
                                  (t (jaz-error "JSON parse error at ~D" pos))))))
             (parse-literal (word value)
               (unless (and (<= (+ pos (length word)) len)
                            (string= word string :start2 pos :end2 (+ pos (length word))))
                 (jaz-error "JSON literal parse error at ~D" pos))
               (incf pos (length word))
               value)
             (parse-value ()
               (skip-ws)
               (let ((ch (peek)))
                 (cond ((null ch) (jaz-error "Unexpected end of JSON input"))
                       ((char= ch #\") (parse-string))
                       ((char= ch #\{)
                        (parse-seq #\{ #\}
                                   (lambda ()
                                     (let ((k (parse-string)))
                                       (skip-ws) (expect #\:)
                                       (cons k (parse-value))))))
                       ((char= ch #\[) (parse-seq #\[ #\] #'parse-value))
                       ((char= ch #\t) (parse-literal "true" t))
                       ((char= ch #\f) (parse-literal "false" nil))
                       ((char= ch #\n) (parse-literal "null" nil))
                       ((or (digit-char-p ch) (char= ch #\-)) (parse-number))
                       (t (jaz-error "JSON parse error at ~D: ~S" pos ch))))))
      (parse-value))))

(defun aget (alist key)
  (cdr (assoc key alist :test #'equal)))

;;; ------------------------------------------------------------------
;;; Fireworks chat completion (from litelm/litelm.lisp + providers.lisp)
;;; ------------------------------------------------------------------

(defun %https-post (url api-key body)
  "POST the JSON string BODY to URL with curl and return the response text.
The API key is passed to curl on stdin (not argv), so it never appears in ps."
  (uiop:with-temporary-file (:pathname body-file :stream s :direction :output
                             :external-format :utf-8)
    (write-string body s)
    :close-stream
    (with-input-from-string
        (config (format nil "header = \"Authorization: Bearer ~A\"~%" api-key))
      (uiop:run-program
       (list "curl" "-sS" "--max-time" "180" "-K" "-"
             "-H" "Content-Type: application/json"
             "--data-binary" (format nil "@~A" (namestring body-file))
             url)
       :input config :output :string :error-output :string
       :external-format :utf-8))))


(defun chat (messages &key (model *model*) (max-tokens 4096))
  "Send MESSAGES, a list of (role . content) pairs with role one of
\"system\", \"user\" or \"assistant\", to a Fireworks chat model.
Returns the reply text."
  (let ((key (uiop:getenv "FIREWORKS_API_KEY")))
    (unless (and key (plusp (length key)))
      (jaz-error "Set the FIREWORKS_API_KEY environment variable"))
    (let* ((payload `(("model" . ,model)
                      ("max_tokens" . ,max-tokens)
                      ("temperature" . 0)
                      ("messages" . ,(loop for (role . content) in messages
                                           collect `(("role" . ,role)
                                                     ("content" . ,content))))))
           (json (json-decode (%https-post *fireworks-url* key (json-encode payload)))))
      (when (aget json "error")
        (jaz-error "Fireworks API error: ~A" (json-encode (aget json "error"))))
      (or (aget (aget (first (aget json "choices")) "message") "content") ""))))

(defun llm (prompt &key (model *model*) system)
  "One-shot convenience: send PROMPT (with an optional SYSTEM prompt) and
return the reply text."
  (chat (append (when system (list (cons "system" system)))
                (list (cons "user" prompt)))
        :model model))

;;; ------------------------------------------------------------------
;;; The agent loop: like Python JAZ, the LLM's reply IS code. JAZ runs
;;; it in a REPL, shows the LLM what it printed (or the error), and loops
;;; until the code performs a top-level (return value) of the declared type.
;;; ------------------------------------------------------------------

(defvar *verbose* nil
  "When true, print each step's generated code and REPL output.")

(defvar *max-iterations* 10
  "Maximum number of LLM turns (REPL steps) per INVOKE.")

(defvar *exec-timeout* 60
  "Seconds each step's code may run (SBCL only; NIL for no limit).")

(defvar *max-output-length* 20000
  "REPL output longer than this is truncated before it is sent to the LLM.")

;; Adapted from JAZ's system_prompt / python_repl_description templates.
(defparameter *system-prompt*
  "You are in a multiturn REPL session.

<response_format>
- Respond with ONLY Common Lisp code. Your entire response will be sent verbatim to the REPL and evaluated, form by form.
  Anything in your response that is not valid Common Lisp is a read error.
  - All natural language prose MUST be written as ; comments in your code.
  - Do NOT wrap your code in markdown fences or XML tags.
- Write a brief plan for your next step in comments on the first few lines of your response:

    ;; <brief plan for next step>
    code-for-next-step
</response_format>

<repl_spec>
## Common Lisp REPL specification

- Your response should contain Common Lisp code (SBCL). Your code is read in a fresh package that uses COMMON-LISP.
- After the REPL evaluates your code, everything printed (to *standard-output* or *error-output*), plus the value of the last form or any error, will be shown to you in the next iteration. It is NOT shown to the caller.
- Printed output will be truncated if it is too large.
- The REPL state persists: define variables with DEFPARAMETER and functions with DEFUN and they will be available in future iterations.
- Your code is executed under a timeout of ~A seconds.
- A top-level `(return <value>)` delivers the final result to your caller and ends the REPL session. Only do this once no next step remains and there is nothing left for you to do.
  Do NOT print and return in the same REPL iteration - printing is for observing intermediate output
  to decide your next step, whereas returning is what you do only when no next step remains.
- If what you were asked is impossible, signal an error explaining why with a top-level
  `(error \"<reason why it is impossible>\")`. A top-level ERROR form immediately ends the REPL session.
- Do NOT read or write files, run programs, or access the network.

## Determine the workflow type

The very first user message contains the prompt from your caller. Before writing the code for
your first REPL iteration, determine the most appropriate workflow for responding to it.

- If responding to it can be done with just a direct answer, then hard-code your response:

    (return <hard-coded response>)

- If responding to it can be done with direct computation, then write a program:

    <program computing the result>
    (return <computed result>)

- Otherwise use a multi-step workflow: take small, incremental steps, print intermediate output
  to inform the next step, and return only after the very last step.
</repl_spec>")

(defun %type-label (value)
  "A short type name for VALUE, as shown to the LLM in <name type=\"...\">."
  (typecase value
    (string "string") (integer "integer") (float "float") (ratio "ratio")
    (null "null") (cons "list") (vector "vector") (hash-table "hash-table")
    (symbol "symbol") (function "function")
    (t (string-downcase (princ-to-string (class-name (class-of value)))))))

(defun %truncate (string max)
  (if (and max (> (length string) max))
      (format nil "~A~%[...~D characters omitted...]~%~A"
              (subseq string 0 (floor max 2))
              (- (length string) max)
              (subseq string (- (length string) (floor max 2))))
      string))

(defun %user-prompt (inputs)
  "One <name type=\"...\">value</name> block per input, then a sentence
naming the REPL variables (adapted from JAZ's user_prompt template)."
  (with-output-to-string (s)
    (loop for (name . value) in inputs
          do (format s "<~(~A~) type=\"~A\">~%~A~%</~:*~:*~:*~(~A~)>~%~%"
                     name (%type-label value)
                     (if (stringp value) value (prin1-to-string value))))
    (when inputs
      (format s "The input variable~P ~{`~(~A~)`~^, ~} ~:[is~;are~] available in your REPL ~
                 with descriptions given above."
              (length inputs) (mapcar #'car inputs) (cdr inputs)))))

(defun %strip-fences (code)
  "Remove <think> blocks and markdown fences that some models add anyway."
  (let ((end (search "</think>" code)))
    (when end (setf code (subseq code (+ end (length "</think>"))))))
  (with-output-to-string (out)
    (with-input-from-string (in code)
      (loop for line = (read-line in nil)
            while line
            unless (and (>= (length (string-left-trim " " line)) 3)
                        (string= "```" (string-left-trim " " line) :end2 3))
              do (write-line line out)))))

(defun %type-ok-p (value type)
  "TYPEP, extended with (list <type>) meaning a list whose elements are all <type>."
  (if (and (consp type) (eq (first type) 'list))
      (and (listp value) (every (lambda (v) (%type-ok-p v (second type))) value))
      (typep value type)))

(defun %with-timeout (thunk)
  #+sbcl (if *exec-timeout*
             (sb-ext:with-timeout *exec-timeout* (funcall thunk))
             (funcall thunk))
  #-sbcl (funcall thunk))

(defun %run-step (code package)
  "Read and evaluate CODE form by form in PACKAGE, like a REPL.
Returns four values: RETURNED-P, the returned value, the REPL output text
to show the LLM (what was printed, plus the last value or the error), and
the message of a top-level (error ...) form, which means the agent gave up."
  (let ((marker (make-symbol "COMPLETED"))
        (returned-p nil) (result nil) (last-values :none) (aborted nil))
    (let ((output
            (with-output-to-string (out)
              (let ((*standard-output* out) (*error-output* out) (*trace-output* out)
                    (*package* package) (*read-eval* nil))
                (handler-case
                    (%with-timeout
                     (lambda ()
                       (with-input-from-string (in code)
                         (loop for form = (read in nil in)
                               until (eq form in)
                               do (when (and (consp form) (eq (first form) 'error))
                                    ;; like JAZ's top-level `raise`: give up now
                                    (setf aborted
                                          (handler-case (progn (eval form) "error")
                                            (error (e) (princ-to-string e))))
                                    (return))
                                  ;; Wrap each form in (BLOCK NIL ...) so a top-level
                                  ;; (return x) exits with x. Normal completion yields
                                  ;; (marker . values) instead.
                                  (let ((v (eval `(block nil
                                                    (cons ',marker
                                                          (multiple-value-list ,form))))))
                                    (if (and (consp v) (eq (car v) marker))
                                        (setf last-values (cdr v))
                                        (progn (setf returned-p t result v)
                                               (return))))))))
                  #+sbcl
                  (sb-ext:timeout ()
                    (format out "~&Error: the code timed out after ~A seconds~%"
                            *exec-timeout*))
                  (error (e)
                    (format out "~&Error (~(~S~)): ~A~%" (type-of e) e)))))))
      ;; like a Lisp REPL, also show the value(s) of the last form evaluated
      (when (and (not returned-p) (listp last-values))
        (setf output (format nil "~A~:[~;~%~]=> ~{~S~^, ~}"
                             output (string/= output "") last-values)))
      (values returned-p
              result
              (%truncate (if (string= output "") "(no output)" output)
                         *max-output-length*)
              aborted))))

(defun invoke (return-type &rest inputs
               &key (model *model*) (max-iterations *max-iterations*)
               &allow-other-keys)
  "Run a JAZ-style agent: the LLM writes Common Lisp code that is evaluated
in a REPL, sees what it printed, and repeats until its code does a top-level
(return value) whose value is of RETURN-TYPE (any Lisp type specifier, plus
(list <type>) for a list whose elements are all <type>).

Every keyword argument except :MODEL and :MAX-ITERATIONS is an input: it is
described to the LLM and bound as a variable of the same name in the REPL.

  (invoke 'integer :task \"Calculate the factorial of 10\")           ; => 3628800
  (invoke 'list :task \"Double each number in the list\"
                :numbers '(1 2 3 4 5))                               ; => (2 4 6 8 10)

WARNING: this evaluates LLM-generated code in your Lisp process."
  (let* ((inputs (loop for (k v) on inputs by #'cddr
                       unless (member k '(:model :max-iterations))
                         collect (cons k v)))
         (package (make-package (symbol-name (gensym "JAZ-REPL-")) :use '(:cl)))
         (messages
           (list (cons "system" (format nil *system-prompt* *exec-timeout*))
                 (cons "user" (%user-prompt inputs))
                 (cons "user" (format nil "<return_type>~%~%~(~S~)~%~%</return_type>"
                                      return-type)))))
    ;; bind each input as a global (special) variable in the REPL package
    (loop for (k . v) in inputs
          for sym = (intern (symbol-name k) package)
          do (proclaim `(special ,sym))
             (setf (symbol-value sym) v))
    (unwind-protect
         (loop for iteration from 1 to max-iterations
               do (let ((code (%strip-fences (chat messages :model model))))
                    (when *verbose*
                      (format t "~&--- step ~D: code ---~%~A~&" iteration code))
                    (multiple-value-bind (returned-p value output aborted)
                        (%run-step code package)
                      (when aborted
                        (jaz-error "The agent gave up: ~A" aborted))
                      (let ((feedback
                              (cond ((not returned-p) output)
                                    ((%type-ok-p value return-type) (return value))
                                    ;; like JAZ's ReturnType hook: report and continue
                                    (t (format nil "~:[~A~&~;~*~]Error: Expected to return ~
                                                    object of type ~(~S~). Got object of ~
                                                    type ~(~S~) instead: ~S"
                                               (string= output "(no output)") output
                                               return-type (type-of value) value)))))
                        (when *verbose*
                          (format t "--- step ~D: output ---~%~A~%" iteration feedback))
                        (setf messages (append messages
                                               (list (cons "assistant" code)
                                                     (cons "user" feedback)))))))
               finally (jaz-error "No result of type ~S after ~D iterations"
                                  return-type max-iterations))
      (delete-package package))))

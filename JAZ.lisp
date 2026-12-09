;;; Copyright (C) 2026 Mark Watson <markw@markwatson.com>
;;; MIT License
;;;
;;; JAZ.lisp -- the simplest possible Common Lisp take on the Python JAZ
;;; library: call an LLM with named inputs and get back a value of a declared
;;; Lisp type.
;;;
;;;   Python:  invoke(ReturnType(int), task="Calculate the factorial of 10")
;;;   Lisp:    (jaz:invoke 'integer :task "Calculate the factorial of 10")
;;;
;;; Supported return types:
;;;   integer, number (or float/real), string, boolean, (list <type>)
;;;
;;; Uses Fireworks AI (OpenAI-compatible chat endpoint); the API key is read
;;; from the FIREWORKS_API_KEY environment variable. The Fireworks HTTP and
;;; JSON code is copied (trimmed down) from ../loving-common-lisp/src/litelm;
;;; HTTPS is done with curl to avoid any cl+ssl / OpenSSL version issues.
;;;
;;; Dependencies: uiop (bundled with ASDF) and the curl command.

(defpackage #:jaz
  (:use #:cl)
  (:export #:invoke #:*model* #:llm #:jaz-error))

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

(defun llm (prompt &key (model *model*) (system nil) (max-tokens 4096))
  "Send PROMPT to a Fireworks chat model and return the reply text."
  (let ((key (uiop:getenv "FIREWORKS_API_KEY")))
    (unless (and key (plusp (length key)))
      (jaz-error "Set the FIREWORKS_API_KEY environment variable"))
    (let* ((payload `(("model" . ,model)
                      ("max_tokens" . ,max-tokens)
                      ("temperature" . 0)
                      ("messages" .
                       (,@(when system `((("role" . "system") ("content" . ,system))))
                        (("role" . "user") ("content" . ,prompt))))))
           (json (json-decode (%https-post *fireworks-url* key (json-encode payload)))))
      (when (aget json "error")
        (jaz-error "Fireworks API error: ~A" (json-encode (aget json "error"))))
      (aget (aget (first (aget json "choices")) "message") "content"))))

;;; ------------------------------------------------------------------
;;; Typed invoke
;;; ------------------------------------------------------------------

(defun type-description (type)
  "Describe a Lisp return TYPE as a JSON type for the prompt."
  (cond ((eq type 'integer) "an integer")
        ((member type '(number float real double-float single-float)) "a number")
        ((eq type 'string) "a string")
        ((eq type 'boolean) "a boolean (true or false)")
        ((and (consp type) (eq (first type) 'list))
         (format nil "a JSON array where every element is ~A"
                 (type-description (second type))))
        (t (jaz-error "Unsupported return type ~S" type))))

(defun coerce-result (value type)
  "Check (and lightly coerce) the decoded JSON VALUE against TYPE."
  (flet ((bad () (jaz-error "LLM returned ~S, which is not of type ~S" value type)))
    (cond ((eq type 'integer)
           (cond ((integerp value) value)
                 ((and (floatp value) (= value (round value))) (round value))
                 (t (bad))))
          ((member type '(number real)) (if (realp value) value (bad)))
          ((member type '(float double-float single-float))
           (if (realp value) (coerce value type) (bad)))
          ((eq type 'string) (if (stringp value) value (bad)))
          ((eq type 'boolean) (if (member value '(t nil)) value (bad)))
          ((and (consp type) (eq (first type) 'list))
           (if (listp value)
               (mapcar (lambda (v) (coerce-result v (second type))) value)
               (bad)))
          (t (bad)))))

(defun extract-json-object (text)
  "Pull the {\"result\": ...} object out of TEXT, ignoring any surrounding
chatter, <think> blocks or ``` fences."
  (let* ((key (or (search "\"result\"" text :from-end t)
                  (jaz-error "No \"result\" in LLM reply: ~S" text)))
         (start (position #\{ text :end key :from-end t))
         (end (position #\} text :from-end t)))
    (unless (and start end (< start end))
      (jaz-error "No JSON object in LLM reply: ~S" text))
    (subseq text start (1+ end))))

(defun invoke (return-type &rest inputs &key (model *model*) &allow-other-keys)
  "Ask the LLM to perform a task described by keyword INPUTS and return a
value of RETURN-TYPE, e.g. (invoke 'integer :task \"Calculate 10!\").
Every keyword except :MODEL is passed to the LLM as a named input."
  (let* ((inputs (loop for (k v) on inputs by #'cddr
                       unless (eq k :model) collect (cons k v)))
         (prompt
           (with-output-to-string (s)
             (format s "Inputs:~%")
             (loop for (k . v) in inputs
                   do (format s "  ~(~A~): ~A~%" k v))
             (format s "~%Perform the task described by the inputs. Respond with ONLY ~
                        a JSON object of the form {\"result\": <value>} where <value> ~
                        is ~A. No explanation, no markdown."
                     (type-description return-type))))
         (reply (llm prompt :model model
                            :system "You are a precise function. You always reply with a single JSON object and nothing else.")))
    (coerce-result (aget (json-decode (extract-json-object reply)) "result")
                   return-type)))

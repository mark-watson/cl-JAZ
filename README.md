# cl-JAZ — a minimal Common Lisp version of JAZ

`JAZ.lisp` is a small, single-file Common Lisp version of the Python
**JAZ** agent framework:

- Code: [github.com/jaz-lang/jaz](https://github.com/jaz-lang/jaz)
- Docs: [jaz-lang.ai](https://jaz-lang.ai)
- Paper: Zhening Li, Joshua Liu, Mateja Vukelic, Nicole Shen, Supriya Lall,
  Amitayush Thakur, Alex Zhang, Omar Khattab, Jonathan Light and Armando
  Solar-Lezama, *Harness as a Language: A Minimalist Agent Framework With
  Maximal Expressivity*, [arXiv:2609.26891](https://arxiv.org/abs/2609.26891) (2026).

All credit for the design goes to the JAZ authors. This is an independent
re-implementation of JAZ's core `invoke` loop in Lisp, not a port of its code.
Its prompts are adapted from JAZ's prompt templates, with Python replaced by
Common Lisp. If you use the ideas, please cite their paper.

The Fireworks AI request code and the small self-contained JSON
encoder/decoder are adapted from Mark Watson's `litelm` library
(`loving-common-lisp/src/litelm`).

## The idea

In JAZ, the LLM's reply **is code**. `invoke` puts the LLM in a REPL session:
the LLM writes code, JAZ runs it and shows the LLM what it printed (or the
error), and this repeats until the code returns a value of the declared type.

Python JAZ:

```python
from jaz import invoke
from jaz.hooks import ReturnType

result = invoke(ReturnType(int), task="Calculate the factorial of 10")
print(result)  # 3628800
```

Common Lisp, with this library:

```lisp
(jaz:invoke 'integer :task "Calculate the factorial of 10")   ; => 3628800
```

With `jaz:*verbose*` set to `t` you can watch the agent work. Here the LLM
solved the task in one step, with Lisp code that JAZ evaluated:

```
--- step 1: code ---
;; Calculate 10! directly and return the integer result.
(return (loop for i from 1 to 10 for acc = 1 then (* acc i) finally (return acc)))
factorial of 10: 3628800
```

## Safety warning

`invoke` **evaluates LLM-generated code in your Lisp process**, with your
user's permissions. The prompt tells the LLM not to touch files, programs or
the network, and `#.` read-time evaluation is disabled, but none of that is
a sandbox: the generated code can do anything your Lisp can. Python JAZ adds
import and file-path guards, but its README also says these are "rules
inside one process, not an operating-system sandbox". Use this only with
tasks and models you trust, ideally in a container or VM.

## Requirements

- SBCL (other Lisps work, but the per-step timeout is SBCL-only)
- The `curl` command (used for HTTPS)
- A [Fireworks AI](https://fireworks.ai) API key in the environment:

```bash
export FIREWORKS_API_KEY=...
```

There are no Quicklisp dependencies. HTTPS goes through `curl` via
`uiop:run-program` instead of dexador/cl+ssl, which avoids OpenSSL version
mismatches. The API key is passed to curl on stdin, so it does not show up in
the process list.

## Running the examples

```bash
sbcl --non-interactive --load examples.lisp
```

Expected output (the LLM's code for the first example will vary):

```
--- step 1: code ---
;; Calculate 10! directly and return the integer result.
(return (loop for i from 1 to 10 for acc = 1 then (* acc i) finally (return acc)))
factorial of 10: 3628800

doubled: (2 4 6 8 10)
sum: 5555
capital: "Paris"
is prime: T
primes: (2 3 5 7 11 13 17 19)
word lengths: (("the" . 3) ("quick" . 5) ("brown" . 5) ("fox" . 3))
OK - caught JAZ-ERROR as intended: The agent gave up: This task is impossible: ...
```

The last line is a deliberate demo of error handling, not a failure.

## API

### `(jaz:invoke return-type &rest inputs &key model max-iterations)`

Runs the agent loop and returns a value of RETURN-TYPE.

- **RETURN-TYPE** is any Lisp type specifier (`integer`, `string`, `list`,
  `(integer 0 100)`, `(or null string)`, ...), checked with `typep`. As an
  extension, `(list <type>)` means a list whose elements are all `<type>`,
  e.g. `(list integer)` or `(list (cons string integer))`.
- **INPUTS**: every keyword argument except `:model` and `:max-iterations` is
  an input, as in JAZ. Each one is shown to the LLM and **bound as a variable
  of the same name** in the REPL, so the generated code can use it directly:

  ```lisp
  ;; Python: invoke(ReturnType(list), task="Double each number in the list",
  ;;                numbers=[1, 2, 3, 4, 5])
  (jaz:invoke 'list :task "Double each number in the list"
                    :numbers '(1 2 3 4 5))                  ; => (2 4 6 8 10)
  ```

  Avoid input names that are Common Lisp symbols (`:list`, `:count`, ...),
  since the REPL package uses `COMMON-LISP`.

### Settings

| Variable | Default | Meaning |
|---|---|---|
| `jaz:*model*` | `"accounts/fireworks/models/deepseek-v4p1-flash"` | Fireworks model (or pass `:model`) |
| `jaz:*verbose*` | `nil` | Print each step's code and REPL output |
| `jaz:*max-iterations*` | `10` | Maximum LLM turns per `invoke` (or pass `:max-iterations`) |
| `jaz:*exec-timeout*` | `60` | Seconds each step's code may run (SBCL; `nil` = no limit) |

### `(jaz:chat messages &key model)` and `(jaz:llm prompt &key model system)`

Plain chat-completion calls that return the reply text. `chat` takes a list
of `("role" . "content")` pairs; `llm` is a one-shot convenience wrapper.

### `jaz:jaz-error`

Signaled when the API key is missing, Fireworks returns an error, the agent
gives up with a top-level `(error ...)`, or no valid result arrives within
`max-iterations`:

```lisp
(handler-case (jaz:invoke 'integer :task "...")
  (jaz:jaz-error (e) (format t "caught: ~A~%" e)))
```

## How it works

1. **Prompt.** `invoke` sends three messages, following JAZ's templates:
   - a system prompt saying the LLM is in a multi-turn Common Lisp REPL, must
     reply with only code (prose as `;` comments), and finishes with a
     top-level `(return value)`;
   - one block per input, e.g. `<task type="string">...</task>`, and a sentence
     naming the REPL variables;
   - a `<return_type>` block with the declared type.
2. **REPL.** Each input is bound as a special variable in a fresh package
   that uses `COMMON-LISP`. The LLM's reply (with any stray markdown fences or
   `<think>` blocks removed) is read and evaluated one form at a time, with
   `*read-eval*` off and a per-step timeout.
3. **Return.** Each top-level form is evaluated inside `(block nil ...)`, so a
   top-level `(return value)` delivers the result, just like `return` in JAZ.
   A `return` inside a `loop` or `dolist` keeps its normal Lisp meaning.
4. **Feedback.** If the code doesn't return, everything it printed, plus the
   last form's value (as a Lisp REPL shows it) or the error and any compiler
   warnings, goes back to the LLM as the next message, and the loop continues.
5. **Type check.** Like JAZ's `ReturnType` hook, a returned value of the wrong
   type isn't accepted. The LLM is told "Expected to return object of type ...
   Got object of type ... instead" and gets another turn.
6. **Giving up.** A top-level `(error "reason")` ends the session at once,
   like a top-level `raise` in JAZ, and `invoke` signals `jaz:jaz-error`.
7. The REPL package is deleted when `invoke` finishes.

## Files

| File | Contents |
|---|---|
| `JAZ.lisp` | The library: JSON, Fireworks call, the REPL step and the `invoke` agent loop |
| `examples.lisp` | Runnable examples, including a verbose run and error handling |
| `README.md` | This file |

## Not included

This covers only JAZ's core `invoke` loop. It doesn't implement JAZ's
other features: hooks (budgets, logging, tracing, validators), recursive
sub-invokes, passing Lisp functions as tools with their docstrings rendered
in the prompt, `jaz.scope`, async `ainvoke`, the interactive `jaz` console,
or providers other than Fireworks AI.

## License

MIT — Copyright (C) 2026 Mark Watson. JAZ itself is a separate project with
its own license; see its repository.

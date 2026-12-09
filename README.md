# cl-JAZ — a minimal Common Lisp take on JAZ

`JAZ.lisp` is a very small Common Lisp library inspired by the Python
**JAZ** library ([jaz-lang.ai](https://jaz-lang.ai),
[quick start](https://jaz-lang.ai/docs/getting-started/quick-start/)). Credit
for the idea and the API design goes to the authors of the original Python
JAZ library; this is an independent, much simpler re-implementation of its
core idea, not a port of its code.

The idea: call an LLM like an ordinary function. You describe the task with
named inputs and **declare the return type**, and you get back a real value of
that type rather than free-form text.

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

The Fireworks AI request code and the small self-contained JSON
encoder/decoder are adapted from Mark Watson's `litelm` library
(`loving-common-lisp/src/litelm`).

## Requirements

- SBCL (or another Common Lisp with ASDF/UIOP)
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

Add `--no-userinit` to skip your `~/.sbclrc`. Expected output:

```
factorial of 10: 3628800
sum: 5555
capital: "Paris"
is prime: T
pi: 3.14159d0
colors: ("red" "blue" "yellow")
primes: (2 3 5 7 11 13 17 19)
OK - caught JAZ-ERROR as intended: Unsupported return type BANANA
```

The last line is a deliberate demo of error handling, not a failure.

## API

### `(jaz:invoke return-type &rest inputs &key model)`

Sends the keyword INPUTS to the LLM as named inputs, asks it to perform the
task they describe, and returns a value of RETURN-TYPE. Every keyword except
`:model` becomes an input, so you can pass as many as you like:

```lisp
(jaz:invoke 'integer :task "Add the two numbers" :a 1234 :b 4321)  ; => 5555
(jaz:invoke 'string  :task "What is the capital of the country?"
                     :country "France")                            ; => "Paris"
```

Supported return types:

| Lisp type | Result |
|---|---|
| `integer` | an integer |
| `number`, `real` | any real number |
| `float`, `double-float`, `single-float` | coerced to that float type |
| `string` | a string |
| `boolean` | `t` or `nil` |
| `(list <type>)` | a list whose elements are all `<type>`, e.g. `(list string)` |

### `(jaz:llm prompt &key model system max-tokens)`

A plain chat-completion call that returns the reply text. `invoke` is built on
top of it.

### `jaz:*model*`

The Fireworks model to use. The default is
`"accounts/fireworks/models/deepseek-v4p1-flash"`. Change it globally with
`setf`, or for one call with `:model`:

```lisp
(setf jaz:*model* "accounts/fireworks/models/kimi-k3")
(jaz:invoke 'integer :task "2 + 2" :model "accounts/fireworks/models/glm-5p3")
```

### `jaz:jaz-error`

Signaled for a missing API key, a Fireworks API error, an unsupported return
type, a reply that has no JSON result, or a result of the wrong type:

```lisp
(handler-case (jaz:invoke 'banana :task "anything")
  (jaz:jaz-error (e) (format t "caught: ~A~%" e)))
```

## How it works

1. `invoke` turns the keyword inputs into a prompt like:

   ```
   Inputs:
     task: Calculate the factorial of 10

   Perform the task described by the inputs. Respond with ONLY a JSON object
   of the form {"result": <value>} where <value> is an integer. ...
   ```

   The phrase describing `<value>` comes from the declared return type.
2. `llm` sends the prompt to the Fireworks OpenAI-compatible chat endpoint
   (`https://api.fireworks.ai/inference/v1/chat/completions`) with temperature 0.
3. `invoke` pulls the `{"result": ...}` object out of the reply, ignoring any
   extra text, `<think>` blocks or Markdown code fences around it.
4. The value is decoded, checked against the return type (and lightly coerced,
   e.g. `10.0` to `10` for `integer`), and returned as a plain Lisp value.

## Files

| File | Contents |
|---|---|
| `JAZ.lisp` | The library: JSON encoder/decoder, Fireworks call, typed `invoke` |
| `examples.lisp` | Runnable examples for each supported return type plus error handling |
| `README.md` | This file |

## Limitations

This is intentionally minimal. It covers only the typed-return `invoke` idea
from Python JAZ. It does not implement the rest of that library's features,
and it uses only Fireworks AI as the LLM provider.

## License

MIT — Copyright (C) 2026 Mark Watson

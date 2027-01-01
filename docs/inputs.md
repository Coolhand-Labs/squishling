# Inputs

Everything a squished method is called with goes to the model as JSON: Strings, numbers, Hashes, Arrays. Files go
alongside it. You don't declare any of it or wrap it in a Squishling type: pass what you have, and apply a policy to
all of it with [`squish_sanitize`](#sanitizing-inputs).

| You pass | The model gets |
|---|---|
| A String (an HL7 v2 message, a note) or a Hash/Array (a FHIR resource, parsed) | It as text, in the JSON `arguments` |
| An image (PNG, JPEG, GIF, WebP) | The image, as `{"attached_image": N}` in the input (see [Images](images.md)) |
| A PDF | The document, as `{"attached_document": N}` |
| A text file (`.hl7`, `.json`, `.csv`, `.xml`, `.txt`) | Its text, as if you had passed the String |
| A TIFF (a fax), a HEIC (an iPhone photo), anything else | Nothing, until a sanitizer converts it: the call is refused, saying so |

```ruby
class ChartReader
  include Squishling

  squishling model: "gpt-5"
  purpose "Summarize this patient's chart."
  output_schema { string :summary }
end

ChartReader.call(adt: File.read("adt.hl7"), bundle: JSON.parse(bundle_json), scan: referral.pdf, note: note_photo)
```

Pass FHIR as a parsed Hash, not a JSON String: a String is sent as an escaped string inside the JSON.

## Passing files directly

Squishling recognizes these by what they respond to, so no ActiveStorage or Rack dependency is needed:

| Passed | Read as |
|---|---|
| ActiveStorage blob or attachment (`download`, `content_type`, `byte_size`) | its bytes |
| `has_one_attached` (`attached?`, `attachment`) | its file, or `nil` when nothing is attached |
| `has_many_attached` (`attachments`, `attached?`) | one file per attachment |
| An upload (`tempfile`, `content_type`, `original_filename`) | its tempfile |
| `File`, `Tempfile`, `StringIO`, or any IO | everything in it (the position you left it at is restored) |
| `Pathname` | the file (a `Pathname` that used to go out as text now reads the file, so pass a String for a path you mean as text) |
| A binary String that starts with a known file signature (PDF, PNG, JPEG, GIF, WebP, TIFF, HEIC) | that file: what `download`, `File.binread`, or a webhook body returns |
| An `http(s)` `URI` whose path ends in an image extension | an image URL the provider fetches (with the RubyLLM adapter, RubyLLM may download it itself: see [Untrusted URLs and paths](images.md#untrusted-urls-and-paths)) |

What a file is comes from its bytes, then its declared type, then its name's extension.

A text String is never read as a file: a string that names a path would let input choose which file leaves the process,
and a text String that happens to start with `%PDF-` is still text. Only the LLM path reads files: the hardened path gets
exactly what was passed.

An object is recognized by the methods it answers (`download`, `read`, `attachment`, and so on), which is a guess, so
anything you said explicitly comes first. In order: a class that defines `to_squishling` is sent as what that returns
(and if it returns a file, the file is read); an `OpenStruct` is sent as its members, even when they are named
`download` or `content_type`; then the shapes in the table above are read as files. `to_squishling` is checked first on
every object except a `String` (a String subclass is sent as its own text), `Image`, and `Document`, so it also shapes a `Struct`, `Data`, exception, or `Hash`/`Array` subclass; without it those are walked
as containers (their members, elements, or message), before any file shape is considered.

A file that is empty, can't be read, or is over a limit raises `InputRejectedError` before any request, naming where it
was (`arguments.scan`) but never the file. Only an identifier-shaped Symbol Hash key (a name you chose in code)
appears in that path; every String key, identifier-shaped or not (`"MRN12345"`, `"jane_doe"`), appears as `[key]`. A
binary String that is neither a known file nor UTF-8 text is refused too.

### Arrays of files

Each file in an Array (or Hash, or `has_many_attached`) is its own placeholder, in order: `pages: [a, b, c]` is sent as
`{"pages":[{"attached_image":1},{"attached_image":2},{"attached_image":3}]}`, so the model can tell which is which.
Images and documents are numbered apart. The same file passed twice is attached once, and so are two files with
identical bytes. The call is all or nothing: if any file is refused, the whole call is. A file that can't be read stops the call at
that file, named by its path; the sanitizers and the serializer list every problem at once. Files are counted
against `max_files` as they are read, before duplicates are merged. Each sanitizer is held to the limit again for the files it returns, and the
call's final files are counted once more. Filter your own Array first to send only some.

### Limits

`config.max_files` (20), `config.max_file_bytes` (20 MB, per file), and `config.max_total_file_bytes` (100 MB, all of a
call's files together) bound a call, explicit `Squishling::Image`s and `Squishling::Document`s included; set any to
`nil` to lift it. A file's size is checked before it is read when it is known (a blob's `byte_size`, a `File`'s size),
and a stream of unknown size is read no further than one byte past the limit, so an oversized file is refused without
being loaded whole. A file always goes inline with the request: the RubyLLM adapter turns off RubyLLM's automatic upload
of large files to a provider's Files API. For `max_total_file_bytes`, a file that wouldn't fit in what the files already
read leave is refused the same way, unread, and the total is checked once more over the files the call sends (an
explicit `Image` or `Document` passed twice counts once, as it is sent once; a file read from a blob, path, or stream
counts each time it is read). Each file is held in memory several times over (its bytes, its base64 data URI, the JSON
body), and concurrent [samples](harnesses.md) multiply that, so lower the total if your calls run in small processes;
the default is in line with what providers' request limits allow. `Squishling::Image.from_path` holds a file to
`max_file_bytes` as well, raising `InputRejectedError` before reading it. Text isn't capped by these: bound it in a
sanitizer, or with a [token budget](failures.md#capping-a-calls-cost-token-budgets).

## How arguments are named

Each argument goes to the model, to `squish_when` guards, and to `squish_validate` under its parameter's name: a
positional by the name it is bound to (`arg0`, `arg1`, ... for a destructuring parameter with none, `args` for an
anonymous splat), a keyword by its own. A keyword that a positional already took the name of is refused, though Ruby
itself would accept the call:

```ruby
def call(text, **opts) = ...

call("hello", tone: "formal") # fine: text and tone
call("hello", text: "bye")    # InputRejectedError: arguments.text: a keyword has the same name as this positional input
```

With a positional `text` and a keyword `text` sent under one name, one value would silently replace the other, and an
options Hash forwarded as `**opts` could override a positional input. It is refused before the guards and the hardened path run (so
the method's Ruby never sees it either), as `InputRejectedError`: never retried, escalated, or absorbed by
`squish_fallback`. The message names the input, not the keyword or either value, and `Testing.preview`, `validate` and
`fallback_for` raise the same. A keyword that matches a declared keyword parameter isn't a clash (Ruby binds it
itself), and neither is a bare keyword Hash a method with no keyword parameters takes as its last positional.

## Sanitizing inputs

`squish_sanitize` filters or rewrites everything a call would send, before any request: de-identify health data, convert
a fax, scan an upload, refuse what shouldn't leave. It is offered every node of the input, parents before their
children, and what it returns is what the model gets.

```ruby
class ChartReader
  squish_sanitize do |value:, path:, reject:, **|
    case value
    when String then value.gsub(/\b\d{3}-\d{2}-\d{4}\b/, "[SSN]")
    when Hash then path.end_with?(".resource") ? value.except("ssn", "mrn") : value
    when Squishling::Document
      reject.call("fax is over 10 MB") if value.bytesize > 10_000_000
      value.media_type == "image/tiff" ? Tiff.to_pdf(value) : value   # your own converter
    else value
    end
  end
end
```

| Keyword | |
|---|---|
| `value` | The node: a Hash, Array, String, number, `true`/`false`/`nil`, or a `Squishling::Image` or `Squishling::Document` (`media_type`, `bytesize`, `data`). Any other object is offered as the plain data that is sent for it (a Struct's members, a Set's elements, what an object's `to_squishling` returns, a Date as a String), so you see what would be sent. |
| `path` | Where it is: `"arguments.bundle.entry[0].resource"`, or `"context.mrn"` for a `squish_context` value or a `squish!` `context:` |
| `reject` | Call it with a message (or an Array of them) to refuse the call. It records the problem and carries on, so one error lists every one |

Declare only the keywords you use. Evaluated against the instance, so it can call your own methods.

- **The return value replaces the node, always.** Return `value` to keep it. Returning `nil` sends `nil`: nothing is
  "unchanged" by accident. What you return is read like any input (even the node itself, changed in place), so a converter can return a
  `File`, a `StringIO`, or a `Pathname`, and a Hash you return has its children offered next. Strings are copies, so
  changing one in place never changes the caller's. Returning a Hash without a key drops the field.
- **Converting a file.** No provider takes TIFF or HEIC, and Squishling ships no converters. Return a PNG, JPEG, or PDF
  from yours. A file still of a type no adapter sends after the sanitizers have run is refused, naming where it was.
- **Rejecting.** `reject.call("message")` raises `Squishling::InputRejectedError` after the pass, with every problem in
  `rejections` (`path` and `message`). No request is made, and `squish_fallback` does not absorb it: the input is what is
  wrong, so you decide what to do. Write messages without the value in them.
- **Failing closed.** A sanitizer that raises stops the call with its own exception, and nothing is sent.
- **Levels compose.** `config.sanitizer = hook` (or a list), `squish_sanitize` on a class (a subclass adds to its
  parent's), and `squish :method, sanitize: hook` all run, in that order, each over what the one before returned. None
  can switch another off, `false` is refused, and `squish!` has no way around them. A method's `sanitize:` adds to the
  ones declared for it before, in the same class or a parent (a subclass's `squish :m` doesn't replace its parent's),
  parent first; a sanitizer declared at both levels runs twice.

### What it covers

It covers the arguments, `squish_context` values, and a `squish!` call's `context:`: everything that leaves the
process as input. The squawk report's `input`, a judge, and escalation all build from what it returned, as does
`Squishling::Testing.preview`. It does **not** cover:

- The purpose and `append_to_purpose` (your own text and source).
- The hardened path, `squish_when`, and `squish_fallback`, which get the input as it was passed. An
  [apprentice](apprentice.md) therefore compares the hardened result on the raw input with the model's on the sanitized one.
- Hash keys. A sanitizer is offered every value, never a key, so it can neither redact nor reject one, and a key is
  sent to the model as it is. Squishling treats keys as schema (field names you chose), not data, and a sanitizer is
  about data, so don't put an identifier (a name, an MRN, an email) in a key: key the Hash by a field name and put the
  identifier in a value, where a sanitizer can reach it. The same rule keeps keys out of error messages: an
  `InputRejectedError` path quotes a Symbol key and masks every String key as `[key]`, since a String key may be data
  and error trackers collect messages. (A Symbol key can't be told from a name you chose, so it is quoted: don't build
  Symbols from data either, as `JSON.parse(symbolize_names: true)`, `symbolize_keys`, or `OpenStruct.new(hash)` would.)
- What the model returns: a rejected output is forwarded to the next escalation step as the model wrote it.
- Your own `squish_validate` and field `validate:` code, which get the raw input as keywords. A message they return goes
  back to the model in the re-ask, into `InvalidOutputError#message`, and to any outer-loop agent that defines
  `invalid_output` (the Coolhand outer-loop agent sends it to Coolhand as feedback by default), so a message that
  interpolates an input value carries it past the sanitizer. Keep those messages to the field and the constraint,
  never the value.

A sanitizer is a place to enforce a policy, not a compliance program: whether a provider may receive health data at all
is for your agreements and counsel.


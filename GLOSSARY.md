<!--
SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>
SPDX-License-Identifier: MIT
-->

# zig-svg

Drawing SVG documents, and making the ones strangers wrote safe to serve.

## Language

**Static SVG**:
The part of SVG that describes one still picture, plus the text that describes that picture to a reader who cannot see it. Scripting, animation and `<foreignObject>` are outside it.
_Avoid_: Safe subset, SVG profile

**Sanitize**:
To produce from an untrusted document a new, **self-contained** document holding only **static SVG**. What is not allowed is **removed**; a document that cannot be read at all is **refused**.
_Avoid_: Clean, scrub, filter (a filter is `<filter>`)

**Sandbox**:
To run the renderer or the sanitizer where it can harm nothing, should a document take it over. It protects whoever runs it; **sanitizing** protects whoever looks at what comes out.
_Avoid_: Isolate, jail

**Remove**:
To leave a disallowed piece out of the sanitized document and carry on with the rest.
_Avoid_: Strip, drop, skip

**Refuse**:
To produce nothing and report an error instead.
_Avoid_: Reject, fail

**Self-contained**:
Said of a document that makes no **loads**.
_Avoid_: Standalone, sealed

**Load**:
A reference to something outside the document that is fetched without the reader doing anything, such as a picture, a stylesheet or a font.
_Avoid_: External reference (a **link** is one too)

**Link**:
A reference to something outside the document that is followed only when the reader activates it.
_Avoid_: External reference, anchor

**Local reference**:
A reference to another element of the same document by its `id`.
_Avoid_: Internal link, fragment

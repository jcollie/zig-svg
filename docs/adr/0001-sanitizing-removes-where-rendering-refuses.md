<!--
SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>
SPDX-License-Identifier: MIT
-->

# Sanitizing removes where rendering refuses

The renderer refuses a document holding anything it cannot draw, because a
picture quietly missing a piece is the failure nobody notices. The sanitizer
does the opposite: it keeps an allowlist, removes everything not on it, and
reports what it removed. It refuses only when there is no trustworthy document
to produce. Real uploads from Inkscape and Illustrator are full of metadata
that is not on any allowlist, so refusing them would refuse most of what the
sanitizer is for.

The allowlist is static SVG, the same subset the renderer aims at, rather than
everything a browser can show safely. That turns animated pictures into still
ones. In exchange, animation cannot rewrite an attribute after it was checked,
and rendering a document before and after sanitizing is a meaningful test.

## Considered Options

- **Refuse, as the renderer does.** Consistent, but unusable on real files.
- **Allow animation too.** Every animated attribute and every value it can take
  would need the same checks as the attribute itself.
- **Require that zig-svg can draw the result.** Safety would then depend on
  which features the renderer has so far, and a valid document with vertical
  text would be refused.

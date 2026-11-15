# opentype

A Zig library for parsing, shaping, hinting, and rasterizing OpenType and TrueType fonts. It covers `glyf`/CFF/CFF2 outlines, variable fonts (`fvar`/`gvar`/`avar`), COLR/COLRv1 color glyphs, the TrueType bytecode hinting VM, and CFF stem hinting. Text shaping implements GSUB/GPOS lookups plus complex-script pipelines for Arabic, Hebrew, Indic, Khmer, Myanmar, and the Universal Shaping Engine (USE), alongside Unicode bidi (UAX #9) and line-breaking (UAX #14). Font discovery (getting fonts installed on your system) is available as opt-in backends — Fontconfig (Linux), CoreText (MacOs,iOS), DirectWrite (Windows), and Android

STATUS:
WIP. features may or may not be working. If you are looking for well tested for production look at (HarfBuzz, Freetype etc.)

Goals:

- single library fulfilling your GUI's text rendering needs
- written fully in zig, using std (ziglang.org)
- broad coverage for modern fonts and rendering
- system font discovery
- correctness, handling malicious input
- on par or possibly better performance (current benchmarks: same order of magnitude as established libraries, tradeoffs are taken towards general usage patterns)

_We stand on the shoulders of giants._
Most components have there origin or atleast are heavily inspired from a proven reference implementation (HarfBuzz, FreeType, font-kit).

current work is focused on coverage for the whole library through (differential) fuzz testing using afl++.
having fuzzing in place increases correctness and reduces fear of introducing vulnerabilities when optimizing for performance.

i wanted to keep the source small and clean, so this repro has only small inline tests.
the whole dev code sits in a privat dev repo. i kept it seperate because lots of data and i need a place to be messy (proj docs, python).
privat because of corpus data, maintainer overhead, licensing concerns etc.

zig 0.17.1

License: BSD Zero Clause License (0BSD) or MIT.
Ported portions licenses; see THIRD_PARTY_LICENSES. (MIT compatible)

NOTE:
I prefer to interact with humans.
I am using LLM tools in my coding practice.

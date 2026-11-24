# Third-party notices

## NatsumeAi — CMP-90HX-Compute-PCIE2.0-unlock (MIT)

`cmp90hx-gen2-consume.sh` and `cmp90hx-gen2-hammer.sh` in this repository
are based on the scripts of the same names in
[NatsumeAi/CMP-90HX-Compute-PCIE2.0-unlock](https://github.com/NatsumeAi/CMP-90HX-Compute-PCIE2.0-unlock).
That repository's LICENSE states that its scripts and documentation are
provided under the MIT License, and that its kernel-module diffs follow
the same Dual MIT / GPL-2.0 license as the NVIDIA Open GPU kernel
modules 610.43.03 they are based on. (The `0017-booter-fixup.patch` in
this repository is a kernel-module diff in that same family.)

Local modifications to the two scripts, both dated 2026-11-24: a
`CMP90_MAX_CYCLES` knob in consume, and the v3 `CMP90_CYCLE_SET` /
`CMP90_REQUIRE_GATE` gate handling in consume (see README §10). They are
otherwise the upstream scripts as installed on this host.

Per the upstream CREDITS.md, the deeper lineage of those scripts is:
the 34-entry PCIe privilege-mask table from jdowning100 / rejoin16;
the Retrain-Link hammer shape from studebaker8/cmp170hx-gen2; the
compute unlock (stockflow / rejoin15) from pearlfortune/cmpunlocker;
the VBIOS .07-specific wiring is NatsumeAi's.

The MIT License text, as published in that repository's LICENSE:

> Copyright (c) 2026 CMP 90HX VBIOS .07 Gen2 contributors
>
> Permission is hereby granted, free of charge, to any person obtaining
> a copy of this software and associated documentation files (the
> "Software"), to deal in the Software without restriction, including
> without limitation the rights to use, copy, modify, merge, publish,
> distribute, sublicense, and/or sell copies of the Software, and to
> permit persons to whom the Software is furnished to do so, subject
> to the following conditions:
>
> The above copyright notice and this permission notice shall be
> included in all copies or substantial portions of the Software.
>
> THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND,
> EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF
> MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND
> NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS
> BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN
> ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN
> CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
> SOFTWARE.

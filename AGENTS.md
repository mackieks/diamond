# For coding agents

Before changing any HDL in this repository, read
[gateware/CODESTYLE.md](gateware/CODESTYLE.md) and follow it. It covers
comments, naming, module structure, clock domains, state machines, the
SystemVerilog subset the tools accept, and the files that follow other rules
(the GCVideo-derived decoder, the generated OSD content).

Two branches:

- `main` is what people synthesize and flash: the Gowin project and its
  sources, nothing else. Don't add test benches, tools or diagnostic builds
  here.
- `testing` is where the design is developed and checked: the same sources
  with their simulation and diagnostic hooks, the benches, the tools, the
  fonts and the generator of `gateware/src/osd/gen/`. Make and check a change
  there, then carry it over to `main`; the two must build the same bitstream.

Files under `gateware/src/osd/gen/` are generated. Change the generator on
`testing`, not the output.

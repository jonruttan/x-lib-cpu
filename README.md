# x-lib-cpu

Processors for [x-lang](https://github.com/jonruttan/x-lang), written in x:
the Intel 8080 and the Zilog Z80. Each is one function over a
scratch of words, written once as a word form: evaluated it is the pure-x
processor, and compiled by x's JIT it runs a machine many times faster than
the chip did.

x-lib-cpu holds the bundle `cpu`. It is a library: it has modules and no
entry, so there is nothing to start with `x -l`. A machine imports the
processor it is built on.

```x
(import cpu/i8080)
(def ram (first (Bytes zeros 65536)))
(def cpu (I8080 make))
(I8080 map! cpu 0 4 ram 0 ram 0)
(I8080 run! cpu 2000000)
```

## Modules

| Module | Class | |
|---|---|---|
| `cpu/i8080` | `I8080` | The Intel 8080: every opcode, the twelve the manual leaves out among them, with Intel's states and the 8080's own flags |
| `cpu/z80` | `Z80` | The Zilog Z80: the documented instructions with their states and flags, the CB, ED, DD and FD prefixes, the index registers and their halves, the alternate set, and interrupt modes 0 to 2 with the non-maskable interrupt |

## A processor

`(I8080 make)` is a processor with no memory. `(I8080 map! cpu PAGE COUNT
READ READ-AT WRITE WRITE-AT)` gives it some: the address space is four
pages of 16K, and each reads one buffer and writes another, so a page is
RAM, ROM over RAM that takes the writes, or ROM alone.

`(I8080 run! cpu UNTIL)` runs until the clock, in states, reaches UNTIL. It
answers `limit` then, or `in` or `out` when an instruction asked for a
port: the port is `(I8080 get cpu 'port)`, an OUT's byte is
`(I8080 get cpu 'value)`, and an IN's answer goes in `a`.

`(I8080 interrupt! cpu N)` asks for RST N, taken once interrupts are
enabled. `(I8080 watch! cpu)` stops the next run where interrupts are first
enabled, for a device that waits until the processor is listening.

`(I8080 jit!)` builds the compiled processor and adopts it if it leaves the
registers, clock and memory the pure one leaves over a check run.

The Z80 answers the same messages, with its own registers
(`ix iy i r af2 bc2 ...`). Its interrupt line is a level,
`(Z80 interrupt! cpu ON)`, which the machine lets go when its device is
answered; `(Z80 nmi! cpu)` is the other line. An IN that stops a run waits
for `(Z80 input! cpu BYTE)`, which puts the byte where the instruction
wanted it and sets the flags `IN r,(C)` sets.

Bits 3 and 5 of the Z80's flag byte are as the chip has them, those of
BIT, the block moves and the block compares among them; BIT on memory
shows MEMPTR, the chip's hidden address register, which is kept for it
and can be read as `(Z80 get cpu 'memptr)`. Not modelled are bits 3 and 5
after SCF and CCF that follow a flag change, the undocumented ED opcodes,
and the DD CB forms that also copy to a register.

## A machine's ports in the processor

A machine that reads a port thousands of times a second does not want a
run to stop each time. `(I8080 engine NAME WORDS IN OUT)` makes a processor
whose IN and OUT are word forms the machine gives, with words of its own
in the same scratch after the processor's `(I8080 words)`. An expression
that sets the status word stops the run as before, so only the hot ports
need writing this way. The Altaid 8800's panel scan and serial line are
done so in [x-altaid](https://github.com/jonruttan/x-altaid), and the Z80
Membership Card's one port in [x-z80mc](https://github.com/jonruttan/x-z80mc).

## How it is checked

- `make check` runs the specs in `tests/specs`: states, flags, the
  undocumented opcodes, interrupts and the mappings, each on the pure
  processor, and the compiled one against it.
- `examples/cpm.x` runs a CP/M program with a console, which is enough for
  the instruction exercisers:

      x -q -f examples/cpm.x -- 8080EXER.COM

  The 8080 gives a real 8080's checksum on all 25 groups of 8080EXER (Ian
  Bartholomew's port of Frank Cringle's ZEXLAX) in 23,803,455,491 states,
  about a minute compiled. The exerciser is GPL and is not kept here.
- The Z80 has been compared with z88dk's `ticks`, a register at a time
  after every instruction, over streams of instructions drawn at random
  (some 17,000 of them, prefixed and block instructions among them): the
  registers and the documented flags agree throughout. `ticks` differs in
  two places, both its own: it leaves `LD IXH,IXL` undone and counts
  `ADC A,H` as 7 states.
- The Z80 passes all 67 groups of ZEXDOC, Frank Cringle's exerciser of
  the documented instructions and flags, and all 67 of ZEXALL, which
  checks bits 3 and 5 too: 46,734,980,009 states each, under four minutes
  compiled (`x -q -f examples/cpm.x -- -z zexall.com`). Starting it is
  heavy: building the Z80 from source and compiling it went past 3.1 GB
  of memory footprint before the exerciser ran, so run one at a time. Both are GPL and
  are not kept here; they are in
  [agn453/ZEXALL](https://github.com/agn453/ZEXALL).

## Using it

Installed under x's `bundles/` directory, an import of a `cpu/` module
finds it with nothing declared:

```sh
make install
```

A bundle that depends on it says so in its `bundle.xon`:

```x
(requires-bundle "cpu")
```

## Licence

MIT No Attribution (MIT-0). See [LICENSE](LICENSE).

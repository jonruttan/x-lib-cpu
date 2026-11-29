; # x-lib-cpu -- processors on x-lang
;
; ## tests/harness.x -- what the spec harness adds to the dialect
;
; @author [Jon Ruttan](jonruttan@gmail.com)
; @copyright 2026 Jon Ruttan
; @license MIT No Attribution (MIT-0)
;
; The bundle kit's generator writes tests/lib/harness.gen.x: the dialect
; bundle.xon declares, the bundle's lib/ on the import path, then this
; file.  Each spec imports the modules it tests.

(import x/codec/bytes)
(import x/core/doors int& int+ mem-copy ptr-ref ptr-set! str->ptr str-make)

; A processor of CLASS with 64K of memory mapped for reading and writing,
; the bytes of the hex string CODE at address AT, and the program counter
; there: (CPU MEMORY).
(def %spec-cpu
  (fn (_ class at code)
    (def mem (first (Bytes zeros 65536)))
    (def r (Bytes of-hex code))
    ((fn (self i)
       (when (< i (List ref 2 r))
         (do (ptr-set! (str->ptr mem) (int+ at i) (ptr-ref (str->ptr (first r)) i 1) 1)
             (self (+ i 1)))))
     0)
    (def cpu (class make))
    (class map! cpu 0 4 mem 0 mem 0)
    (class set! cpu (lit pc) at)
    (list cpu mem)))

; The byte of MEMORY at ADDRESS.
(def %spec-byte (fn (_ mem at) (ptr-ref (str->ptr mem) at 1)))

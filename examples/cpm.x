; cpm.x -- A CP/M program run on a bare processor with a console
;
; Usage:
;   x -q -f examples/cpm.x -- PROGRAM.COM
;   x -q -f examples/cpm.x -- -z PROGRAM.COM
;
; -z runs it on the Z80, as ZEXDOC and ZEXALL want; the 8080 otherwise.
;
; The program is loaded at 0100h with 64K of RAM, and BDOS is two calls:
; function 2 prints the character in E, function 9 the string at DE up to
; its "$".  A jump to 0000h ends the run.  That is what the instruction
; exercisers need (8080PRE, 8080EXER, ZEXDOC and their kin), and what this is for:
; it prints what the program prints, then the states it took.
;
; It is heavy to start.  Run from source, as here, building the Z80 took
; 1.8 GB of memory footprint before the program ran, and compiling it with
; jit! went past 3.1 GB (2026-11-29, measured under a guard); the 8080 has
; not been measured.  Run one at a time, with nothing else heavy beside it.
;
; The address at 0006h is F000h, the top of the program's memory as CP/M
; gives it, and BDOS there is OUT 1 and RET; 0000h is OUT 0.

(import cpu/i8080)
(import cpu/z80)
(import x/sys/file)
(import x/codec/bytes)
(import x/sys/gc)
(import x/core/doors int& int+ int->char int->ptr mem-copy ptr->int ptr-ref ptr-set! str->ptr str-make)

(def args (rest (Sys args (lit program))))
(def z80 (if (null? args) #f (str=? (first args) "-z")))
(def Cpu (if z80 Z80 I8080))
(def path
  ((fn (_ args) (if (null? args) (Err raise (lit value) "cpm: no program named" ()) (first args)))
   (if z80 (rest args) args)))

(def mem (first (Bytes zeros 65536)))
(def memp (str->ptr mem))
(def byte (fn (_ at) (int& (ptr-ref memp at 1) 255)))
(def put (fn (self at bytes) (unless (null? bytes) (do (ptr-set! memp at (first bytes) 1) (self (int+ at 1) (rest bytes))))))

(def size (Assoc get (lit size) (File stat path)))
(def fd (File open path (lit rdonly)))
(def image (str-make size))
(File read fd image size)
(File close fd)
(mem-copy (int->ptr (int+ (ptr->int memp) 256)) (str->ptr image) size)

(put 0 (list 211 0))                  ; OUT 0
(put 5 (list 195 0 240))              ; JMP F000h
(put 61440 (list 211 1 201))          ; OUT 1 ; RET

(def cpu (Cpu make))
(Cpu map! cpu 0 4 mem 0 mem 0)
(Cpu set! cpu (lit pc) 256)
(unless (Cpu jit!) (display "cpm: no compiled processor here; this will be slow\n"))

(def bdos
  (fn (_)
    (def f (Cpu get cpu (lit c)))
    (match
      ((= f 2) (display (int->char (Cpu get cpu (lit e)))))
      ((= f 9)
        ((fn (self at)
           (unless (= (byte at) 36)
             (do (display (int->char (byte at))) (self (int& (int+ at 1) 65535)))))
         (Cpu get cpu (lit de))))
      (#t ()))))

; The run goes a slice of 4M states at a time, so the loop comes round
; even while the program makes no call, and collects every 16th time: x
; collects only when asked.
((fn (self n)
   (when (= (int& n 15) 0) (Heap collect))
   (def why (Cpu run! cpu (int+ (Cpu get cpu (lit tick)) 4194304)))
   (match
     ((eq? why (lit limit)) (self (int+ n 1)))
     ((eq? why (lit out))
       (unless (= (Cpu get cpu (lit port)) 0) (do (bdos) (self (int+ n 1)))))
     ((eq? why (lit in)) (do (if z80 (Z80 input! cpu 0) (I8080 set! cpu (lit a) 0)) (self (int+ n 1))))
     (#t ())))
 0)

(newline)
(display (Cpu get cpu (lit tick)))
(display " states")
(newline)

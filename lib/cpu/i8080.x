; i8080.x -- I8080: the Intel 8080, every opcode and its exact states.
;
; The processor is one function over a scratch of words: the registers, the
; clock, and the addresses memory is read and written through.  A call runs
; instructions until the clock reaches the limit it was given or an
; instruction asks for a port, and each instruction ends in a self-call in
; tail position, so a run is one call however long it is.
;
; The function is written once below, as a word form (x/tool/word-form).
; Evaluated with its operators bound to the int doors it is the pure-x
; processor, the reference; compiled by x/tool/word-form-jit it is the one
; that runs a machine at speed, adopted only after the two leave the same
; registers, clock and memory from the same start.
;
; Memory is four pages of 16K.  Each has an address it is read through and
; one it is written through, so a page can be RAM, ROM with RAM under it
; that takes the writes, or ROM whose writes go nowhere.  The form reads
; three bytes at the program counter before it decodes, whatever the
; instruction's length: a read has no effect in the machines this is for.
;
; The flags are the 8080's own, which are not the 8085's or the Z80's:
;
; - a subtraction is A + ~X + 1, and the auxiliary carry is that sum's carry
;   out of bit 3: set when the low digit does not borrow;
; - ANA and ANI set the auxiliary carry to bit 3 of either operand;
; - the flag byte reads S Z 0 AC 0 P 1 CY, bit 1 always set.
;
; The twelve opcodes Intel left out of the manual are the copies they are
; on the chip: 08 10 18 20 28 30 38 are NOP, CB is JMP, D9 is RET, and DD
; ED FD are CALL.
;
; A machine's hot ports can be part of the function.  (I8080 engine ...)
; makes a processor whose IN and OUT are expressions the machine gives, over
; words of its own past the processor's in the same scratch; an expression
; that stops the run hands the port to the machine's own code as before.
; The plain processor is the engine whose every port stops the run.
;
; EI enables interrupts after the instruction that follows it, and a DI
; there leaves them disabled.  An interrupt asked for with interrupt! is
; taken between instructions once interrupts are enabled, as the RST it
; names, in 11 states, and wakes a halted processor.  A halted processor
; passes 4 states at a time.
(module cpu/i8080)

(import x/tool/compiled)
(import x/tool/word-form word-form-pure)
(import x/type/vector)
(import x/codec/bytes)

(import x/core/doors int& int* int+ int- int/ int< int<< int= int>> ptr->int ptr-ref ptr-ref-word ptr-set! ptr-set-word! str->ptr str-make)

(def %fail (fn (_ what) (Err raise (lit value) (Str8 append "I8080: " what) ())))

; --- The scratch, in words --------------------------------------------------
;
; The registers B C D E H L and A sit at the numbers the opcodes give them,
; so a register field indexes the scratch; 6, the field's code for memory at
; HL, is unused.

(def %B 0) (def %C 1) (def %D 2) (def %E 3) (def %H 4) (def %L 5) (def %A 7)
(def %F 8)          ; the flag byte
(def %PC 9)
(def %SP 10)
(def %INTE 11)      ; 1 while interrupts are enabled
(def %EIP 12)       ; 1 from an EI until the instruction after it has run
(def %HALT 13)      ; 1 after HLT, until an interrupt
(def %TICK 14)      ; states since reset
(def %LIMIT 15)     ; the clock a run stops at
(def %ST 16)        ; why a run stopped: 0 the limit, 1 IN, 2 OUT, 3 up a machine's
(def %PORT 17)      ; the port of that IN or OUT
(def %VAL 18)       ; the byte of that OUT
(def %IRQ 19)       ; 1 while an interrupt is asked for
(def %IVEC 20)      ; where it vectors
(def %OP 21)        ; the opcode, and the two bytes after it
(def %T1 22)
(def %T2 23)
(def %T3 24)        ; an operand read once
(def %EIW 25)       ; EIP as it was when the instruction began
(def %R0 26)        ; results wider than a byte
(def %R1 27)
(def %XC 28)        ; states a taken conditional adds
(def %WATCH 29)     ; 1 to stop the run when interrupts are next enabled
(def %RD 32)        ; four pages' read addresses, each less its page's start
(def %WR 36)        ; and their write addresses
(def %TBL 40)       ; the tables' address
(def %words 48)

; --- The tables: 256 bytes each ----------------------------------------------
;
; At 0, the flag byte a result leaves before carry and auxiliary carry are
; added: sign, zero, parity and the bit that is always set.  At 256, each
; opcode's length.  At 512, its states, a conditional's when not taken.

(def %ones (fn (self v n) (if (int= v 0) n (self (int>> v 1) (int+ n (int& v 1))))))
(def %szp-of
  (fn (_ v)
    (int+ (int+ 2 (if (int= v 0) 64 0))
          (int+ (int& v 128) (if (int= (int& (%ones v 0) 1) 0) 4 0)))))

(def %len-of
  (fn (_ op)
    (def hi (int>> op 6))
    (def y (int& (int>> op 3) 7))
    (def z (int& op 7))
    (match
      ((int= hi 0)
        (match ((int= z 1) (if (int= (int& y 1) 0) 3 1))
               ((int= z 2) (if (int< 3 y) 3 1))
               ((int= z 6) 2)
               (#t 1)))
      ((int< hi 3) 1)
      (#t
        (match ((int= z 2) 3)
               ((int= z 4) 3)
               ((int= z 6) 2)
               ((int= z 3) (match ((int< y 2) 3) ((int< y 4) 2) (#t 1)))
               ((int= z 5) (if (int= (int& y 1) 0) 1 3))
               (#t 1))))))

(def %states-of
  (fn (_ op)
    (def hi (int>> op 6))
    (def y (int& (int>> op 3) 7))
    (def z (int& op 7))
    (match
      ((int= hi 0)
        (match ((int= z 0) 4)
               ((int= z 1) 10)
               ((int= z 2) (match ((int< y 4) 7) ((int< y 6) 16) (#t 13)))
               ((int= z 3) 5)
               ((int= z 4) (if (int= y 6) 10 5))
               ((int= z 5) (if (int= y 6) 10 5))
               ((int= z 6) (if (int= y 6) 10 7))
               (#t 4)))
      ((int= hi 1) (match ((int= y 6) 7) ((int= z 6) 7) (#t 5)))
      ((int= hi 2) (if (int= z 6) 7 4))
      (#t
        (match ((int= z 0) 5)
               ((int= z 1) (match ((int= (int& y 1) 0) 10) ((int< y 4) 10) (#t 5)))
               ((int= z 2) 10)
               ((int= z 3) (match ((int< y 4) 10) ((int= y 4) 18) (#t 4)))
               ((int= z 4) 11)
               ((int= z 5) (if (int= (int& y 1) 0) 11 17))
               ((int= z 6) 7)
               (#t 11))))))

; The tables are made for each processor, not once when this module loads:
; a string kept from a load into a state image is kept only as far as its
; first zero byte.  These hold none, but the rule is the Z80's too, whose
; tables do.
(def %tables-make
  (fn (_)
    (def t (first (Bytes zeros 768)))
    ((fn (self i)
       (when (int< i 256)
         (do (ptr-set! (str->ptr t) i (%szp-of i) 1)
             (ptr-set! (str->ptr t) (int+ 256 i) (%len-of i) 1)
             (ptr-set! (str->ptr t) (int+ 512 i) (%states-of i) 1)
             (self (int+ i 1)))))
     0)
    t))

; --- The form's pieces --------------------------------------------------------
;
; The form keeps to what both of its readers take: + - * < = >> << & on
; integers, if and do, and the %mem- loads and stores.  There is no or and no
; exclusive or, so bits that cannot overlap are added, and a carry out of a
; digit is read from the sum of the digits.  A condition is always a
; comparison: a bare number is true in pure x whatever it is.
;
; An expression may be written into the form more than once, so none of
; them stores.

(def %m (fn (_ k) `(%mem-ref a ,k)))
(def %s (fn (_ k v) `(%mem-set! a ,k ,v)))
(def %r (fn (_ e) `(%mem-ref-at a ,e)))
(def %rs (fn (_ e v) `(%mem-set-at! a ,e ,v)))
(def %w16 (fn (_ e) `(& ,e 65535)))
(def %rd (fn (_ addr) `(%mem-byte-ref-at (%mem-ref-at a (+ ,%RD (>> ,addr 14))) ,addr)))
(def %wr (fn (_ addr v) `(%mem-byte-set-at! (%mem-ref-at a (+ ,%WR (>> ,addr 14))) ,addr ,v)))
(def %tbl (fn (_ off e) `(%mem-byte-ref-at ,(%m %TBL) (+ ,off ,e))))
(def %szp (fn (_ e) `(%mem-byte-ref-at ,(%m %TBL) ,e)))
(def %pair (fn (_ hi lo) `(+ (<< ,(%m hi) 8) ,(%m lo))))
(def %bc (%pair %B %C))
(def %de (%pair %D %E))
(def %hl (%pair %H %L))
(def %imm16 `(+ (<< ,(%m %T2) 8) ,(%m %T1)))
(def %cy `(& ,(%m %F) 1))
(def %low (fn (_ e) `(& ,e 255)))

; The pair HI LO set from the low 16 bits of E.
(def %pair-set
  (fn (_ hi lo e)
    `(do ,(%s %R0 e) ,(%s hi `(& (>> ,(%m %R0) 8) 255)) ,(%s lo (%low (%m %R0))))))

; A register pair by its two-bit code: BC, DE, HL, SP.
(def %rp
  (fn (_ rp) (match ((int= rp 0) %bc) ((int= rp 1) %de) ((int= rp 2) %hl) (#t (%m %SP)))))
(def %rp-set
  (fn (_ rp e)
    (match ((int= rp 0) (%pair-set %B %C e))
           ((int= rp 1) (%pair-set %D %E e))
           ((int= rp 2) (%pair-set %H %L e))
           (#t (%s %SP (%w16 e))))))

; E pushed, high byte first.
(def %push
  (fn (_ e)
    `(do ,(%s %R1 e)
         ,(%wr (%w16 `(- ,(%m %SP) 1)) `(>> ,(%m %R1) 8))
         ,(%wr (%w16 `(- ,(%m %SP) 2)) (%low (%m %R1)))
         ,(%s %SP (%w16 `(- ,(%m %SP) 2))))))
; Two bytes popped into R1.
(def %pop
  `(do ,(%s %R1 `(+ ,(%rd (%m %SP)) (<< ,(%rd (%w16 `(+ ,(%m %SP) 1))) 8)))
       ,(%s %SP (%w16 `(+ ,(%m %SP) 2)))))

; A + X + CI: the carry is the sum's ninth bit, the auxiliary carry the low
; digits' fifth.
(def %add
  (fn (_ x ci)
    `(do ,(%s %R0 `(+ (+ ,(%m %A) ,x) ,ci))
         ,(%s %F `(+ (+ ,(%szp (%low (%m %R0))) (>> ,(%m %R0) 8))
                     (& (+ (+ (& ,(%m %A) 15) (& ,x 15)) ,ci) 16)))
         ,(%s %A (%low (%m %R0))))))
; A - X - BI as A + (255 - X) + (1 - BI): the carry flag is the borrow, the
; sum's ninth bit turned over.  KEEP leaves A as it was, for a compare.
(def %sub
  (fn (_ x bi keep)
    `(do ,(%s %R0 `(+ (+ ,(%m %A) (- 255 ,x)) (- 1 ,bi)))
         ,(%s %F `(+ (+ ,(%szp (%low (%m %R0))) (- 1 (>> ,(%m %R0) 8)))
                     (& (+ (+ (& ,(%m %A) 15) (- 15 (& ,x 15))) (- 1 ,bi)) 16)))
         ,(if keep 0 (%s %A (%low (%m %R0)))))))
; The eight operations of the accumulator group, by their three-bit code.
(def %alu
  (fn (_ n x)
    (match
      ((int= n 0) (%add x 0))
      ((int= n 1) (%add x %cy))
      ((int= n 2) (%sub x 0 #f))
      ((int= n 3) (%sub x %cy #f))
      ((int= n 4)
        `(do ,(%s %R0 `(& ,(%m %A) ,x))
             ,(%s %F `(+ ,(%szp (%m %R0)) (if (= (+ (& ,(%m %A) 8) (& ,x 8)) 0) 0 16)))
             ,(%s %A (%m %R0))))
      ((int= n 5)
        `(do ,(%s %A `(- (+ ,(%m %A) ,x) (* 2 (& ,(%m %A) ,x)))) ,(%s %F (%szp (%m %A)))))
      ((int= n 6)
        `(do ,(%s %A `(- (+ ,(%m %A) ,x) (& ,(%m %A) ,x))) ,(%s %F (%szp (%m %A)))))
      (#t (%sub x 0 #t)))))

; T3 one more or one less, left in R0 with a ninth bit to drop; the carry
; flag is kept.
(def %inr
  `(do ,(%s %R0 `(+ ,(%m %T3) 1))
       ,(%s %F `(+ (+ ,%cy ,(%szp (%low (%m %R0)))) (& (+ (& ,(%m %T3) 15) 1) 16)))))
(def %dcr
  `(do ,(%s %R0 `(+ ,(%m %T3) 255))
       ,(%s %F `(+ (+ ,%cy ,(%szp (%low (%m %R0)))) (& (+ (& ,(%m %T3) 15) 15) 16)))))

; A condition by its three-bit code: NZ Z NC C PO PE P M.
(def %cond
  (fn (_ cc)
    (def bit (match ((int< cc 2) 64) ((int< cc 4) 1) ((int< cc 6) 4) (#t 128)))
    (if (int= (int& cc 1) 0) `(= (& ,(%m %F) ,bit) 0) `(< 0 (& ,(%m %F) ,bit)))))

; A register by a code known when the form is made; 6 is memory at HL.
(def %reg (fn (_ r) (if (int= r 6) (%rd %hl) (%m r))))
(def %reg-set (fn (_ r e) (if (int= r 6) (%wr %hl e) (%s r e))))

; One opcode of the first or the last quarter.  The program counter is
; already past the instruction.
(def %leaf
  (fn (_ in out op)
    (def hi (int>> op 6))
    (def y (int& (int>> op 3) 7))
    (def z (int& op 7))
    (def rp (int>> y 1))
    (def even (int= (int& y 1) 0))
    (match
      ((int= hi 0)
        (match
          ((int= z 0) 0)                                    ; NOP and its copies
          ((int= z 1)
            (if even
              (%rp-set rp %imm16)                           ; LXI
              `(do ,(%s %R1 `(+ ,%hl ,(%rp rp)))            ; DAD
                   ,(%s %F `(+ (& ,(%m %F) 254) (>> ,(%m %R1) 16)))
                   ,(%s %H `(& (>> ,(%m %R1) 8) 255))
                   ,(%s %L (%low (%m %R1))))))
          ((int= z 2)
            (match
              ((int= y 0) (%wr %bc (%m %A)))                ; STAX B
              ((int= y 1) (%s %A (%rd %bc)))                ; LDAX B
              ((int= y 2) (%wr %de (%m %A)))                ; STAX D
              ((int= y 3) (%s %A (%rd %de)))                ; LDAX D
              ((int= y 4) `(do ,(%wr %imm16 (%m %L)) ,(%wr (%w16 `(+ ,%imm16 1)) (%m %H))))   ; SHLD
              ((int= y 5) `(do ,(%s %L (%rd %imm16)) ,(%s %H (%rd (%w16 `(+ ,%imm16 1))))))   ; LHLD
              ((int= y 6) (%wr %imm16 (%m %A)))             ; STA
              (#t (%s %A (%rd %imm16)))))                   ; LDA
          ((int= z 3) (%rp-set rp `(+ ,(%rp rp) ,(if even 1 65535))))                         ; INX DCX
          ((int= z 4) `(do ,(%s %T3 (%reg y)) ,%inr ,(%reg-set y (%low (%m %R0)))))
          ((int= z 5) `(do ,(%s %T3 (%reg y)) ,%dcr ,(%reg-set y (%low (%m %R0)))))
          ((int= z 6) (%reg-set y (%m %T1)))                ; MVI
          (#t
            (match
              ((int= y 0)                                   ; RLC
                `(do ,(%s %R0 `(>> ,(%m %A) 7))
                     ,(%s %A `(+ (& (<< ,(%m %A) 1) 255) ,(%m %R0)))
                     ,(%s %F `(+ (& ,(%m %F) 254) ,(%m %R0)))))
              ((int= y 1)                                   ; RRC
                `(do ,(%s %R0 `(& ,(%m %A) 1))
                     ,(%s %A `(+ (>> ,(%m %A) 1) (<< ,(%m %R0) 7)))
                     ,(%s %F `(+ (& ,(%m %F) 254) ,(%m %R0)))))
              ((int= y 2)                                   ; RAL
                `(do ,(%s %R0 `(+ (<< ,(%m %A) 1) ,%cy))
                     ,(%s %F `(+ (& ,(%m %F) 254) (>> ,(%m %R0) 8)))
                     ,(%s %A (%low (%m %R0)))))
              ((int= y 3)                                   ; RAR
                `(do ,(%s %R0 `(+ ,(%m %A) (<< ,%cy 8)))
                     ,(%s %F `(+ (& ,(%m %F) 254) (& ,(%m %R0) 1)))
                     ,(%s %A `(>> ,(%m %R0) 1))))
              ((int= y 4)                                   ; DAA
                `(do ,(%s %R1 `(+ (if (< 0 (& ,(%m %F) 16)) 6 (if (< 9 (& ,(%m %A) 15)) 6 0))
                                  (if (< 0 ,%cy) 96 (if (< 153 ,(%m %A)) 96 0))))
                     ,(%s %R0 `(+ ,(%m %A) ,(%m %R1)))
                     ,(%s %F `(+ (+ ,(%szp (%low (%m %R0))) (if (< ,(%m %R1) 96) 0 1))
                                 (& (+ (& ,(%m %A) 15) (& ,(%m %R1) 15)) 16)))
                     ,(%s %A (%low (%m %R0)))))
              ((int= y 5) (%s %A `(- 255 ,(%m %A))))        ; CMA
              ((int= y 6) (%s %F `(+ (& ,(%m %F) 254) 1)))  ; STC
              (#t (%s %F `(- (+ ,(%m %F) 1) (* 2 ,%cy))))))))                                 ; CMC
      (#t
        (match
          ((int= z 0) `(if ,(%cond y) (do ,%pop ,(%s %PC (%m %R1)) ,(%s %XC 6)) 0))           ; Rcc
          ((int= z 1)
            (match
              ((if even (int= rp 3) #f)                     ; POP PSW
                `(do ,%pop ,(%s %A `(>> ,(%m %R1) 8)) ,(%s %F `(+ (& ,(%m %R1) 213) 2))))
              (even `(do ,%pop ,(%rp-set rp (%m %R1))))     ; POP
              ((int< rp 2) `(do ,%pop ,(%s %PC (%m %R1))))  ; RET and its copy
              ((int= rp 2) (%s %PC %hl))                    ; PCHL
              (#t (%s %SP %hl))))                           ; SPHL
          ((int= z 2) `(if ,(%cond y) ,(%s %PC %imm16) 0))  ; Jcc
          ((int= z 3)
            (match
              ((int< y 2) (%s %PC %imm16))                  ; JMP and its copy
              ((int= y 2) out)                              ; OUT
              ((int= y 3) in)                               ; IN
              ((int= y 4)                                   ; XTHL
                `(do ,(%s %R0 %hl)
                     ,(%s %L (%rd (%m %SP)))
                     ,(%s %H (%rd (%w16 `(+ ,(%m %SP) 1))))
                     ,(%wr (%m %SP) (%low (%m %R0)))
                     ,(%wr (%w16 `(+ ,(%m %SP) 1)) `(>> ,(%m %R0) 8))))
              ((int= y 5)                                   ; XCHG
                `(do ,(%s %R0 (%m %H)) ,(%s %H (%m %D)) ,(%s %D (%m %R0))
                     ,(%s %R0 (%m %L)) ,(%s %L (%m %E)) ,(%s %E (%m %R0))))
              ((int= y 6) `(do ,(%s %INTE 0) ,(%s %EIP 0) ,(%s %EIW 0)))                      ; DI
              (#t (%s %EIP 1))))                            ; EI
          ((int= z 4) `(if ,(%cond y) (do ,(%push (%m %PC)) ,(%s %PC %imm16) ,(%s %XC 6)) 0)) ; Ccc
          ((int= z 5)
            (if even
              (%push (if (int= rp 3) `(+ (<< ,(%m %A) 8) ,(%m %F)) (%rp rp)))                 ; PUSH
              `(do ,(%push (%m %PC)) ,(%s %PC %imm16))))    ; CALL and its copies
          ((int= z 6) (%alu y (%m %T1)))                    ; the accumulator group, immediate
          (#t `(do ,(%push (%m %PC)) ,(%s %PC (int* y 8)))))))))                              ; RST

; A halving search for KEY among LO to HI, each leaf what LEAF makes of its
; number.
(def %tree
  (fn (self key leaf lo hi)
    (if (int= lo hi) (leaf lo)
      ((fn (_ mid) `(if (< ,key ,mid) ,(self key leaf lo (int- mid 1)) ,(self key leaf mid hi)))
       (int/ (int+ (int+ lo hi) 1) 2)))))

; The second quarter is MOV, its register fields read from the opcode, with
; HLT where MOV M,M would be.  The third is the accumulator group, its
; operand read once into T3.
(def %src `(& ,(%m %OP) 7))
(def %dst `(& (>> ,(%m %OP) 3) 7))
(def %mov
  `(if (= ,(%m %OP) 118) ,(%s %HALT 1)
     (if (= ,%src 6) ,(%rs %dst (%rd %hl))
       (if (= ,%dst 6) ,(%wr %hl (%r %src))
         ,(%rs %dst (%r %src))))))
(def %group
  `(do ,(%s %T3 `(if (= ,%src 6) ,(%rd %hl) ,(%r %src)))
       ,(%tree %dst (fn (_ n) (%alu n (%m %T3))) 0 7)))

; An EI that was waiting when the instruction began takes effect.
(def %ei `(if (= ,(%m %EIW) 1) (do ,(%s %INTE 1) ,(%s %EIP 0)) 0))

; What IN and OUT do when the machine gives nothing: stop the run with the
; port, and for OUT the byte.
(def %in-stop `(do ,(%s %ST 1) ,(%s %PORT (%m %T1))))
(def %out-stop `(do ,(%s %ST 2) ,(%s %PORT (%m %T1)) ,(%s %VAL (%m %A))))

; The processor whose IN is the expression IN and whose OUT is OUT.
;
; Between instructions, in this order: an interrupt that is asked for is
; taken if interrupts are enabled, whatever the clock; the run ends if the
; clock has reached the limit; a watch stops the run if interrupts are
; enabled.  So a run that ends at the limit has taken the interrupt its
; last instruction left due, and whatever is done at the limit is done on
; the clock after it.
(def %form-of
  (fn (_ in out)
    (def leaf (fn (_ op) (%leaf in out op)))
    `(fn (self a)
       (if (< 1 (+ ,(%m %IRQ) ,(%m %INTE)))
         (do ,(%push (%m %PC))
             ,(%s %PC (%m %IVEC))
             ,(%s %INTE 0) ,(%s %HALT 0) ,(%s %IRQ 0)
             ,(%s %TICK `(+ ,(%m %TICK) 11))
             (self a))
         (if (< ,(%m %TICK) ,(%m %LIMIT))
           (if (< 1 (+ ,(%m %WATCH) ,(%m %INTE)))
             (do ,(%s %WATCH 0) 4)
             (if (= ,(%m %HALT) 1)
               (do ,(%s %EIW (%m %EIP))
                   ,%ei
                   ,(%s %TICK `(+ ,(%m %TICK) 4))
                   (self a))
               (do ,(%s %EIW (%m %EIP))
                   ,(%s %OP (%rd (%m %PC)))
                   ,(%s %T1 (%rd (%w16 `(+ ,(%m %PC) 1))))
                   ,(%s %T2 (%rd (%w16 `(+ ,(%m %PC) 2))))
                   ,(%s %PC (%w16 `(+ ,(%m %PC) ,(%tbl 256 (%m %OP)))))
                   ,(%s %XC 0)
                   (if (< ,(%m %OP) 64) ,(%tree (%m %OP) leaf 0 63)
                     (if (< ,(%m %OP) 128) ,%mov
                       (if (< ,(%m %OP) 192) ,%group ,(%tree (%m %OP) leaf 192 255))))
                   ,(%s %TICK `(+ (+ ,(%m %TICK) ,(%tbl 512 (%m %OP))) ,(%m %XC)))
                   ,%ei
                   (if (= ,(%m %ST) 0) (self a) ,(%m %ST)))))
           0)))))

; --- An engine: #(STEP PURE FORM WORDS ENTRY NAME) ----------------------------------
;
; STEP is the function a run calls: PURE, the form evaluated, until the
; compiled one is installed, and PURE again whenever Compiled installs it
; (before a state image is written).  WORDS is the scratch's length, the
; processor's words and then the machine's.  ENTRY is the engine's entry
; among Compiled's, made when a build is first tried.

(def %engine-make
  (fn (_ name words in out)
    (def form (%form-of in out))
    (def pure (word-form-pure form))
    (Vector of pure pure form words () name)))

(def %e-step (fn (_ e) (Vector ref 0 e)))
(def %e-pure (fn (_ e) (Vector ref 1 e)))
(def %e-form (fn (_ e) (Vector ref 2 e)))
(def %e-words (fn (_ e) (Vector ref 3 e)))
(def %e-entry (fn (_ e) (Vector ref 4 e)))
(def %e-name (fn (_ e) (Vector ref 5 e)))

(def %plain (%engine-make (lit i8080) %words %in-stop %out-stop))

; --- A processor: (SCRATCH HELD SINK ENGINE TABLES) --------------------------------
;
; SCRATCH is the words above and then the machine's.  HELD is a vector of
; what the pages are mapped to, read then write for each, kept so that the
; addresses in the scratch stay good.  SINK is 16K that takes the writes to
; a page with nothing to write to.

(def %scratch (fn (_ cpu) (first cpu)))
(def %held (fn (_ cpu) (first (rest cpu))))
(def %sink (fn (_ cpu) (first (rest (rest cpu)))))
(def %engine (fn (_ cpu) (first (rest (rest (rest cpu))))))
(def %addr (fn (_ cpu) (ptr->int (str->ptr (%scratch cpu)))))
(def %peek (fn (_ cpu i) (ptr-ref-word (str->ptr (%scratch cpu)) (int* i %word-size))))
(def %poke (fn (_ cpu i v) (ptr-set-word! (str->ptr (%scratch cpu)) (int* i %word-size) v)))

(def %names
  (list (pair (lit b) %B) (pair (lit c) %C) (pair (lit d) %D) (pair (lit e) %E)
        (pair (lit h) %H) (pair (lit l) %L) (pair (lit a) %A) (pair (lit f) %F)
        (pair (lit pc) %PC) (pair (lit sp) %SP)
        (pair (lit inte) %INTE) (pair (lit halted) %HALT) (pair (lit irq) %IRQ)
        (pair (lit watch) %WATCH)
        (pair (lit tick) %TICK) (pair (lit port) %PORT) (pair (lit value) %VAL)))
; The words a machine's expressions may also read and write.
(def %form-names
  (list (pair (lit operand) %T1) (pair (lit status) %ST) (pair (lit limit) %LIMIT)
        (pair (lit temp) %R0) (pair (lit temp2) %R1)))
(def %pairs
  (list (list (lit bc) %B %C) (list (lit de) %D %E) (list (lit hl) %H %L)))

(def %slot
  (fn (_ name)
    ((fn (_ e) (if (null? e) (%fail "no register of that name") (rest e)))
     (Assoc entry name %names))))

(def %word
  (fn (_ name)
    ((fn (_ e) (if (null? e) (%slot name) (rest e)))
     (Assoc entry name %form-names))))

(def %get
  (fn (_ cpu name)
    ((fn (_ p)
       (if (null? p) (%peek cpu (%slot name))
         (int+ (int<< (%peek cpu (first (rest p))) 8) (%peek cpu (first (rest (rest p)))))))
     (Assoc entry name %pairs))))

; A stored value is held to its register's width; the flag byte keeps the
; shape the processor gives it.
(def %set!
  (fn (_ cpu name v)
    ((fn (_ p)
       (if (null? p)
         ((fn (_ slot)
            (%poke cpu slot
              (match ((int= slot %F) (int+ (int& v 213) 2))
                     ((int< slot 8) (int& v 255))
                     ((int= slot %PC) (int& v 65535))
                     ((int= slot %SP) (int& v 65535))
                     ((int= slot %TICK) v)
                     ((int= slot %PORT) (int& v 255))
                     ((int= slot %VAL) (int& v 255))
                     (#t (if (int= v 0) 0 1)))))
          (%slot name))
         (do (%poke cpu (first (rest p)) (int& (int>> v 8) 255))
             (%poke cpu (first (rest (rest p))) (int& v 255)))))
     (Assoc entry name %pairs))))

; The processor's own words cleared; a machine's are its own to reset.
(def %reset!
  (fn (_ cpu)
    ((fn (self i) (when (int< i %RD) (do (%poke cpu i 0) (self (int+ i 1))))) 0)
    (%poke cpu %F 2)
    cpu))

(def %page-size 16384)

(def %map!
  (fn (_ cpu page count rbuf roff wbuf woff)
    (when (match ((int< page 0) #t) ((int< count 1) #t) ((int< 4 (int+ page count)) #t) (#t #f))
      (%fail "a mapping is of pages 0 to 3"))
    (def bias (int* page %page-size))
    ((fn (self i)
       (when (int< i count)
         (do (def p (int+ page i))
             (%poke cpu (int+ %RD p) (int- (int+ (ptr->int (str->ptr rbuf)) roff) bias))
             (%poke cpu (int+ %WR p)
               (if (null? wbuf)
                 (int- (ptr->int (str->ptr (%sink cpu))) (int* p %page-size))
                 (int- (int+ (ptr->int (str->ptr wbuf)) woff) bias)))
             (Vector set! (int* 2 p) rbuf (%held cpu))
             (Vector set! (int+ (int* 2 p) 1) wbuf (%held cpu))
             (self (int+ i 1)))))
     0)
    cpu))

(def %make
  (fn (_ engine)
    (def cpu (list (first (Bytes zeros (int* (%e-words engine) %word-size)))
                   (Vector make 8 ())
                   (first (Bytes zeros %page-size))
                   engine
                   (%tables-make)))
    (%poke cpu %TBL (ptr->int (str->ptr (first (rest (rest (rest (rest cpu))))))))
    ; Until a page is mapped it reads the sink, which is zeros, and writes it.
    ((fn (self p)
       (when (int< p 4)
         (do (%poke cpu (int+ %RD p) (int- (ptr->int (str->ptr (%sink cpu))) (int* p %page-size)))
             (%poke cpu (int+ %WR p) (int- (ptr->int (str->ptr (%sink cpu))) (int* p %page-size)))
             (self (int+ p 1)))))
     0)
    (%reset! cpu)))

(def %status
  (fn (_ st)
    (match ((int= st 0) (lit limit)) ((int= st 1) (lit in)) ((int= st 2) (lit out))
           ((int= st 4) (lit enabled)) (#t st))))

(def %run!
  (fn (_ cpu until)
    (%poke cpu %LIMIT until)
    (%poke cpu %ST 0)
    (%status ((%e-step (%engine cpu)) (%addr cpu)))))

; --- The compiled processor, adopted only when it agrees ------------------------
;
; Both run the same bytes from the same start: 256 bytes that are no
; program, so that every kind of instruction turns up, with the stack in
; the middle of memory, an interrupt asked for on the way and a watch set
; after it.  An IN that stops is answered with its port number.  They agree
; when the scratch, the clock in it, and all of memory are the same at the
; end.  The addresses in the scratch are each processor's own and are left
; out.

(def %check-states 1400)

(def %check-run
  (fn (_ engine step)
    (def mem (first (Bytes zeros 65536)))
    (def cpu (%make engine))
    ((fn (self i)
       (when (int< i 256)
         (do (ptr-set! (str->ptr mem) i (int& (int+ (int* i 73) (int>> (int* i i) 2)) 255) 1)
             (self (int+ i 1)))))
     0)
    (%map! cpu 0 4 mem 0 mem 0)
    (%set! cpu (lit sp) 32768)
    (%poke cpu %LIMIT %check-states)
    ((fn (self n)
       (do (%poke cpu %ST 0)
           (when (int= n 12) (do (%poke cpu %IVEC 56) (%poke cpu %IRQ 1)))
           (when (int= n 20) (%poke cpu %WATCH 1))
           ((fn (_ st)
              (when (int< 0 st)
                (do (when (int= st 1) (%poke cpu %A (%peek cpu %PORT)))
                    (self (int+ n 1)))))
            (step (%addr cpu)))))
     0)
    (list cpu mem)))

(def %same?
  (fn (self a b i n)
    (match ((int< i n) (if (int= (ptr-ref a i 1) (ptr-ref b i 1)) (self a b (int+ i 1) n) #f))
           (#t #t))))

(def %agrees?
  (fn (_ engine candidate)
    (def p (%check-run engine (%e-pure engine)))
    (def e (%check-run engine candidate))
    (def sp (str->ptr (%scratch (first p))))
    (def se (str->ptr (%scratch (first e))))
    (match
      ((not (%same? sp se 0 (int* %RD %word-size))) #f)
      ((not (%same? sp se (int* %words %word-size) (int* (%e-words engine) %word-size))) #f)
      (#t (%same? (str->ptr (first (rest p))) (str->ptr (first (rest e))) 0 65536)))))

(def %jit-try!
  (fn (_ engine)
    (when (null? (%e-entry engine))
      (Vector set! 4
        (Compiled make-on-demand (%e-name engine) (list (%e-pure engine))
          (fn (_)
            (import x/tool/word-form-jit)
            ((prim-ref (lit word-form) (lit jit-make)) (list (%e-form engine))
             (fn (_ ks) (%agrees? engine (first ks)))))
          (fn (_ ks) (Vector set! 0 (first ks) engine)))
        engine))
    ((fn (_ entry)
       (when (eq? (entry state) (lit interpreted)) (entry compile!))
       (eq? (entry state) (lit compiled)))
     (%e-entry engine))))

; 64K of memory that starts with the bytes of the hex string HEX.
(def %program
  (fn (_ hex)
    (def mem (first (Bytes zeros 65536)))
    (def r (Bytes of-hex hex))
    ((fn (self i)
       (when (int< i (first (rest (rest r))))
         (do (ptr-set! (str->ptr mem) i (ptr-ref (str->ptr (first r)) i 1) 1) (self (int+ i 1)))))
     0)
    mem))

(def-class I8080 ()
  (doc "The Intel 8080: every opcode with its exact states and flags, as one function over a scratch of words, run pure or compiled."
    (example "(do (def m (first (Bytes zeros 65536))) (def c (I8080 make)) (I8080 map! c 0 4 m 0 m 0) (I8080 run! c 4) (I8080 get c (lit pc)))" "1")
    (see make) (see map!) (see run!) (see jit!))
  (static
    (method make (self . (param engine VECTOR "The engine it runs on, from (I8080 engine ...); default the plain processor's"))
      (doc "A processor as reset leaves it, with no memory: every page reads zeros until it is mapped."
        (returns LIST "The processor")
        (example "(I8080 get (I8080 make) (lit f))" "2"))
      (%make (if (null? engine) %plain (first engine))))
    (method engine (self (param name SYMBOL "A name of its own, which its compiled version is listed under")
                         (param words INTEGER "The scratch's length in words: (I8080 words) and the machine's own after them")
                         (param in LIST|NIL "The expression an IN evaluates, or nil for one that stops the run")
                         (param out LIST|NIL "The expression an OUT evaluates, or nil for one that stops the run"))
      (doc "A processor with a machine's ports in it. Each expression is a word form over a, the scratch's address: it reads the port from the word (I8080 word (lit operand)) and the accumulator from (I8080 word (lit a)), keeps the machine's state in the words from (I8080 words) up, and may leave the word (I8080 word (lit status)) at 1 or 2 with port and value set, as an IN or OUT with no expression does, or at a number from 5 up that run! then answers."
        (returns VECTOR "The engine: give it to make, and to jit!")
        (example "(do (def e (I8080 engine (lit doubler) (I8080 words) (list (lit %mem-set!) (lit a) (I8080 word (lit a)) (list (lit *) 2 (list (lit %mem-ref) (lit a) (I8080 word (lit operand))))) ())) (def m (I8080 program \"db1576\")) (def c (I8080 make e)) (I8080 map! c 0 1 m 0 () 0) (I8080 run! c 17) (I8080 get c (lit a)))" "42"))
      (%engine-make name words (if (null? in) %in-stop in) (if (null? out) %out-stop out)))
    (method words (self)
      (doc "How many words of the scratch are the processor's: a machine's own start here."
        (returns INTEGER "The count")
        (example "(I8080 words)" "48"))
      %words)
    (method word (self (param name SYMBOL "A name get takes other than a pair's, or operand, status, limit, temp or temp2"))
      (doc "The index of a word of the scratch, for a machine's expressions: operand is the byte after the opcode, an IN's or OUT's port; status is why the run stops; temp and temp2 are free between instructions."
        (returns INTEGER "The index")
        (example "(I8080 word (lit a))" "7"))
      (%word name))
    (method peek (self (param cpu LIST "A processor") (param i INTEGER "A word's index"))
      (doc "A word of the scratch: how a machine's own code reads the state its expressions keep."
        (returns INTEGER "The word")
        (example "(I8080 peek (I8080 make) (I8080 word (lit f)))" "2"))
      (%peek cpu i))
    (method poke! (self (param cpu LIST "A processor") (param i INTEGER "A word's index") (param value INTEGER "The word"))
      (doc "Set a word of the scratch."
        (returns ANY "Unspecified")
        (example "(do (def c (I8080 make)) (I8080 poke! c (I8080 word (lit a)) 9) (I8080 get c (lit a)))" "9"))
      (%poke cpu i value))
    (method scratch (self (param cpu LIST "A processor"))
      (doc "The scratch itself, a string of words: a machine's own loop reads and writes its words through a pointer to it, which costs a hundredth of what peek and poke! do."
        (returns STRING "The scratch")
        (example "(do (import x/core/doors ptr-ref-word str->ptr) (ptr-ref-word (str->ptr (I8080 scratch (I8080 make))) (* %word-size (I8080 word (lit f)))))" "2"))
      (%scratch cpu))
    (method step (self (param cpu LIST "A processor"))
      (doc "The function a run calls, as installed now: (step ADDRESS) runs the processor whose scratch is at ADDRESS from the limit and status words as they stand, and answers the status as a number: 0 the limit, 1 IN, 2 OUT, 4 a watch, or a machine's own. For a machine's own loop; ask again after jit!, which installs another."
        (returns CALLABLE "The function")
        (example "(do (def c (I8080 make)) (I8080 poke! c (I8080 word (lit limit)) 4) ((I8080 step c) (I8080 address c)) (I8080 get c (lit tick)))" "4"))
      (%e-step (%engine cpu)))
    (method address (self (param cpu LIST "A processor"))
      (doc "The scratch's address, the a of a machine's expressions: where a word holds the address of a buffer of the machine's, this is what that address is relative to nothing but itself."
        (returns INTEGER "The address")
        (sample "(I8080 address cpu)" "an integer, good while the processor is held"))
      (%addr cpu))
    (method program (self (param hex STRING "The program's bytes, in hex"))
      (doc "64K of zeros that starts with the bytes: memory with a program at 0, to map and run. A buffer mapped must hold every page mapped from it, 16384 bytes a page, since the processor reads and writes them unchecked."
        (returns STRING "The buffer, 65536 bytes")
        (example "(do (import x/codec/bytes) (Bytes hex (list (I8080 program \"3e2a\") 0 3)))" "\"3e2a00\""))
      (%program hex))
    (method reset! (self (param cpu LIST "A processor"))
      (doc "The processor as a reset leaves it: the registers, the clock and the interrupt state cleared, the flag byte 2. The mapping and the memory are kept."
        (returns LIST "The processor")
        (example "(do (def c (I8080 make)) (I8080 set! c (lit pc) 100) (I8080 get (I8080 reset! c) (lit pc)))" "0"))
      (%reset! cpu))
    (method map! (self (param cpu LIST "A processor")
                       (param page INTEGER "The first page, 0 to 3: a page is 16384 bytes")
                       (param count INTEGER "How many pages")
                       (param read STRING "The buffer the pages read")
                       (param read-at INTEGER "Where in it the first page starts")
                       (param write STRING|NIL "The buffer the pages write, or nil for writes that go nowhere")
                       (param write-at INTEGER "Where in it the first page starts"))
      (doc "Map pages of the address space: reads come from one buffer and writes go to another, so a page is RAM when they are the same, ROM over RAM when they differ, and ROM alone when write is nil. Each buffer must hold the pages mapped from its place, 16384 bytes a page: the processor reads and writes them unchecked. The processor keeps the buffers."
        (returns LIST "The processor")
        (example "(do (def rom (I8080 program \"3e2a32000076\")) (def ram (first (Bytes zeros 16384))) (def c (I8080 make)) (I8080 map! c 0 1 rom 0 ram 0) (I8080 run! c 27) (list (I8080 get c (lit a)) (Bytes hex (list ram 0 1))))" "(42 \"2a\")"))
      (%map! cpu page count read read-at write write-at))
    (method get (self (param cpu LIST "A processor")
                      (param name SYMBOL "a b c d e h l f, bc de hl, pc sp, inte halted irq watch, tick, port or value"))
      (doc "A register, a register pair, the clock in states, or the port and value of the IN or OUT a run stopped at."
        (returns INTEGER "Its value")
        (example "(do (def c (I8080 make)) (I8080 set! c (lit hl) 4660) (list (I8080 get c (lit h)) (I8080 get c (lit l))))" "(18 52)"))
      (%get cpu name))
    (method set! (self (param cpu LIST "A processor")
                       (param name SYMBOL "As for get")
                       (param value INTEGER "The value, held to the register's width"))
      (doc "Set a register, a register pair or the clock. The flag byte keeps its fixed bits: bit 1 set, bits 3 and 5 clear."
        (returns ANY "Unspecified")
        (example "(do (def c (I8080 make)) (I8080 set! c (lit f) 255) (I8080 get c (lit f)))" "215"))
      (%set! cpu name value))
    (method interrupt! (self (param cpu LIST "A processor")
                             (param n INTEGER "The RST to take, 0 to 7"))
      (doc "Ask for an interrupt: once interrupts are enabled the processor takes RST n before its next instruction, in 11 states, with interrupts disabled again. The request waits until then."
        (returns ANY "Unspecified")
        (example "(do (def m (I8080 program \"fb0000\")) (def c (I8080 make)) (I8080 map! c 0 1 m 0 () 0) (I8080 interrupt! c 7) (I8080 run! c 9) (list (I8080 get c (lit pc)) (I8080 get c (lit tick))))" "(56 19)"))
      (do (%poke cpu %IVEC (int* (int& n 7) 8)) (%poke cpu %IRQ 1)))
    (method watch! (self (param cpu LIST "A processor"))
      (doc "Stop the next run before the first instruction that would start with interrupts enabled: run! answers enabled there, once. For a machine whose device waits for the processor to be listening."
        (returns ANY "Unspecified")
        (example "(do (def m (I8080 program \"00fb0000\")) (def c (I8080 make)) (I8080 map! c 0 1 m 0 () 0) (I8080 watch! c) (list (I8080 run! c 100) (I8080 get c (lit pc)) (I8080 run! c 20) (I8080 get c (lit pc))))" "('enabled 3 'limit 5)"))
      (%poke cpu %WATCH 1))
    (method run! (self (param cpu LIST "A processor")
                       (param until INTEGER "The clock to stop at, in states"))
      (doc "Run until the clock reaches until, or an instruction asks for a port. An instruction that starts before until runs to its end, and an interrupt it leaves due is taken before the run ends. At an IN the port is (get cpu (lit port)) and the answer goes in a; at an OUT the byte is (get cpu (lit value)). Either way the instruction is over: call run! again to carry on."
        (returns SYMBOL|INTEGER "limit, in or out; enabled after watch!; or the number a machine's expression left as the status")
        (example "(do (def m (I8080 program \"3e07d310\")) (def c (I8080 make)) (I8080 map! c 0 1 m 0 () 0) (list (I8080 run! c 100) (I8080 get c (lit port)) (I8080 get c (lit value)) (I8080 get c (lit tick))))" "('out 16 7 17)"))
      (%run! cpu until))
    (method jit! (self . (param engine VECTOR "An engine from (I8080 engine ...); default the plain processor's"))
      (doc "Build and adopt the engine's compiled processor (JIT; ARM64 and x86-64 backends) now, if it leaves the registers, clock and memory the pure-x one leaves. Idempotent. Answers #t when it is active, #f when unavailable: the pure-x processor carries on, the same but thousands of times slower."
        (returns BOOL "#t when the compiled processor is active")
        (sample "(I8080 jit!)" "#t once the compiled processor has proved itself on this host, #f where none can be built"))
      (%jit-try! (if (null? engine) %plain (first engine))))))

(doc (provide cpu/i8080 I8080)
  (example "(do (def m (I8080 program \"3e05c60376\")) (def c (I8080 make)) (I8080 map! c 0 1 m 0 () 0) (I8080 run! c 21) (list (I8080 get c (lit a)) (I8080 get c (lit halted))))" "(8 1)")
  "The Intel 8080 in x-lang: (I8080 make) is a processor, (I8080 map! ...) gives it memory, and (I8080 run! cpu until) runs it to a clock, stopping at each IN and OUT. One word form, run pure or compiled, with the 8080's own flags, undocumented opcodes and states.")

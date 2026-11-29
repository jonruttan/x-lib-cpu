; z80.x -- Z80: the Zilog Z80, its documented instructions and their states.
;
; The processor is one function over a scratch of words, as cpu/i8080's is,
; and what is said there holds here: the function is a word form
; (x/tool/word-form), the pure-x processor when evaluated and the compiled
; one through x/tool/word-form-jit, adopted only after the two agree;
; memory is four pages of 16K, each read through one address and written
; through another; and a machine's hot ports can be expressions in the
; form (Z80 engine ...).
;
; What the Z80 adds is here:
;
; - The alternate registers, IX and IY, I and R, and two interrupt
;   flip-flops.
; - The prefixes.  CB is the rotates, shifts and bit operations; ED the
;   16-bit arithmetic, the block moves, compares and transfers, and the
;   interrupt modes.  DD and FD make the instruction after them use IX or
;   IY where it would use HL: (IX+d) for (HL), and IX itself for HL.  The
;   halves of IX and IY are reached the same way, as on the chip, though
;   Zilog did not document them.  An interrupt is not taken between a
;   prefix and its instruction.
; - The flags.  S Z H P/V N C are as Zilog documents them.  Bits 3 and 5
;   of the flag byte are copies of the result's where an instruction sets
;   the flags from a result, which is right for most.  Where the chip takes
;   them from elsewhere they are as it has them: BIT from the register, or
;   on memory from MEMPTR's high byte; LDI and LDD from A plus the byte
;   moved, CPI and CPD from A less the byte less H.  MEMPTR, the chip's
;   hidden address register, is kept for that: loads and stores through an
;   address, jumps, calls, returns, 16-bit arithmetic on HL, ports and the
;   block instructions set it as Zilog's chip does.  SCF and CCF after a
;   flag change are not modelled.
; - Interrupts.  The interrupt line is a level: (Z80 interrupt! cpu on)
;   holds it, and while it is held and interrupts are enabled the
;   processor takes one between instructions: in mode 2 through the table
;   at I and the byte the device gives, 19 states; otherwise RST 38, 13
;   states.  A machine lets the line go when its device is answered.  EI
;   enables after the instruction that follows it.  (Z80 nmi! cpu) is the
;   other line, taken once, 11 states, to 0066.
;
; Not done: the undocumented ED opcodes other than the copies of NEG, RETN
; and IM, which are NOPs of 8 states here; the DD CB forms that also copy
; their result to a register, which here change memory alone; and the
; contents of R's low seven bits, which count instructions and prefixes
; as the chip counts opcode fetches.
(module cpu/z80)

(import x/tool/compiled)
(import x/tool/word-form word-form-pure)
(import x/type/vector)
(import x/codec/bytes)
(import x/sys/gc)

(import x/core/doors int& int* int+ int- int/ int< int<< int= int>> int->ptr ptr->int ptr-ref ptr-ref-word ptr-set! ptr-set-word! str->ptr str-make)

(def %fail (fn (_ what) (Err raise (lit value) (Str8 append "Z80: " what) ())))

; --- The scratch, in words --------------------------------------------------
;
; The registers B C D E H L and A sit at the numbers the opcodes give them;
; 6, the code for memory at HL, is unused.  The words the 8080 has too are
; at the numbers cpu/i8080 gives them.

(def %B 0) (def %C 1) (def %D 2) (def %E 3) (def %H 4) (def %L 5) (def %A 7)
(def %F 8)
(def %PC 9)
(def %SP 10)
(def %IFF1 11)      ; 1 while interrupts are enabled
(def %EIP 12)       ; 1 from an EI until the instruction after it has run
(def %HALT 13)
(def %TICK 14)      ; states since reset
(def %LIMIT 15)     ; the clock a run stops at
(def %ST 16)        ; why a run stopped: 0 the limit, 1 IN, 2 OUT, 3 up a machine's
(def %PORT 17)      ; the port's low byte
(def %VAL 18)       ; an OUT's byte, and where an IN's answer is put
(def %IRQ 19)       ; 1 while the interrupt line is held
(def %IVEC 20)      ; the byte the interrupting device gives
(def %OP 21)        ; the opcode, and the two bytes after it
(def %T1 22)
(def %T2 23)
(def %T3 24)        ; an operand read once
(def %EIW 25)       ; EIP as it was when the instruction began
(def %R0 26)        ; results wider than a byte
(def %R1 27)
(def %XC 28)        ; states beyond the opcode's own
(def %WATCH 29)     ; 1 to stop the run when interrupts are next enabled
(def %IX 30)
(def %IY 31)
(def %RD 32)        ; four pages' read addresses, each less its page's start
(def %WR 36)        ; and their write addresses
(def %TBL 40)       ; the tables' address
(def %IFF2 41)
(def %IM 42)
(def %I 43)
(def %R 44)         ; opcode fetches; R's low seven bits are this word's
(def %R7 45)        ; R's top bit, as LD R,A left it
(def %NMI 46)       ; 1 while a non-maskable interrupt is asked for
(def %EA 47)        ; where the instruction's memory operand is
(def %PFX 48)       ; the prefix on this instruction: 0 none, 1 DD, 2 FD
(def %NPFX 49)      ; and on the next
(def %PORTH 50)     ; the port's high byte
(def %INTO 51)      ; where a stopped IN's answer goes, for input!
(def %R2 52)
(def %SUB 53)       ; the opcode after a CB or ED
(def %SWAPPED 54)   ; 1 while HL and an index register are changed over
(def %WZ 55)        ; MEMPTR, the chip's hidden address, whose high byte
                    ; BIT n,(HL) shows in bits 3 and 5
(def %ALT 56)       ; B' C' D' E' H' L', then F' at 62 and A' at 63
(def %words 64)

(def %S 128) (def %Z 64) (def %Hf 16) (def %PV 4) (def %N 2) (def %Cf 1)

; --- The tables: 256 bytes each ----------------------------------------------
;
; At 0, a result's sign, zero, bits 3 and 5, and parity.  At 256, the same
; without parity.  At 512, each opcode's length.  At 768, its states, a
; conditional's when not taken; a prefix's are its handler's to add.  At
; 1024, 1 for an opcode whose operand is memory at HL, 2 for one a DD or
; FD does not change.

(def %ones (fn (self v n) (if (int= v 0) n (self (int>> v 1) (int+ n (int& v 1))))))
(def %sz53-of (fn (_ v) (int+ (if (int= v 0) 64 0) (int+ (int& v 128) (int& v 40)))))
(def %sz53p-of (fn (_ v) (int+ (%sz53-of v) (if (int= (int& (%ones v 0) 1) 0) 4 0))))

(def %len-of
  (fn (_ op)
    (def x (int>> op 6))
    (def y (int& (int>> op 3) 7))
    (def z (int& op 7))
    (match
      ((int= x 0)
        (match ((int= z 0) (if (int< y 2) 1 2))
               ((int= z 1) (if (int= (int& y 1) 0) 3 1))
               ((int= z 2) (if (int< 3 y) 3 1))
               ((int= z 6) 2)
               (#t 1)))
      ((int< x 3) 1)
      (#t
        (match ((int= z 2) 3)
               ((int= z 4) 3)
               ((int= z 6) 2)
               ((int= z 3) (match ((int= y 0) 3) ((int= y 2) 2) ((int= y 3) 2) (#t 1)))
               ((int= z 5) (if (int= op 205) 3 1))
               (#t 1))))))

(def %states-of
  (fn (_ op)
    (def x (int>> op 6))
    (def y (int& (int>> op 3) 7))
    (def z (int& op 7))
    (match
      ((int= x 0)
        (match ((int= z 0) (match ((int< y 2) 4) ((int= y 2) 8) ((int= y 3) 12) (#t 7)))
               ((int= z 1) (if (int= (int& y 1) 0) 10 11))
               ((int= z 2) (match ((int< y 4) 7) ((int< y 6) 16) (#t 13)))
               ((int= z 3) 6)
               ((int= z 4) (if (int= y 6) 11 4))
               ((int= z 5) (if (int= y 6) 11 4))
               ((int= z 6) (if (int= y 6) 10 7))
               (#t 4)))
      ((int= x 1) (match ((int= op 118) 4) ((int= y 6) 7) ((int= z 6) 7) (#t 4)))
      ((int= x 2) (if (int= z 6) 7 4))
      (#t
        (match ((int= z 0) 5)
               ((int= z 1) (match ((int= (int& y 1) 0) 10) ((int= y 1) 10) ((int= y 7) 6) (#t 4)))
               ((int= z 2) 10)
               ((int= z 3) (match ((int= y 0) 10) ((int= y 1) 0) ((int< y 4) 11) ((int= y 4) 19) (#t 4)))
               ((int= z 4) 10)
               ((int= z 5) (match ((int= (int& y 1) 0) 11) ((int= op 205) 17) ((int= op 237) 0) (#t 4)))
               ((int= z 6) 7)
               (#t 11))))))

(def %kind-of
  (fn (_ op)
    (def x (int>> op 6))
    (def y (int& (int>> op 3) 7))
    (def z (int& op 7))
    (match
      ((int= op 118) 0)
      ((if (int= x 0) (if (int= y 6) (if (int< 3 z) (int< z 7) #f) #f) #f) 1)
      ((if (int= x 1) (if (int= y 6) #t (int= z 6)) #f) 1)
      ((if (int= x 2) (int= z 6) #f) 1)
      ((int= op 235) 2) ((int= op 217) 2)
      ((int= op 203) 2) ((int= op 221) 2) ((int= op 237) 2) ((int= op 253) 2)
      (#t 0))))

; The tables are made for each processor, not once when this module loads:
; they hold zeros, and a string kept from a load into a state image is
; kept only as far as its first.
(def %tables-make
  (fn (_)
    (def t (first (Bytes zeros 1280)))
    ((fn (self i)
       (when (int< i 256)
         (do (ptr-set! (str->ptr t) i (%sz53p-of i) 1)
             (ptr-set! (str->ptr t) (int+ 256 i) (%sz53-of i) 1)
             (ptr-set! (str->ptr t) (int+ 512 i) (%len-of i) 1)
             (ptr-set! (str->ptr t) (int+ 768 i) (%states-of i) 1)
             (ptr-set! (str->ptr t) (int+ 1024 i) (%kind-of i) 1)
             (self (int+ i 1)))))
     0)
    t))

; --- The form's pieces --------------------------------------------------------
;
; As cpu/i8080's: + - * < = >> << & on integers, if and do, and the %mem-
; loads and stores.  Bits that cannot overlap are added, a carry out of a
; digit is read from the sum of the digits, and a condition is always a
; comparison.  An expression may be written into the form more than once,
; so none of them stores.

(def %m (fn (_ k) `(%mem-ref a ,k)))
(def %s (fn (_ k v) `(%mem-set! a ,k ,v)))
(def %r (fn (_ e) `(%mem-ref-at a ,e)))
(def %rs (fn (_ e v) `(%mem-set-at! a ,e ,v)))
(def %w16 (fn (_ e) `(& ,e 65535)))
(def %low (fn (_ e) `(& ,e 255)))
(def %rd (fn (_ addr) `(%mem-byte-ref-at (%mem-ref-at a (+ ,%RD (>> ,addr 14))) ,addr)))
(def %wr (fn (_ addr v) `(%mem-byte-set-at! (%mem-ref-at a (+ ,%WR (>> ,addr 14))) ,addr ,v)))
(def %tbl (fn (_ off e) `(%mem-byte-ref-at ,(%m %TBL) (+ ,off ,e))))
(def %szp (fn (_ e) `(%mem-byte-ref-at ,(%m %TBL) ,e)))
(def %sz (fn (_ e) (%tbl 256 e)))
(def %pair (fn (_ hi lo) `(+ (<< ,(%m hi) 8) ,(%m lo))))
(def %bc (%pair %B %C))
(def %de (%pair %D %E))
(def %hl (%pair %H %L))
(def %imm16 `(+ (<< ,(%m %T2) 8) ,(%m %T1)))
(def %cy `(& ,(%m %F) 1))
; A byte as a signed number.
(def %signed (fn (_ e) `(- (& (+ ,e 128) 255) 128)))
(def %rd16 (fn (_ addr) `(+ ,(%rd addr) (<< ,(%rd (%w16 `(+ ,addr 1))) 8))))
(def %ea (%m %EA))

(def %wz (fn (_ e) (%s %WZ (%w16 e))))
; The low byte LO plus one, with HI above it: what a store of A leaves.
(def %wz-a (fn (_ lo) (%s %WZ `(+ (<< ,(%m %A) 8) (& (+ ,lo 1) 255)))))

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

(def %push
  (fn (_ e)
    `(do ,(%s %R1 e)
         ,(%wr (%w16 `(- ,(%m %SP) 1)) `(>> ,(%m %R1) 8))
         ,(%wr (%w16 `(- ,(%m %SP) 2)) (%low (%m %R1)))
         ,(%s %SP (%w16 `(- ,(%m %SP) 2))))))
; Two bytes popped into R1.
(def %pop
  `(do ,(%s %R1 (%rd16 (%m %SP)))
       ,(%s %SP (%w16 `(+ ,(%m %SP) 2)))))

; A + X + CI.  Overflow is the carry into the sign bit differing from the
; carry out of it.
(def %add
  (fn (_ x ci)
    `(do ,(%s %R0 `(+ (+ ,(%m %A) ,x) ,ci))
         ,(%s %F `(+ (+ (+ ,(%sz (%low (%m %R0))) (>> ,(%m %R0) 8))
                        (& (+ (+ (& ,(%m %A) 15) (& ,x 15)) ,ci) 16))
                     (if (= (>> (+ (+ (& ,(%m %A) 127) (& ,x 127)) ,ci) 7) (>> ,(%m %R0) 8)) 0 4)))
         ,(%s %A (%low (%m %R0))))))
; A - X - BI as A + (255 - X) + (1 - BI): carry and half carry are the
; borrows, the sum's carries turned over.  KEEP leaves A as it was and
; takes bits 3 and 5 from X, as CP does.
(def %sub
  (fn (_ x bi keep)
    `(do ,(%s %R0 `(+ (+ ,(%m %A) (- 255 ,x)) (- 1 ,bi)))
         ,(%s %F `(+ (+ (+ (+ ,(if keep `(+ (- ,(%sz (%low (%m %R0))) (& ,(%m %R0) 40)) (& ,x 40))
                                 (%sz (%low (%m %R0))))
                              (- 1 (>> ,(%m %R0) 8)))
                           (- 16 (& (+ (+ (& ,(%m %A) 15) (- 15 (& ,x 15))) (- 1 ,bi)) 16)))
                        (if (= (>> (+ (+ (& ,(%m %A) 127) (- 127 (& ,x 127))) (- 1 ,bi)) 7) (>> ,(%m %R0) 8)) 0 4))
                     2))
         ,(if keep 0 (%s %A (%low (%m %R0)))))))
(def %alu
  (fn (_ n x)
    (match
      ((int= n 0) (%add x 0))
      ((int= n 1) (%add x %cy))
      ((int= n 2) (%sub x 0 #f))
      ((int= n 3) (%sub x %cy #f))
      ((int= n 4) `(do ,(%s %A `(& ,(%m %A) ,x)) ,(%s %F `(+ ,(%szp (%m %A)) 16))))
      ((int= n 5) `(do ,(%s %A `(- (+ ,(%m %A) ,x) (* 2 (& ,(%m %A) ,x)))) ,(%s %F (%szp (%m %A)))))
      ((int= n 6) `(do ,(%s %A `(- (+ ,(%m %A) ,x) (& ,(%m %A) ,x))) ,(%s %F (%szp (%m %A)))))
      (#t (%sub x 0 #t)))))

; T3 one more or one less, left in R0; the carry flag is kept.
(def %inc
  `(do ,(%s %R0 `(& (+ ,(%m %T3) 1) 255))
       ,(%s %F `(+ (+ (+ ,%cy ,(%sz (%m %R0))) (& (+ (& ,(%m %T3) 15) 1) 16))
                   (if (= ,(%m %T3) 127) 4 0)))))
(def %dec
  `(do ,(%s %R0 `(& (+ ,(%m %T3) 255) 255))
       ,(%s %F `(+ (+ (+ (+ ,%cy 2) ,(%sz (%m %R0))) (if (= (& ,(%m %T3) 15) 0) 16 0))
                   (if (= ,(%m %T3) 128) 4 0)))))

; A condition by its three-bit code: NZ Z NC C PO PE P M.
(def %cond
  (fn (_ cc)
    (def bit (match ((int< cc 2) 64) ((int< cc 4) 1) ((int< cc 6) 4) (#t 128)))
    (if (int= (int& cc 1) 0) `(= (& ,(%m %F) ,bit) 0) `(< 0 (& ,(%m %F) ,bit)))))

; A register by a code known when the form is made; 6 is the memory
; operand.
(def %reg (fn (_ r) (if (int= r 6) (%rd %ea) (%m r))))
(def %reg-set (fn (_ r e) (if (int= r 6) (%wr %ea e) (%s r e))))

; Words I and J changed over.
(def %swap (fn (_ i j) `(do ,(%s %R2 (%m i)) ,(%s i (%m j)) ,(%s j (%m %R2)))))

; HL changed over with the index register the prefix names.
(def %index-swap
  `(do ,(%s %R2 %hl)
       ,(%s %H `(>> (%mem-ref-at a (+ 29 ,(%m %PFX))) 8))
       ,(%s %L `(& (%mem-ref-at a (+ 29 ,(%m %PFX))) 255))
       (%mem-set-at! a (+ 29 ,(%m %PFX)) ,(%m %R2))))

; --- Ports -------------------------------------------------------------------------
;
; Before either expression the port's low byte is in PORT and its high
; byte in PORTH; an OUT's byte is in VAL, and an IN's answer is to be left
; there.  What an IN does with the answer is INTO: 0 to 7 a register, 6
; none; 8 added for the flags IN r,(C) sets; 16 or 17 a byte of a block,
; stored at HL, which then goes up or down.  When the expression stops the
; run, input! finishes the instruction by INTO once the machine has the
; answer.

(def %in-stop (%s %ST 1))
(def %out-stop (%s %ST 2))

; The answer in VAL put where INTO says.
(def %in-finish
  (fn (_ into)
    (match
      ((int< into 8) (if (int= into 6) 0 (%s into (%m %VAL))))
      ((int< into 16)
        `(do ,(if (int= into 14) 0 (%s (int- into 8) (%m %VAL)))
             ,(%s %F `(+ ,%cy ,(%szp (%m %VAL))))))
      (#t `(do ,(%wr %hl (%m %VAL))
               ,(%pair-set %H %L `(+ ,%hl ,(if (int= into 16) 1 65535))))))))

(def %in-do
  (fn (_ in into)
    `(do ,(%s %INTO into) ,in (if (= ,(%m %ST) 0) ,(%in-finish into) 0))))

; --- The rotates and shifts of CB, on T3, the result in R0 and the carry in R1 ---

(def %rot
  (fn (_ n)
    (def v (%m %T3))
    (def out (fn (_ r c) `(do ,(%s %R1 c) ,(%s %R0 r) ,(%s %F `(+ ,(%szp (%m %R0)) ,(%m %R1))))))
    (match
      ((int= n 0) (out `(+ (& (<< ,v 1) 255) (>> ,v 7)) `(>> ,v 7)))
      ((int= n 1) (out `(+ (>> ,v 1) (<< (& ,v 1) 7)) `(& ,v 1)))
      ((int= n 2) (out `(+ (& (<< ,v 1) 255) ,%cy) `(>> ,v 7)))
      ((int= n 3) (out `(+ (>> ,v 1) (<< ,%cy 7)) `(& ,v 1)))
      ((int= n 4) (out `(& (<< ,v 1) 255) `(>> ,v 7)))
      ((int= n 5) (out `(+ (>> ,v 1) (& ,v 128)) `(& ,v 1)))
      ((int= n 6) (out `(+ (& (<< ,v 1) 255) 1) `(>> ,v 7)))
      (#t (out `(>> ,v 1) `(& ,v 1))))))

; A halving search for KEY among LO to HI, each leaf what LEAF makes of its
; number.
(def %tree
  (fn (self key leaf lo hi)
    (if (int= lo hi) (leaf lo)
      ((fn (_ mid) `(if (< ,key ,mid) ,(self key leaf lo (int- mid 1)) ,(self key leaf mid hi)))
       (int/ (int+ (int+ lo hi) 1) 2)))))

; CB.  With no prefix the opcode is T1 and its operand a register, or
; memory at HL when the field is 6: 8 states, 12 for BIT on memory, 15 for
; the rest.  After DD or FD, T1 is the displacement, T2 the opcode, and the
; operand always memory: 16 states more for BIT, 19 for the rest.
(def %cb
  (do
    (def op (%m %SUB))
    (def y `(& (>> ,op 3) 7))
    (def z `(& ,op 7))
    (def mem `(< 0 (+ ,(%m %PFX) (if (= ,z 6) 1 0))))
    (def put (fn (_ e) `(if ,mem ,(%wr %ea e) ,(%rs z e))))
    (def bit `(<< 1 ,y))
    `(do (if (= ,(%m %PFX) 0)
           (do ,(%s %SUB (%m %T1))
               ,(%s %PC (%w16 `(+ ,(%m %PC) 1)))
               ,(%s %R `(+ ,(%m %R) 1)))
           (do ,(%s %EA (%w16 `(+ (%mem-ref-at a (+ 29 ,(%m %PFX))) ,(%signed (%m %T1)))))
               ,(%s %WZ (%m %EA))
               ,(%s %SUB (%m %T2))
               ,(%s %PC (%w16 `(+ ,(%m %PC) 2)))))
         ,(%s %T3 `(if ,mem ,(%rd %ea) ,(%r z)))
         ,(%s %XC `(if (= ,(%m %PFX) 0)
                     (if (= ,z 6) (if (= (>> ,op 6) 1) 12 15) 8)
                     (if (= (>> ,op 6) 1) 16 19)))
         (if (< ,op 64)
           (do ,(%tree y %rot 0 7) ,(put (%m %R0)))
           (if (< ,op 128)
             ; Bits 3 and 5 are the register's, or on memory MEMPTR's high
             ; byte's.
             ,(%s %F `(+ (+ (+ ,%cy 16) (& (if ,mem (>> ,(%m %WZ) 8) ,(%m %T3)) 40))
                         (if (= (& ,(%m %T3) ,bit) 0) 68 (& ,bit 128))))
             (if (< ,op 192)
               ,(put `(- ,(%m %T3) (& ,(%m %T3) ,bit)))
               ,(put `(+ (- ,(%m %T3) (& ,(%m %T3) ,bit)) ,bit))))))))

; ED.  The opcode is T1; the two bytes after it are read here for the
; forms that take an address.
(def %ed-leaf
  (fn (_ in out op)
    (def y (int& (int>> op 3) 7))
    (def z (int& op 7))
    (def rp (int>> y 1))
    (def even (int= (int& y 1) 0))
    (def states (fn (_ n e) `(do ,(%s %XC n) ,e)))
    (def port-c `(do ,(%s %PORT (%m %C)) ,(%s %PORTH (%m %B))))
    (def nn `(+ ,(%rd (%m %PC)) (<< ,(%rd (%w16 `(+ ,(%m %PC) 1))) 8)))
    ; A block instruction's step of HL, and of BC down, with P/V set while
    ; BC is not 0.
    (def step (fn (_ up) (if up 1 65535)))
    (def block
      (fn (_ up repeat)
        (def kind (int& op 3))
        (match
          ((int= kind 0)                                    ; LDI LDD LDIR LDDR
            (states 16
              `(do ,(%s %T3 (%rd %hl))
                   ,(%wr %de (%m %T3))
                   ,(%pair-set %H %L `(+ ,%hl ,(step up)))
                   ,(%pair-set %D %E `(+ ,%de ,(step up)))
                   ,(%pair-set %B %C `(+ ,%bc 65535))
                   ; Bits 3 and 5 are bits 3 and 1 of A plus the byte moved.
                   ,(%s %R0 `(+ ,(%m %A) ,(%m %T3)))
                   ,(%s %F `(+ (+ (& ,(%m %F) 193) (if (= ,%bc 0) 0 4))
                               (+ (& ,(%m %R0) 8) (<< (& ,(%m %R0) 2) 4))))
                   ,(if repeat
                      `(if (= ,%bc 0) 0 (do ,(%s %PC (%w16 `(- ,(%m %PC) 2))) ,(%wz `(+ ,(%m %PC) 1)) ,(%s %XC 21)))
                      0))))
          ((int= kind 1)                                    ; CPI CPD CPIR CPDR
            (states 16
              `(do ,(%s %T3 (%rd %hl))
                   ,(%wz `(+ ,(%m %WZ) ,(step up)))
                   ,(%s %R0 `(& (+ (+ ,(%m %A) (- 255 ,(%m %T3))) 1) 255))
                   ,(%pair-set %H %L `(+ ,%hl ,(step up)))
                   ,(%s %R1 (%w16 `(+ ,%bc 65535)))
                   ,(%s %B `(>> ,(%m %R1) 8))
                   ,(%s %C (%low (%m %R1)))
                   ,(%s %R0 `(& (+ (+ ,(%m %A) (- 255 ,(%m %T3))) 1) 255))
                   ,(%s %T2 `(- 16 (& (+ (+ (& ,(%m %A) 15) (- 15 (& ,(%m %T3) 15))) 1) 16)))
                   ; Bits 3 and 5 are bits 3 and 1 of the difference less H.
                   ,(%s %VAL `(+ ,(%m %R0) (- 256 (>> ,(%m %T2) 4))))
                   ,(%s %F `(+ (+ (+ (+ ,%cy 2) (& ,(%sz (%m %R0)) 192)) ,(%m %T2))
                               (+ (if (= ,(%m %R1) 0) 0 4)
                                  (+ (& ,(%m %VAL) 8) (<< (& ,(%m %VAL) 2) 4)))))
                   ,(if repeat
                      `(if (= ,(%m %R1) 0) 0
                         (if (= ,(%m %R0) 0) 0
                           (do ,(%s %PC (%w16 `(- ,(%m %PC) 2))) ,(%wz `(+ ,(%m %PC) 1)) ,(%s %XC 21))))
                      0))))
          ((int= kind 2)                                    ; INI IND INIR INDR
            (states 16
              `(do ,port-c
                   ,(%wz `(+ ,%bc ,(step up)))
                   ,(%s %B `(& (+ ,(%m %B) 255) 255))
                   ,(%s %F `(+ (+ ,%cy 2) (if (= ,(%m %B) 0) 64 0)))
                   ,(if repeat
                      `(if (= ,(%m %B) 0) 0 (do ,(%s %PC (%w16 `(- ,(%m %PC) 2))) ,(%s %XC 21)))
                      0)
                   ,(%in-do in (if up 16 17)))))
          (#t                                               ; OUTI OUTD OTIR OTDR
            (states 16
              `(do ,(%s %VAL (%rd %hl))
                   ,(%pair-set %H %L `(+ ,%hl ,(step up)))
                   ,(%s %B `(& (+ ,(%m %B) 255) 255))
                   ,(%wz `(+ ,%bc ,(step up)))
                   ,port-c
                   ,(%s %F `(+ (+ ,%cy 2) (if (= ,(%m %B) 0) 64 0)))
                   ,(if repeat
                      `(if (= ,(%m %B) 0) 0 (do ,(%s %PC (%w16 `(- ,(%m %PC) 2))) ,(%s %XC 21)))
                      0)
                   ,out))))))
    (match
      ((if (int< op 64) #t (int< 191 op)) (%s %XC 8))
      ((int< 127 op)
        (if (if (int< op 160) #t (int< 3 z)) (%s %XC 8)
          (block even (int< 5 y))))
      ((int= z 0) (states 12 `(do ,port-c ,(%wz `(+ ,%bc 1)) ,(%in-do in (int+ 8 y)))))                         ; IN r,(C)
      ((int= z 1) (states 12 `(do ,port-c ,(%wz `(+ ,%bc 1)) ,(%s %VAL (if (int= y 6) 0 (%m y))) ,out)))         ; OUT (C),r
      ((int= z 2)
        (states 15
          (if even
            ; SBC HL,rp as HL + (65535 - rp) + (1 - carry)
            `(do ,(%wz `(+ ,%hl 1))
                 ,(%s %T3 `(- 65535 ,(%rp rp)))
                 ,(%s %R1 `(+ (+ ,%hl ,(%m %T3)) (- 1 ,%cy)))
                 ,(%s %F `(+ (+ (+ (+ (+ (& (>> ,(%m %R1) 8) 168) (if (= (& ,(%m %R1) 65535) 0) 64 0))
                                      (- 1 (>> ,(%m %R1) 16)))
                                   (- 16 (& (>> (+ (+ (& ,%hl 4095) (& ,(%m %T3) 4095)) (- 1 ,%cy)) 8) 16)))
                                (if (= (>> (+ (+ (& ,%hl 32767) (& ,(%m %T3) 32767)) (- 1 ,%cy)) 15) (>> ,(%m %R1) 16)) 0 4))
                             2))
                 ,(%s %H `(& (>> ,(%m %R1) 8) 255)) ,(%s %L (%low (%m %R1))))
            `(do ,(%wz `(+ ,%hl 1))                         ; ADC HL,rp
                 ,(%s %T3 (%rp rp))
                 ,(%s %R1 `(+ (+ ,%hl ,(%m %T3)) ,%cy))
                 ,(%s %F `(+ (+ (+ (+ (& (>> ,(%m %R1) 8) 168) (if (= (& ,(%m %R1) 65535) 0) 64 0))
                                   (>> ,(%m %R1) 16))
                                (& (>> (+ (+ (& ,%hl 4095) (& ,(%m %T3) 4095)) ,%cy) 8) 16))
                             (if (= (>> (+ (+ (& ,%hl 32767) (& ,(%m %T3) 32767)) ,%cy) 15) (>> ,(%m %R1) 16)) 0 4)))
                 ,(%s %H `(& (>> ,(%m %R1) 8) 255)) ,(%s %L (%low (%m %R1)))))))
      ((int= z 3)
        (states 20
          `(do ,(%s %T3 nn)
               ,(%s %PC (%w16 `(+ ,(%m %PC) 2)))
               ,(%wz `(+ ,(%m %T3) 1))
               ,(if even
                  `(do ,(%s %R1 (%rp rp))                    ; LD (nn),rp
                       ,(%wr (%m %T3) (%low (%m %R1)))
                       ,(%wr (%w16 `(+ ,(%m %T3) 1)) `(>> ,(%m %R1) 8)))
                  (%rp-set rp (%rd16 (%m %T3)))))))          ; LD rp,(nn)
      ((int= z 4) (states 8 `(do ,(%s %T3 (%m %A)) ,(%s %A 0) ,(%sub (%m %T3) 0 #f))))         ; NEG
      ((int= z 5) (states 14 `(do ,%pop ,(%s %PC (%m %R1)) ,(%s %WZ (%m %R1)) ,(%s %IFF1 (%m %IFF2)))))          ; RETN RETI
      ((int= z 6) (states 8 (%s %IM (match ((int= (int& y 3) 2) 1) ((int= (int& y 3) 3) 2) (#t 0)))))
      (#t
        (match
          ((int= y 0) (states 9 (%s %I (%m %A))))            ; LD I,A
          ((int= y 1) (states 9 `(do ,(%s %R `(& ,(%m %A) 127)) ,(%s %R7 `(& ,(%m %A) 128)))))  ; LD R,A
          ((int= y 2) (states 9 `(do ,(%s %A (%m %I))                                        ; LD A,I
                                     ,(%s %F `(+ (+ ,%cy ,(%sz (%m %A))) (* 4 ,(%m %IFF2)))))))
          ((int= y 3) (states 9 `(do ,(%s %A `(+ (& ,(%m %R) 127) ,(%m %R7)))                 ; LD A,R
                                     ,(%s %F `(+ (+ ,%cy ,(%sz (%m %A))) (* 4 ,(%m %IFF2)))))))
          ((int= y 4)                                       ; RRD
            (states 18
              `(do ,(%wz `(+ ,%hl 1))
                   ,(%s %T3 (%rd %hl))
                   ,(%wr %hl `(+ (<< (& ,(%m %A) 15) 4) (>> ,(%m %T3) 4)))
                   ,(%s %A `(+ (& ,(%m %A) 240) (& ,(%m %T3) 15)))
                   ,(%s %F `(+ ,%cy ,(%szp (%m %A)))))))
          ((int= y 5)                                       ; RLD
            (states 18
              `(do ,(%wz `(+ ,%hl 1))
                   ,(%s %T3 (%rd %hl))
                   ,(%wr %hl `(+ (& (<< ,(%m %T3) 4) 255) (& ,(%m %A) 15)))
                   ,(%s %A `(+ (& ,(%m %A) 240) (>> ,(%m %T3) 4)))
                   ,(%s %F `(+ ,%cy ,(%szp (%m %A)))))))
          (#t (%s %XC 8)))))))

(def %ed
  (fn (_ in out)
    `(do ,(%s %SUB (%m %T1))
         ,(%s %PC (%w16 `(+ ,(%m %PC) 1)))
         ,(%s %R `(+ ,(%m %R) 1))
         ,(%tree (%m %SUB) (fn (_ op) (%ed-leaf in out op)) 0 255))))

; One opcode of the first or the last quarter.  The program counter is
; already past the instruction, and its memory operand, if it has one, is
; at EA.
(def %leaf
  (fn (_ in out op)
    (def y (int& (int>> op 3) 7))
    (def z (int& op 7))
    (def rp (int>> y 1))
    (def even (int= (int& y 1) 0))
    (def jr `(do ,(%s %PC (%w16 `(+ ,(%m %PC) ,(%signed (%m %T1))))) ,(%s %WZ (%m %PC)) ,(%s %XC 5)))
    (match
      ((int< op 64)
        (match
          ((int= z 0)
            (match
              ((int= y 0) 0)                                ; NOP
              ((int= y 1) `(do ,(%swap %A (int+ %ALT 7)) ,(%swap %F (int+ %ALT 6))))           ; EX AF,AF'
              ((int= y 2) `(do ,(%s %B `(& (+ ,(%m %B) 255) 255))                             ; DJNZ
                               (if (= ,(%m %B) 0) 0 ,jr)))
              ((int= y 3) `(do ,(%s %PC (%w16 `(+ ,(%m %PC) ,(%signed (%m %T1))))) ,(%s %WZ (%m %PC))))  ; JR
              (#t `(if ,(%cond (int- y 4)) ,jr 0))))        ; JR cc
          ((int= z 1)
            (if even
              (%rp-set rp %imm16)                           ; LD rp,nn
              `(do ,(%wz `(+ ,%hl 1))                       ; ADD HL,rp
                   ,(%s %R1 `(+ ,%hl ,(%rp rp)))
                   ,(%s %F `(+ (+ (+ (& ,(%m %F) 196) (>> ,(%m %R1) 16))
                                  (& (>> (+ (& ,%hl 4095) (& ,(%rp rp) 4095)) 8) 16))
                               (& (>> ,(%m %R1) 8) 40)))
                   ,(%s %H `(& (>> ,(%m %R1) 8) 255))
                   ,(%s %L (%low (%m %R1))))))
          ((int= z 2)
            (match
              ((int= y 0) `(do ,(%wr %bc (%m %A)) ,(%wz-a (%m %C))))
              ((int= y 1) `(do ,(%s %A (%rd %bc)) ,(%wz `(+ ,%bc 1))))
              ((int= y 2) `(do ,(%wr %de (%m %A)) ,(%wz-a (%m %E))))
              ((int= y 3) `(do ,(%s %A (%rd %de)) ,(%wz `(+ ,%de 1))))
              ((int= y 4) `(do ,(%wr %imm16 (%m %L)) ,(%wr (%w16 `(+ ,%imm16 1)) (%m %H)) ,(%wz `(+ ,%imm16 1))))
              ((int= y 5) `(do ,(%s %L (%rd %imm16)) ,(%s %H (%rd (%w16 `(+ ,%imm16 1)))) ,(%wz `(+ ,%imm16 1))))
              ((int= y 6) `(do ,(%wr %imm16 (%m %A)) ,(%wz-a (%m %T1))))
              (#t `(do ,(%s %A (%rd %imm16)) ,(%wz `(+ ,%imm16 1))))))
          ((int= z 3) (%rp-set rp `(+ ,(%rp rp) ,(if even 1 65535))))
          ((int= z 4) `(do ,(%s %T3 (%reg y)) ,%inc ,(%reg-set y (%m %R0))))
          ((int= z 5) `(do ,(%s %T3 (%reg y)) ,%dec ,(%reg-set y (%m %R0))))
          ((int= z 6) (%reg-set y (%m %T1)))                ; LD r,n
          (#t
            (match
              ((int= y 0)                                   ; RLCA
                `(do ,(%s %R0 `(>> ,(%m %A) 7))
                     ,(%s %A `(+ (& (<< ,(%m %A) 1) 255) ,(%m %R0)))
                     ,(%s %F `(+ (+ (& ,(%m %F) 196) ,(%m %R0)) (& ,(%m %A) 40)))))
              ((int= y 1)                                   ; RRCA
                `(do ,(%s %R0 `(& ,(%m %A) 1))
                     ,(%s %A `(+ (>> ,(%m %A) 1) (<< ,(%m %R0) 7)))
                     ,(%s %F `(+ (+ (& ,(%m %F) 196) ,(%m %R0)) (& ,(%m %A) 40)))))
              ((int= y 2)                                   ; RLA
                `(do ,(%s %R0 `(+ (<< ,(%m %A) 1) ,%cy))
                     ,(%s %A (%low (%m %R0)))
                     ,(%s %F `(+ (+ (& ,(%m %F) 196) (>> ,(%m %R0) 8)) (& ,(%m %A) 40)))))
              ((int= y 3)                                   ; RRA
                `(do ,(%s %R0 `(+ ,(%m %A) (<< ,%cy 8)))
                     ,(%s %A `(>> ,(%m %R0) 1))
                     ,(%s %F `(+ (+ (& ,(%m %F) 196) (& ,(%m %R0) 1)) (& ,(%m %A) 40)))))
              ((int= y 4)                                   ; DAA
                `(do ,(%s %R1 `(+ (if (< 0 (& ,(%m %F) 16)) 6 (if (< 9 (& ,(%m %A) 15)) 6 0))
                                  (if (< 0 ,%cy) 96 (if (< 153 ,(%m %A)) 96 0))))
                     ,(%s %R0 `(& (if (= (& ,(%m %F) 2) 0) (+ ,(%m %A) ,(%m %R1)) (- ,(%m %A) ,(%m %R1))) 255))
                     ,(%s %F `(+ (+ (+ ,(%szp (%m %R0)) (if (< ,(%m %R1) 96) 0 1)) (& ,(%m %F) 2))
                                 (if (= (& ,(%m %F) 2) 0)
                                   (if (< 9 (& ,(%m %A) 15)) 16 0)
                                   (if (< 0 (& ,(%m %F) 16)) (if (< (& ,(%m %A) 15) 6) 16 0) 0))))
                     ,(%s %A (%m %R0))))
              ((int= y 5) `(do ,(%s %A `(- 255 ,(%m %A)))                                     ; CPL
                               ,(%s %F `(+ (+ (& ,(%m %F) 197) 18) (& ,(%m %A) 40)))))
              ((int= y 6) (%s %F `(+ (+ (& ,(%m %F) 196) 1) (& ,(%m %A) 40))))                ; SCF
              (#t (%s %F `(+ (+ (+ (& ,(%m %F) 196) (<< ,%cy 4)) (- 1 ,%cy)) (& ,(%m %A) 40))))))))  ; CCF
      (#t
        (match
          ((int= z 0) `(if ,(%cond y) (do ,%pop ,(%s %PC (%m %R1)) ,(%s %WZ (%m %R1)) ,(%s %XC 6)) 0))           ; RET cc
          ((int= z 1)
            (match
              ((if even (int= rp 3) #f) `(do ,%pop ,(%s %A `(>> ,(%m %R1) 8)) ,(%s %F (%low (%m %R1)))))  ; POP AF
              (even `(do ,%pop ,(%rp-set rp (%m %R1))))     ; POP
              ((int= rp 0) `(do ,%pop ,(%s %PC (%m %R1)) ,(%s %WZ (%m %R1))))  ; RET
              ((int= rp 1)                                  ; EXX
                `(do ,(%swap %B %ALT) ,(%swap %C (int+ %ALT 1)) ,(%swap %D (int+ %ALT 2))
                     ,(%swap %E (int+ %ALT 3)) ,(%swap %H (int+ %ALT 4)) ,(%swap %L (int+ %ALT 5))))
              ((int= rp 2) (%s %PC %hl))                    ; JP (HL)
              (#t (%s %SP %hl))))                           ; LD SP,HL
          ((int= z 2) `(do ,(%s %WZ %imm16) (if ,(%cond y) ,(%s %PC %imm16) 0)))  ; JP cc
          ((int= z 3)
            (match
              ((int= y 0) `(do ,(%s %PC %imm16) ,(%s %WZ %imm16)))  ; JP
              ((int= y 1) %cb)
              ((int= y 2) `(do ,(%s %PORT (%m %T1)) ,(%s %PORTH (%m %A)) ,(%s %VAL (%m %A)) ,(%wz-a (%m %T1)) ,out))  ; OUT (n),A
              ((int= y 3) `(do ,(%s %PORT (%m %T1)) ,(%s %PORTH (%m %A)) ,(%wz `(+ (<< ,(%m %A) 8) (+ ,(%m %T1) 1))) ,(%in-do in %A)))   ; IN A,(n)
              ((int= y 4)                                   ; EX (SP),HL
                `(do ,(%s %R0 %hl)
                     ,(%s %L (%rd (%m %SP)))
                     ,(%s %H (%rd (%w16 `(+ ,(%m %SP) 1))))
                     ,(%wr (%m %SP) (%low (%m %R0)))
                     ,(%wr (%w16 `(+ ,(%m %SP) 1)) `(>> ,(%m %R0) 8))
                     ,(%s %WZ %hl)))
              ((int= y 5) `(do ,(%swap %H %D) ,(%swap %L %E)))                                ; EX DE,HL
              ((int= y 6) `(do ,(%s %IFF1 0) ,(%s %IFF2 0) ,(%s %EIP 0) ,(%s %EIW 0)))        ; DI
              (#t (%s %EIP 1))))                            ; EI
          ((int= z 4) `(do ,(%s %WZ %imm16) (if ,(%cond y) (do ,(%push (%m %PC)) ,(%s %PC %imm16) ,(%s %XC 7)) 0))) ; CALL cc
          ((int= z 5)
            (match
              (even (%push (if (int= rp 3) `(+ (<< ,(%m %A) 8) ,(%m %F)) (%rp rp))))          ; PUSH
              ((int= rp 0) `(do ,(%push (%m %PC)) ,(%s %PC %imm16) ,(%s %WZ %imm16)))          ; CALL
              ((int= rp 2) (%ed in out))
              (#t (%s %NPFX (if (int= rp 1) 1 2)))))        ; DD FD
          ((int= z 6) (%alu y (%m %T1)))
          (#t `(do ,(%push (%m %PC)) ,(%s %PC (int* y 8)) ,(%s %WZ (int* y 8)))))))))                              ; RST

; The second quarter is LD r,r', its fields read from the opcode, with
; HALT where LD (HL),(HL) would be.  The third is the accumulator group.
(def %src `(& ,(%m %OP) 7))
(def %dst `(& (>> ,(%m %OP) 3) 7))
(def %ld
  `(if (= ,(%m %OP) 118) ,(%s %HALT 1)
     (if (= ,%src 6) ,(%rs %dst (%rd %ea))
       (if (= ,%dst 6) ,(%wr %ea (%r %src))
         ,(%rs %dst (%r %src))))))
(def %group
  `(do ,(%s %T3 `(if (= ,%src 6) ,(%rd %ea) ,(%r %src)))
       ,(%tree %dst (fn (_ n) (%alu n (%m %T3))) 0 7)))

; An EI that was waiting when the instruction began takes effect.
(def %ei `(if (= ,(%m %EIW) 1) (do ,(%s %IFF1 1) ,(%s %IFF2 1) ,(%s %EIP 0)) 0))

; The processor whose IN is the expression IN and whose OUT is OUT.
;
; The function takes the scratch's address and GO.  Called with GO 0 it
; looks, in this order, between instructions: a non-maskable interrupt
; asked for is taken; the interrupt line, if held with interrupts enabled,
; is answered; the run ends if the clock has reached the limit; a watch
; stops the run if interrupts are enabled; and otherwise it calls itself
; with GO 1, which runs one instruction and calls itself with GO 0 again,
; or with GO 1 after a DD or FD, so that nothing comes between a prefix
; and its instruction.
;
; An instruction's memory operand is at EA: HL, or after a prefix the
; index register and the displacement, read here.  After a prefix an
; instruction with no memory operand runs with HL and the index register
; changed over, and they are changed back after it.
(def %form-of
  (fn (_ in out)
    (def leaf (fn (_ op) (%leaf in out op)))
    (def kind (%tbl 1024 (%m %OP)))
    `(fn (self a go)
       (if (= go 0)
         (if (= ,(%m %NMI) 1)
           (do ,(%push (%m %PC))
               ,(%s %PC 102) ,(%s %WZ 102)
               ,(%s %NMI 0) ,(%s %IFF1 0) ,(%s %HALT 0)
               ,(%s %R `(+ ,(%m %R) 1))
               ,(%s %TICK `(+ ,(%m %TICK) 11))
               (self a 0))
           (if (< 1 (+ ,(%m %IRQ) ,(%m %IFF1)))
             (do ,(%push (%m %PC))
                 ,(%s %IFF1 0) ,(%s %IFF2 0) ,(%s %HALT 0)
                 ,(%s %R `(+ ,(%m %R) 1))
                 (if (= ,(%m %IM) 2)
                   (do ,(%s %PC (%rd16 `(+ (<< ,(%m %I) 8) ,(%m %IVEC)))) ,(%s %WZ (%m %PC))
                       ,(%s %TICK `(+ ,(%m %TICK) 19)))
                   (do ,(%s %PC 56) ,(%s %WZ 56)
                       ,(%s %TICK `(+ ,(%m %TICK) 13))))
                 (self a 0))
             (if (< ,(%m %TICK) ,(%m %LIMIT))
               (if (< 1 (+ ,(%m %WATCH) ,(%m %IFF1)))
                 (do ,(%s %WATCH 0) 4)
                 (if (= ,(%m %HALT) 1)
                   (do ,(%s %EIW (%m %EIP))
                       ,%ei
                       ,(%s %R `(+ ,(%m %R) 1))
                       ,(%s %TICK `(+ ,(%m %TICK) 4))
                       (self a 0))
                   (self a 1)))
               0)))
         (do ,(%s %EIW (%m %EIP))
             ,(%s %PFX (%m %NPFX))
             ,(%s %NPFX 0)
             ,(%s %OP (%rd (%m %PC)))
             ,(%s %T1 (%rd (%w16 `(+ ,(%m %PC) 1))))
             ,(%s %T2 (%rd (%w16 `(+ ,(%m %PC) 2))))
             ,(%s %PC (%w16 `(+ ,(%m %PC) ,(%tbl 512 (%m %OP)))))
             ,(%s %R `(+ ,(%m %R) 1))
             ,(%s %XC 0)
             ,(%s %EA %hl)
             (if (= ,(%m %PFX) 0) 0
               (if (= ,kind 1)
                 (do ,(%s %EA (%w16 `(+ (%mem-ref-at a (+ 29 ,(%m %PFX))) ,(%signed (%m %T1)))))
                     ,(%s %WZ (%m %EA))
                     ,(%s %PC (%w16 `(+ ,(%m %PC) 1)))
                     ,(%s %XC `(if (= ,(%m %OP) 54) 5 8))
                     ,(%s %T1 (%m %T2)))
                 (if (= ,kind 0) (do ,%index-swap ,(%s %SWAPPED 1)) 0)))
             (if (< ,(%m %OP) 64) ,(%tree (%m %OP) leaf 0 63)
               (if (< ,(%m %OP) 128) ,%ld
                 (if (< ,(%m %OP) 192) ,%group ,(%tree (%m %OP) leaf 192 255))))
             (if (= ,(%m %SWAPPED) 1) (do ,%index-swap ,(%s %SWAPPED 0)) 0)
             ,(%s %TICK `(+ (+ ,(%m %TICK) ,(%tbl 768 (%m %OP))) ,(%m %XC)))
             ,%ei
             (if (= ,(%m %ST) 0) (self a (if (= ,(%m %NPFX) 0) 0 1)) ,(%m %ST)))))))

; --- An engine: #(STEP PURE FORM WORDS ENTRY NAME) ----------------------------------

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

(def %plain (%engine-make (lit z80) %words %in-stop %out-stop))

; --- A processor: (SCRATCH HELD SINK ENGINE TABLES) --------------------------------

(def %scratch (fn (_ cpu) (first cpu)))
(def %held (fn (_ cpu) (first (rest cpu))))
(def %sink (fn (_ cpu) (first (rest (rest cpu)))))
(def %engine (fn (_ cpu) (first (rest (rest (rest cpu))))))
(def %tables (fn (_ cpu) (first (rest (rest (rest (rest cpu)))))))
(def %addr (fn (_ cpu) (ptr->int (str->ptr (%scratch cpu)))))
(def %peek (fn (_ cpu i) (ptr-ref-word (str->ptr (%scratch cpu)) (int* i %word-size))))
(def %poke (fn (_ cpu i v) (ptr-set-word! (str->ptr (%scratch cpu)) (int* i %word-size) v)))

; Each name's word and what a stored value is held to: a byte, 16 bits, a
; bit, or 0 as it is.
(def %names
  (list (list (lit b) %B 255) (list (lit c) %C 255) (list (lit d) %D 255) (list (lit e) %E 255)
        (list (lit h) %H 255) (list (lit l) %L 255) (list (lit a) %A 255) (list (lit f) %F 255)
        (list (lit pc) %PC 65535) (list (lit sp) %SP 65535) (list (lit ix) %IX 65535) (list (lit iy) %IY 65535)
        (list (lit i) %I 255) (list (lit r) %R 127) (list (lit im) %IM 3)
        (list (lit iff1) %IFF1 1) (list (lit iff2) %IFF2 1) (list (lit halted) %HALT 1)
        (list (lit irq) %IRQ 1) (list (lit nmi) %NMI 1) (list (lit watch) %WATCH 1)
        (list (lit vector) %IVEC 255) (list (lit memptr) %WZ 65535)
        (list (lit b2) %ALT 255) (list (lit c2) (int+ %ALT 1) 255) (list (lit d2) (int+ %ALT 2) 255)
        (list (lit e2) (int+ %ALT 3) 255) (list (lit h2) (int+ %ALT 4) 255) (list (lit l2) (int+ %ALT 5) 255)
        (list (lit f2) (int+ %ALT 6) 255) (list (lit a2) (int+ %ALT 7) 255)
        (list (lit tick) %TICK 0) (list (lit port) %PORT 255) (list (lit port-high) %PORTH 255)
        (list (lit value) %VAL 255)))
; The words a machine's expressions may also read and write.
(def %form-names
  (list (pair (lit status) %ST) (pair (lit limit) %LIMIT) (pair (lit temp) %R0) (pair (lit temp2) %R1)
        (pair (lit read-pages) %RD) (pair (lit write-pages) %WR)))
(def %pairs
  (list (list (lit bc) %B %C) (list (lit de) %D %E) (list (lit hl) %H %L) (list (lit af) %A %F)
        (list (lit bc2) %ALT (int+ %ALT 1)) (list (lit de2) (int+ %ALT 2) (int+ %ALT 3))
        (list (lit hl2) (int+ %ALT 4) (int+ %ALT 5)) (list (lit af2) (int+ %ALT 7) (int+ %ALT 6))))

(def %name
  (fn (_ name)
    ((fn (_ e) (if (null? e) (%fail "no register of that name") e))
     (Assoc entry name %names))))

(def %word
  (fn (_ name)
    ((fn (_ e) (if (null? e) (first (rest (%name name))) (rest e)))
     (Assoc entry name %form-names))))

(def %get
  (fn (_ cpu name)
    ((fn (_ p)
       (if (null? p) (%peek cpu (first (rest (%name name))))
         (int+ (int<< (%peek cpu (first (rest p))) 8) (%peek cpu (first (rest (rest p)))))))
     (Assoc entry name %pairs))))

(def %set!
  (fn (_ cpu name v)
    ((fn (_ p)
       (if (null? p)
         ((fn (_ e)
            (%poke cpu (first (rest e))
              ((fn (_ mask) (match ((int= mask 0) v) ((int= mask 1) (if (int= v 0) 0 1)) (#t (int& v mask))))
               (first (rest (rest e))))))
          (%name name))
         (do (%poke cpu (first (rest p)) (int& (int>> v 8) 255))
             (%poke cpu (first (rest (rest p))) (int& v 255)))))
     (Assoc entry name %pairs))))

; The processor's own words as a reset leaves them: everything 0 but AF and
; SP, which are all ones.  The alternate registers are left as they are,
; as the chip leaves them.
(def %reset!
  (fn (_ cpu)
    ((fn (self i) (when (int< i %RD) (do (%poke cpu i 0) (self (int+ i 1))))) 0)
    ((fn (self i) (when (int< i %ALT) (do (%poke cpu i 0) (self (int+ i 1))))) (int+ %TBL 1))
    (%poke cpu %A 255) (%poke cpu %F 255) (%poke cpu %SP 65535)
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
    (%poke cpu %TBL (ptr->int (str->ptr (%tables cpu))))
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
    (%status ((%e-step (%engine cpu)) (%addr cpu) 0))))

; The byte V put where a stopped IN was taking its answer, as the form
; does when its expression answers at once.
(def %input!
  (fn (_ cpu v)
    (def into (%peek cpu %INTO))
    (def b (int& v 255))
    (def flags! (fn (_) (%poke cpu %F (int+ (int& (%peek cpu %F) 1) (int& (ptr-ref (str->ptr (%tables cpu)) b 1) 255)))))
    (match
      ((int< into 8) (unless (int= into 6) (%poke cpu into b)))
      ((int< into 16) (do (unless (int= into 14) (%poke cpu (int- into 8) b)) (flags!)))
      (#t
        (do (def hl (int+ (int<< (%peek cpu %H) 8) (%peek cpu %L)))
            (ptr-set! (int->ptr (int+ (%peek cpu (int+ %WR (int>> hl 14))) hl)) 0 b 1)
            ((fn (_ n) (do (%poke cpu %H (int>> n 8)) (%poke cpu %L (int& n 255))))
             (int& (int+ hl (if (int= into 16) 1 65535)) 65535)))))))

; --- The compiled processor, adopted only when it agrees ------------------------
;
; As cpu/i8080's: 256 bytes that are no program run by both from the same
; start, the interrupt line held for a while on the way and a watch set
; after it; an IN that stops is answered with its port.  They agree when
; the scratch but for its addresses, and all of memory, are the same at
; the end.

(def %check-states 900)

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
    (%set! cpu (lit ix) 16384)
    (%set! cpu (lit iy) 24576)
    (%poke cpu %LIMIT %check-states)
    ((fn (self n)
       (do (%poke cpu %ST 0)
           (when (int= n 6) (%poke cpu %IRQ 1))
           (when (int= n 9) (%poke cpu %IRQ 0))
           (when (int= n 14) (%poke cpu %WATCH 1))
           ((fn (_ st)
              (when (int< 0 st)
                (do (when (int= st 1) (%input! cpu (%peek cpu %PORT)))
                    (self (int+ n 1)))))
            (step (%addr cpu) 0))))
     0)
    (list cpu mem)))

(def %same?
  (fn (self a b i n)
    (match ((int< i n) (if (int= (ptr-ref a i 1) (ptr-ref b i 1)) (self a b (int+ i 1) n) #f))
           (#t #t))))

(def %agrees?
  (fn (_ engine candidate)
    ; The pure run makes garbage by the instruction, and x collects only
    ; when asked.
    (def p (%check-run engine (%e-pure engine)))
    (Heap collect)
    (def e (%check-run engine candidate))
    (def sp (str->ptr (%scratch (first p))))
    (def se (str->ptr (%scratch (first e))))
    (match
      ((not (%same? sp se 0 (int* %RD %word-size))) #f)
      ((not (%same? sp se (int* (int+ %TBL 1) %word-size) (int* (%e-words engine) %word-size))) #f)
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

(def-class Z80 ()
  (doc "The Zilog Z80: its documented instructions with their states and flags, the index registers' halves, and the three interrupt modes, as one function over a scratch of words, run pure or compiled."
    (example "(do (def m (first (Bytes zeros 65536))) (def c (Z80 make)) (Z80 map! c 0 4 m 0 m 0) (Z80 run! c 4) (Z80 get c (lit pc)))" "1")
    (see make) (see map!) (see run!) (see jit!))
  (static
    (method make (self . (param engine VECTOR "The engine it runs on, from (Z80 engine ...); default the plain processor's"))
      (doc "A processor as reset leaves it, with no memory: every page reads zeros until it is mapped."
        (returns LIST "The processor")
        (example "(Z80 get (Z80 make) (lit sp))" "65535"))
      (%make (if (null? engine) %plain (first engine))))
    (method program (self (param hex STRING "The program's bytes, in hex"))
      (doc "64K of zeros that starts with the bytes: memory with a program at 0, to map and run. A buffer mapped must hold every page mapped from it, 16384 bytes a page, since the processor reads and writes them unchecked."
        (returns STRING "The buffer, 65536 bytes")
        (example "(do (import x/codec/bytes) (Bytes hex (list (Z80 program \"3e2a\") 0 3)))" "\"3e2a00\""))
      (%program hex))
    (method reset! (self (param cpu LIST "A processor"))
      (doc "The processor as a reset leaves it: the program counter, I, R and the interrupt state 0, mode 0, and AF and SP all ones. The other registers, the mapping and the memory are kept."
        (returns LIST "The processor")
        (example "(do (def c (Z80 make)) (Z80 set! c (lit pc) 100) (Z80 get (Z80 reset! c) (lit pc)))" "0"))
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
        (example "(do (def rom (Z80 program \"3e2a32000076\")) (def ram (first (Bytes zeros 16384))) (def c (Z80 make)) (Z80 map! c 0 1 rom 0 ram 0) (Z80 run! c 24) (list (Z80 get c (lit a)) (Bytes hex (list ram 0 1))))" "(42 \"2a\")"))
      (%map! cpu page count read read-at write write-at))
    (method get (self (param cpu LIST "A processor")
                      (param name SYMBOL "a b c d e h l f and their alternates a2 to f2; the pairs af bc de hl and af2 bc2 de2 hl2; ix iy pc sp i r; im iff1 iff2 halted irq nmi watch vector; memptr, the chip's hidden address; tick; port, port-high or value"))
      (doc "A register, a register pair, the clock in states, or the port and value of the IN or OUT a run stopped at."
        (returns INTEGER "Its value")
        (example "(do (def c (Z80 make)) (Z80 set! c (lit hl) 4660) (list (Z80 get c (lit h)) (Z80 get c (lit l))))" "(18 52)"))
      (%get cpu name))
    (method set! (self (param cpu LIST "A processor")
                       (param name SYMBOL "As for get")
                       (param value INTEGER "The value, held to the register's width"))
      (doc "Set a register, a register pair or the clock."
        (returns ANY "Unspecified")
        (example "(do (def c (Z80 make)) (Z80 set! c (lit ix) 74565) (Z80 get c (lit ix)))" "9029"))
      (%set! cpu name value))
    (method interrupt! (self (param cpu LIST "A processor")
                             (param on BOOL "#t to hold the interrupt line, #f to let it go")
                             . (param vector INTEGER "The byte the device gives when answered, which mode 2 reads; default FF"))
      (doc "Hold the interrupt line or let it go. While it is held and interrupts are enabled the processor answers between instructions, with interrupts disabled again: RST 38 in 13 states, or in mode 2 a call through the table at I and the device's byte in 19. The line is the machine's to let go: held past the handler's EI it interrupts again."
        (returns ANY "Unspecified")
        (example "(do (def m (Z80 program \"fb0000\")) (def c (Z80 make)) (Z80 map! c 0 1 m 0 () 0) (Z80 interrupt! c #t) (Z80 run! c 9) (list (Z80 get c (lit pc)) (Z80 get c (lit tick)) (Z80 get c (lit iff1))))" "(56 21 0)"))
      (do (%poke cpu %IVEC (if (null? vector) 255 (int& (first vector) 255)))
          (%poke cpu %IRQ (if on 1 0))))
    (method nmi! (self (param cpu LIST "A processor"))
      (doc "Ask for a non-maskable interrupt: taken once, before the next instruction, as a call to 0066 in 11 states with interrupts disabled and IFF2 kept for RETN."
        (returns ANY "Unspecified")
        (example "(do (def m (first (Bytes zeros 16384))) (def c (Z80 make)) (Z80 map! c 0 1 m 0 m 0) (Z80 nmi! c) (Z80 run! c 1) (list (Z80 get c (lit pc)) (Z80 get c (lit tick))))" "(102 11)"))
      (%poke cpu %NMI 1))
    (method watch! (self (param cpu LIST "A processor"))
      (doc "Stop the next run before the first instruction that would start with interrupts enabled: run! answers enabled there, once."
        (returns ANY "Unspecified")
        (example "(do (def m (Z80 program \"00fb0000\")) (def c (Z80 make)) (Z80 map! c 0 1 m 0 () 0) (Z80 watch! c) (list (Z80 run! c 100) (Z80 get c (lit pc))))" "('enabled 3)"))
      (%poke cpu %WATCH 1))
    (method run! (self (param cpu LIST "A processor")
                       (param until INTEGER "The clock to stop at, in states"))
      (doc "Run until the clock reaches until, or an instruction asks for a port. An instruction that starts before until runs to its end, and an interrupt it leaves due is taken before the run ends. At an OUT the port is (get cpu (lit port)) and the byte (get cpu (lit value)), and the instruction is over. At an IN the instruction waits for its answer: give it with input!, then call run! again."
        (returns SYMBOL|INTEGER "limit, in or out; enabled after watch!; or the number a machine's expression left as the status")
        (example "(do (def m (Z80 program \"3e07d310\")) (def c (Z80 make)) (Z80 map! c 0 1 m 0 () 0) (list (Z80 run! c 100) (Z80 get c (lit port)) (Z80 get c (lit value)) (Z80 get c (lit tick))))" "('out 16 7 18)"))
      (%run! cpu until))
    (method input! (self (param cpu LIST "A processor") (param value INTEGER "The byte the port answers"))
      (doc "Answer the IN a run stopped at: the byte goes to the register the instruction names, with the flags IN r,(C) sets, or to memory for INI and its kin."
        (returns ANY "Unspecified")
        (example "(do (def m (Z80 program \"db4076\")) (def c (Z80 make)) (Z80 map! c 0 1 m 0 () 0) (Z80 run! c 100) (Z80 input! c 65) (Z80 get c (lit a)))" "65"))
      (%input! cpu value))
    (method engine (self (param name SYMBOL "A name of its own, which its compiled version is listed under")
                         (param words INTEGER "The scratch's length in words: (Z80 words) and the machine's own after them")
                         (param in LIST|NIL "The expression an IN evaluates, or nil for one that stops the run")
                         (param out LIST|NIL "The expression an OUT evaluates, or nil for one that stops the run"))
      (doc "A processor with a machine's ports in it. Each expression is a word form over a, the scratch's address. It finds the port's low byte in the word (Z80 word (lit port)) and its high byte in (Z80 word (lit port-high)); an OUT's byte is in (Z80 word (lit value)), and an IN leaves its answer there. To hand a port to the machine's own code it sets the word (Z80 word (lit status)) to 1 for an IN or 2 for an OUT, or to a number from 5 up that run! then answers."
        (returns VECTOR "The engine: give it to make, and to jit!")
        (example "(do (def e (Z80 engine (lit doubler) (Z80 words) (list (lit %mem-set!) (lit a) (Z80 word (lit value)) (list (lit *) 2 (list (lit %mem-ref) (lit a) (Z80 word (lit port))))) ())) (def m (Z80 program \"db1576\")) (def c (Z80 make e)) (Z80 map! c 0 1 m 0 () 0) (Z80 run! c 15) (Z80 get c (lit a)))" "42"))
      (%engine-make name words (if (null? in) %in-stop in) (if (null? out) %out-stop out)))
    (method words (self)
      (doc "How many words of the scratch are the processor's: a machine's own start here."
        (returns INTEGER "The count")
        (example "(Z80 words)" "64"))
      %words)
    (method word (self (param name SYMBOL "A name get takes other than a pair's, or status, limit, temp, temp2, read-pages or write-pages"))
      (doc "The index of a word of the scratch, for a machine's expressions and its own loop: status is why the run stops, limit the clock it stops at, and temp and temp2 are free between instructions. read-pages and write-pages are each the first of four words, a page each, holding the address that page is read or written through less the page's own start, as map! leaves them: a machine that changes its mapping thousands of times a second stores them itself, and must keep the buffers they point into."
        (returns INTEGER "The index")
        (example "(Z80 word (lit a))" "7"))
      (%word name))
    (method peek (self (param cpu LIST "A processor") (param i INTEGER "A word's index"))
      (doc "A word of the scratch."
        (returns INTEGER "The word")
        (example "(Z80 peek (Z80 make) (Z80 word (lit sp)))" "65535"))
      (%peek cpu i))
    (method poke! (self (param cpu LIST "A processor") (param i INTEGER "A word's index") (param value INTEGER "The word"))
      (doc "Set a word of the scratch."
        (returns ANY "Unspecified")
        (example "(do (def c (Z80 make)) (Z80 poke! c (Z80 word (lit a)) 9) (Z80 get c (lit a)))" "9"))
      (%poke cpu i value))
    (method scratch (self (param cpu LIST "A processor"))
      (doc "The scratch itself, a string of words, for a machine's own loop to read and write through a pointer."
        (returns STRING "The scratch")
        (example "(do (import x/core/doors ptr-ref-word str->ptr) (ptr-ref-word (str->ptr (Z80 scratch (Z80 make))) (* %word-size (Z80 word (lit sp)))))" "65535"))
      (%scratch cpu))
    (method address (self (param cpu LIST "A processor"))
      (doc "The scratch's address, the a of a machine's expressions."
        (returns INTEGER "The address")
        (sample "(Z80 address cpu)" "an integer, good while the processor is held"))
      (%addr cpu))
    (method step (self (param cpu LIST "A processor"))
      (doc "The function a run calls, as installed now: (step ADDRESS 0) runs the processor whose scratch is at ADDRESS from the limit and status words as they stand, and answers the status as a number: 0 the limit, 1 IN, 2 OUT, 4 a watch, or a machine's own. For a machine's own loop; ask again after jit!, which installs another."
        (returns CALLABLE "The function")
        (example "(do (def c (Z80 make)) (Z80 poke! c (Z80 word (lit limit)) 4) ((Z80 step c) (Z80 address c) 0) (Z80 get c (lit tick)))" "4"))
      (%e-step (%engine cpu)))
    (method jit! (self . (param engine VECTOR "An engine from (Z80 engine ...); default the plain processor's"))
      (doc "Build and adopt the engine's compiled processor (JIT; ARM64 and x86-64 backends) now, if it leaves the registers, clock and memory the pure-x one leaves. Idempotent. Answers #t when it is active, #f when unavailable: the pure-x processor carries on, the same but thousands of times slower."
        (returns BOOL "#t when the compiled processor is active")
        (sample "(Z80 jit!)" "#t once the compiled processor has proved itself on this host, #f where none can be built"))
      (%jit-try! (if (null? engine) %plain (first engine))))))

(doc (provide cpu/z80 Z80)
  (example "(do (def m (Z80 program \"3e05c60376\")) (def c (Z80 make)) (Z80 map! c 0 1 m 0 () 0) (Z80 run! c 18) (list (Z80 get c (lit a)) (Z80 get c (lit halted))))" "(8 1)")
  "The Zilog Z80 in x-lang: (Z80 make) is a processor, (Z80 map! ...) gives it memory, and (Z80 run! cpu until) runs it to a clock, stopping at each IN and OUT. One word form, run pure or compiled, with the prefixes, the index registers, the block instructions and the three interrupt modes.")

.section .text.crt0, "ax"
.global _start
.hidden _start
.hidden _mod0

_start:
    b main
    .word _mod0 - _start

_mod0:
    .ascii "MOD0"
    .word _DYNAMIC - _mod0
    .word __bss_start - _mod0
    .word __bss_end - _mod0
    .word 0
    .word 0
    .word 0

.section .text, "ax"

.global lv_svc_query_memory
.hidden lv_svc_query_memory
.type lv_svc_query_memory, %function
lv_svc_query_memory:
    str x1, [sp, #-16]!
    svc 0x06
    ldr x2, [sp], #16
    cbz x2, 1f
    str w1, [x2]
1:
    ret

.global lv_svc_map_shared_memory
.hidden lv_svc_map_shared_memory
.type lv_svc_map_shared_memory, %function
lv_svc_map_shared_memory:
    svc 0x13
    ret

.global lv_svc_get_info
.hidden lv_svc_get_info
.type lv_svc_get_info, %function
lv_svc_get_info:
    str x0, [sp, #-16]!
    svc 0x29
    ldr x2, [sp], #16
    cbz x2, 1f
    str x1, [x2]
1:
    ret

.global lv_svc_connect_probe
.hidden lv_svc_connect_probe
.type lv_svc_connect_probe, %function
lv_svc_connect_probe:
    str x0, [sp, #-16]!
    svc 0x1f
    ldr x2, [sp], #16
    str w1, [x2]
    ret

.global lv_svc_send_probe
.hidden lv_svc_send_probe
.type lv_svc_send_probe, %function
lv_svc_send_probe:
    svc 0x21
    ret

.global lv_svc_close_probe
.hidden lv_svc_close_probe
.type lv_svc_close_probe, %function
lv_svc_close_probe:
    svc 0x16
    ret

.balign 8
.global lv_tramp_gnw
.hidden lv_tramp_gnw
lv_tramp_gnw:
    nop
    nop
    nop
    nop
    nop
    nop
    nop
    nop
    nop
    nop

.balign 8
.global lv_tramp_nvn
.hidden lv_tramp_nvn
lv_tramp_nvn:
    nop
    nop
    nop
    nop
    nop
    nop
    nop
    nop
    nop
    nop

.balign 8
.global lv_tramp_cl
.hidden lv_tramp_cl
lv_tramp_cl:
    nop
    nop
    nop
    nop
    nop
    nop
    nop
    nop
    nop
    nop

.balign 8
.global lv_tramp_cl4
.hidden lv_tramp_cl4
lv_tramp_cl4:
    nop
    nop
    nop
    nop
    nop
    nop
    nop
    nop
    nop
    nop

.balign 8
.global lv_tramp_slp
.hidden lv_tramp_slp
lv_tramp_slp:
    nop
    nop
    nop
    nop
    nop
    nop
    nop
    nop
    nop
    nop

.balign 8
.global lv_tramp_main
.hidden lv_tramp_main
lv_tramp_main:
    nop
    nop
    nop
    nop
    nop
    nop
    nop
    nop
    nop
    nop

.balign 8
.global lv_tramp_vii
.hidden lv_tramp_vii
lv_tramp_vii:
    nop
    nop
    nop
    nop
    nop
    nop
    nop
    nop
    nop
    nop

.balign 8
.global lv_tramp_dsp
.hidden lv_tramp_dsp
lv_tramp_dsp:
    nop
    nop
    nop
    nop
    nop
    nop
    nop
    nop
    nop
    nop

.global lv_flush_icache
.hidden lv_flush_icache
.type lv_flush_icache, %function
lv_flush_icache:
    add x1, x0, x1
    bic x2, x0, #63
1:
    cmp x2, x1
    b.hs 2f
    dc cvau, x2
    add x2, x2, #64
    b 1b
2:
    dsb ish
    bic x2, x0, #63
3:
    cmp x2, x1
    b.hs 4f
    ic ivau, x2
    add x2, x2, #64
    b 3b
4:
    dsb ish
    isb
    ret

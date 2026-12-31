/// #3413: known answers, made with the assembler of Apple's developer tools, not with ours. The instruction lies at
/// 0x100000000. For each form its lowest and highest values and one between.
enum InstructionEncoderAnswers {
    static let rows: [(UInt32, String)] = text.split(separator: "\n").compactMap { row in
        UInt32(row.prefix(8), radix: 16).map { ($0, String(row.dropFirst(9))) }
    }

    private static let text = """
        d503201f nop
        d65f03c0 ret
        d65f0000 ret x0
        d65f03c0 ret x30
        d65f01e0 ret x15
        d61f0000 br x0
        d61f03c0 br x30
        d61f0200 br x16
        d63f0000 blr x0
        d63f03c0 blr x30
        d63f0100 blr x8
        16000000 b 0xf8000000
        15ffffff b 0x107fffffc
        14000002 b 0x100000008
        96000000 bl 0xf8000000
        95ffffff bl 0x107fffffc
        97ffffff bl 0xfffffffc
        54800000 b.eq 0xfff00000
        547fffee b.al 0x1000ffffc
        54000041 b.ne 0x100000008
        b4800000 cbz x0, 0xfff00000
        347ffffe cbz w30, 0x1000ffffc
        b400005f cbz xzr, 0x100000008
        35800000 cbnz w0, 0xfff00000
        b57ffffe cbnz x30, 0x1000ffffc
        35000009 cbnz w9, 0x100000000
        36040000 tbz w0, #0, 0xffff8000
        b6fbfffe tbz x30, #63, 0x100007ffc
        36f80043 tbz x3, #31, 0x100000008
        37040000 tbnz w0, #0, 0xffff8000
        b7fbfffe tbnz x30, #63, 0x100007ffc
        b7000043 tbnz x3, #32, 0x100000008
        10800000 adr x0, 0xfff00000
        707ffffe adr x30, 0x1000fffff
        30000007 adr x7, 0x100000001
        90800000 adrp x0, 0x0
        f07ffffe adrp x30, 0x1fffff000
        b0000007 adrp x7, 0x100001000
        d2800000 mov x0, #0
        d29ffffe mov x30, #0xffff
        d2a00020 mov x0, #0x10000
        d2ffffe1 mov x1, #0xffff000000000000
        92800000 mov x0, #-1
        929fffe0 mov x0, #-65536
        92800000 mov x0, #0xffffffffffffffff
        92ffffe0 mov x0, #0xffffffffffff
        d2f00000 mov x0, #-0x8000000000000000
        52800000 mov w0, #0
        52800c83 mov w3, #100
        12800000 mov w0, #0xffffffff
        12800000 mov w0, #-1
        52bfffe0 mov w0, #0xffff0000
        52b00000 mov w0, #-0x80000000
        129db960 mov w0, #0xffff1234
        b200f3e0 mov x0, #0x5555555555555555
        b2009fe0 mov x0, #0xff00ff00ff00ff
        3200f3e5 mov w5, #0x55555555
        32183fe5 mov w5, #0xffff00
        aa1e03e0 mov x0, x30
        2a1f03e0 mov w0, wzr
        aa0803e7 mov x7, x8
        910003fd mov x29, sp
        910003bf mov sp, x29
        1100007f mov wsp, w3
        d2800000 movz x0, #0
        d2fffffe movz x30, #0xffff, lsl #48
        52a00024 movz w4, #1, lsl #16
        d2a00000 movz x0, #0, lsl #16
        92800000 movn x0, #0
        92fffffe movn x30, #0xffff, lsl #48
        129fffe4 movn w4, #0xffff
        12bfffe4 movn w4, #0xffff, lsl #16
        f2800000 movk x0, #0
        f2fffffe movk x30, #0xffff, lsl #48
        72a24684 movk w4, #0x1234, lsl #16
        91000000 add x0, x0, #0
        913ffffe add x30, sp, #4095
        11004083 add w3, w4, #16
        917fffff add sp, sp, #0xfff000
        91400441 add x1, x2, #1, lsl #12
        d1001420 add x0, x1, #-5
        b1000000 adds x0, x0, #0
        b13fffff adds xzr, sp, #4095
        31400483 adds w3, w4, #0x1000
        d1000000 sub x0, x0, #0
        d17fffff sub sp, sp, #0xfff, lsl #12
        51004083 sub w3, w4, #16
        f1000000 subs x0, x0, #0
        717fffff subs wzr, wsp, #0xfff000
        71000483 subs w3, w4, #1
        f100001f cmp x0, #0
        f17fffff cmp sp, #0xfff000
        7101907f cmp w3, #100
        3101907f cmp w3, #-100
        b100001f cmn x0, #0
        313fffff cmn wsp, #4095
        3100047f cmn w3, #1
        8b000000 add x0, x0, x0
        8b9ffffe add x30, xzr, xzr, asr #63
        0b050883 add w3, w4, w5, lsl #2
        ab000000 adds x0, x0, x0
        2b5f7ffe adds w30, wzr, wzr, lsr #31
        ab050083 adds x3, x4, x5
        cb000000 sub x0, x0, x0
        cb9fffde sub x30, x30, xzr, asr #63
        4b050083 sub w3, w4, w5
        eb000000 subs x0, x0, x0
        6b5f7fde subs w30, w30, wzr, lsr #31
        eb050483 subs x3, x4, x5, lsl #1
        eb00001f cmp x0, x0
        6b9f7fdf cmp w30, wzr, asr #31
        eb04007f cmp x3, x4
        ab00001f cmn x0, x0
        2b9f7fdf cmn w30, wzr, asr #31
        ab04007f cmn x3, x4
        cb0003e0 neg x0, x0
        4b9f7ffe neg w30, wzr, asr #31
        cb0403e3 neg x3, x4
        eb0003e0 negs x0, x0
        6b040fe3 negs w3, w4, lsl #3
        8a000000 and x0, x0, x0
        8adffffe and x30, xzr, xzr, ror #63
        0a050083 and w3, w4, w5
        ea000000 ands x0, x0, x0
        6adf7ffe ands w30, wzr, wzr, ror #31
        aa000000 orr x0, x0, x0
        aadfffdf orr xzr, x30, xzr, ror #63
        2a052083 orr w3, w4, w5, lsl #8
        aa0403e3 orr x3, xzr, x4
        ca000000 eor x0, x0, x0
        cadfffdf eor xzr, x30, xzr, ror #63
        4a050083 eor w3, w4, w5
        ea00001f tst x0, x0
        6adf7fdf tst w30, wzr, ror #31
        ea04007f tst x3, x4
        9b007c00 mul x0, x0, x0
        9b1f7ffe mul x30, xzr, xzr
        1b057c83 mul w3, w4, w5
        f9400000 ldr x0, [x0]
        f97ffffe ldr x30, [sp, #32760]
        f9400883 ldr x3, [x4, #16]
        b9400000 ldr w0, [x0]
        b97ffffe ldr w30, [sp, #16380]
        b940049f ldr wzr, [x4, #4]
        bd400000 ldr s0, [x0]
        bd7fffff ldr s31, [sp, #16380]
        fd400000 ldr d0, [x0]
        fd7fffff ldr d31, [sp, #32760]
        f9000000 str x0, [x0]
        f93fffff str xzr, [sp, #32760]
        f9000883 str x3, [x4, #16]
        b9000000 str w0, [x0]
        b93ffffe str w30, [sp, #16380]
        bd000000 str s0, [x0]
        bd3fffff str s31, [sp, #16380]
        fd000400 str d0, [x0, #8]
        fd3fffff str d31, [sp, #32760]
        39400000 ldrb w0, [x0]
        397ffffe ldrb w30, [sp, #4095]
        39401c83 ldrb w3, [x4, #7]
        39000000 strb w0, [x0]
        393fffff strb wzr, [sp, #4095]
        39001c83 strb w3, [x4, #7]
        79400000 ldrh w0, [x0]
        797ffffe ldrh w30, [sp, #8190]
        79400c83 ldrh w3, [x4, #6]
        79000000 strh w0, [x0]
        793fffff strh wzr, [sp, #8190]
        79000c83 strh w3, [x4, #6]
        b9800000 ldrsw x0, [x0]
        b9bffffe ldrsw x30, [sp, #16380]
        b9800883 ldrsw x3, [x4, #8]
        f8500020 ldr x0, [x1, #-256]
        f84ff020 ldr x0, [x1, #255]
        fc1f8020 str d0, [x1, #-8]
        385ff020 ldrb w0, [x1, #-1]
        78001020 strh w0, [x1, #1]
        b89fc020 ldrsw x0, [x1, #-4]
        f8500000 ldur x0, [x0, #-256]
        b84ff3fe ldur w30, [sp, #255]
        bc408083 ldur s3, [x4, #8]
        fc400083 ldur d3, [x4]
        f8100000 stur x0, [x0, #-256]
        b80ff3ff stur wzr, [sp, #255]
        fc008083 stur d3, [x4, #8]
        38408083 ldurb w3, [x4, #8]
        38008083 sturb w3, [x4, #8]
        78408083 ldurh w3, [x4, #8]
        78008083 sturh w3, [x4, #8]
        b8808083 ldursw x3, [x4, #8]
        f8500c20 ldr x0, [x1, #-256]!
        b84ffffe ldr w30, [sp, #255]!
        38401c83 ldrb w3, [x4, #1]!
        f8100c20 str x0, [x1, #-256]!
        fc0fffff str d31, [sp, #255]!
        f8000c83 str x3, [x4, #0]!
        f8500420 ldr x0, [x1], #-256
        b84ff7fe ldr w30, [sp], #255
        b8804483 ldrsw x3, [x4], #4
        f8100420 str x0, [x1], #-256
        bc0ff7ff str s31, [sp], #255
        78002483 strh w3, [x4], #2
        f8606800 ldr x0, [x0, x0]
        f87f7bfe ldr x30, [sp, xzr, lsl #3]
        b8654883 ldr w3, [x4, w5, uxtw]
        bc655883 ldr s3, [x4, w5, uxtw #2]
        fc65d883 ldr d3, [x4, w5, sxtw #3]
        3865c883 ldrb w3, [x4, w5, sxtw]
        78657883 ldrh w3, [x4, x5, lsl #1]
        b8a57883 ldrsw x3, [x4, x5, lsl #2]
        f8206800 str x0, [x0, x0]
        f83ffbff str xzr, [sp, xzr, sxtx #3]
        38256883 strb w3, [x4, x5]
        7825e883 strh w3, [x4, x5, sxtx]
        a9600440 ldp x0, x1, [x2, #-512]
        a95ffffe ldp x30, xzr, [sp, #504]
        a8c17bfd ldp x29, x30, [sp], #16
        29600440 ldp w0, w1, [x2, #-256]
        295ffffe ldp w30, wzr, [sp, #252]
        2de00440 ldp s0, s1, [x2, #-256]!
        6cdffffe ldp d30, d31, [sp], #504
        a9200440 stp x0, x1, [x2, #-512]
        a91ffffe stp x30, xzr, [sp, #504]
        a9bf7bfd stp x29, x30, [sp, #-16]!
        29000040 stp w0, w0, [x2]
        2c9f8440 stp s0, s1, [x2], #252
        6d0227e8 stp d8, d9, [sp, #32]
        1e201000 fmov s0, #2.0
        1e3ff01f fmov s31, #-1.9375
        1e6e1003 fmov d3, #1.0
        1e681000 fmov d0, #0.125
        1e67f000 fmov d0, #31.0
        1e783000 fmov d0, #-0.1328125
        1e204000 fmov s0, s0
        1e2043ff fmov s31, s31
        1e604083 fmov d3, d4
        1e260000 fmov w0, s0
        1e2603ff fmov wzr, s31
        9e660083 fmov x3, d4
        1e270000 fmov s0, w0
        1e2703ff fmov s31, wzr
        9e670083 fmov d3, x4
        1e202800 fadd s0, s0, s0
        1e7f2bff fadd d31, d31, d31
        1e252883 fadd s3, s4, s5
        1e203800 fsub s0, s0, s0
        1e7f3bff fsub d31, d31, d31
        1e653883 fsub d3, d4, d5
        1e200800 fmul s0, s0, s0
        1e7f0bff fmul d31, d31, d31
        1e250883 fmul s3, s4, s5
        1e201800 fdiv s0, s0, s0
        1e7f1bff fdiv d31, d31, d31
        1e651883 fdiv d3, d4, d5
        """
}

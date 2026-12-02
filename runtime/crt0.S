# crt0.S - Cpu0 用のスタートアップコード
#
# Cpu0 はリセットされると 0 番地から実行を始める。0〜12 番地は
# 「ベクタテーブル」で、リセットや割り込みのときの飛び先を並べておく場所。
# リンカスクリプト (cpu0.ld) が、このファイルの .text.start セクションを
# 必ずメモリの先頭に置く。
#
# リセット後の処理:
#   1. スタックポインタを設定する (リセット直後は不定)
#   2. .bss (初期値を持たないグローバル変数) を 0 で埋める
#      (何も書かれていないメモリは 0 ではなく 0xff で埋まっている)
#   3. main を呼ぶ
#   4. main の戻り値を引数にして exit を呼ぶ
#
# 遅延スロットに注意: jmp 以外の分岐命令 (jsub, beq, ret など) は、
# 分岐する前に「次の 1 命令」を実行する。手書きのアセンブリでは、
# その位置に自分で nop を置く必要がある。

        .section .text.start, "ax", @progbits
        .globl  _start
        .type   _start, @function
_start:
        jmp     .Lreset         # 0x00: リセット
        jmp     .Lhang          # 0x04: アボート
        jmp     .Lhang          # 0x08: 割り込み
        jmp     .Lhang          # 0x0c: エラー

.Lreset:
        # 1. sp = __stack_top (シンボルはリンカスクリプトが定義する)
        lui     $sp, %hi(__stack_top)
        ori     $sp, $sp, %lo(__stack_top)

        # 2. .bss を 0 で埋める: for (p = __bss_start; p != __bss_end; p += 4)
        lui     $a0, %hi(__bss_start)
        ori     $a0, $a0, %lo(__bss_start)
        lui     $a1, %hi(__bss_end)
        ori     $a1, $a1, %lo(__bss_end)
.Lclear_bss:
        beq     $a0, $a1, .Lcall_main
        nop                     # 遅延スロット
        st      $zero, 0($a0)
        addiu   $a0, $a0, 4
        jmp     .Lclear_bss     # jmp には遅延スロットが無い

.Lcall_main:
        # 3. main(0, NULL)
        addu    $a0, $zero, $zero
        addu    $a1, $zero, $zero
        jsub    main
        nop

        # 4. exit(main の戻り値)
        addu    $a0, $v0, $zero
        jsub    exit
        nop

.Lhang:
        jmp     .Lhang
        .size   _start, .-_start

# void __cpu0_halt(int status) - プログラムを終了する。
#
# Cpu0 には停止命令が無い。Verilog 実装では「負のアドレスへ分岐したら
# シミュレーション終了」と決められているので、-1 番地へ ret する。
# (リセット直後の lr が -1 なのも同じ仕組みで、最初の関数から ret すると
#  終了する。ここでは lr が既に上書きされているので作り直す)
# cpu0sim はこのときの v0 を終了コードとして返す。
        .text
        .globl  __cpu0_halt
        .type   __cpu0_halt, @function
__cpu0_halt:
        addu    $v0, $a0, $zero
        addiu   $lr, $zero, -1
        ret     $lr
        nop
        .size   __cpu0_halt, .-__cpu0_halt

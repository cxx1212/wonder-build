# Super Mario Bros. Wonder (010015100B514000): the rewriter's patches of this game's own builds. dm/tools/patch_nso.py loads every profile's patches.py and applies those of a module's NSO build ID;
# CUTS, OBS and FRAME_STEP as described there ("Registered patches"). Patches of Nintendo SDK module builds are in dm/tools/sdk_patches.py
import struct
from nso_asm import ADDI, ADRP, B, LDRX

# Super Mario Bros. Wonder 1.2.1 (v327680): the frame step, the render scale with the game's dynamic resolution, and a picture of a wider
# screen's own shape (DM_SCREEN_ASPECT above 16:9, loader.c's wide shape). The game's sizes are immediates: the window size the entry
# builds (main+0x5b7f04, 1920x1080, through the entry context +0x9c into the window creation main+0x5bb720), the framework's size
# pairs (main+0x69b190: output 1920x1080, handheld 1280x720 twice; a second copy main+0x6584e8; the render descriptor defaults
# main+0x69b634, 1280x720), and the float pair (1280.0, 720.0) the entry passes to the window creation (main+0x5b7ff0). Each width
# becomes the host's when it set one (state +0xa0 u32 output width, +0xac u32 handheld width, +0xb0 float handheld width; 0 = the
# game's own). The heights stay 1080 / 720, so the 3D views widen and the layout space (1920x1080 in the layout files) is centred in
# the wider output; the HUD follows through wide_calc below. A render pass setup (main+0x7718dc) refuses a size over 1920x1080
# silently; its width cap takes the host's width too. x16 is free at every size site (entry and constructor code after calls).
def frame_step(ctx):
    here, emit, fs_site, fs_put, FS_STATE_OFF = ctx.here, ctx.emit, ctx.site, ctx.put, ctx.state
    # The frame step. The framework's interval update (main+0xcfd24) times the frame, picks a present interval of 1 or 2 (its candidate
    # clamped by the fields at +0x248 / +0x24c, stepped up after overruns and down after a countdown) and applies it at main+0xcfdc0:
    # the interval to +0x260, to the presentation object (+0x140 -> +0x58, then its virtual call with the interval), and as the game's
    # time step (the float at main+0x36ceff0 is (float)interval). The stub at the apply block's first load replaces the interval with
    # the host's step and writes it where the apply block reads it (+0x260, and +0x268, the current interval the next frame compares
    # against, so the game's own counters stay coherent), so presentation and time step agree. x16 / x17 are free there (x19 is the
    # framework, w20 the interval)
    fs_site(0xcfdc4, '68a240f9')
    start = here(); emit(ADRP(16, here(), FS_STATE_OFF))
    for w in (0xb9400211,   # ldr w17,[x16]          target fps (0 = off)
              0x34000131,   # cbz w17,orig (+14)
              0xb9402211,   # ldr w17,[x16,#0x20]    step in vsyncs
              0x340000f1,   # cbz w17,orig (+11)
              0x2a1103f4,   # mov w20,w17
              0xb9026274,   # str w20,[x19,#0x260]   the interval the apply block reads
              0xb9026a74,   # str w20,[x19,#0x268]   the current interval
              0xf9401a11,   # ldr x17,[x16,#0x30]
              0x8b342231,   # add x17,x17,w20,uxtw
              0xf9001a11,   # str x17,[x16,#0x30]    vsyncs stepped
              0xf940a268):  # orig: ldr x8,[x19,#0x140]
        emit(w)
    emit(B(here(), 0xcfdc8))
    fs_put(0xcfdc4, [B(0xcfdc4, start)], 'interval apply: the host\'s step (state page target fps; 0 = the game\'s interval)')
    ctx.step_max = 2   # the game's interval logic stops at 2 (its candidate is clamped to the field at +0x24c, and 1/2 is all a session shows)
    # The render scale and the game's dynamic resolution (state +0x10 float render scale, +0x40 dynamic on/off; DM_RENDER_SCALE /
    # DM_DYNAMIC_RESOLUTION). The render pass setup (main+0x7718dc) takes the pass size (its x3: +8 width, +0xc height, the size the
    # game's dynamic resolution scaled) over the viewport size (its x2: u16s at +0x30 / +0x32, the full output), and from the result
    # (w26 x w25 at main+0x771974) sizes the render target, the viewport and the projection rect. A scale below 1.0 fixes the size at
    # that fraction of the full output; 1.0 with dynamic resolution on keeps the game's size, with it off the full output. Only a pass
    # of the screen's own shape is scaled (the 3D views; captures and the HUD keep their sizes). x16, w17 and s0-s3 are dead there
    # (s0 / s1 are loaded after the site)
    fs_site(0x771974, '1a118a1a')
    start = here(); emit(0x1a8a111a)   # csel w26,w8,w10,ne (the original: the pass size, else the viewport's)
    emit(ADRP(16, here(), FS_STATE_OFF))
    for w in (0x34000519,   # cbz w25,back (+31)
              0x340004fa,   # cbz w26,back (+29)
              0xbd401100,   # ldr s0,[x16,#0x10]      render scale
              0x1e202008,   # fcmp s0,#0.0
              0x5400048d,   # b.le back (+26)         not set
              0xbd405a01,   # ldr s1,[x16,#0x58]      the screen's ratio (0 = 16:9)
              0x1e202028,   # fcmp s1,#0.0
              0x5400008c,   # b.gt have_r (+4)
              0x5291c731,   # mov w17,#0x8e39
              0x72a7fc71,   # movk w17,#0x3fe3,lsl#16   16/9
              0x1e270221,   # fmov s1,w17
              0x1e220342,   # have_r: scvtf s2,w26
              0x1e220323,   # scvtf s3,w25
              0x1e231842,   # fdiv s2,s2,s3
              0x1e213842,   # fsub s2,s2,s1
              0x1e20c042,   # fabs s2,s2
              0x529851f1,   # mov w17,#0xc28f
              0x72a79eb1,   # movk w17,#0x3cf5,lsl#16   0.03
              0x1e270223,   # fmov s3,w17
              0x1e232040,   # fcmp s2,s3
              0x5400028a,   # b.ge back (+20)         not the screen's shape
              0x1e2e1003,   # fmov s3,#1.0
              0x1e232000,   # fcmp s0,s3
              0x540000c1,   # b.ne scale (+4)
              0xb9404211,   # ldr w17,[x16,#0x40]     dynamic resolution
              0x350001f1,   # cbnz w17,back (+2)      on: the game's size
              0x2a0a03fa,   # mov w26,w10             off: the full output
              0x2a0b03f9,   # mov w25,w11
              0x1400000c,   # b back (+11)
              0x1e220142,   # scale: scvtf s2,w10
              0x1e200842,   # fmul s2,s2,s0
              0x1e38005a,   # fcvtzs w26,s2
              0x52800031,   # mov w17,#1
              0x6b11035f,   # cmp w26,w17
              0x1a9ab23a,   # csel w26,w17,w26,lt
              0x1e220162,   # scvtf s2,w11
              0x1e200842,   # fmul s2,s2,s0
              0x1e380059,   # fcvtzs w25,s2
              0x6b11033f,   # cmp w25,w17
              0x1a99b239):  # csel w25,w17,w25,lt
        emit(w)
    emit(B(here(), 0x771978))   # back
    fs_put(0x771974, [B(0x771974, start)], 'render pass size: the host render scale, else the game\'s dynamic resolution or the full output (DM_RENDER_SCALE / DM_DYNAMIC_RESOLUTION)')
    ctx.render_scale = 1; ctx.capabilities.add('DYNAMIC_RESOLUTION')
    # The wider screen's sizes (above). Each stub runs the original instruction, then takes the host's width when one is set
    def wider(site, orig, load, apply, why):
        fs_site(site, orig)
        start = here(); emit(struct.unpack('<I', bytes.fromhex(orig))[0])   # the original instruction
        emit(ADRP(16, here(), FS_STATE_OFF))
        for w in (load, 0x34000050, apply):   # ldr w16,[x16,#off]; cbz w16,+8 (0: the game's width); the host's width
            emit(w)
        emit(B(here(), site + 4))
        fs_put(site, [B(site, start)], why)
    OUT, HHW, HHF = 0xb940a210, 0xb940ae10, 0xb940b210   # ldr w16,[x16,#0xa0] / #0xac / #0xb0
    HI8, LO8, W8, W9 = 0xb3607e08, 0xb3407e08, 0x2a1003e8, 0x2a1003e9   # bfi x8,x16,#32,#32 (the pair's width); bfi x8,x16,#0,#32 (the float pair's width); mov w8,w16; mov w9,w16
    for site, orig, load, apply, why in (
            (0x5b7f04, '08f0c0f2', OUT, HI8, 'window size at the entry: 1920x1080 → the host\'s width'),
            (0x5b7ff0, '8886e8f2', HHF, LO8, 'the entry\'s (1280.0, 720.0) pair for the window creation → the host\'s handheld width'),
            (0x69b190, '08f080d2', OUT, W8, 'framework output size 1920x1080 → the host\'s width'),
            (0x69b19c, '08a080d2', HHW, W8, 'framework handheld size 1280x720 → the host\'s handheld width'),
            (0x6584e8, '08f080d2', OUT, W8, 'framework output size (second copy) → the host\'s width'),
            (0x658504, '08a080d2', HHW, W8, 'framework handheld size (second copy) → the host\'s handheld width'),
            (0x69b634, '09a080d2', HHW, W9, 'render descriptor default sizes 1280x720 → the host\'s handheld width')):
        wider(site, orig, load, apply, why)
    # The render pass setup's width cap (1920): the host's width instead, so a wider pass is not refused silently. x16 is free (the
    # function's entry; x3 is the size)
    fs_site(0x771900, '1f011e71')
    start = here(); emit(ADRP(16, here(), FS_STATE_OFF))
    for w in (0xb940a210,   # ldr w16,[x16,#0xa0]     the host's output width
              0x34000070,   # cbz w16,orig (+14)      0: the game's cap
              0x6b10011f,   # cmp w8,w16
              0x14000002,   # b +8 (to the height check)
              0x711e011f):  # orig: cmp w8,#0x780
        emit(w)
    emit(B(here(), 0x771904))
    fs_put(0x771900, [B(0x771900, start)], 'render pass width cap: the host\'s output width (0 = 1920)')
    # The field of view: sead::PerspectiveProjection (fovy +0xa0, sin / cos / tan of half of it +0xa4 / +0xa8 / +0xac, aspect +0xb0)
    # takes its aspect from a view description (+0x58) where its fovy is set (main+0x1b6d768, main+0x172f9e4). A view of the screen's
    # 16:9 takes the wider screen's ratio instead, so it keeps its vertical angle and shows more at the sides; the stored aspect is
    # the one the matrix and the frustum corners derive from, so culling follows. Views of another ratio (shadow maps, captures)
    # keep theirs. State +0x58 float screen ratio, +0x60 float tolerance (DM_SCREEN_FOV=off makes it negative: no view matches),
    # +0x74 float 16/9. x16 and s1-s3 are free at both sites (the aspect is stored next)
    def aspect(site, orig):
        fs_site(site, orig)
        start = here(); emit(struct.unpack('<I', bytes.fromhex(orig))[0])   # ldr s0,[x?,#0x58]   this view's ratio
        emit(ADRP(16, here(), FS_STATE_OFF))
        for w in (0xb940a210,   # ldr w16,[x16,#0xa0]     the wide output width
                  0x34000170,   # cbz w16,back (+14)      not the wider shape
                  0xbd405a01,   # ldr s1,[x16,#0x58]      the screen's ratio
                  0x1e202028,   # fcmp s1,#0.0
                  0x5400010d,   # b.le back (+11)
                  0xbd407a02,   # ldr s2,[x16,#0x74]      16/9
                  0x1e223802,   # fsub s2,s0,s2
                  0x1e20c042,   # fabs s2,s2
                  0xbd406003,   # ldr s3,[x16,#0x60]      tolerance
                  0x1e232040,   # fcmp s2,s3
                  0x5400004a,   # b.ge back (+2)          not a 16:9 view
                  0x1e204020):  # fmov s0,s1
            emit(w)
        emit(B(here(), site + 4))   # back
        fs_put(site, [B(site, start)], 'PerspectiveProjection aspect: a 16:9 view takes the wider screen\'s ratio')
    aspect(0x1b6d768, '605a40bd'); aspect(0x172f9e4, '805a40bd')
    # The HUD at the wider edges (wide_anchor.c): wide_calc runs where a pane's global matrix has just been computed and before its
    # children's are. The library computes matrices in two walks (main+0x10a9770, entered from Layout::Calculate main+0x109a008, and
    # main+0x7fbd0, the panes' CalculateMtx slot), both through the matrix computation main+0x10a8b18; the second also writes the
    # matrix itself for panes with a user matrix (flags +0x58 bit 5, main+0x7fca0). One hook at each computation's return: in the
    # first walk the return joins the not-computed paths, so the hook repeats its condition (the force flag w23 bit 0, flags bit 6);
    # in the second the user-matrix return joins the bit-6 skip, told apart by bit 5 (w8, kept over the call). x0-x17 and the
    # caller-saved vector registers are free at all three (a call just returned; x19-x23 hold the pane, the arguments and the flags)
    ANCHOR_WORDS = (
        '282040b988000034200040bd0820201e41000054c0035fd6015040bd027040bd2308221e2188221e6820201e214c231e081440f9098000911f0109eb'
        '60000054231040bd23000014035440bd048440bd6308241e64c0201e231040bd2020231e0889a8520501271e88a4251e2b030054241840bd2020241e'
        'c8020054047c40bd85c0201e0844a8520601271ea020261e05020054058c40bda5c0201e0601271ea020261e650100544820201e20010054089ea852'
        '0301271e2020231e250600540310201e0004031f0018211e2e0000142020231e8b010054017c40bd21c0201e0844a8520201271e2020221ec5000054'
        '018c40bd21c0201e0201271e2020221ea4f8ff540108462d4208221e2108011f02102a1e2020221eedf7ff54090c40f9a9f7ffb40803805201102a1e'
        '2a0d40f92a0100b4220d462d6308231e420c021f4020211e8cf6ff54e9030aaa08050071e1feff54017c40bd22c0201e230840bd4020231e8bf5ff54'
        '0240211e2820201e00cc221e2028201e007c00bdc0035fd6200440bd014047fc0160016e4104046e81041c6e2090804f001c803dc0035fd6'
    )
    anchor_code = here(); hx = ''.join(ANCHOR_WORDS)
    for i in range(0, len(hx), 8):
        emit(int(hx[i:i + 8], 16))
    # the first walk (x20 = the pane, x19 = the draw info, w23 = the force flag | the pane's dirty bit)
    fs_site(0x10a97b4, '961640f9')
    start = here()
    for w in (0x360000f7,   # tbz w23,#0,skip (+9)    the matrix was not computed
              0x39416288,   # ldrb w8,[x20,#0x58]
              0x373000a8,   # tbnz w8,#6,skip (+7)
              0xaa1403e0):  # mov x0,x20
        emit(w)
    emit(ADRP(1, here(), FS_STATE_OFF)); emit(0x91020021)   # x1 = state + 0x80
    emit(B(here(), anchor_code) | 0x80000000)   # bl wide_calc
    emit(0xf9401696)   # skip: ldr x22,[x20,#0x28] (the original)
    emit(B(here(), 0x10a97b8))
    fs_put(0x10a97b4, [B(0x10a97b4, start)], 'Pane matrix walk: a HUD widget at the edge moved to the wider screen\'s edge with its children, full-screen backgrounds stretched (wide_anchor.c)')
    # the second walk, the matrix computation's return (x19 = the pane)
    fs_site(0x7fc80, '68624139')
    start = here(); emit(0xaa1303e0)   # mov x0,x19
    emit(ADRP(1, here(), FS_STATE_OFF)); emit(0x91020021)
    emit(B(here(), anchor_code) | 0x80000000)   # bl wide_calc
    emit(0x39416268)   # ldrb w8,[x19,#0x58] (the original)
    emit(B(here(), 0x7fc84))
    fs_put(0x7fc80, [B(0x7fc80, start)], 'Pane CalculateMtx: the wider screen\'s HUD (wide_anchor.c)')
    # the second walk, the user-matrix return (w8 = the pane's flags, read next for its children flag)
    fs_site(0x7fd20, '36008052')
    start = here()
    for w in (0x37300108,   # tbnz w8,#6,skip (+14)   the matrix was not computed
              0x362800e8,   # tbz w8,#5,skip (+12)    not the user-matrix path
              0xb9ffe3e8,   # str w8,[sp,#-16]!
              0xaa1303e0):  # mov x0,x19
        emit(w)
    emit(ADRP(1, here(), FS_STATE_OFF)); emit(0x91020021)
    emit(B(here(), anchor_code) | 0x80000000)   # bl wide_calc
    for w in (0xb84103e8,   # ldr w8,[sp],#16
              0x52800036):  # skip: mov w22,#1 (the original)
        emit(w)
    emit(B(here(), 0x7fd24))
    fs_put(0x7fd20, [B(0x7fd20, start)], 'Pane CalculateMtx, user matrix: the wider screen\'s HUD (wide_anchor.c)')
    ctx.capabilities.add('SCREEN_ASPECT'); ctx.capabilities.add('WONDER_CHEATS')


FRAME_STEP = {'ff773e90972d544eb79406eaa65396d5': frame_step}

# How general each patch is and could be (dm/tools/docs_patches.py "Binding", listed in docs/agents/game-patches.md): what, its binding now, the loosest it could have (goal),
# purpose, why; blocked or kept: why the gap stays open (cannot close yet, or left open on purpose); checked: what was checked on game files (else a judgement)
BINDING = [
    {'what': 'frame step, render scale and the wider screen shape (interval apply, render pass size, entry and framework sizes, projection aspect, HUD anchor)', 'now': 'build', 'goal': 'game', 'purpose': 'frame rate',
     'why': "the game's own frame, render and layout code in this build; the frame-step state page and the wider screen shape are general. EPD's engine siblings share the layout library's shape but not these sites",
     'kept': 'convert to function-matched cuts when a new build appears; 1.2.1 is the current build'},
]

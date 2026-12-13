# Super Mario Bros. Wonder (010015100B514000): the rewriter's patches of this game's own builds. dm/tools/patch_nso.py loads every profile's patches.py and applies those of a module's NSO build ID;
# CUTS, OBS and FRAME_STEP as described there ("Registered patches"). Patches of Nintendo SDK module builds are in dm/tools/sdk_patches.py; this profile's STUBS below patch its sdk build's display-size
# constants for the wider screen (the host writes their replacement values into a slot block in the writable page after the key page, named by the WIDEN_SLOTS fixup)
import struct
from nso_asm import ADRP, B

# Stub assembly helpers. Hand-written instruction words caused the first wide build's crash and three silent misreads (a byte-reversed
# anchor block, LDR encodings with the wrong base register and offset), so every stub below is assembled from named encoders and
# labels, and the build's acceptance check disassembles the patched output stub by stub
def LDRW(t, n, off): return 0xB9400000 | ((off // 4) << 10) | (n << 5) | t          # ldr wt,[xn,#off]
def LDRS(t, n, off): return 0xBD400000 | ((off // 4) << 10) | (n << 5) | t          # ldr st,[xn,#off]
def CBZW(t, frm, to): return 0x34000000 | ((((to - frm) // 4) & 0x7FFFF) << 5) | t  # cbz wt,to
def BCOND(cond, frm, to): return 0x54000000 | ((((to - frm) // 4) & 0x7FFFF) << 5) | cond   # b.cond to (eq 0, ne 1, hi 8, ls 9, ge 10, lt 11, gt 12, le 13)
def FCMP0(s): return 0x1E202008 | (s << 5)                                          # fcmp ss,#0.0
def FCMPR(a, b): return 0x1E202000 | (b << 16) | (a << 5)                           # fcmp sa,sb
def FMUL(d, a, b): return 0x1E200800 | (b << 16) | (a << 5) | d                     # fmul sd,sa,sb
def FSUB(d, a, b): return 0x1E203800 | (b << 16) | (a << 5) | d                     # fsub sd,sa,sb
def FABS(d, a): return 0x1E20C000 | (a << 5) | d                                    # fabs sd,sa
def FMAX(d, a, b): return 0x1E204800 | (b << 16) | (a << 5) | d                     # fmax sd,sa,sb
def STRS_PRE(t, off): return 0xBC000000 | ((off & 0x1FF) << 12) | (3 << 10) | (31 << 5) | t   # str st,[sp,#off]!
def LDRS_POST(t, off): return 0xBC400000 | ((off & 0x1FF) << 12) | (1 << 10) | (31 << 5) | t  # ldr st,[sp],#off
def MOVW(d, m): return 0x2A0003E0 | (m << 16) | d                                   # mov wd,wm
def MOVZW(d, imm16, hw=0): return 0x52800000 | (hw << 21) | (imm16 << 5) | d        # movz wd,#imm16,hw
def MOVKW(d, imm16, hw=0): return 0x72800000 | (hw << 21) | (imm16 << 5) | d        # movk wd,#imm16,hw
def FMOVW(s, w): return 0x1E270000 | (w << 5) | s                                   # fmov ss,ww
def FMOV1(d): return 0x1E2E1000 | d                                                  # fmov sd,#1.0
def SCVTF(d, w): return 0x1E220000 | (w << 5) | d                                   # scvtf sd,ww
def FCVTZS(w, s): return 0x1E380000 | (s << 5) | w                                  # fcvtzs ww,ss
def CMPW(n, imm): return 0x7100001F | (imm << 10) | (n << 5)                        # cmp wn,#imm
def CSELW(d, n, m, cond): return 0x1A800000 | (m << 16) | (cond << 12) | (n << 5) | d   # csel wd,wn,wm,cond
def ADDW(d, n, m): return 0x0B000000 | (m << 16) | (n << 5) | d                     # add wd,wn,wm
def FDIV(d, a, b): return 0x1E201800 | (b << 16) | (a << 5) | d                     # fdiv sd,sa,sb

class Stub:
    # A stub assembled from words and labels: items are ('w', word), ('adrp', rd, target), ('b'/'cbz'/'bcond', ..., label)
    def __init__(self, ctx):
        self.ctx = ctx; self.items = []; self.labels = {}
    def w(self, word): self.items.append(('w', word))
    def adrp(self, rd, target): self.items.append(('adrp', rd, target))
    def label(self, name): self.labels[name] = len(self.items)
    def b(self, name): self.items.append(('b', name))
    def cbz(self, t, name): self.items.append(('cbz', t, name))
    def bcond(self, cond, name): self.items.append(('bcond', cond, name))
    def emit_all(self):
        start = self.ctx.here()
        for i, it in enumerate(self.items):
            at = start + 4 * i
            if it[0] == 'w': self.ctx.emit(it[1])
            elif it[0] == 'adrp': self.ctx.emit(ADRP(it[1], at, it[2]))
            elif it[0] == 'b': self.ctx.emit(B(at, start + 4 * self.labels[it[1]]))
            elif it[0] == 'cbz': self.ctx.emit(CBZW(it[1], at, start + 4 * self.labels[it[2]]))
            elif it[0] == 'bcond': self.ctx.emit(BCOND(it[1], at, start + 4 * self.labels[it[2]]))
        return start

# Super Mario Bros. Wonder 1.2.1 (v327680): the render scale with the game's dynamic resolution, a picture of a wider screen's own
# shape (DM_SCREEN_ASPECT above 16:9, loader.c's wide shape), and the launcher's four cheats as build-time stubs. The frame step is
# the host's adaptive pacing (nvn_fstep.h: probe, payback, failed-trial rollback) over the game's own interval logic, which runs
# untouched: no stub replaces the interval the framework applies at main+0xcfdc4, so the game's time step stays its own and the
# host holds presents within step_max. (The first wide build replaced the applied interval with the host's step; the game's own
# logic reaches the same steps from the frame times the host's holds produce, with fewer moving parts in game code.)
# The wider screen: the game's sizes are immediates and size pairs derived from 1920x1080 / 1280x720 / 640x360 / 960x540. The host
# precomputes the wider replacements into state-page slots (loader.c, +0xe0..: the width factor k = output width / 1920, the
# scaled float widths 640k/960k/1280k/1920k, the integer widths, the fixed-point aspect, the wide field of view); a slot of 0
# (16:9, or the taller shape) makes every stub run the game's own instruction, so the narrow picture is the game's. Heights never
# change in the wide shape, so height constants keep their instructions. The layout design size pair (+0x28 of the layout object)
# is scaled at its loads, so the HUD's layout space itself widens and widgets sit at the wider edges without a per-pane hook (the
# first build's wide_calc anchor hooks are gone: with the layout space widened at the source they would shift edge widgets twice).
# x16 is free at every site below (checked by disassembly: constant loads after calls, no x16 live across them); float stubs save
# and restore s16/s17 around their scratch use
S_K, S_F640, S_F960, S_F1280, S_F1920 = 0xE0, 0xE4, 0xE8, 0xEC, 0xF0
S_I640, S_I1280, S_I1920, S_ASPCAP, S_FOVW, S_I1024 = 0xF4, 0xF8, 0xFC, 0x100, 0x104, 0x108
S_R, S_TOL, S_W169, S_OW = 0x58, 0x60, 0x74, 0xA0   # the screen's ratio, the aspect tolerance, 16/9, the output width (loader.c)

def frame_step(ctx):
    here, emit, fs_site, fs_put, STATE = ctx.here, ctx.emit, ctx.site, ctx.put, ctx.state
    ctx.step_max = 2   # the game's interval logic stops at 2 (its candidate is clamped to the field at +0x24c, and 1/2 is all a session shows): the host holds and pays back within 2
    def orig_word(site, orig):
        fs_site(site, orig); return struct.unpack('<I', bytes.fromhex(orig))[0]
    # The render scale and the game's dynamic resolution (state +0x10 float render scale, +0x40 dynamic on/off; DM_RENDER_SCALE /
    # DM_DYNAMIC_RESOLUTION). The render pass setup (main+0x7718dc) takes the pass size (its x3: +8 width, +0xc height, the size the
    # game's dynamic resolution scaled) over the viewport size (its x2: u16s at +0x30 / +0x32, the full output), and from the result
    # (w26 x w25 at main+0x771974) sizes the render target, the viewport and the projection rect. A scale other than 1.0 fixes the
    # size at that fraction of the full output (above 1.0 supersamples; the pass size caps below allow twice the output); 1.0 with
    # dynamic resolution on keeps the game's size, with it off the full output. With dynamic resolution on, a scale below 0.7 is
    # held at 0.7, so the dynamic floor never goes softer than that. Only a pass of the screen's own shape is scaled (the 3D views;
    # captures and the HUD keep their sizes). x16, w17 and s0-s3 are dead there (s0 / s1 are loaded after the site)
    ow = orig_word(0x771974, '1a118a1a')
    st = Stub(ctx)
    st.w(0x1A8A111A)   # csel w26,w8,w10,ne (the original: the pass size, else the viewport's)
    st.cbz(25, 'back'); st.cbz(26, 'back')
    st.adrp(16, STATE); st.w(LDRS(0, 16, 0x10)); st.w(FCMP0(0)); st.bcond(13, 'back')   # render scale; not set: the game's size
    st.w(LDRS(1, 16, S_R)); st.w(FCMP0(1)); st.bcond(12, 'have_r')
    st.w(MOVZW(17, 0x8E39)); st.w(MOVKW(17, 0x3FE3, 1)); st.w(FMOVW(1, 17))   # 16/9
    st.label('have_r'); st.w(SCVTF(2, 26)); st.w(SCVTF(3, 25)); st.w(FDIV(2, 2, 3)); st.w(FSUB(2, 2, 1)); st.w(FABS(2, 2))
    st.w(MOVZW(17, 0xC28F)); st.w(MOVKW(17, 0x3CF5, 1)); st.w(FMOVW(3, 17))   # 0.03
    st.w(FCMPR(2, 3)); st.bcond(10, 'back')   # not the screen's shape
    st.w(FMOV1(3)); st.w(FCMPR(0, 3)); st.bcond(1, 'scale')
    st.w(LDRW(17, 16, 0x40)); st.cbz(17, 'full')   # dynamic resolution off: the full output; on: the game's size
    st.b('back')
    st.label('full'); st.w(MOVW(26, 10)); st.w(MOVW(25, 11)); st.b('back')
    st.label('scale'); st.w(LDRW(17, 16, 0x40)); st.cbz(17, 'nofloor')
    st.w(MOVZW(17, 0x3333)); st.w(MOVKW(17, 0x3F33, 1)); st.w(FMOVW(3, 17)); st.w(FMAX(0, 0, 3))   # the dynamic floor: 0.7
    st.label('nofloor'); st.w(SCVTF(2, 10)); st.w(FMUL(2, 2, 0)); st.w(FCVTZS(26, 2))
    st.w(MOVZW(17, 1)); st.w(CMPW(26, 1)); st.w(CSELW(26, 17, 26, 11))
    st.w(SCVTF(2, 11)); st.w(FMUL(2, 2, 0)); st.w(FCVTZS(25, 2)); st.w(CMPW(25, 1)); st.w(CSELW(25, 17, 25, 11))
    st.label('back'); st.items.append(('b', 'out')); st.label('out')
    start = st.emit_all(); emit(B(here(), 0x771978))
    fs_put(0x771974, [B(0x771974, start)], 'render pass size: the host render scale (dynamic floor 0.7, supersampling to 2x), else the game\'s dynamic resolution or the full output (DM_RENDER_SCALE / DM_DYNAMIC_RESOLUTION)')
    ctx.render_scale = 2; ctx.capabilities.add('DYNAMIC_RESOLUTION')
    # The render pass setup's size caps (1920x1080, refused silently past them): twice the output, so a wider pass and a
    # supersampled one are not refused. x16 is free (the function's entry; x3 is the size)
    ow = orig_word(0x771900, '1f011e71')
    st = Stub(ctx); st.adrp(16, STATE); st.w(LDRW(16, 16, S_OW)); st.cbz(16, 'orig')
    st.w(ADDW(16, 16, 16)); st.w(0x6B10011F)   # cmp w8,w16 (twice the output width)
    st.b('back'); st.label('orig'); st.w(CMPW(8, 0xF00))   # 3840: twice 1920
    st.label('back'); st.items.append(('b', 'out')); st.label('out')
    start = st.emit_all(); emit(B(here(), 0x771904))
    fs_put(0x771900, [B(0x771900, start)], 'render pass width cap: twice the output width (supersampling headroom)')
    ow = orig_word(0x771910, '3fe11071')
    fs_put(0x771910, [CMPW(9, 0x870)], 'render pass height cap 2160: twice 1080 (supersampling headroom)')
    # Immediate size constants: the stub loads the host's replacement from its slot into the constant's register; a slot of 0 runs
    # the game's own movz. The pair's height movk/movz after a width site runs unchanged (heights do not change in the wide shape)
    def imm(site, orig, slot, rd, why):
        ow = orig_word(site, orig)
        st = Stub(ctx); st.adrp(16, STATE); st.w(LDRW(rd, 16, slot)); st.cbz(rd, 'orig'); st.b('back')
        st.label('orig'); st.w(ow); st.label('back'); st.items.append(('b', 'out')); st.label('out')
        start = st.emit_all(); emit(B(here(), site + 4))
        fs_put(site, [B(site, start)], why)
    # The window size the entry builds (1920 in the pair's high half): the original, then the host's width into the high half
    ow = orig_word(0x5B7F04, '08f0c0f2')
    st = Stub(ctx); st.w(ow); st.adrp(16, STATE); st.w(LDRW(16, 16, S_OW)); st.cbz(16, 'back'); st.w(0xB3607E08)   # bfi x8,x16,#32,#32
    st.label('back'); st.items.append(('b', 'out')); st.label('out')
    start = st.emit_all(); emit(B(here(), 0x5B7F08))
    fs_put(0x5B7F04, [B(0x5B7F04, start)], 'window size at the entry: 1920x1080 → the host\'s width')
    IMM = [
        (0x106A68, '0884a852', S_F640, 8, 'layout half size 640.0 → the wider screen\'s'), (0x106A80, '088ea852', S_F960, 8, 'layout half size 960.0 → the wider screen\'s'),
        (0x1C5398, '0894a852', S_F1280, 8, 'size 1280.0 → the handheld width'), (0x1C5514, '0894a852', S_F1280, 8, 'size 1280.0 → the handheld width'),
        (0x3164F0, '0884a852', S_F640, 8, 'layout half size 640.0 → the wider screen\'s'),
        (0x3AADF4, '18a080d2', S_I1280, 24, 'size 1280 → the handheld width'), (0x3AADF8, '1994a8d2', S_F1280, 25, 'size pair 1280.0 → the handheld width'),
        (0x41E828, '0da080d2', S_I1280, 13, 'size 1280 → the handheld width'),
        (0x48B0B4, '0884a852', S_F640, 8, 'layout half size 640.0 → the wider screen\'s'), (0x48B0C4, '088ea852', S_F960, 8, 'layout half size 960.0 → the wider screen\'s'),
        (0x48C540, '0884a852', S_F640, 8, 'layout half size 640.0 → the wider screen\'s'), (0x48C550, '088ea852', S_F960, 8, 'layout half size 960.0 → the wider screen\'s'),
        (0x4E9CE0, '0884a852', S_F640, 8, 'layout half size 640.0 → the wider screen\'s'), (0x4E9CE8, '088ea852', S_F960, 8, 'layout half size 960.0 → the wider screen\'s'),
        (0x5106DC, '08a08052', S_I1280, 8, 'size 1280 → the handheld width'),
        (0x56D7D0, '03f08052', S_I1920, 3, 'size 1920 → the output width'),
        (0x5B7FE8, '0894a8d2', S_F1280, 8, 'the entry\'s (1280.0, 720.0) pair for the window creation → the handheld width'),
        (0x6584E8, '08f080d2', S_I1920, 8, 'framework output size 1920x1080 → the output width'),
        (0x658504, '08a080d2', S_I1280, 8, 'framework handheld size 1280x720 → the handheld width'),
        (0x69B190, '08f080d2', S_I1920, 8, 'framework output size 1920x1080 → the output width'),
        (0x69B19C, '08a080d2', S_I1280, 8, 'framework handheld size 1280x720 → the handheld width'),
        (0x69B634, '09a080d2', S_I1280, 9, 'render descriptor default sizes 1280x720 → the handheld width'),
        (0x6AA778, '0994a8d2', S_F1280, 9, 'size pair 1280.0 → the handheld width'),
        (0x6AB7A8, '09a080d2', S_I1280, 9, 'size 1280 → the handheld width'),
        (0x6AFA80, '02508052', S_I640, 2, 'size 640 → the wider screen\'s'), (0x6AFB44, '01508052', S_I640, 1, 'size 640 → the wider screen\'s'),
        (0x6FEBAC, '0994a852', S_F1280, 9, 'size 1280.0 → the handheld width'),
        (0x76C1A8, '08508052', S_I640, 8, 'size 640 → the wider screen\'s'),
        (0x90D0B8, '089ea8d2', S_F1920, 8, 'size pair 1920.0 → the output width'),
        (0x90D5B8, '0894a8d2', S_F1280, 8, 'size pair 1280.0 → the handheld width'),
        (0x125BD1C, '488e8352', S_ASPCAP, 8, 'fixed-point aspect 16:9 → the screen\'s'),
        (0x155BFDC, '0b8ea8d2', S_F960, 11, 'size pair 960.0 → the wider screen\'s'), (0x155C22C, '0b8ea8d2', S_F960, 11, 'size pair 960.0 → the wider screen\'s'),
        (0x155C37C, '0b8ea8d2', S_F960, 11, 'size pair 960.0 → the wider screen\'s'), (0x155C4CC, '0b8ea8d2', S_F960, 11, 'size pair 960.0 → the wider screen\'s'),
        (0x1BBB418, '0884a852', S_F640, 8, 'layout half size 640.0 → the wider screen\'s'), (0x1BBB49C, '0884a852', S_F640, 8, 'layout half size 640.0 → the wider screen\'s'),
        (0x1C9AC5C, '0894a852', S_F1280, 8, 'size 1280.0 → the handheld width'), (0x1C9AC88, '0884a852', S_F640, 8, 'layout half size 640.0 → the wider screen\'s'),
        (0x1D67D4C, '089ea852', S_F1920, 8, 'size 1920.0 → the output width'),
        (0x1E94E64, '08a080d2', S_I1280, 8, 'size 1280 → the handheld width'),
        (0x202070C, '488e8352', S_ASPCAP, 8, 'fixed-point aspect 16:9 → the screen\'s'), (0x2022DBC, '488e8352', S_ASPCAP, 8, 'fixed-point aspect 16:9 → the screen\'s'),
        (0x202337C, '488e8352', S_ASPCAP, 8, 'fixed-point aspect 16:9 → the screen\'s'), (0x202343C, '488e8352', S_ASPCAP, 8, 'fixed-point aspect 16:9 → the screen\'s'),
        (0x2023F04, '488e8352', S_ASPCAP, 8, 'fixed-point aspect 16:9 → the screen\'s'), (0x2024F5C, '488e8352', S_ASPCAP, 8, 'fixed-point aspect 16:9 → the screen\'s'),
        (0x208C59C, '0894a852', S_F1280, 8, 'size 1280.0 → the handheld width'),
    ]
    for site, orig, slot, rd, why in IMM: imm(site, orig, slot, rd, why)
    # Size pairs loaded from an object (the layout design size at +0x28, a size cap at +0x50): the width component takes the width
    # factor k, so the layout space itself is the wider screen's. s17 is the scratch, saved and restored
    def pair(site, orig, wa, why):
        ow = orig_word(site, orig)
        st = Stub(ctx); st.w(ow); st.w(STRS_PRE(17, -16)); st.adrp(16, STATE); st.w(LDRS(17, 16, S_K)); st.w(FCMP0(17)); st.bcond(13, 'done')
        st.w(FMUL(wa, wa, 17)); st.label('done'); st.w(LDRS_POST(17, 16)); st.items.append(('b', 'out')); st.label('out')
        start = st.emit_all(); emit(B(here(), site + 4))
        fs_put(site, [B(site, start)], why)
    pair(0x71654, '2211452d', 2, 'layout design size: the width takes the wider screen\'s factor')
    pair(0x72878, '0641452d', 6, 'layout design size: the width takes the wider screen\'s factor')
    pair(0x72A68, '2211452d', 2, 'layout design size: the width takes the wider screen\'s factor')
    pair(0xA7CB0, '210d452d', 1, 'layout design size: the width takes the wider screen\'s factor')
    pair(0x12AFFC, '4109452d', 1, 'layout design size: the width takes the wider screen\'s factor')
    pair(0x10A5134, '0101452d', 1, 'layout design size: the width takes the wider screen\'s factor')
    pair(0x7160C, '0a244a2d', 10, 'size cap: the width takes the wider screen\'s factor')
    # Aspect replacement: a computed or loaded aspect of 16:9 (within the tolerance) takes the screen's ratio while the wide shape
    # is on; any other ratio (shadow maps, captures, textures) keeps its own. s16/s17 are the scratch, saved and restored
    def asp_check(st, sreg):
        st.w(STRS_PRE(16, -16)); st.w(STRS_PRE(17, -16)); st.adrp(16, STATE)
        st.w(LDRS(16, 16, S_R)); st.w(FCMP0(16)); st.bcond(13, 'done')
        st.w(LDRS(17, 16, S_W169)); st.w(FSUB(17, sreg, 17)); st.w(FABS(17, 17))
        st.w(LDRS(16, 16, S_TOL)); st.w(FCMPR(17, 16)); st.bcond(10, 'done')
        st.w(LDRS(sreg, 16, S_R))
        st.label('done'); st.w(LDRS_POST(17, 16)); st.w(LDRS_POST(16, 16))
    def asp_after(site, orig, sreg, why):
        ow = orig_word(site, orig)
        st = Stub(ctx); st.w(ow); asp_check(st, sreg); st.items.append(('b', 'out')); st.label('out')
        start = st.emit_all(); emit(B(here(), site + 4))
        fs_put(site, [B(site, start)], why)
    def asp_before(site, orig, sreg, why):
        ow = orig_word(site, orig)
        st = Stub(ctx); asp_check(st, sreg); st.w(ow); st.items.append(('b', 'out')); st.label('out')
        start = st.emit_all(); emit(B(here(), site + 4))
        fs_put(site, [B(site, start)], why)
    # The field of view: sead::PerspectiveProjection (fovy +0xa0, sin / cos / tan of half of it +0xa4 / +0xa8 / +0xac, aspect +0xb0)
    # takes its aspect from a view description (+0x58) where its fovy is set; a 16:9 view takes the wider screen's ratio there and
    # again at the aspect store, so it keeps its vertical angle and shows more at the sides, and the frustum corners derive from the
    # stored aspect, so culling follows
    asp_after(0x1B6D768, '605a40bd', 0, 'PerspectiveProjection aspect load: a 16:9 view takes the wider screen\'s ratio')
    asp_after(0x172F9E4, '805a40bd', 0, 'PerspectiveProjection aspect load: a 16:9 view takes the wider screen\'s ratio')
    asp_before(0x172F9EC, 'a0b200bd', 0, 'PerspectiveProjection aspect store: a 16:9 view takes the wider screen\'s ratio')
    asp_before(0x172FAE0, '80b200bd', 0, 'PerspectiveProjection aspect store: a 16:9 view takes the wider screen\'s ratio')
    asp_before(0x1B6D770, '80b200bd', 0, 'PerspectiveProjection aspect store: a 16:9 view takes the wider screen\'s ratio')
    asp_after(0x3C0184, '0188552d', 2, 'sead projection pair: a 16:9 aspect takes the wider screen\'s ratio')
    for site in (0x6AA90C, 0x6AB628, 0x781FBC, 0x1973B28, 0x1DD7C68, 0x1E15804, 0x1E159C4, 0x1E83CA4, 0x1EDCC8C):
        asp_after(site, '0018211e', 0, 'aspect from a size pair: 16:9 takes the wider screen\'s ratio')
    asp_after(0x1E314D0, '8218221e', 2, 'aspect from a size pair: 16:9 takes the wider screen\'s ratio')
    # The ortho frustum's base vertical extent (main+0x2e2b30: fmov s1,#15.5; the half width derives from it and the aspect
    # constant at main+0x2aeedb4, loaded at main+0x2e2b48): the wide shape takes the host's field-of-view value (state +0x104,
    # DM_WIDE_FOV, default 17.0) and the screen's ratio, so the wider view also sits a little farther back; 0 keeps the game's
    ow = orig_word(0x2E2B30, '01f0251e')
    st = Stub(ctx); st.adrp(16, STATE); st.w(LDRS(1, 16, S_FOVW)); st.w(FCMP0(1)); st.bcond(12, 'back'); st.w(ow)
    st.label('back'); st.items.append(('b', 'out')); st.label('out')
    start = st.emit_all(); emit(B(here(), 0x2E2B34))
    fs_put(0x2E2B30, [B(0x2E2B30, start)], 'ortho frustum vertical extent: the wide shape\'s field of view (DM_WIDE_FOV)')
    asp_after(0x2E2B48, '03b54dbd', 3, 'ortho frustum aspect constant: 16:9 takes the wider screen\'s ratio')
    # The four launcher cheats (settings.tsv DM_CHEAT_SLOT1..4) as build-time stubs. Each cheat in the shared cheat file
    # (build FF773E90972D544E) is one 04000000 static write over main's text, which the iPhone's signed code pages refuse
    # at run time (hle_cheats.c turns such a cheat off there). The stub runs the cheat's instruction while its switch is
    # on and the game's own while off: state +0xc0 + 4*(slot-1), written by the host from DM_CHEAT_SLOT1..4 (loader.c).
    # Original-value discipline: fs_site asserts each target's original bytes at patch time, so a build whose bytes differ
    # gets no cheat stub at all (the patch aborts rather than writing over unknown code). x16 / w17 are free at all four
    # sites (checked by disassembly). The cheat VM leaves a stubbed cheat to its stub (hle_cheats.c, the WONDER_CHEATS fixup)
    def cheat(slot, site, orig, word, why):
        ow = orig_word(site, orig)
        st = Stub(ctx); st.adrp(16, STATE); st.w(LDRW(17, 16, 0xC0 + 4 * (slot - 1))); st.cbz(17, 'orig'); st.w(word); st.b('back')
        st.label('orig'); st.w(ow); st.label('back'); st.items.append(('b', 'out')); st.label('out')
        start = st.emit_all(); emit(B(here(), site + 4))
        fs_put(site, [B(site, start)], why)
    cheat(1, 0x495CB4, 'ca3a43b9', 0x52800C6A, 'cheat (launcher switch 1): the coin count loads as 99, not from the save data')
    cheat(2, 0x495FFC, '4801080b', 0x0B082948, 'cheat (launcher switch 2): lives add shifted, so the cap of 99 after it always takes')
    cheat(3, 0x6DFAFC, '602240bd', 0x52800028, 'cheat (launcher switch 3): the sparkle timer keeps the call\'s result, so taking damage triggers sparkle mode')
    cheat(4, 0x495CB8, 'cb3e43b9', 0x5281332B, 'cheat (launcher switch 4): the purple coin count loads as 2457, capped to 999 after it')
    ctx.capabilities.add('SCREEN_ASPECT'); ctx.capabilities.add('WONDER_CHEATS')


FRAME_STEP = {'ff773e90972d544eb79406eaa65396d5': frame_step}

# The sdk build's display-size constants (nn::vi defaults: 1280x720 sizes and one aspect computation). The stubs read their
# replacements from a slot block in the writable page after the key page (ctx.widen_slots, reserved by patch_nso: the stub area
# itself is read-only execute, and the host's write there crashed with SIGBUS); the host writes it (loader.c, the WIDEN_SLOTS
# fixup) with the same values as main's state-page slots, and a slot of 0 runs the sdk's own instruction. Heights keep their instructions
def sdk_widen(ctx):
    here, emit = ctx.here, ctx.emit
    BLOCK = ctx.widen_slots   # I1280, F640, I1024, ratio, tolerance, 16/9
    assert BLOCK, 'widen slot page not reserved'
    ctx.widen_slots_used = True
    def imm(site, orig, rel, rd, why):
        ctx.site(site, orig); ow = struct.unpack('<I', bytes.fromhex(orig))[0]
        st = Stub(ctx); st.adrp(16, BLOCK); st.w(LDRW(rd, 16, (BLOCK & 0xFFF) + rel)); st.cbz(rd, 'orig'); st.b('back')
        st.label('orig'); st.w(ow); st.label('back'); st.items.append(('b', 'out')); st.label('out')
        start = st.emit_all(); emit(B(here(), site + 4))
        ctx.put(site, [B(site, start)], why)
    for site, orig, rel, rd, why in (
            (0x1AF224, '00a08052', 0x00, 0, 'display width 1280 → the handheld width'),
            (0x1AF874, '02a08052', 0x00, 2, 'display width 1280 → the handheld width'),
            (0x1B00E8, '09a080d2', 0x00, 9, 'display size pair 1280 → the handheld width'),
            (0x399A88, '03a08052', 0x00, 3, 'display width 1280 → the handheld width'),
            (0x3B465C, '02808052', 0x08, 2, 'size 1024 → the wider screen\'s'),
            (0x3CBCBC, '0884a852', 0x04, 8, 'layout half size 640.0 → the wider screen\'s'),
            (0x3CCD98, '08a08052', 0x00, 8, 'display width 1280 → the handheld width'),
            (0x3CCDC4, '02a08052', 0x00, 2, 'display width 1280 → the handheld width'),
            (0x3CCE94, '02a08052', 0x00, 2, 'display width 1280 → the handheld width'),
            (0x3CCEF8, '05a08052', 0x00, 5, 'display width 1280 → the handheld width'),
            (0x3E4740, '08a080d2', 0x00, 8, 'display size pair 1280 → the handheld width'),
            (0x43FA04, '08a08052', 0x00, 8, 'display width 1280 → the handheld width')):
        imm(site, orig, rel, rd, why)
    # The display aspect from its size pair: 16:9 takes the screen's ratio
    ctx.site(0x134C0, '0018211e')
    st = Stub(ctx); st.w(0x1E211800); st.w(STRS_PRE(16, -16)); st.w(STRS_PRE(17, -16)); st.adrp(16, BLOCK)
    st.w(LDRS(16, 16, (BLOCK & 0xFFF) + 0x0C)); st.w(FCMP0(16)); st.bcond(13, 'done')
    st.w(LDRS(17, 16, (BLOCK & 0xFFF) + 0x14)); st.w(FSUB(17, 0, 17)); st.w(FABS(17, 17))
    st.w(LDRS(16, 16, (BLOCK & 0xFFF) + 0x10)); st.w(FCMPR(17, 16)); st.bcond(10, 'done')
    st.w(LDRS(0, 16, (BLOCK & 0xFFF) + 0x0C))
    st.label('done'); st.w(LDRS_POST(17, 16)); st.w(LDRS_POST(16, 16)); st.items.append(('b', 'out')); st.label('out')
    start = st.emit_all(); emit(B(here(), 0x134C4))
    ctx.put(0x134C0, [B(0x134C0, start)], 'display aspect: 16:9 takes the wider screen\'s ratio')


STUBS = {'e4bd58cac28cf13a08fb417aa013cdcb': sdk_widen}

# How general each patch is and could be (dm/tools/docs_patches.py "Binding", listed in docs/agents/game-patches.md): what, its binding now, the loosest it could have (goal),
# purpose, why; blocked or kept: why the gap stays open (cannot close yet, or left open on purpose); checked: what was checked on game files (else a judgement)
BINDING = [
    {'what': 'render scale, the wider screen shape and the launcher cheat stubs (render pass size and caps, entry/framework/layout sizes, layout design size, projection aspect, ortho frustum field of view, cheat sites; sdk display sizes)', 'now': 'build', 'goal': 'game', 'purpose': 'frame rate',
     'why': "the game's own render and layout code in this build; the wider screen shape's state-page slots are general. EPD's engine siblings share the layout library's shape but not these sites",
     'kept': 'convert to function-matched cuts when a new build appears; 1.2.1 is the current build'},
]

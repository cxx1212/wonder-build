# Super Mario Bros. Wonder: generate the wide-screen Fade layout overlay from the game's own RomFS image.
# The four Fade layouts (Layout/Fade*.Nin_NX_NVN.blarc.zs) draw a full-screen picture pane 1920x1080 in a 1920x1080 layout
# space; on a wider screen the layout stays centred and the pane leaves the edges uncovered. The overlay copies of the
# layouts carry the pane widened to 2598 (the widest output the screen-shape stubs make, 2592, plus a margin), so the
# fade covers any wider shape; the layout space itself is unchanged. The host serves the overlay copies ahead of the
# RomFS image (DM_ROMFS_OVERLAY, hle_fs.c), so the image and its identity are untouched.
# Usage: fade_overlay.py <RomFS.img> <output dir>   (writes <output dir>/Layout/Fade*.Nin_NX_NVN.blarc.zs)
import os, struct, sys
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', '..', 'tools'))
import romfs_image
import zstandard

FADE = ['Layout/FadeBlack.Nin_NX_NVN.blarc.zs', 'Layout/FadeBlackDemo.Nin_NX_NVN.blarc.zs',
        'Layout/FadeWhite.Nin_NX_NVN.blarc.zs', 'Layout/FadeWhiteDemo.Nin_NX_NVN.blarc.zs']
WIDE_W = 2598.0   # 2.4 * 1080 + 6: covers the widest output (2592) with a margin

def widen(data):
    # data: a decompressed .blarc (SARC holding one .bflyt). Widen every pane (pan1/pic1) whose size is exactly
    # 1920x1080: the pane size pair sits after the 24-byte name, the user-data offset, position (3 floats), rotation
    # (3 floats) and scale (2 floats) of the section body
    base = data.find(b'FLYT')
    assert base >= 0, 'no FLYT in the layout archive'
    out = bytearray(data); n = 0
    off = base + struct.unpack_from('<H', data, base + 6)[0]
    while off + 8 <= len(data):
        magic = bytes(data[off:off + 4]); size = struct.unpack_from('<I', data, off + 4)[0]
        if size < 8 or off + size > len(data): break
        if magic == b'pic1':   # the drawn fade quad; the root pane keeps the layout's 1920 width
            p = off + 8 + 24 + 4 + 12 + 12 + 8 + 8   # section header, name, user-data offset, position, rotation, scale, size
            w, h = struct.unpack_from('<ff', data, p)
            if w == 1920.0 and h == 1080.0:
                struct.pack_into('<f', out, p, WIDE_W); n += 1
        off += size
    assert n == 1, f'expected one full-screen pane, widened {n}'
    return bytes(out)

def main():
    img_path, outdir = sys.argv[1], sys.argv[2]
    idx = romfs_image.read_index(img_path)
    with open(img_path, 'rb') as f:
        for name in FADE:
            is_dir, off, size = idx[name]
            assert not is_dir, name
            f.seek(off); packed = f.read(size)
            raw = zstandard.ZstdDecompressor().decompress(packed, max_output_size=1 << 20)
            wide = widen(raw)
            # the widened layout must round-trip: same archive, one pane at the wide width
            assert len(wide) == len(raw) and struct.pack('<f', WIDE_W) in wide
            dst = os.path.join(outdir, name)
            os.makedirs(os.path.dirname(dst), exist_ok=True)
            with open(dst, 'wb') as o:
                o.write(zstandard.ZstdCompressor(level=19).compress(wide))
            print(f'{name}: pane widened to {WIDE_W:.0f}')
if __name__ == '__main__':
    main()

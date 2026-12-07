#!/usr/bin/env python3
"""Génère le logo TRIELV : icône d'app (carré) + logo horizontal (wordmark)."""
from PIL import Image, ImageDraw, ImageFont, ImageFilter
import os

OUT = os.path.dirname(os.path.abspath(__file__))
SS = 4  # supersampling

def lerp(a, b, t): return tuple(int(a[i] + (b[i]-a[i])*t) for i in range(3))

def vgrad(size, top, bottom):
    w, h = size
    img = Image.new("RGB", size)
    px = img.load()
    for y in range(h):
        c = lerp(top, bottom, y/(h-1))
        for x in range(w):
            px[x, y] = c
    return img

def rounded_mask(size, radius):
    m = Image.new("L", size, 0)
    d = ImageDraw.Draw(m)
    d.rounded_rectangle([0, 0, size[0]-1, size[1]-1], radius=radius, fill=255)
    return m

# ---- Couleurs marque ----
TOP = (70, 102, 255)     # bleu
BOT = (120, 58, 224)     # indigo/violet
WHITE = (255, 255, 255)

def draw_glyph(d, cx, top_y, scale):
    """Entonnoir + trou de serrure, centré horizontalement sur cx."""
    s = scale
    half = 300*s
    yTop = top_y
    conv_y = yTop + 430*s
    stem_half = 78*s
    stem_bot = conv_y + 300*s
    # entonnoir (polygone blanc)
    funnel = [
        (cx-half, yTop), (cx+half, yTop),
        (cx+stem_half, conv_y), (cx+stem_half, stem_bot),
        (cx-stem_half, stem_bot), (cx-stem_half, conv_y),
    ]
    d.polygon(funnel, fill=WHITE)
    # arrondir le haut de l'entonnoir (coins)
    r = 26*s
    d.ellipse([cx-half-1, yTop-r, cx-half+2*r, yTop+r], fill=WHITE)
    d.ellipse([cx+half-2*r, yTop-r, cx+half+1, yTop+r], fill=WHITE)
    d.rounded_rectangle([cx-half, yTop-r, cx+half, yTop+30*s], radius=r, fill=WHITE)
    # bas du stem arrondi
    d.rounded_rectangle([cx-stem_half, stem_bot-60*s, cx+stem_half, stem_bot], radius=stem_half, fill=WHITE)
    # trou de serrure (découpe couleur de fond -> on le dessine en transparent via masque)
    return (cx, conv_y, stem_half, stem_bot)

def build_icon(px):
    size = (px*SS, px*SS)
    radius = int(px*SS*0.225)
    bg = vgrad(size, TOP, BOT)
    # léger halo décoratif
    glow = Image.new("RGB", size, (0,0,0))
    gd = ImageDraw.Draw(glow)
    gd.ellipse([size[0]*0.1, -size[1]*0.25, size[0]*1.1, size[1]*0.6],
               fill=(255,255,255))
    glow = glow.filter(ImageFilter.GaussianBlur(size[0]//7))
    bg = Image.blend(bg, Image.composite(Image.new("RGB",size,WHITE), bg,
                     glow.convert("L").point(lambda v:int(v*0.12))), 1.0)

    # glyphe sur calque séparé pour pouvoir percer le trou de serrure
    glyph = Image.new("RGBA", size, (0,0,0,0))
    gd = ImageDraw.Draw(glyph)
    cx = size[0]//2
    top_y = int(size[1]*0.30)
    cx, conv_y, stem_half, stem_bot = draw_glyph(gd, cx, top_y, SS*(px/1024))
    # trou de serrure : on efface (alpha 0) un cercle + triangle dans le stem
    kh = Image.new("L", size, 0)
    kd = ImageDraw.Draw(kh)
    kcy = conv_y + int(120*SS*(px/1024))
    kr = int(46*SS*(px/1024))
    kd.ellipse([cx-kr, kcy-kr, cx+kr, kcy+kr], fill=255)
    tw = int(30*SS*(px/1024))
    kd.polygon([(cx-tw, kcy), (cx+tw, kcy), (cx+int(tw*0.6), stem_bot-int(70*SS*(px/1024))),
                (cx-int(tw*0.6), stem_bot-int(70*SS*(px/1024)))], fill=255)
    # appliquer la découpe
    ga = glyph.split()[3]
    ga = Image.composite(Image.new("L", size, 0), ga, kh)
    glyph.putalpha(ga)

    comp = bg.convert("RGBA")
    comp.alpha_composite(glyph)
    # masque arrondi
    mask = rounded_mask(size, radius)
    comp.putalpha(mask)
    comp = comp.resize((px, px), Image.LANCZOS)
    return comp

# ---- Icône principale 1024 + jeu d'icônes ----
icon1024 = build_icon(1024)
icon1024.save(os.path.join(OUT, "logo_TRIELV_1024.png"))

iconset = os.path.join(OUT, "TRIELV.iconset")
os.makedirs(iconset, exist_ok=True)
specs = [(16,1),(16,2),(32,1),(32,2),(128,1),(128,2),(256,1),(256,2),(512,1),(512,2)]
for base, scale in specs:
    px = base*scale
    img = icon1024.resize((px, px), Image.LANCZOS)
    name = f"icon_{base}x{base}{'@2x' if scale==2 else ''}.png"
    img.save(os.path.join(iconset, name))

# ---- Wordmark horizontal (logo + texte) sur fond transparent ----
W, H = 1600, 520
word = Image.new("RGBA", (W, H), (0,0,0,0))
badge = build_icon(460)
word.alpha_composite(badge, (30, (H-460)//2))
wd = ImageDraw.Draw(word)
def find_font(sz):
    for p in ["/System/Library/Fonts/SFNS.ttf",
              "/System/Library/Fonts/Helvetica.ttc",
              "/Library/Fonts/Arial Bold.ttf",
              "/System/Library/Fonts/Supplemental/Arial Bold.ttf"]:
        if os.path.exists(p):
            try: return ImageFont.truetype(p, sz)
            except: pass
    return ImageFont.load_default()
f_big = find_font(210)
f_sub = find_font(60)
tx = 540
wd.text((tx, 120), "TRIELV", font=f_big, fill=(30,30,60))
wd.text((tx+6, 345), "Comptes par domaine", font=f_sub, fill=(120,90,210))
word.save(os.path.join(OUT, "logo_TRIELV_wordmark.png"))
print("OK: logo_TRIELV_1024.png, TRIELV.iconset, logo_TRIELV_wordmark.png")

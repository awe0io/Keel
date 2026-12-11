"""Writes the app icon SVGs: a paper envelope with a blue fold.

    cd docs/icon && python3 make-svgs.py

Then render them into the icon set with scripts/app-icon.js (see README.md).
"""
def svg(defs, body):
    return f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1024 1024"><defs>{defs}</defs>{body}</svg>'

def envelope(bg_top, bg_bottom, crease_a, crease_b, shadow=0.28, paper=("#FFFFFF", "#EEF0F3"), flap=0.5):
    x0, y0, x1, y1 = 188, 300, 836, 724         # envelope body
    tip = (512, 598)
    defs = (f'<linearGradient id="bg" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="{bg_top}"/><stop offset="1" stop-color="{bg_bottom}"/></linearGradient>'
            f'<linearGradient id="paper" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="{paper[0]}"/><stop offset="1" stop-color="{paper[1]}"/></linearGradient>'
            f'<linearGradient id="crease" x1="0" y1="0" x2="1" y2="1"><stop offset="0" stop-color="{crease_a}"/><stop offset="1" stop-color="{crease_b}"/></linearGradient>'
            '<filter id="drop" x="-20%" y="-20%" width="140%" height="160%"><feGaussianBlur stdDeviation="26"/></filter>'
            '<filter id="soft" x="-10%" y="-10%" width="120%" height="140%"><feGaussianBlur stdDeviation="7"/></filter>'
            f'<clipPath id="body"><path d="M{x0 + 10} {y0}H{x1 - 10}Q{x1} {y0} {x1} {y0 + 10}V{y1 - 46}Q{x1} {y1} {x1 - 46} {y1}H{x0 + 46}Q{x0} {y1} {x0} {y1 - 46}V{y0 + 10}Q{x0} {y0} {x0 + 10} {y0}Z"/></clipPath>')
    body_path = f'M{x0 + 10} {y0}H{x1 - 10}Q{x1} {y0} {x1} {y0 + 10}V{y1 - 46}Q{x1} {y1} {x1 - 46} {y1}H{x0 + 46}Q{x0} {y1} {x0} {y1 - 46}V{y0 + 10}Q{x0} {y0} {x0 + 10} {y0}Z'
    crease = f'M{x0 + 12} {y0 + 10}L{tip[0] - 30} {tip[1] - 22}Q{tip[0]} {tip[1] + 2} {tip[0] + 30} {tip[1] - 22}L{x1 - 12} {y0 + 10}'
    b = '<rect width="1024" height="1024" fill="url(#bg)"/>'
    # soft shadow under the envelope
    b += f'<path d="{body_path}" fill="#000" opacity="{shadow}" filter="url(#drop)" transform="translate(0 26)"/>'
    b += f'<path d="{body_path}" fill="url(#paper)"/>'
    b += '<g clip-path="url(#body)">'
    # the flap sits on top: a faint shadow just under its edge, and the flap a touch brighter
    b += f'<path d="{crease}" fill="none" stroke="#000" stroke-opacity="0.10" stroke-width="16" filter="url(#soft)" transform="translate(0 10)"/>'
    b += f'<path d="M{x0} {y0}{crease[crease.index("L"):]}L{x1} {y0}Z" fill="#FFFFFF" opacity="{flap}"/>'
    b += '</g>'
    b += f'<path d="{crease}" fill="none" stroke="url(#crease)" stroke-width="13" stroke-linecap="round" stroke-linejoin="round"/>'
    return svg(defs, b)

# Light: a black envelope on white. Dark: a white one on black.
open("keel-icon.svg", "w").write(
    envelope("#FFFFFF", "#F1F2F5", "#5AB0FF", "#1A73F0", shadow=0.22, paper=("#3A3A3C", "#111113"), flap=0.07))
open("keel-icon-dark.svg", "w").write(envelope("#141416", "#050506", "#5AB0FF", "#1A73F0"))
open("keel-icon-tinted.svg", "w").write(envelope("#000000", "#000000", "#8E8E93", "#6E6E73", shadow=0.4, paper=("#FFFFFF", "#E5E5EA")))

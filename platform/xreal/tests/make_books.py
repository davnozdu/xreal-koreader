"""Writes test books: an EPUB with Russian text and a picture, and a CBZ."""
import io, sys, zipfile
from PIL import Image, ImageDraw

out = sys.argv[1]
TEXT = ("В начале июля, в чрезвычайно жаркое время, под вечер, один молодой человек вышел из своей каморки, "
        "которую нанимал от жильцов в переулке, на улицу и медленно, как бы в нерешимости, отправился к мосту. "
        "Он благополучно избегнул встречи с своею хозяйкой на лестнице. ")

def picture(w, h, label):
    im = Image.new("RGB", (w, h), (250, 245, 230))
    d = ImageDraw.Draw(im)
    for i in range(6):
        x, y = 40 + (i % 2) * (w // 2), 40 + (i // 2) * (h // 3)
        d.rectangle([x, y, x + w // 2 - 80, y + h // 3 - 60], fill=[(200, 40, 40), (40, 120, 200), (240, 190, 60)][i % 3], outline=(0, 0, 0), width=6)
        d.ellipse([x + 60, y + 60, x + 260, y + 260], fill=(255, 224, 196), outline=(0, 0, 0), width=5)
    d.text((w // 2, h // 2), label, fill=(0, 0, 0), font_size=90)
    b = io.BytesIO(); im.save(b, "JPEG", quality=90)
    return b.getvalue()

with zipfile.ZipFile(f"{out}/book.epub", "w", zipfile.ZIP_DEFLATED) as z:
    z.writestr("mimetype", "application/epub+zip", zipfile.ZIP_STORED)
    z.writestr("META-INF/container.xml", '<?xml version="1.0"?><container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container"><rootfiles><rootfile full-path="c.opf" media-type="application/oebps-package+xml"/></rootfiles></container>')
    n = 6
    z.writestr("c.opf", '<?xml version="1.0"?><package xmlns="http://www.idpf.org/2007/opf" version="2.0" unique-identifier="i"><metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:title>Проверка</dc:title><dc:language>ru</dc:language><dc:identifier id="i">x</dc:identifier></metadata><manifest><item id="ncx" href="t.ncx" media-type="application/x-dtbncx+xml"/><item id="p" href="p.jpg" media-type="image/jpeg"/>'
        + "".join(f'<item id="c{i}" href="c{i}.xhtml" media-type="application/xhtml+xml"/>' for i in range(n)) + '</manifest><spine toc="ncx">' + "".join(f'<itemref idref="c{i}"/>' for i in range(n)) + "</spine></package>")
    z.writestr("t.ncx", '<?xml version="1.0"?><ncx xmlns="http://www.daisy.org/z3986/2005/ncx/" version="2005-1"><navMap>' + "".join(f'<navPoint id="n{i}" playOrder="{i+1}"><navLabel><text>Глава {i+1}</text></navLabel><content src="c{i}.xhtml"/></navPoint>' for i in range(n)) + "</navMap></ncx>")
    z.writestr("p.jpg", picture(900, 700, "PIC"))
    for i in range(n):
        body = "".join(f"<p>{j + 1}. {TEXT * (1 + j % 3)}</p>" for j in range(30))
        pic = '<p><img src="p.jpg"/></p>' if i == 0 else ""
        z.writestr(f"c{i}.xhtml", f'<html xmlns="http://www.w3.org/1999/xhtml"><head><title>{i}</title></head><body><h1>Глава {i+1}</h1>{body[:900 if i == 0 else 0]}{"</p>" if i == 0 and not body[:900].endswith("</p>") else ""}{pic}{body}</body></html>')

with zipfile.ZipFile(f"{out}/comic.cbz", "w") as z:
    for i in range(5):
        z.writestr(f"{i:02}.jpg", picture(1400, 2100, f"{i + 1}"))

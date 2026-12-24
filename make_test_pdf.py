from pypdf import PdfReader, PdfWriter
from pypdf.generic import ArrayObject, FloatObject, NameObject

src = r"C:\path\to\RedNetMon-Grafana.pdf" # change to your PDF path
reader = PdfReader(src)
writer = PdfWriter()

page_idx = 18 # 0-based page 19
rotations = [0, 90, 180, 270]
crop_boxes = [
    [50, 72, 562, 720],
    [40, 60, 550, 730],
    [40, 60, 550, 730],
    [40, 60, 550, 730],
]

for angle, box in zip(rotations, crop_boxes):
    page = reader.pages[page_idx]
    current_rot = int(page.get("/Rotate", 0) or 0)
    delta = (angle - current_rot) % 360
    if delta:
        page.rotate(delta)
    page[NameObject("/CropBox")] = ArrayObject([FloatObject(v) for v in box])
    writer.add_page(page)

with open("filespace_crop_rotate_test.pdf", "wb") as f:
    writer.write(f)

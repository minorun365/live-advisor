# /// script
# dependencies = ["pillow"]
# ///
"""README の画像を作る。snapshot.sh で書き出したパネルを、デスクトップの壁紙とメニューバーの上に重ねる。

使い方: scripts/readme-image.sh（このファイルを直接呼ぶときは uv run scripts/readme-image.py <パネルのPNG> <出力先>）
"""
import sys
from pathlib import Path

from PIL import Image, ImageFilter

ASSETS = Path(__file__).resolve().parent / "readme-assets"
PANEL_X = 114  # メニューバーのアイコンの下にパネルが来る位置
PANEL_TOP = 68  # メニューバー（56px）の下に少し空ける
BOTTOM_MARGIN = 90


def main(panel_path: str, output_path: str) -> None:
    panel = Image.open(panel_path).convert("RGBA")
    menubar = Image.open(ASSETS / "menubar.png").convert("RGB")
    wallpaper = Image.open(ASSETS / "wallpaper.png").convert("RGB")

    width = menubar.width
    height = PANEL_TOP + panel.height + BOTTOM_MARGIN
    canvas = Image.new("RGB", (width, height))
    # 壁紙はぼかした色の面なので、パネルの高さに合わせて縦に伸ばしても見た目が崩れない
    canvas.paste(wallpaper.resize((width, height - menubar.height), Image.LANCZOS), (0, menubar.height))
    canvas.paste(menubar, (0, 0))

    shadow = Image.new("RGBA", canvas.size, (0, 0, 0, 0))
    alpha = panel.getchannel("A").point(lambda a: int(a * 0.35))
    shadow.paste(Image.new("RGBA", panel.size, (0, 0, 0, 255)), (PANEL_X, PANEL_TOP + 14), alpha)
    shadow = shadow.filter(ImageFilter.GaussianBlur(24))
    canvas = Image.alpha_composite(canvas.convert("RGBA"), shadow)
    canvas.alpha_composite(panel, (PANEL_X, PANEL_TOP))
    canvas.convert("RGB").save(output_path, optimize=True)
    print(output_path, canvas.size)


if __name__ == "__main__":
    main(sys.argv[1], sys.argv[2])

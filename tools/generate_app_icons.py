#!/usr/bin/env python3
"""生成 Bookself iOS 的六款应用图标与设置页预览图。

棕色（用户原图 `Bookself_Icon_brown.png`）是系统主图标，进 AppIcon.appiconset；
蓝色（`Bookself_Icon_blue.png`）沿用旧备选键 `IconBlue`，保证升级后已选蓝色不丢；
其余四款直接取自 `bookself making/renders/` 的源文件，id 与 plist 键、bundle 根
PNG 文件名都用源文件名（去掉 .png），避免顺序或中文名变化造成映射漂移。

用户原图都是 1024×1024、四角 alpha 全 255 的不透明 PNG。iOS 侧只做「原样打包」：
系统会自己套圆角蒙版，原图的留白/底色就是安全区。预览图另行缩小，appiconset 里
的图标不能直接给 Image("AppIcon") 用。
"""
import shutil
import sys
from pathlib import Path

from PIL import Image

ROOT = Path(__file__).resolve().parent.parent
MAKING = ROOT.parent / "bookself making"
BLUE_SRC = Path(sys.argv[1]) if len(sys.argv) > 1 else MAKING / "Bookself_Icon_blue.png"
BROWN_SRC = Path(sys.argv[2]) if len(sys.argv) > 2 else MAKING / "Bookself_Icon_brown.png"
RENDERS = Path(sys.argv[3]) if len(sys.argv) > 3 else MAKING / "renders"
ICON_DIR = ROOT / "Bookself/Resources/AppIcons"
ASSETS = ROOT / "Bookself/Resources/Assets.xcassets"
PRIMARY_ICON = ASSETS / "AppIcon.appiconset/AppIcon-1024.png"

EXTRA_ICONS = [
    ("01_black_bg_brown", "AppIconPreview_01_black_bg_brown"),
    ("02_black_bg_blue", "AppIconPreview_02_black_bg_blue"),
    ("03_brown_bg_brown", "AppIconPreview_03_brown_bg_brown"),
    ("04_blue_bg_blue", "AppIconPreview_04_blue_bg_blue"),
]


def check_source(path: Path) -> Image.Image:
    im = Image.open(path)
    if im.size != (1024, 1024):
        raise SystemExit(f"{path.name}: 期望 1024×1024，实际 {im.size}")
    rgba = im.convert("RGBA")
    alpha = rgba.getchannel("A")
    lo, hi = alpha.getextrema()
    corners = [rgba.getpixel(p)[3] for p in [(0, 0), (1023, 0), (0, 1023), (1023, 1023)]]
    print(f"{path.name}: mode={im.mode} alpha={lo}..{hi} corners={corners}")
    if lo != 255:
        raise SystemExit(f"{path.name}: 含半透明像素，需要先做不透明合成")
    if max(corners) != 255:
        raise SystemExit(f"{path.name}: 四角不透明度过低 {corners}")
    return rgba.convert("RGB")


def write_preview(rgb: Image.Image, name: str, size: int = 256) -> None:
    d = ASSETS / f"{name}.imageset"
    d.mkdir(parents=True, exist_ok=True)
    rgb.resize((size, size), Image.LANCZOS).save(d / f"{name}.png", optimize=True)
    (d / "Contents.json").write_text(
        '{\n  "images" : [\n    {\n      "filename" : "%s.png",\n'
        '      "idiom" : "universal",\n      "scale" : "1x"\n    }\n  ],\n'
        '  "info" : {\n    "author" : "xcode",\n    "version" : 1\n  }\n}\n' % name,
        encoding="utf-8",
    )


def main() -> None:
    blue, brown = check_source(BLUE_SRC), check_source(BROWN_SRC)
    extras = [(icon_id, check_source(RENDERS / f"{icon_id}.png"), preview)
              for icon_id, preview in EXTRA_ICONS]
    ICON_DIR.mkdir(parents=True, exist_ok=True)

    # 棕色是系统主图标：直接进 Asset Catalog，系统自己套圆角蒙版。
    brown.save(PRIMARY_ICON, optimize=True)
    print("wrote Bookself/Resources/Assets.xcassets/AppIcon.appiconset/AppIcon-1024.png")

    # 其余五款是备选：必须是 bundle 根目录的散 PNG，文件名 = plist 键，且不带 @2x。
    for rgb, key in [(blue, "IconBlue")] + [(rgb, icon_id) for icon_id, rgb, _ in extras]:
        rgb.save(ICON_DIR / f"{key}.png", optimize=True)
        print(f"wrote Bookself/Resources/AppIcons/{key}.png")

    write_preview(brown, "AppIconPreviewBrown")
    write_preview(blue, "AppIconPreviewBlue")
    for _, rgb, preview in extras:
        write_preview(rgb, preview)
    print("wrote 6 preview imagesets")

    # 清理旧版留下的「默认」主图标预览与棕色备选 PNG，保证界面只剩这六款。
    for stale in (
        ASSETS / "AppIconPreviewDefault.imageset",
        ICON_DIR / "IconBrown.png",
    ):
        if stale.is_dir():
            shutil.rmtree(stale)
            print(f"removed stale {stale.relative_to(ROOT)}")
        elif stale.exists():
            stale.unlink()
            print(f"removed stale {stale.relative_to(ROOT)}")


if __name__ == "__main__":
    main()

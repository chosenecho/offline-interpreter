"""Small, offline regression checks for Harmony UI resources and ArkUI chains."""
import json
from pathlib import Path
import re
import sys

MAIN = Path(__file__).resolve().parents[1] / "harmony-app/entry/src/main"
SPEAKERS = tuple(f"speaker_{i}" for i in range(6))
# Match literals before comments so URLs and examples inside strings survive.
LEXEME = re.compile(r"""'(?:\\.|[^'\\])*'|"(?:\\.|[^"\\])*"|""" +
                    r"\x60(?:\\.|[^\x60\\])*\x60|//[^\n]*|/\*.*?\*/", re.S)
COLOR = re.compile(r"""\$r\s*\(\s*['"]app\.color\.(\w+)['"]""")
RULES = {
    "system-font": r"\.fontFamily\s*\(",
    "title-inset": r"\btop\s*:\s*(?:64|68|72)\b(?!\.\d)",
    "auto-navigation": r"\bNavigationMode\s*\.\s*Auto\b",
    "opaque-color": r"""\.(?:fontColor|backgroundColor)\s*\(\s*\[?\s*['"]#(?:[a-fA-F0-9]{6}|[fF]{2}[a-fA-F0-9]{6})['"]""",
}


def source_errors(source: str, colors: set[str]) -> list[str]:
    def remove_comment(match):
        value = match[0]
        return re.sub(r"[^\n]", " ", value) if value.startswith("/") else value

    code = LEXEME.sub(remove_comment, source)
    # Mask strings for selector checks. Preserve offsets and line numbers.
    masked = LEXEME.sub(lambda m: re.sub(r"[^\n]", " ", m[0]), code)
    errors = []
    for key, pattern in RULES.items():
        for match in re.finditer(pattern, code if key == "opaque-color" else masked):
            if masked[match.start()].isspace():
                continue
            errors.append(f"{code.count(chr(10), 0, match.start()) + 1}: {key}")
    # ArkUI chains may span lines. Never accept an overflow policy belonging
    # to an adjacent view. Inspect the simple chains used in this project.
    for chain in re.finditer(r"(?:\.\w+\s*\((?:[^()]|\([^()]*\))*\)\s*)+", masked):
        limit = re.search(r"\.maxLines\s*\(\s*1\s*\)", chain[0])
        if limit and not re.search(r"\.textOverflow\s*\([^)]*TextOverflow\.Ellipsis\b", chain[0]):
            line = code.count("\n", 0, chain.start() + limit.start()) + 1
            errors.append(f"{line}: single-line-overflow")
    for match in COLOR.finditer(code):
        if match[1] not in colors and masked[match.start()] == "$":
            errors.append(f"{code.count(chr(10), 0, match.start()) + 1}: missing color {match[1]}")
    return errors


def luminance(color: str) -> float:
    if not re.fullmatch(r"#[0-9a-fA-F]{6}", color):
        raise ValueError(f"expected opaque #RRGGBB for contrast check, got {color}")

    def linear(offset):
        x = int(color[offset:offset + 2], 16) / 255
        return x / 12.92 if x <= 0.04045 else ((x + 0.055) / 1.055) ** 2.4

    return 0.2126 * linear(1) + 0.7152 * linear(3) + 0.0722 * linear(5)


def theme_errors(colors: dict[str, str]) -> list[str]:
    pairs = [(name, bg) for name in (*SPEAKERS, "ink_muted", "accent")
             for bg in ("canvas_bg", "surface_card")]
    pairs.extend([("success", "success_soft"), ("action_fill", "canvas_bg"),
                  ("accent", "playing_highlight_bg")])
    errors = []
    for fg, bg in pairs:
        if fg not in colors or bg not in colors:
            errors.append(f"missing contrast pair {fg}/{bg}")
            continue
        try:
            low, high = sorted([luminance(colors[fg]), luminance(colors[bg])])
        except ValueError as exc:
            errors.append(f"{fg}/{bg}: {exc}")
            continue
        ratio = (high + 0.05) / (low + 0.05)
        if ratio < 4.5:
            errors.append(f"{fg}/{bg} contrast {ratio:.2f} < 4.5")
    return errors


def check(main: Path = MAIN) -> list[str]:
    errors = []
    themes = {}
    for mode in ("base", "dark"):
        path = main / "resources" / mode / "element/color.json"
        entries = json.loads(path.read_text(encoding="utf-8"))["color"]
        colors = {item["name"]: item["value"] for item in entries}
        if len(colors) != len(entries):
            errors.append(f"{mode}: duplicate color name")
        themes[mode] = colors
        errors.extend(f"{mode}: {error}" for error in theme_errors(colors))
    for name in sorted(themes["base"].keys() ^ themes["dark"].keys()):
        errors.append(f"missing theme variant for {name}")
    for folder in ("ui", "pages"):
        sources = sorted((main / "ets" / folder).rglob("*.ets"))
        if not sources:
            errors.append(f"no sources in ets/{folder}")
        for path in sources:
            for error in source_errors(path.read_text(encoding="utf-8"), set(themes["base"])):
                errors.append(f"{path.relative_to(main)}:{error}")
    return errors


if __name__ == "__main__":
    findings = check()
    for finding in findings:
        print(finding, file=sys.stderr)
    if findings:
        sys.exit(1)
    print("Harmony UI design checks passed")

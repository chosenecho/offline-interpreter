"""Compare private uitest trees from one device at two system font settings."""
import argparse
import json
import math
from pathlib import Path

from capture import attrs, rect


GROUPS = {
    'settings': [('标准', '大号')],
    'caption': [('标准', '大号')],
    'language': [('对方说', '翻译为')],
    'resources': [('ModelScope', 'Hugging Face')],
    'advanced': [('较快', '标准整句', '长句连贯'), ('宽松', '标准', '严格')],
}


def measure(tree, labels, density):
    nodes = list(attrs(tree))
    previous = 0
    selected = []
    heights = []
    for label in labels:
        def find(role):
            matches = [a for a in nodes if a['type'] == role and a['text'] == label]
            if len(matches) != 1:
                raise ValueError(f'{label} expected one {role}, found {len(matches)}')
            return matches[0]

        button = find('Button')
        if button['enabled'] != 'true' or button['clickable'] != 'true':
            raise ValueError(f'{label} cannot be activated')
        if button['selected'] == 'true':
            selected.append(label)
        left, top, right, bottom = rect(button)
        if left < previous or min(right - left, bottom - top) < math.floor(44 * density):
            raise ValueError(f'{label} overlapping or smaller than 44 vp')
        previous = right
        x, y, r, b = rect(find('Text'))
        if not (left <= x < r <= right and top <= y < b <= bottom):
            raise ValueError(f'{label} outside button')
        heights.append(b - y)
    if len(selected) != 1:
        raise ValueError('Expected one selected item')
    return heights, selected[0]


def compare(normal, large, labels, density):
    if not math.isfinite(density) or density <= 0:
        raise ValueError('Expected positive px/vp')
    if rect(normal['attributes']) != rect(large['attributes']):
        raise ValueError('Window bounds changed')
    before, first = measure(normal, labels, density)
    after, second = measure(large, labels, density)
    if first != second:
        raise ValueError('Selected item changed')
    if any(b <= a for a, b in zip(before, after)):
        raise ValueError(f'{labels} did not all grow: {before} -> {after}')
    return before, after


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('normal', type=Path)
    parser.add_argument('large', type=Path)
    parser.add_argument('--density', type=float, required=True, help='Device pixels per vp')
    parser.add_argument('--pages', nargs='+', choices=GROUPS, default=list(GROUPS))
    args = parser.parse_args()
    for page in args.pages:
        trees = [json.loads((folder / f'{page}.json').read_text(encoding='utf8'))
                 for folder in (args.normal, args.large)]
        for labels in GROUPS[page]:
            before, after = compare(*trees, labels, args.density)
            print(page, labels, before, '->', after)


if __name__ == '__main__':
    main()

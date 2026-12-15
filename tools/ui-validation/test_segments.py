import unittest

from check_segments import compare


def fixture(height, selected='标准', touch=154):
    def node(**attrs):
        return {'attributes': attrs, 'children': []}
    tree = node(type='Root', bounds='[0,0][1280,2832]')
    for i, label in enumerate(('标准', '大号')):
        x = i * 200
        button = node(type='Button', text=label, clickable='true', enabled='true',
                      selected=str(label == selected).lower(), bounds=f'[{x},0][{x+200},{touch}]')
        button['children'].append(node(type='Text', text=label, bounds=f'[{x},0][{x+100},{height}]'))
        tree['children'].append(button)
    return tree


class SegmentTests(unittest.TestCase):
    def check_pair(self, other):
        return compare(fixture(63), other, ('标准', '大号'), 3.5)

    def test_grows(self):
        self.assertEqual(self.check_pair(fixture(91)), ([63, 63], [91, 91]))

    def test_regressions(self):
        for tree in [fixture(63), fixture(91, '大号'), fixture(91, ''), fixture(91, touch=126), fixture(170)]:
            with self.subTest(tree=tree), self.assertRaises(ValueError):
                self.check_pair(tree)

    def test_one_label_stuck(self):
        sample = fixture(91)
        sample['children'][1] = fixture(63)['children'][1]
        with self.assertRaises(ValueError):
            self.check_pair(sample)

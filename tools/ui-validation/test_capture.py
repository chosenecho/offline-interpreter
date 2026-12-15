import json
from pathlib import Path
import subprocess
import unittest
from unittest.mock import Mock

from capture import Device, check_anchor, check_layout, safe_edges


def tree(*nodes):
    def node(key, bounds='[20,150][100,200]', **extra):
        return dict(attributes=dict(id=key, text='', bounds=bounds, type='Button',
                                    enabled='true', clickable='true') | extra, children=[])
    root = node('', '[0,0][1280,2832]')
    root['children'] = [node(n) if isinstance(n, str) else node(*n) for n in nodes]
    return root


WINDOWS = """interpreter0 0 334 123 1
Focus window: 123
SCBStatusBar23 0 1 2 [ 0 0 1280 136 ]
SCBGestureNavBar15 0 1 3 [ 0 2734 1280 98 ]
 - audiocapturer stream size : """


class CaptureTest(unittest.TestCase):
    def setUp(self):
        self.device = Device.__new__(Device)
        self.device.out = None
        self.device.tree = Mock()
        self.device.invoke = Mock()
        self.device.shell = Mock()

    def test_audio_fail_closed(self):
        for tail in ('', '1', '1\ncapturerState : 2', '1\ncapturerState : 99'):
            self.device.shell.return_value = WINDOWS + tail
            with self.assertRaises(RuntimeError):
                self.device.check()
        for tail in ('0', '1\ncapturerState : 1', '1\ncapturerState : 3'):
            self.device.shell.return_value = WINDOWS + tail
            self.device.check()

    def test_focus(self):
        self.device.shell.return_value = WINDOWS.replace('window: 123', 'window: 12') + '0'
        with self.assertRaises(RuntimeError):
            self.device.check()

    def test_layout_timeout_rechecks_and_uses_only_fresh_result(self):
        self.device.prefix = '/data/local/tmp/test'
        timeout = subprocess.TimeoutExpired('dumpLayout', 25)
        self.device.shell.side_effect = [WINDOWS + '0', timeout, WINDOWS + '0', '', '']
        sample = tree('btn_settings')
        def receive(*args):
            Path(args[-1]).write_text(json.dumps(sample), encoding='utf8')
        self.device.run = Mock(side_effect=receive)
        self.assertEqual(Device.tree(self.device), sample)
        calls = self.device.shell.call_args_list
        self.assertEqual(calls[0], calls[2])
        first, second = calls[1].args[-1], calls[3].args[-1]
        self.assertNotEqual(first, second)
        self.assertEqual(self.device.run.call_args.args[2], second)
        self.assertEqual(calls[4].args, ('rm', '-f', first, second))
        self.device.invoke.assert_not_called()

    def test_layout_retry_stops_on_lost_focus_active_audio_or_second_timeout(self):
        self.device.prefix = '/data/local/tmp/test'
        timeout = subprocess.TimeoutExpired('dumpLayout', 25)
        for outputs, error, count in [
            (['Focus window: 999'], RuntimeError, 1),
            ([WINDOWS + '1\ncapturerState : 2'], RuntimeError, 1),
            ([WINDOWS + '0', timeout], subprocess.TimeoutExpired, 2),
        ]:
            self.device.shell = Mock(side_effect=[WINDOWS + '0', timeout, *outputs, ''])
            with self.assertRaises(error):
                Device.tree(self.device)
            calls = self.device.shell.call_args_list
            self.assertEqual(sum(c.args[:2] == ('uitest', 'dumpLayout') for c in calls), count)
            self.assertEqual(calls[-1].args[:2], ('rm', '-f'))
        self.device.invoke.assert_not_called()

    def test_layout(self):
        edges = safe_edges(WINDOWS)
        self.assertEqual(edges, (136, 2734))
        for bounds in ('[1,199][4,240]', '[1,300][4,2735]', '[1,201][1281,220]'):
            with self.assertRaises(RuntimeError):
                check_layout(tree('header', ('action', bounds)), ['header', 'action'], *edges)
        check_layout(tree('header', ('action', '[1,200][4,240]')), ['header', 'action'], *edges)

    def test_status_overlay(self):
        with self.assertRaises(RuntimeError):
            safe_edges(WINDOWS, 'GestureTopBar')
        overlay = WINDOWS.replace('1280 136', '1280 203') + '\nSCBGestureTopBar22 0 2 3 [ 0 0 1280 136 ]'
        self.assertEqual(safe_edges(overlay), (203, 2734))
        self.assertEqual(safe_edges(overlay, 'GestureTopBar'), (136, 2734))

    def test_reading_anchor(self):
        def example(count, y):
            sample = tree('preview_display', ('record', f'[20,{y}][80,500]'), ('badge', '[25,600][45,650]'))
            sample['children'][1]['attributes']['text'] = '01:08'
            sample['children'][2]['attributes']['text'] = f'{count} 条新字幕'
            return sample
        check_anchor(example(1, 400), example(3, 400))
        with self.assertRaises(RuntimeError):
            check_anchor(example(1, 400), example(3, 401))
        with self.assertRaises(RuntimeError):
            check_anchor(example(1, 400), example(1, 400))

    def test_refuse_unsafe_actions(self):
        for key in ('show_original', '大号', 'btn_interpret', 'session_control', '永久删除'):
            self.device.tree.return_value = tree(key)
            with self.assertRaises(RuntimeError):
                self.device.step('hit=' + key)
        self.device.invoke.assert_not_called()

    def test_duplicate(self):
        self.device.tree.return_value = tree('btn_settings', 'btn_settings')
        with self.assertRaises(RuntimeError):
            self.device.step('hit=btn_settings')
        self.device.invoke.assert_not_called()

    def test_preview(self):
        self.device.tree.return_value = tree('preview_display', '大号')
        self.device.step('hit=大号')
        self.device.invoke.assert_called_once_with('click', 60, 175)

    def test_no_evidence_by_default(self):
        self.device.tree.return_value = tree('btn_settings')
        with self.assertRaises(ValueError):
            self.device.step('home')

    def test_history_not_saved(self):
        self.device.out = True
        self.device.tree.return_value = tree('')
        self.device.tree.return_value['children'][0]['attributes']['type'] = 'TextInput'
        with self.assertRaises(RuntimeError):
            self.device.step('sidebar')

    def test_latest_must_disappear(self):
        t = tree('preview_control', '')
        t['children'][1]['attributes']['text'] = '4 条新字幕'
        self.device.tree.return_value = t
        with self.assertRaises(RuntimeError):
            self.device.step('latest')

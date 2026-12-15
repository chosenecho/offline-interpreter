"""Collect private HarmonyOS UI evidence for an already foregrounded 耳边译."""
import argparse
import json
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import time
import uuid

BUNDLE = 'com.offline.interpreter'
DEFAULT_HDC = r'C:\Program Files\Huawei\DevEco Studio\sdk\default\openharmony\toolchains\hdc.exe'
SAFE = set("""
btn_settings btn_open_sidebar btn_language preview_more preview_extend preview_display
preview_control preview_yes preview_no preview_end 听译环境检查 离线资源 播报音色 播报语速
声纹与多人区分 专有名词 存储与隐私 使用指南与常见问题 体验示例对话 高级设置 关于耳边译
运行与诊断 管理 筛选 多选 回收站 第三方开源声明
""".split())


def attrs(tree):
    yield tree['attributes']
    for child in tree['children']:
        yield from attrs(child)


def rect(node):
    return tuple(map(int, re.findall(r'-?\d+', node['bounds'])))


def one(nodes, key):
    found = [a for a in nodes if key in (a['id'], a['text'])]
    if len(found) != 1:
        raise RuntimeError('Missing or ambiguous: ' + key)
    return found[0]


def check_layout(tree, keys, top, bottom):
    nodes = list(attrs(tree))
    left, _, right, _ = rect(tree['attributes'])
    for key in keys:
        x, y, r, b = rect(one(nodes, key))
        if not (left <= x < r <= right and top <= y < b <= bottom):
            raise RuntimeError('Clipped or unsafe control: ' + key)
        top = b


def safe_edges(windows, top_bar='StatusBar'):
    def area(bar):
        match = re.search(r'^SCB' + bar + r'\d*\s+0\s+.*?\[\s*(\d+)\s+(\d+)\s+(\d+)\s+(\d+)', windows, re.M)
        if not match:
            raise RuntimeError('Missing system bar: ' + bar)
        return int(match[2]), int(match[4])
    return sum(area(top_bar)), area('GestureNavBar')[0]


def reading_anchor(tree):
    nodes = list(attrs(tree))
    # Exclude header, moving playback clock and unread counter. The example
    # repeats every 25 s, so keep record timestamps as well as text and bounds.
    top = rect(one(nodes, 'preview_display'))[3]
    badges = [a for a in nodes if re.fullmatch(r'[1-9]\d* 条新字幕', a['text'])]
    if len(badges) != 1:
        raise RuntimeError('Expected one unread count')
    bottom = rect(badges[0])[1]
    rows = [(a['text'], rect(a)) for a in nodes
            if a['text'] and top <= rect(a)[1] < rect(a)[3] <= bottom]
    if not rows:
        raise RuntimeError('No visible captions')
    return rows, int(badges[0]['text'].split()[0])


def check_anchor(first, later):
    rows, count = reading_anchor(first)
    new_rows, new_count = reading_anchor(later)
    if rows != new_rows or count >= new_count:
        raise RuntimeError('Reading position changed or unread count did not grow')
    print('PASS stable captions', len(rows), 'unread', count, '->', new_count)


def font_pages(device):
    """Read-only navigation. Capture the same controls at one system size."""
    for step in (
        'expect=btn_settings', 'hit=btn_language', 'wait=1', 'language', 'back',
        'hit=btn_settings', 'wait=1', 'settings', 'hit=离线资源', 'wait=1', 'resources',
        'up', 'resources-end', 'back', 'up', 'hit=高级设置', 'wait=1', 'advanced', 'back',
        'hit=体验示例对话', 'hit=preview_display', 'wait=1', 'caption', 'back',
        'expect=preview_control', 'back', 'expect=设置', 'back', 'expect=btn_settings',
    ):
        device.step(step)


def smoke(device):
    windows = device.check()
    edges = safe_edges(windows)

    def page(name, *keys):
        tree = device.tree()
        check_layout(tree, keys, *edges)
        if device.out:
            device.capture(name, tree)
        print('PASS', *keys, flush=True)

    def run(*steps):
        for step in steps:
            device.step(step)

    home = device.tree()
    x, y, right, bottom = rect(one(list(attrs(home)), 'btn_settings'))
    if y < edges[0]:
        # An expanded status overlay can be taller than the actual top gesture
        # inset. Report this separately and verify the top of the button responds.
        gesture = safe_edges(windows, 'GestureTopBar')
        print('WARN status window', edges[0], 'gesture inset', gesture[0], flush=True)
        check_layout(home, ['btn_settings', 'btn_interpret'], *gesture)
        probe = y + (bottom - y) // 12
        if probe >= edges[0]:
            raise RuntimeError('Status overlap too small to probe reliably')
        device.invoke('click', (x+right)//2, probe)
        edges = gesture
    else:
        check_layout(home, ['btn_settings', 'btn_interpret'], *edges)
        run('hit=btn_settings')
    page('settings', 'HdsTitleBar', '听译环境检查', '离线资源')
    run('hit=离线资源')
    page('models', 'HdsTitleBar', '首选下载源')
    run('back', 'up', 'hit=体验示例对话')
    page('preview', 'HdsTitleBar', 'preview_display', 'preview_control')
    run('hit=preview_more', 'hit=preview_extend', 'expect=连续阅读',
        'hit=preview_control', 'hit=preview_yes', 'expect=已暂停',
        'hit=preview_control', 'expect=示例播放中', 'hit=preview_display', 'hit=标准')
    sample = '我们下周五再见。'
    before = rect(one(list(attrs(device.tree())), sample))
    run('hit=大号')
    after = rect(one(list(attrs(device.tree())), sample))
    if after[3] - after[1] <= before[3] - before[1]:
        raise RuntimeError('Sample did not grow')
    original = 'See you next Friday.'
    visible = any(a['text'] == original for a in attrs(device.tree()))
    run('hit=show_original', ('absent=' if visible else 'expect=') + original,
        'back', 'wait=30', 'down', 'wait=6')
    if device.out:
        run('anchor', 'wait=10', 'anchor-later')
        check_anchor(*(json.loads((device.out / name).read_text(encoding='utf8'))
                       for name in ('anchor.json', 'anchor-later.json')))
    run('latest', 'back',
        'expect=设置', 'back', 'expect=btn_settings')
    print('PASS preview and navigation')


class Device:
    def __init__(self, out, hdc, target=None):
        self.cmd = [hdc]
        targets = self.run('list', 'targets').split()
        if not target and len(targets) == 1:
            target = targets[0]
        if not target or target == '[Empty]' or target not in targets:
            raise RuntimeError('Select a connected --target')
        self.cmd += ['-t', target]
        self.out = out
        self.prefix = '/data/local/tmp/ear-' + uuid.uuid4().hex

    def run(self, *args):
        return subprocess.check_output([*self.cmd, *args], timeout=25).decode('utf8', 'replace')

    def shell(self, *args):
        return self.run('shell', *args)

    def check(self):
        for _ in range(3):
            windows = self.shell('hidumper -s WindowManagerService -a -a; hidumper -s AudioPolicyService')
            focus = re.search(r'Focus window: (\d+)', windows)
            if focus:
                break
        if not focus or not re.search(r'^interpreter\d*\s+\d+\s+\d+\s+' + focus[1] + r'\s', windows, re.M):
            raise RuntimeError('App lost focus or device locked')
        counts = re.findall(r'audiocapturer stream size\s*:\s*(\d+)', windows)
        states = re.findall(r'capturerState\s*:\s*(-?\d+)', windows)
        # AudioState.PREPARED / STOPPED. Reject RUNNING and unknown/missing data.
        if counts != [str(len(states))] or set(states) - {'1', '3'}:
            raise RuntimeError('Cannot confirm idle audio input')
        return windows

    def keyboard(self):
        nodes = list(attrs(self.tree()))
        if not any(a['text'] in ('对话记录', '管理对话') for a in nodes):
            raise RuntimeError('Search only inside history')
        fields = [a for a in nodes if a['type'] == 'TextInput']
        if len(fields) != 1:
            raise RuntimeError('Missing or ambiguous search')
        x, y, r, b = rect(fields[0])
        self.invoke('click', (x+r)//2, (y+b)//2)
        nodes = list(attrs(self.tree()))
        fields = [a for a in nodes if a['type'] == 'TextInput' and a['focused'] == 'true']
        if len(fields) != 1:
            raise RuntimeError('Search did not gain focus')
        print('Search focused', fields[0]['bounds'])
        self.invoke('keyEvent', 'Back')

    def tree(self):
        self.check()
        # A timed-out device command might still write its result. Never use
        # that path for the retry or a subsequent UI step.
        path = self.prefix + '-' + uuid.uuid4().hex + '.json'
        paths = [path]
        try:
            try:
                self.shell('uitest', 'dumpLayout', '-b', BUNDLE, '-p', path)
            except subprocess.TimeoutExpired:
                print('WARN dumpLayout timed out, checking focus and audio before one retry', flush=True)
                self.check()
                path = self.prefix + '-' + uuid.uuid4().hex + '.json'
                paths.append(path)
                self.shell('uitest', 'dumpLayout', '-b', BUNDLE, '-p', path)
            with tempfile.TemporaryDirectory() as tmp:
                file = Path(tmp) / 'tree.json'
                self.run('file', 'recv', path, str(file))
                tree = json.loads(file.read_text(encoding='utf8'))
        finally:
            self.shell('rm', '-f', *paths)
        if not tree['children']:
            raise RuntimeError('No visible app nodes')
        return tree

    def capture(self, name, tree):
        if any(a['type'] in ('TextInput', 'TextArea') or a['text'] in ('对话记录', '管理对话') for a in attrs(tree)):
            raise RuntimeError('Refusing to save history or user input')
        if not re.fullmatch('[a-z0-9-]+', name):
            raise ValueError('Use a lowercase ASCII capture name')
        path = self.prefix + '.png'
        local = self.out / (name + '.png')
        if local.exists():
            raise FileExistsError(local)
        self.check()
        try:
            self.shell('uitest', 'screenCap', '-p', path)
            with tempfile.TemporaryDirectory() as tmp:
                candidate = Path(tmp) / 'evidence.png'
                self.run('file', 'recv', path, str(candidate))
                self.check()
                data = candidate.read_bytes()
                if not data.startswith(b'\x89PNG\r\n\x1a\n'):
                    raise RuntimeError('Missing PNG')
                local.write_bytes(data)
        finally:
            self.shell('rm', '-f', path)
        local.with_suffix('.json').write_text(json.dumps(tree, ensure_ascii=False), encoding='utf8')
        print(name, flush=True)

    def invoke(self, *action):
        self.check()
        self.shell('uitest', 'uiInput', *map(str, action))
        time.sleep(.42)

    def step(self, command):
        kind, sep, key = command.partition('=')
        if kind == 'wait':
            time.sleep(float(key))
            return
        if kind == 'keyboard':
            self.keyboard()
            return
        tree = self.tree()
        nodes = list(attrs(tree))
        if kind == 'back':
            self.invoke('keyEvent', 'Back')
        elif kind in ('up', 'down'):
            x, y, r, b = rect(tree['attributes'])
            start, end = (b*3//4, b//3) if kind == 'up' else (b//3, b*3//4)
            self.invoke('swipe', r//2, start, r//2, end, 2200)
        elif kind == 'list':
            for a in nodes:
                if a['id'] in SAFE or a['text'] in SAFE:
                    print(a['bounds'], a['id'] if a['id'] in SAFE else a['text'])
        elif kind == 'latest':
            badges = [a for a in nodes if re.fullmatch(r'[1-9]\d* 条新字幕', a['text'])]
            if len(badges) != 1 or not any(a['id'] == 'preview_control' for a in nodes):
                raise RuntimeError('Expected a single unread count in preview')
            x, y, r, b = rect(badges[0])
            print(badges[0]['text'], badges[0]['bounds'])
            self.invoke('click', (x+r)//2, (y+b)//2)
            if any(re.fullmatch(r'(?:\d+ 条新字幕|回到最新)', a['text']) for a in attrs(self.tree())):
                raise RuntimeError('Did not resume following')
        elif kind in ('hit', 'expect', 'absent'):
            match = [a for a in nodes if key and key in (a['id'], a['text'])]
            if kind == 'absent':
                if match:
                    raise RuntimeError('Still visible: ' + key)
                return
            if not match:
                raise RuntimeError('Missing: ' + key)
            if kind == 'expect':
                return
            if key.startswith(('preview_', 'btn_')):
                match = [a for a in match if a['id'] == key]
            if key in ('大号', '标准', 'show_original'):
                if not any(a['id'] == 'preview_display' for a in nodes):
                    raise RuntimeError('Caption changes allowed only inside the preview')
                if key != 'show_original':
                    match = [a for a in match if a['type'] == 'Button' and a['clickable'] == 'true']
            elif key not in SAFE:
                raise RuntimeError('Action outside read-only navigation and preview')
            if len(match) != 1 or match[0]['enabled'] != 'true':
                raise RuntimeError('Ambiguous or disabled: ' + key)
            x, y, r, b = rect(match[0])
            left, top, right, bottom = rect(tree['attributes'])
            if not (left <= x < r <= right and top <= y < b <= bottom):
                raise RuntimeError('Empty bounds: ' + key)
            self.invoke('click', (x+r)//2, (y+b)//2)
        elif not sep and self.out is not None:
            self.capture(kind, tree)
        else:
            raise ValueError(command)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--hdc', default=shutil.which('hdc') or DEFAULT_HDC)
    parser.add_argument('--target')
    parser.add_argument('--suite', choices=['smoke', 'history', 'fonts'])
    parser.add_argument('--evidence', action='store_true', help='Allow private PNG and JSON in a new temp directory')
    parser.add_argument('steps', nargs='*')
    args = parser.parse_intermixed_args()
    if bool(args.steps) == bool(args.suite):
        parser.error('Choose a suite or individual steps')
    if args.suite == 'fonts' and not args.evidence:
        parser.error('The fonts comparison needs --evidence to save the two runs')
    out = Path(tempfile.mkdtemp(prefix='ear-ui-')) if args.evidence else None
    if out:
        print(out, flush=True)
    device = Device(out, args.hdc, args.target)
    if args.suite == 'fonts':
        font_pages(device)
    elif args.suite == 'smoke':
        smoke(device)
    elif args.suite == 'history':
        args.steps = ['hit=btn_open_sidebar', 'expect=对话记录', 'keyboard', 'hit=管理',
                      'expect=管理对话', 'hit=回收站', 'back', 'expect=对话记录', 'back', 'expect=btn_settings']
    for step in args.steps:
        device.step(step)


if __name__ == '__main__':
    main()

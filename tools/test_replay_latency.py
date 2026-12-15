import contextlib
import io
import json
from pathlib import Path
import tempfile
import unittest

from replay_latency import analyze, main, percentiles, timing, tokens


def turn(text, end, done):
    return dict(source=text, translation='private result', cause='silence', audioStartMs=0,
                audioEndMs=end, asrCommittedRelMs=done - 25, translationDoneRelMs=done,
                asrMs=55, speakerMs=10, translateMs=20, prefillMs=4, decodeMs=15,
                e2eLatencyMs=max(0, done - end))


def metrics(*items):
    return dict(schemaVersion=2, audioDurationMs=500, targetLang='zh', turns=list(items),
                turnCount=len(items), speakerCount=1, subtitles=[{}])


REF = dict(durationMs=500, sentences=[dict(text='One', end_ms=100), dict(text='Two three', end_ms=300)])


class ReplayLatencyTest(unittest.TestCase):
    def test_cli_reference_and_pool_are_exclusive(self):
        with tempfile.TemporaryDirectory() as folder:
            report = Path(folder) / 'metrics.json'
            report.write_text(json.dumps(metrics(turn('one two three', 330, 400))), encoding='utf8')
            ref = Path(folder) / 'ref.json'
            ref.write_text(json.dumps(REF), encoding='utf8')
            with contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit) as exc:
                main([str(report), '--reference', str(ref), '--pool'])
            self.assertEqual(exc.exception.code, 2)
            with contextlib.redirect_stdout(io.StringIO()) as out:
                main([str(report), '--reference', str(ref)])
            self.assertTrue(json.loads(out.getvalue())[0]['reference']['exactTokens'])
            with contextlib.redirect_stdout(io.StringIO()) as out:
                main([str(report), '--pool'])
            self.assertEqual(json.loads(out.getvalue())['turns'], 1)

    def test_normalization(self):
        self.assertEqual(tokens("彭說 It's 3.5%."), ['彭', '說', "it's", '3', '5', 'percent'])

    def test_nearest_rank(self):
        self.assertEqual(percentiles([40, 10, 30, 20]), {'p50': 20, 'p90': 40})
        self.assertIsNone(percentiles([]))

    def test_pool_weights_turns_and_omits_missing_translations(self):
        rows = [dict(e2eMs=500), dict(e2eMs=10), dict(e2eMs=20), dict(endToCommitMs=0)]
        self.assertEqual(timing(rows)['e2eMs'], {'p50': 20, 'p90': 500})
        self.assertIsNone(timing(rows)['asrMs'])

    def test_non_additive_stages_and_privacy(self):
        report = analyze(metrics(turn('private source', 100, 150)))
        t = report['turns'][0]
        self.assertEqual(t['endToCommitMs'] + t['nonTranslateMs'] + t['translateMs'], t['e2eMs'])
        self.assertEqual(t['nonTranslateMs'], 5)
        self.assertNotIn('private', json.dumps(report))
        self.assertIsNone(report['reported']['schedMaxWaitMs'])

    def test_signed_offset_and_floor(self):
        t = analyze(metrics(turn('one', 300, 299)))['turns'][0]
        self.assertEqual((t['endToCommitMs'], t['e2eMs']), (-26, 0))

    def test_split_waits_for_all_parts(self):
        r = analyze(metrics(turn('one', 110, 150), turn('two', 200, 380),
                            turn('three', 290, 360)), REF)['reference']
        self.assertEqual(r['completionDelaysMs'], [50, 80])
        self.assertEqual(r['nativeEndMinusRefMs'], [10, -10])
        self.assertEqual((r['missingBoundaries'], r['extraBoundaries']), (0, 1))
        self.assertEqual((r['missingPositions'], r['extraPositions']), ([], [2]))

    def test_merge_observes_single_end(self):
        r = analyze(metrics(turn('one two three', 330, 400)), REF)['reference']
        self.assertEqual(r['completionDelaysMs'], [300, 100])
        self.assertEqual(r['nativeEndMinusRefMs'], [None, 30])
        self.assertEqual(r['missingBoundaries'], 1)
        self.assertEqual((r['missingPositions'], r['extraPositions']), ([1], []))

    def test_misaligned_words(self):
        r = analyze(metrics(turn('one free three', 330, 400)), REF)
        self.assertEqual(r['reference'], {'exactTokens': False})

    def test_same_words_and_speaker_count_but_wrong_owner(self):
        ref = dict(REF, sentences=[dict(s, speaker=name)
                                   for s, name in zip(REF['sentences'], ['A', 'B'])])
        m = metrics(dict(turn('one', 100, 150), speakerId='X'),
                    dict(turn('two', 200, 300), speakerId='X'),
                    dict(turn('three', 300, 390), speakerId='Y'))
        m.update(speakerCount=2, subtitles=[dict(speakerId='X', originalText='one two'),
                                         dict(speakerId='Y', originalText='three')])
        r = analyze(m, ref)['reference']
        self.assertEqual((r['missingBoundaries'], r['extraBoundaries']), (0, 1))
        for layer in ['turns', 'cards']:
            self.assertEqual(r['speakerChanges'][layer],
                             {'positions': [2], 'missing': [1], 'extra': [2]})
        # Card reassignment does not imply correcting the underlying turns.
        m['subtitles'] = [dict(speakerId='Y', originalText='one'),
                          dict(speakerId='X', originalText='two three')]
        r = analyze(m, ref)['reference']['speakerChanges']
        self.assertEqual(r['cards']['missing'], [])
        self.assertEqual(r['turns']['missing'], [1])
        m['subtitles'][0]['originalText'] = 'unknown'
        self.assertIsNone(analyze(m, ref)['reference']['speakerChanges']['cards'])
        m['turns'][0]['speakerId'] = None
        self.assertIsNone(analyze(m, ref)['reference']['speakerChanges']['turns'])

    def test_empty_translation_not_counted_as_zero_delay(self):
        t = turn('one two three', 300, 400)
        t.update(translation='', translationDoneRelMs=0, e2eLatencyMs=0)
        r = analyze(metrics(t), REF)
        self.assertEqual(r['reference']['completionDelaysMs'], [None, None])
        self.assertEqual(r['emptyTranslations'], 1)
        self.assertIsNone(r['timing']['e2eMs'])

    def test_partial_stats(self):
        m = metrics(turn('one', 100, 150))
        m.update(partialStepCount=1, partials=[dict(startRelMs=98, inputEndMs=100,
                                                   doneRelMs=145, committed=1)])
        p = analyze(m)['partialStats']
        self.assertEqual(p['startMinusInputEndMs']['p50'], -2)
        self.assertEqual(p['durationMs']['p50'], 47)
        with self.assertRaises(ValueError):
            analyze(dict(m, partialStepCount=2))

    def test_invalid_data_fails_closed(self):
        m = metrics(turn('one', 100, 150))
        for bad in [metrics(), dict(m, schemaVersion=1), dict(m, turnCount=2),
                    dict(m, audioDurationMs=50), metrics(dict(m['turns'][0], e2eLatencyMs=60)),
                    metrics(dict(m['turns'][0], speakerMs=False))]:
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                analyze(bad)
        with self.assertRaises(ValueError):
            analyze(m, dict(REF, durationMs=600))

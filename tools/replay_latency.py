"""Analyze schema-v2 offline replay files without exposing transcript content."""
import argparse
from itertools import accumulate
import json
import math
from pathlib import Path
import re


def tokens(text):
    """English words and Han characters, as in the engine's score_replay.py."""
    text = re.sub(r"(\d+(?:\.\d+)?)%", r"\1 percent", text.lower())
    return re.findall(r"[a-z0-9']+|[\u4e00-\u9fff]", text)


def percentiles(values):
    if not values:
        return None
    ordered = sorted(values)
    return {f'p{p}': ordered[math.ceil(p * len(ordered) / 100) - 1] for p in (50, 90)}


def timing(rows):
    keys = ('endToCommitMs', 'commitToDoneMs', 'translateMs', 'nonTranslateMs',
            'asrMs', 'speakerMs', 'prefillMs', 'decodeMs', 'e2eMs')
    return {key: percentiles([row[key] for row in rows if key in row]) for key in keys}


def milliseconds(record, key):
    value = record.get(key)
    if type(value) is not int or value < 0:
        raise ValueError(f'Invalid or absent {key}')
    return value


def speaker_changes(rows, key, ends):
    labels = [row.get(key) for row in rows]
    if not labels or any(not isinstance(s, str) or not s.strip() for s in labels):
        return None
    return [n for n, a, b in zip(ends, labels, labels[1:]) if a != b]


def compare_speakers(sentences, expected, turns, observed, cards, words):
    # Speaker IDs are local to each run. Compare where the label changes,
    # independent of its spelling and separately for turns and rendered cards.
    required = speaker_changes(sentences, 'speaker', expected)
    if required is None:
        return None

    def difference(actual):
        if actual is None:
            return None
        return {'positions': actual, 'missing': sorted(set(required) - set(actual)),
                'extra': sorted(set(actual) - set(required))}

    card_tokens = [tokens(card.get('originalText') or '') for card in cards]
    aligned = all(card_tokens) and [w for row in card_tokens for w in row] == words
    card_ends = list(accumulate(map(len, card_tokens)))
    return {'expected': required, 'turns': difference(speaker_changes(turns, 'speakerId', observed)),
            'cardsExactTokens': aligned,
            'cards': difference(speaker_changes(cards, 'speakerId', card_ends)) if aligned else None}


def reference_stats(turns, reference, duration, cards):
    """Compare token offsets only on identical normalized streams."""
    if reference.get('durationMs') != duration:
        raise ValueError('Reference duration does not match audio')
    sentences = reference.get('sentences')
    if not sentences:
        raise ValueError('Empty reference')
    ref = [tokens(s['text']) for s in sentences]
    hyp = [tokens(t['source']) for t in turns]
    times = [milliseconds(s, 'end_ms') for s in sentences]
    if times[-1] > duration or any(a >= b for a, b in zip(times, times[1:])):
        raise ValueError('Invalid reference timing')
    words = [w for row in ref for w in row]
    if not all(ref + hyp) or words != [w for row in hyp for w in row]:
        return {'exactTokens': False}
    expected = list(accumulate(map(len, ref)))
    observed = list(accumulate(map(len, hyp)))
    # A merged turn completes all sentences it covers. For a split sentence
    # wait for every contributing turn, even if completions arrive out of order.
    delays, offsets = [], []
    first = 0
    for end, time in zip(expected, times):
        last = first
        while observed[last] < end:
            last += 1
        hits = turns[first:last + 1]
        delays.append(max(t['translationDoneRelMs'] for t in hits) - time
                      if all(t['translation'].strip() for t in hits) else None)
        # A merged turn has no separate native endpoint for an inside sentence.
        boundary = observed[last] == end
        offsets.append(hits[-1]['audioEndMs'] - time if boundary else None)
        first = last + 1 if boundary else last
    missing = sorted(set(expected) - set(observed))
    extra = sorted(set(observed) - set(expected))
    return {'exactTokens': True, 'missingBoundaries': len(missing), 'extraBoundaries': len(extra),
            'missingPositions': missing, 'extraPositions': extra, 'completionDelaysMs': delays,
            'speakerChanges': compare_speakers(sentences, expected, turns, observed, cards, words),
            'nativeEndMinusRefMs': offsets, 'completed': sum(v is not None for v in delays),
            'completedMs': percentiles([v for v in delays if v is not None])}


def partial_stats(metrics):
    if 'partials' not in metrics:
        return None
    steps = metrics['partials']
    if metrics['partialStepCount'] != len(steps):
        raise ValueError('Partial count mismatch')
    lag, costs = [], []
    for step in steps:
        start = milliseconds(step, 'startRelMs')
        done = milliseconds(step, 'doneRelMs')
        if done < start:
            raise ValueError('Invalid partial timing')
        lag.append(start - milliseconds(step, 'inputEndMs'))
        costs.append(done - start)
    return {'count': len(steps), 'startMinusInputEndMs': percentiles(lag),
            'durationMs': percentiles(costs), 'committed': sum(s['committed'] for s in steps),
            'skippedBusy': metrics.get('skippedBusyPartialCount')}


def analyze(metrics, reference=None):
    if metrics.get('schemaVersion') != 2:
        raise ValueError('Expected schemaVersion 2')
    turns = metrics['turns']
    if not turns or len(turns) != metrics['turnCount']:
        raise ValueError('Empty or incomplete turn data')
    duration = milliseconds(metrics, 'audioDurationMs')
    rows = []
    for turn in turns:
        start = milliseconds(turn, 'audioStartMs')
        end = milliseconds(turn, 'audioEndMs')
        if not start <= end <= duration:
            raise ValueError('Invalid audio range')
        commit = milliseconds(turn, 'asrCommittedRelMs')
        row = {'cause': turn['cause'], 'endToCommitMs': commit - end,
               'asrMs': milliseconds(turn, 'asrMs'), 'speakerMs': milliseconds(turn, 'speakerMs')}
        if turn['translation'].strip():
            done = milliseconds(turn, 'translationDoneRelMs')
            elapsed = milliseconds(turn, 'translateMs')
            e2e = milliseconds(turn, 'e2eLatencyMs')
            if done < commit or e2e != max(0, done - end):
                raise ValueError('Inconsistent translation timestamps')
            # Keep signed residuals. Commit can precede an estimated audio
            # endpoint, and the engine floors reported e2eLatencyMs at zero.
            row.update(e2eMs=e2e, commitToDoneMs=done - commit, translateMs=elapsed,
                       nonTranslateMs=done - commit - elapsed,
                       prefillMs=milliseconds(turn, 'prefillMs'), decodeMs=milliseconds(turn, 'decodeMs'))
        rows.append(row)
    perf = metrics.get('perf') or {}
    result = {'target': metrics['targetLang'], 'durationMs': duration, 'turnCount': len(rows),
              'wallElapsedMs': metrics.get('wallElapsedMs'),
              'segmentsWithTurns': len({t['segmentId'] for t in turns})
              if all('segmentId' in t for t in turns) else None,
              'partialStats': partial_stats(metrics),
              'cards': len(metrics['subtitles']), 'speakers': metrics['speakerCount'],
              'emptyTranslations': sum('e2eMs' not in row for row in rows),
              'timing': timing(rows),
              'reported': {key: perf.get(key) for key in
                           ('asrEncoderMsTotal', 'asrPrefillMsTotal', 'asrDecodeMsTotal',
                            'asrQueueWaitMsTotal', 'asrLockWaitMsTotal', 'schedMaxWaitMs')},
              'turns': rows}
    if reference is not None:
        result['reference'] = reference_stats(turns, reference, duration, metrics['subtitles'])
    return result


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('metrics', type=Path, nargs='+')
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument('--reference', type=Path,
                      help='One English or Chinese reference shared by all inputs')
    mode.add_argument('--pool', action='store_true', help='Compute percentiles over all individual turns')
    args = parser.parse_args(argv)
    try:
        reference = json.loads(args.reference.read_text(encoding='utf8')) if args.reference else None
        reports = [analyze(json.loads(path.read_text(encoding='utf8')), reference) for path in args.metrics]
    except (OSError, ValueError, KeyError, TypeError, AttributeError) as exc:
        parser.error(str(exc))
    if args.pool:
        rows = [row for report in reports for row in report['turns']]
        print(json.dumps({'runs': len(reports), 'turns': len(rows), 'timing': timing(rows),
                          'emptyTranslations': sum(r['emptyTranslations'] for r in reports)}, indent=2))
    else:
        print(json.dumps(reports, indent=2))


if __name__ == '__main__':
    main()

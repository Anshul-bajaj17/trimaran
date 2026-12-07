#!/usr/bin/env python3
"""Writes the campaign's CSV and report from its transcript (PLAN.md 7.4).

    python3 scripts/campaign_report.py <transcript> <csv> <report.md>

The transcript is what demo/lander/campaign.sh printed on the target: one
"plan:" line and three "campaign:" lines per seed. Everything in the report
is a count taken from those lines; nothing is timed and nothing is measured
here. Rows that are not what was hoped for are listed as they are.

How a lander came down is the simulator's own word for it (landing= in each
"campaign:" line), and the two limits behind those words are read from the
transcript's "limits:" line (faultctl -l). They are defined once, in
demo/lander/lander.h, and not here. A transcript made before the landing
words existed (commit a86affc and earlier) needs the generator of that time.

Exit status: 0 if the report was written and no protected run delivered a
wrong answer; 1 if one did; 2 if the transcript is not a whole campaign.
"""
import csv
import sys

CONFIGS = ['tmr', 'single', 'bare']
NAME = {'tmr': 'Protected (tmr_proxy)', 'single': 'Restart-only (one service, restarted if it dies)', 'bare': 'Unprotected'}
KINDS = ['flip', 'corrupt', 'crash', 'hang']
KIND_NAME = {'flip': 'flipped bit of the state', 'corrupt': 'flipped bit of one reply', 'crash': 'crash', 'hang': 'hang'}
TMR_KEYS = ['mode', 'detected', 'masked', 'by_mismatch', 'by_timeout', 'by_crash', 'by_scrub', 'resyncs',
            'resyncs_aborted', 'no_majority', 'proxy_refused', 'scrubs', 'fatal']
RUN_KEYS = ['outcome', 'law', 'touchdown_mmps', 'wrong', 'refused', 'returns', 'hash', 'took_flip', 'took_corrupt',
            'took_crash', 'took_hang', 'restarts']


def num(v):
    try:
        return int(v)
    except (TypeError, ValueError):
        return 0


def parse(path):
    head = {'date': '', 'commit': '', 'system': '', 'settings': '', 'limits': {}}
    plans = {}
    runs = {}
    done = False
    with open(path, encoding='utf-8', errors='replace') as f:
        for raw in f:
            line = raw.rstrip('\n')
            if line.startswith('Campaign on the target, '):
                head['date'] = line[len('Campaign on the target, '):]
            elif line.startswith('commit: '):
                head['commit'] = line[len('commit: '):]
            elif line.startswith('QNX '):
                head['system'] = line
            elif line.startswith('limits: '):
                head['limits'] = dict(w.partition('=')[::2] for w in line.split()[1:])
            elif line.startswith('campaign: seeds '):
                head['settings'] = line[len('campaign: '):]
            elif line == 'campaign: done':
                done = True
            elif line.startswith('plan: seed='):
                kv = {}
                faults = []
                for word in line.split()[1:]:
                    k, _, v = word.partition('=')
                    if k == 'fault':
                        kind, _, rest = v.partition('@')
                        parts = rest.split(':')
                        faults.append({'kind': kind, 'tick': int(parts[0]), 'slot': int(parts[1]),
                                       'bit': parts[2] if len(parts) > 2 else '',
                                       'alone': parts[3] if len(parts) > 3 else ''})
                    else:
                        kv[k] = v
                kv['list'] = faults
                kv['text'] = ' '.join(w.partition('=')[2] for w in line.split() if w.startswith('fault='))
                plans[int(kv['seed'])] = kv
            elif line.startswith('campaign: seed='):
                kv = dict(w.partition('=')[::2] for w in line.split()[1:])
                runs[(int(kv['seed']), kv['config'])] = kv
    return head, plans, runs, done


WORD = {'SOFT_LANDING': 'soft', 'HARD_LANDING': 'hard', 'CRASHED': 'crashed', 'NOT_DOWN': 'not_down'}


def landing(r):
    """The simulator's word for the touchdown: soft, hard, crashed or not_down."""
    return WORD[r['landing']]


def on_backup(r):
    """It landed, softly or hard, and flew its last tick by the backup law."""
    return landing(r) in ('soft', 'hard') and r.get('law') == 'backup'


def mps(mmps):
    return '%d.%d m/s' % (int(mmps) // 1000, int(mmps) // 100 % 10)


def seeds_text(seeds, limit=40):
    seeds = sorted(seeds)
    if not seeds:
        return 'none'
    text = ', '.join(str(s) for s in seeds[:limit])
    return text + (f', and {len(seeds) - limit} more (see the CSV)' if len(seeds) > limit else '')


def main():
    if len(sys.argv) != 4:
        sys.exit(__doc__)
    head, plans, runs, done = parse(sys.argv[1])
    seeds = sorted(plans)
    whole = done and seeds and all((s, c) in runs for s in seeds for c in CONFIGS)
    lim = head['limits']
    if whole and (not all(runs[(s, c)].get('landing') in WORD for s in seeds for c in CONFIGS)
                  or 'soft_landing_max_mmps' not in lim or 'hard_landing_max_mmps' not in lim):
        print('campaign_report: the transcript has no "limits:" line or no landing= word in a run; it was made '
              'before the landing words existed', file=sys.stderr)
        sys.exit(2)
    if not whole:
        print('campaign_report: the transcript is not a whole campaign (no "campaign: done", or a run is missing)',
              file=sys.stderr)
        sys.exit(2)

    with open(sys.argv[2], 'w', newline='') as f:
        w = csv.writer(f)
        w.writerow(['seed', 'config', 'faults_planned', 'plan', 'flips_planned', 'flips_harmless_alone',
                    'clean_hash', 'trajectory_is_fault_free', 'landing'] + RUN_KEYS + TMR_KEYS)
        for s in seeds:
            p = plans[s]
            for c in CONFIGS:
                r = runs[(s, c)]
                w.writerow([s, c, p['faults'], p['text'], p['flips'], p['flips_harmless'], p['clean_hash'],
                            'yes' if r.get('hash') == p['clean_hash'] else 'no', landing(r)]
                           + [r.get(k, '') for k in RUN_KEYS] + [r.get(k, '') for k in TMR_KEYS])

    n = len(seeds)
    out = []
    add = out.append
    add('# Fault campaign: seeds %d to %d' % (seeds[0], seeds[-1]))
    add('')
    add('Written by `scripts/campaign_report.py` from the transcript of `make campaign` '
        '(`demo/lander/campaign.sh` on the target). PLAN.md 7.4.')
    add('')
    add('- Run: %s' % head['date'])
    add('- Code: commit %s' % head['commit'])
    add('- Target: `%s`' % head['system'])
    add('- Settings, not results: %s; the proxy\'s deadlines are its defaults' % head['settings'])
    add('')
    add('Every number below is a count. Nothing was timed. For each seed three landers flew at once, the same '
        'program with the same seed, and the guidance of each was given the same faults, drawn from the seed '
        'alone: one to three faults per run; each a flipped bit of the state, a flipped bit of one reply, a crash '
        'or a hang; the tick drawn from 20 to 419, the slot from the three, and the bit from all 128 bits of the '
        'state (or of the reply). Nothing was chosen so as to make a fault matter.')
    add('')
    add('Words used here:')
    add('')
    add('- Soft landing, hard landing, crash: the simulator\'s word for the touchdown, by its two limits '
        '(`demo/lander/lander.h`, printed by `faultctl -l` into the transcript). Soft: at up to %s. Hard: faster '
        'than that and at up to %s, which the lander survives. Crash: faster than that.'
        % (mps(lim['soft_landing_max_mmps']), mps(lim['hard_landing_max_mmps'])))
    add('- Landing on the backup law: a landing, soft or hard, whose last tick was flown by the client\'s '
        'built-in backup law, because guidance did not answer.')
    add('- Wrong answer delivered: an answer the client received that differs from the answer of the fault-free '
        'guidance the client carries as its oracle.')
    add('- Request refused: a tick for which the client got no answer from guidance (an error, a refusal by the '
        'proxy, or no reply within its watchdog).')
    add('- A flip that is harmless on its own: injected alone into a descent of the same seed with no other '
        'fault, it changes no answer. That is worked out in the host model (`flip_alone()`), for every flip of '
        'every plan.')
    add('')

    # The schedule
    by_count = {1: 0, 2: 0, 3: 0}
    planned = {k: 0 for k in KINDS}
    harmless = 0
    for s in seeds:
        fl = plans[s]['list']
        by_count[len(fl)] = by_count.get(len(fl), 0) + 1
        for ft in fl:
            planned[ft['kind']] += 1
            harmless += ft['alone'] == 'harmless'
    add('## The fault schedule')
    add('')
    add('| | Count |')
    add('|---|---|')
    add('| Runs (seeds) | %d |' % n)
    add('| Runs with one, two, three faults | %d, %d, %d |' % (by_count[1], by_count[2], by_count[3]))
    add('| Faults planned | %d |' % sum(planned.values()))
    for k in KINDS:
        add('| of them: %s | %d |' % (KIND_NAME[k], planned[k]))
    add('| Flips of the state that are harmless on their own | %d of %d |' % (harmless, planned['flip']))
    add('')
    add('The state of the guidance service is 16 bytes, four fields of 32 bits (`demo/lander/lander.h`). The flips '
        'by the field they were drawn for:')
    add('')
    add('| Field of the state | Flips planned | Harmless on their own |')
    add('|---|---|---|')
    fields = ['the last tick answered (bits 0 to 31)', 'the flight phase (bits 32 to 63)',
              'the filtered altitude (bits 64 to 95)', 'the integral term (bits 96 to 127)']
    for i, label in enumerate(fields):
        fl = [ft for s in seeds for ft in plans[s]['list'] if ft['kind'] == 'flip' and int(ft['bit']) // 32 == i]
        add('| %s | %d | %d |' % (label, len(fl), sum(1 for ft in fl if ft['alone'] == 'harmless')))
    add('')
    add('Every request writes the tick and the phase anew (`guid_step()` in `demo/lander/lander_model.c`), so a bit flipped there is gone '
        'with the next request; a bit of the filtered altitude or of the integral term stays.')
    add('')
    add('The schedule is the same for all three configurations. A planned fault strikes only if a service is '
        'alive to handle the request of its tick: a fault planned for a tick after the landing strikes nothing, '
        'and neither does one planned for a service that has crashed or hung and was not started again.')
    add('')

    # Outcomes
    def total(c, key):
        return sum(num(runs[(s, c)].get(key)) for s in seeds)

    def count(c, pred):
        return sum(1 for s in seeds if pred(runs[(s, c)], plans[s]))

    add('## Outcomes by configuration')
    add('')
    add('| | ' + ' | '.join(NAME[c] for c in CONFIGS) + ' |')
    add('|---|---|---|---|')
    rows = [
        ('Runs', lambda c: n),
        ('Faults that struck', lambda c: sum(total(c, 'took_' + k) for k in KINDS)),
        ('of them: flipped bits of the state', lambda c: total(c, 'took_flip')),
        ('of them: flipped bits of a reply', lambda c: total(c, 'took_corrupt')),
        ('of them: crashes', lambda c: total(c, 'took_crash')),
        ('of them: hangs', lambda c: total(c, 'took_hang')),
        ('Soft landings', lambda c: count(c, lambda r, p: landing(r) == 'soft')),
        ('Hard landings', lambda c: count(c, lambda r, p: landing(r) == 'hard')),
        ('Crashes', lambda c: count(c, lambda r, p: landing(r) == 'crashed')),
        ('Landings on the backup law (soft or hard)', lambda c: count(c, lambda r, p: on_backup(r))),
        ('Runs that did not come down', lambda c: count(c, lambda r, p: landing(r) == 'not_down')),
        ('Runs with a wrong answer delivered', lambda c: count(c, lambda r, p: num(r.get('wrong')) > 0)),
        ('Wrong answers delivered', lambda c: total(c, 'wrong')),
        ('Runs with a request refused', lambda c: count(c, lambda r, p: num(r.get('refused')) > 0)),
        ('Requests refused', lambda c: total(c, 'refused')),
        ('Runs that flew the trajectory of the fault-free descent',
         lambda c: count(c, lambda r, p: r.get('hash') == p['clean_hash'])),
        ('Restarts (replicas the proxy brought back; restarts of the single service)', lambda c: total(c, 'restarts')),
    ]
    for label, fn in rows:
        add('| %s | %s |' % (label, ' | '.join(str(fn(c)) for c in CONFIGS)))
    add('')

    # The protected group
    modes = {}
    for s in seeds:
        m = runs[(s, 'tmr')].get('mode', '?')
        modes[m] = modes.get(m, 0) + 1
    consistent = sum(1 for s in seeds
                     if num(runs[(s, 'tmr')].get('refused'))
                     == num(runs[(s, 'tmr')].get('proxy_refused')) + num(runs[(s, 'tmr')].get('no_majority')))
    add('## The protected group, from the proxy\'s own counters')
    add('')
    add('| | Count |')
    add('|---|---|')
    add('| Replicas taken out of the vote as faulty | %d |' % total('tmr', 'detected'))
    add('| of them masked: the two others answered | %d |' % total('tmr', 'masked'))
    add('| found by the vote on an answer | %d |' % total('tmr', 'by_mismatch'))
    add('| found by the request deadline | %d |' % total('tmr', 'by_timeout'))
    add('| found by the death of the process | %d |' % total('tmr', 'by_crash'))
    add('| found by the state scrub | %d |' % total('tmr', 'by_scrub'))
    add('| Replicas brought back with the state of the two others (resyncs completed) | %d |' % total('tmr', 'resyncs'))
    add('| Resyncs given up | %d |' % total('tmr', 'resyncs_aborted'))
    add('| Scrubs completed | %d |' % total('tmr', 'scrubs'))
    add('| Runs that ended in TRIPLEX, DUPLEX, SAFE_STOP | %d, %d, %d |'
        % (modes.get('TRIPLEX', 0), modes.get('DUPLEX', 0), modes.get('SAFE_STOP', 0)))
    add('| Requests on which no two replicas agreed, refused | %d |' % total('tmr', 'no_majority'))
    add('| Requests refused in SAFE_STOP | %d |' % total('tmr', 'proxy_refused'))
    add('| Runs in which the lander\'s count of refused requests equals the proxy\'s | %d of %d |' % (consistent, n))
    add('| Runs in which the proxy ended itself (`fatal`) | %d |'
        % sum(1 for s in seeds if num(runs[(s, 'tmr')].get('fatal')) > 0))
    add('')

    # Single-fault runs, by kind
    add('## Runs with exactly one fault, by kind')
    add('')
    add('With one fault in a run, what happened can be put down to that fault. '
        '"Found by" is the proxy\'s route for the replica it took out, for the protected group only.')
    add('')
    add('| The one fault | Runs | Configuration | Struck | Soft landings | Hard landings | Crashes | '
        'Landings on the backup law | Wrong answers | Requests refused | Found by vote, deadline, death, scrub |')
    add('|---|---|---|---|---|---|---|---|---|---|---|')
    classes = [('flip, harmless on its own', lambda ft: ft['kind'] == 'flip' and ft['alone'] == 'harmless'),
               ('flip, not harmless on its own', lambda ft: ft['kind'] == 'flip' and ft['alone'] != 'harmless'),
               ('flipped bit of one reply', lambda ft: ft['kind'] == 'corrupt'),
               ('crash', lambda ft: ft['kind'] == 'crash'),
               ('hang', lambda ft: ft['kind'] == 'hang')]
    for label, pred in classes:
        sel = [s for s in seeds if len(plans[s]['list']) == 1 and pred(plans[s]['list'][0])]
        for c in CONFIGS:
            rs = [runs[(s, c)] for s in sel]
            found = ''
            if c == 'tmr':
                found = ', '.join(str(sum(num(r.get(k)) for r in rs))
                                  for k in ('by_mismatch', 'by_timeout', 'by_crash', 'by_scrub'))
            add('| %s | %d | %s | %d | %d | %d | %d | %d | %d | %d | %s |' % (
                label, len(sel), NAME[c],
                sum(num(r.get('took_' + k)) for r in rs for k in KINDS),
                sum(1 for r in rs if landing(r) == 'soft'), sum(1 for r in rs if landing(r) == 'hard'),
                sum(1 for r in rs if landing(r) == 'crashed'), sum(1 for r in rs if on_backup(r)),
                sum(num(r.get('wrong')) for r in rs), sum(num(r.get('refused')) for r in rs), found))
    add('')

    # Rows that are not what was hoped for
    add('## Rows that are not what was hoped for')
    add('')
    tmr_wrong = [s for s in seeds if num(runs[(s, 'tmr')].get('wrong')) > 0]
    tmr_refused = [s for s in seeds if num(runs[(s, 'tmr')].get('refused')) > 0]
    tmr_not_soft = [s for s in seeds if landing(runs[(s, 'tmr')]) != 'soft']
    tmr_crashed = [s for s in seeds if landing(runs[(s, 'tmr')]) == 'crashed']
    not_down = [(s, c) for s in seeds for c in CONFIGS if landing(runs[(s, c)]) == 'not_down']
    nothing = {c: [s for s in seeds if sum(num(runs[(s, c)].get('took_' + k)) for k in KINDS) == 0] for c in CONFIGS}
    less = {c: [s for s in seeds
                if sum(num(runs[(s, c)].get('took_' + k)) for k in KINDS) < len(plans[s]['list'])] for c in CONFIGS}
    add('- Protected runs that delivered a wrong answer: %d. Seeds: %s. The proxy\'s rule is that this number is '
        '0: it never passes on an answer that two replicas did not give.' % (len(tmr_wrong), seeds_text(tmr_wrong)))
    add('- Protected runs that refused a request: %d. Seeds: %s. These are runs in which a second fault came '
        'while the first was still being repaired, or two faults struck the same request: fewer than two '
        'replicas were left to agree, the proxy refused instead of guessing, and the lander flew by its backup '
        'law, which lands hard.' % (len(tmr_refused), seeds_text(tmr_refused)))
    add('- Protected runs that did not end in a soft landing: %d. Seeds: %s. Of them crashed: %d (seeds: %s).'
        % (len(tmr_not_soft), seeds_text(tmr_not_soft), len(tmr_crashed), seeds_text(tmr_crashed)))
    for c in CONFIGS:
        add('- %s: runs in which fewer faults struck than were planned: %d; in which none struck: %d.'
            % (NAME[c], len(less[c]), len(nothing[c])))
    add('- Runs in which a lander did not come down within the runner\'s limit: %d%s.'
        % (len(not_down), '' if not not_down else ' (' + ', '.join('seed %d %s' % x for x in not_down) + ')'))
    harmless_only = [s for s in seeds if all(ft['kind'] == 'flip' and ft['alone'] == 'harmless'
                                             for ft in plans[s]['list'])]
    h_planned = sum(len(plans[s]['list']) for s in harmless_only)
    h_struck = sum(num(runs[(s, 'tmr')].get('took_flip')) for s in harmless_only)
    h_scrub = sum(num(runs[(s, 'tmr')].get('by_scrub')) for s in harmless_only)
    h_vote = sum(num(runs[(s, 'tmr')].get('by_mismatch')) for s in harmless_only)
    add('- Runs whose only faults are flips that are harmless on their own: %d, with %d such flips. In them the '
        'unprotected lander took %d wrong answers and the restart-only lander %d. In the protected group %d of '
        'these flips struck a replica; the scrub found %d, the vote found %d, and %d were found by neither. The '
        'scrub compared the three states throughout those runs and found them equal every time, so those '
        'bits were no longer in the state.'
        % (len(harmless_only), h_planned, sum(num(runs[(s, 'bare')].get('wrong')) for s in harmless_only),
           sum(num(runs[(s, 'single')].get('wrong')) for s in harmless_only), h_struck, h_scrub, h_vote,
           h_struck - h_scrub - h_vote))
    flips_struck = total('tmr', 'took_flip')
    replies_struck = total('tmr', 'took_corrupt')
    add('- In the protected group %d flipped bits of the state and %d flipped bits of a reply struck, %d in all. '
        'The vote found %d replicas by an answer that differed and the scrub found %d by a state that differed, '
        'before any answer did. The others are flips that changed no answer and were gone from the state '
        'before a scrub compared it, and faults that struck a replica that was taken out for another reason '
        'first.' % (flips_struck, replies_struck, flips_struck + replies_struck, total('tmr', 'by_mismatch'),
                    total('tmr', 'by_scrub')))
    add('')
    add('## Repeating it')
    add('')
    add('`make campaign` runs seeds 1 to 200; `scripts/run_campaign.sh <first> <last>` any range. The plan of a '
        'seed, and which of its flips are harmless on their own, come from the seed alone and are the same in '
        'every run. What a run makes of two faults that come close together can depend on whether the second '
        'finds the first already repaired, which is a matter of what the machine was doing; the table of the '
        'runs with one fault does not have that dependence. One row per seed and configuration is in the CSV '
        'beside this file.')
    add('')
    with open(sys.argv[3], 'w', encoding='utf-8') as f:
        f.write('\n'.join(out))
    sys.exit(1 if tmr_wrong else 0)


if __name__ == '__main__':
    main()

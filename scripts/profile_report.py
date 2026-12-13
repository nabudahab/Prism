#!/usr/bin/env python3
"""Plot one or more Prism profile.json summaries in a standalone HTML report."""
import argparse
from html import escape
import json
from pathlib import Path
import sys

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))
from scripts.build.performance import SCHEMA_VERSION


STYLE = '''
:root { color-scheme: light; font-family: system-ui, sans-serif; color: #15222f; background: #f3f7fa; }
main { max-width: 1200px; margin: auto; padding: 30px 22px 50px; }
h1 { margin: 0 0 12px; font-size: 2rem; }
h2 { margin-top: 30px; font-size: 1.2rem; }
p { margin: 8px 0 16px; }
.sheet { overflow-x: auto; border: 1px solid #cbd9e4; border-radius: 8px; background: white; }
table { width: 100%; border-collapse: collapse; font-variant-numeric: tabular-nums; }
th, td { text-align: left; vertical-align: middle; padding: 10px 14px; border-bottom: 1px solid #e1e9ef; }
thead { background: #dbe8f1; }
td { min-width: 155px; }
tr:last-child > * { border-bottom: 0; }
meter { display: block; width: 100%; height: 12px; margin-top: 5px; }
meter::-webkit-meter-optimum-value { background: #236581; }
meter::-moz-meter-bar { background: #236581; }
small { color: #435664; white-space: nowrap; }
summary { font-weight: 650; cursor: pointer; margin-top: 10px; }
pre { overflow: auto; padding: 12px; border: 1px solid #cbd9e4; background: white; }
'''


def load_profile(path):
    profile = json.loads(path.read_text())
    if profile.get('schema_version') not in (1, SCHEMA_VERSION):
        raise ValueError(f'{path}: unsupported profile schema')
    if profile['cycles'] <= 0 or sum(profile['primary'].values()) != profile['cycles']:
        raise ValueError(f'{path}: invalid primary cycle counts')
    return profile


def table(title, profiles, counts, *, delta=True):
    names = dict.fromkeys(cause for row in counts for cause in row)
    headings = ''.join(f'<th scope="col">Run {i}</th>' for i in range(1, len(profiles) + 1))
    rows = []
    for name in names:
        values = []
        for i, (profile, row) in enumerate(zip(profiles, counts)):
            if name not in row:
                values.append('<td>Unavailable</td>')
                continue
            if name == 'store_queue_wait' and not profile['store_queue_probe']['probed']:
                values.append('<td>Unavailable</td>')
                continue
            count = row[name]
            share = 100 * count / profile['cycles']
            change = ''
            if i and delta and name in counts[0] and (name != 'store_queue_wait' or profiles[0]['store_queue_probe']['probed']):
                change = f' <small>({count - counts[0][name]:+,} cycles)</small>'
            values.append(f'<td>{count:,} <small>({share:.2f}%)</small>{change}'
                          f'<meter aria-label="Share of measured cycles" min="0" max="100" value="{share:.8f}">'
                          f'{share:.2f}%</meter></td>')
        rows.append(f'<tr><th scope="row">{escape(name.replace("_", " "))}</th>{"".join(values)}</tr>')
    return (f'<h2>{title}</h2><div class="sheet"><table><thead><tr><th scope="col">Cause</th>{headings}'
            f'</tr></thead><tbody>{"".join(rows)}</tbody></table></div>')


def comparison_key(profile):
    workload = {k: v for k, v in profile['workload'].items() if k not in ('name', 'source', 'elf')}
    boundary = {k: v for k, v in profile['boundary'].items() if k not in ('first_cycle', 'last_cycle')}
    return workload, boundary


def cache_table(profiles):
    """Keep full-run cache results separate from measured-region cycle counts."""
    rows = []
    examples = []
    for run, profile in enumerate(profiles, 1):
        for cache in profile.get('cache_opt', {}).get('caches', []):
            hart = int(cache['hart'])
            channel = cache['channel']
            label = f'Run {run} · Hart {hart} · {escape(channel)}'
            if cache['status'] == 'unavailable':
                rows.append(f'<tr><th scope="row">{label}</th><td colspan="6">OPT unavailable</td></tr>')
                continue
            settings = profile['configuration']['tiles'][hart]['caches'][channel]['microarchitecture']
            policy = escape(settings.get('REPLACEMENT_POLICY', '—'))
            rate = '—' if cache['hit_rate'] is None else f'{cache["hit_rate"]:.2%}'
            rows.append(f'<tr><th scope="row">{label}</th><td>{policy}</td><td>{cache["accesses"]:,}</td>'
                        f'<td>{rate}</td><td>{cache["misses"]:,}</td><td>{cache["optimal_misses"]:,}</td>'
                        f'<td>{cache["avoidable_misses"]:,}</td></tr>')
            if cache['examples']:
                items = []
                for item in cache['examples']:
                    def victim(which):
                        use = item[which + '_next_use']
                        when = 'never reused' if use is None else f'next used at {int(use):,}'
                        return f'0x{item[which + "_victim"]:08x} ({when})'
                    items.append(f'<li>Access {item["access"]:,} requested 0x{item["requested_line"]:08x}. '
                                 f'{policy} evicted {victim("actual")}. OPT chose {victim("optimal")}.</li>')
                examples.append(f'<details><summary>{label} eviction examples</summary><ul>{"".join(items)}</ul></details>')
    if not rows:
        return ''
    return ('<h2>Cache replacement over the full simulation</h2><div class="sheet"><table>'
            '<thead><tr><th>Cache</th><th>Policy</th><th>Accesses</th><th>Hit rate</th>'
            '<th>Misses</th><th>OPT misses</th><th>Avoidable misses</th></tr></thead>'
            f'<tbody>{"".join(rows)}</tbody></table></div>{"".join(examples)}')


def render(profiles):
    runs = []
    details = []
    for i, profile in enumerate(profiles, start=1):
        name = escape(str(profile['workload']['name']))
        config = escape(str(profile['configuration']['name']))
        mode = escape(profile['boundary']['mode'].replace('_', ' '))
        method = 'Bubble origin' if profile.get('tracks_bubbles') else 'Same cycle'
        runs.append(f'<tr><th scope="row">{i}</th><td>{name}</td><td>{config}</td><td>{mode}</td>'
                    f'<td>{method}</td><td>{profile["cycles"]:,}</td></tr>')
        metadata = {k: profile[k] for k in ('configuration', 'workload', 'hart', 'boundary', 'store_queue_probe', 'trace')}
        details.append(f'<details><summary>Run {i} metadata</summary>'
                       f'<pre>{escape(json.dumps(metadata, indent=2))}</pre></details>')
    comparable = all(comparison_key(p) == comparison_key(profiles[0]) for p in profiles)
    note = ''
    if len(profiles) > 1:
        note = ('Cycle deltas are relative to run 1.' if comparable else
                'Workload identity or measurement boundaries differ across runs. '
                'The bars show each run’s own cycle distribution.')
    tracked = [p.get('tracks_bubbles', False) for p in profiles]
    same_method = len(set(tracked)) == 1
    if not same_method:
        note += ' Primary deltas are hidden because attribution methods differ.'
    same_cycle = ''
    if any(tracked):
        same_cycle = table('Same-cycle attribution', profiles,
                           [p.get('same_cycle', p['primary']) for p in profiles], delta=comparable)
    active = [dict(p['active'], overlapping_causes=p['overlap_cycles']) for p in profiles]
    return f'''<!doctype html>
<html lang="en"><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<title>Prism performance profiles</title><style>{STYLE}</style>
<main><h1>Prism performance profiles</h1><p>Cycle counts and share of each measurement window. {note}</p>
<div class="sheet"><table><thead><tr><th scope="col">Run</th><th scope="col">Workload</th>
<th scope="col">Configuration</th><th scope="col">Window</th><th scope="col">Attribution</th><th scope="col">Cycles</th></tr></thead>
<tbody>{''.join(runs)}</tbody></table></div>
<p>Bubble origin attributes a missed retirement to the event that blocked it, which may have occurred earlier.
Same cycle uses the first blocker active on the retirement edge. Both count each cycle once.</p>
{table('Primary cycle attribution', profiles, [p['primary'] for p in profiles], delta=comparable and same_method)}
{same_cycle}
{table('Concurrent causes', profiles, active, delta=comparable)}
{table('Downstream waits', profiles, [p['downstream'] for p in profiles], delta=comparable)}
{cache_table(profiles)}
<h2>Measurement details</h2>{''.join(details)}</main></html>
'''


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument('profiles', type=Path, nargs='+')
    parser.add_argument('--output', type=Path, default=Path('profile.html'))
    args = parser.parse_args(argv)
    try:
        args.output.write_text(render([load_profile(path) for path in args.profiles]), encoding='utf-8')
    except (OSError, ValueError, KeyError, TypeError) as error:
        parser.exit(1, f'Profile report failed: {error}\n')
    print(f'Profile report: {args.output.resolve()}')


if __name__ == '__main__':
    main()

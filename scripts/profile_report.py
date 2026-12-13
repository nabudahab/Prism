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


def table(title, profiles, counts, baselines):
    names = dict.fromkeys(cause for row in counts for cause in row)
    headings = ''.join(f'<th scope="col">Run {p["run"]} · Hart {p["hart"]}</th>' for p in profiles)
    rows = []
    for name in names:
        values = []
        for profile, row, baseline in zip(profiles, counts, baselines):
            if name not in row:
                values.append('<td>Unavailable</td>')
                continue
            if name == 'store_queue_wait' and not profile['store_queue_probe']['probed']:
                values.append('<td>Unavailable</td>')
                continue
            count = row[name]
            share = 100 * count / profile['cycles']
            change = ''
            if baseline is not None and name in counts[baseline]:
                if name != 'store_queue_wait' or profiles[baseline]['store_queue_probe']['probed']:
                    change = f' <small>({count - counts[baseline][name]:+,} cycles)</small>'
            values.append(f'<td>{count:,} <small>({share:.2f}%)</small>{change}'
                          f'<meter aria-label="Share of measured cycles" min="0" max="100" value="{share:.8f}">'
                          f'{share:.2f}%</meter></td>')
        rows.append(f'<tr><th scope="row">{escape(name.replace("_", " "))}</th>{"".join(values)}</tr>')
    return (f'<h2>{title}</h2><div class="sheet"><table><thead><tr><th scope="col">Cause</th>{headings}'
            f'</tr></thead><tbody>{"".join(rows)}</tbody></table></div>')


def comparison_key(profile):
    workload = {k: v for k, v in profile['workload'].items() if k not in ('name', 'source', 'elf')}
    boundary = {k: v for k, v in profile['boundary'].items() if k not in ('first_cycle', 'last_cycle')}
    return workload, boundary, profile['hart']


def hart_columns(profiles):
    for run, profile in enumerate(profiles, 1):
        primary = {k: v for k, v in profile.items() if k != 'other_harts'}
        primary['run'] = run
        yield primary
        for peer in profile.get('other_harts', []):
            if peer['cycles'] <= 0 or sum(peer['primary'].values()) != peer['cycles']:
                raise ValueError(f"Invalid cycle counts for hart {peer['hart']}")
            yield dict(peer, run=run, configuration=primary['configuration'], workload=primary['workload'])


def run_labels(members):
    """Distinguish runs with the same configuration name within one hart and window."""
    labels = {}
    settings = {}
    for profile in members:
        run = profile['run']
        config = profile['configuration']
        name = config['name']
        labels[run] = f'{run} · {name}'
        if not config.get('tiles'):
            continue
        # Probe gaps shift report columns, but tile indices still match hart IDs.
        tile = config['tiles'][profile['hart']]
        values = {}
        for part, component in {'core': tile['core'], **tile.get('caches', {})}.items():
            values[part] = component['name']
            for key, value in component.get('microarchitecture', {}).items():
                values[f'{part}.{key}'] = value
        settings.setdefault(name, {})[run] = values

    for runs in settings.values():
        if len(runs) == 1:
            continue
        first = next(iter(runs.values()))
        keys = sorted({key for row in runs.values() for key in row})
        varied = [key for key in keys if any(row.get(key) != first.get(key) for row in runs.values())]
        for run, row in runs.items():
            changes = [f'{key.removeprefix("core.")}={row[key]}' for key in varied if key in row]
            labels[run] = ' · '.join([labels[run], *changes])
    return labels


def dashboard(profiles):
    """Keep each reference selector inside one measured workload and window."""
    groups = {}
    for profile in profiles:
        workload, boundary, hart = comparison_key(profile)
        if not workload.get('binary_sha256'):
            continue
        key = json.dumps([workload, boundary, hart], sort_keys=True)
        groups.setdefault(key, []).append(profile)

    comparisons = []
    for members in groups.values():
        if len(members) < 2:
            continue
        first = members[0]
        origins = all(p.get('tracks_bubbles') for p in members)
        labels = run_labels(members)
        runs = []
        for profile in members:
            number = profile['run']
            counts = profile['primary'] if origins else profile.get('same_cycle', profile['primary'])
            if (counts.keys() != first['primary'].keys() or sum(counts.values()) != profile['cycles']
                    or any(type(n) is not int or n < 0 for n in counts.values())):
                raise ValueError(f'Run {number} has incompatible cycle counts')
            runs.append({'label': labels[number], 'cycles': profile['cycles'], 'counts': counts})
        label = f"{first['workload']['name']} · {first['boundary']['mode']} · Hart {first['hart']} · group {len(comparisons) + 1}"
        comparisons.append({'label': label, 'runs': runs,
                            'method': 'Bubble origin' if origins else 'Same cycle'})
    if not comparisons:
        return ''
    template = Path(__file__).with_name('profile_dashboard.html').read_text(encoding='utf-8')
    return template.replace('PROFILE_GROUPS', json.dumps(comparisons).replace('<', r'\u003c'))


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
    caches = cache_table(profiles)
    profiles = list(hart_columns(profiles))
    runs = []
    details = []
    for profile in profiles:
        run = profile['run']
        name = escape(str(profile['workload']['name']))
        config = escape(str(profile['configuration']['name']))
        hart = profile['hart']
        if type(hart) is not int or hart < 0:
            raise ValueError('Invalid hart number')
        tiles = profile['configuration'].get('tiles', [])
        if tiles and hart >= len(tiles):
            raise ValueError(f'Hart {hart} has no tile in the configuration')
        core = escape(tiles[hart]['core']['name']) if tiles else ''
        mode = escape(profile['boundary']['mode'].replace('_', ' '))
        method = 'Bubble origin' if profile.get('tracks_bubbles') else 'Same cycle'
        runs.append(f'<tr><th scope="row">{run}</th><td>{name}</td><td>{config}</td><td>Hart {hart} {core}</td><td>{mode}</td>'
                    f'<td>{method}</td><td>{profile["cycles"]:,}</td></tr>')
        metadata = {k: profile[k] for k in ('configuration', 'workload', 'hart', 'boundary', 'store_queue_probe', 'trace')}
        details.append(f'<details><summary>Run {run} · Hart {hart} metadata</summary>'
                       f'<pre>{escape(json.dumps(metadata, indent=2))}</pre></details>')
    # Probe availability can change between runs. Match by hart ID even when
    # an unprobed tile leaves a gap in the columns.
    first_run = {p['hart']: i for i, p in enumerate(profiles) if p['run'] == 1}
    tracked = [p.get('tracks_bubbles', False) for p in profiles]
    baselines = []
    primary_baselines = []
    for i, profile in enumerate(profiles):
        baseline = first_run.get(profile['hart'])
        if profile['run'] == 1 or baseline is None or comparison_key(profile) != comparison_key(profiles[baseline]):
            baseline = None
        baselines.append(baseline)
        if baseline is not None and tracked[i] != tracked[baseline]:
            baseline = None
        primary_baselines.append(baseline)
    notes = []
    if any(index is not None for index in baselines):
        notes.append('Cycle deltas are relative to run 1. Each hart uses its own baseline.')
    if any(p['run'] > 1 and index is None for p, index in zip(profiles, baselines)):
        notes.append('Deltas are omitted where harts, workloads or measurement boundaries differ.')
    if primary_baselines != baselines:
        notes.append('Primary deltas are hidden where attribution methods differ.')
    same_cycle = ''
    if any(tracked):
        same_cycle = table('Same-cycle attribution', profiles,
                           [p.get('same_cycle', p['primary']) for p in profiles], baselines)
    active = [dict(p['active'], overlapping_causes=p['overlap_cycles']) for p in profiles]
    return f'''<!doctype html>
<html lang="en"><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<title>Prism performance profiles</title><style>{STYLE}</style>
<main><h1>Prism performance profiles</h1><p>Cycle counts and share of each measurement window. {' '.join(notes)}</p>
{dashboard(profiles)}
<div class="sheet"><table><thead><tr><th scope="col">Run</th><th scope="col">Workload</th>
<th scope="col">Configuration</th><th scope="col">Hart and core</th><th scope="col">Window</th><th scope="col">Attribution</th><th scope="col">Cycles</th></tr></thead>
<tbody>{''.join(runs)}</tbody></table></div>
<p>Bubble origin attributes a missed retirement to the event that blocked it, which may have occurred earlier.
Same cycle uses the first blocker active on the retirement edge. Both count each cycle once.</p>
{table('Primary cycle attribution', profiles, [p['primary'] for p in profiles], primary_baselines)}
{same_cycle}
{table('Concurrent causes', profiles, active, baselines)}
{table('Downstream waits', profiles, [p['downstream'] for p in profiles], baselines)}
{caches}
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

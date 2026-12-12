"""Exercise the shipping PowerShell analyzer against measured-data edge cases."""
from pathlib import Path
import csv
import json
import random
import subprocess
import tempfile
import math
from collections import Counter

ROOT = Path(__file__).resolve().parent
SCRIPT = ROOT / 'payload/Analyze.ps1'


def csv_file(path, rows):
    with path.open('w', encoding='utf-8-sig', newline='') as stream:
        writer = csv.DictWriter(stream, fieldnames=list(rows[0]))
        writer.writeheader()
        writer.writerows(rows)


def analyze(path):
    result = subprocess.run(['powershell.exe', '-NoProfile', '-ExecutionPolicy', 'Bypass',
                             '-File', str(SCRIPT), '-SessionDir', str(path)],
                            capture_output=True, timeout=30)
    assert result.returncode == 0, result.stderr.decode(errors='replace')
    return json.loads((path / 'analysis.json').read_text('utf-8-sig'))


def main():
    with tempfile.TemporaryDirectory(prefix='profiler test ', dir=ROOT) as folder:
        path = Path(folder)
        frequency, start = 10000000, 12345678900
        session = {'game_pid': 42, 'qpc_frequency': frequency, 'qpc_start': start,
                   'markers': [{'qpc': start+s*frequency, 'label': label} for s, label in
                               [(0,'StandStill'),(3,'SlowTurn'),(8,'FastTurn'),(10,'RepeatTurn')]]}
        (path/'session.json').write_text(json.dumps(session), encoding='utf-8')
        samples = [{'qpc': start+i*frequency, 'foreground_pid': 99 if i in (6,7) else 42,
                    'process_cpu_percent': 12, 'working_set_mb': 500, 'private_mb': 600,
                    'available_ram_mb': 4000, 'read_bytes_per_sec': 100, 'write_bytes_per_sec': 0}
                   for i in range(13)]
        csv_file(path/'samples.csv', samples)
        def frame(t, ms, chain='main', pid=42):
            return {'ProcessID':pid, 'CPUStartQPC':start+int(t*frequency),
                    'CPUFrameTime':ms,'CPUBusy':ms/2,'CPUWait':ms/2,
                    'GPUBusy':ms/3,'GPUWait':0,'SwapChainAddress':chain}
        frames = [frame(t,ms) for t,ms in [(0.2,10),(1.2,12),(3.2,15),(4.2,16),
                                          (5.9,200),(6.2,1000),(8.2,60),(9.2,14),(10.2,11),(11.2,13)]]
        frames += [frame(2.2,300,'overlay'),frame(2.3,1200,pid=77),frame(12.4,500),frame(0.4,float('nan'))]
        random.Random(42).shuffle(frames)
        csv_file(path/'frames.csv', frames)
        result = analyze(path)
        s = result['statistics']
        assert s['frames'] == 8 and s['worst_frame_ms'] == 60, s
        assert s['over_50ms'] == 1 and s['over_100ms'] == 0, s
        assert result['excluded'] == {'background_or_unknown':3, 'invalid':1, 'other_process':1}, result['excluded']
        assert result['selected_swapchain'] == 'main'
        assert all(p['frames'] == 2 for p in result['phases'].values()), result['phases']
        assert result['phases']['FastTurn']['frame_ms_p99'] == 60
        assert abs(result['worst_frames'][0]['elapsed_seconds']-8.2) < .001
        # PresentMon 2.6 default fields are aliases of the v2 CPU-frame metrics.
        renamed = {'CPUFrameTime':'MsBetweenAppStart','CPUBusy':'MsCPUBusy',
                   'CPUWait':'MsCPUWait','GPUBusy':'MsGPUBusy','GPUWait':'MsGPUWait'}
        csv_file(path/'frames.csv', [{renamed.get(k,k):v for k,v in row.items()} for row in frames])
        compatible = analyze(path)
        assert compatible['statistics'] == result['statistics']
        assert compatible['excluded'] == result['excluded']
        assert compatible['worst_frames'] == result['worst_frames']
        assert compatible['csv_metric_columns']['frame_ms'] == 'MsBetweenAppStart'
        # A recording wholly in the background is explicitly unusable, never 'zero stutters'.
        for sample in samples: sample['foreground_pid'] = 99
        csv_file(path/'samples.csv', samples)
        result = analyze(path)
        assert result['statistics']['frames'] == 0
        assert any('Нет кадров' in warning for warning in result['warnings'])
        # Missing PresentMon remains useful ETW evidence, without fabricated frame statistics.
        (path/'frames.csv').unlink()
        result = analyze(path)
        assert result['statistics']['frames'] == 0
        assert any('frames.csv' in warning for warning in result['warnings'])
        # Real captured rows; focus is deliberately SYNTHETIC test evidence.
        # These assertions verify CSV compatibility, not actual game focus/performance.
        fixture = ROOT/'tests/fixtures/presentmon-2.6-default-real.csv'
        with fixture.open(encoding='utf-8-sig', newline='') as stream:
            measured = list(csv.DictReader(stream))
        csv_file(path/'frames.csv', measured)
        actual_pid = int(measured[0]['ProcessID'])
        actual_start = min(int(row['CPUStartQPC']) for row in measured)
        actual_end = max(int(row['CPUStartQPC'])+float(row['MsBetweenAppStart'])*frequency/1000 for row in measured)
        synthetic_focus = [{'qpc':actual_start+i*frequency,'foreground_pid':actual_pid}
                           for i in range(math.ceil((actual_end-actual_start)/frequency)+1)]
        csv_file(path/'samples.csv', synthetic_focus)
        (path/'session.json').write_text(json.dumps({'game_pid':actual_pid,'qpc_start':actual_start,
            'qpc_frequency':frequency,'markers':[], 'synthetic_test_focus':True}), encoding='utf-8')
        actual = analyze(path)
        dominant, dominant_count = Counter(row['SwapChainAddress'] for row in measured).most_common(1)[0]
        assert actual['all_foreground_frames'] == len(measured), actual
        assert actual['statistics']['frames'] == dominant_count and actual['selected_swapchain'] == dominant, actual
        assert actual['excluded'] == {'background_or_unknown':0,'invalid':0,'other_process':0}, actual
        by_qpc = {(int(row['CPUStartQPC']),row['SwapChainAddress']):row for row in measured}
        for frame in actual['worst_frames']:
            row=by_qpc[(int(frame['qpc']),frame['swapchain'])]
            assert frame['frame_ms'] == float(row['MsBetweenAppStart'])
            for dest,src in [('cpu_busy_ms','MsCPUBusy'),('cpu_wait_ms','MsCPUWait'),
                             ('gpu_busy_ms','MsGPUBusy'),('gpu_wait_ms','MsGPUWait')]:
                assert frame[dest] == float(row[src])
        assert actual['csv_metric_columns']['frame_ms'] == 'MsBetweenAppStart'
        assert actual['swapchain_selection'] == 'prefer_nonzero_dxgi_d3d9'
        # Deliberately make compositor/Other rows outnumber application frames.
        # Repetition is a synthetic count-pressure fixture, not another measurement.
        other = [row for row in measured if row['PresentRuntime']=='Other' and int(row['SwapChainAddress'],16)==0]
        assert other
        crowded = measured + other*3
        assert len(other)*4 > dominant_count
        csv_file(path/'frames.csv', crowded)
        original_csv=(path/'frames.csv').read_bytes()
        preferred=analyze(path)
        assert preferred['statistics']['frames'] == dominant_count
        assert preferred['selected_swapchain'] == dominant
        assert preferred['all_foreground_frames'] == len(crowded)
        assert preferred['selection_excluded_frames'] == len(other)*4
        assert preferred['swapchain_selection'] == 'prefer_nonzero_dxgi_d3d9'
        assert all(row['present_runtime']=='DXGI' for row in preferred['worst_frames'])
        assert (path/'frames.csv').read_bytes() == original_csv
        assert any('Other/0x0' in warning for warning in preferred['warnings'])
        # D3D9 has the same application-stream priority.
        csv_file(path/'frames.csv',[dict(row,PresentRuntime='D3D9') if row['PresentRuntime']=='DXGI' else row for row in crowded])
        d3d9=analyze(path)
        assert d3d9['statistics']['frames']==dominant_count and d3d9['selected_swapchain']==dominant
        assert all(row['present_runtime']=='D3D9' for row in d3d9['worst_frames'])
        # Other-only reports remain inspectable, but their provenance is explicit.
        csv_file(path/'frames.csv',other)
        fallback=analyze(path)
        assert fallback['statistics']['frames']==len(other)
        assert fallback['swapchain_selection']=='fallback_largest_unverified_runtime'
        assert any('не подтверждена' in warning for warning in fallback['warnings'])
    print('PASS: frame percentiles, shuffled QPCs, foreground boundaries, phases, absent data, both PresentMon schemas, real 2.6 CSV rows with synthetic focus, DXGI/D3D9 priority over larger Other streams and explicit fallback.')


if __name__ == '__main__':
    main()

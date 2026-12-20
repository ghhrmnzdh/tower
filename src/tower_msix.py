"""Windows Claude Desktop launcher. A proxy flag does not establish VPN use."""
import json
import os
import subprocess
import threading

_QUERY = r"""
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
$p = @(Get-AppxPackage -Name Claude | Where-Object { $_.PackageFamilyName -eq 'Claude_pzs8sxrjxfjjc' })
if ($p.Count -ne 1) { throw 'Expected one Claude MSIX package for this user.' }
$p = $p[0]
$m = Get-AppxPackageManifest -Package $p.PackageFullName
$a = @($m.Package.Applications.Application | Where-Object { $_.Id -eq 'Claude' })
if ($a.Count -ne 1 -or $a[0].Executable -ne 'app\Claude.exe') { throw 'Unexpected Claude manifest.' }
$exe = Join-Path $p.InstallLocation $a[0].Executable
if (!(Test-Path -LiteralPath $exe -PathType Leaf)) { throw 'Claude executable unavailable.' }
$active = @(Get-CimInstance Win32_Process -Filter "Name='Claude.exe'" | Where-Object {
    $null -eq $_.ExecutablePath -or $_.ExecutablePath -like '*\WindowsApps\Claude_*\app\Claude.exe' -or
    $_.ExecutablePath -like '*\AnthropicClaude\*' -or $_.ExecutablePath -eq $exe
})
[pscustomobject]@{exe=$exe;count=$active.Count} | ConvertTo-Json -Compress
"""

def inspect():
    shell = os.path.join(os.environ['SystemRoot'], 'System32', 'WindowsPowerShell',
                         'v1.0', 'powershell.exe')
    result = subprocess.run([shell, '-NoLogo', '-NoProfile', '-NonInteractive',
                             '-Command', _QUERY], capture_output=True, timeout=15,
                            creationflags=subprocess.CREATE_NO_WINDOW)
    if result.returncode:
        raise RuntimeError(result.stderr.decode('utf-8', 'replace')[:300])
    data = json.loads(result.stdout.decode('utf-8-sig'))
    return data['exe'], int(data['count'])

_status = 'checking'
_child = None

def _probe():
    global _status
    try:
        inspect()
        _status = 'MSIX found'
    except Exception:
        _status = 'retry (d)'

def snapshot():
    if _child is not None and _child.poll() is None:
        label = 'flag sent'
    else:
        label = _status
    return dict(msix=label, installed=_status == 'MSIX found',
                running=label == 'flag sent', guarded=None,
                pid=_child.pid if label == 'flag sent' else None)

def ready(state, listening):
    return (state.routed and state.enforce and state.claude_allowed()
            and listening(state.proxy_port))

def launch(state, listening, flag):
    global _child, _status
    if not ready(state, listening):
        return dict(error='Guard unavailable. Check routing, country and network.')
    try:
        exe, count = inspect()
        _status = 'MSIX found'
    except Exception as exc:
        _status = 'retry (d)'
        return dict(error='MSIX check failed: ' + str(exc)[:160])
    if count:
        return dict(error='Claude Desktop is already running. Quit it fully from the tray first.')
    if not ready(state, listening):
        return dict(error='Guard changed during detection. Launch cancelled.')
    proxy = 'http://127.0.0.1:%d' % state.proxy_port
    env = dict(os.environ, HTTPS_PROXY=proxy, HTTP_PROXY=proxy,
               NO_PROXY='localhost,127.0.0.1,::1')
    try:
        _child = subprocess.Popen([exe, flag(state.proxy_port)], env=env,
                                  cwd=os.path.dirname(exe))
        try:
            code = _child.wait(timeout=1.5)
            return dict(error='Launcher exited (%s). Check the tray. Proxy use is unknown.' % code)
        except subprocess.TimeoutExpired:
            return dict(ok=True)
    except OSError as exc:
        return dict(error='Windows launch error: ' + str(exc)[:160])

if __name__ == '__main__':
    path, count = inspect()
    print('MSIX found:', path, '\nDesktop processes:', count)

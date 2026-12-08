"""Import finished journals from a user-selected Google Drive desktop folder.

Never deletes, edits, or uploads source files. No Google credentials are needed.
"""
import argparse
import ctypes
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time

from import_recording import import_journal, read_journal, MAX_BYTES
from desktop_import import desktop_directory


def save_json(path, value):
    path = Path(path)
    temporary = path.with_suffix(path.suffix + '.tmp')
    temporary.write_text(json.dumps(value, indent=2), encoding='utf-8')
    os.replace(temporary, path)


def scan(source, destination, demo_destination, state, *, now=None, settle=5):
    """Validate an unchanged snapshot, then use the existing atomic importer."""
    now = time.time() if now is None else now
    source, destination, demo_destination = map(Path, (source, destination, demo_destination))
    if not source.is_dir():
        raise FileNotFoundError('The selected Drive folder is unavailable. Check Drive for desktop.')
    if source.resolve() in (destination.resolve(), demo_destination.resolve()):
        raise ValueError('The synced source folder must be separate from the recording destinations.')
    result = {'checked': 0, 'imported': 0, 'errors': []}
    for file in sorted(source.glob('*.wattune')):
        if file.name == 'Active.wattune' or file.is_symlink():
            continue
        stamp = ""
        try:
            before = file.stat()
            stamp = f'{before.st_size}:{before.st_mtime_ns}'
            previous = state.get(file.name, {})
            if previous.get('stamp') == stamp and (previous.get('done') or previous.get('retry_at', 0) > now):
                continue
            if now - before.st_mtime < settle:
                continue
            if not 0 < before.st_size <= MAX_BYTES:
                raise ValueError('Recording size is outside the supported range.')
            with tempfile.TemporaryDirectory(prefix='wattune-drive-') as temp:
                snapshot = Path(temp) / file.name
                shutil.copyfile(file, snapshot)
                after = file.stat()
                if (before.st_size, before.st_mtime_ns) != (after.st_size, after.st_mtime_ns):
                    continue
                result['checked'] += 1
                parsed = read_journal(snapshot)
                target = demo_destination if parsed['demo'] else destination
                imported = import_journal(snapshot, target, allow_demo=parsed['demo'])
                state[file.name] = {'stamp': stamp, 'done': True, 'sha256': parsed['sha256'], 'recording': imported['id'], 'simulation': parsed['demo']}
                result['imported'] += int(not imported.get('already_imported', False))
        except (OSError, ValueError, KeyError, TypeError) as error:
            result['errors'].append({'file': file.name, 'message': str(error)})
            state[file.name] = {'stamp': stamp, 'done': False, 'retry_at': now + 120, 'error': str(error)}
    return result


def watcher(config_path):
    config_path = Path(config_path).resolve()
    lock = None
    if os.name == 'nt':
        kernel = ctypes.windll.kernel32
        kernel.CreateMutexW.restype = ctypes.c_void_p
        kernel.CreateMutexW.argtypes = [ctypes.c_void_p, ctypes.c_int, ctypes.c_wchar_p]
        kernel.CloseHandle.argtypes = [ctypes.c_void_p]
        lock = kernel.CreateMutexW(None, False, 'Local\\WattuneDrive-' + hashlib.sha256(str(config_path).encode()).hexdigest()[:20])
        if not lock: raise OSError('Cannot lock the sync process.')
        if kernel.GetLastError() == 183: kernel.CloseHandle(lock); return
    state_path = config_path.with_name('drive-sync-state.json')
    status_path = config_path.with_name('drive-sync-status.json')
    try:
        state = json.loads(state_path.read_text(encoding='utf-8')) if state_path.exists() else {}
        while True:
            config = json.loads(config_path.read_text(encoding='utf-8'))
            if not config.get('enabled'): break
            try:
                result = scan(config['source'], config['destination'], config['demo_destination'], state)
                save_json(state_path, state)
                save_json(status_path, {'updated': time.time(), 'watching': config['source'], **result})
            except (OSError, ValueError) as error:
                save_json(status_path, {'updated': time.time(), 'error': str(error)})
            time.sleep(15)
    finally:
        if lock: ctypes.windll.kernel32.CloseHandle(lock)


def shortcut_path():
    return Path(os.environ['APPDATA']) / 'Microsoft/Windows/Start Menu/Programs/Startup/Wattune Drive Sync.lnk'


def setup(root):
    import tkinter as tk
    from tkinter import filedialog, messagebox
    window = tk.Tk(); window.withdraw()
    try:
        source = filedialog.askdirectory(title='Choose Google Drive > My Drive > Wattune Logs')
        if not source: return
        desktop = desktop_directory(root)
        if desktop is None:
            selected = filedialog.askdirectory(title='Choose the folder containing your desktop Wattune app')
            if not selected: return
            desktop = Path(selected)
            if not (desktop / 'recordings.py').is_file() and not (desktop / 'Wattune.exe').is_file():
                raise ValueError('Select the folder containing Wattune.exe.')
        config = root / 'drive-sync.json'
        save_json(config, {'enabled': True, 'source': str(Path(source).resolve()), 'destination': str(desktop / 'logs'), 'demo_destination': str(root / 'demo-imports')})
        # Always start the packaged watcher hidden; no console window or shell interpolation.
        executable = Path(sys.executable).resolve()
        if not getattr(sys, 'frozen', False):
            raise ValueError('Use Start Drive Sync.exe for automatic startup setup.')
        env = os.environ | {'WATTUNE_SYNC_EXE':str(executable), 'WATTUNE_SYNC_CONFIG':str(config), 'WATTUNE_SYNC_LINK':str(shortcut_path())}
        script = "$s=(New-Object -ComObject WScript.Shell).CreateShortcut($env:WATTUNE_SYNC_LINK); $s.TargetPath=$env:WATTUNE_SYNC_EXE; $s.Arguments='--watch --config \"'+$env:WATTUNE_SYNC_CONFIG+'\"'; $s.WindowStyle=7; $s.Save()"
        subprocess.run(['powershell.exe','-NoProfile','-NonInteractive','-Command',script],env=env,check=True,creationflags=subprocess.CREATE_NO_WINDOW)
        subprocess.Popen([str(executable),'--watch','--config',str(config)],creationflags=subprocess.CREATE_NO_WINDOW | subprocess.DETACHED_PROCESS)
        messagebox.showinfo('Wattune automatic imports', 'Automatic imports are enabled, including after Windows sign-in.\n\nKeep Drive for desktop running and make Wattune Logs available offline. Real and simulated recordings stay separate. Source files are never deleted.\n\nRun Stop Drive Sync.cmd to disable automatic imports.')
    except Exception as error: messagebox.showerror('Could not enable automatic imports', str(error))
    finally: window.destroy()


def main():
    root = Path(sys.executable if getattr(sys, 'frozen', False) else __file__).resolve().parent
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--watch', action='store_true')
    parser.add_argument('--stop', action='store_true')
    parser.add_argument('--config',type=Path)
    args = parser.parse_args()
    config = args.config or root / 'drive-sync.json'
    if args.stop:
        if config.exists():
            value = json.loads(config.read_text()); value['enabled'] = False; save_json(config,value)
        if os.name == 'nt': shortcut_path().unlink(missing_ok=True)
    elif args.watch: watcher(config)
    else: setup(root)

if __name__ == '__main__':
    try: main()
    except Exception as error:
        root = Path(sys.executable if getattr(sys, 'frozen', False) else __file__).resolve().parent
        save_json(root / 'drive-sync-status.json', {'error': str(error), 'updated': time.time()})
        raise SystemExit(1)

"""Build HSR PlayTools and update its installed PlayCover copies."""
import argparse
import fcntl
import json
import os
import pathlib
import shutil
import subprocess
import tempfile
import time

ROOT = pathlib.Path(__file__).resolve().parent
BUNDLE_ID = 'com.miHoYo.hkrpg'
PLUGIN_NAME = 'HSRPlayTools.dylib'
APP_PROCESS = """
ObjC.import("AppKit");
function run(argv) {
    const [bundleId, executable, pid] = argv;
    const apps = $.NSRunningApplication.runningApplicationsWithBundleIdentifier(bundleId);
    for (let index = 0; index < apps.count; index++) {
        const app = apps.objectAtIndex(index);
        if (app.isTerminated || ObjC.unwrap(app.executableURL.path) !== executable) continue;
        if (!pid) return String(app.processIdentifier);
        if (app.processIdentifier === Number(pid)) {
            if (!app.terminate) throw new Error("The game rejected the quit request.");
            return String(pid);
        }
    }
    return "0";
}
"""


def installed_game_process(app, env, quit_pid=None):
    command = ['/usr/bin/osascript', '-l', 'JavaScript', '-e', APP_PROCESS,
               '--', BUNDLE_ID, str(app / 'hkrpg')]
    if quit_pid is not None:
        command.append(str(quit_pid))
    return int(subprocess.check_output(command, text=True, env=env, timeout=10))


def wait_for_game(app, env, stopped_pid=None):
    deadline = time.monotonic() + 30
    while time.monotonic() < deadline:
        pid = installed_game_process(app, env)
        if stopped_pid is None and pid:
            return pid
        if stopped_pid is not None and pid != stopped_pid:
            return pid
        time.sleep(0.25)
    action = 'quit' if stopped_pid is not None else 'launch'
    raise RuntimeError(f'Timed out waiting for the game to {action}.')


def deploy_plugin(output, build_dir, env, *, restart=True):
    container = pathlib.Path.home().resolve() / 'Library/Containers/io.playcover.PlayCover'
    app = container / 'Applications' / f'{BUNDLE_ID}.app'
    canonical = container / 'PlayTools/UserPlugins' / BUNDLE_ID / PLUGIN_NAME
    installed = app / 'Frameworks/UserPlugins' / PLUGIN_NAME
    if not canonical.is_file() or not installed.is_file():
        print('PlayCover deployment skipped. Register HSRPlayTools.dylib in the game settings first.')
        return
    if canonical.resolve() != canonical or installed.resolve() != installed:
        raise RuntimeError('Expected the PlayCover plugin copies at their registered paths.')
    if any(path.parent.stat().st_dev != build_dir.stat().st_dev for path in (canonical, installed)):
        raise RuntimeError('The project and both PlayCover plugin copies must be on the same volume.')

    staged_canonical = build_dir / 'canonical.dylib'
    staged_installed = build_dir / PLUGIN_NAME
    previous_canonical = build_dir / 'previous-canonical.dylib'
    shutil.copy2(output, staged_canonical)
    shutil.copy2(output, staged_installed)
    subprocess.run(['/usr/bin/codesign', '--force', '--sign', '-', '--timestamp=none',
                    str(staged_installed)], check=True, env=env)
    subprocess.run(['/usr/bin/codesign', '--verify', str(staged_installed)], check=True, env=env)

    if (canonical.read_bytes() == staged_canonical.read_bytes()
            and installed.read_bytes() == staged_installed.read_bytes()):
        print('PlayCover plugin copies are already current.')
        return
    shutil.copy2(canonical, previous_canonical)
    # Atomic replacement keeps the old inode available to a running game.
    staged_canonical.replace(canonical)
    try:
        staged_installed.replace(installed)
    except OSError:
        previous_canonical.replace(canonical)
        raise
    print(f'Updated PlayCover plugin copies for {BUNDLE_ID}.', flush=True)

    if not restart:
        print('Automatic restart disabled. The update applies on the next launch.')
        return
    pid = installed_game_process(app, env)
    if not pid:
        print('The game will load the update on its next launch.')
        return
    print(f'Restarting the game (PID {pid})...', flush=True)
    installed_game_process(app, env, quit_pid=pid)
    new_pid = wait_for_game(app, env, stopped_pid=pid)
    if not new_pid:
        subprocess.run(['/usr/bin/open', str(app)], check=True, env=env)
        new_pid = wait_for_game(app, env)
    print(f'The game restarted (PID {new_pid}).')


def build(build_dir, *, restart=True):
    env = os.environ.copy()
    temporary = str(build_dir)
    env.update(TMPDIR=temporary, TMP=temporary, TEMP=temporary,
               CLANG_MODULE_CACHE_PATH=str(build_dir / 'module-cache'),
               XCRUN_NO_CACHE='1')
    version = (ROOT / 'VERSION').read_text().strip()
    if not version or any(ord(c) < 32 for c in version):
        raise RuntimeError('Invalid version metadata')
    output = ROOT / PLUGIN_NAME
    source = (ROOT / 'HSRPlayTools.luau').read_bytes()
    if not source:
        raise RuntimeError('Lua source is empty')

    clang = subprocess.check_output(['xcrun', '--find', 'clang'], text=True, env=env).strip()
    sdk = subprocess.check_output(['xcrun', '--sdk', 'macosx', '--show-sdk-path'],
                                  text=True, env=env).strip()
    flags = [clang, '-target', 'arm64-apple-ios14.0-macabi', '-isysroot', sdk,
             '-O2', '-Wall', '-Wextra', '-Werror', '-fblocks', '-lobjc',
             '-DHSR_DISPLAY_VERSION=' + json.dumps(version)]
    # A trailing NUL matches the C string representation; runtime excludes it.
    rows = [','.join(str(b) for b in source[i:i+24]) for i in range(0, len(source), 24)]
    (build_dir / 'embedded_lua.h').write_text(
        'static const unsigned char embedded_lua[] = {\n' + ',\n'.join(rows) + ',0\n};\n')
    candidate = build_dir / output.name
    subprocess.run(flags + ['-I', str(build_dir), '-dynamiclib',
        '-install_name', '@rpath/HSRPlayTools.dylib',
        str(ROOT / 'HSRPlayTools.c'), '-o', str(candidate)], check=True, env=env, cwd=build_dir)
    if source + b'\0' not in candidate.read_bytes():
        raise RuntimeError('Embedded Lua verification failed')
    candidate.replace(output)
    print(f'Completed: {output}; embedded Lua: {len(source)} bytes', flush=True)
    deploy_plugin(output, build_dir, env, restart=restart)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('action', choices=['build'])
    parser.add_argument('--no-restart', action='store_true', help='Update installed copies without restarting the game.')
    args = parser.parse_args()
    directory = os.open(ROOT, os.O_RDONLY)
    try:
        fcntl.flock(directory, fcntl.LOCK_EX)
        with tempfile.TemporaryDirectory(dir=ROOT, prefix='.hsr-plugin-build-') as temporary:
            build(pathlib.Path(temporary), restart=not args.no_restart)
    finally:
        os.close(directory)


if __name__ == '__main__':
    main()

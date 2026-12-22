#!/usr/bin/env python3
"""Exercise the install scripts against a local server, in copies of the scripts.

Each test copies the scripts it runs into a temporary repository and swaps, in
the copy only, the pinned address and sha256 for those of a small fixture
served from 127.0.0.1, and /Applications for a temporary folder (HOME is
temporary too, so ~/Applications already is). Before running,
it checks that every swap happened and that the commands that would reach the
real app, the signing keychain or this machine's identity (pgrep, pkill, open,
codesign, security, defaults, ioreg) resolve to stubs, as does mktemp, so that
every temporary lands where the test looks. rm, cp, mkdir and mv go through a
guard that refuses any path outside the test's folder, or with `..` as a part,
and the test fails naming it. A script may name any of these only by its bare
name and may not change what the bare name finds, since the PATH would not
catch it otherwise: outside a comment line, a full path to one of them anywhere
(except the argument `-T /usr/bin/codesign`), an assignment to PATH,
`command -p`, `env -i`, a login shell, killall, launchctl or osascript gets the
script refused before it is copied. The scripts run under /bin/bash with only
the system folders on the PATH, which is what a Mac with the Command Line Tools
and nothing else has: /bin/bash there is 3.2, where an empty array under
`set -u` aborts.
"""
import hashlib
import http.server
import io
import os
from pathlib import Path
import plistlib
import pwd
import re
import shutil
import socket
import subprocess
import tarfile
import tempfile
import threading
import unittest

SCRIPTS = Path(__file__).resolve().parent
BASH = '/bin/bash'
SYSTEM_PATH = '/usr/bin:/bin:/usr/sbin:/sbin'
MODEL_NAME = 'ggml-large-v3-turbo-q5_0.bin'
PINNED_MODEL_URL = ('https://huggingface.co/ggerganov/whisper.cpp/resolve/'
                    '5359861c739e955e79d9a303bcbc70fb988958b1/ggml-large-v3-turbo-q5_0.bin')
PINNED_MODEL_SHA256 = '394221709cd5ad1f40c46e6031ca61bce88931e6e088c188294c6d5a55ffa7e2'
PINNED_CMAKE_URL = ('https://github.com/Kitware/CMake/releases/download/v4.5.2/'
                    'cmake-4.5.2-macos-universal.tar.gz')
PINNED_CMAKE_SHA256 = '55d0cc30ab949dfa074a84cce5b90b45554ed035e032cd6470bc8dae09e86778'
STUBBED = ('pgrep', 'pkill', 'open', 'codesign', 'security', 'defaults', 'ioreg', 'mktemp')
# The commands that delete, copy, create or move. Each goes through a guard
# that refuses a path outside the test's folder, or one with `..` as a part,
# before running the real one, so a script that finds the person's folder by
# something other than HOME still cannot reach the real app through these
# four. Other commands write by their own means and are not guarded: the
# `tar -x` of pinned-cmake.sh extracts into a folder made by mktemp, which the
# stub puts under the test's TMPDIR.
GUARDED = ('rm', 'cp', 'mkdir', 'mv')
LOCATION_LIBRARY = 'app-location.sh'
# A script under test names a stubbed or guarded command by its bare name only,
# and does not change what the bare name finds. Telling a call from an argument
# by the shell's grammar leaves gaps (`if`, `!`, `{ }`, `case`, a variable), so a
# full path to one of them is refused anywhere outside a comment line. The one
# exception is the exact argument `-T /usr/bin/codesign` of `security import` in
# build-app.sh, which names the program allowed to use the key and runs nothing.
ALLOWED_ARGUMENT = '-T /usr/bin/codesign'
FULL_PATH = re.compile(r'(?<![\w$}.~-])/(?:[^\s"\'`;&|()<>{}]*/)?(%s)(?![\w.-])'
                       % '|'.join(STUBBED + GUARDED))
# What makes the bare name find the system's command: a PATH set by the script,
# `command -p`, `env -i` and a login shell, which reads the profile's PATH.
LEAVES_THE_STUBS = re.compile(
    r'(?<![\w$])PATH\+?='
    r'|\{PATH:?='
    r'|\bcommand(?:\s+-[A-Za-z]+)*\s+-[A-Za-z]*p'
    r'|\benv(?:\s+(?:-u\s+\S+|-[A-Za-z]+|\w+=\S*))*\s+(?:-[A-Za-z]*i\b|--ignore-environment\b|-(?=\s|$))'
    r'|(?<![\w.-])(?:bash|zsh|sh)(?:\s+-[A-Za-z]+)*\s+(?:-[A-Za-z]*l[A-Za-z]*|--login)\b')
# What reaches the app with no stub in the way.
NEVER_CALLED = re.compile(r'\b(killall|launchctl|osascript)\b')
# The guard in front of rm, cp, mkdir and mv. A path outside TEST_ROOT, given
# whole or relative to the current folder, or one with `..` as a part, which
# can lead out of TEST_ROOT from under it, is written to the log as
# `outside <command> <path>` and refused; ScriptCase fails the test on that
# line. A test can make a call fail on purpose: STUB_STATE/<command>.rule holds
# a glob for the first argument that is not an option, the source of a cp or a
# mv, and on the second line `fail`, or a signal sent to the whole process
# group, which only a script started in a session of its own may use.
GUARD = '''name="$(basename "$0")"
for arg in "$@"; do
  case "$arg" in
    -*) continue ;;
    /*) path="$arg" ;;
    *) path="$PWD/$arg" ;;
  esac
  case "$path" in
    */../*|*/..) ;;
    "$TEST_ROOT"/*) continue ;;
  esac
  printf "outside %s %s\\n" "$name" "$path" >> "$STUB_LOG"
  echo "test guard: $name refused $path, outside the test folder" >&2
  exit 97
done
rule="$STUB_STATE/$name.rule"
if [ -f "$rule" ]; then
  { IFS= read -r pattern; IFS= read -r action; } < "$rule"
  for arg in "$@"; do
    case "$arg" in -*) continue ;; esac
    case "$arg" in
      $pattern)
        printf "made to fail: %s %s\\n" "$name" "$arg" >> "$STUB_LOG"
        if [ "$action" = fail ]; then
          echo "$name: $arg: Input/output error" >&2
          exit 1
        fi
        kill -s "$action" 0
        exit 1 ;;
    esac
    break
  done
fi
exec /bin/"$name" "$@"'''


def reaches_the_system(text):
    """The lines of a script that would get past the stubs on the PATH."""
    found = []
    for number, line in enumerate(text.splitlines(), 1):
        if line.lstrip().startswith('#'):
            continue
        code = line.replace(ALLOWED_ARGUMENT, '')
        if FULL_PATH.search(code) or LEAVES_THE_STUBS.search(code) or NEVER_CALLED.search(code):
            found.append('%d: %s' % (number, line.strip()))
    return found

FIXTURE = b'lmgg' + bytes(range(256)) * 64
FIXTURE_SHA256 = hashlib.sha256(FIXTURE).hexdigest()
# Same size and magic, other bytes: only the checksum can tell it apart.
LOOKALIKE = b'lmgg' + bytes(reversed(range(256))) * 64
HTML_PAGE = b'<!doctype html><html><body>Access denied by your network policy</body></html>\n'
# The app's own check: magic in hex and a 400 MB floor (ModelStore in
# Transcriber.swift). A sparse file passes it without writing 450 MB.
ACCEPTED_BYTES = 450 * 1048576
# The user running the tests, which `id -un` answers inside a script too.
ME = pwd.getpwuid(os.getuid()).pw_name


def cmake_archive(with_program=True):
    buffer = io.BytesIO()
    with tarfile.open(fileobj=buffer, mode='w:gz') as archive:
        name = 'cmake-4.5.2-macos-universal/CMake.app/Contents/bin/cmake'
        if not with_program:
            name = 'cmake-4.5.2-macos-universal/CMake.app/Contents/README'
        body = b'#!/bin/sh\necho "fake cmake $*"\n'
        info = tarfile.TarInfo(name)
        info.size = len(body)
        info.mode = 0o755
        archive.addfile(info, io.BytesIO(body))
    return buffer.getvalue()


CMAKE_ARCHIVE = cmake_archive()
CMAKE_ARCHIVE_SHA256 = hashlib.sha256(CMAKE_ARCHIVE).hexdigest()


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'

    def do_GET(self):
        self.server.hits.append(self.path)
        spec = self.server.routes.get(self.path)
        if spec is None:
            spec = ('body', 404, b'not found\n', 'text/plain')
        if spec[0] == 'redirect':
            self.send_response(302)
            self.send_header('Location', spec[1])
            self.send_header('Content-Length', '0')
            self.end_headers()
        elif spec[0] == 'body':
            _, status, body, content_type = spec
            self.send_response(status)
            self.send_header('Content-Type', content_type)
            self.send_header('Content-Length', str(len(body)))
            self.end_headers()
            self.wfile.write(body)
        elif spec[0] == 'cut':
            # Promises the whole body and closes halfway, like a dropped link.
            body = spec[1]
            self.send_response(200)
            self.send_header('Content-Type', 'application/octet-stream')
            self.send_header('Content-Length', str(len(body)))
            self.end_headers()
            self.wfile.write(body[:len(body) // 2])
            self.wfile.flush()
            self.close_connection = True

    def log_message(self, *args):
        pass


class Server:
    def __init__(self):
        self.httpd = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Handler)
        self.httpd.daemon_threads = True
        # A client that hangs up on the cut body is the case, not a fault.
        self.httpd.handle_error = lambda request, address: None
        self.httpd.routes = {}
        self.httpd.hits = []
        self.thread = threading.Thread(target=self.httpd.serve_forever, daemon=True)
        self.thread.start()

    @property
    def base(self):
        return 'http://127.0.0.1:%d' % self.httpd.server_address[1]

    @property
    def routes(self):
        return self.httpd.routes

    @property
    def hits(self):
        return self.httpd.hits

    def close(self):
        self.httpd.shutdown()
        self.httpd.server_close()


def refused_url():
    """An address where nothing listens: the port was bound and released."""
    with socket.socket() as probe:
        probe.bind(('127.0.0.1', 0))
        port = probe.getsockname()[1]
    return 'http://127.0.0.1:%d/model' % port


def last_error(out):
    """From the last line a script's `fail` wrote to the end."""
    starts = [m.start() for m in re.finditer(r'^error: ', out, re.MULTILINE)]
    assert starts, 'no error line in:\n' + out
    return out[starts[-1]:]


# /Applications as a folder of its own, and not the end of $HOME/Applications
# or ~/Applications: those already point into the temporary HOME, and swapping
# them too would leave the copy with no user folder at all.
SYSTEM_APPLICATIONS = re.compile(r'(?<![A-Za-z0-9_~}])/Applications')


def swap_system_applications(path, folder):
    text = path.read_text()
    count = len(SYSTEM_APPLICATIONS.findall(text))
    text = SYSTEM_APPLICATIONS.sub(lambda _: str(folder), text)
    assert not SYSTEM_APPLICATIONS.findall(text), '%s: /Applications left after the swap' % path.name
    path.write_text(text)
    return count


def swap(path, old, new):
    text = path.read_text()
    count = text.count(old)
    assert count >= 1, '%s: %r not found, the swap would test the real value' % (path.name, old)
    text = text.replace(old, new)
    assert old not in text
    path.write_text(text)
    return count


def write_executable(path, body):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text('#!/bin/bash\n' + body + '\n')
    path.chmod(0o755)


def sparse_model(path, magic=b'lmgg', size=ACCEPTED_BYTES):
    path.parent.mkdir(parents=True, exist_ok=True)
    with open(path, 'wb') as handle:
        handle.write(magic)
        handle.truncate(size)


class ScriptCase(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.root = Path(self.temp.name).resolve()
        self.repo = self.root / 'repo'
        (self.repo / 'scripts').mkdir(parents=True)
        self.home = self.root / 'home'
        self.home.mkdir()
        self.tmpdir = self.root / 'tmp'
        self.tmpdir.mkdir()
        self.apps = self.root / 'apps-folder'
        self.apps.mkdir()
        # Not created: on a Mac it exists only once someone makes it.
        self.user_apps = self.home / 'Applications'
        self.state = self.root / 'state'
        self.state.mkdir()
        self.log = self.root / 'stub.log'
        self.log.write_text('')
        self.stubs = self.root / 'stubs'
        self.stubs.mkdir()
        self.model_dir = self.home / 'Library/Application Support/NeverType/models'
        self.dest = self.model_dir / MODEL_NAME
        self.server = Server()
        self.addCleanup(self.server.close)
        self.addCleanup(self.temp.cleanup)
        log = 'printf "%s\\n" "$(basename "$0") $*" >> "$STUB_LOG"'
        # A PID above macOS's 99999, which no process has: a `kill "$pid"` on
        # this answer finds nothing to stop on the machine running the tests.
        write_executable(self.stubs / 'pgrep', log + '\n[ -f "$STUB_STATE/running" ] || exit 1\necho 123456')
        write_executable(self.stubs / 'pkill', log + '\nrm -f "$STUB_STATE/running"')
        write_executable(self.stubs / 'open', log)
        write_executable(self.stubs / 'codesign', log)
        write_executable(self.stubs / 'security', log + '''
case "$1" in
  find-identity) echo '  1) 0000 "NeverType Local Signing"' ;;
  list-keychains) echo "    \\"$HOME/Library/Keychains/nevertype-signing.keychain-db\\"" ;;
esac''')
        # build-app.sh derives the keychain password from the hardware UUID,
        # and the security stub logs its arguments: with the real ioreg, this
        # Mac's password would land in the log and in a failure message.
        write_executable(self.stubs / 'ioreg',
                         'echo \'    "IOPlatformUUID" = "00000000-0000-4000-8000-000000000000"\'')
        # update.sh reads the version of the installed app with
        # `defaults read <plist> <key>`. The stand-in answers from that file,
        # which is in the test's folder, and from nothing else.
        write_executable(self.stubs / 'defaults', '''
[ "$#" -eq 3 ] && [ "$1" = read ] || exit 1
case "$2" in "$TEST_ROOT"/*) ;; *) exit 1 ;; esac
exec /usr/bin/plutil -extract "$3" raw -o - "$2"''')
        # On macOS `mktemp -d` with no template ignores TMPDIR (measured
        # 2026-12-22: `env TMPDIR=<folder>/ mktemp -d` answered
        # /var/folders/.../T/tmp.XXXX), so the extracted cmake and the
        # certificate folder would land where no assertion looks.
        write_executable(self.stubs / 'mktemp', '''
if [ "$#" -eq 1 ] && [ "$1" = -d ]; then
  exec /usr/bin/mktemp -d "${TMPDIR%/}/tmp.XXXXXXXXXX"
fi
exec /usr/bin/mktemp "$@"''')
        for name in GUARDED:
            write_executable(self.stubs / name, GUARD)
        self.addCleanup(self.assert_stayed_inside)
        self.env = {
            'HOME': str(self.home),
            'TMPDIR': str(self.tmpdir) + '/',
            'PATH': str(self.stubs) + ':' + SYSTEM_PATH,
            'STUB_LOG': str(self.log),
            'STUB_STATE': str(self.state),
            'LANG': 'en_US.UTF-8',
            'TEST_ROOT': str(self.root),
        }

    def copy(self, name, source=SCRIPTS):
        reaching = reaches_the_system((source / name).read_text())
        self.assertEqual(reaching, [], '%s would reach the real system past the stubs' % name)
        target = self.repo / 'scripts' / name
        shutil.copy(source / name, target)
        target.chmod(0o755)
        return target

    def copy_fetch_model(self, url):
        target = self.copy('fetch-model.sh')
        self.assertEqual(swap(target, PINNED_MODEL_URL, url), 1)
        self.assertEqual(swap(target, PINNED_MODEL_SHA256, FIXTURE_SHA256), 1)
        # The original too, though these copies stop before the fourth step: an
        # edit that moved its download earlier would pull 1.6 GB from OpenAI's
        # CDN on the machine running the tests.
        self.assertEqual(swap(target, FetchModelTests.PINNED_ORIGINAL_URL, refused_url()), 1)
        remote = re.findall(r'https?://(?!127\.0\.0\.1[:/])[^\s"]*', target.read_text())
        self.assertEqual(remote, [], 'the copy would download from the internet')
        return target

    def copy_with_applications(self, name):
        """The script and the library that says where the app lives, both with
        /Applications swapped for the test folder."""
        target = self.copy(name)
        swap_system_applications(target, self.apps)
        library = self.copy(LOCATION_LIBRARY)
        # The one line every script reads the system folder from.
        self.assertGreaterEqual(swap_system_applications(library, self.apps), 1)
        self.assertIn('SYSTEM_APPLICATIONS="%s"' % self.apps, library.read_text())
        return target

    def bundle(self, folder, marker='old', commit=None):
        """An installed NeverType.app with the files verify-install.sh reads."""
        contents = folder / 'NeverType.app/Contents'
        (contents / 'Resources').mkdir(parents=True)
        (contents / 'marker').write_text(marker + '\n')
        (contents / 'Resources/ggml-silero-v6.2.0.bin').write_bytes(b'lmgg' + b'\0' * 900 * 1024)
        if commit is not None:
            with open(contents / 'Info.plist', 'wb') as handle:
                plistlib.dump({'NeverTypeCommit': commit}, handle)
        return folder / 'NeverType.app'

    def marker(self, folder):
        return (folder / 'NeverType.app/Contents/marker').read_text().strip()

    def read_only(self, folder):
        """The folder loses write permission, as /Applications does for a user
        who is not an administrator, and gets it back at the end."""
        folder.chmod(0o555)
        self.addCleanup(folder.chmod, 0o755)
        self.assertFalse(os.access(folder, os.W_OK), 'the folder still accepts writing')

    def owned_by(self, name):
        """stat answers `name` as the owner of every file, as for an app
        another account of the Mac installed, and runs the real stat for
        everything else."""
        write_executable(self.stubs / 'stat', '''
if [ "$#" -eq 2 ] && [ "$1" = "-f%Su" ]; then
  echo "''' + name + '''"
  exit 0
fi
exec /usr/bin/stat "$@"''')

    def stub_build_app(self):
        # The real build-app.sh touches the signing keychain; this one only
        # leaves a bundle where install.sh expects it.
        write_executable(self.repo / 'scripts/build-app.sh', '''
printf "%s\\n" "build-app.sh" >> "$STUB_LOG"
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
mkdir -p "$root/build/NeverType.app/Contents"
echo new > "$root/build/NeverType.app/Contents/marker"''')

    def check_stubs(self):
        resolved = subprocess.run(
            [BASH, '-c', 'for c in "$@"; do command -v "$c"; done', 'probe', *STUBBED, *GUARDED],
            env=self.env, capture_output=True, text=True).stdout.split()
        self.assertEqual(resolved, [str(self.stubs / c) for c in STUBBED + GUARDED],
                         'a command would reach the real system')

    def assert_stayed_inside(self):
        """No rm, cp, mkdir or mv was given a path outside the test's folder."""
        outside = [line for line in self.log.read_text().splitlines() if line.startswith('outside ')]
        self.assertEqual(outside, [], 'a command was refused a path outside %s' % self.root)

    def assert_cannot_replace(self, error, app, reason, place, owner=ME, other=None):
        """The stop for an installed app this user cannot replace: what it is,
        that nothing changed, and the three ways out, in that order. `reason`
        is the folder that refuses writing, or None when the app refuses it;
        `place` is where install.sh installs once the app is removed."""
        if reason is None:
            why = 'this user cannot write in it, and it belongs to %s.' % owner
        else:
            why = 'this user cannot write in %s.' % reason
        lines = [
            'NeverType is installed at %s, and this user cannot replace it: %s' % (app, why),
            'Nothing was changed: the app that was installed, running or not, is as it was.',
        ]
        if other is not None:
            lines.append('A second copy is at %s;' % other)
        lines += ['What can be done:',
                  '- Use the version that is there: this user needs only the model, and',
                  'bash scripts/fetch-model.sh gets it.']
        if owner != ME:
            lines.append('- Update it from the account it belongs to, %s.' % owner)
        lines += ['- Install a new one: someone who administers this Mac removes %s; then' % app,
                  'bash scripts/install.sh installs into %s' % place]
        said = [re.sub(r'^error: ', '', line.strip()) for line in error.splitlines()]
        at = -1
        for line in lines:
            found = [i for i, s in enumerate(said) if s.startswith(line)]
            self.assertTrue(found, 'missing %r in:\n%s' % (line, error))
            self.assertGreater(found[0], at, 'out of order: %r in:\n%s' % (line, error))
            at = found[0]
        if owner == ME:
            self.assertNotIn('Update it from the account', error)
        if other is None:
            self.assertNotIn('second copy', error)
        no_admin = 'which needs no administrator' in error
        self.assertEqual(no_admin, place != self.apps, error)

    def make_fail(self, command, pattern, action='fail'):
        """The guarded command fails, or sends `action` as a signal to its
        process group, when its first argument that is not an option matches
        the glob `pattern`."""
        self.assertIn(command, GUARDED)
        (self.state / ('%s.rule' % command)).write_text('%s\n%s\n' % (pattern, action))

    def run_script(self, name, *args):
        self.check_stubs()
        result = subprocess.run([BASH, str(self.repo / 'scripts' / name), *args], env=self.env,
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        self.assert_stayed_inside()
        return result.returncode, re.sub(r'\x1b\[[0-9;]*m', '', result.stdout)

    def stub_calls(self, command):
        return [line for line in self.log.read_text().splitlines() if line.split(' ')[0] == command]

    def leftovers(self, folder):
        return sorted(p.name for p in folder.iterdir()) if folder.exists() else []


class FetchModelTests(ScriptCase):
    """scripts/fetch-model.sh: the installed model, models/, Hugging Face and,
    when Hugging Face is out of reach, OpenAI's original converted on this Mac.

    For the last one the copy gets, besides the swaps above, the original's
    address and sha256 pointed at a small checkpoint this test writes, the
    openai/whisper assets pointed at a local repository, a vendor/ whose
    libggml-base.a is the stand-in library of test-convert-checkpoint.py,
    compiled here, and the model's sha256 swapped for what that library makes
    of the checkpoint. `df` is a stub too, so the free space is the test's."""

    PINNED_ORIGINAL_SHA256 = 'aff26ae408abcba5fbf8813c21e62b0941638c5f6eebfb145be0c9839262a19a'
    PINNED_ORIGINAL_URL = ('https://openaipublic.azureedge.net/main/whisper/models/'
                           + PINNED_ORIGINAL_SHA256 + '/large-v3-turbo.pt')
    PINNED_ASSETS_URL = 'https://github.com/openai/whisper.git'
    PINNED_ASSETS_COMMIT = '5f86d1d86363843179951550570367b37c5d6f78'
    ORIGINAL_ROUTE = '/openai/large-v3-turbo.pt'
    _fixtures = None

    @classmethod
    def fixtures(cls):
        if cls._fixtures is None:
            import importlib.util
            spec = importlib.util.spec_from_file_location(
                'converter_fixtures', str(SCRIPTS / 'test-convert-checkpoint.py'))
            module = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(module)
            cls._fixtures = module
        return cls._fixtures

    # --- the way to OpenAI's original ----------------------------------------

    def prepare_original(self, vendor=True):
        """Everything the fourth source needs, served or written locally."""
        fixtures = self.fixtures()
        self.original_pt = fixtures.write_checkpoint(self.root / 'original.pt')
        self.original = self.original_pt.read_bytes()
        self.original_sha = hashlib.sha256(self.original).hexdigest()
        self.built = fixtures.expected_model('q5_0')
        self.built_sha = hashlib.sha256(self.built).hexdigest()
        self.server.routes[self.ORIGINAL_ROUTE] = ('body', 200, self.original, 'application/octet-stream')
        if vendor:
            lib = self.repo / 'vendor/whisper/lib'
            archive = fixtures.build_static_library(lib)
            for leftover in ('fake-ggml.c', 'fake-ggml.o'):
                (lib / leftover).unlink()
            digest = hashlib.sha256(archive.read_bytes()).hexdigest()
            (self.repo / 'vendor/whisper/MANIFEST').write_text(
                '%s  ./libggml-base.a\n%s  ./libwhisper.a\n' % (digest, '0' * 64))
        self.df_available(10 * 1024 * 1024)
        # One volume, unless STUB_STATE/df-other names a folder (first line)
        # and its free space (second): a path that leads into it, through a
        # link too, as the real df follows one, is on a volume of its own.
        write_executable(self.stubs / 'df', '''
printf "%s\\n" "df $*" >> "$STUB_LOG"
echo "Filesystem 1024-blocks Used Available Capacity Mounted on"
for last; do :; done
where="$(cd "$last" 2>/dev/null && pwd -P)"
if [ -f "$STUB_STATE/df-other" ]; then
  { IFS= read -r other; IFS= read -r other_kb; } < "$STUB_STATE/df-other"
  case "$where/" in
    "$other"/*) echo "/dev/disk8 999999999 1 $other_kb 1% /Volumes/Other"; exit 0 ;;
  esac
fi
echo "/dev/disk9 999999999 1 $(cat "$STUB_STATE/df-available") 1% /"''')
        origin = self.root / 'openai-whisper'
        self.assets_origin = origin
        if origin.exists():
            return
        fixtures.write_assets(origin / 'whisper/assets')
        identity = dict(self.env, GIT_AUTHOR_NAME='Test', GIT_AUTHOR_EMAIL='test@example.invalid',
                        GIT_COMMITTER_NAME='Test', GIT_COMMITTER_EMAIL='test@example.invalid')
        for args in (['init', '-q'], ['add', '.'], ['commit', '-qm', 'assets']):
            subprocess.run(['git', '-C', str(origin)] + args, env=identity, check=True,
                           capture_output=True)
        self.assets_commit = subprocess.run(['git', '-C', str(origin), 'rev-parse', 'HEAD'],
                                            env=identity, check=True, capture_output=True,
                                            text=True).stdout.strip()

    def df_available(self, kilobytes):
        (self.state / 'df-available').write_text('%d\n' % kilobytes)

    def copy_blocked(self, url, model_sha=None, original_url=None, assets_url=None):
        target = self.copy('fetch-model.sh')
        self.assertEqual(swap(target, PINNED_MODEL_URL, url), 1)
        self.assertEqual(swap(target, PINNED_MODEL_SHA256, model_sha or self.built_sha), 1)
        self.assertEqual(swap(target, self.PINNED_ORIGINAL_URL,
                              original_url or self.server.base + self.ORIGINAL_ROUTE), 1)
        self.assertEqual(swap(target, self.PINNED_ORIGINAL_SHA256, self.original_sha), 1)
        library = self.copy('model-artifacts.sh')
        self.assertEqual(swap(library, self.PINNED_ASSETS_URL, assets_url or str(self.assets_origin)), 1)
        self.assertEqual(swap(library, self.PINNED_ASSETS_COMMIT, self.assets_commit), 1)
        self.copy('convert-checkpoint.py')
        return target

    def run_blocked(self):
        resolved = subprocess.run([BASH, '-c', 'command -v df'], env=self.env,
                                  capture_output=True, text=True).stdout.strip()
        self.assertEqual(resolved, str(self.stubs / 'df'), 'the free space would be the real one')
        return self.run_script('fetch-model.sh')

    def original_hits(self):
        return [hit for hit in self.server.hits if hit == self.ORIGINAL_ROUTE]

    def assert_failed_cleanly(self, code, out, previous, kept_original=False, run_again=False):
        """Every failure: the installed model stays, no temporary is left, and
        the message ends with the way out that is left. A connection that
        dropped after the model started is no blocked network, so there the
        message says to run again first, and only then, if it drops the same
        way again, as a size limit on a proxy does, brings in the other Mac."""
        self.assertNotEqual(code, 0, out)
        if previous is None:
            self.assertFalse(self.dest.exists(), out)
            self.assertEqual(self.leftovers(self.model_dir), [], 'a temporary stayed')
        else:
            self.assertEqual(self.dest.read_bytes(), previous)
            self.assertEqual(self.leftovers(self.model_dir), [MODEL_NAME], 'a temporary stayed')
        self.assertEqual(self.leftovers(self.tmpdir), [], 'a temporary stayed in TMPDIR')
        cache = set(self.leftovers(self.repo / '.cache')) - {'whisper-repo'}
        self.assertEqual(cache, {'large-v3-turbo.pt'} if kept_original else set(), out)
        tail = last_error(out).rstrip()
        self.assertNotIn('setup-bench', tail)
        if run_again:
            self.assertNotIn('The way out that is left', tail)
            again = tail.find('Run bash scripts/fetch-model.sh again')
            same_way = tail.find('If it drops the same way again')
            other_mac = tail.find('another Mac')
            self.assertTrue(0 <= again < same_way < other_mac, tail)
            self.assertIn('models/', tail[other_mac:])
            self.assertTrue(tail.endswith('only the .bin is needed'), tail)
            return
        self.assertIn('another Mac', tail)
        self.assertIn('models/', tail)
        self.assertTrue(tail.endswith('only the .bin is needed'), tail)

    def assert_built_and_clean(self, code, out):
        self.assertEqual(code, 0, out)
        self.assertEqual(hashlib.sha256(self.dest.read_bytes()).hexdigest(), self.built_sha)
        self.assertEqual(self.leftovers(self.model_dir), [MODEL_NAME], 'a temporary stayed')
        self.assertEqual(self.leftovers(self.tmpdir), [], 'a temporary stayed in TMPDIR')
        self.assertEqual(self.leftovers(self.repo / '.cache'), ['whisper-repo'],
                         'the downloaded original or a temporary stayed')

    def tls_url(self):
        """An HTTPS address with a certificate this Mac does not trust."""
        import ssl
        key, cert = self.root / 'tls.key', self.root / 'tls.pem'
        subprocess.run(['/usr/bin/openssl', 'req', '-x509', '-newkey', 'rsa:2048', '-nodes',
                        '-keyout', str(key), '-out', str(cert), '-subj', '/CN=127.0.0.1',
                        '-days', '1'], check=True, capture_output=True)
        httpd = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Handler)
        httpd.daemon_threads = True
        httpd.handle_error = lambda request, address: None
        httpd.routes = {'/model': ('body', 200, FIXTURE, 'application/octet-stream')}
        httpd.hits = []
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.load_cert_chain(str(cert), str(key))
        httpd.socket = context.wrap_socket(httpd.socket, server_side=True)
        thread = threading.Thread(target=httpd.serve_forever, daemon=True)
        thread.start()
        self.addCleanup(httpd.server_close)
        self.addCleanup(httpd.shutdown)
        return 'https://127.0.0.1:%d/model' % httpd.server_address[1]

    # --- the first three sources, as before ----------------------------------

    def test_installed_model_with_the_pinned_sha256_is_kept_without_network(self):
        self.copy_fetch_model(self.server.base + '/model')
        self.dest.parent.mkdir(parents=True)
        self.dest.write_bytes(FIXTURE)
        code, out = self.run_script('fetch-model.sh')
        self.assertEqual(code, 0, out)
        self.assertIn('already installed', out)
        self.assertEqual(self.server.hits, [])
        self.assertEqual(self.dest.read_bytes(), FIXTURE)

    def test_models_copy_with_the_pinned_sha256_is_promoted_without_network_or_receipt(self):
        self.copy_fetch_model(refused_url())
        source = self.repo / 'models' / MODEL_NAME
        source.parent.mkdir()
        source.write_bytes(FIXTURE)
        self.dest.parent.mkdir(parents=True)
        self.dest.write_bytes(b'previous installation')
        Path(str(self.dest) + '.sha256').write_text('0' * 64 + '\n')
        code, out = self.run_script('fetch-model.sh')
        self.assertEqual(code, 0, out)
        self.assertEqual(self.dest.read_bytes(), FIXTURE)
        self.assertEqual(self.leftovers(self.model_dir), [MODEL_NAME], 'the old receipt or a temporary stayed')
        self.assertEqual(source.read_bytes(), FIXTURE)
        self.assertEqual(self.leftovers(source.parent), [MODEL_NAME], 'a receipt was written in models/')

    def test_models_copy_with_other_bytes_is_left_in_place_and_the_download_runs(self):
        self.copy_fetch_model(self.server.base + '/model')
        self.server.routes['/model'] = ('body', 200, FIXTURE, 'application/octet-stream')
        source = self.repo / 'models' / MODEL_NAME
        source.parent.mkdir()
        source.write_bytes(LOOKALIKE)
        code, out = self.run_script('fetch-model.sh')
        self.assertEqual(code, 0, out)
        self.assertIn('models/%s does not match' % MODEL_NAME, out)
        self.assertEqual(source.read_bytes(), LOOKALIKE)
        self.assertEqual(self.dest.read_bytes(), FIXTURE)
        self.assertEqual(self.server.hits, ['/model'])
        self.assertEqual(self.leftovers(self.model_dir), [MODEL_NAME])

    def test_download_follows_the_redirect_and_a_second_run_needs_no_network(self):
        self.copy_fetch_model(self.server.base + '/resolve')
        self.server.routes['/resolve'] = ('redirect', self.server.base + '/cdn/model')
        self.server.routes['/cdn/model'] = ('body', 200, FIXTURE, 'application/octet-stream')
        code, out = self.run_script('fetch-model.sh')
        self.assertEqual(code, 0, out)
        self.assertEqual(self.dest.read_bytes(), FIXTURE)
        self.assertEqual(self.server.hits, ['/resolve', '/cdn/model'])
        self.assertEqual(self.leftovers(self.model_dir), [MODEL_NAME])
        code, out = self.run_script('fetch-model.sh')
        self.assertEqual(code, 0, out)
        self.assertIn('already installed', out)
        self.assertEqual(self.server.hits, ['/resolve', '/cdn/model'])

    def test_every_hugging_face_failure_names_what_happened_and_keeps_the_installed_model(self):
        """Without vendor/, as in a copy that never compiled: every answer
        that sends to the original stops at the cheap check, and the cut one
        stops before it."""
        cases = {
            # name: (route or None for a refused connection, words in the output)
            'refused': (None, 'Failed to connect'),
            'forbidden': (('body', 403, b'Forbidden\n', 'text/plain'), 'returned error: 403'),
            'html with 200': (('body', 200, HTML_PAGE, 'text/html'), '%d bytes' % len(HTML_PAGE)),
            'wrong bytes': (('body', 200, LOOKALIKE, 'application/octet-stream'),
                            '%d bytes' % len(LOOKALIKE)),
            'cut': (('cut', FIXTURE), 'transfer closed'),
        }
        for name, (route, reason) in cases.items():
            for previous in (b'previous installation', None):
                with self.subTest(name=name, previous=previous is not None):
                    if self.dest.exists():
                        self.dest.unlink()
                    if previous is not None:
                        self.dest.parent.mkdir(parents=True, exist_ok=True)
                        self.dest.write_bytes(previous)
                    url = refused_url() if route is None else self.server.base + '/model'
                    self.server.routes.clear()
                    if route is not None:
                        self.server.routes['/model'] = route
                    self.copy_fetch_model(url)
                    code, out = self.run_script('fetch-model.sh')
                    self.assert_failed_cleanly(code, out, previous, run_again=name == 'cut')
                    self.assertIn(reason, out)
                    if name == 'cut':
                        self.assertIn('does not block Hugging Face', out)
                        self.assertNotIn('vendor/', out)
                    else:
                        self.assertIn('bash scripts/install.sh', last_error(out))
                        self.assertIn('vendor/', last_error(out))

    # --- the fourth source: OpenAI's original --------------------------------

    def test_hugging_face_out_of_reach_builds_the_model_from_the_original(self):
        self.prepare_original()
        cases = {
            # name: (address, route, the reason in the one line)
            'refused': (refused_url(), None, 'Failed to connect'),
            'forbidden': (self.server.base + '/model', ('body', 403, b'Forbidden\n', 'text/plain'),
                          'returned error: 403'),
            'certificate': (self.tls_url(), None, 'certificate'),
            'html with 200': (self.server.base + '/model', ('body', 200, HTML_PAGE, 'text/html'),
                              '%d bytes' % len(HTML_PAGE)),
            'wrong bytes': (self.server.base + '/model',
                            ('body', 200, LOOKALIKE, 'application/octet-stream'),
                            '%d bytes' % len(LOOKALIKE)),
        }
        for name, (url, route, reason) in cases.items():
            with self.subTest(name=name):
                if self.dest.exists():
                    self.dest.unlink()
                self.server.routes.pop('/model', None)
                if route is not None:
                    self.server.routes['/model'] = route
                self.server.hits.clear()
                self.copy_blocked(url)
                code, out = self.run_blocked()
                self.assert_built_and_clean(code, out)
                line = [l for l in out.splitlines() if 'Hugging Face' in l]
                self.assertEqual(len(line), 1, out)
                self.assertIn(reason, line[0])
                self.assertIn("OpenAI's original", line[0])
                self.assertIn('1.6 GB', line[0])
                self.assertEqual(self.original_hits(), [self.ORIGINAL_ROUTE])

    def test_a_download_cut_halfway_stops_without_the_original(self):
        self.prepare_original()
        self.server.routes['/model'] = ('cut', FIXTURE)
        self.dest.parent.mkdir(parents=True)
        self.dest.write_bytes(b'previous installation')
        self.copy_blocked(self.server.base + '/model')
        code, out = self.run_blocked()
        self.assert_failed_cleanly(code, out, b'previous installation', run_again=True)
        self.assertEqual(self.original_hits(), [], 'the 1.6 GB original came down')
        self.assertIn('transfer closed', out)
        self.assertIn('does not block Hugging Face', out)
        self.assertIn('run bash scripts/fetch-model.sh again', out)
        self.assertNotIn('1.6 GB', out)

    def test_every_cheap_failure_comes_before_the_large_download(self):
        def no_vendor():
            shutil.rmtree(self.repo / 'vendor')

        def other_library():
            (self.repo / 'vendor/whisper/lib/libggml-base.a').write_bytes(b'!<arch>\nother\n')

        def no_manifest_line():
            (self.repo / 'vendor/whisper/MANIFEST').write_text('%s  ./libwhisper.a\n' % ('0' * 64))

        def little_space():
            # 2 GB free, where the original and the model take 2.04 GB.
            self.df_available(2 * 1024 * 1024)

        def unwritable_cache(original_on_this_mac):
            # As one left by a run under sudo. With the original already in
            # ~/.cache/whisper/ the folder still has to take the two assets.
            def prepare():
                cache = self.repo / '.cache'
                cache.mkdir()
                cache.chmod(0o555)
                self.addCleanup(cache.chmod, 0o755)
                self.assertFalse(os.access(cache, os.W_OK), 'the folder still accepts writing')
                if original_on_this_mac:
                    user_cache = self.home / '.cache/whisper/large-v3-turbo.pt'
                    user_cache.parent.mkdir(parents=True, exist_ok=True)
                    user_cache.write_bytes(self.original)
            return prepare

        cases = {
            'a .cache/ this user cannot write': (unwritable_cache(False), None, 'Nothing was downloaded'),
            'a .cache/ this user cannot write, with the original on this Mac': (
                unwritable_cache(True), None, 'Nothing was downloaded'),
            'no vendor/': (no_vendor, None, 'bash scripts/install.sh'),
            'a library the manifest does not list': (other_library, None, 'MANIFEST'),
            'a manifest without the library': (no_manifest_line, None, 'MANIFEST'),
            'not enough space': (little_space, None, 'free'),
            'assets out of reach': (None, str(self.root / 'nowhere'), 'openai/whisper'),
        }
        for name, (prepare, assets_url, words) in cases.items():
            for previous in (b'previous installation', None):
                with self.subTest(name=name, previous=previous is not None):
                    self.prepare_original()
                    cache = self.repo / '.cache'
                    if cache.exists():
                        cache.chmod(0o755)
                    shutil.rmtree(cache, ignore_errors=True)
                    user_cache = self.home / '.cache/whisper/large-v3-turbo.pt'
                    if user_cache.exists():
                        user_cache.unlink()
                    if prepare is not None:
                        prepare()
                    if self.dest.exists():
                        self.dest.unlink()
                    if previous is not None:
                        self.dest.parent.mkdir(parents=True, exist_ok=True)
                        self.dest.write_bytes(previous)
                    self.server.hits.clear()
                    self.copy_blocked(refused_url(), assets_url=assets_url)
                    code, out = self.run_blocked()
                    self.assert_failed_cleanly(code, out, previous)
                    self.assertEqual(self.original_hits(), [], name)
                    tail = last_error(out)
                    self.assertIn(words, tail)
                    if name.startswith('a .cache/'):
                        self.assertIn(str(cache), tail)
                        self.assertFalse((cache / 'whisper-repo').exists(), 'the assets were fetched')

    def test_an_original_already_on_this_mac_is_used_and_left_where_it_is(self):
        self.prepare_original()
        user_cache = self.home / '.cache/whisper/large-v3-turbo.pt'
        user_cache.parent.mkdir(parents=True)
        user_cache.write_bytes(self.original)
        self.copy_blocked(refused_url())
        code, out = self.run_blocked()
        self.assert_built_and_clean(code, out)
        self.assertEqual(self.original_hits(), [])
        self.assertEqual(user_cache.read_bytes(), self.original)
        self.assertNotIn('1.6 GB', out)

    def test_an_original_on_this_mac_with_other_bytes_is_left_alone_and_downloaded(self):
        self.prepare_original()
        user_cache = self.home / '.cache/whisper/large-v3-turbo.pt'
        user_cache.parent.mkdir(parents=True)
        user_cache.write_bytes(b'someone else\'s file')
        self.copy_blocked(refused_url())
        code, out = self.run_blocked()
        self.assert_built_and_clean(code, out)
        self.assertEqual(self.original_hits(), [self.ORIGINAL_ROUTE])
        self.assertEqual(user_cache.read_bytes(), b'someone else\'s file')

    def test_a_good_original_outlives_a_later_failure_and_serves_the_next_run(self):
        self.prepare_original()
        self.dest.parent.mkdir(parents=True)
        self.dest.write_bytes(b'previous installation')
        # The pin names other bytes: the model built is refused after the
        # original came down and checked out.
        self.copy_blocked(refused_url(), model_sha='1' * 64)
        code, out = self.run_blocked()
        self.assert_failed_cleanly(code, out, b'previous installation', kept_original=True)
        self.assertIn('pinned sha256', last_error(out))
        self.assertEqual(self.original_hits(), [self.ORIGINAL_ROUTE])
        self.copy_blocked(refused_url())
        code, out = self.run_blocked()
        self.assert_built_and_clean(code, out)
        self.assertEqual(self.original_hits(), [self.ORIGINAL_ROUTE], 'downloaded twice')

    def test_an_original_that_does_not_check_out_goes(self):
        self.prepare_original()
        cases = {
            # name: (left from an earlier run, what the address serves, words)
            'downloaded': (False, ('body', 200, self.original[:-1] + b'!', 'application/octet-stream'),
                           'not the checkpoint'),
            'left from before': (True, ('body', 200, self.original, 'application/octet-stream'), None),
            'left from before, and the download fails': (
                True, ('body', 403, b'Forbidden\n', 'text/plain'), 'returned error: 403'),
        }
        for name, (stale, route, words) in cases.items():
            with self.subTest(name=name):
                if self.dest.exists():
                    self.dest.unlink()
                shutil.rmtree(self.repo / '.cache', ignore_errors=True)
                self.server.hits.clear()
                if stale:
                    left = self.repo / '.cache/large-v3-turbo.pt'
                    left.parent.mkdir(parents=True)
                    left.write_bytes(self.original[:100])
                self.server.routes[self.ORIGINAL_ROUTE] = route
                self.copy_blocked(refused_url())
                code, out = self.run_blocked()
                if words is None:
                    self.assert_built_and_clean(code, out)
                else:
                    self.assert_failed_cleanly(code, out, None)
                    self.assertIn(words, last_error(out))
                self.assertEqual(self.original_hits(), [self.ORIGINAL_ROUTE])

    def test_every_late_failure_keeps_the_installed_model_and_leaves_nothing(self):
        def not_a_checkpoint():
            # Right sha256 for bytes the converter cannot read.
            self.original = b'PK\x03\x04 not a checkpoint'
            self.original_sha = hashlib.sha256(self.original).hexdigest()
            self.server.routes[self.ORIGINAL_ROUTE] = ('body', 200, self.original,
                                                       'application/octet-stream')

        cases = {
            # name: (prepare, original address, words, the original stays)
            'the original refused': (None, refused_url(), 'Failed to connect', False),
            'the original forbidden': (
                lambda: self.server.routes.update(
                    {self.ORIGINAL_ROUTE: ('body', 403, b'Forbidden\n', 'text/plain')}),
                None, 'returned error: 403', False),
            'the original cut': (
                lambda: self.server.routes.update({self.ORIGINAL_ROUTE: ('cut', self.original)}),
                None, 'transfer closed', False),
            'a conversion that fails': (not_a_checkpoint, None, 'could not build', True),
        }
        for name, (prepare, original_url, words, kept) in cases.items():
            for previous in (b'previous installation', None):
                with self.subTest(name=name, previous=previous is not None):
                    self.prepare_original()
                    shutil.rmtree(self.repo / '.cache', ignore_errors=True)
                    if prepare is not None:
                        prepare()
                    if self.dest.exists():
                        self.dest.unlink()
                    if previous is not None:
                        self.dest.parent.mkdir(parents=True, exist_ok=True)
                        self.dest.write_bytes(previous)
                    self.copy_blocked(refused_url(), original_url=original_url)
                    code, out = self.run_blocked()
                    self.assert_failed_cleanly(code, out, previous, kept_original=kept)
                    self.assertIn(words, last_error(out))


class InstallTests(ScriptCase):
    """scripts/install.sh: nothing is quit or replaced until the model is in place."""

    def setUp(self):
        super().setUp()
        self.copy_with_applications('install.sh')
        self.stub_build_app()
        installed = self.apps / 'NeverType.app/Contents'
        installed.mkdir(parents=True)
        (installed / 'marker').write_text('old\n')
        (self.state / 'running').write_text('')

    def installed_marker(self):
        return (self.apps / 'NeverType.app/Contents/marker').read_text()

    def test_a_model_the_app_accepts_stays_without_network_or_sha256(self):
        self.copy_fetch_model(refused_url())
        sparse_model(self.dest)
        code, out = self.run_script('install.sh')
        self.assertEqual(code, 0, out)
        self.assertEqual(self.dest.stat().st_size, ACCEPTED_BYTES)
        self.assertEqual(self.dest.read_bytes()[:4], b'lmgg')
        self.assertEqual(self.installed_marker(), 'new\n')
        self.assertEqual(len(self.stub_calls('open')), 1)

    def test_missing_wrong_magic_or_short_model_is_fetched_before_the_swap(self):
        cases = {
            'missing': None,
            'wrong magic': lambda: sparse_model(self.dest, magic=b'<htm'),
            'below the floor': lambda: sparse_model(self.dest, size=399 * 1048576),
        }
        for name, prepare in cases.items():
            with self.subTest(name=name):
                if self.dest.exists():
                    self.dest.unlink()
                if prepare is not None:
                    prepare()
                self.server.hits.clear()
                self.server.routes['/model'] = ('body', 200, FIXTURE, 'application/octet-stream')
                self.copy_fetch_model(self.server.base + '/model')
                (self.state / 'running').write_text('')
                code, out = self.run_script('install.sh')
                self.assertEqual(code, 0, out)
                self.assertEqual(self.server.hits, ['/model'])
                self.assertEqual(self.dest.read_bytes(), FIXTURE)
                self.assertEqual(self.installed_marker(), 'new\n')

    def test_a_model_that_does_not_come_stops_before_quitting_or_replacing_the_app(self):
        self.copy_fetch_model(self.server.base + '/model')
        self.server.routes['/model'] = ('body', 403, b'Forbidden\n', 'text/plain')
        code, out = self.run_script('install.sh')
        self.assertNotEqual(code, 0, out)
        self.assertEqual(self.stub_calls('pkill'), [], 'the running app was quit')
        self.assertEqual(self.stub_calls('open'), [])
        self.assertTrue((self.state / 'running').exists())
        self.assertEqual(self.installed_marker(), 'old\n')
        self.assertIn('nothing was replaced', out)
        self.assertIn('bash scripts/install.sh', last_error(out))


class PinnedCmakeTests(ScriptCase):
    """scripts/pinned-cmake.sh: the cmake on the PATH, or the pinned package."""

    def setUp(self):
        super().setUp()
        self.cache = self.repo / '.cache'
        self.cache.mkdir()
        self.work = self.root / 'work'
        self.work.mkdir()
        self.archive_path = self.cache / 'cmake-4.5.2-macos-universal.tar.gz'

    def copy_library(self, url):
        target = self.copy('pinned-cmake.sh')
        self.assertEqual(swap(target, PINNED_CMAKE_URL, url), 1)
        self.assertEqual(swap(target, PINNED_CMAKE_SHA256, CMAKE_ARCHIVE_SHA256), 1)

    def resolve(self):
        code = ('source "$1"; if locate_cmake "$2" "$3"; then echo "path=$CMAKE_BIN"; '
                '"$CMAKE_BIN" --version; else echo "reason=$CMAKE_ERROR"; exit 1; fi')
        result = subprocess.run([BASH, '-euo', 'pipefail', '-c', code, 'test',
                                 str(self.repo / 'scripts/pinned-cmake.sh'), str(self.cache), str(self.work)],
                                env=self.env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        return result.returncode, result.stdout

    def test_a_cmake_on_the_path_is_used_as_it_is(self):
        self.copy_library(refused_url())
        write_executable(self.stubs / 'cmake', 'echo "person cmake $*"')
        code, out = self.resolve()
        self.assertEqual(code, 0, out)
        self.assertIn('path=%s' % (self.stubs / 'cmake'), out)
        self.assertEqual(self.leftovers(self.cache), [])
        self.assertEqual(self.leftovers(self.work), [])

    def test_without_cmake_the_pinned_package_is_downloaded_checked_and_kept(self):
        self.copy_library(self.server.base + '/cmake.tar.gz')
        self.server.routes['/cmake.tar.gz'] = ('body', 200, CMAKE_ARCHIVE, 'application/gzip')
        code, out = self.resolve()
        self.assertEqual(code, 0, out)
        self.assertIn('fake cmake --version', out)
        self.assertIn('path=%s/' % self.work, out)
        self.assertEqual(self.archive_path.read_bytes(), CMAKE_ARCHIVE)
        self.assertEqual(self.leftovers(self.cache), [self.archive_path.name])
        self.assertEqual(self.server.hits, ['/cmake.tar.gz'])

    def test_a_cached_package_that_checks_out_needs_no_network(self):
        self.copy_library(refused_url())
        self.archive_path.write_bytes(CMAKE_ARCHIVE)
        code, out = self.resolve()
        self.assertEqual(code, 0, out)
        self.assertIn('fake cmake --version', out)

    def test_a_cached_package_that_does_not_check_out_is_deleted_and_downloaded_again(self):
        self.copy_library(self.server.base + '/cmake.tar.gz')
        self.server.routes['/cmake.tar.gz'] = ('body', 200, CMAKE_ARCHIVE, 'application/gzip')
        self.archive_path.write_bytes(CMAKE_ARCHIVE[:-10])
        code, out = self.resolve()
        self.assertEqual(code, 0, out)
        self.assertEqual(self.archive_path.read_bytes(), CMAKE_ARCHIVE)
        self.assertEqual(self.server.hits, ['/cmake.tar.gz'])

    def test_a_failed_download_leaves_nothing_in_the_cache(self):
        cases = {
            'refused': (None, 'could not download cmake: Failed to connect'),
            'forbidden': (('body', 403, b'Forbidden\n', 'text/plain'), 'returned error: 403'),
            'html with 200': (('body', 200, HTML_PAGE, 'text/html'),
                              'not the pinned package: %d bytes' % len(HTML_PAGE)),
            'cut': (('cut', CMAKE_ARCHIVE), 'could not download cmake: transfer closed'),
        }
        for name, (route, reason) in cases.items():
            with self.subTest(name=name):
                self.server.routes.clear()
                if route is not None:
                    self.server.routes['/cmake.tar.gz'] = route
                self.copy_library(refused_url() if route is None else self.server.base + '/cmake.tar.gz')
                code, out = self.resolve()
                self.assertNotEqual(code, 0, out)
                self.assertNotIn('fake cmake', out)
                self.assertIn('reason=', out)
                self.assertIn(reason, out[out.index('reason='):])
                self.assertEqual(self.leftovers(self.cache), [])

    def test_a_package_without_the_program_is_refused(self):
        empty = cmake_archive(with_program=False)
        target = self.copy('pinned-cmake.sh')
        swap(target, PINNED_CMAKE_URL, self.server.base + '/cmake.tar.gz')
        swap(target, PINNED_CMAKE_SHA256, hashlib.sha256(empty).hexdigest())
        self.server.routes['/cmake.tar.gz'] = ('body', 200, empty, 'application/gzip')
        code, out = self.resolve()
        self.assertNotEqual(code, 0, out)
        self.assertIn('CMake.app/Contents/bin/cmake', out)


class BuildAppCmakeTests(ScriptCase):
    """scripts/build-app.sh up to the whisper.cpp source, with the keychain stubbed."""

    def setUp(self):
        super().setUp()
        self.copy('build-app.sh')
        write_executable(self.stubs / 'swift', 'echo "Apple Swift version 6.1.2 (swift-6.1.2-RELEASE)"')
        keychain = self.home / 'Library/Keychains/nevertype-signing.keychain-db'
        keychain.parent.mkdir(parents=True)
        keychain.write_text('')
        keychain.chmod(0o600)
        # Not a git checkout: the commit check refuses it before any clone,
        # so nothing here reaches GitHub.
        (self.repo / '.cache/whisper-src').mkdir(parents=True)

    def library(self, url):
        target = self.copy('pinned-cmake.sh')
        swap(target, PINNED_CMAKE_URL, url)
        swap(target, PINNED_CMAKE_SHA256, CMAKE_ARCHIVE_SHA256)

    def assert_locked_and_clean(self, out):
        security = self.stub_calls('security')
        self.assertTrue(security, out)
        self.assertTrue(security[-1].startswith('security lock-keychain'), security)
        self.assertEqual(self.leftovers(self.tmpdir), [], 'the extracted cmake stayed behind')

    def test_a_failed_cmake_download_locks_the_keychain_and_says_what_to_do(self):
        self.server.routes['/cmake.tar.gz'] = ('body', 403, b'Forbidden\n', 'text/plain')
        self.library(self.server.base + '/cmake.tar.gz')
        code, out = self.run_script('build-app.sh')
        self.assertNotEqual(code, 0, out)
        tail = last_error(out)
        self.assertIn('403', tail)
        # install.sh may be the one that called it, so the way out is the
        # command the person ran, not build-app.sh by name.
        self.assertIn('Run the same command again', tail)
        self.assertNotIn('bash scripts/build-app.sh', tail)
        self.assertIn('install cmake yourself', tail)
        self.assertNotIn('brew install', out)
        self.assert_locked_and_clean(out)
        self.assertEqual(self.leftovers(self.repo / '.cache'), ['whisper-src'])

    def test_the_extracted_cmake_is_gone_after_a_later_error(self):
        self.server.routes['/cmake.tar.gz'] = ('body', 200, CMAKE_ARCHIVE, 'application/gzip')
        self.library(self.server.base + '/cmake.tar.gz')
        code, out = self.run_script('build-app.sh')
        self.assertNotEqual(code, 0, out)
        self.assertIn('is not the expected commit', out)
        self.assertEqual(self.server.hits, ['/cmake.tar.gz'])
        # Extracted where assert_locked_and_clean looks, or that check proves nothing.
        self.assertIn('cmake at %s/' % self.tmpdir, out)
        self.assert_locked_and_clean(out)


class VerifyInstallTests(ScriptCase):
    """scripts/verify-install.sh: a bad model sends to fetch-model.sh alone."""

    def setUp(self):
        super().setUp()
        self.copy_with_applications('verify-install.sh')
        write_executable(self.repo / 'scripts/install.sh', 'exit 0')
        resources = self.apps / 'NeverType.app/Contents/Resources'
        resources.mkdir(parents=True)
        (resources / 'ggml-silero-v6.2.0.bin').write_bytes(b'lmgg' + b'\0' * 900 * 1024)
        (self.state / 'running').write_text('')

    def model_section(self, out):
        return out[out.index('==> Model'):out.index('==> Permissions')]

    def test_a_bad_model_sends_to_fetch_model_alone(self):
        cases = {
            'missing': None,
            'wrong magic': lambda: sparse_model(self.dest, magic=b'<htm'),
            'truncated': lambda: sparse_model(self.dest, size=100 * 1024),
        }
        for name, prepare in cases.items():
            with self.subTest(name=name):
                if self.dest.exists():
                    self.dest.unlink()
                if prepare is not None:
                    prepare()
                code, out = self.run_script('verify-install.sh')
                self.assertNotEqual(code, 0, out)
                section = self.model_section(out)
                self.assertIn('Run: bash scripts/fetch-model.sh', section)
                self.assertNotIn('setup-bench', section)
                self.assertNotIn('rm ', section)

    def test_a_good_model_passes(self):
        sparse_model(self.dest)
        code, out = self.run_script('verify-install.sh')
        self.assertEqual(code, 0, out)
        self.assertIn('valid (450 MB)', self.model_section(out))


class CopyGuardTests(ScriptCase):
    """A script that would get past the stubs is refused before it is copied.

    Every case is only copied, never run: the stubs on the PATH do not stop a
    full-path call or a PATH the script sets for itself.
    """

    def write_source(self, body):
        source = self.root / 'source'
        source.mkdir(exist_ok=True)
        (source / 'edited.sh').write_text('#!/bin/bash\nset -euo pipefail\n' + body + '\n')
        return source

    def assert_refused(self, cases):
        for name, line in cases.items():
            with self.subTest(shape=name):
                source = self.write_source(line)
                with self.assertRaises(AssertionError) as caught:
                    self.copy('edited.sh', source=source)
                self.assertIn(line.splitlines()[0], str(caught.exception))
                self.assertFalse((self.repo / 'scripts/edited.sh').exists())

    def test_a_stubbed_command_by_its_full_path_is_refused_wherever_it_sits(self):
        self.assert_refused({
            'pkill': '/usr/bin/pkill -x NeverType || true',
            'pgrep in a substitution': 'pid="$(/usr/bin/pgrep -x NeverType)"',
            'open after ||': 'true || /usr/bin/open -a NeverType',
            'quoted': '"/usr/bin/security" lock-keychain',
            'after then': 'if true; then /usr/sbin/ioreg -l; fi',
            'defaults': '/usr/bin/defaults read com.nevertype.app',
            'mktemp': 'tmp="$(/usr/bin/mktemp -d)"',
            'codesign': '/usr/bin/codesign --verify x.app',
            'rm': 'rm_target=x; /bin/rm -rf "$rm_target"',
            'mv after &&': 'true && /bin/mv a b',
            # install.sh asks pgrep, then quits with pkill and waits: the same
            # steps written with pkill's own exit status, by full path.
            'if': 'if /usr/bin/pkill -x NeverType; then sleep 1; fi',
            'if !': 'if ! /usr/bin/pkill -x NeverType; then echo "nothing to quit"; fi',
            'elif': 'if false; then :; elif /usr/bin/pkill -x NeverType; then :; fi',
            'while': 'while /usr/bin/pgrep -x NeverType >/dev/null; do /bin/sleep 0.2; done',
            'until': 'until ! /usr/bin/pgrep -x NeverType >/dev/null; do /bin/sleep 0.2; done',
            'group': 'pgrep -x NeverType >/dev/null && { /usr/bin/pkill -x NeverType; sleep 1; }',
            'case': 'case "$1" in quit) /usr/bin/pkill -x NeverType ;; esac',
            'environment prefix': 'LC_ALL=C /usr/bin/pkill -x NeverType',
            'in a variable': 'quit=/usr/bin/pkill; "$quit" -x NeverType',
            'after a codesign argument': 'security import id.p12 -T /usr/bin/codesign; /usr/bin/open x.app',
            'codesign with -T after it': '/usr/bin/codesign -T x',
        })

    def test_a_script_that_changes_or_leaves_the_path_is_refused(self):
        # The system PATH is what these scripts are meant to run under, and a
        # script that sets it for itself finds the real pkill, open and security.
        self.assert_refused({
            'assignment': 'PATH=/usr/bin:/bin:/usr/sbin:/sbin\npkill -x NeverType || true',
            'export': 'export PATH="/usr/bin:/bin:/usr/sbin:/sbin"\npkill -x NeverType || true',
            'append': 'PATH+=:/usr/bin',
            'local': 'local PATH=/usr/bin',
            'prefix of one command': 'PATH=/usr/bin pkill -x NeverType',
            'env with a PATH': 'env PATH=/usr/bin pkill -x NeverType',
            'command -p': 'command -p pkill -x NeverType',
            'command -p after -v': 'command -v -p pkill',
            'env -i': 'env -i /bin/bash -c "pkill -x NeverType"',
            'env -i with another option': 'env -u LANG -i pkill -x NeverType',
            'bash -l': 'bash -l -c "pkill -x NeverType"',
            'bash -lc': '/bin/bash -lc "pkill -x NeverType"',
            'bash --login': 'bash --login -c "pkill -x NeverType"',
            'zsh -l': 'zsh -l -c "pkill -x NeverType"',
        })

    def test_what_reaches_the_app_with_no_stub_is_refused(self):
        self.assert_refused({
            'killall': 'killall NeverType',
            'launchctl': 'launchctl kickstart gui/501/com.nevertype.app',
            'osascript': 'osascript -e "quit app NeverType"',
        })

    def test_a_comment_the_codesign_argument_openssl_and_the_bare_name_are_copied(self):
        source = self.write_source(
            '# pkill -x NeverType would quit the app; killall too\n'
            '# /usr/bin/pkill, PATH=/usr/bin, command -p, env -i, bash -l, launchctl\n'
            '  # osascript would ask the app to quit\n'
            'security import id.p12 -k k -T /usr/bin/codesign\n'
            '/usr/bin/openssl version\n'
            'echo "put cmake on the PATH" >&2\n'
            'SYSTEM_PATH=/usr/bin\n'
            'dir="$HOME/open"\n'
            'pkill -x NeverType || true')
        self.copy('edited.sh', source=source)
        self.assertTrue((self.repo / 'scripts/edited.sh').exists())

    def test_every_shell_script_in_scripts_is_copied(self):
        names = sorted(p.name for p in SCRIPTS.glob('*.sh'))
        self.assertTrue(names)
        for name in names:
            with self.subTest(script=name):
                self.copy(name)

    def test_the_pgrep_stub_answers_a_pid_no_process_can_have(self):
        # macOS hands out PIDs up to 99999: a `kill "$pid"` written in good
        # faith on what the stub answers must find no process.
        (self.state / 'running').write_text('')
        result = subprocess.run([str(self.stubs / 'pgrep'), '-x', 'NeverType'], env=self.env,
                                capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        pid = int(result.stdout.strip())
        self.assertGreater(pid, 99999)
        with self.assertRaises(ProcessLookupError):
            os.kill(pid, 0)


class PathGuardTests(ScriptCase):
    """rm, cp, mkdir and mv refuse a path outside the test's folder, and the
    test that ran the script fails naming it."""

    def setUp(self):
        super().setUp()
        # A folder outside the test's own, standing in for the person's real
        # ~/Applications that a script reached by some other way than HOME.
        outside = tempfile.TemporaryDirectory()
        self.addCleanup(outside.cleanup)
        self.outside = Path(outside.name).resolve()
        (self.outside / 'NeverType.app').mkdir()

    def test_a_path_outside_the_test_folder_is_refused_and_named(self):
        cases = {
            'rm': 'rm -rf "%s/NeverType.app"',
            'cp': 'cp -R "$HOME" "%s/copy"',
            'mkdir': 'mkdir -p "%s/made"',
            'mv': 'mv "%s/NeverType.app" "$HOME/moved"',
        }
        for command, line in cases.items():
            with self.subTest(command=command):
                self.log.write_text('')
                write_executable(self.repo / 'scripts/edited.sh', line % self.outside)
                with self.assertRaises(AssertionError) as caught:
                    self.run_script('edited.sh')
                self.assertIn('outside %s %s/' % (command, self.outside), str(caught.exception))
                self.assertEqual(self.leftovers(self.outside), ['NeverType.app'])
                self.log.write_text('')

    def test_a_relative_path_counts_from_the_current_folder(self):
        write_executable(self.repo / 'scripts/edited.sh', 'cd "%s"\nrm -rf NeverType.app' % self.outside)
        with self.assertRaises(AssertionError) as caught:
            self.run_script('edited.sh')
        self.assertIn('outside rm %s/NeverType.app' % self.outside, str(caught.exception))
        self.assertEqual(self.leftovers(self.outside), ['NeverType.app'])
        self.log.write_text('')

    def test_a_path_with_dot_dot_in_the_middle_or_at_the_end_is_refused(self):
        """Written under the test's folder, `..` can still lead out of it, so
        a path with `..` as a part is refused wherever the part is."""
        escape = os.path.relpath(self.outside, self.home)
        cases = {
            'rm': ('rm -rf "$HOME/%s/NeverType.app"' % escape, '%s/%s/NeverType.app' % (self.home, escape)),
            'mv': ('mv "$HOME/%s/NeverType.app" "$HOME/moved"' % escape,
                   '%s/%s/NeverType.app' % (self.home, escape)),
            'cp': ('cp -R "$HOME/%s/NeverType.app" "$HOME/copied"' % escape,
                   '%s/%s/NeverType.app' % (self.home, escape)),
            'mkdir': ('mkdir -p "$HOME/made/.."', '%s/made/..' % self.home),
        }
        for command, (line, path) in cases.items():
            with self.subTest(command=command):
                self.log.write_text('')
                write_executable(self.repo / 'scripts/edited.sh', line)
                with self.assertRaises(AssertionError) as caught:
                    self.run_script('edited.sh')
                self.assertIn('outside %s %s' % (command, path), str(caught.exception))
                self.assertEqual(self.leftovers(self.outside), ['NeverType.app'])
                self.assertEqual(self.leftovers(self.home), [], 'the command ran')
                self.log.write_text('')

    def test_a_path_inside_the_test_folder_runs_the_real_command(self):
        write_executable(self.repo / 'scripts/edited.sh',
                         'mkdir -p "$HOME/a"\ncp -R "$HOME/a" "$HOME/b"\nmv "$HOME/b" "$HOME/c"\nrm -rf "$HOME/a"')
        code, out = self.run_script('edited.sh')
        self.assertEqual(code, 0, out)
        self.assertEqual(self.leftovers(self.home), ['c'])


def absolute_bundle_paths(out):
    """Every absolute path to a NeverType.app a script printed."""
    return [m.rstrip('.,;:') for m in re.findall(r'(/\S*?NeverType\.app)', out)]


class AppLocationTests(ScriptCase):
    """scripts/app-location.sh: the table in its comments, one subtest per row."""

    # (in /Applications, in ~/Applications, /Applications writable,
    #  ~/Applications writable, the app writable):
    #   (status, where APP_PATH points, APP_INSTALLED, second copy,
    #    what refuses writing, where install.sh installs once the app is removed)
    #
    # "The app writable" is about the copy APP_PATH points to. With no app
    # installed only that row's folders count. A ~/Applications not writable
    # with no app in it is an empty folder without write permission; a writable
    # one with no app in it does not exist.
    TABLE = {
        (True, False, True, True, True): (0, 'system', 'yes', None, None, None),
        (True, False, True, True, False): (1, 'system', 'yes', None, 'app', 'system'),
        (True, False, True, False, True): (0, 'system', 'yes', None, None, None),
        (True, False, True, False, False): (1, 'system', 'yes', None, 'app', 'system'),
        (True, False, False, True, True): (1, 'system', 'yes', None, 'system', 'user'),
        (True, False, False, True, False): (1, 'system', 'yes', None, 'system', 'user'),
        (True, False, False, False, True): (1, 'system', 'yes', None, 'system', 'user'),
        (True, False, False, False, False): (1, 'system', 'yes', None, 'system', 'user'),
        (False, True, True, True, True): (0, 'user', 'yes', None, None, None),
        (False, True, True, True, False): (1, 'user', 'yes', None, 'app', 'system'),
        (False, True, True, False, True): (1, 'user', 'yes', None, 'user', 'system'),
        (False, True, True, False, False): (1, 'user', 'yes', None, 'user', 'system'),
        (False, True, False, True, True): (0, 'user', 'yes', None, None, None),
        (False, True, False, True, False): (1, 'user', 'yes', None, 'app', 'user'),
        (False, True, False, False, True): (1, 'user', 'yes', None, 'user', 'user'),
        (False, True, False, False, False): (1, 'user', 'yes', None, 'user', 'user'),
        (True, True, True, True, True): (0, 'system', 'yes', 'user', None, None),
        (True, True, True, True, False): (1, 'system', 'yes', 'user', 'app', 'user'),
        (True, True, True, False, True): (0, 'system', 'yes', 'user', None, None),
        (True, True, True, False, False): (1, 'system', 'yes', 'user', 'app', 'user'),
        (True, True, False, True, True): (1, 'system', 'yes', 'user', 'system', 'user'),
        (True, True, False, True, False): (1, 'system', 'yes', 'user', 'system', 'user'),
        (True, True, False, False, True): (1, 'system', 'yes', 'user', 'system', 'user'),
        (True, True, False, False, False): (1, 'system', 'yes', 'user', 'system', 'user'),
        (False, False, True, True, True): (0, 'system', 'no', None, None, None),
        (False, False, True, False, True): (0, 'system', 'no', None, None, None),
        (False, False, False, True, True): (0, 'user', 'no', None, None, None),
        (False, False, False, False, True): (0, 'user', 'no', None, None, None),
    }

    def setUp(self):
        super().setUp()
        self.copy_with_applications(LOCATION_LIBRARY)

    def decide(self):
        code = ('source "$1"; rc=0; locate_app || rc=$?; '
                'printf "rc=%s\\npath=%s\\nfolder=%s\\ninstalled=%s\\nother=%s\\nerror=%s\\n" '
                '"$rc" "$APP_PATH" "$APP_FOLDER" "$APP_INSTALLED" "$APP_OTHER_COPY" "$APP_ERROR"')
        result = subprocess.run([BASH, '-euo', 'pipefail', '-c', code, 'test',
                                 str(self.repo / 'scripts' / LOCATION_LIBRARY)],
                                env=self.env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        self.assertEqual(result.returncode, 0, result.stdout)
        head, _, error = result.stdout.partition('error=')
        values = dict(line.split('=', 1) for line in head.splitlines())
        values['error'] = error
        return values

    def tree(self):
        return sorted(str(p.relative_to(self.root)) for p in self.root.rglob('*'))

    def reset(self):
        """Back to no app and no ~/Applications, every folder writable."""
        for path in (self.apps, self.user_apps):
            app = path / 'NeverType.app'
            for folder in (path, app):
                if folder.exists():
                    folder.chmod(0o755)
            if app.exists():
                shutil.rmtree(app)
        if self.user_apps.exists():
            self.user_apps.rmdir()

    def test_every_row_of_the_table(self):
        folders = {'system': self.apps, 'user': self.user_apps}
        self.addCleanup(self.reset)
        for key, (rc, where, installed, other, refuses, place) in self.TABLE.items():
            in_system, in_user, system_writable, user_writable, app_writable = key
            with self.subTest(in_system=in_system, in_user=in_user, system_writable=system_writable,
                              user_writable=user_writable, app_writable=app_writable):
                self.reset()
                if in_system:
                    self.bundle(self.apps)
                if in_user:
                    self.bundle(self.user_apps)
                # reset() gives write back; read_only() would leave a cleanup
                # for a folder the next row deletes.
                locked = []
                if not app_writable:
                    locked.append(folders[where] / 'NeverType.app')
                if not user_writable:
                    self.user_apps.mkdir(exist_ok=True)
                    locked.append(self.user_apps)
                if not system_writable:
                    locked.append(self.apps)
                for folder in locked:
                    folder.chmod(0o555)
                    self.assertFalse(os.access(folder, os.W_OK), folder)
                before = self.tree()
                got = self.decide()
                self.assertEqual(self.tree(), before, 'deciding moved, created or deleted something')
                self.assertEqual(got['rc'], str(rc), got)
                app = folders[where] / 'NeverType.app'
                self.assertEqual(got['path'], str(app), got)
                self.assertEqual(got['folder'], str(folders[where]), got)
                self.assertEqual(got['installed'], installed, got)
                expected_other = None if other is None else folders[other] / 'NeverType.app'
                self.assertEqual(got['other'], '' if other is None else str(expected_other), got)
                if rc == 1:
                    self.assert_cannot_replace(got['error'], app, None if refuses == 'app' else folders[refuses],
                                               folders[place], other=expected_other)
                else:
                    self.assertEqual(got['error'].strip(), '', got)

    def test_the_owner_of_an_app_of_another_account_is_named_with_a_way_out(self):
        """An app another account of the Mac installed: its owner is in the
        reason when the app refuses writing, and the way out through that
        account is there whichever refuses."""
        self.owned_by('someone-else')
        app = self.bundle(self.apps)
        self.read_only(app)
        got = self.decide()
        self.assertEqual(got['rc'], '1', got)
        self.assert_cannot_replace(got['error'], app, None, self.apps, owner='someone-else')
        app.chmod(0o755)
        self.read_only(self.apps)
        got = self.decide()
        self.assertEqual(got['rc'], '1', got)
        self.assert_cannot_replace(got['error'], app, self.apps, self.user_apps, owner='someone-else')


class InstallLocationTests(ScriptCase):
    """scripts/install.sh: where it installs, and what it says."""

    def setUp(self):
        super().setUp()
        self.copy_with_applications('install.sh')
        self.stub_build_app()
        # A model the app accepts: these tests are about the folder, and the
        # refused address proves no download was attempted.
        self.copy_fetch_model(refused_url())
        sparse_model(self.dest)
        (self.state / 'running').write_text('')

    def assert_stopped_before_compiling(self, out, code, app, refuses, place, owner=ME, other=None):
        """Stopped with the message of an app this user cannot replace, before
        compiling and before quitting the running app, with the app whole."""
        self.assertNotEqual(code, 0, out)
        self.assertEqual(self.stub_calls('build-app.sh'), [], 'it compiled before stopping')
        self.assertEqual(self.stub_calls('pkill'), [], 'the running app was quit')
        self.assertEqual(self.stub_calls('open'), [])
        self.assertTrue((self.state / 'running').exists())
        self.assertNotIn('Compiling', out)
        self.assertEqual(self.marker(app.parent), 'old')
        self.assertEqual(self.leftovers(app.parent), ['NeverType.app'])
        self.assert_cannot_replace(last_error(out), app, refuses, place, owner=owner, other=other)

    def test_an_app_in_a_writable_applications_is_updated_there(self):
        self.bundle(self.apps)
        code, out = self.run_script('install.sh')
        self.assertEqual(code, 0, out)
        self.assertEqual(self.marker(self.apps), 'new')
        self.assertFalse(self.user_apps.exists(), 'a ~/Applications was created')
        self.assertEqual(self.stub_calls('open'), ['open %s/NeverType.app' % self.apps])

    def test_an_app_in_applications_this_user_cannot_write_stops_before_compiling(self):
        app = self.bundle(self.apps)
        self.read_only(self.apps)
        code, out = self.run_script('install.sh')
        self.assert_stopped_before_compiling(out, code, app, self.apps, self.user_apps)
        self.assertFalse(self.user_apps.exists(), 'a ~/Applications was created')

    def test_an_app_in_home_applications_this_user_cannot_write_stops_before_compiling(self):
        app = self.bundle(self.user_apps)
        self.read_only(self.user_apps)
        code, out = self.run_script('install.sh')
        self.assert_stopped_before_compiling(out, code, app, self.user_apps, self.apps)
        self.assertEqual(self.leftovers(self.apps), [])

    def test_an_app_of_another_account_in_applications_stops_before_compiling(self):
        """The app itself refuses writing, in a writable /Applications, as one
        another account installed or `sudo bash scripts/install.sh` left."""
        self.owned_by('someone-else')
        app = self.bundle(self.apps)
        self.read_only(app)
        code, out = self.run_script('install.sh')
        self.assert_stopped_before_compiling(out, code, app, None, self.apps, owner='someone-else')
        self.assertFalse(self.user_apps.exists(), 'a ~/Applications was created')

    def test_an_app_in_home_applications_this_user_cannot_write_in_stops_before_compiling(self):
        """The app itself refuses writing, in a writable ~/Applications."""
        self.read_only(self.apps)
        app = self.bundle(self.user_apps)
        self.read_only(app)
        code, out = self.run_script('install.sh')
        self.assert_stopped_before_compiling(out, code, app, None, self.user_apps)

    def test_an_app_in_home_applications_stays_there_even_with_a_writable_applications(self):
        self.bundle(self.user_apps)
        code, out = self.run_script('install.sh')
        self.assertEqual(code, 0, out)
        self.assertEqual(self.marker(self.user_apps), 'new')
        self.assertFalse((self.apps / 'NeverType.app').exists(), 'a copy appeared in /Applications')
        self.assertEqual(self.stub_calls('open'), ['open %s/NeverType.app' % self.user_apps])
        for path in absolute_bundle_paths(out):
            self.assertTrue(path.startswith(str(self.user_apps) + '/'), path)

    def test_two_copies_with_a_writable_applications_update_that_one_and_name_the_other(self):
        self.bundle(self.apps)
        self.bundle(self.user_apps)
        code, out = self.run_script('install.sh')
        self.assertEqual(code, 0, out)
        self.assertEqual(self.marker(self.apps), 'new')
        self.assertEqual(self.marker(self.user_apps), 'old', 'the second copy was touched')
        warning = [line for line in out.splitlines() if 'second copy' in line]
        self.assertTrue(warning, out)
        self.assertIn('%s/NeverType.app' % self.user_apps, '\n'.join(warning))

    def test_two_copies_with_applications_this_user_cannot_write_stop_before_compiling(self):
        self.bundle(self.apps)
        self.bundle(self.user_apps)
        self.read_only(self.apps)
        code, out = self.run_script('install.sh')
        self.assert_stopped_before_compiling(out, code, self.apps / 'NeverType.app', self.apps, self.user_apps,
                                             other=self.user_apps / 'NeverType.app')
        self.assertEqual(self.marker(self.user_apps), 'old')

    def test_no_app_and_a_writable_applications_installs_there(self):
        code, out = self.run_script('install.sh')
        self.assertEqual(code, 0, out)
        self.assertEqual(self.marker(self.apps), 'new')
        self.assertFalse(self.user_apps.exists(), 'a ~/Applications was created')

    def test_no_app_and_no_write_in_applications_installs_into_home_applications(self):
        self.read_only(self.apps)
        code, out = self.run_script('install.sh')
        self.assertEqual(code, 0, out)
        self.assertEqual(self.marker(self.user_apps), 'new')
        self.assertEqual(self.leftovers(self.apps), [])
        self.assertEqual(self.stub_calls('open'), ['open %s/NeverType.app' % self.user_apps])
        said = [line for line in out.splitlines() if 'needs no administrator' in line]
        self.assertEqual(len(said), 1, out)
        self.assertIn(str(self.user_apps), said[0])
        # Every message that names the app names the folder decided.
        paths = absolute_bundle_paths(out)
        self.assertTrue(paths, out)
        for path in paths:
            self.assertTrue(path.startswith(str(self.user_apps) + '/'), path)
        # The same command again keeps it where it is.
        (self.state / 'running').write_text('')
        code, out = self.run_script('install.sh')
        self.assertEqual(code, 0, out)
        self.assertEqual(self.marker(self.user_apps), 'new')
        self.assertEqual(self.leftovers(self.apps), [])
        self.assertNotIn('needs no administrator', out)


# Where install.sh prepares the new app: a hidden folder beside the installed
# one, made by mktemp -d.
STAGED = '*/.NeverType-install.*'
STAGED_APP = STAGED + '/NeverType.app'


def snapshot(app):
    """Every path and every byte of an app, or where a link points."""
    if app.is_symlink():
        return ('link', os.readlink(app))
    return sorted((str(p.relative_to(app)), p.read_bytes() if p.is_file() else None)
                  for p in app.rglob('*'))


def per_place(cls):
    """One test per place of the app for every `check_<name>(self, where)`:
    `system` is a writable /Applications, `user` is ~/Applications with
    /Applications not writable."""
    for name in [n for n in vars(cls) if n.startswith('check_')]:
        for where in ('system', 'user'):
            def test(self, check=getattr(cls, name), where=where):
                check(self, where)
            test.__name__ = 'test_%s_in_%s' % (name[len('check_'):], where)
            test.__doc__ = getattr(cls, name).__doc__
            setattr(cls, test.__name__, test)
    return cls


@per_place
class InstallSwapTests(ScriptCase):
    """scripts/install.sh: the new app is copied and its signature checked
    beside the installed one before the running app is quit, and the swap is
    two renames that leave the previous app in its place whenever the new one
    does not get there."""

    def setUp(self):
        super().setUp()
        self.copy_with_applications('install.sh')
        self.stub_build_app()
        self.copy_fetch_model(refused_url())
        sparse_model(self.dest)
        (self.state / 'running').write_text('')

    def folder(self, where):
        return self.apps if where == 'system' else self.user_apps

    def installed(self, where):
        """The installed app, in the place `where` decides, with the running
        app's state file in place."""
        if where == 'user':
            self.read_only(self.apps)
        return self.bundle(self.folder(where))

    def writable_again(self, folder):
        """Gives write permission back to every folder under `folder`, so a
        bundle locked by a test, wherever it was moved, can be cleaned up."""
        def restore():
            if not folder.exists():
                return
            for path in [folder, *folder.rglob('*')]:
                if path.is_dir() and not path.is_symlink():
                    path.chmod(0o755)
        self.addCleanup(restore)

    def assert_nothing_replaced_and_still_running(self, code, out, where, before):
        self.assertNotEqual(code, 0, out)
        self.assertEqual(self.stub_calls('pkill'), [], 'the running app was quit')
        self.assertTrue((self.state / 'running').exists())
        self.assertEqual(self.stub_calls('open'), [])
        app = self.folder(where) / 'NeverType.app'
        if before is None:
            self.assertFalse(app.exists() or app.is_symlink(), 'an app appeared at %s' % app)
            self.assertEqual(self.leftovers(self.folder(where)), [], 'a hidden folder stayed')
        else:
            self.assertEqual(snapshot(app), before, 'the installed app changed')
            self.assertEqual(self.leftovers(self.folder(where)), ['NeverType.app'], 'a hidden folder stayed')
        tail = last_error(out)
        self.assertIn('Nothing was replaced', tail)
        self.assertIn(str(self.folder(where)), tail)
        return tail

    def assert_previous_back_and_stopped(self, code, out, where, before):
        self.assertNotEqual(code, 0, out)
        self.assertTrue(self.stub_calls('pkill'), out)
        self.assertFalse((self.state / 'running').exists())
        app = self.folder(where) / 'NeverType.app'
        self.assertEqual(snapshot(app), before, 'the previous app is not whole in its place')
        self.assertEqual(self.leftovers(self.folder(where)), ['NeverType.app'], 'a hidden folder stayed')
        self.assertEqual(self.stub_calls('open'), [])
        tail = last_error(out)
        self.assertIn('is not running', tail)
        self.assertIn('bash scripts/install.sh', tail)
        return tail

    def check_a_copy_that_fails_replaces_nothing_and_keeps_the_app_running(self, where):
        """The copy beside the installed app fails, as on a full disk."""
        app = self.installed(where)
        before = snapshot(app)
        self.make_fail('cp', '*/build/NeverType.app')
        code, out = self.run_script('install.sh')
        tail = self.assert_nothing_replaced_and_still_running(code, out, where, before)
        self.assertIn('could not copy the new app into %s' % self.folder(where), tail)

    def check_a_signature_that_does_not_verify_in_the_copy_replaces_nothing(self, where):
        """codesign refuses the copy beside the installed app."""
        app = self.installed(where)
        before = snapshot(app)
        write_executable(self.stubs / 'codesign', 'printf "%s\\n" "codesign $*" >> "$STUB_LOG"\n'
                         'case "$*" in *.NeverType-install.*) exit 1 ;; esac')
        code, out = self.run_script('install.sh')
        tail = self.assert_nothing_replaced_and_still_running(code, out, where, before)
        self.assertIn('signature of the new app does not verify', tail)

    def check_a_folder_that_loses_write_with_the_app_inside_replaces_nothing(self, where):
        """The folder with the app inside loses write permission while the app
        compiles: the decision saw it writable, and the build takes it away.
        A folder without write from the start stops before compiling
        (InstallLocationTests)."""
        app = self.installed(where)
        before = snapshot(app)
        write_executable(self.repo / 'scripts/build-app.sh', '''
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
mkdir -p "$root/build/NeverType.app/Contents"
echo new > "$root/build/NeverType.app/Contents/marker"
chmod 555 "%s"''' % self.folder(where))
        self.addCleanup(self.folder(where).chmod, 0o755)
        code, out = self.run_script('install.sh')
        tail = self.assert_nothing_replaced_and_still_running(code, out, where, before)
        self.assertIn('cannot write in %s' % self.folder(where), tail)

    def check_a_folder_without_write_and_no_app_installs_nothing(self, where):
        """No app installed, and the folder decided does not accept writing:
        an existing ~/Applications without it, or a /Applications that loses
        it while the app compiles. A NeverType running from elsewhere keeps
        running."""
        if where == 'user':
            self.read_only(self.apps)
            self.user_apps.mkdir()
            self.read_only(self.user_apps)
        else:
            write_executable(self.repo / 'scripts/build-app.sh', '''
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
mkdir -p "$root/build/NeverType.app/Contents"
echo new > "$root/build/NeverType.app/Contents/marker"
chmod 555 "%s"''' % self.apps)
            self.addCleanup(self.apps.chmod, 0o755)
        code, out = self.run_script('install.sh')
        tail = self.assert_nothing_replaced_and_still_running(code, out, where, None)
        self.assertIn('cannot write in %s' % self.folder(where), tail)

    def check_a_new_app_that_does_not_go_in_puts_the_previous_back(self, where):
        """The rename of the new app into place fails after the running app
        was quit."""
        app = self.installed(where)
        before = snapshot(app)
        self.make_fail('mv', STAGED_APP)
        code, out = self.run_script('install.sh')
        tail = self.assert_previous_back_and_stopped(code, out, where, before)
        self.assertIn('back at %s' % app, tail)

    def check_a_new_app_that_does_not_go_in_on_a_first_install_leaves_nothing(self, where):
        """The same rename fails with no app installed before."""
        if where == 'user':
            self.read_only(self.apps)
        app = self.folder(where) / 'NeverType.app'
        self.make_fail('mv', STAGED_APP)
        code, out = self.run_script('install.sh')
        self.assertNotEqual(code, 0, out)
        self.assertFalse(app.exists() or app.is_symlink())
        self.assertEqual(self.leftovers(self.folder(where)), [], 'a hidden folder stayed')
        self.assertEqual(self.stub_calls('open'), [])
        tail = last_error(out)
        self.assertIn('nothing is installed at %s' % app, tail)
        self.assertIn('bash scripts/install.sh', tail)

    def check_a_previous_app_that_cannot_go_back_is_named_where_it_is(self, where):
        """The new app does not go in, and the rename that puts the previous
        one back fails too: the error says where the previous app is and
        how to put it back."""
        app = self.installed(where)
        before = snapshot(app)
        self.make_fail('mv', STAGED)
        code, out = self.run_script('install.sh')
        self.assertNotEqual(code, 0, out)
        self.assertFalse(app.exists() or app.is_symlink())
        hidden = self.leftovers(self.folder(where))
        self.assertEqual(len(hidden), 1, hidden)
        previous = self.folder(where) / hidden[0]
        self.assertEqual(snapshot(previous), before, 'the previous app is not whole where it was moved')
        tail = last_error(out)
        self.assertIn('is at %s' % previous, tail)
        self.assertIn('mv "%s" "%s"' % (previous, app), tail)

    def check_a_previous_app_that_does_not_move_out_stays_in_its_place(self, where):
        """The rename of the installed app out of the way fails after the
        running app was quit."""
        app = self.installed(where)
        before = snapshot(app)
        self.make_fail('mv', str(app))
        code, out = self.run_script('install.sh')
        tail = self.assert_previous_back_and_stopped(code, out, where, before)
        self.assertIn('still at %s' % app, tail)

    def check_an_app_this_user_cannot_delete_is_replaced_and_its_leftover_named(self, where):
        """The folders inside the installed app do not accept writing, and the
        app itself does: it moves aside by a rename in its folder, and only its
        deletion fails."""
        app = self.installed(where)
        self.writable_again(self.folder(where))
        for path in (app / 'Contents/Resources', app / 'Contents'):
            path.chmod(0o555)
        self.assertTrue(os.access(app, os.W_OK))
        code, out = self.run_script('install.sh')
        self.assertEqual(code, 0, out)
        self.assertEqual(self.marker(self.folder(where)), 'new')
        self.assertEqual(self.stub_calls('open'), ['open %s' % app])
        hidden = [name for name in self.leftovers(self.folder(where)) if name != 'NeverType.app']
        self.assertEqual(len(hidden), 1, self.leftovers(self.folder(where)))
        self.assertTrue(hidden[0].startswith('.NeverType-install.'), hidden)
        leftover = self.folder(where) / hidden[0]
        self.assertEqual((leftover / 'Contents/marker').read_text(), 'old\n', 'the leftover is not the previous app')
        warning = [line for line in out.splitlines() if str(leftover) in line]
        self.assertTrue(warning, out)
        self.assertIn('could not be deleted', '\n'.join(warning))

    def check_a_broken_link_in_place_of_the_app_is_replaced(self, where):
        """A NeverType.app that is a link to nothing, where the app goes."""
        if where == 'user':
            self.read_only(self.apps)
            self.user_apps.mkdir()
        link = self.folder(where) / 'NeverType.app'
        link.symlink_to(self.root / 'nothing-here')
        code, out = self.run_script('install.sh')
        self.assertEqual(code, 0, out)
        self.assertFalse(link.is_symlink(), 'the link is still there')
        self.assertEqual(self.marker(self.folder(where)), 'new')
        self.assertEqual(self.leftovers(self.folder(where)), ['NeverType.app'], 'a hidden folder stayed')
        self.assertEqual(self.stub_calls('open'), ['open %s' % link])

    def check_an_open_that_fails_says_the_new_app_is_in_place(self, where):
        """open fails once the new app is in place."""
        app = self.installed(where)
        write_executable(self.stubs / 'open', 'printf "%s\\n" "open $*" >> "$STUB_LOG"\nexit 1')
        code, out = self.run_script('install.sh')
        self.assertNotEqual(code, 0, out)
        self.assertEqual(self.marker(self.folder(where)), 'new')
        self.assertEqual(self.leftovers(self.folder(where)), ['NeverType.app'], 'a hidden folder stayed')
        tail = last_error(out)
        self.assertIn('installed at %s' % app, tail)
        self.assertIn('did not open', tail)

    def check_the_copy_and_its_signature_come_before_the_quit_and_nothing_hidden_stays(self, where):
        """The plain run: copied and checked beside, then quit, then swapped."""
        app = self.installed(where)
        folder = self.folder(where)
        # The quit records what was already prepared beside the installed app.
        write_executable(self.stubs / 'pkill', '''printf "%%s\\n" "pkill $*" >> "$STUB_LOG"
for staged in "%s"/.NeverType-install.*/NeverType.app; do
  [ -f "$staged/Contents/marker" ] && echo "staged $(cat "$staged/Contents/marker")" >> "$STUB_LOG"
done
rm -f "$STUB_STATE/running"''' % folder)
        code, out = self.run_script('install.sh')
        self.assertEqual(code, 0, out)
        lines = self.log.read_text().splitlines()
        signature = [i for i, line in enumerate(lines)
                     if line.startswith('codesign ') and '/.NeverType-install.' in line]
        quit = [i for i, line in enumerate(lines) if line.startswith('pkill ')]
        self.assertEqual(len(signature), 1, lines)
        self.assertEqual(len(quit), 1, lines)
        self.assertLess(signature[0], quit[0], 'the signature was checked after the quit')
        self.assertEqual(lines[quit[0] + 1], 'staged new', 'the new app was not copied before the quit')
        self.assertEqual(len(self.stub_calls('codesign')), 1, 'the signature was checked again after the swap')
        self.assertEqual(self.marker(folder), 'new')
        self.assertEqual(self.leftovers(folder), ['NeverType.app'], 'a hidden folder stayed')
        self.assertEqual(self.stub_calls('open'), ['open %s' % app])


class VerifyLocationTests(ScriptCase):
    """scripts/verify-install.sh: the app is checked where it is."""

    def setUp(self):
        super().setUp()
        self.copy_with_applications('verify-install.sh')
        write_executable(self.repo / 'scripts/install.sh', 'exit 0')
        sparse_model(self.dest)
        (self.state / 'running').write_text('')

    def application_section(self, out):
        return out[out.index('==> Application'):out.index('==> Process')]

    def test_an_app_only_in_home_applications_is_checked_there(self):
        self.bundle(self.user_apps)
        code, out = self.run_script('verify-install.sh')
        self.assertEqual(code, 0, out)
        self.assertIn('installed at %s/NeverType.app' % self.user_apps, out)
        self.assertEqual(self.stub_calls('codesign'),
                         ['codesign --verify --strict %s/NeverType.app' % self.user_apps])

    def test_no_app_anywhere_names_both_places_and_the_command(self):
        code, out = self.run_script('verify-install.sh')
        self.assertNotEqual(code, 0, out)
        section = self.application_section(out)
        self.assertIn('%s/NeverType.app' % self.apps, section)
        self.assertIn('%s/NeverType.app' % self.user_apps, section)
        self.assertIn('Run: bash scripts/install.sh', section)

    def test_two_copies_are_named_and_the_one_checked_is_said(self):
        self.bundle(self.apps)
        self.bundle(self.user_apps)
        code, out = self.run_script('verify-install.sh')
        self.assertEqual(code, 0, out)
        warning = [line for line in self.application_section(out).splitlines() if 'second copy' in line]
        self.assertTrue(warning, out)
        self.assertIn('%s/NeverType.app' % self.user_apps, '\n'.join(warning))
        self.assertIn('checked %s/NeverType.app' % self.apps, out)
        self.assertEqual(self.stub_calls('codesign'),
                         ['codesign --verify --strict %s/NeverType.app' % self.apps])


class UpdateTests(ScriptCase):
    """scripts/update.sh, with a repository in the temporary folder as the
    remote: nothing here reaches the network."""

    def git(self, *args, cwd=None):
        result = subprocess.run(['git', '-c', 'user.name=test', '-c', 'user.email=test@example.invalid',
                                 *args], cwd=cwd or self.repo, env=self.env,
                                capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        return result.stdout.strip()

    def setUp(self):
        super().setUp()
        self.copy_with_applications('update.sh')
        for name in ('build-app.sh', 'install.sh', 'verify-install.sh'):
            write_executable(self.repo / 'scripts' / name,
                             'printf "%%s\\n" "%s" >> "$STUB_LOG"' % name)
        self.git('init', '--quiet', '-b', 'main')
        self.git('add', '.')
        self.git('commit', '--quiet', '-m', 'installed version')
        self.remote = self.root / 'remote.git'
        self.git('clone', '--quiet', '--bare', str(self.repo), str(self.remote), cwd=self.root)
        self.git('remote', 'add', 'origin', str(self.remote))
        self.git('fetch', '--quiet', 'origin')
        self.git('branch', '--quiet', '--set-upstream-to=origin/main')
        self.installed = self.git('rev-parse', '--short', 'HEAD')

    def advance_remote(self):
        other = self.root / 'other'
        self.git('clone', '--quiet', str(self.remote), str(other), cwd=self.root)
        (other / 'NEWS').write_text('a new version\n')
        self.git('add', 'NEWS', cwd=other)
        self.git('commit', '--quiet', '-m', 'new version', cwd=other)
        self.git('push', '--quiet', 'origin', 'main', cwd=other)

    def test_the_version_is_read_from_home_applications_when_the_app_is_there(self):
        self.bundle(self.user_apps, commit=self.installed)
        code, out = self.run_script('update.sh')
        self.assertEqual(code, 0, out)
        self.assertIn('installed: %s' % self.installed, out)
        self.assertIn('already on the newest version', out)
        self.assertEqual(self.stub_calls('build-app.sh'), [])

    def test_the_version_is_read_from_a_writable_applications_when_the_app_is_there(self):
        self.bundle(self.apps, commit=self.installed)
        self.advance_remote()
        code, out = self.run_script('update.sh')
        self.assertEqual(code, 0, out)
        self.assertIn('installed: %s' % self.installed, out)
        self.assertNotEqual(self.git('rev-parse', '--short', 'HEAD'), self.installed, 'no pull')
        self.assertEqual([line.split(' ')[0] for line in self.log.read_text().splitlines()
                          if line.endswith('.sh')],
                         ['build-app.sh', 'install.sh', 'verify-install.sh'])

    def assert_stopped_before_the_fetch(self, code, out, app, refuses, place, owner=ME):
        self.assertNotEqual(code, 0, out)
        self.assertEqual(self.git('rev-parse', '--short', 'HEAD'), self.installed, 'it pulled')
        self.assertEqual(self.git('rev-parse', '--short', 'origin/main'), self.installed, 'it fetched')
        self.assertEqual(self.stub_calls('build-app.sh'), [])
        self.assertEqual(self.stub_calls('install.sh'), [])
        self.assertEqual(self.marker(app.parent), 'old')
        self.assert_cannot_replace(last_error(out), app, refuses, place, owner=owner)

    def test_an_app_this_user_cannot_replace_stops_before_the_pull_and_the_build(self):
        app = self.bundle(self.apps, commit=self.installed)
        self.read_only(self.apps)
        self.advance_remote()
        code, out = self.run_script('update.sh')
        self.assert_stopped_before_the_fetch(code, out, app, self.apps, self.user_apps)

    def test_an_app_of_another_account_in_applications_stops_before_the_fetch(self):
        self.owned_by('someone-else')
        app = self.bundle(self.apps, commit=self.installed)
        self.read_only(app)
        self.advance_remote()
        code, out = self.run_script('update.sh')
        self.assert_stopped_before_the_fetch(code, out, app, None, self.apps, owner='someone-else')

    def test_an_app_in_home_applications_this_user_cannot_write_in_stops_before_the_fetch(self):
        app = self.bundle(self.user_apps, commit=self.installed)
        self.read_only(app)
        self.advance_remote()
        code, out = self.run_script('update.sh')
        self.assert_stopped_before_the_fetch(code, out, app, None, self.apps)


if __name__ == '__main__':
    unittest.main()

#!/usr/bin/env python3
"""Exercise setup recovery and model promotion in isolated temporary directories."""
import hashlib
import os
from pathlib import Path
import re
import shutil
import socket
import subprocess
import tempfile
import unittest

SCRIPTS = Path(__file__).resolve().parent


class ModelArtifactsTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.root = Path(self.temp.name)
        self.env = dict(os.environ, HOME=str(self.root / 'home'))
        self.env.update(GIT_AUTHOR_NAME='Test', GIT_AUTHOR_EMAIL='test@example.invalid',
                        GIT_COMMITTER_NAME='Test', GIT_COMMITTER_EMAIL='test@example.invalid')

    def tearDown(self):
        self.temp.cleanup()

    def shell(self, code, *args):
        return subprocess.run(['bash', '-euo', 'pipefail', '-c',
                               'source "$1"; shift; ' + code, 'test',
                               str(SCRIPTS / 'model-artifacts.sh'), *map(str, args)],
                              env=self.env, capture_output=True, text=True)

    def git(self, *args):
        return subprocess.check_output(['git', *map(str, args)], env=self.env,
                                       stderr=subprocess.DEVNULL, text=True).strip()

    def test_receipt_rejects_truncation_and_same_size_corruption(self):
        model = self.root / 'model.bin'
        model.write_bytes(b'lmgg' + b'a' * 100)
        self.assertEqual(self.shell('model_write_receipt "$1"; model_has_receipt "$1"', model).returncode, 0)
        model.write_bytes(b'lmgg' + b'b' * 100)
        self.assertNotEqual(self.shell('model_has_receipt "$1"', model).returncode, 0)
        model.write_bytes(b'lmgg' + b'a' * 90)
        self.assertNotEqual(self.shell('model_has_receipt "$1"', model).returncode, 0)

    def test_unfinished_output_without_receipt_is_rejected(self):
        model = self.root / 'model.bin'
        model.write_bytes(b'lmgg' + b'a' * 100)
        self.assertNotEqual(self.shell('model_has_receipt "$1"', model).returncode, 0)
        Path(str(model) + '.sha256').write_text('not a checksum\n')
        self.assertNotEqual(self.shell('model_has_receipt "$1"', model).returncode, 0)

    def test_pinned_checkout_ignores_moving_remote_head_and_preserves_edits(self):
        origin = self.root / 'origin'
        self.git('init', '-q', origin)
        asset = origin / 'asset'
        asset.write_text('pinned')
        self.git('-C', origin, 'add', '.')
        self.git('-C', origin, 'commit', '-qm', 'First')
        pin = self.git('-C', origin, 'rev-parse', 'HEAD')
        asset.write_text('new upstream content')
        self.git('-C', origin, 'commit', '-qam', 'Second')
        checkout = self.root / 'checkout'
        result = self.shell('ensure_pinned_assets "$1" "$2" "$3"', checkout, origin, pin)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((checkout / 'asset').read_text(), 'pinned')
        self.assertEqual(self.shell('ensure_pinned_assets "$1" "$2" "$3"', checkout, origin, pin).returncode, 0)
        (checkout / 'asset').write_text('local edit')
        self.assertNotEqual(self.shell('ensure_pinned_assets "$1" "$2" "$3"', checkout, origin, pin).returncode, 0)
        self.assertEqual((checkout / 'asset').read_text(), 'local edit')

    def test_fetch_preserves_existing_model_on_failure_then_promotes_verified_copy(self):
        repo = self.root / 'repo'
        (repo / 'scripts').mkdir(parents=True)
        script = repo / 'scripts/fetch-model.sh'
        shutil.copy(SCRIPTS / 'fetch-model.sh', script)
        models = repo / 'models'
        models.mkdir()
        name = 'ggml-large-v3-turbo-q5_0.bin'
        source = models / name
        good = b'lmgg' + b'a' * 100
        # The copy checks against this fixture's sha256, and downloads from a
        # port where nothing listens, so the only way to succeed is models/.
        with socket.socket() as probe:
            probe.bind(('127.0.0.1', 0))
            port = probe.getsockname()[1]
        text = script.read_text()
        pinned_sha = re.search(r'^MODEL_SHA256="([0-9a-f]{64})"$', text, re.MULTILINE).group(1)
        pinned_url = re.search(r'^MODEL_URL="(https://[^"]+)"$', text, re.MULTILINE).group(1)
        # OpenAI's original as well: this run never gets that far, and an edit
        # that moved its download earlier would pull 1.6 GB from the real CDN.
        original_url = re.search(r'^ORIGINAL_URL="(https://[^"]+)"$', text, re.MULTILINE).group(1)
        for old, new in ((pinned_sha, hashlib.sha256(good).hexdigest()),
                         (pinned_url, 'http://127.0.0.1:%d/model' % port),
                         (original_url, 'http://127.0.0.1:%d/original' % port)):
            self.assertEqual(text.count(old), 1, old)
            text = text.replace(old, new)
        remote = re.findall(r'https?://(?!127\.0\.0\.1[:/])[^\s"]*', text)
        self.assertEqual(remote, [], 'the copy would download from the internet')
        script.write_text(text)
        destination = Path(self.env['HOME']) / 'Library/Application Support/NeverType/models' / name
        destination.parent.mkdir(parents=True)
        destination.write_bytes(b'previous installation')
        Path(str(destination) + '.sha256').write_text('0' * 64 + '\n')
        source.write_bytes(b'lmgg' + b'b' * 100)
        command = ['/bin/bash', str(script)]
        result = subprocess.run(command, env=self.env, capture_output=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(destination.read_bytes(), b'previous installation')
        self.assertEqual(sorted(p.name for p in destination.parent.iterdir()), [name, name + '.sha256'])
        source.write_bytes(good)
        result = subprocess.run(command, env=self.env, capture_output=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(destination.read_bytes(), source.read_bytes())
        # The sha256 is in the script now, and a receipt left from before goes.
        self.assertEqual(sorted(p.name for p in destination.parent.iterdir()), [name])
        self.assertEqual(sorted(p.name for p in models.iterdir()), [name])
        self.assertEqual(subprocess.run(command, env=self.env, capture_output=True).returncode, 0)

    def test_bench_builds_the_three_models_with_homebrew_ggml_and_no_python_packages(self):
        """setup-bench.sh with Homebrew, whisper-cli and OpenAI's CDN stood in
        for: the stand-in ggml of test-convert-checkpoint.py as Homebrew's
        libggml-base.dylib, a whisper-cli that reports Metal, and a local
        server with one small checkpoint under the three models' addresses.
        Only the system folders and the stubs are on the PATH, so neither
        whisper-quantize nor a Python package can answer, and the python3 of
        the PATH is one that does not run."""
        import functools
        import http.server
        import importlib.util
        import threading
        spec = importlib.util.spec_from_file_location(
            'converter_fixtures', str(SCRIPTS / 'test-convert-checkpoint.py'))
        fixtures = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(fixtures)
        repo = self.root / 'bench'
        (repo / 'scripts').mkdir(parents=True)
        for name in ('setup-bench.sh', 'model-artifacts.sh', 'convert-checkpoint.py'):
            shutil.copy(SCRIPTS / name, repo / 'scripts' / name)
        checkpoint = fixtures.write_checkpoint(self.root / 'checkpoint.pt').read_bytes()
        checkpoint_sha = hashlib.sha256(checkpoint).hexdigest()
        cdn = self.root / 'cdn' / checkpoint_sha
        cdn.mkdir(parents=True)
        for name in ('large-v3-turbo', 'medium', 'small'):
            (cdn / (name + '.pt')).write_bytes(checkpoint)
        hits = []

        class Handler(http.server.SimpleHTTPRequestHandler):
            def log_message(self, *args):
                hits.append(self.path)

        httpd = http.server.ThreadingHTTPServer(
            ('127.0.0.1', 0), functools.partial(Handler, directory=str(self.root / 'cdn')))
        threading.Thread(target=httpd.serve_forever, daemon=True).start()
        self.addCleanup(httpd.server_close)
        self.addCleanup(httpd.shutdown)
        origin = self.root / 'openai-whisper'
        fixtures.write_assets(origin / 'whisper/assets')
        self.git('init', '-q', origin)
        self.git('-C', origin, 'add', '.')
        self.git('-C', origin, 'commit', '-qm', 'assets')
        commit = self.git('-C', origin, 'rev-parse', 'HEAD')

        bench = repo / 'scripts/setup-bench.sh'
        text = bench.read_text()
        swaps = [('https://openaipublic.azureedge.net/main/whisper/models',
                  'http://127.0.0.1:%d' % httpd.server_address[1], 1)]
        swaps += [(sha, checkpoint_sha, 1) for sha in re.findall(r':([0-9a-f]{64}):', text)]
        # The size floors are for real models; the stand-in's are a few KB.
        swaps += [(':400"', ':0"', 2), (':130"', ':0"', 1)]
        self.assertEqual(len(swaps), 6)
        for old, new, count in swaps:
            self.assertEqual(text.count(old), count, old)
            text = text.replace(old, new)
        bench.write_text(text)
        library = repo / 'scripts/model-artifacts.sh'
        text = library.read_text()
        for old, new in (('https://github.com/openai/whisper.git', str(origin)),
                         ('5f86d1d86363843179951550570367b37c5d6f78', commit)):
            self.assertEqual(text.count(old), 1, old)
            text = text.replace(old, new)
        library.write_text(text)

        brew = self.root / 'homebrew'
        share = brew / 'opt/whisper.cpp/share/whisper.cpp'
        share.mkdir(parents=True)
        for fixture in ('for-tests-ggml-tiny.bin', 'jfk.wav'):
            (share / fixture).write_bytes(b'fixture')
        ggml = fixtures.build_library(brew / 'opt/ggml/lib')
        ggml.rename(brew / 'opt/ggml/lib/libggml-base.dylib')
        bins = self.root / 'bin'
        bins.mkdir()
        stubs = {
            'brew': '\n'.join([
                'case "$*" in',
                '  --prefix) echo "$BREW_ROOT" ;;',
                '  "--prefix ggml") echo "$BREW_ROOT/opt/ggml" ;;',
                '  "--prefix whisper.cpp") echo "$BREW_ROOT/opt/whisper.cpp" ;;',
                '  *) echo "brew $* was not expected" >&2; exit 1 ;;',
                'esac']),
            'whisper-cli': 'echo "whisper_backend_init_gpu: using MTL0 backend" >&2',
            # First on the PATH and broken, like a pyenv shim with no version
            # set: the converter runs under the Command Line Tools' Python.
            'python3': 'echo "pyenv: python3: command not found" >&2; exit 127',
        }
        for name, body in stubs.items():
            path = bins / name
            path.write_text('#!/bin/bash\n' + body + '\n')
            path.chmod(0o755)
        self.env.update(BREW_ROOT=str(brew), PATH=str(bins) + ':/usr/bin:/bin:/usr/sbin:/sbin',
                        TMPDIR=str(self.root) + '/')
        command = ['/bin/bash', str(bench)]
        result = subprocess.run(command, env=self.env, capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        models = repo / 'models'
        want = {'ggml-large-v3-turbo-q5_0.bin': 'q5_0', 'ggml-medium-q5_0.bin': 'q5_0',
                'ggml-small-q5_1.bin': 'q5_1'}
        self.assertEqual(sorted(p.name for p in models.iterdir()),
                         sorted(list(want) + [n + '.sha256' for n in want]))
        for name, kind in want.items():
            self.assertEqual((models / name).read_bytes(), fixtures.expected_model(kind), name)
            self.assertEqual(self.shell('model_has_receipt "$1"', models / name).returncode, 0, name)
        self.assertEqual(sorted(p.name for p in (repo / '.cache').iterdir()), ['whisper-repo'])
        self.assertEqual(len(hits), 3)
        result = subprocess.run(command, env=self.env, capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn('Bench ready', result.stdout)
        self.assertEqual(len(hits), 3, 'the second run downloaded again')

    def test_recording_accepts_five_minutes_and_rejects_invalid_durations(self):
        repo = self.root / 'recording'
        (repo / 'scripts').mkdir(parents=True)
        shutil.copy(SCRIPTS / 'record-fixture.sh', repo / 'scripts/record-fixture.sh')
        bins = self.root / 'bin'
        bins.mkdir()
        marker = self.root / 'ffmpeg-called'
        self.env['RECORD_TEST_MARKER'] = str(marker)
        for name, body in {
            'ffmpeg': 'touch "$RECORD_TEST_MARKER"; exit 7',
            'sleep': 'exit 0',
        }.items():
            path = bins / name
            path.write_text('#!/bin/bash\n' + body + '\n')
            path.chmod(0o755)
        self.env['PATH'] = str(bins) + os.pathsep + self.env['PATH']
        command = ['bash', str(repo / 'scripts/record-fixture.sh'), 'long-speech']
        subprocess.run([*command, '300'], env=self.env, capture_output=True)
        self.assertTrue(marker.exists(), 'five minutes should reach the recorder')
        marker.unlink()
        for duration in ('2', '3601', 'abc', '3.5'):
            result = subprocess.run([*command, duration], env=self.env, capture_output=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertFalse(marker.exists(), 'invalid durations must not acquire audio')


if __name__ == '__main__':
    unittest.main()

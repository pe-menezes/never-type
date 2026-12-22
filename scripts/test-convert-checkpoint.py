#!/usr/bin/env python3
"""Exercise scripts/convert-checkpoint.py on a small checkpoint written here.

The checkpoint has the layout of OpenAI's: a zip with data.pkl, where the
tensors are persistent references to half-precision storages under data/, and
some matrices are stored by column. The library is not ggml: it is compiled
here from a few lines of C with the system clang, so these tests need neither
vendor/ nor Homebrew. Its "quantization" writes the type it was asked for and
the floats it received, one row at a time, which lets the expected file below
be written by hand and compared byte for byte.

Whether the real ggml gives the bytes Hugging Face publishes is a separate
proof, measured on the three real checkpoints (.vibeflow/decisions.md,
2026-12-22).
"""
import collections
import hashlib
import io
import os
from pathlib import Path
import pickle
import struct
import subprocess
import sys
import tempfile
import types
import unittest
import zipfile

SCRIPTS = Path(__file__).resolve().parent
CONVERTER = SCRIPTS / 'convert-checkpoint.py'
# The interpreter the install runs on a Mac with only the Command Line Tools.
PYTHON = '/usr/bin/python3'
CLANG = '/usr/bin/clang'

FAKE_GGML_C = r'''
#include <stddef.h>
#include <stdint.h>
#include <string.h>

#ifndef SIZE_SKEW
#define SIZE_SKEW 0
#endif

size_t ggml_row_size(int type, int64_t ne) {
    (void) type;
    return 4 + 4 * (size_t) ne;
}

void ggml_fp16_to_fp32_row(const uint16_t * x, float * y, int64_t n) {
    for (int64_t i = 0; i < n; i++) {
        __fp16 h;
        memcpy(&h, &x[i], 2);
        y[i] = (float) h;
    }
}

size_t ggml_quantize_chunk(int type, const float * src, void * dst, int64_t start,
                           int64_t nrows, int64_t n_per_row, const float * imatrix) {
    (void) imatrix;
    char * out = (char *) dst;
    for (int64_t r = 0; r < nrows; r++) {
        int32_t t = type;
        memcpy(out, &t, 4);
        memcpy(out + 4, src + start + r * n_per_row, 4 * (size_t) n_per_row);
        out += 4 + 4 * n_per_row;
    }
    return (size_t) nrows * (4 + 4 * (size_t) n_per_row) + SIZE_SKEW;
}
'''

HEADER = ('n_vocab', 'n_audio_ctx', 'n_audio_state', 'n_audio_head', 'n_audio_layer',
          'n_text_ctx', 'n_text_state', 'n_text_head', 'n_text_layer', 'n_mels')
DIMS = {'n_mels': 2, 'n_vocab': 51866, 'n_audio_ctx': 3, 'n_audio_state': 32,
        'n_audio_head': 1, 'n_audio_layer': 1, 'n_text_ctx': 4, 'n_text_state': 32,
        'n_text_head': 1, 'n_text_layer': 1}
# From ggml.h: the tensor type, and the file type written in the header
# (GGML_QNT_VERSION * GGML_QNT_VERSION_FACTOR + ftype).
TYPES = {'q5_0': (6, 2008), 'q5_1': (7, 2009)}
# The two modules the original's pickle names, the only ones the converter opens.
ORIGINAL_MODULES = ('torch', 'torch._utils')
SKIPPED = ('encoder.conv1.bias', 'encoder.conv2.bias',
           'encoder.positional_embedding', 'decoder.positional_embedding')


def values(count, start=0):
    """Halves and small integers, exact in float16 and float32."""
    return [((start + i) % 61 - 30) / 2 for i in range(count)]


def tensor(name, shape, by_column=False, start=0):
    count = 1
    for n in shape:
        count *= n
    return {'name': name, 'shape': tuple(shape), 'values': values(count, start),
            'by_column': by_column}


# One of each kind the converter tells apart: a matrix it quantizes, the same
# stored by column (232 of the 587 tensors in large-v3-turbo are), a bias it
# reshapes to a column and keeps in float32, a positional embedding it keeps in
# float32, a vector, and a three-dimensional convolution it keeps in float16.
TENSORS = [
    tensor('encoder.conv1.weight', (32, 2, 3), start=1),
    tensor('encoder.conv1.bias', (32,), start=2),
    tensor('encoder.positional_embedding', (3, 32), start=3),
    tensor('encoder.blocks.0.attn.query.weight', (2, 32), start=4),
    tensor('decoder.token_embedding.weight', (3, 64), by_column=True, start=5),
    tensor('decoder.ln.bias', (32,), start=6),
]
MEL = [0.5, -1.0, 2.0, 0.25, 3.5, -0.75]
TOKENS = [b'!', b'hello', b'\xff\x00 ol\xc3\xa1', b'hello']


class PickledNames:
    """Stand-ins under the module names of the original's pickle, so pickle
    writes those names."""

    def __enter__(self):
        names = ORIGINAL_MODULES
        package = types.ModuleType(names[0])
        utils = types.ModuleType(names[1])

        class HalfStorage:
            pass

        class FloatStorage:
            pass

        def _rebuild_tensor_v2(*args):
            raise AssertionError('never called while pickling')

        for name, obj in (('HalfStorage', HalfStorage), ('FloatStorage', FloatStorage)):
            obj.__module__, obj.__qualname__, obj.__name__ = names[0], name, name
            setattr(package, name, obj)
        _rebuild_tensor_v2.__module__ = names[1]
        _rebuild_tensor_v2.__qualname__ = _rebuild_tensor_v2.__name__ = '_rebuild_tensor_v2'
        utils._rebuild_tensor_v2 = _rebuild_tensor_v2
        package._utils = utils
        self.package, self.rebuild = package, _rebuild_tensor_v2
        self.saved = {k: sys.modules.get(k) for k in names}
        sys.modules[names[0]], sys.modules[names[1]] = package, utils
        return self

    def __exit__(self, *exc):
        for key, module in self.saved.items():
            if module is None:
                sys.modules.pop(key, None)
            else:
                sys.modules[key] = module


class Storage:
    def __init__(self, key, count, kind):
        self.key, self.count, self.kind = key, count, kind


class Tensor:
    def __init__(self, rebuild, storage, offset, shape, stride):
        self.args = (rebuild, (storage, offset, shape, stride, False, collections.OrderedDict()))

    def __reduce__(self):
        return self.args


def row_major_stride(shape):
    stride, count = [], 1
    for n in reversed(shape):
        stride.insert(0, count)
        count *= n
    return tuple(stride)


def stored_cells(spec):
    """The cells in the order they sit in the storage."""
    cells = spec['values']
    if not spec['by_column']:
        return cells
    rows, columns = spec['shape']
    return [cells[i * columns + j] for j in range(columns) for i in range(rows)]


def write_checkpoint(path, tensors=TENSORS, dims=DIMS, kind='HalfStorage', offset=0,
                     stride=None, short=None, extra=None):
    """A checkpoint laid out as OpenAI's.

    The keyword arguments break one thing at a time: the storage class, the
    offset into the storage, the stride of the first tensor, the storage
    of one tensor cut short, or an extra object in the pickle."""
    blobs = {}
    with PickledNames() as fake:
        # A plain dict, as in the three checkpoints of 2026-12-22; the empty
        # OrderedDict of backward hooks is the one collections name they use.
        state = {}
        for key, spec in enumerate(tensors):
            cells = stored_cells(spec)
            storage = Storage(str(key), len(cells) + offset, getattr(fake.package, kind))
            data = struct.pack('<%de' % (len(cells) + offset), *([0.0] * offset + cells))
            if short == spec['name']:
                data = data[:-2]
            blobs[str(key)] = data
            shape = spec['shape']
            if spec['by_column']:
                tensor_stride = (1, shape[0])
            else:
                tensor_stride = row_major_stride(shape)
            if stride is not None and key == 0:
                tensor_stride = stride
            state[spec['name']] = Tensor(fake.rebuild, storage, offset, shape, tensor_stride)

        class Pickler(pickle.Pickler):
            def persistent_id(self, obj):
                if isinstance(obj, Storage):
                    return ('storage', obj.kind, obj.key, 'cpu', obj.count)
                return None

        buffer = io.BytesIO()
        checkpoint = {'dims': dims, 'model_state_dict': state}
        if extra is not None:
            checkpoint['extra'] = extra
        Pickler(buffer, protocol=2).dump(checkpoint)
    with zipfile.ZipFile(path, 'w', zipfile.ZIP_STORED) as archive:
        archive.writestr('checkpoint/data.pkl', buffer.getvalue())
        for key, data in blobs.items():
            archive.writestr('checkpoint/data/' + key, data)
        archive.writestr('checkpoint/version', '3\n')
    return path


def npy(shape, cells, descr='<f4', fortran=False):
    head = "{'descr': '%s', 'fortran_order': %s, 'shape': (%s), }" % (
        descr, fortran, ', '.join(str(n) for n in shape) + (',' if len(shape) == 1 else ''))
    head += ' ' * (63 - (10 + len(head)) % 64) + '\n'
    return b'\x93NUMPY\x01\x00' + struct.pack('<H', len(head)) + head.encode('latin1') + \
        struct.pack('<%df' % len(cells), *cells)


def write_assets(folder, mel_entry=None, tokens=TOKENS):
    """mel_filters.npz and multilingual.tiktoken, as openai/whisper has them."""
    folder.mkdir(parents=True, exist_ok=True)
    with zipfile.ZipFile(folder / 'mel_filters.npz', 'w') as npz:
        npz.writestr('mel_80.npy', npy((80, 1), [0.0] * 80))
        npz.writestr('mel_2.npy', mel_entry if mel_entry is not None else npy((2, 3), MEL))
    import base64
    lines = [base64.b64encode(t) + b' %d' % rank for rank, t in enumerate(tokens)]
    (folder / 'multilingual.tiktoken').write_bytes(b'\n'.join(lines) + b'\n')
    return folder


def expected_model(kind, tensors=TENSORS, dims=DIMS, tokens=TOKENS):
    """The file the converter has to write with the stand-in library, from the
    formats of convert-pt-to-ggml.py and quantize.cpp in whisper.cpp."""
    tensor_type, file_type = TYPES[kind]
    out = struct.pack('<12i', 0x67676d6c, *(dims[k] for k in HEADER), file_type)
    out += struct.pack('<2i', 2, 3) + struct.pack('<6f', *MEL)
    unique = list(dict.fromkeys(tokens))
    out += struct.pack('<i', len(unique))
    for token in unique:
        out += struct.pack('<i', len(token)) + token
    for spec in tensors:
        name, shape, cells = spec['name'], spec['shape'], spec['values']
        if name in SKIPPED[:2]:
            shape = (shape[0], 1)
        if len(shape) == 2 and name not in SKIPPED:
            ttype = tensor_type
            columns = shape[1]
            data = b''.join(struct.pack('<i', tensor_type) +
                            struct.pack('<%df' % columns, *cells[r * columns:(r + 1) * columns])
                            for r in range(shape[0]))
        elif len(shape) < 3:
            ttype, data = 0, struct.pack('<%df' % len(cells), *cells)
        else:
            ttype, data = 1, struct.pack('<%de' % len(cells), *cells)
        encoded = name.encode()
        out += struct.pack('<3i', len(shape), len(encoded), ttype)
        out += struct.pack('<%di' % len(shape), *reversed(shape)) + encoded + data
    return out


def build_library(folder, skew=0):
    """The stand-in for libggml-base.dylib."""
    folder.mkdir(parents=True, exist_ok=True)
    source = folder / 'fake-ggml.c'
    source.write_text(FAKE_GGML_C)
    library = folder / ('libfake-ggml-%d.dylib' % skew)
    subprocess.run([CLANG, '-dynamiclib', '-DSIZE_SKEW=%d' % skew, '-o', str(library), str(source)],
                   check=True, capture_output=True)
    return library


def build_static_library(folder):
    """The same stand-in as vendor/whisper/lib/libggml-base.a."""
    folder.mkdir(parents=True, exist_ok=True)
    source = folder / 'fake-ggml.c'
    source.write_text(FAKE_GGML_C)
    obj = folder / 'fake-ggml.o'
    subprocess.run([CLANG, '-c', '-o', str(obj), str(source)], check=True, capture_output=True)
    archive = folder / 'libggml-base.a'
    subprocess.run(['/usr/bin/libtool', '-static', '-o', str(archive), str(obj)],
                   check=True, capture_output=True)
    return archive


class ConverterCase(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.shared = tempfile.TemporaryDirectory()
        shared = Path(cls.shared.name)
        cls.library = build_library(shared / 'lib')
        cls.skewed_library = build_library(shared / 'lib', skew=1)

    @classmethod
    def tearDownClass(cls):
        cls.shared.cleanup()

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.assets = write_assets(self.root / 'assets')
        self.out = self.root / 'out.bin'

    def convert(self, checkpoint, kind='q5_0', library=None, assets=None, optimize=False, args=None):
        if args is None:
            args = [str(checkpoint), str(assets or self.assets), str(library or self.library),
                    kind, str(self.out)]
        command = [PYTHON] + (['-O'] if optimize else []) + [str(CONVERTER)] + args
        result = subprocess.run(command, capture_output=True, text=True,
                                env={'PATH': '/usr/bin:/bin', 'HOME': str(self.root)})
        return result.returncode, result.stdout, result.stderr


class ConvertTests(ConverterCase):
    def test_the_interpreter_is_the_one_from_the_command_line_tools(self):
        version = subprocess.run([PYTHON, '-c', 'import sys; print(sys.version_info[:2])'],
                                 capture_output=True, text=True).stdout.strip()
        self.assertTrue(version, 'no %s on this Mac' % PYTHON)

    def test_both_types_give_the_file_whisper_cpp_writes(self):
        checkpoint = write_checkpoint(self.root / 'model.pt')
        for kind in ('q5_0', 'q5_1'):
            with self.subTest(kind=kind):
                code, _, err = self.convert(checkpoint, kind)
                self.assertEqual(code, 0, err)
                got = self.out.read_bytes()
                want = expected_model(kind)
                self.assertEqual(got[:48], want[:48], 'header')
                self.assertEqual(hashlib.sha256(got).hexdigest(), hashlib.sha256(want).hexdigest())

    def test_names_outside_the_original_are_refused_before_anything_runs(self):
        marker = self.root / 'ran'
        cases = {
            'os.system': b"cos\nsystem\n(S'touch " + str(marker).encode() + b"'\ntR.",
            'builtins.eval': b"cbuiltins\neval\n(S'1'\ntR.",
        }
        for name, payload in cases.items():
            with self.subTest(name=name):
                checkpoint = self.root / 'evil.pt'
                with zipfile.ZipFile(checkpoint, 'w') as archive:
                    archive.writestr('checkpoint/data.pkl', payload)
                code, _, err = self.convert(checkpoint)
                self.assertNotEqual(code, 0)
                self.assertFalse(marker.exists(), 'the pickle ran a command')
                self.assertIn(name.split('.')[1], err)
                self.assertIn('error:', err)
                self.assertNotIn('Traceback', err)
        with self.subTest(name='a float storage'):
            code, _, err = self.convert(write_checkpoint(self.root / 'float.pt', kind='FloatStorage'))
            self.assertNotEqual(code, 0)
            self.assertIn('FloatStorage', err)

    def test_every_assumption_is_an_error_even_with_asserts_off(self):
        """Each case breaks one assumption the prototype checked with assert,
        which `python3 -O` removes."""
        not_by_32 = [tensor('encoder.blocks.0.attn.query.weight', (2, 33))]
        english = dict(DIMS, n_vocab=51864)
        cases = {
            'offset into the storage': (dict(offset=1), {}, 'offset'),
            'a stride neither by row nor by column': (dict(stride=(1, 1, 1)), {}, 'stride'),
            'a storage cut short': (dict(short='decoder.ln.bias'), {}, 'decoder.ln.bias'),
            'columns the block size does not divide': (dict(tensors=not_by_32), {}, '33'),
            'an English-only vocabulary': (dict(dims=english), {}, 'n_vocab'),
            'mel filters in float64': ({}, dict(mel=npy((2, 3), MEL, descr='<f8')), 'mel'),
            'mel filters by column': ({}, dict(mel=npy((2, 3), MEL, fortran=True)), 'mel'),
            'a library that writes another size': ({}, dict(library=self.skewed_library), 'size'),
            'a library that does not open': ({}, dict(library=self.root / 'missing.dylib'), 'library'),
            'a type the app does not use': ({}, dict(kind='q8_0'), 'q8_0'),
        }
        for name, (checkpoint_args, run_args, words) in cases.items():
            with self.subTest(name=name):
                checkpoint = write_checkpoint(self.root / 'broken.pt', **checkpoint_args)
                assets = self.assets
                if 'mel' in run_args:
                    assets = write_assets(self.root / 'broken-assets', mel_entry=run_args['mel'])
                code, _, err = self.convert(checkpoint, run_args.get('kind', 'q5_0'),
                                            library=run_args.get('library'), assets=assets,
                                            optimize=True)
                self.assertNotEqual(code, 0, 'accepted with -O: ' + name)
                self.assertIn('error:', err)
                self.assertIn(words, err)
                self.assertNotIn('Traceback', err)

    def test_a_missing_argument_says_how_to_call_it(self):
        code, _, err = self.convert(None, args=['only-one'])
        self.assertEqual(code, 2)
        self.assertIn('usage:', err)


if __name__ == '__main__':
    unittest.main()

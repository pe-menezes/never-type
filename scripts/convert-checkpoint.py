#!/usr/bin/env python3
"""Builds a quantized whisper.cpp model from one of OpenAI's original checkpoints.

    convert-checkpoint.py <checkpoint.pt> <assets folder> <libggml-base.dylib> <q5_0|q5_1> <output>

The assets folder is whisper/assets of openai/whisper, which holds
mel_filters.npz and multilingual.tiktoken. The caller owns the output: it
passes a temporary path, checks the result and renames it into place.

The file format is the one convert-pt-to-ggml.py writes and quantize.cpp then
rewrites, both from whisper.cpp (MIT license, https://github.com/ggml-org/whisper.cpp),
done here in one pass. The quantization itself is ggml's own, called through
ctypes in the library passed in, so the bytes are the ones whisper-quantize
writes: large-v3-turbo-q5_0, medium-q5_0 and small-q5_1 all came out byte for
byte equal to whisper.cpp's own converter followed by whisper-quantize
(2026-12-22).

Only the Python standard library, so it runs on the /usr/bin/python3 of the
Command Line Tools (3.9 on macOS 14 to 26). Until 2026-12-22 the conversion
needed about 300 MB of Python packages from PyPI, which a network that blocks
Hugging Face often blocks too.
"""
import array
import base64
import collections
import ctypes
import io
import pickle
import struct
import sys
import zipfile

HEADER = ('n_vocab', 'n_audio_ctx', 'n_audio_state', 'n_audio_head', 'n_audio_layer',
          'n_text_ctx', 'n_text_state', 'n_text_head', 'n_text_layer', 'n_mels')
# convert-pt-to-ggml.py keeps these in float32, and quantize.cpp skips them by
# name. The two biases are reshaped from [n] to [n, 1] first.
NOT_QUANTIZED = ('encoder.conv1.bias', 'encoder.conv2.bias',
                 'encoder.positional_embedding', 'decoder.positional_embedding')
# ggml.h: the tensor type, the file type in the header (GGML_QNT_VERSION 2 *
# GGML_QNT_VERSION_FACTOR 1000 + GGML_FTYPE_MOSTLY_Q5_0 8 or Q5_1 9) and the
# block size, which ggml_quantize_chunk aborts the process on when a row is not
# a multiple of it.
TYPES = {'q5_0': (6, 2008), 'q5_1': (7, 2009)}
BLOCK = 32
GGML_FILE_MAGIC = 0x67676d6c
# convert-pt-to-ggml.py: n_vocab from 51865 up is multilingual and reads
# multilingual.tiktoken; below that it is an English-only model, which reads
# gpt2.tiktoken and is not one this project uses.
MULTILINGUAL_VOCAB = 51865


class ConversionError(Exception):
    pass


def check(condition, message):
    # Not assert: `python3 -O` removes asserts, and every one of these guards
    # a byte that would otherwise go wrong in silence.
    if not condition:
        raise ConversionError(message)


Tensor = collections.namedtuple('Tensor', 'key kind count offset shape stride')
HALF = 'HalfStorage'


def rebuild_tensor(storage, offset, shape, stride, requires_grad, hooks):
    key, kind, count = storage
    check(isinstance(shape, tuple) and isinstance(stride, tuple)
          and all(isinstance(n, int) for n in shape + stride),
          'a tensor with a shape or stride that is not a tuple of integers')
    return Tensor(key, kind, count, offset, shape, stride)


class Checkpoint(pickle.Unpickler):
    """Opens only the names OpenAI's checkpoints use.

    A .pt is a pickle, and an unrestricted pickle runs whatever function it
    names. Every name outside this table is refused before it is looked up."""

    known = {
        ('collections', 'OrderedDict'): collections.OrderedDict,
        ('torch._utils', '_rebuild_tensor_v2'): rebuild_tensor,
        ('torch', HALF): HALF,
    }

    def find_class(self, module, name):
        found = self.known.get((module, name))
        check(found is not None, 'the checkpoint names %s.%s, which OpenAI\'s checkpoints do not use; '
                                 'refused without running it' % (module, name))
        return found

    def persistent_load(self, pid):
        check(isinstance(pid, tuple) and len(pid) == 5 and pid[0] == 'storage',
              'a persistent reference that is not a storage: %r' % (pid,))
        _, kind, key, _, count = pid
        check(kind == HALF, 'a storage of kind %r, where the original has only %s' % (kind, HALF))
        check(isinstance(key, str) and isinstance(count, int),
              'a storage reference with key %r and count %r' % (key, count))
        return key, kind, count


def load_library(path):
    try:
        ggml = ctypes.CDLL(path)
        ggml.ggml_row_size.restype = ctypes.c_size_t
        ggml.ggml_row_size.argtypes = [ctypes.c_int, ctypes.c_int64]
        ggml.ggml_fp16_to_fp32_row.restype = None
        ggml.ggml_fp16_to_fp32_row.argtypes = [ctypes.c_char_p, ctypes.c_void_p, ctypes.c_int64]
        ggml.ggml_quantize_chunk.restype = ctypes.c_size_t
        ggml.ggml_quantize_chunk.argtypes = [ctypes.c_int, ctypes.c_void_p, ctypes.c_void_p,
                                             ctypes.c_int64, ctypes.c_int64, ctypes.c_int64,
                                             ctypes.c_void_p]
    except (OSError, AttributeError) as error:
        raise ConversionError('the ggml library at %s does not open: %s' % (path, error))
    return ggml


def mel_filters(path, n_mels):
    """The mel_<n> entry of mel_filters.npz: a .npy, version 1, float32 by row."""
    try:
        with zipfile.ZipFile(path) as npz:
            raw = npz.read('mel_%d.npy' % n_mels)
    except (OSError, KeyError, zipfile.BadZipFile) as error:
        raise ConversionError('no mel_%d filters in %s: %s' % (n_mels, path, error))
    check(raw[:6] == b'\x93NUMPY' and raw[6:7] == b'\x01', 'mel filters: not a version 1 .npy')
    size = struct.unpack('<H', raw[8:10])[0]
    head = raw[10:10 + size].decode('latin1')
    check("'descr': '<f4'" in head, 'mel filters: not little-endian float32: %s' % head.strip())
    check("'fortran_order': False" in head, 'mel filters: stored by column: %s' % head.strip())
    try:
        inside = head.split("'shape': (")[1].split(')')[0]
        shape = tuple(int(n) for n in inside.split(',') if n.strip())
    except (IndexError, ValueError):
        raise ConversionError('mel filters: no shape in %s' % head.strip())
    body = raw[10 + size:]
    check(len(shape) == 2 and len(body) == 4 * shape[0] * shape[1],
          'mel filters: shape %r with %d bytes of data' % (shape, len(body)))
    return struct.pack('<2i', *shape) + body


def vocabulary(path):
    """multilingual.tiktoken, one `<base64 token> <rank>` per line.

    Into a dict, as convert-pt-to-ggml.py does, so a repeated token is written
    once, where it first appeared."""
    tokens = {}
    try:
        lines = open(path, 'rb').read().splitlines()
    except OSError as error:
        raise ConversionError('cannot read the vocabulary: %s' % error)
    for number, line in enumerate(lines, 1):
        if not line:
            continue
        fields = line.split()
        check(len(fields) == 2, '%s, line %d: not a token and a rank' % (path, number))
        try:
            tokens[base64.b64decode(fields[0], validate=True)] = int(fields[1])
        except ValueError:
            raise ConversionError('%s, line %d: not base64 and an integer' % (path, number))
    out = [struct.pack('<i', len(tokens))]
    for token in tokens:
        out.append(struct.pack('<i', len(token)) + token)
    return b''.join(out)


def by_rows(name, raw, shape, stride):
    """The cells in row order. OpenAI stores some matrices by column, with
    stride (1, rows): 232 of the 587 tensors in large-v3-turbo."""
    expected, count = [], 1
    for n in reversed(shape):
        expected.insert(0, count)
        count *= n
    if stride == tuple(expected):
        return raw
    check(len(shape) == 2 and stride == (1, shape[0]),
          '%s: stride %r with shape %r is neither by row nor by column' % (name, stride, shape))
    cells = array.array('H', raw)
    rows = shape[0]
    return b''.join(cells[row::rows].tobytes() for row in range(rows))


def quantized(ggml, tensor_type, name, raw, rows, columns):
    check(columns % BLOCK == 0,
          '%s: rows of %d values, which blocks of %d do not divide' % (name, columns, BLOCK))
    floats = (ctypes.c_float * (rows * columns))()
    ggml.ggml_fp16_to_fp32_row(raw, floats, rows * columns)
    row_size = ggml.ggml_row_size(tensor_type, columns)
    result = ctypes.create_string_buffer(rows * row_size)
    size = ggml.ggml_quantize_chunk(tensor_type, floats, result, 0, rows, columns, None)
    check(size == len(result), '%s: the library wrote %d bytes, where %d rows of %d make %d; '
                               'size does not match' % (name, size, rows, row_size, len(result)))
    return result.raw


def convert(checkpoint_path, assets, library, kind, output):
    tensor_type, file_type = TYPES[kind]
    ggml = load_library(library)
    try:
        archive = zipfile.ZipFile(checkpoint_path)
    except (OSError, zipfile.BadZipFile) as error:
        raise ConversionError('%s is not a checkpoint: %s' % (checkpoint_path, error))
    with archive, open(output, 'wb') as out:
        pickles = [n for n in archive.namelist() if n.endswith('/data.pkl')]
        check(len(pickles) == 1, '%s: %d data.pkl entries, where a checkpoint has one'
                                 % (checkpoint_path, len(pickles)))
        root = pickles[0][:-len('data.pkl')]
        try:
            checkpoint = Checkpoint(io.BytesIO(archive.read(pickles[0]))).load()
        except (pickle.UnpicklingError, EOFError, TypeError, ValueError) as error:
            raise ConversionError('%s: the pickle does not read: %s' % (checkpoint_path, error))
        check(isinstance(checkpoint, dict) and isinstance(checkpoint.get('dims'), dict)
              and isinstance(checkpoint.get('model_state_dict'), dict),
              '%s: no dims and model_state_dict' % checkpoint_path)
        dims, state = checkpoint['dims'], checkpoint['model_state_dict']
        check(all(isinstance(dims.get(k), int) for k in HEADER),
              'dims without the integers %s' % ', '.join(HEADER))
        check(dims['n_vocab'] >= MULTILINGUAL_VOCAB,
              'n_vocab %d is an English-only model, which this converter does not build'
              % dims['n_vocab'])
        out.write(struct.pack('<12i', GGML_FILE_MAGIC, *(dims[k] for k in HEADER), file_type))
        out.write(mel_filters(assets + '/mel_filters.npz', dims['n_mels']))
        out.write(vocabulary(assets + '/multilingual.tiktoken'))
        for name, tensor in state.items():
            check(isinstance(tensor, Tensor), '%s is not a tensor' % name)
            shape, count = tensor.shape, 1
            for n in shape:
                count *= n
            check(tensor.offset == 0, '%s: starts at offset %r into its storage, where the '
                                      'original starts at 0' % (name, tensor.offset))
            check(tensor.count == count, '%s: a storage of %d cells for a shape of %d'
                                         % (name, tensor.count, count))
            try:
                raw = archive.read(root + 'data/' + tensor.key)
            except KeyError:
                raise ConversionError('%s: no data/%s in the checkpoint' % (name, tensor.key))
            check(len(raw) == 2 * count, '%s: %d bytes of data for %d float16 cells'
                                         % (name, len(raw), count))
            raw = by_rows(name, raw, shape, tensor.stride)
            if name in NOT_QUANTIZED[:2]:
                shape = (shape[0], 1)
            if len(shape) == 2 and name not in NOT_QUANTIZED:
                ttype, raw = tensor_type, quantized(ggml, tensor_type, name, raw, *shape)
            elif len(shape) < 3:
                ttype, raw = 0, struct.pack('<%df' % count, *struct.unpack('<%de' % count, raw))
            else:
                ttype = 1
            encoded = name.encode()
            out.write(struct.pack('<3i', len(shape), len(encoded), ttype))
            out.write(struct.pack('<%di' % len(shape), *reversed(shape)) + encoded + raw)


def main(argv):
    if len(argv) != 6:
        sys.stderr.write('usage: %s <checkpoint.pt> <assets folder> <libggml-base.dylib> '
                         '<q5_0|q5_1> <output>\n' % argv[0])
        return 2
    checkpoint_path, assets, library, kind, output = argv[1:]
    try:
        check(kind in TYPES, 'type %r, where this converter builds %s'
                             % (kind, ' and '.join(sorted(TYPES))))
        convert(checkpoint_path, assets, library, kind, output)
    except ConversionError as error:
        sys.stderr.write('error: %s\n' % error)
        return 1
    except OSError as error:
        sys.stderr.write('error: %s\n' % error)
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv))

# AV1 and VP9 decode diagnostics (python3)

These tools come from Izzy's vcn-video-decoders project, adapted to the layout of this repository.

Run from anywhere; `tools/diag/run_all.py` runs the first three. Paths below are from the `GPU` folder.

| Script | What it proves | GPU |
|---|---|---|
| `fields.py` | every header field of the Linux V4L2 stateless AV1 and VP9 controls (`include/uapi/linux/v4l2-controls.h`) is kept by our parsers (`decode/av1/av1parse.h`, `decode/vp9/vp9parse.h`), derived while reading, read by the VCN firmware itself, or not a decode input. A field missing from the table fails the run | no |
| `features.py` | which coding tools the test streams use, from the decoders' own parsers (`featdump.c`, built into `decode/build/diag/featdump`). A tool no stream uses is `NOT EXERCISED`: nothing shows it works | no |
| `decode.py` | each stream decodes on the GPU with hardware required and every frame's MD5 equals a CPU decode (PyAV: libdav1d for AV1, libvpx for VP9) | yes |
| `pixdiff.py` | where the pixels of a `decode_vp9` run (`VCNVP9_DUMP_YUV`) differ from a CPU decode; needs PyAV and numpy | no |

The scripts use the system `python3` and its standard library. PyAV is optional: it is the CPU reference
decoder, and `pixdiff.py` also needs numpy.

What they need:

- the test streams in `tests/media`: `tests/fetch_media.sh` downloads them (AV1 from the Alliance for Open Media
  test vectors, VP9 from the libvpx test vectors, each checked against `tests/media-sha256.txt`);
- for `fields.py`, a Linux source tree, 6.5 or later (the first with the stateless AV1 controls): `--linux DIR` or
  `LINUX_SRC=DIR`. Without one, `fields.py` stops and the field tests of `selftest.py` fail;
- for `decode.py`, `vtav1test` and `vtvp9test` from `decode/tests/gpu/build.sh`, and with `--built` the plug-ins
  from `decode/build.sh`.

```bash
python3 -m venv /tmp/diagvenv && /tmp/diagvenv/bin/pip install av      # the CPU reference decoder
tools/diag/run_all.py --python /tmp/diagvenv/bin/python
tools/diag/features.py -v --codec vp9                                    # which stream uses which tool
tools/diag/run_all.py --extra ~/more-vectors --python /tmp/diagvenv/bin/python
```

Without PyAV, `decode.py` still runs every stream but can only report `decoded`; that is not a correctness result.
Put `<stream>.md5` files next to a stream (FATE format, or one MD5 per line as libaom and libvpx publish them)
to use a reference from another source. `--write-md5` keeps the PyAV reference next to the stream.

The wider conformance set, 562 libaom and libvpx test vectors with their own per-frame MD5 lists (about 33 MB,
from the two projects' buckets only, checked against `vectors-sha256.txt`):

```bash
tools/diag/fetch_vectors.sh ~/vectors
tools/diag/run_all.py --extra ~/vectors/av1 --extra ~/vectors/vp9 --python /tmp/diagvenv/bin/python
```

A stream the decoder declines when the session is made (VP9 profile 1 and 3, 12-bit, AV1 monochrome, a size
over the limit) is `REFUSED`, like a frame it refuses: VideoToolbox gives it to another decoder.

`decode.py` opens the GPU, one stream at a time, smallest first. Read
[decode/tests/gpu/README.md](../../decode/tests/gpu/README.md) before a run: the GPU can hang.

## Tests

`selftest.py` tests these scripts and, with `--gpu`, is the integration test of the decoders:

```bash
LINUX_SRC=~/linux tools/diag/selftest.py                      # no GPU: field check, feature dump, reference rules
/tmp/diagvenv/bin/python tools/diag/selftest.py --gpu         # also every stream on the GPU, freshly built plug-ins
```

It checks that the field check finds a member missing from our parser and a field missing from its table, that the
feature dump shows as many pictures as libdav1d / libvpx output for all 15 streams (an independent check of the
header parsers), that the VP9 reference keeps the last frame of a packet (libvpx's rule), and, with `--gpu`, that each
stream gives the result in `EXPECT`: `BIT-EXACT`, except the spatial-SVC stream, which must be `REFUSED`. Removing the
2x-smaller-reference check from `decode/vp9/vcnvp9.c` turns that stream into a `FAIL`. The unit tests of the decoder
rules are `decode/tests/sessiontest.c` (made-up driver) and `decode/tests/mutants.sh` (does it notice damage).

## vtdiag

`tools/vtdiag.c` lists the hardware decoders VideoToolbox knows, opens a hardware decoder session for H.264 and AV1,
and runs short hardware H.264 and HEVC encodes (8-bit up to 7680x4320, and 10-bit HEVC); `-psnr10` adds a Main10
round trip with its PSNR. `decode/tests/gpu/build.sh` builds it into `decode/build/gpu/vtdiag`. It opens the GPU to
encode; exit status 2 when a path that is offered fails.

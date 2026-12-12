# DaVinci Resolve: VP9 in WebM and Matroska on the GPU

With the decoder plug-ins installed (`install/decoders.sh`), DaVinci Resolve decodes AV1 in
any container, and VP9 in MP4, with the GPU through VideoToolbox. VP9 in `.webm` and
`.mkv` files is the exception: Resolve decodes it with its own software decoder.
`vcnresolve.dylib` sends those files to the GPU too.

```
./build.sh resolve
sudo install/resolve.sh install      # Resolve must be closed
install/resolve.sh check
sudo install/resolve.sh uninstall    # takes it off again
```

## Why Resolve does not use the GPU for these files

Resolve picks the decoder for a VP9 clip in one small function. It picks VideoToolbox only
when the clip carries a VP9 configuration record (`vpcC`). MP4 files always carry one. WebM
and Matroska files may carry the same information in an optional CodecPrivate element, and
in practice they never do: ffmpeg, libwebm and YouTube's files all leave it out. Without
the record, Resolve also leaves the clip's chroma format and bit depth at 0, and its
VideoToolbox decoder refuses a clip with those values. So Resolve falls back to its software
decoder, the libavcodec it ships.

H.264, HEVC and AV1 in Matroska do not have this problem: their CodecPrivate is mandatory,
and Resolve reads it.

## What the library does

The library is loaded into Resolve at start. It replaces Resolve's VP9 decoder-choice
function with one that behaves the same way, except for VP9 clips without a configuration
record:

1. It looks among the Matroska and WebM files Resolve has open for the VP9 track of the
   clip's size. It reads that track's first frame to get the profile and the bit depth
   (`mkvvp9.c`).
2. It writes 4:2:0, that bit depth and the `vpcC` mark into the clip's properties, but only
   while Resolve makes the decoder. The decoder keeps its own copy, and the clip's
   properties are put back as they were.
3. Resolve's VideoToolbox decoder then opens a VideoToolbox session, and VideoToolbox gives
   the stream to `VP9VCNDecoder`.

The library leaves Resolve's own software decoder in place in these cases:

- The file is profile 1 or 3 (4:2:2 or 4:4:4) or 12-bit, which the GPU cannot decode.
- The profile cannot be read from an open file.
- The VideoToolbox decoder refuses the clip.

When two open files have the same size and different bit depths, the library chooses 10
bits. An 8-bit clip loses nothing in 10-bit pictures; the reverse would lose precision.

### Safety checks

The library changes nothing unless it finds, byte for byte, every piece of Resolve it
relies on: the decoder-choice function, plus three instructions that show where the flag,
the chroma format, the bit depth, the record mark and the picture size sit in the clip's
properties (`patterns.h`). A Resolve update the library does not know is therefore left as
Blackmagic shipped it, and `install/resolve.sh check` says so. To turn the library off for
one run, start Resolve with `VCNRESOLVE_OFF=1` set.

Its messages:

```
log stream --predicate 'subsystem == "com.droga.vcnresolve"'
```

## What install changes

1. It copies `vcnresolve.dylib` to `/Library/Application Support/RyzenStatus GPU/Resolve/`.
2. It adds one `LC_LOAD_WEAK_DYLIB` command for that library to the Intel part of Resolve's
   executable (`loadcmd.c`). The command goes into the free space after the existing load
   commands, so nothing else in the file moves. The load is weak: a Resolve whose library
   is missing still starts.
3. It signs Resolve again, ad hoc, the way it is signed now, and verifies the signature.
   This step reads the whole application and takes about a minute.

Run with `sudo` in Terminal, the script does not take the library, `loadcmd` or
`resolveprobe` from `resolve/build`, which belongs to your user. It copies the folder into
one of root's first, checks the copy against the `SHA256SUMS` the build left there and runs
and installs only what is in the copy, which is removed when the script ends. A folder built
before has no `SHA256SUMS`: the script then stops and says to build again.

`install` writes down the SHA-256 of the library it put in place in
`installed-vcnresolve.txt`, next to it. From then on `install` replaces the library, and
`uninstall` removes it, only while its SHA-256 is that one. A file that changed since, or
that something else put there, is left alone: `check` says so, and the scripts tell you to
look at the file and to remove it by hand. A library installed by an earlier version of the
script has no such line; it counts as ours while it is a plain file of root's that others
cannot write.

A Resolve update replaces the executable, and with it the load command. `check` then says
"install again". `uninstall` removes the command, signs Resolve again, and deletes the
library.

## Checked

On Tahoe 26.7.3 with Resolve Studio 21.2.0 build 6, on an RX 6800 XT:

- An 8-bit 4K VP9 WebM opens a `VP9VCNDecoder` session. Resolve asks VideoToolbox for
  8-bit 4:2:0 pictures (`420v`), and the render is identical, bit for bit, to the render of
  the same stream in MP4.
- A 10-bit profile 2 VP9 WebM opens a session, and Resolve asks for 10-bit pictures
  (`x420`). Rendered to ProRes 422 HQ, it matches Resolve's own software decode of the
  same file to within 3 codes in 1023.
- MP4 VP9, HEVC in Matroska and AV1 in WebM go to the GPU as before.

The host tests (`resolve/tests/run.sh`) cover the following:

- the Matroska/VP9 reader, on built-in headers and on files made with ffmpeg: 8-bit,
  10-bit, 4:4:4, live (unknown-size) WebM, two tracks, cut files, and non-VP9 or non-Matroska
  files;
- `loadcmd`, on a universal program;
- `install/resolve.sh`, on a made-up Resolve whose code holds the four patterns.

#!/bin/zsh
# fetch_vectors.sh - downloads the libaom and libvpx test vectors in vectors-sha256.txt into
# DIR (DIR/av1, DIR/vp9), each with the per-frame MD5 list its project publishes next to it,
# and checks every file against the SHA-256 recorded there. Only from the two projects' own
# buckets. Files already present with the right hash are not downloaded again. About 33 MB.
#
# The AV1 streams that only exist as .mkv are also written as .mkv.ivf (with
# the same reference) when ffmpeg is on the PATH, since vtav1test reads IVF.
#
#   fetch_vectors.sh DIR
#   decode.py --extra DIR/av1 --extra DIR/vp9 [--built]
#
# This is the wider conformance set: tests/run.sh does not use it.
set -e
if (( $# != 1 )); then
  print -u2 "usage: ${0:t} DIR"
  exit 2
fi
list=${0:A:h}/vectors-sha256.txt
dest=${1:A}
typeset -A BASE=(
  av1 https://storage.googleapis.com/aom-test-data
  vp9 https://storage.googleapis.com/downloads.webmproject.org/test_data/libvpx
)
fetched=0 bad=0
while read -r want file; do
  [[ -z ${want} || ${want} == \#* ]] && continue
  set=${file:h} name=${file:t}
  out=${dest}/${file}
  if [[ -f ${out} && $(shasum -a 256 "${out}" | awk '{print $1}') == "${want}" ]]; then
    continue
  fi
  mkdir -p "${dest}/${set}"
  if ! curl -fsSL --retry 3 -o "${out}.part" "${BASE[${set}]}/${name}"; then
    print -u2 "download failed: ${file}"
    rm -f "${out}.part"
    bad=$((bad + 1))
    continue
  fi
  if [[ $(shasum -a 256 "${out}.part" | awk '{print $1}') != "${want}" ]]; then
    print -u2 "wrong SHA-256, not kept: ${file}"
    rm -f "${out}.part"
    bad=$((bad + 1))
    continue
  fi
  mv "${out}.part" "${out}"
  fetched=$((fetched + 1))
done < "${list}"
if command -v ffmpeg > /dev/null; then
  for mkv in "${dest}"/av1/*.mkv(N); do
    [[ -f ${mkv}.ivf ]] && continue
    ffmpeg -nostdin -loglevel error -y -i "${mkv}" -c copy -f ivf "${mkv}.ivf"
    cp "${mkv}.md5" "${mkv}.ivf.md5"
  done
fi
print "${fetched} downloaded, ${bad} failed, into ${dest}"
(( bad == 0 ))

#!/bin/zsh
# sums.sh - writes the SHA256SUMS of what install/ takes from the build folder of a part.
#
#   tools/sums.sh FOLDER PART
#
# PART is a part of GPU/ and says what install/ runs or installs from its build folder:
#   decode   the AV1 and VP9 plug-ins, lvprobe and kextentry, and whatever else is in the
#            folder of the MPEG-2, VC-1, MPEG-4 and JPEG plug-ins (decode/build.sh builds
#            all six) and of the loader kext (decode/loader/build.sh)
#   jpeg     VCNJpeg.kext
#   resolve  vcnresolve.dylib, loadcmd and resolveprobe
#
# The lines are what shasum -a 256 writes, with paths as seen from FOLDER, each starting
# with "./" as the lines of a package's SHA256SUMS do:
#   <SHA-256>  ./<path>
#
# An installer run as root does not take a part's files from the folder they were built in,
# which belongs to the user. It copies the folder into one of its own and checks the copy
# against this list before anything in it runs (stage_build in install/common.zsh). What
# the list does not name, such as object files and test programs, stays out of that copy.
#
# A build writes the list again each time it runs, and tools/package.sh writes it into each
# build folder of a package, so a folder and its list agree. A folder built before this
# script existed has no list: an installer run as root then says to build again.
emulate -L zsh
setopt err_exit no_unset pipe_fail
ROOT=${0:A:h:h}
(( $# == 2 )) || { print -r -u2 -- "usage: tools/sums.sh FOLDER PART (decode, jpeg or resolve)"; exit 64; }
d=${1:A}
[[ -d $d && ! -L $d ]] || { print -r -u2 -- "tools/sums.sh: $d is not a folder"; exit 1; }
local -a need want entries=()
local e links
case $2 in
  decode)  need=(AV1VCNDecoder.bundle VP9VCNDecoder.bundle lvprobe kextentry)
           want=(MPEG2VCNDecoder.bundle VC1VCNDecoder.bundle MPEG4VCNDecoder.bundle JPEGVCNDecoder.bundle VCNVTLoader.kext) ;;
  jpeg)    need=(VCNJpeg.kext) ;;
  resolve) need=(vcnresolve.dylib loadcmd resolveprobe) ;;
  *) print -r -u2 -- "tools/sums.sh: unknown part '$2' (decode, jpeg or resolve)"; exit 64 ;;
esac
for e in $need; do
  [[ -e $d/$e ]] || { print -r -u2 -- "tools/sums.sh: $d has no $e: build it first"; exit 1; }
  [[ ! -L $d/$e ]] || { print -r -u2 -- "tools/sums.sh: $d/$e is a link, which no list can check"; exit 1; }
  entries+=(./$e)
done
# what is in the folder of this part is listed, so that the list matches the folder
for e in $want; do
  [[ -e $d/$e || -L $d/$e ]] && entries+=(./$e)
done
cd $d
# A link is never followed: a listed path has to be a file, in the copy as in the folder.
links=$(find $entries -type l)
[[ -z $links ]] || { print -r -u2 -- "tools/sums.sh: links in what install/ takes from $d:"$'\n'"$links"; exit 1; }
# Written next to the list and moved into place, so that there is never half a list.
find $entries -type f -print0 | LC_ALL=C sort -z | xargs -0 shasum -a 256 > .SHA256SUMS.new
[[ -s .SHA256SUMS.new ]] || { /bin/rm -f .SHA256SUMS.new; print -r -u2 -- "tools/sums.sh: nothing to list in $d"; exit 1; }
/bin/mv -f .SHA256SUMS.new SHA256SUMS
print "wrote ${d#$ROOT/}/SHA256SUMS ($(wc -l < SHA256SUMS | tr -d ' ') files)"

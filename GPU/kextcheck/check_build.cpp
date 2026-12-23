//
//  check_build - whether VCNJpeg and VCNEncodeFloor would work with the AMD
//  driver of a macOS build, without loading anything: it runs the check the
//  kexts make at load (code_check.hpp, with their own tables) on a system
//  kernel collection. Built by kextcheck/build.sh.
//
//    check_build [--strip] [--routed] [SystemKernelExtensions.kc ...]
//
//  Without a file it reads this Mac's. --strip looks the functions up by their
//  code, as the kexts do when the library has no symbols. --routed asks what
//  happens beside other plug-ins: the kexts load in each order, all routing,
//  and each function is routed by somebody else before. Exit status 0 when
//  every table matches in every file, 1 when one does not, 2 on a file it
//  cannot read.
//
#include <fcntl.h>
#include <mach-o/loader.h>
#include <mach-o/nlist.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

#include <cstdio>
#include <cstring>
#include <map>
#include <string>
#include <vector>

#include "fake_route.hpp"
#include "tables.hpp"

struct File {
  const uint8_t* p = nullptr;
  size_t size = 0;
};
static File openFile(const char* path) {
  File f;
  int fd = open(path, O_RDONLY);
  struct stat st;
  if (fd >= 0 && fstat(fd, &st) == 0 && st.st_size > 0) {
    void* m = mmap(nullptr, static_cast<size_t>(st.st_size),
                   PROT_READ | PROT_WRITE, MAP_PRIVATE, fd, 0);
    if (m != MAP_FAILED)
      f = {static_cast<const uint8_t*>(m), static_cast<size_t>(st.st_size)};
  }
  if (fd >= 0) close(fd);
  return f;
}

template <typename F>
static void commands(const uint8_t* header, F each) {
  auto mh = reinterpret_cast<const mach_header_64*>(header);
  const uint8_t* p = header + sizeof(*mh);
  for (uint32_t i = 0; i < mh->ncmds; i++) {
    auto lc = reinterpret_cast<const load_command*>(p);
    each(lc);
    p += lc->cmdsize;
  }
}

// One kext of the collection as it would be in memory: its __TEXT segment,
// header first, and its symbols as offsets from it.
struct Kext {
  codecheck::Range image;
  std::map<std::string, size_t> symbols;
};
static bool findKext(const File& f, const char* bundle, Kext* out) {
  const uint8_t* header = nullptr;
  commands(f.p, [&](const load_command* lc) {
    if (lc->cmd != LC_FILESET_ENTRY) return;
    auto e = reinterpret_cast<const fileset_entry_command*>(lc);
    const char* name = reinterpret_cast<const char*>(e) + e->entry_id.offset;
    if (strcmp(name, bundle) == 0) header = f.p + e->fileoff;
  });
  if (header == nullptr) return false;
  uint64_t base = 0;
  commands(header, [&](const load_command* lc) {
    if (lc->cmd == LC_SEGMENT_64) {
      auto s = reinterpret_cast<const segment_command_64*>(lc);
      if (strcmp(s->segname, "__TEXT") == 0) {
        base = s->vmaddr;
        out->image = {f.p + s->fileoff, static_cast<size_t>(s->filesize)};
      }
    }
  });
  commands(header, [&](const load_command* lc) {
    if (lc->cmd != LC_SYMTAB) return;
    auto s = reinterpret_cast<const symtab_command*>(lc);
    auto nl = reinterpret_cast<const nlist_64*>(f.p + s->symoff);
    for (uint32_t i = 0; i < s->nsyms; i++)
      if ((nl[i].n_type & N_STAB) == 0 && (nl[i].n_type & N_TYPE) == N_SECT)
        out->symbols[reinterpret_cast<const char*>(f.p + s->stroff) +
                     nl[i].n_un.n_strx] = nl[i].n_value - base;
  });
  return out->image.begin == header;
}

// Where the functions of a table are.
static std::vector<const uint8_t*> locate(const codecheck::Table& t,
                                          const Kext& k, bool strip,
                                          bool* bySymbol) {
  std::vector<const uint8_t*> found(t.count);
  *bySymbol = !strip && k.symbols.count(t.functions[0].symbol) != 0;
  if (*bySymbol) {
    for (size_t i = 0; i < t.count; i++) {
      auto s = k.symbols.find(t.functions[i].symbol);
      if (s != k.symbols.end()) found[i] = k.image.begin + s->second;
    }
  } else {
    codecheck::search(t, k.image, codecheck::textOf(k.image), found.data());
  }
  return found;
}

// Room Lilu has for its address slots: after the Mach-O commands.
static size_t slots(const Kext& k) {
  auto mh = reinterpret_cast<const mach_header_64*>(k.image.begin);
  return sizeof(*mh) + mh->sizeofcmds;
}

// The kexts beside each other and beside a stranger, on the bytes of one
// driver, which are put back afterwards.
static int besideOthers(const File& f, const char* bundle) {
  Kext k;
  if (!findKext(f, bundle, &k)) return 0;
  auto image = const_cast<uint8_t*>(k.image.begin);
  const std::vector<uint8_t> clean(image, image + k.image.size);
  auto restore = [&] { memcpy(image, clean.data(), clean.size()); };
  // the hooks are only addresses: 256 MB behind the driver
  uint64_t hook = reinterpret_cast<uintptr_t>(image) + 0x10000000;
  std::vector<const codecheck::Table*> tables;
  std::vector<std::vector<const uint8_t*>> at;
  std::vector<bool> stripped;
  for (const Checked& c : kChecked)
    if (strcmp(c.bundle, bundle) == 0) {
      bool bySymbol;
      tables.push_back(c.table);
      at.push_back(locate(*c.table, k, false, &bySymbol));
      stripped.push_back(!bySymbol);
    }
  int bad = 0;
  size_t tried = 0;
  auto load = [&](size_t i, fakelilu::Patcher& lilu) {
    const codecheck::Table& t = *tables[i];
    codecheck::Fault fault = codecheck::check(t, k.image, at[i].data());
    if (fault.ok())
      fault = codecheck::checkRoutes(t, k.image, at[i].data(), stripped[i]);
    if (!fault.ok()) return false;
    for (size_t r = 0; r < t.routeCount; r++) {
      uint64_t original;
      if (lilu.route(static_cast<size_t>(at[i][t.routes[r]] - image), ++hook,
                     stripped[i] ? fakelilu::Jump::Long : fakelilu::Jump::Slot,
                     &original) == fakelilu::Result::Panic)
        return false;
    }
    return true;
  };
  for (int order = 0; order < 2; order++) {
    fakelilu::Patcher lilu{image, slots(k)};
    for (size_t n = 0; n < tables.size(); n++) {
      size_t i = order == 0 ? n : tables.size() - 1 - n;
      tried++;
      if (!load(i, lilu)) {
        printf("  %s: table %zu stays off in order %d\n", bundle, i, order);
        bad++;
      }
    }
    restore();
  }
  for (size_t i = 0; i < tables.size(); i++)
    for (size_t fn = 0; fn < tables[i]->count; fn++)
      for (int how = 0; how < 3; how++) {
        // no route fits in a function shorter than its jump
        const codecheck::Function& f = tables[i]->functions[fn];
        if (tables[i]->forms[f.firstForm].length < codecheck::kJumps[how])
          continue;
        fakelilu::Patcher lilu{image, slots(k)};
        uint64_t original;
        lilu.route(static_cast<size_t>(at[i][fn] - image), hook,
                   static_cast<fakelilu::Jump>(how), &original);
        tried++;
        bool ours = false;
        for (size_t r = 0; r < tables[i]->routeCount; r++)
          ours = ours || tables[i]->routes[r] == fn;
        bool panics = how == 0 || (how == 1 && stripped[i]);
        if (load(i, lilu) != !(ours && panics)) {
          printf("  %s: %s routed before with jump %d is not handled\n", bundle,
                 tables[i]->functions[fn].symbol, how);
          bad++;
        }
        restore();
      }
  printf("  %s: %zu ways to be loaded beside other plug-ins, %d wrong\n",
         tables[0]->image, tried, bad);
  return bad;
}

int main(int argc, char** argv) {
  bool strip = false, routed = false;
  std::vector<const char*> files;
  for (int i = 1; i < argc; i++) {
    if (strcmp(argv[i], "--strip") == 0)
      strip = true;
    else if (strcmp(argv[i], "--routed") == 0)
      routed = true;
    else
      files.push_back(argv[i]);
  }
  if (files.empty())
    files.push_back(
        "/System/Library/KernelCollections/SystemKernelExtensions.kc");
  int bad = 0;
  for (const char* path : files) {
    File f = openFile(path);
    if (f.p == nullptr ||
        reinterpret_cast<const mach_header_64*>(f.p)->magic != MH_MAGIC_64 ||
        reinterpret_cast<const mach_header_64*>(f.p)->filetype != MH_FILESET) {
      fprintf(stderr, "%s is not a kernel collection this can read\n", path);
      return 2;
    }
    if (files.size() > 1) printf("%s\n", path);
    for (const Checked& c : kChecked) {
      Kext k;
      if (!findKext(f, c.bundle, &k)) {
        printf("  %-15s %s is not in this file\n", c.kext, c.table->image);
        bad++;
        continue;
      }
      const codecheck::Table& t = *c.table;
      bool bySymbol;
      std::vector<const uint8_t*> found = locate(t, k, strip, &bySymbol);
      codecheck::Fault fault = codecheck::check(t, k.image, found.data());
      if (fault.ok()) {
        printf("  %-15s %s: the code it was made for (%zu functions%s)\n",
               c.kext, t.image, t.count, bySymbol ? "" : ", found by code");
      } else {
        printf("  %-15s %s: it would stay off, %s %s\n", c.kext, t.image,
               fault.symbol, fault.why);
        bad++;
      }
    }
    if (routed)
      for (const char* bundle : {"com.apple.kext.AMDRadeonX6000HWLibs",
                                 "com.apple.kext.AMDRadeonX6800HWLibs",
                                 "com.apple.kext.AMDRadeonX6000"})
        bad += besideOthers(f, bundle);
    munmap(const_cast<uint8_t*>(f.p), f.size);
  }
  return bad == 0 ? 0 : 1;
}

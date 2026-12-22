// Host checks for GPUFanSource.hpp: which GPU feeds the fan curves.
#include <stdio.h>
#include "../GPUFanSource.hpp"

static int failures = 0;
static void check(bool ok, const char *what) {
    printf("%s %s\n", ok ? "ok  " : "FAIL", what);
    if (!ok) failures++;
}

int main() {
    using namespace GPUFanSource;
    check(supported(0x73BF) && supported(0x73A5) && supported(0x73AF), "RX 6800/6900/6950 are supported");
    check(supported(0x73FF) && supported(0x73EF) && supported(0x73E0), "Navi 23 is supported");
    check(supported(0x73C0) && supported(0x73DF), "the temperature of a Navi 22 is read");
    check(!supported(0x7420) && !supported(0x7424) && !supported(0x743F), "Navi 24 is not supported");
    check(!supported(0x73F0) && !supported(0x1234), "unknown ids are not supported");

    Candidate list[4] = {
        {0x743F, true, true},   // Navi 24 driving the display: never
        {0x73C0, false, true},  // Navi 22 that drives nothing: never
        {0x73BF, false, false}, // supported, neither display nor fan
        {0x73A5, true, false},  // RX 6950 XT driving the display
    };
    check(pick(list, 4) == 3, "the display-driving RX 6950 XT wins over a Navi 24, a headless Navi 22 and another headless card");
    Candidate reversed[2] = {{0x73A5, true, false}, {0x73BF, true, false}};
    check(pick(reversed, 2) == 0, "two display cards: first in bus order");

    Candidate headless[3] = {
        {0x73FF, false, true},  // RX 6600 with fan sensor, headless
        {0x73BF, false, false}, // RX 6800 XT without display or fan
        {0x73C0, false, true},  // Navi 22, headless
    };
    check(pick(headless, 3) == 0, "a headless card with fan sensors is chosen over nothing");
    Candidate apu[2] = {{0x15DD, false, false}, {0x7420, false, true}};
    check(pick(apu, 2) == -1, "no eligible card: no GPU source");
    check(pick(nullptr, 1) == -1, "null list");

    Candidate navi24Only[2] = {{0x7424, true, true}, {0x743F, true, false}};
    check(pick(navi24Only, 2) == -1, "Navi 24 alone never feeds the fan curve");
    Candidate navi22Display[1] = {{0x73DF, true, true}};
    check(pick(navi22Display, 1) == 0, "an RX 6700 XT that drives the display feeds the fan curve");
    Candidate navi22Headless[1] = {{0x73DF, false, true}};
    check(pick(navi22Headless, 1) == -1, "a Navi 22 that drives no display never does");
    Candidate navi22First[2] = {{0x73FF, false, true}, {0x73DF, true, true}};
    check(pick(navi22First, 2) == 1, "a Navi 22 driving the display wins over a headless RX 6600");

    if (failures) printf("%d FAILED\n", failures);
    return failures ? 1 : 0;
}

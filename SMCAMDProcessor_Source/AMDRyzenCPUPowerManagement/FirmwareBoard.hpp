//
//  FirmwareBoard.hpp
//  AMDRyzenCPUPowerManagement
//
//  The motherboard's maker and model out of the firmware's own SMBIOS tables
//  (DMTF DSP0134: entry points in 5.2, Baseboard structure in 7.3). Kept apart
//  from IOKit so that tests/ can run it on tables of its own.
//

#ifndef FirmwareBoard_hpp
#define FirmwareBoard_hpp

#include <stddef.h>
#include <stdint.h>
#include <string.h>

class FirmwareBoard {
public:
    static constexpr size_t kENTRY_SIZE = 31;           // the larger of both entry points
    static constexpr uint32_t kMAX_TABLE = 64 * 1024;   // a real one is a few KB

    // Where the structures are, from a "_SM3_" (64-bit) or "_SM_" entry point.
    static bool tableAt(const uint8_t *entry, size_t size, uint64_t &address, uint32_t &length) {
        if (size >= 24 && !memcmp(entry, "_SM3_", 5)) {
            if (entry[6] < 24 || entry[6] > size || sum(entry, entry[6]) != 0) return false;
            length = little32(entry + 12);
            address = little32(entry + 16) | (uint64_t)little32(entry + 20) << 32;
        } else if (size >= 31 && !memcmp(entry, "_SM_", 4) && !memcmp(entry + 16, "_DMI_", 5)) {
            if (sum(entry + 16, 15) != 0) return false;
            length = (uint32_t)entry[22] | (uint32_t)entry[23] << 8;
            address = little32(entry + 24);
        } else {
            return false;
        }
        if (length > kMAX_TABLE) length = kMAX_TABLE;
        return address != 0 && length >= 4;
    }

    // Maker and product of the first Baseboard structure (type 2). False when
    // the table does not hold together, a string is missing or not plain text.
    static bool find(const uint8_t *table, size_t length, char *vendor, char *name, size_t size) {
        size_t at = 0;
        while (at + 4 <= length) {
            const uint8_t type = table[at], formatted = table[at + 1];
            if (formatted < 4 || at + formatted + 2 > length || type == 127) return false;
            const size_t strings = at + formatted;
            size_t end = strings;
            while (end + 1 < length && (table[end] || table[end + 1])) end++;
            if (end + 1 >= length) return false;
            if (type == 2) {
                return formatted >= 6
                    && string(table + strings, end - strings, table[at + 4], vendor, size)
                    && string(table + strings, end - strings, table[at + 5], name, size);
            }
            at = end + 2;
        }
        return false;
    }

private:
    static uint8_t sum(const uint8_t *bytes, size_t size) {
        uint8_t total = 0;
        for (size_t i = 0; i < size; i++) total = (uint8_t)(total + bytes[i]);
        return total;
    }

    static uint32_t little32(const uint8_t *b) {
        return (uint32_t)b[0] | (uint32_t)b[1] << 8 | (uint32_t)b[2] << 16 | (uint32_t)b[3] << 24;
    }

    // String `number` (from 1) of a structure, without spaces around it.
    static bool string(const uint8_t *strings, size_t size, uint8_t number, char *out, size_t outSize) {
        if (number == 0 || outSize == 0) return false;
        size_t start = 0;
        while (--number) {
            while (start < size && strings[start]) start++;
            if (start++ >= size) return false;
        }
        size_t end = start;
        for (; end < size && strings[end]; end++) {
            if (strings[end] < 0x20 || strings[end] > 0x7E) return false;
        }
        while (start < end && strings[start] == ' ') start++;
        while (end > start && strings[end - 1] == ' ') end--;
        if (start == end) return false;
        const size_t count = end - start < outSize ? end - start : outSize - 1;
        memcpy(out, strings + start, count);
        out[count] = '\0';
        return true;
    }
};

#endif /* FirmwareBoard_hpp */

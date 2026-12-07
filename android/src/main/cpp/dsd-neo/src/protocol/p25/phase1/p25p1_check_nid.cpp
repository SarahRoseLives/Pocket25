// SPDX-License-Identifier: ISC
/*
 * Copyright (C) 2025 by arancormonk <180709949+arancormonk@users.noreply.github.com>
 */
#include <dsd-neo/fec/BCH_63_16.hpp>
#include <dsd-neo/protocol/p25/p25p1_check_nid.h>

// Ideas taken from http://op25.osmocom.org/trac/wiki.png/browser/op25/gr-op25/lib/decoder_ff_impl.cc
// See also p25_training_guide.pdf page 48.
// See also tia-102-baaa-a-project_25-fdma-common_air_interface.pdf page 40.

static BCH_63_16_11 bch;

/**
 * Convenience class to calculate the parity of the DUID values. Keeps a table with the expected outcomes
 * for fast lookup.
 */
class ParityTable {
  private:
    unsigned char table[16];

    unsigned char
    get_index(unsigned char x, unsigned char y) {
        return (x << 2) + y;
    }

  public:
    ParityTable() {
        for (unsigned int i = 0; i < sizeof(table); i++) {
            table[i] = 0;
        }
        table[get_index(1, 1)] = 1;
        table[get_index(2, 2)] = 1;
    }

    unsigned char
    get_value(unsigned char x, unsigned char y) {
        return table[get_index(x, y)];
    }

} parity_table;

int
check_NID(char* bch_code, int* new_nac, char* new_duid, unsigned char parity) {
    int result;

    // Decode using local BCH implementation
    char decoded[16];
    bool ok = bch.decode(bch_code, decoded);

    if (!ok) {
        // Decode failed
        result = 0;
    } else {
        // Take the NAC from the decoded output. It's a 12 bit number starting from position 0.
        // Just convert the output from a binary sequence to an integer.
        int nac = 0;
        for (int i = 0; i < 12; i++) {
            nac <<= 1;
            nac |= (int)decoded[i];
        }
        *new_nac = nac;

        // Take the fixed DUID from the encoded output. 4 bit value starting at position 12.
        unsigned char new_duid_0 = (((int)decoded[12]) << 1) + ((int)decoded[13]);
        unsigned char new_duid_1 = (((int)decoded[14]) << 1) + ((int)decoded[15]);
        new_duid[0] = new_duid_0 + '0';
        new_duid[1] = new_duid_1 + '0';
        new_duid[2] = 0; // Null terminate

        // Pocket25 LSM backport (upstream dsd-neo b9ff8717 / c7a5077f): the
        // 64th parity bit is outside the BCH(63,16) code, so a disagreement
        // after a clean BCH decode no longer drops the frame (sdrtrunk does
        // the same). A DUID outside the defined set (HDU, TDU, LDU1, TSDU,
        // LDU2, PDU, TDULC) is a BCH miscorrection and is rejected instead.
        (void)parity;
        (void)parity_table;
        static const bool kDuidValid[16] = {true,  false, false, true,  false, true,  false, true,
                                            false, false, true,  false, true,  false, false, true};
        if (!kDuidValid[(new_duid_0 << 2) | new_duid_1]) {
            result = 0;
        } else {
            result = 1;
        }
    }

    return result;
}

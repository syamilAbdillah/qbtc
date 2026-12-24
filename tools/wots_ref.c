/* Cross-check harness: calls the WOTS+ functions inside pq-code-package/slhdsa-c
 * (FIPS 205 reference code) for SLH-DSA-SHA2-256s with a zero base address.
 * Usage: wots_ref SK_SEED_HEX PK_SEED_HEX MSG_HEX
 * Prints three hex lines: pk root, signature, root recovered from signature.
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "slh_dsa.c"

static int unhex(const char *s, uint8_t *out, size_t n)
{
    for (size_t i = 0; i < n; i++)
    {
        unsigned v;
        if (sscanf(s + 2 * i, "%2x", &v) != 1)
            return -1;
        out[i] = (uint8_t)v;
    }
    return 0;
}

static void print_hex(const uint8_t *b, size_t n)
{
    for (size_t i = 0; i < n; i++)
        printf("%02x", b[i]);
    printf("\n");
}

int main(int argc, char **argv)
{
    if (argc != 4)
        return 2;
    const slh_param_t *prm = &slh_dsa_sha2_256s;
    uint8_t sk[128] = {0}, msg[32] = {0};
    uint8_t pk[32], sig[67 * 32], back[32], tmp[67 * 32];
    if (unhex(argv[1], sk, 32) || unhex(argv[2], sk + 64, 32) ||
        unhex(argv[3], msg, 32))
        return 2;

    slh_var_t var;
    memset(&var, 0, sizeof(var));
    prm->mk_var(&var, NULL, sk, prm);
    adrs_zero(&var);
    adrs_set_type_and_clear(&var, ADRS_WOTS_HASH); /* layer 0, tree 0, leaf 0 */

    /* wots_pkGen: Algorithm 6 */
    for (uint32_t k = 0; k < 67; k++)
    {
        adrs_set_chain_address(&var, k);
        prm->wots_chain(&var, tmp + k * 32, 15);
    }
    adrs_set_type_and_clear_not_kp(&var, ADRS_WOTS_PK);
    prm->h_t(&var, pk, tmp, sizeof(tmp));

    /* wots_sign: Algorithm 7 */
    adrs_set_type_and_clear_not_kp(&var, ADRS_WOTS_HASH);
    wots_sign(&var, sig, msg);

    /* wots_pkFromSig: Algorithm 8 */
    adrs_set_type_and_clear_not_kp(&var, ADRS_WOTS_HASH);
    wots_pk_from_sig(&var, back, sig, msg);

    print_hex(pk, 32);
    print_hex(sig, sizeof(sig));
    print_hex(back, 32);
    return 0;
}

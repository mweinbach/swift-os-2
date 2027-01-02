/* Stand-in for the DSP power service, linked only into host test builds. */
#include <stdint.h>

static uint8_t last[128];
static int calls, destroyed, reject_v3, fail;

int HAP_power_set(void *context, void *request) {
    const uint8_t *r = request;
    (void)context;
    calls++;
    for (int i = 0; i < 128; i++) last[i] = r[i];
    if (r[0] == 12 && reject_v3) return -3;
    return r[0] == 3 ? 0 : fail;
}

int HAP_power_destroy_client(void *context) {
    (void)context;
    destroyed++;
    return 0;
}

__attribute__((visibility("default"))) int host_power_control(int op, int arg) {
    switch (op) {
    case 0: return last[arg & 127];
    case 1: return calls;
    case 2: return destroyed;
    case 3: reject_v3 = arg; return 0;
    default: fail = arg; return 0;
    }
}

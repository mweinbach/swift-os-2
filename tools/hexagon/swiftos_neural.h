/*
 * ABI between HexagonNeuralEngine and the libswiftos_neural_skel.so module.
 * All integers are little endian. The graph format is described in
 * Modules/DriverCore/Classes/NeuralGraph.swift.
 *
 * Module URI:
 *   file:///libswiftos_neural_skel.so?swiftos_neural_skel_handle_invoke&_modver=1.0
 *
 * Method  Scalars      Arguments
 * 0 open  0x00020001   in {u32 len}, in uri, out handle64   (loader only)
 * 1 close 0x01000010   in handle64                          (loader only)
 * 2 info  0x02000100   out {u32 magic, abi, graph, tensors, ops, features, 0, 0}
 * 3 check 0x03010100   in graph, out {u32 error, u32 index}
 * 4 run   0x04020200   in graph, in inputs, out outputs, out scratch
 * 5 power 0x05010100   in {u32 hint}, out {i32 raw}
 *
 * `inputs`, `outputs` and `scratch` are the three consecutive regions of the
 * graph's arena, each exactly its region size.
 */
#ifndef SWIFTOS_NEURAL_H
#define SWIFTOS_NEURAL_H

#include <stddef.h>
#include <stdint.h>

#define SN_ABI_MAGIC 0x414e5753u /* "SWNA" */
#define SN_ABI_VERSION 1u
#define SN_GRAPH_MAGIC 0x474e5753u /* "SWNG" */
#define SN_GRAPH_VERSION 1u

#define SN_FEATURE_POWER 1u

enum { SN_M_OPEN = 0, SN_M_CLOSE = 1, SN_M_INFO = 2, SN_M_CHECK = 3, SN_M_RUN = 4, SN_M_POWER = 5 };
enum { SN_HINT_EFFICIENT = 0, SN_HINT_BALANCED = 1, SN_HINT_BURST = 2, SN_HINT_SUSTAINED = 3 };

/* Return codes, in the range FastRPC reserves for DSP-side errors. */
#define SN_ERR(n) ((int)(0x80000400u + (n)))
#define SN_E_FAILED SN_ERR(0x01)
#define SN_E_BADSTATE SN_ERR(0x0d)
#define SN_E_BADPARM SN_ERR(0x0e)
#define SN_E_UNSUPPORTED SN_ERR(0x14)
#define SN_E_BUSY SN_ERR(0x20)
#define SN_E_BADHANDLE SN_ERR(0x2c)
#define SN_E_BADSIZE SN_ERR(0x4d)

/* Graph validation results. */
enum {
    SN_OK = 0,
    SN_G_HEADER = 1,
    SN_G_VERSION = 2,
    SN_G_SIZE = 3,
    SN_G_CHECKSUM = 4,
    SN_G_TENSOR = 5,
    SN_G_LAYOUT = 6,
    SN_G_OPCODE = 7,
    SN_G_OPERAND = 8,
    SN_G_SHAPE = 9,
    SN_G_PARAM = 10,
    SN_G_FLOW = 11,
    SN_G_WORK = 12,
};

typedef union {
    struct {
        void *pv;
        size_t len;
    } buf;
    uint64_t h64;
} sn_arg;

int swiftos_neural_skel_handle_invoke(uint64_t handle, uint32_t sc, sn_arg *args);

#endif
